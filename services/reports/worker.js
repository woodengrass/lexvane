const limit = 8192;
const graphemes = new Intl.Segmenter("zh-TW", { granularity: "grapheme" });
const entryIssues = ["詞義或詞性", "例句或翻譯", "拼字或詞形", "其他"];
const questionIssues = ["題意不清", "選項或正解", "其他"];
const identifier = s => typeof s === "string" && /^[A-Za-z0-9._:+-]+$/.test(s);
const text = (s, max) => typeof s === "string" && s.isWellFormed() && [...graphemes.segment(s)].length <= max;
const error = status => new Response(null, { status });

function valid(r) {
  if (!r || typeof r.id !== "string" || !/^[\da-f]{8}-[\da-f]{4}-4[\da-f]{3}-[89ab][\da-f]{3}-[\da-f]{12}$/i.test(r.id)
      || !identifier(r.version) || ("note" in r && !text(r.note, 300))) return false;
  const { kind, issue, term, entryID, mode, direction, optionIDs, prompt } = r;
  const only = (...fields) => Object.keys(r).every(k => ["id", "version", "kind", "issue", "note", ...fields].includes(k));
  switch (kind) {
    case "missing":
      return only("term") && ["未收錄", "找不到詞形", "其他"].includes(issue)
        && typeof term === "string" && term.length <= 60 && /^[a-z]+(?:[-' ][a-z]+)*$/i.test(term)
        && term.split(" ").length <= 4;
    case "entry":
      return only("entryID") && identifier(entryID) && entryIssues.includes(issue);
    case "question":
    case "prompt":
      if (!["englishToChinese", "chineseToEnglish"].includes(direction)) return false;
      if (mode === "card") {
        if (kind !== "prompt" || !entryIssues.includes(issue)) return false;
      } else if (!["choice", "delayed"].includes(mode) || !questionIssues.includes(issue)) return false;
      if (kind === "prompt") return only("prompt", "mode", "direction") && text(prompt, 512) && !!prompt.trim();
      return only("entryID", "mode", "direction", "optionIDs") && Array.isArray(optionIDs)
        && optionIDs.length >= 2 && optionIDs.length <= 8 && optionIDs.every(identifier)
        && new Set(optionIDs).size === optionIDs.length && optionIDs.includes(entryID);
    default:
      return false;
  }
}

async function read(request) {
  if (Number(request.headers.get("content-length")) > limit) return error(413);
  const bytes = new Uint8Array(limit);
  let size = 0;
  try {
    for await (const chunk of request.body) {
      if (size + chunk.length > limit) return error(413);
      bytes.set(chunk, size);
      size += chunk.length;
    }
    return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(bytes.subarray(0, size)));
  } catch {
    return error(400);
  }
}

export default {
  async fetch(request, env) {
    const { pathname } = new URL(request.url);
    const beta = pathname === "/beta/v1/reports";
    if ((!beta && pathname !== "/v1/reports") || request.url.includes("?")) return error(404);
    if (request.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "POST" } });
    if (!/^application\/json(?:\s*;\s*charset=(?:utf-8|"utf-8"))?$/i.test(request.headers.get("content-type"))) return error(415);
    try {
      const ip = request.headers.get("CF-Connecting-IP") || "unknown";
      const key = beta ? `beta/${ip}` : ip;
      if (!(await env.RATE_LIMITER.limit({ key })).success) return error(429);
      const report = await read(request);
      if (report instanceof Response) return report;
      if (!valid(report)) return error(400);
      const { id, ...fields } = report;
      const payload = JSON.stringify(fields, Object.keys(fields).sort());
      const DB = beta ? env.BETA_DB : env.DB;
      const [insert, check] = await DB.batch([
        DB.prepare("INSERT INTO reports(id,payload) VALUES(?,?) ON CONFLICT(id) DO NOTHING").bind(id, payload),
        DB.prepare("SELECT payload = ? AS same FROM reports WHERE id = ?").bind(payload, id),
      ]);
      if (!insert.success || !check.success || !check.results.length) return error(503);
      if (!check.results[0].same) return error(409);
      return Response.json({ id }, { status: insert.meta.changes ? 201 : 200 });
    } catch {
      return error(503);
    }
  },

  scheduled(_, { DB, BETA_DB }, ctx) {
    const expire = async db => db.prepare("DELETE FROM reports WHERE received_at <= unixepoch('now','-90 days')").run();
    ctx.waitUntil(expire(DB));
    ctx.waitUntil(expire(BETA_DB));
  },
};
