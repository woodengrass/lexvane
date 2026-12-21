import { defineConfig } from "cf/config";

export default defineConfig({
  worker: {
    name: "lexvane-site",
    compatibilityDate: "2026-12-21",
    domains: ["lexvane.app", "www.lexvane.app"],
    assets: { htmlHandling: "drop-trailing-slash" },
    workersDev: false,
    previewUrls: false,
    observability: { enabled: false, traces: { enabled: false } },
  },
});
