// One-time login & logout for YouTube.
// Runtime browsing NEVER imports this module. Even interactive login launches
// an isolated browser on an ephemeral port, captures YouTube cookies + ytcfg
// into 0600 auth.json, and immediately shuts the browser down.
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { loadAuth, saveAuth, clearAuth, hasAuthCookies, loginProfileDir } from './store.mjs';
import { session, ORIGIN } from './innertube.mjs';
import { account } from './response.mjs';
import { parseNetscapeCookies, parseCookieHeader, readBrowserCookies } from './chrome-cookies.mjs';
import { fail, LOGIN_HINT } from './runtime.mjs';

const sleep = ms => new Promise(r => setTimeout(r, ms));

const LOGIN_URL = 'https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F';
const SWITCH_URL = 'https://accounts.google.com/AccountChooser?service=youtube&continue=https%3A%2F%2Fwww.youtube.com%2F';

function browserCandidates() {
  const home = process.env.HOME || process.env.USERPROFILE || '';
  const local = process.env.LOCALAPPDATA || path.join(home, 'AppData', 'Local');
  const pf = [process.env.ProgramFiles, process.env['ProgramFiles(x86)']].filter(Boolean);
  if (process.platform === 'darwin') {
    return [
      '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      '/Applications/Chromium.app/Contents/MacOS/Chromium',
      '/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge',
      '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser',
    ];
  }
  if (process.platform === 'win32') {
    return [
      ...pf.map(b => path.join(b, 'Google\\Chrome\\Application\\chrome.exe')),
      ...pf.map(b => path.join(b, 'Microsoft\\Edge\\Application\\msedge.exe')),
      ...pf.map(b => path.join(b, 'BraveSoftware\\Brave-Browser\\Application\\brave.exe')),
      path.join(local, 'Chromium\\Application\\chrome.exe'),
    ];
  }
  return [
    '/usr/bin/google-chrome-stable',
    '/usr/bin/google-chrome',
    '/usr/bin/chromium',
    '/usr/bin/chromium-browser',
    '/usr/bin/microsoft-edge',
    '/usr/bin/brave-browser',
    '/snap/bin/chromium',
  ];
}

function isExecutable(file) {
  try { fs.accessSync(file, fs.constants.X_OK); return true; }
  catch { return false; }
}

export function findBrowser() {
  const explicit = String(process.env.YOUTUBE_BROWSER || '').trim();
  if (explicit) return isExecutable(explicit) ? explicit : null;
  return browserCandidates().find(isExecutable) || null;
}

/** Minimal zero-dependency CDP client used solely during one-time browser login. */
class MinimalCdp {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.nextId = 1;
    this.pending = new Map();
    this.ws = null;
  }

  open() {
    if (typeof WebSocket !== 'function') {
      fail('deps', '当前 Node.js 缺少内置 WebSocket（需要 Node.js 22+）',
        '升级 Node.js，或改用 --cookies <cookies.txt> / --from-browser firefox 导入登录态', { needHuman: true });
    }
    return new Promise((resolve, reject) => {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      const timer = setTimeout(() => reject(new Error('登录浏览器连接超时')), 8000);
      ws.addEventListener('open', () => { clearTimeout(timer); resolve(); });
      ws.addEventListener('error', () => { clearTimeout(timer); reject(new Error('登录浏览器连接失败')); });
      ws.addEventListener('message', (ev) => {
        let msg;
        try { msg = JSON.parse(ev.data); } catch { return; }
        if (!msg.id) return;
        const entry = this.pending.get(msg.id);
        if (!entry) return;
        this.pending.delete(msg.id);
        clearTimeout(entry.timer);
        if (msg.error) entry.reject(new Error(msg.error.message || 'CDP error'));
        else entry.resolve(msg.result ?? {});
      });
    });
  }

  send(method, params = {}, timeoutMs = 8000) {
    return new Promise((resolve, reject) => {
      const id = this.nextId++;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP ${method} timeout`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  close() {
    for (const entry of this.pending.values()) clearTimeout(entry.timer);
    this.pending.clear();
    try { this.ws?.close(); } catch {}
  }
}

async function fetchJson(url, timeoutMs = 2500) {
  const res = await fetch(url, { signal: AbortSignal.timeout(timeoutMs) });
  if (!res.ok) return null;
  return res.json();
}

async function waitForDevToolsPort(profile, child, timeoutMs = 20000) {
  const portFile = path.join(profile, 'DevToolsActivePort');
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (child.exitCode !== null || child.signalCode !== null) return null;
    try {
      const lines = fs.readFileSync(portFile, 'utf8').trim().split(/\r?\n/);
      const port = Number(lines[0]);
      if (port > 0) {
        const ver = await fetchJson(`http://127.0.0.1:${port}/json/version`, 2000);
        if (ver?.webSocketDebuggerUrl) return { port, version: ver };
      }
    } catch {}
    await sleep(250);
  }
  return null;
}

