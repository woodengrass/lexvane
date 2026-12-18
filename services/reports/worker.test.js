import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { Miniflare } from "miniflare";
import config from "./cloudflare.config.ts";

const entry = { id: crypto.randomUUID().toUpperCase(), version: "demo-2", kind: "entry", entryID: "lx:word:a", issue: "詞義或詞性" };
const question = { ...entry, kind: "question", issue: "選項或正解", mode: "choice", direction: "englishToChinese", optionIDs: ["b", entry.entryID] };

const beta = "/beta/v1/reports";

async function runtime(t, omit) {
  const { name, entrypoint, compatibilityDate } = config.worker;
  const env = { ...config.worker.env };
  if (omit) delete env[omit];
  const manifest = {
    mainModule: "worker.js", modulesRoot: process.cwd(),
    modules: { "worker.js": { type: "esm", contents: readFileSync(entrypoint, "utf8") } },
  };
  const mf = new Miniflare({ cf: false, workers: [{ config: { name, compatibilityDate, env, manifest } }] });
  t.after(() => mf.dispose());
  const db = omit === "DB" ? undefined : await mf.getD1Database("DB");
  const send = async (report, status, options = {}, path = "/v1/reports") => {
    const response = await mf.dispatchFetch("https://example.org" + path, {
      method: "POST", headers: { "content-type": "application/json", "cf-connecting-ip": "192.0.2.1" },
      body: JSON.stringify(report), ...options,
    });
    assert.equal(response.status, status);
    if (response.ok) assert.deepEqual(await response.json(), { id: report.id });
    else assert.equal(await response.text(), "");
  };
  const init = (target = db) => target.batch(readFileSync("schema.sql", "utf8").split(";").filter(s => s.trim()).map(s => target.prepare(s)));
  return { mf, db, init, send };
}

/*
test("only JSON POST without query, bounded even without Content-Length", async t => {
  const { send, init } = await runtime(t);
  await init();
  for (const path of ["/v1/reports?export", beta + "?", beta + "/", "/dev/v1/reports"])
    await send(entry, 404, {}, path);
  await send(entry, 405, { method: "GET", body: null }, beta);
  await send({ ...entry, beta: true }, 400, {}, beta);
  await send(entry, 405, { method: "GET", body: null });
  await send(entry, 415, { headers: { "content-type": "text/plain" } });
  await send(entry, 400, { body: "{" });
  const json = JSON.stringify(entry);
  const body = json.padEnd(8192 - Buffer.byteLength(json) + json.length);
  await send(entry, 201, { body });
  await send(entry, 413, { body: new Blob([body, " "]).stream(), duplex: "half" });
});

test("accept preview fields only, count graphemes and match issues to mode", async t => {
  const { send, init } = await runtime(t);
  await init();
  const missing = { id: crypto.randomUUID(), version: "v1", kind: "missing", term: "don't look-back", issue: "未收錄" };
  const prompt = { ...missing, kind: "prompt", term: undefined, prompt: "字".repeat(512), mode: "card", direction: "chineseToEnglish", issue: "例句或翻譯" };
  const note = "👩‍🏫".repeat(300);
  for (const invalid of [
    { ...entry, note: note + "a" }, { ...entry, note: null }, { ...entry, version: 1 },
    { ...entry, id: "00000000-0000-1000-8000-000000000000" }, { ...entry, device: "x" },
    { ...missing, term: "one two three four five" }, { ...missing, term: "a@b" },
    { ...question, selected: "b" }, { ...question, optionIDs: ["b", "c"] },
    { ...question, optionIDs: [entry.entryID, entry.entryID] }, { ...question, mode: "card" },
    { ...prompt, mode: "choice" }, { ...prompt, prompt: prompt.prompt + "a" },
  ]) await send(invalid, 400);
  await send({ ...entry, note }, 201);
  await send(missing, 201);
  await send({ ...prompt, id: crypto.randomUUID() }, 201);
});

test("retry keeps original options and status, counts distinct reports, expires only old rows", async t => {
  const { mf, db, send, init } = await runtime(t);
  await init();
  const betaDB = await mf.getD1Database("BETA_DB");
  await init(betaDB);
  await send(entry, 201, {}, beta);
  await betaDB.prepare("UPDATE reports SET received_at=unixepoch()-90*86400").run();
  const recent = { ...entry, id: crypto.randomUUID() };
  await send(recent, 201, {}, beta);
  await send(question, 201);
  await db.prepare("UPDATE reports SET status='resolved', received_at=unixepoch()-90*86400").run();
  await send(Object.fromEntries(Object.entries(question).reverse()), 200);
  await send({ ...question, optionIDs: [...question.optionIDs].reverse() }, 409);
  await send({ ...question, id: crypto.randomUUID(), note: "check" }, 201);
  assert.deepEqual((await db.prepare("SELECT total FROM report_counts").all()).results, [{ total: 2 }]);
  assert.equal(await db.prepare("SELECT count(*) AS n FROM reports").first("n"), 2);
  const saved = await db.prepare("SELECT payload FROM reports WHERE status='resolved'").first("payload");
  assert.deepEqual(JSON.parse(saved).optionIDs, question.optionIDs);
  await (await mf.getWorker()).scheduled();
  assert.deepEqual((await db.prepare("SELECT status FROM reports").all()).results, [{ status: "pending" }]);
  assert.deepEqual((await betaDB.prepare("SELECT id FROM reports").all()).results, [{ id: recent.id }]);
});

test("no receipt on missing table, limiter stops request 31 before storage", async t => {
  const { send, init, mf } = await runtime(t);
  await init(await mf.getD1Database("BETA_DB"));
  await send(entry, 503);
  for (let i = 1; i < 30; i++) await send({}, 400);
  await send(entry, 429);
  await send(entry, 201, {}, beta);
});

test("production accepts reports while beta has no schema", async t => {
  const { send, init } = await runtime(t);
  await init();
  await send(entry, 503, {}, beta);
  await send(entry, 201);
});

for (const missing of ["DB", "BETA_DB"]) {
  test(`missing ${missing} never writes to the other database`, async t => {
    const { send, init, mf } = await runtime(t, missing);
    const noProd = missing === "DB";
    await init(await mf.getD1Database(noProd ? "BETA_DB" : "DB"));
    await send(entry, 503, {}, noProd ? "/v1/reports" : beta);
    await send(entry, 201, {}, noProd ? beta : "/v1/reports");
  });
}
*/
