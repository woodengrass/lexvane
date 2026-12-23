import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { Miniflare } from "miniflare";
import config from "./cloudflare.config.ts";

const reports = JSON.parse(readFileSync(new URL("./valid-reports.json", import.meta.url)));
const entry = { ...reports.entry, id: crypto.randomUUID().toUpperCase() };
const question = { ...reports.choiceQuestion, id: entry.id };

const beta = "/beta/v1/reports";
const bugs = "/v1/bug-reports";
const bug = {
  id: crypto.randomUUID(), kind: "bug", description: "按鈕沒有反應", appVersion: "1.0",
  appBuild: "27", osVersion: "27.0", deviceModel: "iPhone18,1", screen: "study-question:1",
};
const jpeg = "/9j/4AAQSkZJRgABAQAAAQABAAD/2Q==";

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
    assert.equal(response.status, status, `${report.mode ?? ""} ${report.kind ?? path}: ${response.status} !== ${status}`);
    if (response.ok) assert.deepEqual(await response.json(), { id: report.id });
    else assert.equal(await response.text(), "");
  };
  const init = (target = db) => target.batch(readFileSync("schema.sql", "utf8").split(";").filter(s => s.trim()).map(s => target.prepare(s)));
  return { mf, db, init, send };
}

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

test("bug reports reject private fields, invalid screenshots and oversized streamed bodies", async t => {
  const { send, init } = await runtime(t);
  await init();
  await send(bug, 400);
  await send(entry, 400, {}, bugs);
  for (const fields of [
    { examName: "期中考" }, { screen: "exam:期中考" }, { description: " " },
    { appBuild: null }, { screenshotJPEG: "aGVsbG8=" }, { screenshotJPEG: "%%%" },
  ]) await send({ ...bug, ...fields }, 400, {}, bugs);
  const oversizedJPEG = Buffer.alloc(256 * 1024 + 1, 0x61);
  oversizedJPEG.set([0xff, 0xd8, 0xff]);
  oversizedJPEG.set([0xff, 0xd9], oversizedJPEG.length - 2);
  await send({ ...bug, screenshotJPEG: oversizedJPEG.toString("base64") }, 413, {}, bugs);
  await send(bug, 413, {
    body: new Blob([JSON.stringify(bug), " ".repeat(370_000)]).stream(), duplex: "half",
  }, bugs);
});

test("migration preserves content; bug reports keep attachments, retry and expire in the correct database", async t => {
  const { mf, db, send, init } = await runtime(t);
  const betaDB = await mf.getD1Database("BETA_DB");
  for (const [target, path] of [[db, "/v1/reports"], [betaDB, beta]]) {
    await target.prepare(`CREATE TABLE reports (
      id TEXT PRIMARY KEY COLLATE NOCASE NOT NULL, payload TEXT NOT NULL,
      received_at INTEGER NOT NULL DEFAULT (unixepoch()), status TEXT NOT NULL DEFAULT 'pending'
    ) STRICT`).run();
    await send(entry, 201, {}, path);
    await init(target);
    await init(target);
    assert.equal(await target.prepare("SELECT total FROM report_counts").first("total"), 1);
  }
  const photo = { ...bug, screenshotJPEG: jpeg };
  const bare = { ...bug, id: crypto.randomUUID(), screen: "settings" };
  await send(photo, 201, {}, "/beta" + bugs);
  await send(photo, 200, {}, "/beta" + bugs);
  await send(bug, 409, {}, "/beta" + bugs);
  await send(bare, 201, {}, bugs);
  const rows = async target => (await target.prepare("SELECT id, payload FROM bug_reports").all()).results
    .map(({ id, payload }) => ({ id, ...JSON.parse(payload) }));
  assert.deepEqual(await rows(betaDB), [photo]);
  assert.deepEqual(await rows(db), [bare]);
  for (const target of [db, betaDB]) {
    assert.equal(await target.prepare("SELECT total FROM report_counts").first("total"), 1);
    await target.prepare("UPDATE bug_reports SET received_at=unixepoch()-90*86400").run();
  }
  await (await mf.getWorker()).scheduled();
  assert.deepEqual(await rows(db), []);
  assert.deepEqual(await rows(betaDB), []);
});

test("accept preview fields only, count graphemes and match issues to mode", async t => {
  const { send, init } = await runtime(t);
  await init();
  const missing = { ...reports.missing, id: crypto.randomUUID() };
  const prompt = { ...reports.card, id: crypto.randomUUID(), prompt: "字".repeat(512) };
  const note = "👩‍🏫".repeat(300);
  for (const invalid of [
    { ...entry, note: note + "a" }, { ...entry, note: null }, { ...entry, version: 1 },
    { ...entry, id: "00000000-0000-1000-8000-000000000000" }, { ...entry, device: "x" },
    { ...missing, term: "one two three four five" }, { ...missing, term: "a@b" },
    { ...question, selected: "b" }, { ...question, optionIDs: ["b", "c"] },
    { ...question, optionIDs: [entry.entryID, entry.entryID] }, { ...question, mode: "card" },
    { ...prompt, mode: "choice" }, { ...prompt, prompt: prompt.prompt + "a" },
  ]) await send(invalid, 400);
  for (const report of Object.values(reports)) await send({ ...report, id: crypto.randomUUID() }, 201);
  for (const term of ["B&B", "a.m.", "Wi-Fi", "Ph.D.", "U.S."]) {
    await send({ ...missing, id: crypto.randomUUID(), term }, 201);
  }
  await send({ ...entry, entryID: "lx:word:a", note }, 201);
  await send(prompt, 201);
});

test("retry keeps original options and status, counts distinct reports, expires both databases at 90 days", async t => {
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
  const pending = { ...question, id: crypto.randomUUID(), note: "check" };
  await send(pending, 201);
  assert.deepEqual((await db.prepare("SELECT total FROM report_counts").all()).results, [{ total: 2 }]);
  assert.equal(await db.prepare("SELECT count(*) AS n FROM reports").first("n"), 2);
  const saved = await db.prepare("SELECT payload FROM reports WHERE status='resolved'").first("payload");
  assert.deepEqual(JSON.parse(saved).optionIDs, question.optionIDs);
  for (const [target, report] of [[db, pending], [betaDB, recent]]) {
    await target.prepare("UPDATE reports SET received_at=unixepoch()-89*86400 WHERE id=?").bind(report.id).run();
  }
  await (await mf.getWorker()).scheduled();
  const remaining = async target => (await target.prepare("SELECT id, status FROM reports").all()).results;
  assert.deepEqual({ DB: await remaining(db), BETA_DB: await remaining(betaDB) }, {
    DB: [{ id: pending.id, status: "pending" }],
    BETA_DB: [{ id: recent.id, status: "pending" }],
  });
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