async function closeLoginBrowser(browserWsUrl, child) {
  if (browserWsUrl) {
    const b = new MinimalCdp(browserWsUrl);
    try {
      await b.open();
      await b.send('Browser.close', {}, 3000).catch(() => {});
    } catch {}
    finally { b.close(); }
  }
  const deadline = Date.now() + 4000;
  while (Date.now() < deadline && child.exitCode === null && child.signalCode === null) {
    await sleep(150);
  }
  if (child.exitCode === null && child.signalCode === null) {
    try { child.kill('SIGTERM'); } catch {}
    await sleep(400);
  }
  if (child.exitCode === null && child.signalCode === null) {
    try { child.kill('SIGKILL'); } catch {}
  }
}

/** Validate candidate auth cookies over pure direct HTTP, enrich ytcfg, and persist auth.json. */
async function verifyAndSaveAuth(candidate, { source, timeout = 25000 } = {}) {
  if (!hasAuthCookies(candidate)) {
    fail('auth', '导入的 Cookie 中缺少 YouTube 登录凭据（SAPISID）',
      `请确认已登录 youtube.com 后再导出，或运行 ${LOGIN_HINT}`, { needHuman: true });
  }
  const s = await session({ authOverride: candidate, timeout: Math.min(timeout, 25000) });
  // Enrich sessionIndex / delegatedSessionId / clientVersion from YouTube homepage when missing.
  let enriched = { ...candidate };
  if (!enriched.clientVersion || !enriched.visitorData) {
    try {
      const home = await s.page('/', { retry: false });
      if (home?.cfg) {
        enriched = {
          ...enriched,
          clientVersion: home.cfg.clientVersion || enriched.clientVersion || '',
          visitorData: home.cfg.visitorData || enriched.visitorData || '',
          sessionIndex: home.cfg.sessionIndex || enriched.sessionIndex || '0',
          delegatedSessionId: home.cfg.delegatedSessionId || enriched.delegatedSessionId || '',
        };
      }
    } catch { /* non-fatal; account_menu below is the authoritative check */ }
  }
  const s2 = await session({ authOverride: enriched, timeout: Math.min(timeout, 25000) });
  const raw = await s2.request('account/account_menu', {}, { requireAuth: true });
  const acc = account(raw);
  if (!acc.signed_in) {
    fail('auth', 'YouTube 未接受该 Cookie 会话，请重新登录', LOGIN_HINT, { needHuman: true });
  }
  saveAuth({ ...enriched, account: acc, source });
  return { ...acc, auth_source: source };
}

