import { DurableObject } from "cloudflare:workers";
import { StatsStore, handleRequest } from "./router.js";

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

export default {
  async fetch(request, env, ctx) {
    return handleRequest(request, env, ctx);
  },
};
