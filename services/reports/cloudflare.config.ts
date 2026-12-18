import { bindings, defineConfig, triggers } from "cf/config";

export default defineConfig({
  worker: {
    name: "lexvane-reports",
    entrypoint: "./worker.js",
    compatibilityDate: "2026-12-18",
    observability: { enabled: false, traces: { enabled: false } },
    env: {
      DB: bindings.d1({ name: "lexvane-reports" }),
      BETA_DB: bindings.d1({ name: "lexvane-reports-beta" }),
      RATE_LIMITER: bindings.rateLimit({ namespace: "1864327051", simple: { limit: 30, period: 60 } }),
    },
    triggers: [triggers.scheduled({ schedule: "0 0 * * *" })],
  },
});
