// Zero-dependency proxy-aware HTTP/HTTPS transport and route probing.
// Supports direct connections, HTTP/HTTPS CONNECT proxies, and SOCKS5 proxies,
// plus gzip/deflate/brotli decompression and Set-Cookie extraction.
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import tls from 'node:tls';
import zlib from 'node:zlib';
import { loadRoute, saveRoute } from './store.mjs';
import { fail, ACCOUNT_HINT } from './runtime.mjs';

const ROUTE_TTL_MS = 10 * 60 * 1000;
const MAX_REDIRECTS = 5;

export const DEFAULT_UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36';

export function apiBaseUrl() {
  return (process.env.YOUTUBE_API_BASE || '').replace(/\/+$/, '');
}

/** Open a TCP/TLS tunnel via an HTTP CONNECT proxy. */
function openHttpConnectTunnel(proxyUrl, targetHost, targetPort, timeoutMs) {
  return new Promise((resolve, reject) => {
    const u = new URL(proxyUrl);
    const mod = u.protocol === 'https:' ? https : http;
    const headers = { Host: `${targetHost}:${targetPort}` };
    if (u.username || u.password) {
      const cred = Buffer.from(`${decodeURIComponent(u.username)}:${decodeURIComponent(u.password)}`).toString('base64');
      headers['Proxy-Authorization'] = `Basic ${cred}`;
    }
    const req = mod.request({
      host: u.hostname,
      port: Number(u.port) || (u.protocol === 'https:' ? 443 : 80),
      method: 'CONNECT',
      path: `${targetHost}:${targetPort}`,
      headers,
      timeout: timeoutMs,
    });
    req.on('connect', (res, socket) => {
      if (res.statusCode !== 200) {
        socket.destroy();
        reject(new Error(`Proxy CONNECT HTTP ${res.statusCode}`));
        return;
      }
      resolve(socket);
    });
    req.on('timeout', () => {
      req.destroy(Object.assign(new Error('Proxy CONNECT timeout'), { code: 'ETIMEDOUT' }));
    });
    req.on('error', reject);
    req.end();
  });
}

/** Open a TCP tunnel via a SOCKS5/SOCKS5H proxy (RFC 1928, domain-name ATYP 0x03). */
function openSocks5Tunnel(proxyUrl, targetHost, targetPort, timeoutMs) {
  return new Promise((resolve, reject) => {
    const u = new URL(proxyUrl);
    const socket = net.connect({
      host: u.hostname,
      port: Number(u.port) || 1080,
    });
    const timer = setTimeout(() => {
      socket.destroy(Object.assign(new Error('SOCKS5 timeout'), { code: 'ETIMEDOUT' }));
    }, timeoutMs);
    const done = (err) => {
      clearTimeout(timer);
      socket.removeAllListeners('data');
      socket.removeAllListeners('error');
      if (err) { socket.destroy(); reject(err); }
      else resolve(socket);
    };
    socket.on('error', done);
    let stage = 0;
    let buf = Buffer.alloc(0);
    socket.on('connect', () => {
      // Greeting: VER=5, NMETHODS=1, NO AUTH=0
      socket.write(Buffer.from([0x05, 0x01, 0x00]));
    });
    socket.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (stage === 0) {
        if (buf.length < 2) return;
        if (buf[0] !== 0x05 || buf[1] !== 0x00) {
          done(new Error('SOCKS5 handshake rejected'));
          return;
        }
        buf = buf.subarray(2);
        stage = 1;
        const hostBuf = Buffer.from(targetHost, 'utf8');
        if (hostBuf.length > 255) { done(new Error('SOCKS5 hostname too long')); return; }
        const portBuf = Buffer.alloc(2);
        portBuf.writeUInt16BE(targetPort, 0);
        socket.write(Buffer.concat([Buffer.from([0x05, 0x01, 0x00, 0x03, hostBuf.length]), hostBuf, portBuf]));
        return;
      }
      if (stage === 1) {
        if (buf.length < 4) return;
        if (buf[0] !== 0x05 || buf[1] !== 0x00) {
          done(new Error(`SOCKS5 connect failed (rep=${buf[1]})`));
          return;
        }
        const atyp = buf[3];
        let need = 4;
        if (atyp === 1) need += 4 + 2;
        else if (atyp === 4) need += 16 + 2;
        else if (atyp === 3) {
          if (buf.length < 5) return;
          need += 1 + buf[4] + 2;
        } else {
          done(new Error(`SOCKS5 unknown ATYP ${atyp}`));
          return;
        }
        if (buf.length < need) return;
        done(null);
      }
    });
  });
}

