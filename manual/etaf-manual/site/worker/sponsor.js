/**
 * Complete self-hosted sponsor product API for the etaf.top Cloudflare Worker:
 *   - One-time WeChat / Alipay submissions, confirmation & Telegram 1-click inline review
 *   - Monthly bank-card subscriptions via Creem (mainland-China friendly MoR)
 *     with HMAC-SHA256 webhook activation & cancellation
 *   - Passwordless supporter self-service (6-digit email OTP + magic link,
 *     cumulative contribution summary, non-disruptive external-link revision moderation)
 *   - Safe binary WebP/PNG avatar storage & serving (/api/sponsor/avatar/<id>.webp)
 *   - Dynamic supporter SVG badge (/api/sponsor/badge/<id>.svg)
 *   - Pre-paid invite links for private offline sponsors (/api/sponsor/invite*)
 *   - Maintainer admin overview, manual add, invite generator & revision review
 *
 * Kept free of `cloudflare:*` imports so Node's built-in test runner and
 * `node:sqlite` verify every route directly without mocks.
 */

import { hashClientIp } from "./router.js";

export const RATE_LIMIT_WINDOW_SEC = 600;
export const RATE_LIMIT_MAX_SUBMITS = 6;
export const ADMIN_AUTH_MAX_FAILURES = 10;
export const MIN_AMOUNT_CNY = 1;
export const MAX_AMOUNT_CNY = 100000;
export const MAX_AVATAR_BYTES = 262144;
export const MAGIC_CODE_TTL_SEC = 900;
export const MANAGE_SESSION_TTL_SEC = 86400;

const GITHUB_RESERVED_PATHS = new Set([
  "about", "account", "apps", "blog", "cli", "codespaces", "collections",
  "contact", "copilot", "customer-stories", "dashboard", "enterprise",
  "events", "explore", "features", "gist", "gitignore", "issues", "join",
  "login", " logos", "marketplace", "mobile", "new", "notifications", "orgs",
  "organizations", " packages", "pricing", "pulls", "readme", "search",
  "security", "session", "settings", "signup", "site", "sponsors", " team",
  " terms", "topics", "trending", "users", "watching",
]);

const ICON_CACHE = new Map();
const ICON_CACHE_MAX = 256;
const ICON_CACHE_TTL_MS = 3600 * 1000;

// Profile pages on these platforms serve the platform's own favicon, which
// would misrepresent the supporter; they fall back to the generated avatar.
const PLATFORM_PROFILE_HOSTS = [
  "x.com", "twitter.com", "weibo.com", "weibo.cn", "bilibili.com", "b23.tv",
  "zhihu.com", "douyin.com", "xiaohongshu.com", "xhslink.com", "douban.com",
  "youtube.com", "youtu.be", "instagram.com", "facebook.com", "threads.net",
  "tiktok.com", "linkedin.com", "reddit.com", "t.me", "telegram.me",
  "discord.com", "discord.gg", "mastodon.social", "bsky.app", "medium.com",
  "dev.to", "juejin.cn", "v2ex.com", "sspai.com", "emacs-china.org",
  "mp.weixin.qq.com", "gitlab.com", "gitee.com", "codeberg.org", "sr.ht",
  "huggingface.co", "stackoverflow.com", "npmjs.com", "pypi.org", "crates.io",
];

export function isPlatformProfileHost(rawHost) {
  const host = String(rawHost || "").toLowerCase().replace(/^www\./, "");
  return PLATFORM_PROFILE_HOSTS.some((d) => host === d || host.endsWith(`.${d}`));
}

const ALLOWED_CHANNELS = new Set(["direct", "wechat", "alipay", "card", "invite"]);
const ALLOWED_CADENCES = new Set(["once", "monthly"]);
const ALLOWED_KINDS = new Set(["individual", "brand", "project"]);
const ALLOWED_REVIEW_STATUSES = new Set(["approved", "rejected"]);
const ALLOWED_ADMIN_STATUSES = new Set(["pending", "paid_claimed", "approved", "past", "rejected"]);
const CODE_ALPHABET = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ";
const DISALLOWED_SHORTENERS = new Set([
  "bit.ly",
  "t.cn",
  "tinyurl.com",
  "goo.gl",
  "dwz.cn",
  "url.cn",
  "is.gd",
]);

function trimStr(value, maxLen) {
  if (typeof value !== "string") return "";
  return value.trim().slice(0, maxLen);
}

