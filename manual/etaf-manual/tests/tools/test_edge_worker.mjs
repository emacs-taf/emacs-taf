import test from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { classifyPath, handleRequest, StatsStore } from "../../site/worker/router.js";
import {
  SponsorStore,
  createSponsorStub,
  hmacSha256Hex,
  parseAndValidateAvatarData,
  validateSubmissionInput,
  validateSurveyInput,
} from "../../site/worker/sponsor.js";

function makeSqlAdapter() {
  const db = new DatabaseSync(":memory:");
  return {
    exec(query, ...params) {
      if (params.length === 0 && query.includes(";")) {
        db.exec(query);
        return { toArray: () => [] };
      }
      const stmt = db.prepare(query);
      if (/^\s*(SELECT|WITH|PRAGMA)|RETURNING\b/i.test(query)) {
        const rows = stmt.all(...params);
        return { toArray: () => rows };
      }
      stmt.run(...params);
      return { toArray: () => [] };
    },
  };
}

test("classifyPath separates immutable, media, fresh manifests and docs", () => {
  const tar = classifyPath("/packages/etaf-0.8.2.tar");
  assert.equal(tar.kind, "immutable");
  assert.equal(tar.cnRedirect, true);
  assert.equal(tar.edgeTtl, 31536000);
  assert.deepEqual(tar.packageEvent, { pkg: "etaf", kind: "tar" });

  const sig = classifyPath("/packages/etaf-0.8.2.tar.sig");
  assert.equal(sig.kind, "fresh");
  assert.equal(sig.cnRedirect, false);
  assert.deepEqual(sig.packageEvent, { pkg: "etaf", kind: "sig" });

  const nativeBin = classifyPath("/native/ekp/0.1.0/ekp-module-darwin-arm64.dylib");
  assert.equal(nativeBin.kind, "immutable");
  assert.equal(nativeBin.cnRedirect, true);

  const nativeManifest = classifyPath("/native/manifest.json");
  assert.equal(nativeManifest.kind, "fresh");
  assert.equal(nativeManifest.cnRedirect, false);
  assert.equal(nativeManifest.edgeTtl, 0);

  const mediaVideo = classifyPath("/media/etaf-md/demo.mp4");
  assert.equal(mediaVideo.kind, "media");
  assert.equal(mediaVideo.cnRedirect, true);
  assert.equal(mediaVideo.edgeTtl, 86400);
  assert.equal(mediaVideo.browserCacheControl, "public, max-age=86400");

  for (const ogPath of [
    "/og/landing.png",
    "/og/zh-cn.png",
    "/og/manual.png",
    "/og/manual-zh.png",
    "/packages/og.png",
    "/native/og.png",
    "/media/og.png",
  ]) {
    const og = classifyPath(ogPath);
    assert.equal(og.kind, "og", `expected og route for ${ogPath}`);
    assert.equal(og.cnRedirect, false, `OG card must not 302-redirect in CN: ${ogPath}`);
    assert.equal(og.edgeTtl, 86400);
    assert.equal(og.browserCacheControl, "public, max-age=86400");
  }

  const acme = classifyPath("/.well-known/acme-challenge/token123");
  assert.equal(acme.kind, "fresh");
  assert.equal(acme.cnRedirect, false);
  assert.equal(acme.edgeTtl, 0);
  assert.equal(acme.browserCacheControl, "no-store");

  const mediaManifest = classifyPath("/media/manifest.json");
  assert.equal(mediaManifest.kind, "fresh");
  assert.equal(mediaManifest.cnRedirect, false);

  const pkgIndex = classifyPath("/packages/archive-contents");
  assert.equal(pkgIndex.kind, "fresh");
  assert.equal(pkgIndex.edgeTtl, 0);

  const astroAsset = classifyPath("/_astro/app.abc123.js");
  assert.equal(astroAsset.kind, "immutable");
  assert.equal(astroAsset.cnRedirect, false);

  const docs = classifyPath("/zh-cn/introduction/");
  assert.equal(docs.kind, "docs");
  assert.equal(docs.cnRedirect, false);
  assert.equal(docs.edgeTtl, 3600);
});

test("CN requests for large assets return 302 to cn.etaf.top and still record tar events", async () => {
  const recorded = [];
  const pending = [];
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    CN_REDIRECT_HOST: "cn.etaf.top",
    CN_REDIRECT_ENABLED: "true",
  };
  const req = new Request("https://etaf.top/packages/etaf-0.8.2.tar", {
    headers: { "cf-ipcountry": "CN", "cf-connecting-ip": "1.2.3.4" },
  });
  const resp = await handleRequest(
    req,
    env,
    { waitUntil: (p) => pending.push(p) },
    {
      fetch: () => {
        throw new Error("should not hit origin on CN redirect");
      },
      statsStub: {
        recordEvent: async (...args) => {
          recorded.push(args);
        },
      },
    },
  );
  await Promise.all(pending);

  assert.equal(resp.status, 302);
  assert.equal(resp.headers.get("location"), "https://cn.etaf.top/packages/etaf-0.8.2.tar");
  assert.equal(resp.headers.get("x-etaf-edge"), "cn-redirect");
  assert.equal(resp.headers.get("cache-control"), "private, no-store");
  assert.equal(recorded.length, 1);
  assert.equal(recorded[0][1], "etaf");
  assert.equal(recorded[0][2], "tar");
});

test("deployment verification query bypasses CN redirect, cache and counting", async () => {
  const calls = [];
  const env = { ORIGIN_HOST: "cn.etaf.top", CN_REDIRECT_ENABLED: "true" };
  const req = new Request("https://etaf.top/packages/etaf-0.8.2.tar?deployment=20261128T000000Z", {
    headers: { "cf-ipcountry": "CN" },
  });
  const resp = await handleRequest(
    req,
    env,
    { waitUntil: () => {} },
    {
      fetch: async (url, init) => {
        calls.push({ url, init });
        return new Response("tar-bytes", { status: 200 });
      },
      statsStub: {
        recordEvent: async () => {
          throw new Error("deployment checks must not be counted");
        },
      },
    },
  );

  assert.equal(resp.status, 200);
  assert.equal(await resp.text(), "tar-bytes");
  assert.equal(resp.headers.get("x-etaf-edge"), "bypass");
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://cn.etaf.top/packages/etaf-0.8.2.tar?deployment=20261128T000000Z");
  assert.equal(calls[0].init.cf.cacheTtl, 0);
});

