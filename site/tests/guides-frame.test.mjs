// Builds the site twice and checks the guides frame in both states:
//   - no articles: nothing about guides is built, linked or listed;
//   - the sample articles in tests/guides-fixtures: the pages render and the
//     sitemap carries the right hreflang alternates.
// Run with: npm test
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const siteDir = fileURLToPath(new URL("..", import.meta.url));
const astroBin = path.join(siteDir, "node_modules", "astro", "bin", "astro.mjs");

function build(contentDir, label) {
  const out = fs.mkdtempSync(path.join(os.tmpdir(), `guides-frame-${label}-`));
  execFileSync(process.execPath, [astroBin, "build", "--outDir", out], {
    cwd: siteDir,
    env: { ...process.env, GUIDES_CONTENT_DIR: contentDir },
    stdio: "pipe",
  });
  return out;
}

function htmlFiles(dir) {
  return fs.readdirSync(dir, { recursive: true }).filter((f) => f.endsWith(".html")).map((f) => path.join(dir, f));
}

// <url> blocks of a sitemap: { loc, lastmod, alternates: [[hreflang, href], ...] }
function urls(xml) {
  return [...xml.matchAll(/<url>([\s\S]*?)<\/url>/g)].map(([, body]) => ({
    loc: body.match(/<loc>(.*?)<\/loc>/)[1],
    lastmod: body.match(/<lastmod>(.*?)<\/lastmod>/)?.[1] ?? null,
    alternates: [...body.matchAll(/hreflang="(.*?)" href="(.*?)"/g)].map((m) => [m[1], m[2]]),
  }));
}

const headAlternates = (html) =>
  [...html.matchAll(/<link rel="alternate" hreflang="(.*?)" href="(.*?)"/g)].map((m) => [m[1], m[2]]);

let empty;
let sample;
const emptyDir = fs.mkdtempSync(path.join(os.tmpdir(), "guides-frame-content-"));

test("no articles: nothing about guides is built, linked or listed", () => {
  empty = build(emptyDir, "empty");
  assert.ok(!fs.existsSync(path.join(empty, "guides")), "no /guides");
  assert.ok(!fs.existsSync(path.join(empty, "ja", "guides")), "no /ja/guides");
  for (const file of htmlFiles(empty)) {
    assert.ok(!fs.readFileSync(file, "utf8").includes("/guides"), `${file} links to guides`);
  }
  const sitemap = fs.readFileSync(path.join(empty, "sitemap.xml"), "utf8");
  assert.ok(!sitemap.includes("guides"), "sitemap has no guide entry");
  assert.equal(urls(sitemap).length, 9, "one landing entry per language, as before");
});

test("sample articles: pages render, sitemap alternates follow what exists", () => {
  sample = build(path.join(siteDir, "tests", "guides-fixtures"), "sample");
  const read = (p) => fs.readFileSync(path.join(sample, p, "index.html"), "utf8");

  const pair = read("guides/sample-guide");
  assert.match(pair, /<h1[^>]*>Sample guide: two agents, one inbox<\/h1>/);
  assert.match(pair, /<table/);
  assert.match(pair, /class="astro-code/);
  assert.match(pair, /"@type":"Article"/);
  assert.match(pair, /"dateModified":"2026-02-10"/);
  assert.deepEqual(headAlternates(pair), [
    ["en", "https://agmsg.cc/guides/sample-guide/"],
    ["ja", "https://agmsg.cc/ja/guides/sample-guide/"],
    ["x-default", "https://agmsg.cc/guides/sample-guide/"],
  ]);

  const jaOnly = read("ja/guides/ja-only-sample");
  assert.match(jaOnly, /日本語だけのサンプル/);
  assert.deepEqual(headAlternates(jaOnly), [], "a one-language article has no alternates");
  assert.ok(!fs.existsSync(path.join(sample, "guides", "ja-only-sample")), "no English page for it");

  assert.match(read("guides"), /Sample guide: two agents, one inbox/);
  assert.ok(!read("guides").includes("日本語だけのサンプル"), "the English list holds English articles only");
  assert.match(read("ja/guides"), /日本語だけのサンプル/);

  const sitemap = urls(fs.readFileSync(path.join(sample, "sitemap.xml"), "utf8"));
  const byLoc = Object.fromEntries(sitemap.map((u) => [u.loc, u]));
  const both = (slug) => [
    ["en", `https://agmsg.cc/guides/${slug}/`],
    ["ja", `https://agmsg.cc/ja/guides/${slug}/`],
    ["x-default", `https://agmsg.cc/guides/${slug}/`],
  ];
  assert.deepEqual(byLoc["https://agmsg.cc/guides/sample-guide/"].alternates, both("sample-guide"));
  assert.equal(byLoc["https://agmsg.cc/guides/sample-guide/"].lastmod, "2026-02-10");
  assert.equal(byLoc["https://agmsg.cc/ja/guides/sample-guide/"].lastmod, "2026-02-12");
  assert.deepEqual(byLoc["https://agmsg.cc/ja/guides/ja-only-sample/"].alternates, []);
  assert.equal(byLoc["https://agmsg.cc/ja/guides/ja-only-sample/"].lastmod, "2026-03-02");
  assert.deepEqual(byLoc["https://agmsg.cc/guides/"].alternates, [
    ["en", "https://agmsg.cc/guides/"],
    ["ja", "https://agmsg.cc/ja/guides/"],
    ["x-default", "https://agmsg.cc/guides/"],
  ]);
  assert.equal(sitemap.length, 9 + 5, "9 landing entries and 5 guide entries");
});

test("the landing entries of the sitemap do not change when articles exist", () => {
  const strip = (file) => fs.readFileSync(path.join(file, "sitemap.xml"), "utf8").replace(/<\/urlset>\n$/, "");
  assert.ok(strip(sample).startsWith(strip(empty)), "sample sitemap starts with the no-article sitemap");
});

test.after(() => {
  for (const dir of [empty, sample, emptyDir]) if (dir) fs.rmSync(dir, { recursive: true, force: true });
});
