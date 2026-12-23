// Optional external notification helper: invokes a user-configured CLI
// (ETAF_NOTIFY_CLI) over direct or standard HTTP(S)_PROXY routes and returns
// {sent, reason, via} without throwing.
import { existsSync, mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import process from 'node:process';
import { spawnSync } from 'node:child_process';

export const DEFAULT_PROXY = '';
const PROXY_KEYS = ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy'];
const NO_PROXY_KEYS = ['NO_PROXY', 'no_proxy'];
const ROUTE_TTL_MS = 15 * 60 * 1000;

export function configDirOf() {
  if (process.env.ETAF_CONFIG_HOME) return process.env.ETAF_CONFIG_HOME;
  const base = process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config');
  return path.join(base, 'etaf');
}

export function stateDirOf() {
  if (process.env.ETAF_STATE_HOME) return process.env.ETAF_STATE_HOME;
  if (process.env.ETAF_DATA_HOME) return process.env.ETAF_DATA_HOME;
  const base = process.env.XDG_STATE_HOME
    || process.env.XDG_DATA_HOME
    || path.join(os.homedir(), '.local', 'state');
  return path.join(base, 'etaf');
}

export function notifyCliPath(configDir = configDirOf()) {
  if (process.env.ETAF_NOTIFY_CLI) return process.env.ETAF_NOTIFY_CLI;
  return path.join(configDir, 'notify-cli.mjs');
}

export function proxyOf(explicit = '') {
  return explicit
    || process.env.ETAF_NOTIFY_PROXY
    || process.env.HTTPS_PROXY
    || process.env.https_proxy
    || process.env.HTTP_PROXY
    || process.env.http_proxy
    || process.env.ALL_PROXY
    || process.env.all_proxy
    || DEFAULT_PROXY;
}

/** 路线缓存：上次哪条路推成功了，下次先试它。文件坏了就当没有。 */
function routeCacheFile(stateDir) {
  return path.join(stateDir, 'notify-route.json');
}

function readCachedRoute(stateDir) {
  try {
    const raw = JSON.parse(readFileSync(routeCacheFile(stateDir), 'utf8'));
    if (!raw?.route || !raw?.at) return null;
    if (Date.now() - Date.parse(raw.at) > ROUTE_TTL_MS) return null;
    return raw.route;
  } catch {
    return null;
  }
}

function writeCachedRoute(stateDir, route, proxy) {
  try {
    const file = routeCacheFile(stateDir);
    mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
    writeFileSync(file, `${JSON.stringify({ route, proxy, at: new Date().toISOString() })}\n`, { mode: 0o600 });
  } catch { /* 缓存写不进去不影响推送 */ }
}

/**
 * 构造给子进程的环境：先清掉所有代理变量（含小写），再按路线设置。
 * 用独立 env 而不是改 process.env —— 调用方的环境不该被我们污染。
 */
export function envForRoute(route, proxy) {
  const env = { ...process.env };
  for (const key of [...PROXY_KEYS, ...NO_PROXY_KEYS]) delete env[key];
  if (route === 'proxy' && proxy) {
    env.HTTP_PROXY = proxy;
    env.http_proxy = proxy;
    env.HTTPS_PROXY = proxy;
    env.https_proxy = proxy;
    env.NO_PROXY = 'localhost,127.0.0.1';
    env.no_proxy = 'localhost,127.0.0.1';
  } else {
    env.NO_PROXY = '*';
    env.no_proxy = '*';
  }
  return env;
}

/**
 * @param {{title: string, body: string, group?: string, stateDir?: string, configDir?: string, cli?: string,
 *          timeoutMs?: number, proxy?: string, routes?: string[]}} message
 * @returns {{sent: boolean, via?: string, reason?: string}}
 */
export function notify({
  title,
  body,
  group = '',
  stateDir = stateDirOf(),
  configDir = configDirOf(),
  cli = '',
  timeoutMs = 30000,
  proxy = '',
  routes,
} = {}) {
  const target = cli || notifyCliPath(configDir);
  if (!existsSync(target)) return { sent: false, reason: `推送入口不存在: ${target}` };
  const resolvedProxy = proxyOf(proxy);
  const cached = routes ? null : readCachedRoute(stateDir);
  const defaultOrder = resolvedProxy
    ? (cached === 'proxy' ? ['proxy', 'direct'] : ['direct', 'proxy'])
    : ['direct'];
  const order = routes ?? defaultOrder;

  let last = { sent: false, reason: '未尝试' };
  for (const [index, route] of order.entries()) {
    if (!['direct', 'proxy'].includes(route)) return { sent: false, reason: `未知路线 ${route}` };
    if (route === 'proxy' && !resolvedProxy) continue;
    const budget = index === 0 && !cached ? Math.min(timeoutMs, 15000) : timeoutMs;
    const result = runNotify(target, { title, body, group, timeoutMs: budget, env: envForRoute(route, resolvedProxy) });
    if (result.sent) {
      if (!routes) writeCachedRoute(stateDir, route, route === 'proxy' ? resolvedProxy : '');
      return { ...result, via: route === 'proxy' ? `proxy ${resolvedProxy}` : 'direct' };
    }
    last = { ...result, via: route };
  }
  return last;
}

function runNotify(cli, { title, body, group, timeoutMs, env }) {
  const result = spawnSync(process.execPath, [cli, 'send'], {
    input: JSON.stringify({ title, body: String(body).slice(0, 2900), ...(group ? { group } : {}) }),
    encoding: 'utf8',
    timeout: timeoutMs,
    env,
  });
  return result.status === 0
    ? { sent: true }
    : { sent: false, reason: (result.stderr || result.stdout || '推送失败').trim().slice(0, 200) };
}
