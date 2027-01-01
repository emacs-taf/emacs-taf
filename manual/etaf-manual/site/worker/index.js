import { DurableObject } from "cloudflare:workers";
import { StatsStore, handleRequest } from "./router.js";
import { SponsorStore } from "./sponsor.js";

const BASELINE_REFRESH_MS = 10 * 60 * 1000;
const BASELINE_RETRY_MS = 60 * 1000;

export class DownloadStatsDO extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.store = new StatsStore(ctx.storage.sql);
    this.syncPromise = null;
    this.lastSyncAt = 0;
    this.lastAttemptAt = 0;
    ctx.blockConcurrencyWhile(async () => {
      this.store.initSchema();
    });
  }

  async ensureBaselineFresh() {
    const now = Date.now();
    const seeded = this.store.isSeeded();
    if (seeded && now - this.lastSyncAt < BASELINE_REFRESH_MS) return;
    if (now - this.lastAttemptAt < BASELINE_RETRY_MS) return;
    if (!this.syncPromise) {
      this.lastAttemptAt = now;
      this.syncPromise = (async () => {
        const originHost = this.env.ORIGIN_HOST || "cn.etaf.top";
        const resp = await fetch(`https://${originHost}/packages/downloads.json`, {
          headers: { "cache-control": "no-cache" },
        });
        if (!resp.ok) {
          throw new Error(`baseline sync fetch failed: ${resp.status}`);
        }
        const payload = await resp.json();
        this.store.syncBaseline(payload);
        this.lastSyncAt = Date.now();
      })().finally(() => {
        this.syncPromise = null;
      });
    }
    await this.syncPromise;
  }

  async recordEvent(clientHash, pkg, kind, tsSec) {
    try {
      await this.ensureBaselineFresh();
    } catch {
      // Proceed recording live installs even if baseline sync had a transient error.
    }
    return this.store.recordEvent(clientHash, pkg, kind, tsSec);
  }

  async getSummary() {
    try {
      await this.ensureBaselineFresh();
    } catch {
      // Return whatever baseline + live counts we have if origin is unreachable.
    }
    return this.store.getSummary(Date.now());
  }
}

export class SponsorStoreDO extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.store = new SponsorStore(ctx.storage.sql);
    ctx.blockConcurrencyWhile(async () => {
      this.store.initSchema();
    });
  }

  async submit(validated, ipHash) {
    const rate = this.store.checkAndRecordRateLimit(ipHash);
    if (!rate.allowed) {
      return {
        ok: false,
        statusCode: 429,
        error: "Too many submissions from this network; please try again in 10 minutes.",
      };
    }
    const data = await this.store.createSubmission(validated, { ipHash });
    return { ok: true, data };
  }

  async confirm(id, editToken) {
    return this.store.confirmPayment(id, editToken);
  }

  async saveSurvey(id, editToken, validated) {
    return this.store.saveSurvey(id, editToken, validated);
  }

  async saveStandaloneFeedback(validated, ipHash) {
    return this.store.saveStandaloneFeedback(validated, ipHash);
  }

  async activateSubscription(params) {
    return this.store.activateSubscription(params);
  }

  async cancelSubscription(params) {
    return this.store.cancelSubscription(params);
  }

  async getPublicFeed() {
    return this.store.getPublicFeed();
  }

  async getAvatar(key) {
    return this.store.getAvatar(key);
  }

  async getBadgeInfo(idOrCode) {
    return this.store.getBadgeInfo(idOrCode);
  }

  async lookupByEmail(email) {
    return this.store.lookupByEmail(email);
  }

  async createMagicChallenge(email) {
    return this.store.createMagicChallenge(email);
  }

  async verifyMagicChallenge(params) {
    return this.store.verifyMagicChallenge(params);
  }

  async updateProfile(id, auth, patch) {
    return this.store.updateProfile(id, auth, patch);
  }

  async reviewRevision(idOrCode, action) {
    return this.store.reviewRevision(idOrCode, action);
  }

  async createInvite(params) {
    return this.store.createInvite(params);
  }

  async getInvite(code) {
    return this.store.getInvite(code);
  }

  async redeemInvite(code, body, ipHash) {
    return this.store.redeemInvite(code, body, ipHash);
  }

  async manualAddSponsor(body) {
    return this.store.manualAddSponsor(body);
  }

  async adminUpdateSponsor(idOrCode, patch) {
    return this.store.adminUpdateSponsor(idOrCode, patch);
  }

  async adminDeleteSponsor(idOrCode) {
    return this.store.adminDeleteSponsor(idOrCode);
  }

  async adminDeleteInvite(code) {
    return this.store.adminDeleteInvite(code);
  }

  async listPending(limit) {
    return this.store.listPending(limit);
  }

  async review(idOrCode, status, note) {
    return this.store.reviewSubmission(idOrCode, status, note);
  }

  async getSurveyStats() {
    return this.store.getSurveyStats();
  }

  async getAdminOverview() {
    return this.store.getAdminOverview();
  }
}

export default {
  async fetch(request, env, ctx) {
    return handleRequest(request, env, ctx);
  },
};
