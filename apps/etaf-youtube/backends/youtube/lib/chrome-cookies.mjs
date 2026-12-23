// Cookie import helpers: Netscape cookies.txt, raw Cookie headers, Firefox SQLite
// (cross-platform, unencrypted), and macOS Chromium-family Keychain decryption.
import { execFileSync } from 'node:child_process';
import { createDecipheriv, pbkdf2Sync } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fail, LOGIN_HINT } from './runtime.mjs';
import { loginProfileDir } from './store.mjs';

const HOME = os.homedir();
const ALLOWED_DOMAINS = ['youtube.com', 'google.com'];

function isAllowedHost(host) {
  const h = String(host || '').toLowerCase().replace(/^\./, '');
  return ALLOWED_DOMAINS.some(d => h === d || h.endsWith(`.${d}`));
}

/** Parse a standard Netscape cookies.txt file (including #HttpOnly_ entries). */
export function parseNetscapeCookies(text) {
  const cookies = {};
  const cookieMeta = {};
  for (const rawLine of String(text || '').split(/\r?\n/)) {
    let line = rawLine.trim();
    if (!line) continue;
    if (line.startsWith('#HttpOnly_')) line = line.slice('#HttpOnly_'.length);
    else if (line.startsWith('#')) continue;
    const cols = line.split('\t');
    if (cols.length < 7) continue;
    const [rawDomain, , cookiePath, secureRaw, expiresRaw, name, ...rest] = cols;
    const value = rest.join('\t');
    if (!name || !isAllowedHost(rawDomain)) continue;
    const expires = Number(expiresRaw) || 0;
    if (expires > 0 && expires < Math.floor(Date.now() / 1000)) continue;
    const domain = rawDomain.startsWith('.') ? rawDomain : `.${rawDomain}`;
    // Prefer youtube.com entries over google.com when the same cookie name appears twice.
    if (cookies[name] !== undefined && cookieMeta[name]?.domain?.includes('youtube.com') && !domain.includes('youtube.com')) {
      continue;
    }
    cookies[name] = value;
    cookieMeta[name] = {
      domain,
      path: cookiePath || '/',
      secure: String(secureRaw).toUpperCase() === 'TRUE',
      expires,
    };
  }
  return { cookies, cookieMeta };
}

/** Parse a raw HTTP Cookie header string ("SAPISID=...; SID=..."). */
export function parseCookieHeader(header) {
  const cookies = {};
  const cookieMeta = {};
  const cleaned = String(header || '').trim().replace(/^cookie:\s*/i, '');
  for (const part of cleaned.split(';')) {
    const idx = part.indexOf('=');
    if (idx <= 0) continue;
    const name = part.slice(0, idx).trim();
    const value = part.slice(idx + 1).trim();
    if (!name) continue;
    cookies[name] = value;
    cookieMeta[name] = {
      domain: '.youtube.com',
      path: '/',
      secure: name.startsWith('__Secure-') || name.startsWith('__Host-'),
      expires: 0,
    };
  }
  return { cookies, cookieMeta };
}

function copyDbToTemp(dbPath, prefix) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  const tmp = path.join(dir, path.basename(dbPath));
  fs.copyFileSync(dbPath, tmp);
  for (const suffix of ['-wal', '-shm']) {
    if (fs.existsSync(dbPath + suffix)) {
      try { fs.copyFileSync(dbPath + suffix, tmp + suffix); } catch {}
    }
  }
  return tmp;
}

function firefoxProfileDirs() {
  const roots = [];
  if (process.platform === 'darwin') {
    roots.push(path.join(HOME, 'Library/Application Support/Firefox/Profiles'));
  } else if (process.platform === 'win32') {
    const appData = process.env.APPDATA || path.join(HOME, 'AppData', 'Roaming');
    roots.push(path.join(appData, 'Mozilla', 'Firefox', 'Profiles'));
  } else {
    roots.push(path.join(HOME, '.mozilla/firefox'));
    roots.push(path.join(HOME, 'snap/firefox/common/.mozilla/firefox'));
  }
  const out = [];
  for (const root of roots) {
    if (!fs.existsSync(root)) continue;
    for (const entry of fs.readdirSync(root, { withFileTypes: true })) {
      if (!entry.isDirectory()) continue;
      const dbPath = path.join(root, entry.name, 'cookies.sqlite');
      if (fs.existsSync(dbPath)) out.push({ profile: entry.name, dbPath });
    }
  }
  // Prefer default-release profiles first.
  return out.sort((a, b) => Number(b.profile.includes('default-release')) - Number(a.profile.includes('default-release')));
}

