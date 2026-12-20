import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { pathToFileURL } from "node:url";
import { marked } from "marked";

const site = new URL("./", import.meta.url);
const origin = "https://lexvane.app";
const previewDetails = {
  collectorName: "Lexvane（預覽用）",
  contactEmail: "support@example.com",
  effectiveDate: "2026-12-21",
};

function read(path) {
  return readFileSync(new URL(path, site), "utf8");
}

function escapeHTML(text) {
  return text.replaceAll("&", "&amp;").replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

function releaseDetails(preview) {
  const release = JSON.parse(read("release.json"));
  for (const key of Object.keys(previewDetails)) {
    release[key] = typeof release[key] === "string" ? release[key].trim() : "";
  }
  const { collectorName, contactEmail, effectiveDate } = release;
  const date = new Date(effectiveDate);
  const email = /^[a-z0-9._%+-]+@[a-z0-9-]+(?:\.[a-z0-9-]+)+$/i;
  const reservedDomain = /@(?:example\.(?:com|net|org)|[^@]+\.(?:invalid|test|example|localhost))$/i;
  const invalid = [];
  if (!collectorName || collectorName.includes("【")) invalid.push("collectorName");
  if (!email.test(contactEmail) || reservedDomain.test(contactEmail)) invalid.push("contactEmail");
  if (Number.isNaN(+date) || date.toISOString().slice(0, 10) !== effectiveDate) invalid.push("effectiveDate");
  if (invalid.length && !preview) {
    throw new Error(`請先填寫 services/site/release.json：${invalid.join("、")}`);
  }
  for (const key of invalid) release[key] = previewDetails[key];
  return release;
}

function renderPolicy(release) {
  const source = read("../../docs/privacy.md")
    .replaceAll("{{contactEmail}}", () => release.contactEmail);
  return marked.parse(source).replaceAll(/\{\{(\w+)\}\}/g, (_, key) => escapeHTML(release[key]));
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
    ${preview ? '<p class="preview-note">本機預覽 · 可能顯示示範資料</p>' : ""}
    ${body}
  </main>
</body>
</html>`;
}

export function buildSite({ preview = false, directory } = {}) {
  const policy = renderPolicy(releaseDetails(preview));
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