test("overseas tarball fetch uses 1-year CF edge cache and records install event", async () => {
  const calls = [];
  const recorded = [];
  const pending = [];
  const env = { ORIGIN_HOST: "cn.etaf.top", CN_REDIRECT_ENABLED: "true" };
  const req = new Request("https://etaf.top/packages/ebox-0.5.0.tar", {
    headers: { "cf-ipcountry": "US", "cf-connecting-ip": "8.8.8.8" },
  });
  const resp = await handleRequest(
    req,
    env,
    { waitUntil: (p) => pending.push(p) },
    {
      fetch: async (url, init) => {
        calls.push({ url, init });
        return new Response("ebox-tar", { status: 200 });
      },
      statsStub: {
        recordEvent: async (...args) => recorded.push(args),
      },
    },
  );
  await Promise.all(pending);

  assert.equal(resp.status, 200);
  assert.equal(resp.headers.get("x-etaf-edge"), "immutable");
  assert.equal(resp.headers.get("cache-control"), "public, max-age=31536000, immutable");
  assert.equal(calls[0].init.cf.cacheEverything, true);
  assert.equal(calls[0].init.cf.cacheTtlByStatus["200-299"], 31536000);
  assert.equal(recorded.length, 1);
  assert.equal(recorded[0][1], "ebox");
  assert.equal(recorded[0][2], "tar");
});

test("404 responses on immutable routes never emit long-lived Cache-Control", async () => {
  const env = { ORIGIN_HOST: "cn.etaf.top", CN_REDIRECT_ENABLED: "true" };
  const req = new Request("https://etaf.top/packages/missing-1.0.0.tar", {
    headers: { "cf-ipcountry": "US" },
  });
  const resp = await handleRequest(
    req,
    env,
    { waitUntil: () => {} },
    {
      fetch: async () =>
        new Response("Not Found", {
          status: 404,
          headers: { "cache-control": "public, max-age=31536000, immutable" },
        }),
    },
  );
  assert.equal(resp.status, 404);
  assert.equal(resp.headers.get("cache-control"), "no-store");
});

test("StatsStore pairs tar + sig within 60s, deduplicates daily, and merges baseline", () => {
  const store = new StatsStore(makeSqlAdapter());
  store.initSchema();
  assert.equal(store.isSeeded(), false);

  store.applyBaseline({
    schema: 1,
    since: "2026-10-27T13:56:28Z",
    total: 10,
    packages: { etaf: 7, ebox: 3 },
  });
  assert.equal(store.isSeeded(), true);

  // Unpaired tar (crawler/curl) does not count.
  assert.equal(store.recordEvent("h1", "etaf", "tar", 1_700_000_000), false);
  // Matching sig 15s later pairs and counts once.
  assert.equal(store.recordEvent("h1", "etaf", "sig", 1_700_000_015), true);
  // Same client same UTC day reinstalling does not double-count.
  assert.equal(store.recordEvent("h1", "etaf", "tar", 1_700_000_200), false);
  assert.equal(store.recordEvent("h1", "etaf", "sig", 1_700_000_205), false);
  // Sig arriving more than 60s apart does not pair.
  assert.equal(store.recordEvent("h2", "ebox", "sig", 1_700_000_000), false);
  assert.equal(store.recordEvent("h2", "ebox", "tar", 1_700_000_120), false);
  // Different client on same day DOES count (reverse order: sig then tar).
  assert.equal(store.recordEvent("h3", "etaf-md", "sig", 1_700_000_500), false);
  assert.equal(store.recordEvent("h3", "etaf-md", "tar", 1_700_000_510), true);

  const summary = store.getSummary(1_700_000_600_000);
  assert.equal(summary.schema, 1);
  assert.equal(summary.since, "2026-10-27T13:56:28Z");
  assert.equal(summary.total, 12);
  assert.deepEqual(summary.packages, { ebox: 3, etaf: 8, "etaf-md": 1 });

  // syncBaseline refreshes split-horizon origin counts without losing DO live_counts.
  store.syncBaseline({
    schema: 1,
    since: "2026-10-27T13:56:28Z",
    total: 15,
    packages: { etaf: 10, ebox: 4, ecss: 1 },
  });
  const merged = store.getSummary(1_700_000_700_000);
  assert.equal(merged.total, 17);
  assert.deepEqual(merged.packages, { ebox: 4, ecss: 1, etaf: 11, "etaf-md": 1 });
});

test("downloads.json uses edge cache across GET and HEAD to avoid repeated DO round-trips", async () => {
  const entries = new Map();
  const fakeCache = {
    async match(req) {
      const stored = entries.get(req.url);
      return stored ? stored.clone() : undefined;
    },
    async put(req, resp) {
      entries.set(req.url, resp.clone());
    },
  };
  let doCalls = 0;
  const pending = [];
  const env = { ORIGIN_HOST: "cn.etaf.top" };
  const statsStub = {
    async getSummary() {
      doCalls += 1;
      return { schema: 1, total: 42, packages: { etaf: 42 }, since: "2026-10-27T13:56:28Z", as_of: "2026-11-29T00:00:00Z" };
    },
  };

  // First HEAD populates GET cache with full JSON body while returning empty HEAD body.
  const first = await handleRequest(
    new Request("https://etaf.top/packages/downloads.json", { method: "HEAD" }),
    env,
    { waitUntil: (p) => pending.push(p) },
    { cache: fakeCache, statsStub },
  );
  await Promise.all(pending);
  assert.equal(first.status, 200);
  assert.equal(first.headers.get("x-etaf-edge"), "stats");
  assert.equal(first.headers.get("cache-control"), "public, max-age=60, s-maxage=60");
  assert.equal(await first.text(), "");
  assert.equal(doCalls, 1);

  // Subsequent GET hits edge cache without calling DO again.
  const second = await handleRequest(
    new Request("https://etaf.top/packages/downloads.json", { method: "GET" }),
    env,
    { waitUntil: () => {} },
    { cache: fakeCache, statsStub },
  );
  assert.equal(second.status, 200);
  assert.equal(second.headers.get("x-etaf-edge"), "stats-cache");
  assert.equal((await second.json()).total, 42);
  assert.equal(doCalls, 1);
});

