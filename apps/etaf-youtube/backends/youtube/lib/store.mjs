// Local private state for YouTube sessions: auth.json (0600), route.json, client.json.
// Shared across etaf-youtube and the youtube CLI via XDG_DATA_HOME/etaf-youtube
// (override with ETAF_YOUTUBE_HOME for tests or multiple accounts).
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

export const SCHEMA_VERSION = 1;

export function dataDir() {
  if (process.env.ETAF_YOUTUBE_HOME) return process.env.ETAF_YOUTUBE_HOME;
  if (process.env.YOUTUBE_HOME) return process.env.YOUTUBE_HOME;
  const home = os.homedir();
  if (process.platform === 'win32') {
    const base = process.env.LOCALAPPDATA || path.join(home, 'AppData', 'Local');
    return path.join(base, 'etaf-youtube');
  }
  const base = process.env.XDG_DATA_HOME || path.join(home, '.local', 'share');
  return path.join(base, 'etaf-youtube');
}

export const authPath = () => path.join(dataDir(), 'auth.json');
export const routePath = () => path.join(dataDir(), 'route.json');
export const clientPath = () => path.join(dataDir(), 'client.json');
export const loginProfileDir = () => path.join(dataDir(), 'login-browser');

function readJson(file) {
  try {
    const data = JSON.parse(fs.readFileSync(file, 'utf8'));
    return data && typeof data === 'object' && !Array.isArray(data) ? data : null;
  } catch {
    return null;
  }
}

/** Atomic 0600 JSON write (tmp + rename) to avoid partial reads or leaked modes. */
export function writeJsonSecure(file, value) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
  const tmp = `${file}.tmp-${process.pid}-${Date.now()}`;
  fs.writeFileSync(tmp, `${JSON.stringify({ ...value, _schemaVersion: SCHEMA_VERSION }, null, 2)}\n`, { mode: 0o600 });
  fs.renameSync(tmp, file);
  try { fs.chmodSync(file, 0o600); } catch { /* unsupported filesystem */ }
  return file;
}

export function loadAuth() {
  const data = readJson(authPath());
  if (!data || !data.cookies || typeof data.cookies !== 'object') return null;
  return data;
}

export function hasAuthCookies(auth) {
  const c = auth?.cookies;
  if (!c || typeof c !== 'object') return false;
  return Boolean(c.SAPISID || c['__Secure-3PAPISID'] || c['__Secure-1PAPISID']);
}

export function saveAuth(auth) {
  const payload = {
    cookies: auth.cookies || {},
    cookieMeta: auth.cookieMeta || {},
    ua: auth.ua || '',
    sessionIndex: String(auth.sessionIndex ?? '0'),
    delegatedSessionId: auth.delegatedSessionId || '',
    visitorData: auth.visitorData || '',
    clientVersion: auth.clientVersion || '',
    account: auth.account || null,
    source: auth.source || 'unknown',
    updatedAt: new Date().toISOString(),
  };
  writeJsonSecure(authPath(), payload);
  return loadAuth();
}

export function clearAuth() {
  const existed = fs.existsSync(authPath());
  try { fs.rmSync(authPath(), { force: true }); } catch {}
  return existed;
}

export function loadRoute() {
  return readJson(routePath());
}

export function saveRoute(proxy) {
  return writeJsonSecure(routePath(), { proxy: proxy || '', at: Date.now() });
}

export function loadClientContext() {
  return readJson(clientPath());
}

export function saveClientContext(ctx) {
  return writeJsonSecure(clientPath(), { ...ctx, at: Date.now() });
}