function escapeXml(str) {
  return String(str || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function resolveTier(amountCny) {
  if (amountCny >= 100) return "patron";
  if (amountCny >= 30) return "supporter";
  return "coffee";
}

export function validateHttpsUrl(raw, fieldName) {
  const value = trimStr(raw, 300);
  if (!value) return { ok: true, value: "" };
  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    return { ok: false, error: `${fieldName} must be a valid https:// URL` };
  }
  if (parsed.protocol !== "https:") {
    return { ok: false, error: `${fieldName} must use https://` };
  }
  const host = parsed.hostname.toLowerCase();
  if (
    !host ||
    !host.includes(".") ||
    host.includes(":") ||
    host === "localhost" ||
    host.endsWith(".localhost") ||
    host.endsWith(".local") ||
    host.endsWith(".internal") ||
    /^\d+\.\d+\.\d+\.\d+$/.test(host)
  ) {
    return { ok: false, error: `${fieldName} must use a public domain name` };
  }
  if (DISALLOWED_SHORTENERS.has(host)) {
    return { ok: false, error: `${fieldName} cannot use URL shorteners` };
  }
  return { ok: true, value: parsed.toString() };
}

function hostnameOf(rawUrl) {
  try {
    return rawUrl ? new URL(rawUrl).hostname.toLowerCase().replace(/^www\./, "") : "";
  } catch {
    return "";
  }
}

export function validateEmail(raw) {
  const value = trimStr(raw, 160);
  if (!value) return { ok: true, value: "" };
  if (!/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(value)) {
    return { ok: false, error: "email format is invalid" };
  }
  return { ok: true, value };
}

function bytesToBase64(bytes) {
  let bin = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode(...bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

/**
 * Inspect raw bytes for safe PNG, WebP, JPEG, ICO, or pure-vector SVG icons.
 * `allowSanitizedSvg` is enabled only for server-fetched website favicons, never
 * for untrusted client `data:` uploads.
 */
export function validateAvatarBytes(bytes, { allowSanitizedSvg = false } = {}) {
  if (!(bytes instanceof Uint8Array)) return null;
  if (bytes.byteLength < 16 || bytes.byteLength > MAX_AVATAR_BYTES) return null;

  // WebP: RIFF....WEBP
  if (
    bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
    bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50
  ) {
    return { mime: "image/webp", ext: "webp", base64: bytesToBase64(bytes), byteLength: bytes.byteLength };
  }
  // PNG: 89 50 4E 47 0D 0A 1A 0A
  if (
    bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47 &&
    bytes[4] === 0x0d && bytes[5] === 0x0a && bytes[6] === 0x1a && bytes[7] === 0x0a
  ) {
    return { mime: "image/png", ext: "png", base64: bytesToBase64(bytes), byteLength: bytes.byteLength };
  }
  // JPEG: FF D8 FF
  if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return { mime: "image/jpeg", ext: "jpg", base64: bytesToBase64(bytes), byteLength: bytes.byteLength };
  }
  // ICO: 00 00 01 00 (1..32 images)
  if (
    bytes[0] === 0x00 && bytes[1] === 0x00 && bytes[2] === 0x01 && bytes[3] === 0x00 &&
    bytes[4] >= 1 && bytes[4] <= 32 && bytes[5] === 0x00
  ) {
    return { mime: "image/x-icon", ext: "ico", base64: bytesToBase64(bytes), byteLength: bytes.byteLength };
  }
  if (allowSanitizedSvg && bytes.byteLength <= 65536) {
    let text = "";
    try {
      text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
    } catch {
      return null;
    }
    const trimmed = text.trim();
    if (!/<svg[\s>]/i.test(trimmed) || !/<\/svg>\s*$/i.test(trimmed)) return null;
    if (
      /<script\b|<foreignObject\b|<iframe\b|<object\b|<embed\b|javascript:|data:text\/html|\bon[a-z]+\s*=|(?:xlink:)?href\s*=\s*["']\s*(?:https?:|\/\/)/i.test(
        trimmed,
      )
    ) {
      return null;
    }
    const cleanBytes = new TextEncoder().encode(trimmed);
    return {
      mime: "image/svg+xml",
      ext: "svg",
      base64: bytesToBase64(cleanBytes),
      byteLength: cleanBytes.byteLength,
    };
  }
  return null;
}

export function formatSponsorTimestamp(epochSec) {
  const sec = Number(epochSec) || 0;
  if (sec <= 0) return { since: "", sponsored_at_label: "" };
  const iso = new Date((sec + 8 * 3600) * 1000).toISOString();
  const since = iso.slice(0, 10);
  const hm = iso.slice(11, 16);
  return { since, sponsored_at_label: `${since} ${hm}` };
}

function normalizeSponsorUrlKey(rawUrl) {
  const clean = trimStr(rawUrl, 300);
  if (!clean) return "";
  try {
    const u = new URL(clean);
    return `${u.hostname.toLowerCase().replace(/^www\./, "")}${u.pathname.replace(/\/+$/, "").toLowerCase()}`;
  } catch {
    return clean.toLowerCase().replace(/\/+$/, "");
  }
}

function resolvePublicIdentityKey(row) {
  const email = trimStr(row.email || "", 160).toLowerCase();
  if (email) return `em:${email}`;
  const linkKey = normalizeSponsorUrlKey(row.url || row.github || "");
  const nameKey = trimStr(row.name || "", 80).toLowerCase();
  if (linkKey) return `lk:${nameKey}|${linkKey}`;
  return `id:${row.id}`;
}

export function extractGitHubHandle(rawUrl) {
  try {
    const u = new URL(rawUrl);
    const host = u.hostname.toLowerCase().replace(/^www\./, "");
    if (host !== "github.com") return "";
    const segs = u.pathname.split("/").filter(Boolean);
    if (segs.length === 0) return "";
    const candidate = segs[0].toLowerCase() === "orgs" && segs[1] ? segs[1] : segs[0];
    if (!candidate || GITHUB_RESERVED_PATHS.has(candidate.toLowerCase())) return "";
    if (!/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(candidate)) return "";
    return candidate;
  } catch {
    return "";
  }
}

function extractHtmlIconCandidates(html, baseUrl) {
  const headMatch = /<head[\s>][\s\S]*?<\/head>/i.exec(html);
  const head = headMatch ? headMatch[0] : html.slice(0, 32768);
  const tagRe = /<link\b[^>]*>/gi;
  const scored = [];
  let m;
  while ((m = tagRe.exec(head)) !== null) {
    const tag = m[0];
    const relM = /\brel\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i.exec(tag);
    const hrefM = /\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/i.exec(tag);
    if (!relM || !hrefM) continue;
    const rel = (relM[1] || relM[2] || relM[3] || "").toLowerCase();
    const rawHref = (hrefM[1] || hrefM[2] || hrefM[3] || "").trim();
    if (!rawHref || rawHref.startsWith("data:")) continue;
    if (rel.includes("mask-icon")) continue;
    const tokens = rel.split(/\s+/);
    const isTouch = tokens.includes("apple-touch-icon") || tokens.includes("apple-touch-icon-precomposed");
    const isIcon = isTouch || tokens.includes("icon");
    if (!isIcon) continue;
    let resolved = "";
    try {
      resolved = new URL(rawHref, baseUrl).toString();
    } catch {
      continue;
    }
    if (!validateHttpsUrl(resolved, "icon").ok) continue;
    let score = isTouch ? 30 : 20;
    if (/\.(png|webp)(\?|$)/i.test(resolved)) score += 6;
    else if (/\.jpe?g(\?|$)/i.test(resolved)) score += 5;
    else if (/\.svg(\?|$)/i.test(resolved)) score += 4;
    scored.push({ url: resolved, score });
  }
  scored.sort((a, b) => b.score - a.score);
  const seen = new Set();
  const out = [];
  for (const item of scored) {
    if (!seen.has(item.url)) {
      seen.add(item.url);
      out.push(item.url);
      if (out.length >= 3) break;
    }
  }
  return out;
}

/**
 * Auto-resolve a GitHub user/org avatar or a website's favicon/apple-touch-icon
 * over strictly validated public HTTPS URLs (zero SSRF).
 */
export async function resolveExternalIcon(rawUrl, fetchFn = fetch, { useCache = true } = {}) {
  const check = validateHttpsUrl(rawUrl, "url");
  if (!check.ok || !check.value) return null;
  const targetUrl = check.value;

  if (useCache) {
    const cached = ICON_CACHE.get(targetUrl);
    if (cached && Date.now() - cached.ts < ICON_CACHE_TTL_MS) {
      return cached.icon;
    }
  }

  const remember = (icon) => {
    if (useCache) {
      if (ICON_CACHE.size >= ICON_CACHE_MAX) {
        const oldest = ICON_CACHE.keys().next().value;
        if (oldest !== undefined) ICON_CACHE.delete(oldest);
      }
      ICON_CACHE.set(targetUrl, { icon, ts: Date.now() });
    }
    return icon;
  };

  const fetchIconUrl = async (iconUrl, timeoutMs = 4200) => {
    if (!validateHttpsUrl(iconUrl, "icon").ok) return null;
    try {
      const resp = await fetchFn(iconUrl, {
        method: "GET",
        redirect: "follow",
        signal: AbortSignal.timeout(timeoutMs),
        headers: {
          "user-agent": "etaf-sponsor-icon/1.0",
          accept: "image/webp,image/png,image/jpeg,image/svg+xml,image/x-icon,image/*;q=0.8",
        },
      });
      if (!resp || !resp.ok) return null;
      if (resp.url && !validateHttpsUrl(resp.url, "icon_redirect").ok) return null;
      const len = Number(resp.headers?.get?.("content-length") || "0");
      if (len > MAX_AVATAR_BYTES) return null;
      const buf = new Uint8Array(await resp.arrayBuffer());
      return validateAvatarBytes(buf, { allowSanitizedSvg: true });
    } catch {
      return null;
    }
  };

  const ghHandle = extractGitHubHandle(targetUrl);
  if (ghHandle) {
    const ghIcon = await fetchIconUrl(`https://github.com/${encodeURIComponent(ghHandle)}.png?size=160`);
    return remember(ghIcon);
  }

  let parsed;
  try {
    parsed = new URL(targetUrl);
  } catch {
    return null;
  }
  if (isPlatformProfileHost(parsed.hostname)) return remember(null);

  // 1. Parse <link rel="icon"|"apple-touch-icon"> from target page HTML <head>
  try {
    const htmlResp = await fetchFn(targetUrl, {
      method: "GET",
      redirect: "follow",
      signal: AbortSignal.timeout(3800),
      headers: {
        "user-agent": "etaf-sponsor-icon/1.0",
        accept: "text/html,application/xhtml+xml;q=0.9,*/*;q=0.1",
      },
    });
    if (htmlResp && htmlResp.ok && (!htmlResp.url || validateHttpsUrl(htmlResp.url, "page").ok)) {
      const ctype = (htmlResp.headers?.get?.("content-type") || "").toLowerCase();
      if (ctype.includes("html") || !ctype) {
        const htmlText = (await htmlResp.text()).slice(0, 65536);
        const candidates = extractHtmlIconCandidates(htmlText, htmlResp.url || targetUrl);
        for (const cand of candidates) {
          const hit = await fetchIconUrl(cand, 3500);
          if (hit) return remember(hit);
        }
      }
    }
  } catch {}

  // 2. Standard root icon paths
  for (const relPath of ["/apple-touch-icon.png", "/favicon.svg", "/favicon.png", "/favicon.ico"]) {
    const hit = await fetchIconUrl(`${parsed.origin}${relPath}`, 3000);
    if (hit) return remember(hit);
  }

  // 3. GitHub Pages <owner>.github.io fallback to GitHub org/user avatar
  const lowerHost = parsed.hostname.toLowerCase();
  if (lowerHost.endsWith(".github.io")) {
    const owner = lowerHost.slice(0, -".github.io".length);
    if (/^[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,37}[a-zA-Z0-9])?$/.test(owner)) {
      const ghPagesIcon = await fetchIconUrl(`https://github.com/${encodeURIComponent(owner)}.png?size=160`, 3500);
      if (ghPagesIcon) return remember(ghPagesIcon);
    }
  }

  // 4. Google s2 favicon service (only when HTTP 200, skipping 404 default globes)
  const gHit = await fetchIconUrl(
    `https://www.google.com/s2/favicons?domain=${encodeURIComponent(lowerHost)}&sz=128`,
    3000,
  );
  return remember(gHit);
}

/**
 * Decode and verify a `data:image/(webp|png|jpeg);base64,...` payload by magic bytes.
 * Rejects SVG, HTML, oversized blobs, and malformed base64.
 */
export function parseAndValidateAvatarData(rawDataUrl) {
  const clean = typeof rawDataUrl === "string" ? rawDataUrl.trim() : "";
  if (!clean) return { ok: true, value: null };
  const m = /^data:(image\/(?:webp|png|jpeg));base64,([A-Za-z0-9+/=]+)$/.exec(clean);
  if (!m) {
    return { ok: false, error: "Avatar must be a PNG, WebP, or JPEG data URL (SVG is not allowed)" };
  }
  const expectedMime = m[1];
  const b64 = m[2];
  let bytes;
  try {
    const bin = atob(b64);
    bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
  } catch {
    return { ok: false, error: "Invalid base64 avatar payload" };
  }
  if (bytes.byteLength < 16 || bytes.byteLength > MAX_AVATAR_BYTES) {
    return { ok: false, error: `Avatar size must be between 16 B and ${MAX_AVATAR_BYTES} B` };
  }
  const checked = validateAvatarBytes(bytes, { allowSanitizedSvg: false });
  if (!checked || checked.mime !== expectedMime) {
    return { ok: false, error: `Avatar magic bytes do not match ${expectedMime}` };
  }
  return { ok: true, value: checked };
}

export function generateShortCode(prefix = "ETAF") {
  const bytes = new Uint8Array(4);
  crypto.getRandomValues(bytes);
  let suffix = "";
  for (let i = 0; i < 4; i++) {
    suffix += CODE_ALPHABET[bytes[i] % CODE_ALPHABET.length];
  }
  return `${prefix}-${suffix}`;
}

export function generateSixDigitCode() {
  const arr = new Uint32Array(1);
  crypto.getRandomValues(arr);
  return String(100000 + (arr[0] % 900000));
}

export function generateTokenHex(byteLength = 24) {
  const bytes = new Uint8Array(byteLength);
  crypto.getRandomValues(bytes);
  return [...bytes].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export async function sha256Hex(text) {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(String(text)));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export async function hmacSha256Hex(secret, message) {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(message));
  return [...new Uint8Array(sig)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export function constantTimeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const ba = new TextEncoder().encode(a);
  const bb = new TextEncoder().encode(b);
  if (ba.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ba.length; i++) diff |= ba[i] ^ bb[i];
  return diff === 0;
}

export function validateSubmissionInput(body) {
  if (!body || typeof body !== "object") {
    return { ok: false, error: "JSON object body is required" };
  }
  const amount = Math.round(Number(body.amount_cny));
  if (!Number.isFinite(amount) || amount < MIN_AMOUNT_CNY || amount > MAX_AMOUNT_CNY) {
    return { ok: false, error: `amount_cny must be between ${MIN_AMOUNT_CNY} and ${MAX_AMOUNT_CNY}` };
  }
  const cadence = trimStr(body.cadence || "once", 20).toLowerCase();
  if (!ALLOWED_CADENCES.has(cadence)) {
    return { ok: false, error: "cadence must be once or monthly" };
  }
  const channel = trimStr(body.channel || (cadence === "monthly" ? "card" : "direct"), 20).toLowerCase();
  if (!ALLOWED_CHANNELS.has(channel)) {
    return { ok: false, error: "channel must be direct, wechat, alipay, card or invite" };
  }
  const isPublic = body.is_public !== false;
  const kind = trimStr(body.kind || "individual", 20).toLowerCase();
  if (!ALLOWED_KINDS.has(kind)) {
    return { ok: false, error: "kind must be individual, brand or project" };
  }
  const name = isPublic ? trimStr(body.name, 80) : "";
  if (isPublic && !name) {
    return { ok: false, error: "name is required when public acknowledgment is enabled" };
  }
  const urlCheck = isPublic ? validateHttpsUrl(body.url, "url") : { ok: true, value: "" };
  if (!urlCheck.ok) return urlCheck;
  const githubCheck = isPublic ? validateHttpsUrl(body.github, "github") : { ok: true, value: "" };
  if (!githubCheck.ok) return githubCheck;

  let avatarUrl = "";
  if (isPublic && body.avatar_url) {
    const rawAv = trimStr(body.avatar_url, 300);
    if (rawAv.startsWith("/api/")) {
      avatarUrl = rawAv;
    } else {
      const avCheck = validateHttpsUrl(rawAv, "avatar_url");
      if (!avCheck.ok) return avCheck;
      avatarUrl = avCheck.value;
    }
  }
  const avatarDataCheck = isPublic ? parseAndValidateAvatarData(body.avatar_data) : { ok: true, value: null };
  if (!avatarDataCheck.ok) return avatarDataCheck;

  const emailCheck = validateEmail(body.email);
  if (!emailCheck.ok) return emailCheck;
  if (cadence === "monthly" && !emailCheck.value) {
    return { ok: false, error: "email is required for monthly subscriptions" };
  }

  const tagline = isPublic ? trimStr(body.tagline, 140) : "";
  return {
    ok: true,
    value: {
      amount_cny: amount,
      cadence,
      tier: resolveTier(amount),
      channel,
      is_public: isPublic ? 1 : 0,
      kind,
      name,
      url: urlCheck.value,
      github: githubCheck.value,
      avatar_url: avatarUrl,
      avatar: avatarDataCheck.value,
      tagline,
      email: emailCheck.value,
    },
  };
}

export function validateSurveyInput(body) {
  if (!body || typeof body !== "object") {
    return { ok: false, error: "JSON object body is required" };
  }
  const rawApps = Array.isArray(body.using_apps) ? body.using_apps : [];
  const apps = [];
  const seen = new Set();
  for (const item of rawApps) {
    const clean = trimStr(item, 48);
    if (clean && !seen.has(clean)) {
      seen.add(clean);
      apps.push(clean);
    }
    if (apps.length >= 30) break;
  }
  const otherApp = trimStr(body.other_app, 80);
  const hasBuilt = Boolean(body.has_built);
  const builtName = hasBuilt ? trimStr(body.built_name, 80) : "";
  const builtUrlCheck = hasBuilt ? validateHttpsUrl(body.built_url, "built_url") : { ok: true, value: "" };
  if (!builtUrlCheck.ok) return builtUrlCheck;
  const builtSummary = hasBuilt ? trimStr(body.built_summary, 180) : "";
  const allowShowcase = hasBuilt && Boolean(body.allow_showcase);
  const message = trimStr(body.message, 1000);
  const messagePublic = Boolean(body.message_public && message);

  return {
    ok: true,
    value: {
      using_apps: apps,
      other_app: otherApp,
      has_built: hasBuilt ? 1 : 0,
      built_name: builtName,
      built_url: builtUrlCheck.value,
      built_summary: builtSummary,
      allow_showcase: allowShowcase ? 1 : 0,
      message,
      message_public: messagePublic ? 1 : 0,
    },
  };
}

export function renderSupporterBadgeSvg({ label = "ETAF", status = "Sponsor", accent = false } = {}) {
  const left = escapeXml(label);
  const right = escapeXml(status);
  const leftW = Math.max(44, Math.round(left.length * 7.5 + 18));
  const rightW = Math.max(66, Math.round(right.length * 7.2 + 22));
  const totalW = leftW + rightW;
  const rightBg = accent ? "#e3e1db" : "#25272b";
  const rightFg = accent ? "#191a1c" : "#e3e1db";
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${totalW}" height="22" role="img" aria-label="${left}: ${right}">
  <title>${left}: ${right}</title>
  <rect width="${totalW}" height="22" rx="3" fill="#191a1c"/>
  <path d="M${leftW} 0h${rightW - 3}a3 3 0 0 1 3 3v16a3 3 0 0 1-3 3H${leftW}z" fill="${rightBg}"/>
  <rect x="0.5" y="0.5" width="${totalW - 1}" height="21" rx="2.5" fill="none" stroke="#43464b"/>
  <g font-family="IBM Plex Mono,ui-monospace,SFMono-Regular,Menlo,monospace" font-size="11" text-anchor="middle">
    <text x="${Math.round(leftW / 2)}" y="14.5" fill="#b8b6af" font-weight="500">${left}</text>
    <text x="${leftW + Math.round(rightW / 2)}" y="14.5" fill="${rightFg}" font-weight="600">${right}</text>
  </g>
</svg>\n`;
}

function truncateVisual(str, maxUnits = 24) {
  const clean = String(str || "").replace(/\s+/g, " ").trim();
  if (!clean) return "";
  let units = 0;
  let out = "";
  for (const ch of clean) {
    const w = ch.codePointAt(0) > 0x2e7f ? 1.85 : 1;
    if (units + w > maxUnits) return out.trimEnd() + "…";
    out += ch;
    units += w;
  }
  return out;
}

const IDENTICON_PALETTE = [
  "#7c63c4",
  "#4e7ca6",
  "#4f8a70",
  "#b8734b",
  "#9a5e85",
  "#8c7a4b",
];

function renderIdenticonNodes(rawName, { x = 0, y = 0, size = 32, rx = 4, insetRatio = 5.5 / 36 } = {}) {
  const clean = String(rawName || "supporter").trim().toLowerCase() || "supporter";
  let h = 2166136261;
  for (let i = 0; i < clean.length; i++) {
    h ^= clean.codePointAt(i);
    h = Math.imul(h, 16777619) >>> 0;
  }
  const color = IDENTICON_PALETTE[h % IDENTICON_PALETTE.length];
  let bits = ((h >>> 4) ^ Math.imul(h, 2654435761)) >>> 0;
  if ((bits & 0x7fff) === 0) bits = 0x52a5;
  const pad = size * insetRatio;
  const step = (size - pad * 2) / 5;
  const cell = step * 0.9;
  const cellRx = (cell * 0.2).toFixed(2);
  const rects = [`<rect x="${x}" y="${y}" width="${size}" height="${size}" rx="${rx}" fill="${color}" fill-opacity="0.15"/>`];
  let count = 0;
  for (let row = 0; row < 5; row++) {
    for (let col = 0; col < 3; col++) {
      const bitIdx = row * 3 + col;
      let on = ((bits >>> bitIdx) & 1) === 1;
      if (count === 0 && row === 4 && col === 2) on = true;
      if (!on) continue;
      count += 1;
      const cy = (y + pad + row * step).toFixed(2);
      const cx1 = (x + pad + col * step).toFixed(2);
      const cw = cell.toFixed(2);
      rects.push(`<rect x="${cx1}" y="${cy}" width="${cw}" height="${cw}" rx="${cellRx}" fill="${color}"/>`);
      if (col < 2) {
        const cx2 = (x + pad + (4 - col) * step).toFixed(2);
        rects.push(`<rect x="${cx2}" y="${cy}" width="${cw}" height="${cw}" rx="${cellRx}" fill="${color}"/>`);
      }
    }
  }
  return rects.join("");
}

export function renderSponsorsBoardSvg({ brand = "ETAF", siteOrigin = "https://etaf.top", items = [] } = {}) {
  const cleanBrand = escapeXml(brand);
  const siteHost = escapeXml(hostnameOf(siteOrigin) || siteOrigin.replace(/^https?:\/\//, ""));
  const width = 840;

  if (!Array.isArray(items) || items.length === 0) {
    return `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="44" viewBox="0 0 ${width} 44" role="img" aria-label="${cleanBrand} Sponsors">
  <title>${cleanBrand} Sponsors</title>
  <style>
    .pill { fill: #f6f8fa; stroke: #d0d7de; }
    .ink { fill: #1f2328; }
    .muted { fill: #59636e; }
    @media (prefers-color-scheme: dark) {
      .pill { fill: #161b22; stroke: #30363d; }
      .ink { fill: #e6edf3; }
      .muted { fill: #9198a1; }
    }
  </style>
  <rect class="pill" x="1" y="1" width="${width - 2}" height="42" rx="6" stroke-width="1"/>
  <text class="muted" x="16" y="26" font-family="-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC',sans-serif" font-size="13">Be the first public supporter of ${cleanBrand} — your avatar and link will appear here.</text>
  <text class="ink" x="${width - 16}" y="26" text-anchor="end" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="12">${siteHost}/sponsor →</text>
</svg>\n`;
  }

  // Compact circular avatar grid: 10 avatars per row, capped at 3 rows (30 slots)
  // so GitHub org/repo READMEs stay concise even as the sponsor list grows.
  const cols = 10;
  const maxRows = 3;
  const maxSlots = cols * maxRows;
  const overflowCount = items.length > maxSlots ? items.length - (maxSlots - 1) : 0;
  const visibleItems = overflowCount > 0 ? items.slice(0, maxSlots - 1) : items;
  const slotCount = visibleItems.length + (overflowCount > 0 ? 1 : 0);

  const avSize = 44;
  const radius = avSize / 2;
  const cellW = 84;
  const firstCx = 42;
  const padTop = 6;
  const padBottom = 6;
  const itemH = 62;
  const rowGap = 12;
  const rows = Math.ceil(slotCount / cols);
  const height = padTop + rows * itemH + (rows - 1) * rowGap + padBottom;

  const clips = [];
  const nodes = [];
  visibleItems.forEach((s, idx) => {
    const col = idx % cols;
    const row = Math.floor(idx / cols);
    const cx = firstCx + col * cellW;
    const cy = padTop + row * (itemH + rowGap) + radius;
    const avX = cx - radius;
    const avY = cy - radius;
    const fullName = escapeXml(String(s.name || "Supporter").trim() || "Supporter");
    const labelStr = escapeXml(truncateVisual(s.name || "Supporter", 10));
    const rawSub = s.tagline || s.quote || hostnameOf(s.url || s.github || "") || "";
    const titleText = rawSub ? `${fullName} — ${escapeXml(truncateVisual(rawSub, 60))}` : fullName;

    clips.push(`<clipPath id="avc${idx}"><circle cx="${cx}" cy="${cy}" r="${radius}"/></clipPath>`);
    const avatarInner =
      s.avatar_b64 && s.avatar_mime
        ? `<circle class="avbg" cx="${cx}" cy="${cy}" r="${radius}"/>
    <image x="${avX}" y="${avY}" width="${avSize}" height="${avSize}" preserveAspectRatio="xMidYMid slice" clip-path="url(#avc${idx})" href="data:${escapeXml(s.avatar_mime)};base64,${s.avatar_b64}"/>`
        : `<g clip-path="url(#avc${idx})">${renderIdenticonNodes(s.name, { x: avX, y: avY, size: avSize, rx: 0, insetRatio: 0.21 })}</g>`;

    nodes.push(`  <g>
    <title>${titleText}</title>
    ${avatarInner}
    <circle class="ring" cx="${cx}" cy="${cy}" r="${radius - 0.5}" fill="none" stroke-width="1"/>
    <text class="name" x="${cx}" y="${cy + radius + 14}" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC',sans-serif" font-size="11">${labelStr}</text>
  </g>`);
  });

  if (overflowCount > 0) {
    const idx = visibleItems.length;
    const col = idx % cols;
    const row = Math.floor(idx / cols);
    const cx = firstCx + col * cellW;
    const cy = padTop + row * (itemH + rowGap) + radius;
    nodes.push(`  <g>
    <title>+${overflowCount} more sponsors on ${siteHost}/sponsors</title>
    <circle class="more-bg" cx="${cx}" cy="${cy}" r="${radius - 0.5}" stroke-width="1" stroke-dasharray="3 2"/>
    <text class="more-ink" x="${cx}" y="${cy + 4}" text-anchor="middle" font-family="ui-monospace,SFMono-Regular,Menlo,monospace" font-size="12" font-weight="600">+${overflowCount}</text>
    <text class="name" x="${cx}" y="${cy + radius + 14}" text-anchor="middle" font-family="-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC',sans-serif" font-size="11">more</text>
  </g>`);
  }

  return `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" role="img" aria-label="${cleanBrand} Sponsors">
  <title>${cleanBrand} Sponsors</title>
  <defs>${clips.join("")}</defs>
  <style>
    .avbg { fill: #f6f8fa; }
    .ring { stroke: #d0d7de; }
    .name { fill: #59636e; }
    .more-bg { fill: #f6f8fa; stroke: #afb8c1; }
    .more-ink { fill: #1f2328; }
    @media (prefers-color-scheme: dark) {
      .avbg { fill: #161b22; }
      .ring { stroke: #30363d; }
      .name { fill: #9198a1; }
      .more-bg { fill: #161b22; stroke: #484f58; }
      .more-ink { fill: #e6edf3; }
    }
  </style>
${nodes.join("\n")}
</svg>\n`;
}

export class SponsorStore {
  constructor(sql, opts = {}) {
    this.sql = sql;
    this.brandPrefix = opts.brandPrefix || "ETAF";
    this.apiPublicBase = (opts.apiPublicBase || "/api/sponsor").replace(/\/+$/, "");
  }

  initSchema() {
    this.sql.exec(`
      CREATE TABLE IF NOT EXISTS submissions (
        id TEXT PRIMARY KEY,
        code TEXT UNIQUE NOT NULL,
        edit_token_hash TEXT NOT NULL,
        amount_cny INTEGER NOT NULL,
        cadence TEXT NOT NULL DEFAULT 'once',
        tier TEXT NOT NULL,
        channel TEXT NOT NULL,
        is_public INTEGER NOT NULL,
        kind TEXT NOT NULL,
        name TEXT NOT NULL,
        url TEXT NOT NULL,
        github TEXT NOT NULL,
        avatar_url TEXT NOT NULL,
        tagline TEXT NOT NULL,
        email TEXT NOT NULL,
        status TEXT NOT NULL,
        subscription_id TEXT NOT NULL DEFAULT '',
        customer_id TEXT NOT NULL DEFAULT '',
        customer_portal_url TEXT NOT NULL DEFAULT '',
        pending_profile_json TEXT NOT NULL DEFAULT '',
        invite_code TEXT NOT NULL DEFAULT '',
        review_note TEXT NOT NULL DEFAULT '',
        ip_hash TEXT NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS survey_responses (
        submission_id TEXT PRIMARY KEY,
        using_apps_json TEXT NOT NULL,
        other_app TEXT NOT NULL,
        has_built INTEGER NOT NULL,
        built_name TEXT NOT NULL,
        built_url TEXT NOT NULL,
        built_summary TEXT NOT NULL,
        allow_showcase INTEGER NOT NULL,
        message TEXT NOT NULL,
        message_public INTEGER NOT NULL,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS avatars (
        sponsor_id TEXT PRIMARY KEY,
        mime TEXT NOT NULL,
        data_base64 TEXT NOT NULL,
        byte_length INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS magic_codes (
        id TEXT PRIMARY KEY,
        email TEXT NOT NULL,
        code_hash TEXT NOT NULL,
        token_hash TEXT NOT NULL,
        session_hash TEXT NOT NULL DEFAULT '',
        attempts INTEGER NOT NULL DEFAULT 0,
        expires_at INTEGER NOT NULL,
        session_expires_at INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS invites (
        code TEXT PRIMARY KEY,
        amount_cny INTEGER NOT NULL,
        cadence TEXT NOT NULL DEFAULT 'once',
        tier TEXT NOT NULL,
        kind TEXT NOT NULL DEFAULT 'brand',
        preset_name TEXT NOT NULL DEFAULT '',
        note TEXT NOT NULL DEFAULT '',
        redeemed_submission_id TEXT NOT NULL DEFAULT '',
        created_at INTEGER NOT NULL,
        redeemed_at INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS rate_limits (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        ip_hash TEXT NOT NULL,
        ts INTEGER NOT NULL
      );
      CREATE INDEX IF NOT EXISTS idx_rate_limits_ip_ts ON rate_limits (ip_hash, ts);
      CREATE INDEX IF NOT EXISTS idx_submissions_status ON submissions (status, updated_at);
      CREATE INDEX IF NOT EXISTS idx_submissions_email ON submissions (email);
      CREATE INDEX IF NOT EXISTS idx_magic_email ON magic_codes (email, created_at);
    `);
    // Safe additive migrations for pre-existing v2 SQLite tables
    const cols = new Set(
      this.sql
        .exec("PRAGMA table_info(submissions)")
        .toArray()
        .map((r) => r.name),
    );
    if (!cols.has("pending_profile_json")) {
      this.sql.exec("ALTER TABLE submissions ADD COLUMN pending_profile_json TEXT NOT NULL DEFAULT ''");
    }
    if (!cols.has("invite_code")) {
      this.sql.exec("ALTER TABLE submissions ADD COLUMN invite_code TEXT NOT NULL DEFAULT ''");
    }
    if (!cols.has("customer_id")) {
      this.sql.exec("ALTER TABLE submissions ADD COLUMN customer_id TEXT NOT NULL DEFAULT ''");
    }
  }

  checkAndRecordRateLimit(ipHash, nowSec = Math.floor(Date.now() / 1000)) {
    const cutoff = nowSec - RATE_LIMIT_WINDOW_SEC;
    this.sql.exec("DELETE FROM rate_limits WHERE ts < ?", cutoff);
    const rows = this.sql
      .exec("SELECT COUNT(*) AS n FROM rate_limits WHERE ip_hash = ? AND ts >= ?", ipHash, cutoff)
      .toArray();
    const count = Number(rows[0]?.n || 0);
    if (count >= RATE_LIMIT_MAX_SUBMITS) {
      return { allowed: false, count };
    }
    this.sql.exec("INSERT INTO rate_limits (ip_hash, ts) VALUES (?, ?)", ipHash, nowSec);
    return { allowed: true, count: count + 1 };
  }

  checkAdminAuthAllowed(ipHash, nowSec = Math.floor(Date.now() / 1000)) {
    const cutoff = nowSec - RATE_LIMIT_WINDOW_SEC;
    const key = `adm:${ipHash}`;
    this.sql.exec("DELETE FROM rate_limits WHERE ts < ?", cutoff);
    const rows = this.sql
      .exec("SELECT COUNT(*) AS n FROM rate_limits WHERE ip_hash = ? AND ts >= ?", key, cutoff)
      .toArray();
    const count = Number(rows[0]?.n || 0);
    return { allowed: count < ADMIN_AUTH_MAX_FAILURES, count };
  }

  recordAdminAuthFailure(ipHash, nowSec = Math.floor(Date.now() / 1000)) {
    this.sql.exec("INSERT INTO rate_limits (ip_hash, ts) VALUES (?, ?)", `adm:${ipHash}`, nowSec);
  }

  saveAvatar(key, avatarObj, nowSec = Math.floor(Date.now() / 1000)) {
    if (!avatarObj) return "";
    this.sql.exec(
      `INSERT INTO avatars (sponsor_id, mime, data_base64, byte_length, updated_at)
       VALUES (?, ?, ?, ?, ?)
       ON CONFLICT(sponsor_id) DO UPDATE SET
         mime = excluded.mime,
         data_base64 = excluded.data_base64,
         byte_length = excluded.byte_length,
         updated_at = excluded.updated_at`,
      key,
      avatarObj.mime,
      avatarObj.base64,
      avatarObj.byteLength,
      nowSec,
    );
    return `${this.apiPublicBase}/avatar/${key}.${avatarObj.ext}?v=${nowSec}`;
  }

  getAvatar(key) {
    const clean = trimStr(key, 96).replace(/\.(webp|png|jpe?g|ico|svg)$/i, "");
    if (!clean) return null;
    const rows = this.sql.exec("SELECT mime, data_base64, updated_at FROM avatars WHERE sponsor_id = ?", clean).toArray();
    return rows.length > 0 ? rows[0] : null;
  }

  getPublicBoardItems() {
    const rows = this.sql
      .exec(
        `SELECT s.id, s.name, s.url, s.github, s.tagline, s.email, s.cadence, s.amount_cny, s.created_at,
                a.mime AS avatar_mime, a.data_base64 AS avatar_b64,
                r.message, r.message_public
         FROM submissions s
         LEFT JOIN avatars a ON a.sponsor_id = s.id
         LEFT JOIN survey_responses r ON r.submission_id = s.id
         WHERE s.is_public = 1 AND s.status = 'approved'
         ORDER BY s.created_at ASC, s.rowid ASC`,
      )
      .toArray();
    const byIdentity = new Map();
    for (const row of rows) {
      const key = resolvePublicIdentityKey(row);
      const quote = row.message_public ? (row.message || "") : "";
      const existing = byIdentity.get(key);
      if (!existing) {
        byIdentity.set(key, {
          id: row.id,
          seat_no: byIdentity.size + 1,
          latest_sponsored_at: Number(row.created_at) || 0,
          name: row.name,
          url: row.url,
          github: row.github,
          tagline: row.tagline,
          quote,
          avatar_mime: row.avatar_mime || "",
          avatar_b64: row.avatar_b64 || "",
        });
      } else {
        existing.latest_sponsored_at = Math.max(existing.latest_sponsored_at, Number(row.created_at) || 0);
        if (row.name) existing.name = row.name;
        if (row.url) existing.url = row.url;
        if (row.github) existing.github = row.github;
        if (row.tagline) existing.tagline = row.tagline;
        if (quote) existing.quote = quote;
        if (row.avatar_b64) {
          existing.avatar_mime = row.avatar_mime || "";
          existing.avatar_b64 = row.avatar_b64;
        }
      }
    }
    return [...byIdentity.values()].sort(
      (a, b) => b.latest_sponsored_at - a.latest_sponsored_at || b.seat_no - a.seat_no,
    );
  }

  async createSubmission(validated, { ipHash, initialStatus = "pending", inviteCode = "", nowSec = Math.floor(Date.now() / 1000) }) {
    const id = generateTokenHex(12);
    const editToken = generateTokenHex(24);
    const editTokenHash = await sha256Hex(editToken);

    let code = "";
    for (let attempt = 0; attempt < 8; attempt++) {
      const candidate = generateShortCode(this.brandPrefix);
      const existing = this.sql.exec("SELECT id FROM submissions WHERE code = ?", candidate).toArray();
      if (existing.length === 0) {
        code = candidate;
        break;
      }
    }
    if (!code) throw new Error("Failed to allocate unique code");

    let avatarUrl = validated.avatar_url || "";
    if (validated.avatar) {
      avatarUrl = this.saveAvatar(id, validated.avatar, nowSec);
    }

    this.sql.exec(
      `INSERT INTO submissions (
        id, code, edit_token_hash, amount_cny, cadence, tier, channel, is_public, kind,
        name, url, github, avatar_url, tagline, email, status, subscription_id,
        customer_portal_url, pending_profile_json, invite_code, review_note, ip_hash, created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, '', '', '', ?, '', ?, ?, ?)`,
      id,
      code,
      editTokenHash,
      validated.amount_cny,
      validated.cadence || "once",
      validated.tier,
      validated.channel,
      validated.is_public,
      validated.kind,
      validated.name,
      validated.url,
      validated.github,
      avatarUrl,
      validated.tagline,
      validated.email,
      initialStatus,
      inviteCode,
      ipHash,
      nowSec,
      nowSec,
    );

    return {
      id,
      code,
      edit_token: editToken,
      amount_cny: validated.amount_cny,
      cadence: validated.cadence || "once",
      tier: validated.tier,
      channel: validated.channel,
      avatar_url: avatarUrl,
      status: initialStatus,
    };
  }

  async _authorizeSubmission(id, { editToken = "", manageSession = "" } = {}, nowSec = Math.floor(Date.now() / 1000)) {
    if (!id) return null;
    const rows = this.sql.exec("SELECT * FROM submissions WHERE id = ?", id).toArray();
    if (rows.length === 0) return null;
    const row = rows[0];

    if (editToken) {
      const tokenHash = await sha256Hex(editToken);
      if (constantTimeEqual(row.edit_token_hash, tokenHash)) return row;
    }
    if (manageSession && row.email) {
      const sessHash = await sha256Hex(manageSession);
      const sessions = this.sql
        .exec(
          `SELECT id FROM magic_codes
           WHERE LOWER(email) = ? AND session_hash = ? AND session_expires_at >= ?
           LIMIT 1`,
          row.email.toLowerCase(),
          sessHash,
          nowSec,
        )
        .toArray();
      if (sessions.length > 0) return row;
    }
    return null;
  }

  async confirmPayment(id, editToken, nowSec = Math.floor(Date.now() / 1000)) {
    const row = await this._authorizeSubmission(id, { editToken }, nowSec);
    if (!row) return { ok: false, error: "Invalid submission credentials", statusCode: 403 };
    const newlyConfirmed = row.status === "pending";
    if (newlyConfirmed) {
      this.sql.exec(
        "UPDATE submissions SET status = 'paid_claimed', updated_at = ? WHERE id = ?",
        nowSec,
        id,
      );
    }
    return {
      ok: true,
      newlyConfirmed,
      submission: {
        id: row.id,
        code: row.code,
        amount_cny: row.amount_cny,
        cadence: row.cadence,
        tier: row.tier,
        channel: row.channel,
        is_public: Boolean(row.is_public),
        kind: row.kind,
        name: row.name,
        url: row.url,
        github: row.github,
        avatar_url: row.avatar_url,
        tagline: row.tagline,
        email: row.email,
        status: newlyConfirmed ? "paid_claimed" : row.status,
      },
    };
  }

  activateSubscription({ submissionId, subscriptionId = "", customerId = "", portalUrl = "", nowSec = Math.floor(Date.now() / 1000) }) {
    const rows = this.sql.exec("SELECT * FROM submissions WHERE id = ?", submissionId).toArray();
    if (rows.length === 0) return { ok: false, error: "submission not found", statusCode: 404 };
    const row = rows[0];
    const newlyActivated = row.status !== "approved";
    const nextSubId = trimStr(subscriptionId, 120) || row.subscription_id || "";
    const nextCustId = trimStr(customerId, 120) || row.customer_id || "";
    const nextPortal = trimStr(portalUrl, 400) || row.customer_portal_url || "";
    this.sql.exec(
      `UPDATE submissions
       SET status = 'approved', subscription_id = ?, customer_id = ?, customer_portal_url = ?, updated_at = ?
       WHERE id = ?`,
      nextSubId,
      nextCustId,
      nextPortal,
      nowSec,
      submissionId,
    );
    return {
      ok: true,
      id: submissionId,
      code: row.code,
      name: row.name,
      amount_cny: row.amount_cny,
      newlyActivated,
      status: "approved",
    };
  }

  cancelSubscription({ subscriptionId, submissionId = "", nowSec = Math.floor(Date.now() / 1000) }) {
    const rows = subscriptionId
      ? this.sql.exec("SELECT id FROM submissions WHERE subscription_id = ?", subscriptionId).toArray()
      : this.sql.exec("SELECT id FROM submissions WHERE id = ?", submissionId).toArray();
    if (rows.length === 0) return { ok: false, error: "subscription not found", statusCode: 404 };
    this.sql.exec(
      "UPDATE submissions SET status = 'past', updated_at = ? WHERE id = ?",
      nowSec,
      rows[0].id,
    );
    return { ok: true, id: rows[0].id, status: "past" };
  }

  async saveSurvey(id, editToken, validated, nowSec = Math.floor(Date.now() / 1000)) {
    const row = await this._authorizeSubmission(id, { editToken }, nowSec);
    if (!row) return { ok: false, error: "Invalid submission credentials", statusCode: 403 };
    this._upsertSurveyRow(id, validated, nowSec);
    return {
      ok: true,
      submission: {
        id: row.id,
        code: row.code,
        name: row.name,
        is_public: Boolean(row.is_public),
        amount_cny: row.amount_cny,
      },
      survey: validated,
    };
  }

  saveStandaloneFeedback(validated, ipHash, nowSec = Math.floor(Date.now() / 1000)) {
    const id = "fb_" + generateTokenHex(10);
    this._upsertSurveyRow(id, validated, nowSec);
    return {
      ok: true,
      submission: { id, code: "FEEDBACK", name: "访客反馈", is_public: false, amount_cny: 0 },
      survey: validated,
    };
  }

  _upsertSurveyRow(id, validated, nowSec) {
    this.sql.exec(
      `INSERT INTO survey_responses (
        submission_id, using_apps_json, other_app, has_built, built_name,
        built_url, built_summary, allow_showcase, message, message_public,
        created_at, updated_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(submission_id) DO UPDATE SET
        using_apps_json = excluded.using_apps_json,
        other_app = excluded.other_app,
        has_built = excluded.has_built,
        built_name = excluded.built_name,
        built_url = excluded.built_url,
        built_summary = excluded.built_summary,
        allow_showcase = excluded.allow_showcase,
        message = excluded.message,
        message_public = excluded.message_public,
        updated_at = excluded.updated_at`,
      id,
      JSON.stringify(validated.using_apps),
      validated.other_app,
      validated.has_built,
      validated.built_name,
      validated.built_url,
      validated.built_summary,
      validated.allow_showcase,
      validated.message,
      validated.message_public,
      nowSec,
      nowSec,
    );
  }

  getBadgeInfo(idOrCode) {
    const clean = trimStr(idOrCode, 64).replace(/\.svg$/i, "");
    if (!clean) return null;
    const rows = this.sql
      .exec(
        `SELECT id, code, tier, cadence, name, is_public, status
         FROM submissions
         WHERE (id = ? OR code = ?) AND status IN ('approved', 'past')
         LIMIT 1`,
        clean,
        clean.toUpperCase(),
      )
      .toArray();
    return rows.length > 0 ? rows[0] : null;
  }

  getPublicFeed() {
    const rows = this.sql
      .exec(
        `SELECT s.id, s.amount_cny, s.cadence, s.tier, s.kind, s.is_public, s.name, s.url, s.github,
                s.avatar_url, s.tagline, s.email, s.status, s.created_at,
                r.using_apps_json, r.has_built, r.built_name, r.built_url,
                r.built_summary, r.allow_showcase, r.message, r.message_public
         FROM submissions s
         LEFT JOIN survey_responses r ON r.submission_id = s.id
         WHERE s.status IN ('approved', 'past')
         ORDER BY s.created_at ASC, s.rowid ASC`,
      )
      .toArray();
    const byIdentity = new Map();
    const projects = [];
    const seenProjects = new Set();
    const appCounts = new Map();
    let anonymousCount = 0;
    let firstSince = "";
    let latestSince = "";

    for (const row of rows) {
      const ts = formatSponsorTimestamp(row.created_at);
      if (ts.since) {
        if (!firstSince || ts.since < firstSince) firstSince = ts.since;
        if (!latestSince || ts.since > latestSince) latestSince = ts.since;
      }
      const apps = row.using_apps_json ? JSON.parse(row.using_apps_json) : [];
      for (const appId of apps) {
        const cleanApp = trimStr(appId, 64);
        if (cleanApp) appCounts.set(cleanApp, (appCounts.get(cleanApp) || 0) + 1);
      }
      if (!row.is_public) {
        anonymousCount += 1;
        continue;
      }

      const built =
        row.has_built && row.allow_showcase && row.built_name && row.built_url
          ? { name: row.built_name, url: row.built_url, summary: row.built_summary || "", author: row.name }
          : null;
      if (built && !seenProjects.has(built.url)) {
        seenProjects.add(built.url);
        projects.push(built);
      }

      const quote = row.message_public ? row.message : "";
      const key = resolvePublicIdentityKey(row);
      const existing = byIdentity.get(key);
      const rowStatus = row.status === "past" ? "past" : "active";

      if (!existing) {
        const epochSec = Number(row.created_at) || 0;
        byIdentity.set(key, {
          id: row.id,
          seat_no: byIdentity.size + 1,
          name: row.name,
          kind: row.kind,
          tier: row.tier,
          cadence: row.cadence,
          amount_cny: Number(row.amount_cny) || 0,
          support_count: 1,
          sponsored_at: epochSec,
          latest_sponsored_at: epochSec,
          since: ts.since,
          sponsored_at_label: ts.sponsored_at_label,
          latest_since: ts.since,
          latest_sponsored_at_label: ts.sponsored_at_label,
          url: row.url,
          github: row.github,
          avatar: row.avatar_url || "",
          tagline: row.tagline,
          using_apps: apps.slice(0, 32),
          quote,
          built_project: built,
          status: rowStatus,
        });
      } else {
        const epochSec = Number(row.created_at) || 0;
        existing.support_count += 1;
        existing.amount_cny += Number(row.amount_cny) || 0;
        existing.tier = resolveTier(existing.amount_cny);
        if (epochSec >= existing.latest_sponsored_at) {
          existing.latest_sponsored_at = epochSec;
          if (ts.since) existing.latest_since = ts.since;
          if (ts.sponsored_at_label) existing.latest_sponsored_at_label = ts.sponsored_at_label;
        }
        if (row.name) existing.name = row.name;
        if (row.url) existing.url = row.url;
        if (row.github) existing.github = row.github;
        if (row.avatar_url) existing.avatar = row.avatar_url;
        if (row.tagline) existing.tagline = row.tagline;
        if (quote) existing.quote = quote;
        if (built) existing.built_project = built;
        if (rowStatus === "active") existing.status = "active";
        if (row.cadence === "monthly" && rowStatus === "active") existing.cadence = "monthly";
        const mergedApps = [...new Set([...existing.using_apps, ...apps])];
        existing.using_apps = mergedApps.slice(0, 32);
      }
    }

    // Reverse chronological order: newest supporter at the top, preserving permanent #seat_no
    const sponsors = [...byIdentity.values()].sort(
      (a, b) => b.latest_sponsored_at - a.latest_sponsored_at || b.seat_no - a.seat_no,
    );
    const activePublicCount = sponsors.filter((s) => s.status !== "past").length;
    const topApps = [...appCounts.entries()]
      .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
      .slice(0, 4)
      .map(([appId]) => appId);

    return {
      sponsors,
      projects,
      summary: {
        public_count: activePublicCount,
        total_public_count: sponsors.length,
        anonymous_count: anonymousCount,
        first_since: firstSince,
        latest_since: latestSince,
        top_apps: topApps,
      },
    };
  }

  lookupByEmail(email) {
    const clean = trimStr(email, 160).toLowerCase();
    if (!clean) return [];
    return this.sql
      .exec(
        `SELECT id, code, amount_cny, cadence, tier, is_public, kind, name, url,
                avatar_url, tagline, status, subscription_id, customer_id, customer_portal_url,
                pending_profile_json, created_at
         FROM submissions
         WHERE LOWER(email) = ?
         ORDER BY updated_at DESC
         LIMIT 20`,
        clean,
      )
      .toArray();
  }

  async createMagicChallenge(email, nowSec = Math.floor(Date.now() / 1000)) {
    const clean = trimStr(email, 160).toLowerCase();
    this.sql.exec("DELETE FROM magic_codes WHERE expires_at < ? AND session_expires_at < ?", nowSec, nowSec);
    const matches = this.lookupByEmail(clean);
    if (matches.length === 0) {
      return { matched: false };
    }
    const id = generateTokenHex(12);
    const code = generateSixDigitCode();
    const magicToken = generateTokenHex(24);
    const codeHash = await sha256Hex(`${clean}:${code}`);
    const tokenHash = await sha256Hex(magicToken);
    this.sql.exec(
      `INSERT INTO magic_codes (id, email, code_hash, token_hash, session_hash, attempts, expires_at, session_expires_at, created_at)
       VALUES (?, ?, ?, ?, '', 0, ?, 0, ?)`,
      id,
      clean,
      codeHash,
      tokenHash,
      nowSec + MAGIC_CODE_TTL_SEC,
      nowSec,
    );
    return {
      matched: true,
      email: clean,
      code,
      magic_token: magicToken,
      expires_in_sec: MAGIC_CODE_TTL_SEC,
    };
  }

  async verifyMagicChallenge({ email = "", code = "", magicToken = "" }, nowSec = Math.floor(Date.now() / 1000)) {
    let row = null;
    if (magicToken) {
      const tokenHash = await sha256Hex(trimStr(magicToken, 128));
      const rows = this.sql
        .exec("SELECT * FROM magic_codes WHERE token_hash = ? AND expires_at >= ? ORDER BY created_at DESC LIMIT 1", tokenHash, nowSec)
        .toArray();
      if (rows.length > 0) row = rows[0];
    } else if (email && code) {
      const cleanEmail = trimStr(email, 160).toLowerCase();
      const cleanCode = trimStr(code, 16);
      const rows = this.sql
        .exec("SELECT * FROM magic_codes WHERE email = ? AND expires_at >= ? ORDER BY created_at DESC LIMIT 1", cleanEmail, nowSec)
        .toArray();
      if (rows.length > 0) {
        const candidate = rows[0];
        if (candidate.attempts >= 5) {
          return { ok: false, error: "Too many failed attempts; request a new code", statusCode: 429 };
        }
        const expectedHash = await sha256Hex(`${cleanEmail}:${cleanCode}`);
        if (!constantTimeEqual(candidate.code_hash, expectedHash)) {
          this.sql.exec("UPDATE magic_codes SET attempts = attempts + 1 WHERE id = ?", candidate.id);
          return { ok: false, error: "Invalid verification code", statusCode: 401 };
        }
        row = candidate;
      }
    }

    if (!row) {
      return { ok: false, error: "Invalid or expired verification code", statusCode: 401 };
    }

    const sessionToken = generateTokenHex(24);
    const sessionHash = await sha256Hex(sessionToken);
    // Invalidate one-time code/token while activating 24h session
    this.sql.exec(
      "UPDATE magic_codes SET session_hash = ?, expires_at = 0, session_expires_at = ? WHERE id = ?",
      sessionHash,
      nowSec + MANAGE_SESSION_TTL_SEC,
      row.id,
    );

    const records = this.lookupByEmail(row.email);
    const totalAmount = records
      .filter((r) => r.status !== "rejected")
      .reduce((sum, r) => sum + (Number(r.amount_cny) || 0), 0);
    return {
      ok: true,
      email: row.email,
      manage_session: sessionToken,
      summary: {
        total_amount_cny: totalAmount,
        effective_tier: resolveTier(totalAmount),
        records_count: records.length,
      },
      records: records.map((r) => ({
        id: r.id,
        code: r.code,
        amount_cny: r.amount_cny,
        cadence: r.cadence,
        tier: r.tier,
        is_public: Boolean(r.is_public),
        kind: r.kind,
        name: r.name,
        url: r.url,
        avatar_url: r.avatar_url,
        tagline: r.tagline,
        status: r.status,
        customer_id: r.customer_id || "",
        portal_url: r.customer_portal_url || "",
        has_pending_revision: Boolean(r.pending_profile_json),
        pending_revision: r.pending_profile_json ? JSON.parse(r.pending_profile_json) : null,
      })),
    };
  }

  async updateProfile(id, auth, patch, nowSec = Math.floor(Date.now() / 1000)) {
    const authOpts = typeof auth === "string" ? { editToken: auth } : (auth || {});
    const row = await this._authorizeSubmission(id, authOpts, nowSec);
    if (!row) return { ok: false, error: "Invalid credentials", statusCode: 403 };

    const urlCheck = validateHttpsUrl(patch.url, "url");
    if (!urlCheck.ok) return { ok: false, error: urlCheck.error, statusCode: 400 };
    const avatarCheck = parseAndValidateAvatarData(patch.avatar_data);
    if (!avatarCheck.ok) return { ok: false, error: avatarCheck.error, statusCode: 400 };
    const resolvedAvatar = avatarCheck.value || patch._resolved_avatar || null;

    const nextIsPublic = patch.is_public === undefined ? Boolean(row.is_public) : Boolean(patch.is_public);
    const nextName = nextIsPublic ? (trimStr(patch.name, 80) || row.name) : row.name;
    if (nextIsPublic && !nextName) {
      return { ok: false, error: "name is required when public display is enabled", statusCode: 400 };
    }
    const nextTagline = nextIsPublic ? trimStr(patch.tagline, 140) : "";
    const nextUrl = nextIsPublic ? urlCheck.value : "";

    const oldHost = hostnameOf(row.url);
    const newHost = hostnameOf(nextUrl);
    const externalLinkChanged = Boolean(newHost && newHost !== oldHost);
    const explicitUploadProvided = Boolean(nextIsPublic && avatarCheck.value);

    // Anti-defacement: if already approved on the public wall and user introduces a new
    // external domain or new uploaded image, keep current approved profile live while
    // queuing the revision for maintainer confirmation.
    if (row.status === "approved" && (externalLinkChanged || explicitUploadProvided)) {
      let stagedAvatarUrl = row.avatar_url;
      if (nextIsPublic && resolvedAvatar) {
        stagedAvatarUrl = this.saveAvatar(`rev_${id}`, resolvedAvatar, nowSec);
      }
      const pendingRevision = {
        name: nextName,
        url: nextUrl,
        tagline: nextTagline,
        avatar_url: stagedAvatarUrl,
        is_public: nextIsPublic ? 1 : 0,
        submitted_at: nowSec,
      };
      this.sql.exec(
        "UPDATE submissions SET pending_profile_json = ?, updated_at = ? WHERE id = ?",
        JSON.stringify(pendingRevision),
        nowSec,
        id,
      );
      return {
        ok: true,
        id,
        code: row.code,
        status: row.status,
        queued_revision: true,
        pending_revision: pendingRevision,
      };
    }

    let finalAvatarUrl = nextIsPublic ? row.avatar_url : "";
    if (nextIsPublic && resolvedAvatar && (explicitUploadProvided || !finalAvatarUrl)) {
      finalAvatarUrl = this.saveAvatar(id, resolvedAvatar, nowSec);
    }
    this.sql.exec(
      `UPDATE submissions
       SET is_public = ?, name = ?, url = ?, tagline = ?, avatar_url = ?, pending_profile_json = '', updated_at = ?
       WHERE id = ?`,
      nextIsPublic ? 1 : 0,
      nextName,
      nextUrl,
      nextTagline,
      finalAvatarUrl,
      nowSec,
      id,
    );
    return { ok: true, id, code: row.code, status: row.status, queued_revision: false };
  }

  reviewRevision(idOrCode, action, nowSec = Math.floor(Date.now() / 1000)) {
    const target = trimStr(idOrCode, 64);
    const rows = this.sql
      .exec("SELECT * FROM submissions WHERE id = ? OR code = ? LIMIT 1", target, target.toUpperCase())
      .toArray();
    if (rows.length === 0) return { ok: false, error: "submission not found", statusCode: 404 };
    const row = rows[0];
    if (!row.pending_profile_json) {
      return { ok: false, error: "no pending revision", statusCode: 400 };
    }
    if (action === "reject") {
      this.sql.exec("UPDATE submissions SET pending_profile_json = '', updated_at = ? WHERE id = ?", nowSec, row.id);
      this.sql.exec("DELETE FROM avatars WHERE sponsor_id = ?", `rev_${row.id}`);
      return { ok: true, id: row.id, code: row.code, revision: "rejected" };
    }
    if (action !== "approve") {
      return { ok: false, error: "action must be approve or reject", statusCode: 400 };
    }
    const rev = JSON.parse(row.pending_profile_json);
    let finalAvatarUrl = rev.avatar_url || row.avatar_url;
    const revAvatar = this.getAvatar(`rev_${row.id}`);
    if (revAvatar) {
      const extMap = {
        "image/webp": "webp",
        "image/png": "png",
        "image/jpeg": "jpg",
        "image/x-icon": "ico",
        "image/svg+xml": "svg",
      };
      const ext = extMap[revAvatar.mime] || "png";
      this.sql.exec(
        `INSERT INTO avatars (sponsor_id, mime, data_base64, byte_length, updated_at)
         VALUES (?, ?, ?, ?, ?)
         ON CONFLICT(sponsor_id) DO UPDATE SET
           mime = excluded.mime, data_base64 = excluded.data_base64,
           byte_length = excluded.byte_length, updated_at = excluded.updated_at`,
        row.id,
        revAvatar.mime,
        revAvatar.data_base64,
        revAvatar.data_base64.length,
        nowSec,
      );
      this.sql.exec("DELETE FROM avatars WHERE sponsor_id = ?", `rev_${row.id}`);
      finalAvatarUrl = `${this.apiPublicBase}/avatar/${row.id}.${ext}?v=${nowSec}`;
    }
    this.sql.exec(
      `UPDATE submissions
       SET is_public = ?, name = ?, url = ?, tagline = ?, avatar_url = ?, pending_profile_json = '', updated_at = ?
       WHERE id = ?`,
      rev.is_public ?? row.is_public,
      rev.name || row.name,
      rev.url ?? row.url,
      rev.tagline ?? row.tagline,
      finalAvatarUrl,
      nowSec,
      row.id,
    );
    return { ok: true, id: row.id, code: row.code, revision: "approved" };
  }

  createInvite({ amount_cny, cadence = "once", kind = "brand", preset_name = "", note = "" }, nowSec = Math.floor(Date.now() / 1000)) {
    const amount = Math.round(Number(amount_cny));
    if (!Number.isFinite(amount) || amount < MIN_AMOUNT_CNY || amount > MAX_AMOUNT_CNY) {
      return { ok: false, error: "Invalid invite amount", statusCode: 400 };
    }
    const cleanCadence = ALLOWED_CADENCES.has(cadence) ? cadence : "once";
    const cleanKind = ALLOWED_KINDS.has(kind) ? kind : "brand";
    const code = "inv_" + generateTokenHex(8);
    const tier = resolveTier(amount);
    this.sql.exec(
      `INSERT INTO invites (code, amount_cny, cadence, tier, kind, preset_name, note, redeemed_submission_id, created_at, redeemed_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, '', ?, 0)`,
      code,
      amount,
      cleanCadence,
      tier,
      cleanKind,
      trimStr(preset_name, 80),
      trimStr(note, 200),
      nowSec,
    );
    return {
      ok: true,
      code,
      amount_cny: amount,
      cadence: cleanCadence,
      tier,
      kind: cleanKind,
      preset_name: trimStr(preset_name, 80),
      note: trimStr(note, 200),
    };
  }

  getInvite(code) {
    const clean = trimStr(code, 64);
    if (!clean) return null;
    const rows = this.sql.exec("SELECT * FROM invites WHERE code = ? LIMIT 1", clean).toArray();
    if (rows.length === 0) return null;
    const r = rows[0];
    return {
      code: r.code,
      amount_cny: r.amount_cny,
      cadence: r.cadence,
      tier: r.tier,
      kind: r.kind,
      preset_name: r.preset_name,
      redeemed: Boolean(r.redeemed_submission_id),
    };
  }

  async redeemInvite(inviteCode, body, ipHash, nowSec = Math.floor(Date.now() / 1000)) {
    const cleanCode = trimStr(inviteCode, 64);
    const rows = this.sql.exec("SELECT * FROM invites WHERE code = ? LIMIT 1", cleanCode).toArray();
    if (rows.length === 0) return { ok: false, error: "Invite link does not exist", statusCode: 404 };
    const inv = rows[0];
    if (inv.redeemed_submission_id) {
      return { ok: false, error: "This invite link has already been claimed", statusCode: 409 };
    }
    const validated = validateSubmissionInput({
      ...body,
      amount_cny: inv.amount_cny,
      cadence: inv.cadence,
      channel: "invite",
      kind: body?.kind || inv.kind,
    });
    if (!validated.ok) return { ok: false, error: validated.error, statusCode: 400 };
    if (!validated.value.avatar && body?._resolved_avatar) {
      validated.value.avatar = body._resolved_avatar;
    }

    const created = await this.createSubmission(validated.value, {
      ipHash,
      initialStatus: "approved",
      inviteCode: cleanCode,
      nowSec,
    });
    this.sql.exec(
      "UPDATE invites SET redeemed_submission_id = ?, redeemed_at = ? WHERE code = ?",
      created.id,
      nowSec,
      cleanCode,
    );
    return { ok: true, data: created, invite: inv };
  }

  async manualAddSponsor(body, nowSec = Math.floor(Date.now() / 1000)) {
    const validated = validateSubmissionInput({
      ...body,
      channel: body?.channel || "direct",
      cadence: body?.cadence || "once",
    });
    if (!validated.ok) return { ok: false, error: validated.error, statusCode: 400 };
    if (!validated.value.avatar && body?._resolved_avatar) {
      validated.value.avatar = body._resolved_avatar;
    }
    const createdAt =
      Number.isFinite(Number(body?.created_at)) && Number(body.created_at) > 946684800
        ? Math.floor(Number(body.created_at))
        : nowSec;
    const rawStatus = trimStr(body?.status || "approved", 24).toLowerCase();
    const initialStatus = ALLOWED_ADMIN_STATUSES.has(rawStatus) ? rawStatus : "approved";
    const created = await this.createSubmission(validated.value, {
      ipHash: "admin",
      initialStatus,
      nowSec: createdAt,
    });
    if (body?.review_note) {
      this.sql.exec(
        "UPDATE submissions SET review_note = ?, updated_at = ? WHERE id = ?",
        trimStr(body.review_note, 240),
        nowSec,
        created.id,
      );
    }
    const rawMessage = body?.message !== undefined ? body.message : body?.quote || "";
    const msgPublic = body?.message_public !== undefined ? Boolean(body.message_public) : Boolean(body?.quote);
    if (rawMessage || Array.isArray(body?.using_apps) || body?.other_app || body?.built_url || body?.built_name) {
      const hasBuilt = Boolean(body.built_name || body.built_url);
      const surveyCheck = validateSurveyInput({
        using_apps: body.using_apps || [],
        other_app: body.other_app || "",
        has_built: hasBuilt,
        built_name: body.built_name || "",
        built_url: body.built_url || "",
        built_summary: body.built_summary || "",
        allow_showcase: body.allow_showcase !== undefined ? Boolean(body.allow_showcase) : Boolean(body.built_name && body.built_url),
        message: rawMessage,
        message_public: msgPublic,
      });
      if (!surveyCheck.ok) {
        this.adminDeleteSponsor(created.id);
        return { ok: false, error: surveyCheck.error, statusCode: 400 };
      }
      this._upsertSurveyRow(created.id, surveyCheck.value, nowSec);
    }
    return { ok: true, data: created };
  }

  adminUpdateSponsor(idOrCode, patch = {}, nowSec = Math.floor(Date.now() / 1000)) {
    const target = trimStr(idOrCode, 64);
    if (!target) return { ok: false, error: "id or code is required", statusCode: 400 };
    const rows = this.sql
      .exec("SELECT * FROM submissions WHERE id = ? OR code = ? LIMIT 1", target, target.toUpperCase())
      .toArray();
    if (rows.length === 0) return { ok: false, error: "submission not found", statusCode: 404 };
    const row = rows[0];

    const nextAmount =
      patch.amount_cny !== undefined && patch.amount_cny !== null && patch.amount_cny !== ""
        ? Math.round(Number(patch.amount_cny))
        : Number(row.amount_cny);
    if (!Number.isFinite(nextAmount) || nextAmount < MIN_AMOUNT_CNY || nextAmount > MAX_AMOUNT_CNY) {
      return { ok: false, error: `amount_cny must be between ${MIN_AMOUNT_CNY} and ${MAX_AMOUNT_CNY}`, statusCode: 400 };
    }

    const nextCadence =
      patch.cadence !== undefined ? trimStr(patch.cadence, 20).toLowerCase() : row.cadence;
    if (!ALLOWED_CADENCES.has(nextCadence)) {
      return { ok: false, error: "cadence must be once or monthly", statusCode: 400 };
    }

    const nextChannel =
      patch.channel !== undefined ? trimStr(patch.channel, 20).toLowerCase() : row.channel;
    if (!ALLOWED_CHANNELS.has(nextChannel)) {
      return { ok: false, error: "channel must be direct, wechat, alipay, card or invite", statusCode: 400 };
    }

    const nextKind =
      patch.kind !== undefined ? trimStr(patch.kind, 20).toLowerCase() : row.kind;
    if (!ALLOWED_KINDS.has(nextKind)) {
      return { ok: false, error: "kind must be individual, brand or project", statusCode: 400 };
    }

    const nextStatus =
      patch.status !== undefined ? trimStr(patch.status, 24).toLowerCase() : row.status;
    if (!ALLOWED_ADMIN_STATUSES.has(nextStatus)) {
      return { ok: false, error: "status must be pending, paid_claimed, approved, past, or rejected", statusCode: 400 };
    }

    const nextIsPublic = patch.is_public === undefined ? Boolean(row.is_public) : Boolean(patch.is_public);
    const nextName = patch.name !== undefined ? trimStr(patch.name, 80) : row.name;
    if (nextIsPublic && !nextName) {
      return { ok: false, error: "name is required when public display is enabled", statusCode: 400 };
    }

    const urlCheck = patch.url !== undefined ? validateHttpsUrl(patch.url, "url") : { ok: true, value: row.url };
    if (!urlCheck.ok) return { ok: false, error: urlCheck.error, statusCode: 400 };

    const ghCheck = patch.github !== undefined ? validateHttpsUrl(patch.github, "github") : { ok: true, value: row.github };
    if (!ghCheck.ok) return { ok: false, error: ghCheck.error, statusCode: 400 };

    const emailCheck = patch.email !== undefined ? validateEmail(patch.email) : { ok: true, value: row.email };
    if (!emailCheck.ok) return { ok: false, error: emailCheck.error, statusCode: 400 };

    const nextTagline = patch.tagline !== undefined ? trimStr(patch.tagline, 140) : row.tagline;
    const nextReviewNote = patch.review_note !== undefined ? trimStr(patch.review_note, 240) : row.review_note;

    let nextCreatedAt = Number(row.created_at) || nowSec;
    if (patch.created_at !== undefined && patch.created_at !== null && patch.created_at !== "") {
      const tsNum = Math.floor(Number(patch.created_at));
      if (!Number.isFinite(tsNum) || tsNum < 946684800 || tsNum > 4102444800) {
        return { ok: false, error: "created_at must be a valid unix timestamp", statusCode: 400 };
      }
      nextCreatedAt = tsNum;
    }

    const avatarCheck = patch.avatar_data ? parseAndValidateAvatarData(patch.avatar_data) : { ok: true, value: null };
    if (!avatarCheck.ok) return { ok: false, error: avatarCheck.error, statusCode: 400 };

    let nextAvatarUrl = row.avatar_url;
    if (patch.clear_avatar === true) {
      this.sql.exec("DELETE FROM avatars WHERE sponsor_id = ?", row.id);
      nextAvatarUrl = "";
    } else if (avatarCheck.value) {
      nextAvatarUrl = this.saveAvatar(row.id, avatarCheck.value, nowSec);
    } else if (patch._resolved_avatar) {
      nextAvatarUrl = this.saveAvatar(row.id, patch._resolved_avatar, nowSec);
    } else if (patch.avatar_url !== undefined) {
      const rawAv = trimStr(patch.avatar_url, 300);
      if (!rawAv) {
        this.sql.exec("DELETE FROM avatars WHERE sponsor_id = ?", row.id);
        nextAvatarUrl = "";
      } else if (rawAv.startsWith("/api/")) {
        nextAvatarUrl = rawAv;
      } else {
        const avUrlCheck = validateHttpsUrl(rawAv, "avatar_url");
        if (!avUrlCheck.ok) return { ok: false, error: avUrlCheck.error, statusCode: 400 };
        nextAvatarUrl = avUrlCheck.value;
      }
    }

    const surveyKeys = [
      "using_apps",
      "other_app",
      "has_built",
      "built_name",
      "built_url",
      "built_summary",
      "allow_showcase",
      "message",
      "message_public",
      "quote",
    ];
    const hasSurveyPatch = surveyKeys.some((k) => patch[k] !== undefined);
    let validatedSurvey = null;
    if (hasSurveyPatch) {
      const existingSurveyRows = this.sql
        .exec("SELECT * FROM survey_responses WHERE submission_id = ? LIMIT 1", row.id)
        .toArray();
      const prev = existingSurveyRows[0] || null;
      const mergedBuiltName = patch.built_name !== undefined ? patch.built_name : (prev?.built_name || "");
      const mergedBuiltUrl = patch.built_url !== undefined ? patch.built_url : (prev?.built_url || "");
      const mergedBuiltSummary = patch.built_summary !== undefined ? patch.built_summary : (prev?.built_summary || "");
      const mergedHasBuilt =
        patch.has_built !== undefined
          ? Boolean(patch.has_built)
          : Boolean(trimStr(String(mergedBuiltName), 80) || trimStr(String(mergedBuiltUrl), 300));
      const mergedMessage =
        patch.message !== undefined
          ? patch.message
          : patch.quote !== undefined
            ? patch.quote
            : (prev?.message || "");
      const mergedMsgPublic =
        patch.message_public !== undefined
          ? Boolean(patch.message_public)
          : patch.quote !== undefined
            ? Boolean(patch.quote)
            : Boolean(prev?.message_public);

      const sCheck = validateSurveyInput({
        using_apps:
          patch.using_apps !== undefined
            ? patch.using_apps
            : prev?.using_apps_json
              ? JSON.parse(prev.using_apps_json)
              : [],
        other_app: patch.other_app !== undefined ? patch.other_app : (prev?.other_app || ""),
        has_built: mergedHasBuilt,
        built_name: mergedBuiltName,
        built_url: mergedBuiltUrl,
        built_summary: mergedBuiltSummary,
        allow_showcase:
          patch.allow_showcase !== undefined
            ? Boolean(patch.allow_showcase)
            : prev
              ? Boolean(prev.allow_showcase)
              : Boolean(mergedBuiltName && mergedBuiltUrl),
        message: mergedMessage,
        message_public: mergedMsgPublic,
      });
      if (!sCheck.ok) return { ok: false, error: sCheck.error, statusCode: 400 };
      validatedSurvey = sCheck.value;
    }

    const nextPendingJson = patch.clear_pending_revision ? "" : row.pending_profile_json;
    this.sql.exec(
      `UPDATE submissions
       SET amount_cny = ?, cadence = ?, tier = ?, channel = ?, is_public = ?, kind = ?,
           name = ?, url = ?, github = ?, avatar_url = ?, tagline = ?, email = ?,
           status = ?, review_note = ?, pending_profile_json = ?, created_at = ?, updated_at = ?
       WHERE id = ?`,
      nextAmount,
      nextCadence,
      resolveTier(nextAmount),
      nextChannel,
      nextIsPublic ? 1 : 0,
      nextKind,
      nextName,
      urlCheck.value,
      ghCheck.value,
      nextAvatarUrl,
      nextTagline,
      emailCheck.value,
      nextStatus,
      nextReviewNote,
      nextPendingJson,
      nextCreatedAt,
      nowSec,
      row.id,
    );

    if (validatedSurvey) {
      const surveyIsEmpty =
        validatedSurvey.using_apps.length === 0 &&
        !validatedSurvey.other_app &&
        !validatedSurvey.has_built &&
        !validatedSurvey.message;
      if (surveyIsEmpty) {
        this.sql.exec("DELETE FROM survey_responses WHERE submission_id = ?", row.id);
      } else {
        this._upsertSurveyRow(row.id, validatedSurvey, nowSec);
      }
    }

    return {
      ok: true,
      id: row.id,
      code: row.code,
      status: nextStatus,
      tier: resolveTier(nextAmount),
      avatar_url: nextAvatarUrl,
    };
  }

  adminDeleteSponsor(idOrCode) {
    const target = trimStr(idOrCode, 64);
    if (!target) return { ok: false, error: "id or code is required", statusCode: 400 };
    const rows = this.sql
      .exec("SELECT id, code, name FROM submissions WHERE id = ? OR code = ? LIMIT 1", target, target.toUpperCase())
      .toArray();
    if (rows.length === 0) return { ok: false, error: "submission not found", statusCode: 404 };
    const row = rows[0];
    this.sql.exec("DELETE FROM submissions WHERE id = ?", row.id);
    this.sql.exec("DELETE FROM survey_responses WHERE submission_id = ?", row.id);
    this.sql.exec("DELETE FROM avatars WHERE sponsor_id IN (?, ?)", row.id, `rev_${row.id}`);
    this.sql.exec(
      "UPDATE invites SET redeemed_submission_id = ? WHERE redeemed_submission_id = ?",
      `deleted:${row.id}`,
      row.id,
    );
    return { ok: true, deleted: true, id: row.id, code: row.code, name: row.name };
  }

  adminDeleteInvite(code) {
    const clean = trimStr(code, 64);
    if (!clean) return { ok: false, error: "invite code is required", statusCode: 400 };
    const rows = this.sql.exec("SELECT code, redeemed_submission_id FROM invites WHERE code = ? LIMIT 1", clean).toArray();
    if (rows.length === 0) return { ok: false, error: "invite not found", statusCode: 404 };
    if (rows[0].redeemed_submission_id) {
      return { ok: false, error: "cannot delete an already redeemed invite", statusCode: 409 };
    }
    this.sql.exec("DELETE FROM invites WHERE code = ?", clean);
    return { ok: true, deleted: true, code: clean };
  }

  listPending(limit = 50) {
    const maxRows = Math.max(1, Math.min(200, Number(limit) || 50));
    const rows = this.sql
      .exec(
        `SELECT s.id, s.code, s.amount_cny, s.cadence, s.tier, s.channel, s.is_public, s.kind,
                s.name, s.url, s.github, s.avatar_url, s.tagline, s.email, s.status,
                s.review_note, s.created_at, s.updated_at,
                r.using_apps_json, r.other_app, r.has_built, r.built_name,
                r.built_url, r.built_summary, r.allow_showcase, r.message, r.message_public
         FROM submissions s
         LEFT JOIN survey_responses r ON r.submission_id = s.id
         WHERE s.status IN ('pending', 'paid_claimed')
         ORDER BY CASE s.status WHEN 'paid_claimed' THEN 0 ELSE 1 END, s.updated_at DESC
         LIMIT ?`,
        maxRows,
      )
      .toArray();
    return rows.map((row) => ({
      id: row.id,
      code: row.code,
      amount_cny: row.amount_cny,
      cadence: row.cadence,
      tier: row.tier,
      channel: row.channel,
      is_public: Boolean(row.is_public),
      kind: row.kind,
      name: row.name,
      url: row.url,
      github: row.github,
      avatar_url: row.avatar_url,
      tagline: row.tagline,
      email: row.email,
      status: row.status,
      review_note: row.review_note,
      created_at: row.created_at,
      updated_at: row.updated_at,
      survey:
        row.using_apps_json !== null && row.using_apps_json !== undefined
          ? {
              using_apps: JSON.parse(row.using_apps_json || "[]"),
              other_app: row.other_app || "",
              has_built: Boolean(row.has_built),
              built_name: row.built_name || "",
              built_url: row.built_url || "",
              built_summary: row.built_summary || "",
              allow_showcase: Boolean(row.allow_showcase),
              message: row.message || "",
              message_public: Boolean(row.message_public),
            }
          : null,
    }));
  }

  reviewSubmission(idOrCode, status, note = "", nowSec = Math.floor(Date.now() / 1000)) {
    if (!ALLOWED_REVIEW_STATUSES.has(status)) {
      return { ok: false, error: "status must be approved or rejected", statusCode: 400 };
    }
    const target = trimStr(idOrCode, 64);
    if (!target) {
      return { ok: false, error: "id or code is required", statusCode: 400 };
    }
    const rows = this.sql
      .exec("SELECT id, code FROM submissions WHERE id = ? OR code = ?", target, target.toUpperCase())
      .toArray();
    if (rows.length === 0) {
      return { ok: false, error: "submission not found", statusCode: 404 };
    }
    const cleanNote = trimStr(note, 240);
    this.sql.exec(
      "UPDATE submissions SET status = ?, review_note = ?, updated_at = ? WHERE id = ?",
      status,
      cleanNote,
      nowSec,
      rows[0].id,
    );
    return { ok: true, id: rows[0].id, code: rows[0].code, status };
  }

  getSurveyStats() {
    const rows = this.sql
      .exec(
        `SELECT r.submission_id, r.using_apps_json, r.other_app, r.has_built,
                r.built_name, r.built_url, r.message, r.message_public, r.updated_at,
                s.name, s.code, s.amount_cny
         FROM survey_responses r
         LEFT JOIN submissions s ON s.id = r.submission_id
         ORDER BY r.updated_at DESC`,
      )
      .toArray();
    const appCounts = {};
    let builtCount = 0;
    let publicMessages = 0;
    let privateMessages = 0;
    const messagesList = [];
    for (const row of rows) {
      for (const app of JSON.parse(row.using_apps_json || "[]")) {
        appCounts[app] = (appCounts[app] || 0) + 1;
      }
      if (row.has_built) builtCount += 1;
      if (row.message) {
        if (row.message_public) publicMessages += 1;
        else privateMessages += 1;
        messagesList.push({
          id: row.submission_id,
          code: row.code || "FEEDBACK",
          name: row.name || "匿名",
          amount_cny: row.amount_cny || 0,
          message: row.message,
          is_public: Boolean(row.message_public),
          updated_at: row.updated_at,
        });
      }
    }
    const rankedApps = Object.entries(appCounts)
      .sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]))
      .map(([app, count]) => ({ app, count }));
    return {
      responses_total: rows.length,
      ranked_apps: rankedApps,
      built_projects_reported: builtCount,
      public_messages: publicMessages,
      private_messages: privateMessages,
      messages: messagesList.slice(0, 50),
    };
  }

  getAdminOverview() {
    const fin = this.sql
      .exec(
        `SELECT
           COALESCE(SUM(CASE WHEN status = 'approved' AND cadence = 'monthly' THEN amount_cny ELSE 0 END), 0) AS mrr_cny,
           COALESCE(SUM(CASE WHEN status = 'approved' AND cadence != 'monthly' THEN amount_cny ELSE 0 END), 0) AS onetime_cny,
           COUNT(CASE WHEN status = 'approved' THEN 1 END) AS active_count,
           COUNT(CASE WHEN status = 'approved' AND is_public = 1 THEN 1 END) AS public_count,
           COUNT(CASE WHEN status = 'approved' AND is_public = 0 THEN 1 END) AS anon_count
         FROM submissions`,
      )
      .toArray()[0] || { mrr_cny: 0, onetime_cny: 0, active_count: 0, public_count: 0, anon_count: 0 };

    const pendingRevisions = this.sql
      .exec(
        `SELECT id, code, name, url, tagline, avatar_url, pending_profile_json, updated_at
         FROM submissions
         WHERE pending_profile_json != ''
         ORDER BY updated_at DESC`,
      )
      .toArray()
      .map((r) => ({
        id: r.id,
        code: r.code,
        current: { name: r.name, url: r.url, tagline: r.tagline, avatar_url: r.avatar_url },
        proposed: JSON.parse(r.pending_profile_json),
        updated_at: r.updated_at,
      }));

    const invites = this.sql
      .exec("SELECT * FROM invites ORDER BY created_at DESC LIMIT 50")
      .toArray()
      .map((r) => ({
        code: r.code,
        amount_cny: r.amount_cny,
        cadence: r.cadence,
        tier: r.tier,
        kind: r.kind,
        preset_name: r.preset_name,
        note: r.note,
        redeemed: Boolean(r.redeemed_submission_id),
        created_at: r.created_at,
      }));

    // Map public identity keys to permanent #seat_no (same order as getPublicFeed)
    const seatByIdentity = new Map();
    const publicAscRows = this.sql
      .exec(
        `SELECT id, name, url, github, email
         FROM submissions
         WHERE status IN ('approved', 'past') AND is_public = 1
         ORDER BY created_at ASC, rowid ASC`,
      )
      .toArray();
    for (const pr of publicAscRows) {
      const key = resolvePublicIdentityKey(pr);
      if (!seatByIdentity.has(key)) {
        seatByIdentity.set(key, seatByIdentity.size + 1);
      }
    }

    const allRows = this.sql
      .exec(
        `SELECT s.id, s.code, s.amount_cny, s.cadence, s.tier, s.channel, s.is_public, s.kind,
                s.name, s.url, s.github, s.avatar_url, s.tagline, s.email, s.status,
                s.review_note, s.pending_profile_json, s.created_at, s.updated_at,
                r.using_apps_json, r.other_app, r.has_built, r.built_name, r.built_url,
                r.built_summary, r.allow_showcase, r.message, r.message_public
         FROM submissions s
         LEFT JOIN survey_responses r ON r.submission_id = s.id
         ORDER BY s.created_at DESC, s.rowid DESC
         LIMIT 500`,
      )
      .toArray();

    const allSponsors = allRows.map((r) => {
      const ts = formatSponsorTimestamp(r.created_at);
      const seatKey = r.is_public && (r.status === "approved" || r.status === "past")
        ? resolvePublicIdentityKey(r)
        : "";
      return {
        id: r.id,
        code: r.code,
        seat_no: seatKey ? (seatByIdentity.get(seatKey) || 0) : 0,
        amount_cny: Number(r.amount_cny) || 0,
        cadence: r.cadence,
        tier: r.tier,
        channel: r.channel,
        is_public: Boolean(r.is_public),
        kind: r.kind,
        name: r.name,
        url: r.url,
        github: r.github,
        avatar_url: r.avatar_url,
        tagline: r.tagline,
        email: r.email || "",
        status: r.status,
        review_note: r.review_note || "",
        has_pending_revision: Boolean(r.pending_profile_json),
        using_apps: r.using_apps_json ? JSON.parse(r.using_apps_json) : [],
        other_app: r.other_app || "",
        has_built: Boolean(r.has_built),
        built_name: r.built_name || "",
        built_url: r.built_url || "",
        built_summary: r.built_summary || "",
        allow_showcase: Boolean(r.allow_showcase),
        message: r.message || "",
        message_public: Boolean(r.message_public),
        quote: r.message_public ? (r.message || "") : "",
        built_project:
          r.has_built && r.allow_showcase && r.built_name && r.built_url
            ? { name: r.built_name, url: r.built_url, summary: r.built_summary || "" }
            : null,
        created_at: Number(r.created_at) || 0,
        updated_at: Number(r.updated_at) || 0,
        since: ts.since,
        sponsored_at_label: ts.sponsored_at_label,
      };
    });

    const approved = allSponsors.filter((r) => r.status === "approved" || r.status === "past");
    const pending = this.listPending(50);
    const surveyStats = this.getSurveyStats();

    return {
      metrics: {
        active_mrr_cny: Number(fin.mrr_cny || 0),
        onetime_approved_cny: Number(fin.onetime_cny || 0),
        active_sponsors_count: Number(fin.active_count || 0),
        public_sponsors_count: Number(fin.public_count || 0),
        anonymous_sponsors_count: Number(fin.anon_count || 0),
        pending_count: pending.length,
        revision_count: pendingRevisions.length,
        total_records_count: allSponsors.length,
      },
      pending,
      pending_revisions: pendingRevisions,
      invites,
      approved,
      all_sponsors: allSponsors,
      survey: surveyStats,
    };
  }
}

export function createSponsorStub(store) {
  return {
    async submit(validated, ipHash) {
      const rate = store.checkAndRecordRateLimit(ipHash);
      if (!rate.allowed) {
        return {
          ok: false,
          statusCode: 429,
          error: "Too many submissions from this network; please try again in 10 minutes.",
        };
      }
      const data = await store.createSubmission(validated, { ipHash });
      return { ok: true, data };
    },
    async confirm(id, editToken) {
      return store.confirmPayment(id, editToken);
    },
    async saveSurvey(id, editToken, validated) {
      return store.saveSurvey(id, editToken, validated);
    },
    async saveStandaloneFeedback(validated, ipHash) {
      return store.saveStandaloneFeedback(validated, ipHash);
    },
    async activateSubscription(params) {
      return store.activateSubscription(params);
    },
    async cancelSubscription(params) {
      return store.cancelSubscription(params);
    },
    async getPublicFeed() {
      return store.getPublicFeed();
    },
    async getPublicBoardItems() {
      return store.getPublicBoardItems();
    },
    async checkAdminAuthAllowed(ipHash) {
      return store.checkAdminAuthAllowed(ipHash);
    },
    async recordAdminAuthFailure(ipHash) {
      return store.recordAdminAuthFailure(ipHash);
    },
    async getAvatar(key) {
      return store.getAvatar(key);
    },
    async getBadgeInfo(idOrCode) {
      return store.getBadgeInfo(idOrCode);
    },
    async lookupByEmail(email) {
      return store.lookupByEmail(email);
    },
    async createMagicChallenge(email) {
      return store.createMagicChallenge(email);
    },
    async verifyMagicChallenge(params) {
      return store.verifyMagicChallenge(params);
    },
    async updateProfile(id, auth, patch) {
      return store.updateProfile(id, auth, patch);
    },
    async reviewRevision(idOrCode, action) {
      return store.reviewRevision(idOrCode, action);
    },
    async createInvite(params) {
      return store.createInvite(params);
    },
    async getInvite(code) {
      return store.getInvite(code);
    },
    async redeemInvite(code, body, ipHash) {
      return store.redeemInvite(code, body, ipHash);
    },
    async manualAddSponsor(body) {
      return store.manualAddSponsor(body);
    },
    async adminUpdateSponsor(idOrCode, patch) {
      return store.adminUpdateSponsor(idOrCode, patch);
    },
    async adminDeleteSponsor(idOrCode) {
      return store.adminDeleteSponsor(idOrCode);
    },
    async adminDeleteInvite(code) {
      return store.adminDeleteInvite(code);
    },
    async listPending(limit) {
      return store.listPending(limit);
    },
    async review(idOrCode, status, note) {
      return store.reviewSubmission(idOrCode, status, note);
    },
    async getSurveyStats() {
      return store.getSurveyStats();
    },
    async getAdminOverview() {
      return store.getAdminOverview();
    },
  };
}

function jsonResponse(payload, status = 200) {
  return new Response(JSON.stringify(payload, null, 2) + "\n", {
    status,
    headers: {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "private, no-store, max-age=0",
      "x-content-type-options": "nosniff",
      "x-etaf-edge": "sponsor-api",
    },
  });
}

export function parseCreemMonthlyPlans(env = {}) {
  const raw = env.CREEM_MONTHLY_PLANS;
  if (!raw || typeof raw !== "string") return [];
  try {
    const parsed = JSON.parse(raw);
    if (!Array.isArray(parsed)) return [];
    const out = [];
    for (const item of parsed) {
      if (!item || typeof item !== "object") continue;
      const id = trimStr(String(item.id || ""), 48);
      const product_id = trimStr(String(item.product_id || ""), 96);
      const usd = Math.round(Number(item.usd));
      const cny = Math.round(Number(item.cny));
      if (!id || !product_id || !Number.isFinite(usd) || usd < 1 || !Number.isFinite(cny) || cny < 1) continue;
      out.push({ id, usd, cny, product_id });
    }
    return out;
  } catch {
    return [];
  }
}

export function publicMonthlyPlans(env = {}) {
  return parseCreemMonthlyPlans(env).map(({ id, usd, cny }) => ({ id, usd, cny }));
}

export function resolveCreemApiBase(env = {}) {
  if (env.CREEM_API_BASE && String(env.CREEM_API_BASE).trim()) {
    return String(env.CREEM_API_BASE).trim().replace(/\/+$/, "");
  }
  const key = String(env.CREEM_API_KEY || "").trim();
  return key.startsWith("creem_test_") ? "https://test-api.creem.io" : "https://api.creem.io";
}

export function isCardGatewayEnabled(env = {}) {
  if (String(env.CREEM_ENABLED || "").toLowerCase() === "false") return false;
  if (String(env.SPONSOR_SANDBOX || "").toLowerCase() === "true") return true;
  const hasKey = Boolean(env.CREEM_API_KEY && String(env.CREEM_API_KEY).trim());
  const hasPlans = parseCreemMonthlyPlans(env).length > 0;
  const hasProduct = Boolean(
    hasPlans ||
      env.CREEM_PRODUCT_DEFAULT ||
      env.CREEM_PRODUCT_SUPPORTER ||
      env.CREEM_PRODUCT_PATRON ||
      env.CREEM_PRODUCT_COFFEE,
  );
  return hasKey && hasProduct;
}

async function readJsonBody(request, maxBytes = 98304) {
  const len = Number(request.headers.get("content-length") || "0");
  if (len > maxBytes) {
    return { ok: false, status: 413, error: "Payload too large" };
  }
  try {
    const text = await request.text();
    if (text.length > maxBytes) return { ok: false, status: 413, error: "Payload too large" };
    return { ok: true, value: JSON.parse(text || "{}"), rawText: text };
  } catch {
    return { ok: false, status: 400, error: "Invalid JSON payload" };
  }
}

async function verifyTurnstile(token, ip, env, fetchFn) {
  const secret = env.TURNSTILE_SECRET_KEY;
  if (!secret) return { ok: true };
  if (!token || typeof token !== "string") {
    return { ok: false, error: "Human verification token is required" };
  }
  const form = new URLSearchParams({ secret, response: token });
  if (ip) form.set("remoteip", ip);
  const resp = await fetchFn("https://challenges.cloudflare.com/turnstile/v0/siteverify", {
    method: "POST",
    body: form,
  });
  if (!resp.ok) return { ok: false, error: "Verification service unavailable" };
  const data = await resp.json();
  return data.success ? { ok: true } : { ok: false, error: "Human verification failed" };
}

export function formatTelegramNotification(eventKind, payload, opts = {}) {
  const brand = opts.brand || "ETAF";
  const siteOrigin = (opts.siteOrigin || "https://etaf.top").replace(/\/+$/, "");
  if (eventKind === "confirm") {
    const s = payload.submission;
    const who = s.is_public ? `${s.name} (${s.kind})` : "匿名支持者";
    const lines = [
      `[${brand} 赞助待确认] ${s.code}`,
      `金额: ¥${s.amount_cny} (${s.cadence === "monthly" ? "按月" : "单次"} · ${s.tier})`,
      `赞助人: ${who}`,
    ];
    if (s.url) lines.push(`网站: ${s.url}`);
    if (s.tagline) lines.push(`简介: ${s.tagline}`);
    if (s.email) lines.push(`邮箱: ${s.email}`);
    lines.push(`后台审批: ${siteOrigin}/zh-cn/sponsor/admin/`);
    return lines.join("\n");
  }
  if (eventKind === "revision") {
    const lines = [
      `[${brand} 赞助名片修改待确认] ${payload.code}`,
      `新称呼: ${payload.pending_revision.name}`,
    ];
    if (payload.pending_revision.url) lines.push(`新链接: ${payload.pending_revision.url}`);
    if (payload.pending_revision.tagline) lines.push(`新简介: ${payload.pending_revision.tagline}`);
    lines.push(`后台审批: ${siteOrigin}/zh-cn/sponsor/admin/`);
    return lines.join("\n");
  }
  const s = payload.submission;
  const q = payload.survey;
  const lines = [
    `[${brand} 反馈] ${s.code} (${s.is_public ? s.name : "匿名"})`,
  ];
  if (q.using_apps.length > 0) lines.push(`在用: ${q.using_apps.join(", ")}`);
  if (q.other_app) lines.push(`其他: ${q.other_app}`);
  if (q.has_built) {
    lines.push(`作品: ${q.built_name || "(未命名)"} ${q.built_url || ""}`.trim());
    if (q.built_summary) lines.push(`作品介绍: ${q.built_summary}`);
  }
  if (q.message) {
    lines.push(`留言 (${q.message_public ? "公开寄语" : "仅作者可见"}): ${q.message}`);
  }
  return lines.join("\n");
}

async function sendTelegramNotification(text, env, fetchFn, inlineButtons = null) {
  const token = env.TELEGRAM_BOT_TOKEN;
  const chatId = env.TELEGRAM_CHAT_ID;
  if (!token || !chatId) return false;
  try {
    const payload = {
      chat_id: chatId,
      text,
      disable_web_page_preview: true,
    };
    if (env.TELEGRAM_WEBHOOK_SECRET && Array.isArray(inlineButtons) && inlineButtons.length > 0) {
      payload.reply_markup = { inline_keyboard: [inlineButtons] };
    }
    const resp = await fetchFn(`https://api.telegram.org/bot${token}/sendMessage`, {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify(payload),
    });
    return resp.ok;
  } catch {
    return false;
  }
}

async function sendManageEmail({ to, code, manageUrl, lang, brand = "ETAF" }, env, fetchFn, customSendFn = null) {
  const from = env.SPONSOR_FROM_EMAIL || `${brand} <sponsor@etaf.top>`;
  const isEn = lang === "en";
  const subject = isEn ? `Your ${brand} verification code: ${code}` : `${brand} 赞助管理验证码：${code}`;
  const text = isEn
    ? `Your verification code is ${code} (valid for 15 minutes).\n\nOr sign in directly:\n${manageUrl}\n`
    : `你的赞助管理验证码为：${code}（15 分钟内有效）。\n\n也可以直接打开管理链接：\n${manageUrl}\n`;
  if (typeof customSendFn === "function") {
    try {
      const sent = await customSendFn({ from, to, subject, text });
      if (sent) return true;
    } catch {}
  }
  const apiKey = env.RESEND_API_KEY;
  if (!apiKey) return false;
  try {
    const resp = await fetchFn("https://api.resend.com/emails", {
      method: "POST",
      headers: {
        authorization: `Bearer ${apiKey}`,
        "content-type": "application/json",
      },
      body: JSON.stringify({ from, to: [to], subject, text }),
    });
    return resp.ok;
  } catch {
    return false;
  }
}

function checkAdminAuth(request, env) {
  const expected = env.SPONSOR_ADMIN_TOKEN;
  if (!expected) {
    return { ok: false, status: 503, error: "Admin API token is not configured" };
  }
  const auth = request.headers.get("authorization") || "";
  const match = /^Bearer\s+(.+)$/i.exec(auth.trim());
  if (!match || !constantTimeEqual(match[1], expected)) {
    return { ok: false, status: 401, error: "Unauthorized" };
  }
  return { ok: true };
}

function resolveCreemProductId(tier, env) {
  if (tier === "patron") return env.CREEM_PRODUCT_PATRON || env.CREEM_PRODUCT_DEFAULT || "";
  if (tier === "supporter") return env.CREEM_PRODUCT_SUPPORTER || env.CREEM_PRODUCT_DEFAULT || "";
  return env.CREEM_PRODUCT_COFFEE || env.CREEM_PRODUCT_DEFAULT || "";
}

function bodyLangIsEn(body) {
  return String(body?.lang || "").toLowerCase() === "en";
}

export async function handleSponsorApi(request, env, ctx, deps = {}) {
  const fetchFn = deps.fetch || fetch;
  const iconFetchFn = deps.iconFetch || (!deps.fetch ? fetch : null);
  const url = new URL(request.url);
  const method = request.method.toUpperCase();
  const path = url.pathname;
  const brand = trimStr(env.SPONSOR_BRAND_LABEL || "ETAF", 24) || "ETAF";
  const siteOrigin = (env.SPONSOR_SITE_ORIGIN || url.origin).replace(/\/+$/, "");
  const apiPublicBase = (env.SPONSOR_API_PUBLIC_BASE || `${url.origin}/api/sponsor`).replace(/\/+$/, "");

  if (method === "OPTIONS") {
    return new Response(null, {
      status: 204,
      headers: {
        allow: "GET, POST, OPTIONS",
        "cache-control": "no-store",
      },
    });
  }

  const stub = deps.sponsorStub || (env.SPONSOR_STORE ? env.SPONSOR_STORE.getByName("global") : null);
  if (!stub) {
    return jsonResponse({ ok: false, error: "Sponsor store binding is unavailable" }, 503);
  }

  const schedule = (promise) => {
    if (ctx && typeof ctx.waitUntil === "function") ctx.waitUntil(promise);
    else promise.catch(() => {});
  };

  const isReadMethod = method === "GET" || method === "HEAD";
  const respBody = (body) => (method === "HEAD" ? null : body);

  if (path === "/api/sponsor/public.json" && (isReadMethod || method === "POST")) {
    const feed = await stub.getPublicFeed();
    const cardEnabled = isCardGatewayEnabled(env);
    return jsonResponse({
      ok: true,
      card_enabled: cardEnabled,
      monthly_plans: cardEnabled ? publicMonthlyPlans(env) : [],
      ...feed,
    });
  }

  if (path === "/api/sponsor/sponsors.svg" && isReadMethod) {
    const items = typeof stub.getPublicBoardItems === "function" ? await stub.getPublicBoardItems() : [];
    const svg = renderSponsorsBoardSvg({ brand, siteOrigin, items });
    return new Response(respBody(svg), {
      status: 200,
      headers: {
        "content-type": "image/svg+xml; charset=utf-8",
        "cache-control": "public, max-age=120, s-maxage=120, must-revalidate",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; img-src data:; sandbox",
        "x-content-type-options": "nosniff",
        "x-etaf-edge": "sponsor-board-svg",
      },
    });
  }

  if (path === "/api/sponsor/icon" && isReadMethod) {
    const targetUrl = trimStr(url.searchParams.get("url") || "", 300);
    const icon = iconFetchFn
      ? await resolveExternalIcon(targetUrl, iconFetchFn, { useCache: !deps.iconFetch })
      : null;
    if (!icon) {
      return new Response(respBody("Not Found\n"), {
        status: 404,
        headers: { "cache-control": "public, max-age=300", "x-content-type-options": "nosniff" },
      });
    }
    const bin = atob(icon.base64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new Response(respBody(bytes), {
      status: 200,
      headers: {
        "content-type": icon.mime,
        "cache-control": "public, max-age=86400",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; sandbox",
        "x-content-type-options": "nosniff",
        "x-etaf-edge": "sponsor-icon",
      },
    });
  }

  if (path.startsWith("/api/sponsor/avatar/") && isReadMethod) {
    const key = path.slice("/api/sponsor/avatar/".length);
    const av = await stub.getAvatar(key);
    if (!av) return new Response(respBody("Not Found\n"), { status: 404, headers: { "cache-control": "no-store" } });
    const bin = atob(av.data_base64);
    const bytes = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i++) bytes[i] = bin.charCodeAt(i);
    return new Response(respBody(bytes), {
      status: 200,
      headers: {
        "content-type": av.mime,
        "cache-control": "public, max-age=86400",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'; sandbox",
        "x-content-type-options": "nosniff",
        "x-etaf-edge": "sponsor-avatar",
      },
    });
  }

  if (path.startsWith("/api/sponsor/badge/") && isReadMethod) {
    const key = path.slice("/api/sponsor/badge/".length);
    const info = await stub.getBadgeInfo(key);
    const statusLabel = !info
      ? "Supporter"
      : info.tier === "patron"
        ? "Patron"
        : info.cadence === "monthly"
          ? "Monthly Sponsor"
          : "Sponsor";
    const svg = renderSupporterBadgeSvg({
      label: brand,
      status: statusLabel,
      accent: Boolean(info && info.tier === "patron"),
    });
    return new Response(respBody(svg), {
      status: 200,
      headers: {
        "content-type": "image/svg+xml; charset=utf-8",
        "cache-control": "public, max-age=3600",
        "content-security-policy": "default-src 'none'; style-src 'unsafe-inline'",
        "x-content-type-options": "nosniff",
        "x-etaf-edge": "sponsor-badge",
      },
    });
  }

  if (path === "/api/sponsor/invite" && (method === "GET" || method === "POST")) {
    let code = trimStr(url.searchParams.get("code") || "", 64);
    if (!code && method === "POST") {
      const parsed = await readJsonBody(request);
      if (parsed.ok) code = trimStr(parsed.value.code || "", 64);
    }
    const inv = await stub.getInvite(code);
    if (!inv) return jsonResponse({ ok: false, error: "Invite not found" }, 404);
    return jsonResponse({ ok: true, invite: inv });
  }

  const maybeAutoResolveAvatar = async (bodyObj) => {
    if (!iconFetchFn || !bodyObj || bodyObj.is_public === false || bodyObj.avatar_data || bodyObj.avatar_url) {
      return null;
    }
    const target = trimStr(bodyObj.url || bodyObj.github || "", 300);
    if (!target) return null;
    return resolveExternalIcon(target, iconFetchFn, { useCache: !deps.iconFetch });
  };

  if (path === "/api/sponsor/invite/redeem" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    const ipHash = await hashClientIp(ip);
    const autoAvatar = await maybeAutoResolveAvatar(parsed.value);
    const redeemBody = autoAvatar ? { ...parsed.value, _resolved_avatar: autoAvatar } : parsed.value;
    const res = await stub.redeemInvite(parsed.value.invite_code, redeemBody, ipHash);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    schedule(
      sendTelegramNotification(
        `[${brand} 邀请链接已认领] ${res.data.code}\n赞助人: ${parsed.value.name || "匿名"} (¥${res.data.amount_cny})`,
        env,
        fetchFn,
      ),
    );
    return jsonResponse({ ok: true, ...res.data }, 201);
  }

  if (path === "/api/sponsor/submit" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);

    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    const turnstile = await verifyTurnstile(parsed.value.turnstile_token, ip, env, fetchFn);
    if (!turnstile.ok) return jsonResponse({ ok: false, error: turnstile.error }, 400);

    const validated = validateSubmissionInput(parsed.value);
    if (!validated.ok) return jsonResponse({ ok: false, error: validated.error }, 400);
    if (validated.value.is_public && !validated.value.avatar && !validated.value.avatar_url) {
      const autoAvatar = await maybeAutoResolveAvatar(parsed.value);
      if (autoAvatar) validated.value.avatar = autoAvatar;
    }

    const ipHash = await hashClientIp(ip);
    const result = await stub.submit(validated.value, ipHash);
    if (!result.ok) {
      return jsonResponse({ ok: false, error: result.error }, result.statusCode || 429);
    }
    return jsonResponse({ ok: true, ...result.data }, 201);
  }

  if (path === "/api/sponsor/checkout" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);

    if (String(env.CREEM_ENABLED || "").toLowerCase() === "false") {
      return jsonResponse(
        { ok: false, code: "GATEWAY_NOT_CONFIGURED", error: "Card subscription gateway is not enabled yet" },
        503,
      );
    }

    const configuredPlans = parseCreemMonthlyPlans(env);
    const reqPlanId = trimStr(String(parsed.value.plan_id || ""), 48);
    let selectedPlan = null;
    if (configuredPlans.length > 0) {
      selectedPlan =
        configuredPlans.find((p) => p.id === reqPlanId) ||
        configuredPlans.find((p) => p.cny === Math.round(Number(parsed.value.amount_cny))) ||
        configuredPlans[0];
    }

    const checkoutInput = {
      ...parsed.value,
      amount_cny: selectedPlan ? selectedPlan.cny : parsed.value.amount_cny,
      cadence: "monthly",
      channel: "card",
    };
    const validated = validateSubmissionInput(checkoutInput);
    if (!validated.ok) return jsonResponse({ ok: false, error: validated.error }, 400);
    if (validated.value.is_public && !validated.value.avatar && !validated.value.avatar_url) {
      const autoAvatar = await maybeAutoResolveAvatar(parsed.value);
      if (autoAvatar) validated.value.avatar = autoAvatar;
    }

    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    const ipHash = await hashClientIp(ip);
    const created = await stub.submit(validated.value, ipHash);
    if (!created.ok) {
      return jsonResponse({ ok: false, error: created.error }, created.statusCode || 429);
    }

    if (String(env.SPONSOR_SANDBOX || "").toLowerCase() === "true") {
      const sbxUrl = `${url.origin}/__local_test/card-checkout?id=${encodeURIComponent(created.data.id)}&token=${encodeURIComponent(created.data.edit_token)}&amount=${created.data.amount_cny}`;
      return jsonResponse({ ok: true, ...created.data, local_card_panel: true, checkout_url: sbxUrl }, 201);
    }

    const creemKey = env.CREEM_API_KEY;
    const productId = selectedPlan ? selectedPlan.product_id : resolveCreemProductId(validated.value.tier, env);
    if (!creemKey || !productId) {
      return jsonResponse(
        {
          ok: false,
          code: "GATEWAY_NOT_CONFIGURED",
          error: "Card subscription gateway is not configured yet",
        },
        503,
      );
    }

    const baseApi = resolveCreemApiBase(env);
    const returnPath = bodyLangIsEn(parsed.value) ? "/sponsor/" : "/zh-cn/sponsor/";
    const successUrl = `${siteOrigin}${returnPath}?paid=1&id=${encodeURIComponent(created.data.id)}`;
    const creemResp = await fetchFn(`${baseApi}/v1/checkouts`, {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-api-key": creemKey,
      },
      body: JSON.stringify({
        product_id: productId,
        customer: { email: validated.value.email },
        success_url: successUrl,
        metadata: {
          submission_id: created.data.id,
          code: created.data.code,
          tier: validated.value.tier,
          brand,
          ...(selectedPlan ? { plan_id: selectedPlan.id, usd: String(selectedPlan.usd) } : {}),
        },
      }),
    });
    if (!creemResp.ok) {
      return jsonResponse({ ok: false, error: "Card gateway request failed" }, 502);
    }
    const session = await creemResp.json();
    return jsonResponse({ ok: true, ...created.data, checkout_url: session.checkout_url }, 201);
  }

  if (path === "/api/sponsor/webhook/creem" && method === "POST") {
    const secret = env.CREEM_WEBHOOK_SECRET;
    if (!secret) return jsonResponse({ ok: false, error: "Webhook secret not configured" }, 503);
    const sig = request.headers.get("creem-signature") || "";
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const expectedSig = await hmacSha256Hex(secret, parsed.rawText);
    if (!constantTimeEqual(sig.toLowerCase(), expectedSig.toLowerCase())) {
      return jsonResponse({ ok: false, error: "Invalid webhook signature" }, 401);
    }

    const eventType = String(parsed.value.eventType || parsed.value.event || parsed.value.type || "");
    const obj = parsed.value.object || parsed.value.data || {};
    const meta = obj.metadata || obj.subscription?.metadata || obj.order?.metadata || {};
    const metaBrand = trimStr(String(meta.brand || ""), 24);
    if (metaBrand && metaBrand.toUpperCase() !== brand.toUpperCase()) {
      return jsonResponse({ ok: true, ignored: "other_brand" });
    }
    const submissionId = trimStr(String(meta.submission_id || ""), 64);
    const subscriptionId = trimStr(
      typeof obj.subscription === "string" ? obj.subscription : (obj.subscription?.id || obj.id || ""),
      120,
    );
    const customerId = trimStr(
      typeof obj.customer === "string" ? obj.customer : (obj.customer?.id || ""),
      120,
    );
    const portalUrl = trimStr(obj.customer_portal_url || "", 400);

    if (
      (eventType === "checkout.completed" ||
        eventType === "subscription.active" ||
        eventType === "subscription.paid") &&
      submissionId
    ) {
      const res = await stub.activateSubscription({ submissionId, subscriptionId, customerId, portalUrl });
      if (res.ok && res.newlyActivated) {
        schedule(
          sendTelegramNotification(
            `[${brand} 按月赞助已开通] ${res.code || submissionId}\n赞助人: ${res.name || "匿名"} (¥${res.amount_cny || 0}/月 · Creem)`,
            env,
            fetchFn,
          ),
        );
      }
      return jsonResponse(res, res.ok ? 200 : res.statusCode || 400);
    }

    if (
      eventType === "subscription.canceled" ||
      eventType === "subscription.expired" ||
      eventType === "subscription.unpaid"
    ) {
      const res = await stub.cancelSubscription({ subscriptionId, submissionId });
      return jsonResponse(res, res.ok ? 200 : res.statusCode || 400);
    }

    return jsonResponse({ ok: true, ignored: eventType });
  }

  if (path === "/api/sponsor/webhook/telegram" && method === "POST") {
    const expectedSecret = env.TELEGRAM_WEBHOOK_SECRET;
    if (!expectedSecret) return jsonResponse({ ok: false, error: "Telegram webhook secret not configured" }, 503);
    const headerSecret = request.headers.get("x-telegram-bot-api-secret-token") || "";
    if (!constantTimeEqual(headerSecret, expectedSecret)) {
      return jsonResponse({ ok: false, error: "Invalid webhook secret" }, 401);
    }
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);

    const cq = parsed.value.callback_query;
    if (!cq || !cq.data) return jsonResponse({ ok: true, ignored: true });
    const [op, targetId] = String(cq.data).split(":", 2);
    let summaryText = "";
    if (op === "approve" && targetId) {
      const res = await stub.review(targetId, "approved", "telegram-inline");
      summaryText = res.ok ? `✓ 已确认上墙 (${res.code})` : `失败: ${res.error}`;
    } else if (op === "reject" && targetId) {
      const res = await stub.review(targetId, "rejected", "telegram-inline");
      summaryText = res.ok ? `✕ 已驳回 (${res.code})` : `失败: ${res.error}`;
    } else if (op === "rev_ok" && targetId) {
      const res = await stub.reviewRevision(targetId, "approve");
      summaryText = res.ok ? `✓ 已通过名片修改 (${res.code})` : `失败: ${res.error}`;
    } else if (op === "rev_no" && targetId) {
      const res = await stub.reviewRevision(targetId, "reject");
      summaryText = res.ok ? `✕ 已驳回名片修改 (${res.code})` : `失败: ${res.error}`;
    }

    if (summaryText && env.TELEGRAM_BOT_TOKEN) {
      schedule(
        fetchFn(`https://api.telegram.org/bot${env.TELEGRAM_BOT_TOKEN}/answerCallbackQuery`, {
          method: "POST",
          headers: { "content-type": "application/json" },
          body: JSON.stringify({ callback_query_id: cq.id, text: summaryText }),
        }).catch(() => {}),
      );
    }
    return jsonResponse({ ok: true, result: summaryText });
  }

  if (path === "/api/sponsor/confirm" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const id = trimStr(parsed.value.id, 64);
    const editToken = trimStr(parsed.value.edit_token, 128);
    const result = await stub.confirm(id, editToken);
    if (!result.ok) {
      return jsonResponse({ ok: false, error: result.error }, result.statusCode || 400);
    }
    if (result.newlyConfirmed) {
      const buttons = [
        { text: "✓ 确认到账上墙", callback_data: `approve:${result.submission.id}` },
        { text: "✕ 驳回", callback_data: `reject:${result.submission.id}` },
      ];
      schedule(sendTelegramNotification(formatTelegramNotification("confirm", result, { brand, siteOrigin }), env, fetchFn, buttons));
    }
    return jsonResponse({
      ok: true,
      id: result.submission.id,
      code: result.submission.code,
      status: result.submission.status,
    });
  }

  if (path === "/api/sponsor/survey" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const id = trimStr(parsed.value.id, 64);
    const editToken = trimStr(parsed.value.edit_token, 128);
    const validated = validateSurveyInput(parsed.value);
    if (!validated.ok) return jsonResponse({ ok: false, error: validated.error }, 400);
    const result = await stub.saveSurvey(id, editToken, validated.value);
    if (!result.ok) {
      return jsonResponse({ ok: false, error: result.error }, result.statusCode || 400);
    }
    schedule(sendTelegramNotification(formatTelegramNotification("survey", result, { brand, siteOrigin }), env, fetchFn));
    return jsonResponse({ ok: true, id: result.submission.id, code: result.submission.code });
  }

  if (path === "/api/sponsor/feedback" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const validated = validateSurveyInput(parsed.value);
    if (!validated.ok) return jsonResponse({ ok: false, error: validated.error }, 400);
    const ip = request.headers.get("cf-connecting-ip") || "unknown";
    const ipHash = await hashClientIp(ip);
    const result = await stub.saveStandaloneFeedback(validated.value, ipHash);
    schedule(sendTelegramNotification(formatTelegramNotification("survey", result, { brand, siteOrigin }), env, fetchFn));
    return jsonResponse({ ok: true, id: result.submission.id });
  }

  if (path === "/api/sponsor/manage/lookup" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const emailCheck = validateEmail(parsed.value.email);
    if (!emailCheck.ok || !emailCheck.value) {
      return jsonResponse({ ok: false, error: "Valid email is required" }, 400);
    }
    const lang = bodyLangIsEn(parsed.value) ? "en" : "zh";
    const challenge = await stub.createMagicChallenge(emailCheck.value);
    if (challenge && challenge.matched) {
      const managePath = lang === "en" ? "/sponsor/" : "/zh-cn/sponsor/";
      const manageUrl = `${siteOrigin}${managePath}?manage=${encodeURIComponent(challenge.magic_token)}`;
      schedule(sendManageEmail({ to: challenge.email, code: challenge.code, manageUrl, lang, brand }, env, fetchFn, deps.sendEmailFn));

      if (String(env.SPONSOR_SANDBOX || "").toLowerCase() === "true") {
        return jsonResponse({
          ok: true,
          sent: true,
          verification_required: true,
          sandbox_code: challenge.code,
          sandbox_manage_url: manageUrl,
        });
      }
    }
    // Always return identical shape in production to prevent email enumeration.
    return jsonResponse({ ok: true, sent: true, verification_required: true });
  }

  if (path === "/api/sponsor/manage/verify" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const verified = await stub.verifyMagicChallenge({
      email: parsed.value.email || "",
      code: parsed.value.code || "",
      magicToken: parsed.value.magic_token || "",
    });
    if (!verified.ok) {
      return jsonResponse({ ok: false, error: verified.error }, verified.statusCode || 401);
    }
    const isSandbox = String(env.SPONSOR_SANDBOX || "").toLowerCase() === "true";
    const creemKey = String(env.CREEM_API_KEY || "").trim();
    const creemBase = resolveCreemApiBase(env);
    const portalCache = new Map();
    const fetchLivePortalLink = async (custId) => {
      if (!custId || !creemKey || isSandbox) return "";
      if (portalCache.has(custId)) return portalCache.get(custId);
      let link = "";
      try {
        const resp = await fetchFn(`${creemBase}/v1/customers/billing`, {
          method: "POST",
          headers: {
            "content-type": "application/json",
            "x-api-key": creemKey,
          },
          body: JSON.stringify({ customer_id: custId }),
        });
        if (resp.ok) {
          const data = await resp.json();
          link = trimStr(String(data?.customer_portal_link || data?.url || ""), 500);
        }
      } catch {}
      portalCache.set(custId, link);
      return link;
    };

    const enrichedRecords = await Promise.all(
      verified.records.map(async (r) => {
        const badgeUrl = `${apiPublicBase}/badge/${r.id}.svg`;
        const sponsorsUrl = `${siteOrigin}/sponsors/`;
        const livePortal = r.cadence === "monthly" && r.customer_id ? await fetchLivePortalLink(r.customer_id) : "";
        return {
          ...r,
          portal_url:
            livePortal ||
            r.portal_url ||
            (isSandbox && r.cadence === "monthly" ? `/__local_test/card-portal?id=${encodeURIComponent(r.id)}` : ""),
          badge_url: badgeUrl,
          badge_markdown: `[![Sponsor of ${brand}](${badgeUrl})](${sponsorsUrl})`,
        };
      }),
    );
    return jsonResponse({
      ok: true,
      email: verified.email,
      manage_session: verified.manage_session,
      summary: verified.summary,
      records: enrichedRecords,
    });
  }

  if (path === "/api/sponsor/manage/update" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    let patchBody = parsed.value;
    if (!patchBody.avatar_data && patchBody.url) {
      const autoAvatar = await maybeAutoResolveAvatar(patchBody);
      if (autoAvatar) {
        patchBody = { ...patchBody, _resolved_avatar: autoAvatar };
      }
    }
    const res = await stub.updateProfile(
      trimStr(patchBody.id, 64),
      {
        editToken: trimStr(patchBody.edit_token || "", 128),
        manageSession: trimStr(patchBody.manage_session || "", 128),
      },
      patchBody,
    );
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    if (res.queued_revision) {
      const buttons = [
        { text: "✓ 通过修改", callback_data: `rev_ok:${res.id}` },
        { text: "✕ 驳回修改", callback_data: `rev_no:${res.id}` },
      ];
      schedule(sendTelegramNotification(formatTelegramNotification("revision", res, { brand, siteOrigin }), env, fetchFn, buttons));
    }
    return jsonResponse(res);
  }

  if (path.startsWith("/api/sponsor/admin/")) {
    if (method !== "POST") {
      return jsonResponse({ ok: false, error: "Admin endpoints require POST to prevent CDN caching" }, 405);
    }
    const adminIp = request.headers.get("cf-connecting-ip") || "unknown";
    const adminIpHash = await hashClientIp(adminIp);
    if (typeof stub.checkAdminAuthAllowed === "function") {
      const gate = await stub.checkAdminAuthAllowed(adminIpHash);
      if (!gate.allowed) {
        return new Response(
          JSON.stringify({ ok: false, error: "Too many failed authentication attempts; try again in 10 minutes." }) + "\n",
          {
            status: 429,
            headers: {
              "content-type": "application/json; charset=utf-8",
              "cache-control": "private, no-store, max-age=0",
              "retry-after": String(RATE_LIMIT_WINDOW_SEC),
              "x-content-type-options": "nosniff",
            },
          },
        );
      }
    }
    const auth = checkAdminAuth(request, env);
    if (!auth.ok) {
      if (auth.status === 401 && typeof stub.recordAdminAuthFailure === "function") {
        await stub.recordAdminAuthFailure(adminIpHash);
      }
      return jsonResponse({ ok: false, error: auth.error }, auth.status);
    }
  }

  if (path === "/api/sponsor/admin/overview" && method === "POST") {
    const overview = await stub.getAdminOverview();
    return jsonResponse({ ok: true, card_enabled: isCardGatewayEnabled(env), ...overview });
  }

  if (path === "/api/sponsor/admin/update" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    let patchBody = parsed.value;
    if (
      patchBody &&
      patchBody.clear_avatar !== true &&
      !patchBody.avatar_data &&
      patchBody.refresh_avatar === true &&
      (patchBody.url || patchBody.github) &&
      iconFetchFn
    ) {
      const target = trimStr(patchBody.url || patchBody.github || "", 300);
      const refreshed = await resolveExternalIcon(target, iconFetchFn, { useCache: false });
      if (refreshed) {
        patchBody = { ...patchBody, _resolved_avatar: refreshed };
      }
    }
    const res = await stub.adminUpdateSponsor(patchBody.id || patchBody.code, patchBody);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse(res);
  }

  if (path === "/api/sponsor/admin/delete" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const res = await stub.adminDeleteSponsor(parsed.value.id || parsed.value.code);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse(res);
  }

  if (path === "/api/sponsor/admin/delete-invite" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const res = await stub.adminDeleteInvite(parsed.value.code);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse(res);
  }

  if (path === "/api/sponsor/admin/invite" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const res = await stub.createInvite(parsed.value);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse(
      {
        ...res,
        invite_url_zh: `${siteOrigin}/zh-cn/sponsor/?invite=${encodeURIComponent(res.code)}`,
        invite_url_en: `${siteOrigin}/sponsor/?invite=${encodeURIComponent(res.code)}`,
      },
      201,
    );
  }

  if (path === "/api/sponsor/admin/manual-add" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const autoAvatar = await maybeAutoResolveAvatar(parsed.value);
    const manualBody = autoAvatar ? { ...parsed.value, _resolved_avatar: autoAvatar } : parsed.value;
    const res = await stub.manualAddSponsor(manualBody);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse({ ok: true, ...res.data }, 201);
  }

  if (path === "/api/sponsor/admin/review-revision" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const res = await stub.reviewRevision(parsed.value.id || parsed.value.code, parsed.value.action);
    if (!res.ok) return jsonResponse({ ok: false, error: res.error }, res.statusCode || 400);
    return jsonResponse(res);
  }

  if (path === "/api/sponsor/admin/pending" && method === "POST") {
    const parsed = await readJsonBody(request);
    const bodyLimit = parsed.ok && parsed.value?.limit ? Number(parsed.value.limit) : 0;
    const limit = bodyLimit || Number(url.searchParams.get("limit") || "50");
    const items = await stub.listPending(limit);
    return jsonResponse({ ok: true, count: items.length, items });
  }

  if (path === "/api/sponsor/admin/review" && method === "POST") {
    const parsed = await readJsonBody(request);
    if (!parsed.ok) return jsonResponse({ ok: false, error: parsed.error }, parsed.status);
    const result = await stub.review(parsed.value.id || parsed.value.code, parsed.value.status, parsed.value.note || "");
    if (!result.ok) return jsonResponse({ ok: false, error: result.error }, result.statusCode || 400);
    return jsonResponse(result);
  }

  if (path === "/api/sponsor/admin/stats" && method === "POST") {
    const stats = await stub.getSurveyStats();
    return jsonResponse({ ok: true, ...stats });
  }

  return jsonResponse({ ok: false, error: "Not Found" }, 404);
}