function makeSponsorStub(store) {
  return createSponsorStub(store);
}

test("classifyPath isolates /api/sponsor/* as uncached API while non-API POST stays 405", async () => {
  const api = classifyPath("/api/sponsor/submit");
  assert.equal(api.kind, "sponsor-api");
  assert.equal(api.cnRedirect, false);
  assert.equal(api.edgeTtl, 0);
  assert.equal(api.browserCacheControl, "no-store");

  const denied = await handleRequest(
    new Request("https://etaf.top/sponsor/", { method: "POST" }),
    { ORIGIN_HOST: "cn.etaf.top" },
    { waitUntil: () => {} },
  );
  assert.equal(denied.status, 405);
});

test("sponsor validation rejects non-https URLs, shorteners, and missing public name", () => {
  assert.equal(validateSubmissionInput({ amount_cny: 0, channel: "wechat", name: "A" }).ok, false);
  assert.equal(validateSubmissionInput({ amount_cny: 50, channel: "wechat", is_public: true, name: "" }).ok, false);
  assert.equal(validateSubmissionInput({ amount_cny: 50, channel: "wechat", name: "Alice", url: "javascript:alert(1)" }).ok, false);
  assert.equal(validateSubmissionInput({ amount_cny: 50, channel: "wechat", name: "Alice", url: "http://example.com" }).ok, false);
  assert.equal(validateSubmissionInput({ amount_cny: 50, channel: "wechat", name: "Alice", url: "https://bit.ly/abc" }).ok, false);

  const okAnon = validateSubmissionInput({ amount_cny: 20, channel: "alipay", is_public: false });
  assert.equal(okAnon.ok, true);
  assert.equal(okAnon.value.tier, "coffee");

  const badSurvey = validateSurveyInput({ has_built: true, built_url: "http://bad.example" });
  assert.equal(badSurvey.ok, false);
});

