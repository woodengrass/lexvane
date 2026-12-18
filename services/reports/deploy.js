import { readFileSync } from "node:fs";

const { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: token } = process.env;
if (!account || !token) throw new Error("Set CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN in reports-production");

async function request(path, patch) {
  const response = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}/workers/${path}`, {
    method: patch ? "PATCH" : "GET",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/merge-patch+json" },
    body: JSON.stringify(patch),
  });
  const { success, result, errors } = await response.json();
  if (!response.ok || !success) throw new Error(`Cloudflare ${response.status}: ${JSON.stringify(errors)}`);
  return result;
}

// A merge patch inherits the newest version, which may be an unpublished draft.
const latest = "workers/lexvane-reports/versions/latest";
const { deployments } = await request("scripts/lexvane-reports/deployments");
const active = deployments[0].versions;
const version = await request(latest);
if (active.length !== 1 || active[0].percentage !== 100 || !version.id || active[0].version_id !== version.id) {
  throw new Error("Latest lexvane-reports version must serve 100% of traffic");
}

const binding = (name, type) => version.bindings.find(b => b.name === name && b.type === type);
const db = binding("DB", "d1")?.database_id;
const beta = binding("BETA_DB", "d1")?.database_id;
if (!db || !beta || db === beta || !binding("RATE_LIMITER", "ratelimit")) {
  throw new Error("Expected separate DB and BETA_DB databases and a RATE_LIMITER");
}

const deployed = await request(`${latest}?deploy=true`, {
  main_module: "worker.js",
  modules: [{
    name: "worker.js",
    content_type: "application/javascript+module",
    content_base64: readFileSync(new URL("./worker.js", import.meta.url), "base64"),
  }],
});
console.log(`Deployed lexvane-reports version ${deployed.id}`);
