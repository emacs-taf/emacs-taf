// Direct HTTP InnerTube transport: zero browser process required at runtime.
// Supports both out-of-the-box guest mode and SAPISIDHASH-authenticated sessions
// backed by local 0600 auth.json with automatic Set-Cookie rotation persistence.
import crypto from 'node:crypto';
import {
  loadAuth, hasAuthCookies, mergeSetCookies, buildCookieHeader,
  loadClientContext, saveClientContext,
} from './store.mjs';
import {
  httpRequest, chooseRoute, apiBaseUrl, DEFAULT_UA,
  isTransportError, isTimeoutError,
} from './http.mjs';
import { fail, LOGIN_HINT, ACCOUNT_HINT } from './runtime.mjs';

export const ORIGIN = 'https://www.youtube.com';
const FALLBACK_CLIENT_VERSION = '2.20261130.00.00';
const CLIENT_CONTEXT_TTL_MS = 6 * 60 * 60 * 1000;

/** Extract a balanced top-level JSON object assigned to a JS global in YouTube HTML. */
export function extractJsonVar(html, name) {
  const match = html.match(new RegExp(`(?:var ${name}\\s*=|window\\["${name}"\\]\\s*=)\\s*`));
  if (!match) return null;
  const start = match.index + match[0].length;
  let depth = 0, quoted = false, escaped = false;
  for (let i = start; i < html.length; i += 1) {
    const c = html[i];
    if (quoted) {
      if (escaped) escaped = false;
      else if (c === '\\') escaped = true;
      else if (c === '"') quoted = false;
    } else if (c === '"') {
      quoted = true;
    } else if (c === '{') {
      depth += 1;
    } else if (c === '}' && --depth === 0) {
      try { return JSON.parse(html.slice(start, i + 1)); }
      catch { return null; }
    }
  }
  return null;
}

/** Extract key ytcfg fields from a YouTube HTML page. */
export function extractYtcfg(html) {
  const str = (key) => {
    const m = html.match(new RegExp(`"${key}"\\s*:\\s*"([^"]*)"`));
    return m ? m[1] : '';
  };
  const num = (key) => {
    const m = html.match(new RegExp(`"${key}"\\s*:\\s*(\\d+)`));
    return m ? m[1] : '';
  };
  const bool = (key) => {
    const m = html.match(new RegExp(`"${key}"\\s*:\\s*(true|false)`));
    return m ? m[1] === 'true' : null;
  };
  return {
    clientVersion: str('INNERTUBE_CLIENT_VERSION'),
    visitorData: str('VISITOR_DATA'),
    sessionIndex: str('SESSION_INDEX') || num('SESSION_INDEX') || '0',
    delegatedSessionId: str('DELEGATED_SESSION_ID'),
    loggedIn: bool('LOGGED_IN'),
  };
}

/** Build YouTube's SAPISIDHASH Authorization header (including 1P/3P variants). */
export function buildAuthHeader(cookies, origin = ORIGIN, timestamp = Math.floor(Date.now() / 1000)) {
  const sign = (scheme, val) => {
    const hash = crypto.createHash('sha1').update(`${timestamp} ${val} ${origin}`).digest('hex');
    return `${scheme} ${timestamp}_${hash}`;
  };
  const parts = [];
  const main = cookies.SAPISID || cookies['__Secure-3PAPISID'];
  if (main) parts.push(sign('SAPISIDHASH', main));
  if (cookies['__Secure-1PAPISID']) parts.push(sign('SAPISID1PHASH', cookies['__Secure-1PAPISID']));
  if (cookies['__Secure-3PAPISID']) parts.push(sign('SAPISID3PHASH', cookies['__Secure-3PAPISID']));
  return parts.join(' ');
}

function defaultLocale() {
  return {
    hl: process.env.YOUTUBE_HL || 'zh-CN',
    gl: process.env.YOUTUBE_GL || 'US',
  };
}

function targetUrl(pathname) {
  const base = apiBaseUrl() || ORIGIN;
  return `${base}${pathname.startsWith('/') ? pathname : `/${pathname}`}`;
}

/**
 * Create a direct-HTTP InnerTube session.
 * Never launches or talks to a browser; uses local 0600 auth.json when present
 * and runs in anonymous guest mode otherwise.
 */