test("SponsorStore full lifecycle: submit, rate limit, confirm + Telegram, post-payment survey, admin review", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const telegramCalls = [];
  const pendingWork = [];
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    SPONSOR_ADMIN_TOKEN: "secret-admin-token",
    TELEGRAM_BOT_TOKEN: "tg-bot-token",
    TELEGRAM_CHAT_ID: "123456",
  };
  const fakeFetch = async (url, init) => {
    if (String(url).includes("api.telegram.org")) {
      telegramCalls.push(JSON.parse(init.body));
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    }
    throw new Error(`unexpected fetch: ${url}`);
  };
  const ctx = { waitUntil: (p) => pendingWork.push(p) };

  // 1. Submit sponsor profile
  const submitResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/submit", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "203.0.113.10" },
      body: JSON.stringify({
        amount_cny: 120,
        channel: "wechat",
        is_public: true,
        kind: "project",
        name: "Acme Emacs Lab",
        url: "https://acme.example.org",
        github: "https://github.com/acme/etaf-plugin",
        tagline: "Building native Emacs workflows",
        email: "ops@acme.example.org",
      }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(submitResp.status, 201);
  assert.equal(submitResp.headers.get("cache-control"), "private, no-store, max-age=0");
  const created = await submitResp.json();
  assert.equal(created.ok, true);
  assert.match(created.code, /^ETAF-[23456789A-HJ-NP-Z]{4}$/);
  assert.equal(created.tier, "patron");
  assert.ok(created.edit_token.length >= 32);

  // Wrong edit_token must be rejected
  const badConfirm = await handleRequest(
    new Request("https://etaf.top/api/sponsor/confirm", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: created.id, edit_token: "wrong-token" }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(badConfirm.status, 403);

  // 2. Confirm payment (triggers Telegram once; repeat confirm is idempotent)
  const confirmReq = () =>
    new Request("https://etaf.top/api/sponsor/confirm", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ id: created.id, edit_token: created.edit_token }),
    });
  const confirmResp = await handleRequest(confirmReq(), env, ctx, { fetch: fakeFetch, sponsorStub });
  assert.equal(confirmResp.status, 200);
  assert.equal((await confirmResp.json()).status, "paid_claimed");
  await handleRequest(confirmReq(), env, ctx, { fetch: fakeFetch, sponsorStub });
  await Promise.all(pendingWork);
  assert.equal(telegramCalls.length, 1);
  assert.match(telegramCalls[0].text, new RegExp(created.code));

  // 3. Submit optional post-payment survey
  const surveyResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/survey", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        id: created.id,
        edit_token: created.edit_token,
        using_apps: ["etaf-md", "etaf-desktop"],
        has_built: true,
        built_name: "etaf-kanban",
        built_url: "https://github.com/acme/etaf-kanban",
        built_summary: "Kanban board built on ETAF",
        allow_showcase: true,
        message: "Love the fast incremental rendering!",
        message_public: true,
      }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(surveyResp.status, 200);
  await Promise.all(pendingWork);
  assert.equal(telegramCalls.length, 2);
  assert.match(telegramCalls[1].text, /etaf-kanban/);

  // 4. Admin API requires POST (never cacheable GET) and bearer token
  const getBlocked = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/pending"),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(getBlocked.status, 405);

  const unauth = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/pending", { method: "POST" }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(unauth.status, 401);

  const pendingResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/pending", {
      method: "POST",
      headers: { authorization: "Bearer secret-admin-token" },
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(pendingResp.status, 200);
  const pendingData = await pendingResp.json();
  assert.equal(pendingData.count, 1);
  assert.equal(pendingData.items[0].code, created.code);
  assert.deepEqual(pendingData.items[0].survey.using_apps, ["etaf-md", "etaf-desktop"]);
  assert.equal(pendingData.items[0].survey.built_name, "etaf-kanban");

  // 5. Survey stats aggregate app popularity
  const statsResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/stats", {
      method: "POST",
      headers: { authorization: "Bearer secret-admin-token" },
    }),
    env,
    ctx,
    { sponsorStub },
  );
  const statsData = await statsResp.json();
  assert.equal(statsData.responses_total, 1);
  assert.equal(statsData.built_projects_reported, 1);
  assert.equal(statsData.public_messages, 1);

  // 6. Approve removes from pending list
  const reviewResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/review", {
      method: "POST",
      headers: {
        authorization: "Bearer secret-admin-token",
        "content-type": "application/json",
      },
      body: JSON.stringify({ code: created.code, status: "approved", note: "verified ¥120" }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(reviewResp.status, 200);

  const afterReview = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/pending", {
      method: "POST",
      headers: { authorization: "Bearer secret-admin-token" },
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal((await afterReview.json()).count, 0);

  // 7. Rate limit blocks after 6 submissions in window from same IP
  for (let i = 0; i < 5; i++) {
    const r = await handleRequest(
      new Request("https://etaf.top/api/sponsor/submit", {
        method: "POST",
        headers: { "content-type": "application/json", "cf-connecting-ip": "203.0.113.10" },
        body: JSON.stringify({ amount_cny: 15, channel: "alipay", is_public: false }),
      }),
      env,
      ctx,
      { sponsorStub },
    );
    assert.equal(r.status, 201);
  }
  const blocked = await handleRequest(
    new Request("https://etaf.top/api/sponsor/submit", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "203.0.113.10" },
      body: JSON.stringify({ amount_cny: 15, channel: "alipay", is_public: false }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(blocked.status, 429);
});

test("Monthly bank-card subscription checkout, HMAC webhook activation, public feed and cancellation", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    CREEM_API_KEY: "creem_live_unit_key",
    CREEM_PRODUCT_PATRON: "prod_patron_100",
    CREEM_WEBHOOK_SECRET: "whsec_unit_test",
  };
  const ctx = { waitUntil: () => {} };

  const checkoutResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/checkout", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "198.51.100.8" },
      body: JSON.stringify({
        amount_cny: 100,
        is_public: true,
        kind: "brand",
        name: "CardBrand",
        url: "https://cardbrand.example.com",
        tagline: "Monthly card supporter",
        email: "card@example.com",
      }),
    }),
    env,
    ctx,
    {
      sponsorStub,
      fetch: async (url) => {
        assert.equal(url, "https://api.creem.io/v1/checkouts");
        return new Response(JSON.stringify({ checkout_url: "https://checkout.creem.io/s_123" }), { status: 200 });
      },
    },
  );
  assert.equal(checkoutResp.status, 201);
  const session = await checkoutResp.json();
  assert.equal(session.checkout_url, "https://checkout.creem.io/s_123");

  // Webhook activates subscription automatically
  const webhookPayload = JSON.stringify({
    eventType: "subscription.active",
    object: {
      id: "sub_live_999",
      customer_portal_url: "https://billing.creem.io/p_999",
      metadata: { submission_id: session.id },
    },
  });
  const sig = await hmacSha256Hex("whsec_unit_test", webhookPayload);
  const whResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/webhook/creem", {
      method: "POST",
      headers: { "content-type": "application/json", "creem-signature": sig },
      body: webhookPayload,
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(whResp.status, 200);

  // Public feed immediately reflects the active monthly sponsor (without exposing email)
  const feedResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/public.json"),
    env,
    ctx,
    { sponsorStub },
  );
  const feed = await feedResp.json();
  assert.equal(feed.sponsors.length, 1);
  assert.equal(feed.sponsors[0].name, "CardBrand");
  assert.equal(feed.sponsors[0].cadence, "monthly");
  assert.equal("email" in feed.sponsors[0], false);

  // Cancellation webhook moves sponsor to past status
  const cancelPayload = JSON.stringify({
    eventType: "subscription.canceled",
    object: { id: "sub_live_999" },
  });
  const cancelSig = await hmacSha256Hex("whsec_unit_test", cancelPayload);
  const cancelResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/webhook/creem", {
      method: "POST",
      headers: { "content-type": "application/json", "creem-signature": cancelSig },
      body: cancelPayload,
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(cancelResp.status, 200);
  const feedAfter = await (
    await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })
  ).json();
  assert.equal(feedAfter.sponsors[0].status, "past");
});