function decompressBody(buffer, encoding) {
  const enc = String(encoding || '').toLowerCase().trim();
  if (!buffer.length || !enc || enc === 'identity') return buffer;
  if (enc === 'gzip' || enc === 'x-gzip') return zlib.gunzipSync(buffer);
  if (enc === 'br') return zlib.brotliDecompressSync(buffer);
  if (enc === 'deflate') {
    try { return zlib.inflateSync(buffer); }
    catch { return zlib.inflateRawSync(buffer); }
  }
  return buffer;
}

function singleRequest(urlStr, { method = 'GET', headers = {}, body = null, proxy = '', timeoutMs = 20000 } = {}) {
  return new Promise(async (resolve, reject) => {
    const target = new URL(urlStr);
    const isHttps = target.protocol === 'https:';
    const targetPort = Number(target.port) || (isHttps ? 443 : 80);
    const bodyBuf = body == null ? null : (Buffer.isBuffer(body) ? body : Buffer.from(String(body), 'utf8'));
    const reqHeaders = {
      'Accept-Encoding': 'gzip, deflate, br',
      ...headers,
    };
    if (bodyBuf && !Object.keys(reqHeaders).some(k => k.toLowerCase() === 'content-length')) {
      reqHeaders['Content-Length'] = String(bodyBuf.length);
    }

    let settled = false;
    let req = null;
    let rawSocket = null;
    const finish = (err, value) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (err) {
        try { req?.destroy(); } catch {}
        try { rawSocket?.destroy(); } catch {}
        reject(err);
      } else {
        resolve(value);
      }
    };
    const timer = setTimeout(() => {
      finish(Object.assign(new Error(`HTTP timeout (${Math.round(timeoutMs / 1000)}s)`), { code: 'ETIMEDOUT', name: 'TimeoutError' }));
    }, timeoutMs);

    try {
      const options = {
        method,
        headers: reqHeaders,
        host: target.hostname,
        port: targetPort,
        path: `${target.pathname}${target.search}`,
      };

      let mod = isHttps ? https : http;
      if (proxy) {
        const pu = new URL(proxy);
        if (pu.protocol === 'socks5:' || pu.protocol === 'socks5h:') {
          const tun = await openSocks5Tunnel(proxy, target.hostname, targetPort, timeoutMs);
          rawSocket = isHttps ? tls.connect({ socket: tun, servername: target.hostname }) : tun;
          options.createConnection = () => rawSocket;
          options.agent = false;
        } else if (isHttps) {
          const tun = await openHttpConnectTunnel(proxy, target.hostname, targetPort, timeoutMs);
          rawSocket = tls.connect({ socket: tun, servername: target.hostname });
          options.createConnection = () => rawSocket;
          options.agent = false;
        } else {
          // Plain HTTP through an HTTP proxy uses absolute-form request target.
          mod = pu.protocol === 'https:' ? https : http;
          options.host = pu.hostname;
          options.port = Number(pu.port) || (pu.protocol === 'https:' ? 443 : 80);
          options.path = urlStr;
          reqHeaders.Host = target.host;
          if (pu.username || pu.password) {
            const cred = Buffer.from(`${decodeURIComponent(pu.username)}:${decodeURIComponent(pu.password)}`).toString('base64');
            reqHeaders['Proxy-Authorization'] = `Basic ${cred}`;
          }
        }
      }

      req = mod.request(options, (res) => {
        const chunks = [];
        let total = 0;
        res.on('data', (chunk) => {
          total += chunk.length;
          if (total > 32 * 1024 * 1024) {
            finish(new Error('Response exceeded 32 MiB limit'));
            return;
          }
          chunks.push(chunk);
        });
        res.on('end', () => {
          try {
            const raw = Buffer.concat(chunks);
            const decoded = decompressBody(raw, res.headers['content-encoding']);
            const setCookies = Array.isArray(res.headers['set-cookie'])
              ? res.headers['set-cookie']
              : (res.headers['set-cookie'] ? [res.headers['set-cookie']] : []);
            finish(null, {
              status: res.statusCode || 0,
              headers: res.headers,
              setCookies,
              body: decoded.toString('utf8'),
              url: urlStr,
            });
          } catch (error) {
            finish(error);
          }
        });
        res.on('error', finish);
      });
      req.on('error', finish);
      if (bodyBuf) req.write(bodyBuf);
      req.end();
    } catch (error) {
      finish(error);
    }
  });
}