/** Read YouTube/Google cookies from Firefox cookies.sqlite (unencrypted, cross-platform). */
export function readFirefoxCookies({ profile = '' } = {}) {
  const candidates = firefoxProfileDirs();
  const target = profile
    ? candidates.find(x => x.profile === profile || x.profile.includes(profile))
    : candidates[0];
  if (!target) {
    fail('notfound', '未找到 Firefox Cookie 数据库', `确认 Firefox 已登录 YouTube，或改用 ${LOGIN_HINT}`);
  }
  const tmp = copyDbToTemp(target.dbPath, 'etaf-yt-ff-');
  let rows;
  try {
    const raw = execFileSync('sqlite3', [
      '-json', tmp,
      `select name, host, path, value, expiry, isSecure from moz_cookies where host like '%youtube.com' or host like '%google.com' order by case when host like '%youtube.com' then 0 else 1 end, length(host) desc;`,
    ], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    rows = JSON.parse(raw || '[]');
  } catch (error) {
    fail('deps', `读取 Firefox Cookie 失败：${String(error.stderr ?? error.message).trim().slice(0, 200)}`, '确认 sqlite3 已安装');
  } finally {
    fs.rmSync(path.dirname(tmp), { recursive: true, force: true });
  }
  const cookies = {};
  const cookieMeta = {};
  const now = Math.floor(Date.now() / 1000);
  for (const row of rows) {
    if (!row.name || !isAllowedHost(row.host) || cookies[row.name] !== undefined) continue;
    const expires = Number(row.expiry) || 0;
    if (expires > 0 && expires < now) continue;
    const domain = row.host.startsWith('.') ? row.host : `.${row.host}`;
    cookies[row.name] = row.value || '';
    cookieMeta[row.name] = { domain, path: row.path || '/', secure: Boolean(row.isSecure), expires };
  }
  return { cookies, cookieMeta, browser: 'firefox', profile: target.profile };
}

const MAC_CHROMIUM_BROWSERS = [
  { id: 'chrome', label: 'Chrome', dir: () => path.join(HOME, 'Library/Application Support/Google/Chrome'), keychain: { service: 'Chrome Safe Storage', account: 'Chrome' } },
  { id: 'edge', label: 'Edge', dir: () => path.join(HOME, 'Library/Application Support/Microsoft Edge'), keychain: { service: 'Microsoft Edge Safe Storage', account: 'Microsoft Edge' } },
  { id: 'brave', label: 'Brave', dir: () => path.join(HOME, 'Library/Application Support/BraveSoftware/Brave-Browser'), keychain: { service: 'Brave Safe Storage', account: 'Brave' } },
  { id: 'cdp', label: 'Chromium-CDP', dir: () => process.env.ETAF_CHROME_CDP_DIR || loginProfileDir(), keychain: { service: 'Chrome Safe Storage', account: 'Chrome' } },
];

function chromiumProfiles(browserId) {
  const item = MAC_CHROMIUM_BROWSERS.find(x => x.id === browserId);
  const dir = item ? item.dir() : '';
  if (!item || !dir || !fs.existsSync(dir)) return [];
  let names = [];
  try {
    const state = JSON.parse(fs.readFileSync(path.join(dir, 'Local State'), 'utf8'));
    names = Object.keys(state?.profile?.info_cache ?? {});
  } catch {}
  if (!names.length) names = ['Default', 'Profile 1', 'Profile 2', 'Profile 3'];
  const out = [];
  for (const name of names) {
    const dbPath = ['Network/Cookies', 'Cookies'].map(rel => path.join(dir, name, rel)).find(p => fs.existsSync(p));
    if (dbPath) out.push({ item, profile: name, dbPath });
  }
  return out;
}

function decryptMacChromiumCookie(buf, key) {
  const head = buf.subarray(0, 3).toString('latin1');
  if (head !== 'v10' && head !== 'v11') return buf.toString('utf8');
  const decipher = createDecipheriv('aes-128-cbc', key, Buffer.alloc(16, ' '));
  const plain = Buffer.concat([decipher.update(buf.subarray(3)), decipher.final()]);
  // Modern macOS Chromium prefixes decrypted cookie values with a 32-byte SHA-256 domain hash.
  return (plain.length > 32 ? plain.subarray(32) : plain).toString('utf8');
}

/** Read YouTube/Google cookies from macOS Chromium-family browsers via Keychain AES-128-CBC. */
export function readChromiumCookies({ browser = 'chrome', profile = '' } = {}) {
  const platform = process.env.YOUTUBE_TEST_PLATFORM || process.platform;
  if (platform !== 'darwin') {
    fail('platform', `从 ${browser} 直接解密 Cookie 目前仅支持 macOS（当前平台 ${platform}）`,
      `使用 --from-browser firefox、--cookies <cookies.txt>，或直接运行 ${LOGIN_HINT}`, { needHuman: true });
  }
  const candidates = chromiumProfiles(browser);
  const target = profile ? candidates.find(x => x.profile === profile) : candidates[0];
  if (!target) {
    fail('notfound', `未找到 ${browser} 的 Cookie 数据库`, `改用 ${LOGIN_HINT} 或 --cookies <cookies.txt>`);
  }
  let password = process.env.YOUTUBE_TEST_SAFE_STORAGE_PASSWORD || '';
  if (!password) {
    try {
      password = execFileSync('security', [
        'find-generic-password', '-w',
        '-s', target.item.keychain.service,
        '-a', target.item.keychain.account,
      ], { encoding: 'utf8' }).trim();
    } catch (error) {
      fail('deps', `无法读取钥匙串口令「${target.item.keychain.service}」：${String(error.stderr ?? error.message).trim().slice(0, 180)}`,
        `授权钥匙串访问，或改用 ${LOGIN_HINT}（独立登录窗，登完自动关闭）`, { needHuman: true });
    }
  }
  const key = pbkdf2Sync(password, 'saltysalt', 1003, 16, 'sha1');
  const tmp = copyDbToTemp(target.dbPath, 'etaf-yt-cr-');
  let rows;
  try {
    const raw = execFileSync('sqlite3', [
      '-json', tmp,
      `select name, host_key, path, value, hex(encrypted_value) as enc, is_secure, expires_utc from cookies where host_key like '%youtube.com' or host_key like '%google.com' order by case when host_key like '%youtube.com' then 0 else 1 end, length(host_key) desc;`,
    ], { encoding: 'utf8', maxBuffer: 32 * 1024 * 1024 });
    rows = JSON.parse(raw || '[]');
  } catch (error) {
    fail('deps', `读取 ${browser} Cookie 失败：${String(error.stderr ?? error.message).trim().slice(0, 200)}`, '确认 sqlite3 已安装');
  } finally {
    fs.rmSync(path.dirname(tmp), { recursive: true, force: true });
  }

  const cookies = {};
  const cookieMeta = {};
  const failed = [];
  for (const row of rows) {
    if (!row.name || !isAllowedHost(row.host_key) || cookies[row.name] !== undefined) continue;
    let value = row.value || '';
    if (!value && row.enc) {
      try { value = decryptMacChromiumCookie(Buffer.from(row.enc, 'hex'), key); }
      catch (err) { failed.push(`${row.name}: ${err.message}`); continue; }
    }
    if (!value) continue;
    const domain = row.host_key.startsWith('.') ? row.host_key : `.${row.host_key}`;
    // Chromium expires_utc is microseconds since 1601-01-01.
    const expUtc = Number(row.expires_utc) || 0;
    const expires = expUtc > 11644473600000000 ? Math.floor(expUtc / 1e6 - 11644473600) : 0;
    cookies[row.name] = value;
    cookieMeta[row.name] = { domain, path: row.path || '/', secure: Boolean(row.is_secure), expires };
  }
  if (!Object.keys(cookies).length && failed.length) {
    fail('auth', `无法解密 ${browser}/${target.profile} 的 ${failed.length} 条 Cookie（钥匙串密钥不匹配）`,
      `改用 --from-browser chrome、--from-browser firefox、--cookies <cookies.txt> 或 ${LOGIN_HINT}`, { needHuman: true });
  }
  return { cookies, cookieMeta, browser, profile: target.profile };
}

export function readBrowserCookies({ browser = 'chrome', profile = '' } = {}) {
  const b = String(browser || '').toLowerCase();
  if (b === 'firefox') return readFirefoxCookies({ profile });
  if (['chrome', 'edge', 'brave', 'cdp'].includes(b)) return readChromiumCookies({ browser: b, profile });
  fail('usage', `不支持的浏览器类型：${browser}（可选 chrome / edge / brave / firefox / cdp）`, LOGIN_HINT);
}