test("Avatar upload + magic-byte guard, dynamic SVG badge, pre-paid invite link, OTP self-service, non-disruptive revision & Telegram webhook", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const sentEmails = [];
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    SPONSOR_ADMIN_TOKEN: "adm-tok",
    TELEGRAM_BOT_TOKEN: "tg-tok",
    TELEGRAM_CHAT_ID: "999",
    TELEGRAM_WEBHOOK_SECRET: "tg-wh-sec",
    RESEND_API_KEY: "re_test_key",
  };
  const pending = [];
  const ctx = { waitUntil: (p) => pending.push(p) };
  const fakeFetch = async (url, init) => {
    if (String(url).includes("api.resend.com")) {
      sentEmails.push(JSON.parse(init.body));
      return new Response(JSON.stringify({ id: "em_1" }), { status: 200 });
    }
    if (String(url).includes("api.telegram.org")) {
      return new Response(JSON.stringify({ ok: true }), { status: 200 });
    }
    throw new Error(`unexpected fetch ${url}`);
  };

  assert.equal(parseAndValidateAvatarData("data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=").ok, false);
  const validPngDataUrl =
    "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
  assert.equal(parseAndValidateAvatarData(validPngDataUrl).ok, true);

  // 1. Maintainer creates pre-paid invite link for a private offline friend
  const invCreate = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/invite", {
      method: "POST",
      headers: { authorization: "Bearer adm-tok", "content-type": "application/json" },
      body: JSON.stringify({ amount_cny: 200, preset_name: "FriendLab", note: "WeChat transfer" }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(invCreate.status, 201);
  const invData = await invCreate.json();
  assert.match(invData.code, /^inv_/);
  assert.match(invData.invite_url_zh, /invite=inv_/);

  // 2. Friend redeems invite link with uploaded PNG icon (goes straight to approved)
  const redeemResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/invite/redeem", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "198.51.100.22" },
      body: JSON.stringify({
        invite_code: invData.code,
        is_public: true,
        name: "FriendLab",
        url: "https://friendlab.example.com",
        tagline: "Native Emacs extensions",
        email: "friend@example.com",
        avatar_data: validPngDataUrl,
      }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(redeemResp.status, 201);
  const redeemed = await redeemResp.json();
  assert.equal(redeemed.status, "approved");

  // Second redemption of same invite code returns 409 Conflict
  const redeemAgain = await handleRequest(
    new Request("https://etaf.top/api/sponsor/invite/redeem", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ invite_code: invData.code, is_public: true, name: "Dup" }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(redeemAgain.status, 409);

  // 3. Avatar binary endpoint & dynamic SVG badge endpoint
  const avResp = await handleRequest(new Request(`https://etaf.top${redeemed.avatar_url}`), env, ctx, { sponsorStub });
  assert.equal(avResp.status, 200);
  assert.equal(avResp.headers.get("content-type"), "image/png");
  assert.ok((await avResp.arrayBuffer()).byteLength > 20);

  const badgeResp = await handleRequest(
    new Request(`https://etaf.top/api/sponsor/badge/${redeemed.id}.svg`),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(badgeResp.status, 200);
  assert.match(await badgeResp.text(), /Patron/);

  // 4. Passwordless 6-digit OTP email lookup & verification
  const lookupResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/manage/lookup", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ email: "friend@example.com", lang: "zh" }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  await Promise.all(pending);
  assert.equal(lookupResp.status, 200);
  assert.equal(sentEmails.length, 1);
  const otpMatch = /(\d{6})/.exec(sentEmails[0].subject);
  assert.ok(otpMatch, "OTP code sent in email subject");

  const verifyResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/manage/verify", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ email: "friend@example.com", code: otpMatch[1] }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(verifyResp.status, 200);
  const verified = await verifyResp.json();
  assert.equal(verified.summary.total_amount_cny, 200);
  assert.ok(verified.manage_session);

  // 5. Non-disruptive revision: changing external domain queues revision while keeping old URL live
  const updResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/manage/update", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({
        id: redeemed.id,
        manage_session: verified.manage_session,
        is_public: true,
        name: "FriendLab v2",
        url: "https://newdomain.example.org",
        tagline: "Updated tagline",
      }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(updResp.status, 200);
  assert.equal((await updResp.json()).queued_revision, true);

  const feedDuring = await (
    await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })
  ).json();
  assert.equal(feedDuring.sponsors[0].url, "https://friendlab.example.com/");

  // 6. Maintainer approves revision via Telegram 1-click inline button webhook
  const tgWh = await handleRequest(
    new Request("https://etaf.top/api/sponsor/webhook/telegram", {
      method: "POST",
      headers: {
        "content-type": "application/json",
        "x-telegram-bot-api-secret-token": "tg-wh-sec",
      },
      body: JSON.stringify({
        callback_query: { id: "cq_1", data: `rev_ok:${redeemed.id}` },
      }),
    }),
    env,
    ctx,
    { fetch: fakeFetch, sponsorStub },
  );
  assert.equal(tgWh.status, 200);

  const feedAfterRev = await (
    await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })
  ).json();
  assert.equal(feedAfterRev.sponsors[0].name, "FriendLab v2");
  assert.equal(feedAfterRev.sponsors[0].url, "https://newdomain.example.org/");
});