/** Parse HTTP Set-Cookie headers and merge rotated YouTube/Google cookies into auth.json. */
export function mergeSetCookies(auth, setCookieHeaders) {
  if (!auth?.cookies || !Array.isArray(setCookieHeaders) || !setCookieHeaders.length) return false;
  let changed = false;
  const cookies = { ...auth.cookies };
  const cookieMeta = { ...(auth.cookieMeta || {}) };
  for (const raw of setCookieHeaders) {
    if (typeof raw !== 'string' || !raw.includes('=')) continue;
    const parts = raw.split(';').map(x => x.trim()).filter(Boolean);
    const pair = parts[0];
    const eq = pair.indexOf('=');
    if (eq <= 0) continue;
    const name = pair.slice(0, eq).trim();
    const value = pair.slice(eq + 1).trim();
    if (!name) continue;
    let domain = '.youtube.com';
    let cookiePath = '/';
    let secure = name.startsWith('__Secure-') || name.startsWith('__Host-');
    let expires = 0;
    let expired = false;
    for (const attr of parts.slice(1)) {
      const idx = attr.indexOf('=');
      const k = (idx >= 0 ? attr.slice(0, idx) : attr).trim().toLowerCase();
      const v = idx >= 0 ? attr.slice(idx + 1).trim() : '';
      if (k === 'domain' && v) domain = v.startsWith('.') ? v : `.${v}`;
      else if (k === 'path' && v) cookiePath = v;
      else if (k === 'secure') secure = true;
      else if (k === 'max-age') {
        const sec = Number(v);
        if (Number.isFinite(sec)) {
          if (sec <= 0) expired = true;
          else expires = Math.floor(Date.now() / 1000) + Math.floor(sec);
        }
      } else if (k === 'expires' && v) {
        const ts = Date.parse(v);
        if (Number.isFinite(ts)) {
          if (ts <= Date.now()) expired = true;
          else expires = Math.floor(ts / 1000);
        }
      }
    }
    if (expired || value === '') {
      if (Object.hasOwn(cookies, name)) {
        delete cookies[name];
        delete cookieMeta[name];
        changed = true;
      }
      continue;
    }
    if (cookies[name] !== value) {
      cookies[name] = value;
      cookieMeta[name] = { domain, path: cookiePath, secure, expires };
      changed = true;
    }
  }
  if (changed) {
    saveAuth({ ...auth, cookies, cookieMeta });
  }
  return changed;
}

/** Build a Cookie header string for requests to youtube.com. */
export function buildCookieHeader(auth) {
  const cookies = { ...(auth?.cookies || {}) };
  // Default YouTube consent cookie prevents EU consent interstitial walls in guest mode.
  if (!cookies.SOCS) cookies.SOCS = 'CAESEwgDEgk0ODE3Nzk3MjQaAmVuIAEaBgiA_LyaBg';
  return Object.keys(cookies)
    .sort()
    .map(name => `${name}=${cookies[name]}`)
    .join('; ');
}

/** Write a temporary 0600 Netscape cookie jar for yt-dlp; caller must delete it in finally. */
export function writeNetscapeCookieJar(auth) {
  if (!hasAuthCookies(auth)) return null;
  const lines = ['# Netscape HTTP Cookie File'];
  const meta = auth.cookieMeta || {};
  for (const [name, rawVal] of Object.entries(auth.cookies)) {
    if (!name || rawVal == null) continue;
    const m = meta[name] || {};
    const domain = m.domain ? (m.domain.startsWith('.') ? m.domain : `.${m.domain}`) : '.youtube.com';
    const cookiePath = m.path || '/';
    const secure = m.secure !== undefined ? Boolean(m.secure) : (name.startsWith('__Secure-') || name.startsWith('__Host-'));
    const expires = Number.isFinite(m.expires) && m.expires > 0 ? Math.floor(m.expires) : 0;
    const val = String(rawVal).replace(/[\r\n\t]/g, '');
    lines.push([domain, 'TRUE', cookiePath, secure ? 'TRUE' : 'FALSE', expires, name, val].join('\t'));
  }
  if (lines.length <= 1) return null;
  const file = path.join(os.tmpdir(), `etaf-yt-cookies-${process.pid}-${Date.now()}.txt`);
  fs.writeFileSync(file, `${lines.join('\n')}\n`, { mode: 0o600 });
  return file;
}
