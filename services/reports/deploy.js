import { readFileSync } from "node:fs";

const { CLOUDFLARE_ACCOUNT_ID: account, CLOUDFLARE_API_TOKEN: token } = process.env;
if (!account || !token) throw new Error("Set CLOUDFLARE_ACCOUNT_ID and CLOUDFLARE_API_TOKEN in reports-production");

async function request(path, body) {
  const response = await fetch(`https://api.cloudflare.com/client/v4/accounts/${account}/${path}`, {
    method: body ? "POST" : "GET",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const { success, result, errors } = await response.json();
  if (!response.ok || success !== true) throw new Error(`Cloudflare ${response.status}: ${JSON.stringify(errors)}`);
  return result;
}

// Pin inheritance to the serving version even if a draft is uploaded during deployment.
const versions = "workers/workers/lexvane-reports/versions";
const uuid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
const { deployments } = await request("workers/scripts/lexvane-reports/deployments");
const active = deployments[0]?.versions;
if (active?.length !== 1 || active[0].percentage !== 100 || !uuid.test(active[0].version_id)) {
  throw new Error("One lexvane-reports version must serve 100% of traffic");
}
const id = active[0].version_id;
const version = await request(`${versions}/${id}`);
if (version?.id !== id || !/^\d{4}-\d{2}-\d{2}$/.test(version.compatibility_date)) {
  throw new Error("Invalid serving version or compatibility date");
}

const binding = (name, type) => version.bindings?.find(b => b.name === name && b.type === type);
const db = binding("DB", "d1")?.database_id;
const beta = binding("BETA_DB", "d1")?.database_id;
if (!db || !beta || db === beta || !binding("RATE_LIMITER", "ratelimit")) {
  throw new Error("Expected separate DB and BETA_DB databases and a RATE_LIMITER");
}

// Apply the additive, idempotent schema to both bindings before the new Worker serves traffic.
const sql = readFileSync(new URL("./schema.sql", import.meta.url), "utf8");
for (const database of [db, beta]) {
  if (!uuid.test(database)) throw new Error("Invalid D1 database ID");
  const results = await request(`d1/database/${database}/query`, { sql });
  if (!results?.length || results.some(result => !result.success)) throw new Error("D1 schema migration failed");
}

const deployed = await request(`${versions}?deploy=true`, {
  compatibility_date: version.compatibility_date,
  bindings: ["DB", "BETA_DB", "RATE_LIMITER"].map(name => ({ type: "inherit", name, version_id: id })),
  main_module: "worker.js",
  modules: [{
    name: "worker.js",
    content_type: "application/javascript+module",
    content_base64: readFileSync(new URL("./worker.js", import.meta.url), "base64"),
  }],
});
if (!uuid.test(deployed?.id)) throw new Error("Cloudflare did not return a valid deployed version ID");
console.log(`Deployed lexvane-reports version ${deployed.id}`);