test("GitHub avatar & website favicon auto-fetch, dynamic sponsors.svg board, and admin brute-force lockout", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    SPONSOR_ADMIN_TOKEN: "adm-strong-tok",
  };
  const ctx = { waitUntil: () => {} };

  // Minimal 18-byte JPEG magic payload + clean vector SVG + malicious script SVG
  const fakeJpeg = new Uint8Array([
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
    0x01, 0x00, 0x00, 0x01, 0xff, 0xd9,
  ]);
  const cleanSvg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><rect width="24" height="24" rx="4" fill="#7c58d6"/></svg>';
  const evilSvg = '<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>';

  const iconFetch = async (rawUrl) => {
    const u = String(rawUrl);
    if (u === "https://github.com/alice-dev.png?size=160") {
      return new Response(fakeJpeg, { status: 200, headers: { "content-type": "image/jpeg" } });
    }
    if (u === "https://studio.example.org/") {
      return new Response(
        '<!doctype html><html><head><link rel="icon" href="/brand/mark.svg" type="image/svg+xml"></head></html>',
        { status: 200, headers: { "content-type": "text/html" } },
      );
    }
    if (u === "https://studio.example.org/brand/mark.svg") {
      return new Response(cleanSvg, { status: 200, headers: { "content-type": "image/svg+xml" } });
    }
    if (u === "https://evil.example.org/") {
      return new Response('<html><head><link rel="icon" href="/evil.svg"></head></html>', {
        status: 200,
        headers: { "content-type": "text/html" },
      });
    }
    if (u === "https://evil.example.org/evil.svg") {
      return new Response(evilSvg, { status: 200, headers: { "content-type": "image/svg+xml" } });
    }
    return new Response("not found", { status: 404 });
  };

  // 1. Live preview icon endpoint works for GitHub handle & clean website SVG, rejects evil script SVG & localhost SSRF
  const ghIconResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/icon?url=https://github.com/alice-dev/my-repo"),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(ghIconResp.status, 200);
  assert.equal(ghIconResp.headers.get("content-type"), "image/jpeg");

  const evilIconResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/icon?url=https://evil.example.org/"),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(evilIconResp.status, 404);

  const ssrfResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/icon?url=https://127.0.0.1/favicon.ico"),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(ssrfResp.status, 404);

  // Social profile links never borrow the platform's own favicon as the supporter avatar
  let platformFetches = 0;
  const countingFetch = async (u) => {
    if (String(u).includes("x.com") || String(u).includes("bilibili.com")) platformFetches += 1;
    return iconFetch(u);
  };
  for (const social of ["https://x.com/alice", "https://space.bilibili.com/12345"]) {
    const socialResp = await handleRequest(
      new Request(`https://etaf.top/api/sponsor/icon?url=${encodeURIComponent(social)}`),
      env,
      ctx,
      { sponsorStub, iconFetch: countingFetch },
    );
    assert.equal(socialResp.status, 404);
  }
  assert.equal(platformFetches, 0);

  // 2. Small-amount (¥10) GitHub supporter and ¥200 website supporter BOTH auto-persist avatars and appear equally in sponsors.svg
  const sub1 = await handleRequest(
    new Request("https://etaf.top/api/sponsor/submit", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "198.51.100.50" },
      body: JSON.stringify({
        amount_cny: 10,
        is_public: true,
        name: "Alice Dev",
        url: "https://github.com/alice-dev",
        tagline: "Love ETAF!",
      }),
    }),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(sub1.status, 201);
  const d1 = await sub1.json();
  assert.match(d1.avatar_url, /\.jpg\?v=/);

  const sub2 = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/manual-add", {
      method: "POST",
      headers: {
        authorization: "Bearer adm-strong-tok",
        "content-type": "application/json",
        "cf-connecting-ip": "198.51.100.51",
      },
      body: JSON.stringify({
        amount_cny: 200,
        is_public: true,
        name: "Studio Org",
        url: "https://studio.example.org/",
        tagline: "Vector tools",
      }),
    }),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(sub2.status, 201);
  const d2 = await sub2.json();
  assert.match(d2.avatar_url, /\.svg\?v=/);

  await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/review", {
      method: "POST",
      headers: { authorization: "Bearer adm-strong-tok", "content-type": "application/json" },
      body: JSON.stringify({ id: d1.id, status: "approved" }),
    }),
    env,
    ctx,
    { sponsorStub },
  );

  const boardResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/sponsors.svg"),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(boardResp.status, 200);
  const boardSvg = await boardResp.text();
  assert.match(boardSvg, /<clipPath id="avc0"><circle /);
  assert.match(boardSvg, /Alice Dev/);
  assert.match(boardSvg, /Love ETAF!/);
  assert.match(boardSvg, /Studio Org/);
  assert.match(boardSvg, /data:image\/jpeg;base64,/);
  assert.match(boardSvg, /data:image\/svg\+xml;base64,/);
  assert.match(boardSvg, /height="74"/);

  // Verify 3-row cap (+N overflow badge) when sponsor count exceeds 30
  const manyItems = Array.from({ length: 40 }, (_, i) => ({
    name: `Sponsor${i + 1}`,
    tagline: "",
    url: `https://s${i + 1}.example.com`,
  }));
  const { renderSponsorsBoardSvg } = await import("../../site/worker/sponsor.js");
  const cappedSvg = renderSponsorsBoardSvg({ brand: "ETAF", siteOrigin: "https://etaf.top", items: manyItems });
  assert.match(cappedSvg, /height="222"/);
  assert.match(cappedSvg, />\+11</);
  assert.doesNotMatch(cappedSvg, /Sponsor30/);

  // Reverse-chronological public ledger puts newest (#2 Studio) first while preserving permanent #1 seat for Alice
  const ledgerFeed = await (
    await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })
  ).json();
  assert.equal(ledgerFeed.sponsors.length, 2);
  assert.equal(ledgerFeed.sponsors[0].name, "Studio Org");
  assert.equal(ledgerFeed.sponsors[0].seat_no, 2);
  assert.equal(ledgerFeed.sponsors[1].name, "Alice Dev");
  assert.equal(ledgerFeed.sponsors[1].seat_no, 1);
  assert.match(ledgerFeed.sponsors[1].since, /^\d{4}-\d{2}-\d{2}$/);
  assert.match(ledgerFeed.sponsors[1].sponsored_at_label, /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/);
  assert.equal("email" in ledgerFeed.sponsors[0], false);
  assert.equal(ledgerFeed.summary.public_count, 2);
  assert.equal(ledgerFeed.summary.anonymous_count, 0);

  // 3. Admin brute-force lockout after 10 bad tokens from attacker IP
  for (let i = 0; i < 10; i++) {
    const r = await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/overview", {
        method: "POST",
        headers: { authorization: `Bearer wrong-${i}`, "cf-connecting-ip": "203.0.113.99" },
      }),
      env,
      ctx,
      { sponsorStub },
    );
    assert.equal(r.status, 401);
  }
  const lockedOut = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/overview", {
      method: "POST",
      headers: { authorization: "Bearer adm-strong-tok", "cf-connecting-ip": "203.0.113.99" },
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(lockedOut.status, 429);
});