/** Run one-time isolated browser login, capture cookies, and immediately close the browser. */
async function interactiveBrowserLogin({ switchAccount = false, timeout = 180000 } = {}) {
  const exe = findBrowser();
  if (!exe) {
    fail('deps', '未找到 Chrome / Edge / Brave / Chromium，无法打开一次性登录窗口',
      '安装 Chrome/Chromium，或用 --cookies <cookies.txt> / --from-browser firefox 导入登录态', { needHuman: true });
  }
  const profile = loginProfileDir();
  fs.mkdirSync(profile, { recursive: true, mode: 0o700 });
  const portFile = path.join(profile, 'DevToolsActivePort');
  try { fs.rmSync(portFile, { force: true }); } catch {}

  const startUrl = switchAccount ? SWITCH_URL : LOGIN_URL;
  const args = [
    `--user-data-dir=${profile}`,
    '--remote-debugging-port=0',
    '--remote-allow-origins=*',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-features=Translate,TranslateUI',
    '--new-window',
    startUrl,
  ];
  const child = spawn(exe, args, { stdio: 'ignore' });
  let browserWsUrl = '';
  try {
    const ready = await waitForDevToolsPort(profile, child, 20000);
    if (!ready) {
      fail('deps', '一次性登录浏览器启动失败或被提前关闭', LOGIN_HINT, { needHuman: true });
    }
    const { port, version } = ready;
    browserWsUrl = version.webSocketDebuggerUrl;
    const ua = version['User-Agent'] || '';

    const deadline = Date.now() + timeout;
    let captured = null;
    while (Date.now() < deadline) {
      if (child.exitCode !== null || child.signalCode !== null) {
        fail('auth', '登录窗口在完成登录前已关闭', LOGIN_HINT, { needHuman: true });
      }
      let targets = [];
      try { targets = (await fetchJson(`http://127.0.0.1:${port}/json/list`, 2000)) || []; }
      catch { targets = []; }

      const ytPage = targets.find(t => t.type === 'page' && /^https:\/\/(?:www\.|m\.)?youtube\.com\//.test(t.url || ''));
      if (ytPage?.webSocketDebuggerUrl) {
        const pageCdp = new MinimalCdp(ytPage.webSocketDebuggerUrl);
        try {
          await pageCdp.open();
          const evalRes = await pageCdp.send('Runtime.evaluate', {
            expression: `(() => {
              if (!window.ytcfg?.get) return null;
              return {
                loggedIn: !!ytcfg.get('LOGGED_IN'),
                sessionIndex: String(ytcfg.get('SESSION_INDEX') ?? 0),
                delegatedSessionId: String(ytcfg.get('DELEGATED_SESSION_ID') || ''),
                clientVersion: String(ytcfg.get('INNERTUBE_CLIENT_VERSION') || ''),
                visitorData: String(ytcfg.get('VISITOR_DATA') || ''),
                ua: navigator.userAgent || ''
              };
            })()`,
            returnByValue: true,
          }, 4000);
          const info = evalRes?.result?.value;
          if (info?.loggedIn) {
            const cookieRes = await pageCdp.send('Network.getCookies', {
              urls: [ORIGIN, 'https://youtube.com', 'https://accounts.google.com', 'https://google.com'],
            }, 5000);
            const rawCookies = cookieRes?.cookies || [];
            const cookies = {};
            const cookieMeta = {};
            for (const c of rawCookies) {
              if (!c.name || !c.domain) continue;
              const domain = c.domain.startsWith('.') ? c.domain : `.${c.domain}`;
              if (cookies[c.name] !== undefined && cookieMeta[c.name]?.domain?.includes('youtube.com') && !domain.includes('youtube.com')) {
                continue;
              }
              cookies[c.name] = c.value || '';
              cookieMeta[c.name] = {
                domain,
                path: c.path || '/',
                secure: Boolean(c.secure),
                expires: Number.isFinite(c.expires) && c.expires > 0 ? Math.floor(c.expires) : 0,
              };
            }
            if (hasAuthCookies({ cookies })) {
              captured = {
                cookies,
                cookieMeta,
                ua: info.ua || ua,
                sessionIndex: info.sessionIndex || '0',
                delegatedSessionId: info.delegatedSessionId || '',
                clientVersion: info.clientVersion || '',
                visitorData: info.visitorData || '',
              };
              break;
            }
          }
        } catch { /* page may be mid-navigation */ }
        finally { pageCdp.close(); }
      }
      await sleep(1000);
    }

    if (!captured) {
      fail('timeout', `等待 YouTube 登录超时（${Math.round(timeout / 1000)} 秒）`, LOGIN_HINT, { needHuman: true });
    }

    // Close the browser IMMEDIATELY before returning so zero browser remains open.
    await closeLoginBrowser(browserWsUrl, child);
    browserWsUrl = '';
    return verifyAndSaveAuth(captured, { source: 'login-browser', timeout: 25000 });
  } finally {
    await closeLoginBrowser(browserWsUrl, child);
  }
}

/**
 * Authenticate YouTube and persist 0600 auth.json.
 * Supports:
 * - Reusing existing valid auth.json (zero browser)
 * - --cookies <file> (Netscape cookies.txt, zero browser)
 * - --cookie "<header>" (raw Cookie header, zero browser)
 * - --from-browser <chrome|edge|brave|firefox|cdp> (zero browser window)
 * - Default isolated one-time browser login (auto-closes on completion)
 */
export async function login({
  timeout = 180000,
  cookiesFile = '',
  cookieHeader = '',
  fromBrowser = '',
  profile = '',
  switchAccount = false,
  force = false,
} = {}) {
  if (cookiesFile) {
    if (!fs.existsSync(cookiesFile)) fail('notfound', `Cookie 文件不存在：${cookiesFile}`, LOGIN_HINT);
    const parsed = parseNetscapeCookies(fs.readFileSync(cookiesFile, 'utf8'));
    return verifyAndSaveAuth(parsed, { source: 'cookies-file', timeout });
  }
  if (cookieHeader) {
    const parsed = parseCookieHeader(cookieHeader);
    return verifyAndSaveAuth(parsed, { source: 'cookie-header', timeout });
  }
  if (fromBrowser) {
    const imported = readBrowserCookies({ browser: fromBrowser, profile });
    return verifyAndSaveAuth(imported, { source: `browser:${imported.browser}`, timeout });
  }

  // Reuse an already-valid local auth.json without opening any browser.
  if (!switchAccount && !force) {
    const existing = loadAuth();
    if (hasAuthCookies(existing)) {
      try {
        const s = await session({ timeout: Math.min(timeout, 25000) });
        const acc = account(await s.request('account/account_menu', {}, { requireAuth: true }));
        if (acc.signed_in) {
          saveAuth({ ...existing, account: acc });
          return { ...acc, auth_source: existing.source || 'stored' };
        }
      } catch { /* stored session expired or invalid -> proceed to fresh login */ }
    }
  }

  return interactiveBrowserLogin({ switchAccount, timeout });
}

/** Clear local auth.json and isolated login-browser session cookies without launching a browser. */
export async function signOut() {
  const existed = clearAuth();
  const profile = loginProfileDir();
  if (fs.existsSync(profile)) {
    for (const rel of ['Default/Network/Cookies', 'Default/Network/Cookies-journal', 'Default/Cookies', 'Default/Cookies-journal']) {
      try { fs.rmSync(path.join(profile, rel), { force: true }); } catch {}
    }
  }
  return { signed_in: false, state: existed ? 'signed-out' : 'already-out' };
}
