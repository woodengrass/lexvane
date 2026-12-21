import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { marked } from "marked";

const site = new URL("./", import.meta.url);
const origin = "https://lexvane.app";

function read(path) {
  return readFileSync(new URL(path, site), "utf8");
}

function escapeHTML(text) {
  return text.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

function releaseDetails() {
  const release = JSON.parse(read("release.json"));
  for (const key of ["collectorName", "contactEmail", "effectiveDate"]) {
    release[key] = typeof release[key] === "string" ? release[key].trim() : "";
  }
  const { collectorName, contactEmail, effectiveDate } = release;
  const date = new Date(effectiveDate);
  const email = /^[a-z0-9._%+-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)+$/i;
  const reservedDomain = /@(?:example\.(?:com|net|org)|[^@]+\.(?:invalid|test|example|localhost))$/i;
  const invalid = [];
  if (!collectorName || collectorName === "Lexvane 開發者" || collectorName.includes("【")) invalid.push("collectorName");
  if (!email.test(contactEmail) || reservedDomain.test(contactEmail)) invalid.push("contactEmail");
  if (Number.isNaN(+date) || date.toISOString().slice(0, 10) !== effectiveDate) invalid.push("effectiveDate");
  if (invalid.length) {
    throw new Error(`請先填寫 services/site/release.json：${invalid.join("、")}`);
  }
  return release;
}

function renderPolicy(preview) {
  let html = marked.parse(read("../../docs/privacy.md"))
    .replace("<h2>聯絡與資料權利</h2>", '<h2 id="contact">聯絡與資料權利</h2>');
  if (preview) return html;

  const release = releaseDetails();
  const fields = [
    ["生效日", escapeHTML(release.effectiveDate)],
    ["蒐集者", escapeHTML(release.collectorName)],
    ["隱私與支援信箱", `<a href="mailto:${encodeURIComponent(release.contactEmail).replace("%40", "@")}">${escapeHTML(release.contactEmail)}</a>`],
  ];
  for (const [label, value] of fields) {
    const field = new RegExp(`(<p><strong>${label}：</strong>) [^\\n]+(?=</p>)`);
    if (!field.test(html)) throw new Error(`docs/privacy.md：找不到「${label}」欄位`);
    html = html.replace(field, (_, prefix) => `${prefix} ${value}`);
  }
  return html;
}

function page({ path, title, body, preview }) {
  return `<!doctype html>
<html lang="zh-Hant-TW">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="light dark">
  ${preview ? '<meta name="robots" content="noindex">' : ""}
  <title>${title}</title>
  <link rel="canonical" href="${origin}${path}">
  <link rel="icon" href="/icon.svg" type="image/svg+xml">
  <link rel="stylesheet" href="/site.css">
</head>
<body>
  <a class="skip" href="#main">跳至主要內容</a>
  <header class="site-header">
    <div class="shell masthead">
      <a class="brand" href="/"><img src="/icon.svg" alt="" width="32" height="32"> Lexvane</a>
      <a href="/privacy#contact">聯絡方式</a>
    </div>
  </header>
  <main class="shell" id="main" tabindex="-1">
    ${preview ? '<p class="preview-note">本機預覽</p>' : ""}
    ${body}
  </main>
</body>
</html>`;
}

export function buildSite({ preview = false, directory } = {}) {
  const policy = renderPolicy(preview);
  const files = new Map([
    ["/", page({
      path: "/", title: "Lexvane", preview,
      body: '<article><h1>Lexvane</h1><p><a href="/privacy">隱私權政策</a></p></article>',
    })],
    ["/privacy", page({
      path: "/privacy", title: "隱私權政策 · Lexvane", preview,
      body: `<article>${policy}</article>`,
    })],
    ["/site.css", read("site.css")],
    ["/icon.svg", read("icon.svg")],
  ]);
  for (const path of ["/", "/privacy"]) {
    for (const [, value] of files.get(path).matchAll(/\b(?:href|src)="([^"]*)"/g)) {
      const url = new URL(value, `${origin}${path}`);
      if (url.protocol === "mailto:" || (url.protocol === "https:" && url.origin !== origin)) continue;
      const target = files.get(url.pathname);
      if (!target || (url.hash && !target.includes(`id="${decodeURIComponent(url.hash.slice(1))}"`))) {
        throw new Error(`${path}: 找不到站內連結 ${value}`);
      }
    }
  }
  if (directory) {
    mkdirSync(directory, { recursive: true });
    for (const [path, contents] of files) {
      const filename = { "/": "index.html", "/privacy": "privacy.html" }[path] ?? path.slice(1);
      writeFileSync(join(directory, filename), contents);
    }
  }
  console.log("Lexvane 網站：已產生隱私權政策並檢查站內連結");
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  buildSite({ preview: process.argv.includes("--preview") });
}