test("Admin CRUD: overview lists all sponsors with seat_no, update edits profile/survey/avatar/status, delete removes record and invite", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    SPONSOR_ADMIN_TOKEN: "adm-crud-tok",
  };
  const ctx = { waitUntil: () => {} };
  const authHeaders = {
    authorization: "Bearer adm-crud-tok",
    "content-type": "application/json",
    "cf-connecting-ip": "198.51.100.77",
  };
  const fakeJpeg = new Uint8Array([
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01,
    0x01, 0x00, 0x00, 0x01, 0xff, 0xd9,
  ]);
  const iconFetch = async (rawUrl) => {
    if (String(rawUrl) === "https://github.com/bob-emacs.png?size=160") {
      return new Response(fakeJpeg, { status: 200, headers: { "content-type": "image/jpeg" } });
    }
    return new Response("not found", { status: 404 });
  };

  // 1. Add two sponsors via admin/manual-add
  const r1 = await (
    await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/manual-add", {
        method: "POST",
        headers: authHeaders,
        body: JSON.stringify({
          name: "OldName",
          amount_cny: 50,
          is_public: true,
          url: "https://example.org/",
          email: "old@example.org",
          tagline: "Initial note",
          created_at: 1798800000,
          using_apps: ["etaf-md"],
          message: "Nice work",
          message_public: true,
        }),
      }),
      env,
      ctx,
      { sponsorStub, iconFetch },
    )
  ).json();
  assert.equal(r1.ok, true);

  const r2 = await (
    await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/manual-add", {
        method: "POST",
        headers: authHeaders,
        body: JSON.stringify({
          name: "SecondSupporter",
          amount_cny: 200,
          is_public: true,
          created_at: 1798810000,
        }),
      }),
      env,
      ctx,
      { sponsorStub, iconFetch },
    )
  ).json();
  assert.equal(r2.ok, true);

  // 2. Overview returns all_sponsors with seat_no, email, using_apps, message, sponsored_at_label
  const ov1 = await (
    await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/overview", { method: "POST", headers: authHeaders }),
      env,
      ctx,
      { sponsorStub },
    )
  ).json();
  assert.equal(ov1.ok, true);
  assert.equal(ov1.all_sponsors.length, 2);
  const rec1 = ov1.all_sponsors.find((x) => x.id === r1.id);
  const rec2 = ov1.all_sponsors.find((x) => x.id === r2.id);
  assert.equal(rec1.seat_no, 1);
  assert.equal(rec2.seat_no, 2);
  assert.equal(rec1.email, "old@example.org");
  assert.deepEqual(rec1.using_apps, ["etaf-md"]);
  assert.equal(rec1.message, "Nice work");
  assert.equal(rec1.message_public, true);
  assert.match(rec1.sponsored_at_label, /^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$/);

  // 3. Edit sponsor #1: rename, increase amount -> patron tier, change URL + refresh_avatar, update survey & built_project
  const updResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/update", {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({
        id: r1.id,
        name: "Bob Emacs",
        amount_cny: 150,
        url: "https://github.com/bob-emacs",
        refresh_avatar: true,
        tagline: "Updated tagline",
        using_apps: ["etaf-md", "etaf-desktop", "etaf-reader"],
        built_name: "etaf-notes",
        built_url: "https://github.com/bob-emacs/etaf-notes",
        allow_showcase: true,
        message: "Keep shipping!",
        message_public: true,
        created_at: 1798801234,
      }),
    }),
    env,
    ctx,
    { sponsorStub, iconFetch },
  );
  assert.equal(updResp.status, 200);
  const upd = await updResp.json();
  assert.equal(upd.tier, "patron");
  assert.match(upd.avatar_url, /\.jpg\?v=/);

  const feedAfterUpd = await (
    await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })
  ).json();
  const bob = feedAfterUpd.sponsors.find((s) => s.name === "Bob Emacs");
  assert.ok(bob);
  assert.equal(bob.url, "https://github.com/bob-emacs");
  assert.equal(bob.tagline, "Updated tagline");
  assert.equal(bob.quote, "Keep shipping!");
  assert.deepEqual(bob.using_apps, ["etaf-md", "etaf-desktop", "etaf-reader"]);
  assert.equal(bob.built_project.name, "etaf-notes");

  // 4. Clear avatar + set status='past' hides from active count while keeping in overview
  const clearResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/update", {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ id: r1.id, clear_avatar: true, status: "past" }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(clearResp.status, 200);
  assert.equal((await clearResp.json()).avatar_url, "");
  const avGone = await handleRequest(
    new Request(`https://etaf.top/api/sponsor/avatar/${r1.id}.jpg`),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(avGone.status, 404);

  // 5. Reject invalid update input
  const badUpd = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/update", {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ id: r1.id, url: "http://insecure.local" }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(badUpd.status, 400);

  // 6. Permanently delete sponsor #2 and verify public feed & overview drop it
  const delResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/delete", {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ id: r2.id }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(delResp.status, 200);
  assert.equal((await delResp.json()).deleted, true);

  const ovAfterDel = await (
    await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/overview", { method: "POST", headers: authHeaders }),
      env,
      ctx,
      { sponsorStub },
    )
  ).json();
  assert.equal(ovAfterDel.all_sponsors.length, 1);
  assert.equal(ovAfterDel.all_sponsors[0].id, r1.id);

  // 7. Create & delete an unredeemed invite
  const invRes = await (
    await handleRequest(
      new Request("https://etaf.top/api/sponsor/admin/invite", {
        method: "POST",
        headers: authHeaders,
        body: JSON.stringify({ amount_cny: 100, preset_name: "TempInvite" }),
      }),
      env,
      ctx,
      { sponsorStub },
    )
  ).json();
  assert.equal(invRes.ok, true);
  const delInv = await handleRequest(
    new Request("https://etaf.top/api/sponsor/admin/delete-invite", {
      method: "POST",
      headers: authHeaders,
      body: JSON.stringify({ code: invRes.code }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(delInv.status, 200);
});

test("Creem USD monthly plans: CREEM_ENABLED gate, brand webhook isolation, test-api auto-select, and on-demand billing portal", async () => {
  const store = new SponsorStore(makeSqlAdapter());
  store.initSchema();
  const sponsorStub = makeSponsorStub(store);
  const plans = [
    { id: "supporter-5", usd: 5, cny: 36, product_id: "prod_test_5" },
    { id: "patron-20", usd: 20, cny: 145, product_id: "prod_test_20" },
  ];
  const env = {
    ORIGIN_HOST: "cn.etaf.top",
    SPONSOR_BRAND_LABEL: "ETAF",
    CREEM_ENABLED: "false",
    CREEM_API_KEY: "creem_test_unit_key",
    CREEM_WEBHOOK_SECRET: "whsec_unit_test",
    CREEM_MONTHLY_PLANS: JSON.stringify(plans),
  };
  const ctx = { waitUntil: () => {} };

  // 1. When CREEM_ENABLED=false, public.json hides card billing and checkout returns 503
  const pubOff = await (await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })).json();
  assert.equal(pubOff.card_enabled, false);
  assert.deepEqual(pubOff.monthly_plans, []);
  const ckOff = await handleRequest(
    new Request("https://etaf.top/api/sponsor/checkout", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "198.51.100.88" },
      body: JSON.stringify({ plan_id: "supporter-5", amount_cny: 36, name: "Carol", email: "carol@example.org", is_public: true }),
    }),
    env,
    ctx,
    { sponsorStub },
  );
  assert.equal(ckOff.status, 503);

  // 2. Enable Creem: public.json exposes USD/CNY plans WITHOUT leaking product_id
  env.CREEM_ENABLED = "true";
  const pubOn = await (await handleRequest(new Request("https://etaf.top/api/sponsor/public.json"), env, ctx, { sponsorStub })).json();
  assert.equal(pubOn.card_enabled, true);
  assert.deepEqual(pubOn.monthly_plans, [
    { id: "supporter-5", usd: 5, cny: 36 },
    { id: "patron-20", usd: 20, cny: 145 },
  ]);
  assert.equal("product_id" in pubOn.monthly_plans[0], false);

  // 3. Checkout auto-selects https://test-api.creem.io for creem_test_ keys and sends brand metadata
  const creemCalls = [];
  const fakeFetch = async (url, init) => {
    creemCalls.push({ url: String(url), body: JSON.parse(init?.body || "{}") });
    if (String(url) === "https://test-api.creem.io/v1/checkouts") {
      return new Response(JSON.stringify({ checkout_url: "https://creem.io/test/checkout/ch_123" }), { status: 200 });
    }
    if (String(url) === "https://test-api.creem.io/v1/customers/billing") {
      return new Response(JSON.stringify({ customer_portal_link: "https://portal.creem.io/live_sess_xyz" }), { status: 200 });
    }
    return new Response("{}", { status: 200 });
  };

  const ckOn = await handleRequest(
    new Request("https://etaf.top/api/sponsor/checkout", {
      method: "POST",
      headers: { "content-type": "application/json", "cf-connecting-ip": "198.51.100.89" },
      body: JSON.stringify({ plan_id: "patron-20", amount_cny: 1, name: "Carol", email: "carol@example.org", is_public: true }),
    }),
    env,
    ctx,
    { sponsorStub, fetch: fakeFetch },
  );
  assert.equal(ckOn.status, 201);
  const ckData = await ckOn.json();
  assert.equal(ckData.amount_cny, 145);
  assert.equal(ckData.checkout_url, "https://creem.io/test/checkout/ch_123");
  assert.equal(creemCalls[0].url, "https://test-api.creem.io/v1/checkouts");
  assert.equal(creemCalls[0].body.product_id, "prod_test_20");
  assert.equal(creemCalls[0].body.metadata.brand, "ETAF");
  assert.equal(creemCalls[0].body.metadata.plan_id, "patron-20");

  // 4. Webhook ignores foreign brand events cleanly with 200
  const otherBody = JSON.stringify({ event: "checkout.completed", data: { metadata: { brand: "EGFX", submission_id: "other" } } });
  const otherSig = await hmacSha256Hex("whsec_unit_test", otherBody);
  const otherResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/webhook/creem", {
      method: "POST",
      headers: { "content-type": "application/json", "creem-signature": otherSig },
      body: otherBody,
    }),
    env,
    ctx,
    { sponsorStub, fetch: fakeFetch },
  );
  assert.equal(otherResp.status, 200);
  assert.equal((await otherResp.json()).ignored, "other_brand");

  // 5. Real-format webhook activates subscription & stores customer_id; manage/verify generates fresh portal link
  const okBody = JSON.stringify({
    event: "checkout.completed",
    data: {
      id: "ch_123",
      customer: { id: "cust_carol_1", email: "carol@example.org" },
      subscription: { id: "sub_carol_1" },
      metadata: { brand: "ETAF", submission_id: ckData.id, plan_id: "patron-20" },
    },
  });
  const okSig = await hmacSha256Hex("whsec_unit_test", okBody);
  const okResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/webhook/creem", {
      method: "POST",
      headers: { "content-type": "application/json", "creem-signature": okSig },
      body: okBody,
    }),
    env,
    ctx,
    { sponsorStub, fetch: fakeFetch },
  );
  assert.equal(okResp.status, 200);

  const challenge = await store.createMagicChallenge("carol@example.org");
  const verResp = await handleRequest(
    new Request("https://etaf.top/api/sponsor/manage/verify", {
      method: "POST",
      headers: { "content-type": "application/json" },
      body: JSON.stringify({ email: "carol@example.org", code: challenge.code }),
    }),
    env,
    ctx,
    { sponsorStub, fetch: fakeFetch },
  );
  assert.equal(verResp.status, 200);
  const verData = await verResp.json();
  assert.equal(verData.records[0].portal_url, "https://portal.creem.io/live_sess_xyz");
  assert.equal(creemCalls[1].url, "https://test-api.creem.io/v1/customers/billing");
  assert.equal(creemCalls[1].body.customer_id, "cust_carol_1");
});
