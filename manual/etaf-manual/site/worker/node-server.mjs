#!/usr/bin/env node
/**
 * Standalone Node 22+ HTTP + persistent SQLite server for `/api/sponsor/*`
 * behind Caddy on `aliyun-hk` (zero external npm dependencies).
 *
 * Reuses the exact `SponsorStore` and `handleSponsorApi` from `./sponsor.js`
 * so Cloudflare Worker and Node origin deployments share one state machine.
 */

import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";
import tls from "node:tls";
import { SponsorStore, createSponsorStub, handleSponsorApi } from "./sponsor.js";

const HOST = process.env.SPONSOR_LISTEN_HOST || "127.0.0.1";
const PORT = Number(process.env.SPONSOR_LISTEN_PORT || "18790");
const DB_PATH = process.env.SPONSOR_DB_PATH || "/srv/etaf.top/sponsor/sponsor.db";
const PUBLIC_ORIGIN = (process.env.SPONSOR_PUBLIC_ORIGIN || "https://etaf.top").replace(/\/+$/, "");

fs.mkdirSync(path.dirname(DB_PATH), { recursive: true });
const db = new DatabaseSync(DB_PATH);
db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 5000;");

const sqlAdapter = {
  exec(query, ...params) {
    if (params.length === 0 && query.includes(";")) {
      db.exec(query);
      return { toArray: () => [] };
    }
    const stmt = db.prepare(query);
    if (/^\s*(SELECT|WITH|PRAGMA)|RETURNING\b/i.test(query)) {
      return { toArray: () => stmt.all(...params) };
    }
    stmt.run(...params);
    return { toArray: () => [] };
  },
};

const store = new SponsorStore(sqlAdapter, {
  brandPrefix: process.env.SPONSOR_BRAND_LABEL || "ETAF",
  apiPublicBase: process.env.SPONSOR_API_PUBLIC_BASE || "/api/sponsor",
});
store.initSchema();
const sponsorStub = createSponsorStub(store);

const ALLOWED_CORS_ORIGINS = new Set(
  (process.env.SPONSOR_CORS_ORIGINS || "")
    .split(",")
    .map((s) => s.trim())
    .filter(Boolean),
);

function resolveCorsHeaders(req) {
  const origin = req.headers.origin;
  if (!origin || ALLOWED_CORS_ORIGINS.size === 0) return {};
  if (!ALLOWED_CORS_ORIGINS.has(origin) && !ALLOWED_CORS_ORIGINS.has("*")) return {};
  return {
    "access-control-allow-origin": origin,
    "access-control-allow-methods": "GET, POST, OPTIONS",
    "access-control-allow-headers": "Content-Type, Authorization",
    "access-control-max-age": "86400",
    vary: "Origin",
  };
}

function extractClientIp(req) {
  for (const hdr of ["ali-cdn-real-ip", "cf-connecting-ip", "x-real-ip", "x-forwarded-for"]) {
    const raw = req.headers[hdr];
    if (typeof raw === "string" && raw.trim()) {
      return raw.split(",")[0].trim();
    }
  }
  return req.socket?.remoteAddress || "unknown";
}

function sendSmtpTlsMail({ from, to, subject, text }) {
  const host = process.env.SMTP_HOST || "";
  const port = Number(process.env.SMTP_PORT || "465");
  const user = process.env.SMTP_USER || "";
  const pass = process.env.SMTP_PASS || "";
  if (!host || !user || !pass) return Promise.resolve(false);

  const envelopeFrom = (/<([^>]+)>/.exec(from)?.[1] || user).trim();
  const msg = [
    `From: ${from}`,
    `To: ${to}`,
    `Subject: =?UTF-8?B?${Buffer.from(subject, "utf8").toString("base64")}?=`,
    "MIME-Version: 1.0",
    "Content-Type: text/plain; charset=UTF-8",
    "Content-Transfer-Encoding: base64",
    "",
    Buffer.from(text, "utf8").toString("base64"),
    "",
  ].join("\r\n");

  return new Promise((resolve) => {
    const sock = tls.connect({ host, port, servername: host, timeout: 15000 });
    let buf = "";
    let step = 0;
    const cmds = [
      `EHLO etaf.top`,
      `AUTH LOGIN`,
      Buffer.from(user, "utf8").toString("base64"),
      Buffer.from(pass, "utf8").toString("base64"),
      `MAIL FROM:<${envelopeFrom}>`,
      `RCPT TO:<${to}>`,
      `DATA`,
      `${msg}\r\n.`,
      `QUIT`,
    ];
    const finish = (ok) => {
      try { sock.destroy(); } catch {}
      resolve(ok);
    };
    sock.setTimeout(15000, () => finish(false));
    sock.on("error", () => finish(false));
    sock.on("data", (chunk) => {
      buf += chunk.toString("utf8");
      const lines = buf.split("\r\n");
      buf = lines.pop() || "";
      for (const line of lines) {
        if (!/^\d{3} /.test(line)) continue;
        const code = Number(line.slice(0, 3));
        if (code >= 400) return finish(false);
        if (step >= cmds.length) return finish(true);
        sock.write(cmds[step++] + "\r\n");
      }
    });
  });
}

const server = http.createServer(async (req, res) => {
  const corsHeaders = resolveCorsHeaders(req);
  try {
    if (req.method === "OPTIONS") {
      res.writeHead(204, {
        allow: "GET, POST, OPTIONS",
        "cache-control": "no-store",
        ...corsHeaders,
      });
      res.end();
      return;
    }

    if (req.url === "/healthz" && (req.method === "GET" || req.method === "HEAD")) {
      res.writeHead(200, {
        "content-type": "application/json; charset=utf-8",
        "cache-control": "no-store",
        ...corsHeaders,
      });
      res.end(req.method === "HEAD" ? undefined : '{"ok":true}\n');
      return;
    }

    const reqUrl = new URL(req.url || "/", PUBLIC_ORIGIN);
    const chunks = [];
    let total = 0;
    for await (const chunk of req) {
      total += chunk.length;
      if (total > 131072) {
        res.writeHead(413, { "content-type": "application/json; charset=utf-8" });
        res.end('{"ok":false,"error":"Payload too large"}\n');
        return;
      }
      chunks.push(chunk);
    }
    const body = chunks.length > 0 ? Buffer.concat(chunks) : undefined;
    const headers = new Headers();
    for (const [k, v] of Object.entries(req.headers)) {
      if (typeof v === "string") headers.set(k, v);
      else if (Array.isArray(v)) headers.set(k, v.join(", "));
    }
    headers.set("cf-connecting-ip", extractClientIp(req));

    const webReq = new Request(reqUrl.toString(), {
      method: req.method,
      headers,
      body: req.method === "GET" || req.method === "HEAD" ? undefined : body,
    });

    const webResp = await handleSponsorApi(
      webReq,
      process.env,
      { waitUntil: (p) => Promise.resolve(p).catch(() => {}) },
      { sponsorStub, sendEmailFn: sendSmtpTlsMail },
    );

    res.writeHead(webResp.status, {
      ...Object.fromEntries(webResp.headers.entries()),
      ...corsHeaders,
    });
    res.end(Buffer.from(await webResp.arrayBuffer()));
  } catch (err) {
    res.writeHead(500, {
      "content-type": "application/json; charset=utf-8",
      "cache-control": "no-store",
      ...corsHeaders,
    });
    res.end(JSON.stringify({ ok: false, error: "Internal server error" }) + "\n");
  }
});

server.listen(PORT, HOST, () => {
  console.log(`etaf-sponsor-api listening on http://${HOST}:${PORT} (db=${DB_PATH})`);
});