/** Perform an HTTP/HTTPS request with optional redirect following and Set-Cookie aggregation. */
export async function httpRequest(urlStr, opts = {}) {
  const { followRedirects = true } = opts;
  let currentUrl = urlStr;
  let method = opts.method || 'GET';
  let body = opts.body ?? null;
  const allSetCookies = [];
  for (let hop = 0; hop <= MAX_REDIRECTS; hop += 1) {
    const res = await singleRequest(currentUrl, { ...opts, method, body });
    allSetCookies.push(...res.setCookies);
    if (followRedirects && [301, 302, 303, 307, 308].includes(res.status) && res.headers.location) {
      const next = new URL(res.headers.location, currentUrl).toString();
      if (res.status === 303 || ((res.status === 301 || res.status === 302) && method === 'POST')) {
        method = 'GET';
        body = null;
      }
      currentUrl = next;
      continue;
    }
    return { ...res, setCookies: allSetCookies, url: currentUrl };
  }
  throw new Error('Too many redirects');
}

/** Probe and cache a working network route to YouTube (direct vs local proxy). */
export async function chooseRoute(exclude = undefined) {
  if (apiBaseUrl()) return '';
  const saved = loadRoute();
  if (saved && typeof saved.at === 'number' && Date.now() - saved.at < ROUTE_TTL_MS && saved.proxy !== exclude) {
    return saved.proxy || '';
  }
  const candidates = [...new Set([
    '',
    process.env.ETAF_YOUTUBE_PROXY,
    process.env.HTTPS_PROXY,
    process.env.https_proxy,
    process.env.HTTP_PROXY,
    process.env.http_proxy,
    process.env.ALL_PROXY,
    process.env.all_proxy,
  ].filter(x => x !== undefined && x !== exclude))];

  for (const proxy of candidates) {
    try {
      const res = await httpRequest('https://www.youtube.com/generate_204', {
        method: 'GET',
        headers: { 'User-Agent': DEFAULT_UA },
        proxy,
        timeoutMs: 5500,
        followRedirects: false,
      });
      if (res.status >= 200 && res.status < 400) {
        saveRoute(proxy);
        return proxy;
      }
    } catch { /* try next candidate */ }
  }
  fail('external', '直连与本机代理均无法完成 YouTube TLS 请求', ACCOUNT_HINT);
}

export function isTransportError(error) {
  const code = error?.code || '';
  const msg = String(error?.message || '');
  return ['ECONNREFUSED', 'ECONNRESET', 'ETIMEDOUT', 'EHOSTUNREACH', 'ENETUNREACH', 'ENOTFOUND', 'EAI_AGAIN', 'EPIPE', 'ERR_TLS_CERT_ALTNAME_INVALID'].includes(code)
    || /timeout|timed out|socket hang up|TLS|SSL|Proxy CONNECT|SOCKS5|ECONN|ENOTFOUND/i.test(msg);
}

export function isTimeoutError(error) {
  return error?.name === 'TimeoutError' || error?.code === 'ETIMEDOUT' || /timeout|timed out/i.test(String(error?.message || ''));
}