export async function session({ authOverride = undefined, timeout = 25000 } = {}) {
  let route = await chooseRoute();
  let auth = authOverride !== undefined ? authOverride : loadAuth();
  const authenticated = hasAuthCookies(auth);
  const ua = auth?.ua || DEFAULT_UA;
  const cachedCtx = loadClientContext();
  const locale = defaultLocale();

  let clientVersion = auth?.clientVersion
    || (cachedCtx && Date.now() - (cachedCtx.at || 0) < CLIENT_CONTEXT_TTL_MS ? cachedCtx.clientVersion : '')
    || FALLBACK_CLIENT_VERSION;
  let visitorData = auth?.visitorData
    || (cachedCtx && Date.now() - (cachedCtx.at || 0) < CLIENT_CONTEXT_TTL_MS ? cachedCtx.visitorData : '')
    || '';

  const persistCookies = (setCookies) => {
    if (!authenticated || authOverride !== undefined || !setCookies?.length) return;
    if (mergeSetCookies(auth, setCookies)) {
      auth = loadAuth() || auth;
    }
  };

  const baseHeaders = (extra = {}) => {
    const headers = {
      'User-Agent': ua,
      'Accept-Language': `${locale.hl},zh;q=0.9,en;q=0.8`,
      Cookie: buildCookieHeader(auth),
      ...extra,
    };
    if (visitorData) headers['X-Goog-Visitor-Id'] = visitorData;
    return headers;
  };

  const apiHeaders = () => {
    const headers = baseHeaders({
      'Content-Type': 'application/json',
      Origin: ORIGIN,
      Referer: `${ORIGIN}/`,
      'X-Origin': ORIGIN,
      'X-Youtube-Client-Name': '1',
      'X-Youtube-Client-Version': clientVersion,
    });
    if (authenticated) {
      const authVal = buildAuthHeader(auth.cookies, ORIGIN);
      if (authVal) headers.Authorization = authVal;
      headers['X-Goog-AuthUser'] = String(auth.sessionIndex ?? '0');
      if (auth.delegatedSessionId) headers['X-Goog-PageId'] = auth.delegatedSessionId;
    }
    return headers;
  };

  const buildContext = () => ({
    client: {
      clientName: 'WEB',
      clientVersion,
      hl: locale.hl,
      gl: locale.gl,
      ...(visitorData ? { visitorData } : {}),
    },
  });

  const runWithRoute = async (fn, { retry = true } = {}) => {
    try {
      return await fn(route);
    } catch (error) {
      if (retry && !apiBaseUrl() && isTransportError(error)) {
        try {
          route = await chooseRoute(route);
          return await fn(route);
        } catch (retryError) {
          if (isTimeoutError(retryError)) fail('timeout', `YouTube 请求超时：${retryError.message}`, ACCOUNT_HINT);
          fail('external', retryError.message || 'YouTube 网络请求失败', ACCOUNT_HINT);
        }
      }
      if (isTimeoutError(error)) fail('timeout', `YouTube 请求超时：${error.message}`, ACCOUNT_HINT);
      fail('external', error.message || 'YouTube 网络请求失败', ACCOUNT_HINT);
    }
  };

  const request = async (endpoint, body = {}, { retry = true, requireAuth = false } = {}) => {
    if (requireAuth && !authenticated) {
      fail('auth', '当前未登录 YouTube 账号', LOGIN_HINT, { needHuman: true });
    }
    const url = targetUrl(`/youtubei/v1/${endpoint}?prettyPrint=false`);
    const payload = JSON.stringify({ context: buildContext(), ...body });
    const res = await runWithRoute(
      (activeProxy) => httpRequest(url, {
        method: 'POST',
        headers: apiHeaders(),
        body: payload,
        proxy: activeProxy,
        timeoutMs: timeout,
      }),
      { retry },
    );
    persistCookies(res.setCookies);

    let data;
    try { data = JSON.parse(res.body); }
    catch {
      if (res.status === 401) fail('auth', 'YouTube 登录态已失效，请重新登录', LOGIN_HINT, { needHuman: true });
      if (res.status === 403) fail('blocked', 'YouTube 拒绝了本次请求（HTTP 403）', LOGIN_HINT, { needHuman: true });
      fail('external', `YouTube 返回非 JSON 响应（HTTP ${res.status}）`, ACCOUNT_HINT);
    }

    const respVisitor = data?.responseContext?.visitorData;
    if (respVisitor && respVisitor !== visitorData) {
      visitorData = respVisitor;
      if (!apiBaseUrl()) {
        try { saveClientContext({ clientVersion, visitorData }); } catch {}
      }
    }

    if (res.status === 401 || (authenticated && data?.responseContext?.mainAppWebResponseContext?.loggedOut === true)) {
      fail('auth', 'YouTube 未接受当前账号登录态，请重新登录', LOGIN_HINT, { needHuman: true });
    }
    if (res.status === 403) {
      fail('blocked', data?.error?.message || 'YouTube 拒绝了本次请求（HTTP 403）', LOGIN_HINT, { needHuman: true });
    }
    if (res.status < 200 || res.status >= 300 || data?.error) {
      fail('external', data?.error?.message || `YouTube HTTP ${res.status}`, ACCOUNT_HINT);
    }
    return data;
  };

  const page = async (pathname, { retry = true } = {}) => {
    const url = targetUrl(pathname);
    const res = await runWithRoute(
      (activeProxy) => httpRequest(url, {
        method: 'GET',
        headers: baseHeaders({
          Accept: 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        }),
        proxy: activeProxy,
        timeoutMs: timeout,
      }),
      { retry },
    );
    persistCookies(res.setCookies);
    if (res.status === 401) fail('auth', 'YouTube 登录态已失效，请重新登录', LOGIN_HINT, { needHuman: true });
    if (res.status === 403) fail('blocked', 'YouTube 拒绝了页面访问（HTTP 403）', LOGIN_HINT, { needHuman: true });
    if (res.status < 200 || res.status >= 300) fail('external', `YouTube HTTP ${res.status}`, ACCOUNT_HINT);

    const cfg = extractYtcfg(res.body);
    if (cfg.clientVersion && cfg.clientVersion !== clientVersion) {
      clientVersion = cfg.clientVersion;
      if (!apiBaseUrl()) {
        try { saveClientContext({ clientVersion, visitorData: cfg.visitorData || visitorData }); } catch {}
      }
    }
    if (cfg.visitorData && cfg.visitorData !== visitorData) {
      visitorData = cfg.visitorData;
    }

    const initial = extractJsonVar(res.body, 'ytInitialData');
    const player = extractJsonVar(res.body, 'ytInitialPlayerResponse');
    if (!initial && !player) {
      fail('external', 'YouTube 返回了无法解析的页面，可能需要稍后重试或重新登录', LOGIN_HINT);
    }
    return { initial, player, cfg, url: res.url };
  };

  return {
    authenticated,
    get route() { return route; },
    request,
    page,
    close() {},
  };
}
