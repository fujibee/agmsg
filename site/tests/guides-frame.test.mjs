// Builds the site twice and checks the guides frame in both states:
//   - no articles: nothing about guides is built, linked or listed;
//   - the sample articles in tests/guides-fixtures: the pages render and the
//     sitemap carries the right hreflang alternates.
// Run with: npm test
import { test } from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import vm from "node:vm";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const siteDir = fileURLToPath(new URL("..", import.meta.url));
const astroBin = path.join(siteDir, "node_modules", "astro", "bin", "astro.mjs");

// Astro keeps the content it read in a cache file between builds, and a cache
// from another content directory can make a build see nothing; every build here
// starts without it.
const contentCache = path.join(siteDir, "node_modules", ".astro", "data-store.json");

function build(contentDir, label, extraEnv = {}) {
  fs.rmSync(contentCache, { force: true });
  const out = fs.mkdtempSync(path.join(os.tmpdir(), `guides-frame-${label}-`));
  execFileSync(process.execPath, [astroBin, "build", "--outDir", out], {
    cwd: siteDir,
    env: { ...process.env, GUIDES_CONTENT_DIR: contentDir, ...extraEnv },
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

// Share images live under public/guides/<slug>/ and Astro copies public/ as it is,
// so a /guides folder can exist in the output with no article at all. What must
// not exist without an article is a page: no HTML under /guides or /ja/guides.
const guidePages = (dir) =>
  htmlFiles(dir).filter((f) => {
    const rel = path.relative(dir, f).split(path.sep);
    return rel[0] === "guides" || (rel[0] === "ja" && rel[1] === "guides");
  });

test("no articles: nothing about guides is built, linked or listed", () => {
  // A share image already in public/ must not make the no-article build differ,
  // so this build runs with one placed there (removed again afterwards).
  const probeDir = path.join(siteDir, "public", "guides", "zz-test-probe");
  fs.mkdirSync(probeDir, { recursive: true });
  fs.writeFileSync(path.join(probeDir, "og-en.png"), Buffer.alloc(24));
  try {
    empty = build(emptyDir, "empty");
  } finally {
    fs.rmSync(path.join(siteDir, "public", "guides", "zz-test-probe"), { recursive: true, force: true });
    try { fs.rmdirSync(path.join(siteDir, "public", "guides")); } catch { /* other images are there */ }
  }
  assert.deepEqual(guidePages(empty), [], "no guide page");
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

test("JSON-LD cannot end its own script block", () => {
  const html = fs.readFileSync(path.join(sample, "ja", "guides", "ja-only-sample", "index.html"), "utf8");
  const block = html.match(/<script type="application\/ld\+json">([\s\S]*?)<\/script>/)[1];
  assert.ok(!block.includes("<"), "no raw < inside the JSON-LD");
  assert.equal(JSON.parse(block).description, "英語版がない記事の扱いを確認するサンプルです。</script><b>");
});

test("the copy button sits in a bar of its own and copies the code and nothing else, in EN and JA", async () => {
  for (const [page, label] of [["guides/sample-guide", "Copy"], ["ja/guides/sample-guide", "コピー"]]) {
    const html = fs.readFileSync(path.join(sample, page, "index.html"), "utf8");
    const source = [...html.matchAll(/<script>([\s\S]*?)<\/script>/g)].map((m) => m[1]).find((s) => s.includes("code-copy"));
    assert.ok(source, `${page}: the inline script is on the page`);
    const copies = [];
    const made = [];
    const el = (tag) => {
      const e = {
        tag, children: [], className: "", textContent: "", handlers: {},
        setAttribute() {}, classList: { toggle() {} },
        addEventListener(type, fn) { this.handlers[type] = fn; },
        appendChild(child) { this.children.push(child); return child; },
        insertBefore(child) { this.children.push(child); return child; },
      };
      made.push(e);
      return e;
    };
    const pre = el("pre");
    pre.parentNode = el("div");
    pre.querySelector = (sel) => (sel === "code" ? { textContent: "npx agmsg\nagmsg team\n" } : null);
    vm.runInNewContext(source, {
      document: {
        querySelectorAll: (sel) => (sel === ".guide-prose pre" ? [pre] : []),
        createElement: el,
      },
      navigator: { clipboard: { writeText: async (t) => { copies.push(t); } } },
      window: { addEventListener() {} },
      setTimeout: () => {},
    });
    const button = made.find((e) => e.className === "code-copy");
    const bar = made.find((e) => e.className === "code-bar");
    const block = made.find((e) => e.className === "code-block");
    assert.ok(button && bar && block, `${page}: a block, a bar and a button are made`);
    assert.ok(bar.children.includes(button) && block.children.includes(bar) && block.children.includes(pre), `${page}: the button is in the bar above the code, not in the pre`);
    assert.ok(!pre.children.includes(button) && !pre.children.includes(bar), `${page}: nothing is put inside the pre`);
    assert.equal(button.textContent, label, `${page}: the button label`);
    await button.handlers.click();
    await button.handlers.click(); // the label is "Copied" now: it still must not be copied
    assert.deepEqual(copies, ["npx agmsg\nagmsg team", "npx agmsg\nagmsg team"], page);
  }
});

test("the page frame: Guides link, breadcrumb, language switch, On this page, list lead", () => {
  const read = (p) => fs.readFileSync(path.join(sample, p, "index.html"), "utf8");
  const links = (html) => (html.match(/<a [^>]*href="\/(?:ja\/)?guides\/"[^>]*>(?:Guides|ガイド)<\/a>/g) ?? []).length;
  // header and footer of the landing page, only in a language that has an article
  assert.equal(links(read("")), 2, "EN home: one link in the header, one in the footer");
  assert.match(read(""), /href="\/guides\/">Guides<\/a>/);
  assert.equal(links(read("ja")), 2, "JA home: header and footer");
  assert.match(read("ja"), /href="\/ja\/guides\/">ガイド<\/a>/);
  assert.equal(links(read("de")), 0, "a language with no article gets no link");
  assert.equal(links(read("guides")), 2, "the guide pages carry it too");
  // article: breadcrumb to the list, and the other language when it exists
  const pair = read("guides/sample-guide");
  assert.match(pair, /<nav class="guide-crumbs" aria-label="Breadcrumb"><a href="\/guides\/">Guides<\/a>/);
  assert.match(pair, /<a class="guide-lang-link" href="\/ja\/guides\/sample-guide\/"[^>]*>日本語<\/a>/);
  assert.match(read("ja/guides/sample-guide"), /<a class="guide-lang-link" href="\/guides\/sample-guide\/"[^>]*>English<\/a>/);
  assert.ok(!read("ja/guides/ja-only-sample").includes('class="guide-lang-link"'), "no language switch for a one-language article");
  // On this page: four or more h2s only (the EN sample has four, the JA one two)
  assert.match(pair, /<nav class="guide-toc" aria-label="On this page">/);
  assert.equal((pair.match(/<li><a href="#[^"]+">/g) ?? []).length, 4);
  assert.ok(!read("ja/guides/sample-guide").includes('class="guide-toc"'), "two sections: no list");
  // the list says what is here
  assert.match(read("guides"), /<p class="guide-lead">Guides for using agmsg/);
});

test("a guide with raw HTML fails the build and names the line; code and autolinks are fine", () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "guides-frame-html-"));
  fs.mkdirSync(path.join(dir, "en"));
  const front = '---\ntitle: "t"\ndescription: "d"\npublished: 2026-01-01\nupdated: 2026-01-01\nauthor: "a"\n---\n\n';
  const write = (body) => fs.writeFileSync(path.join(dir, "en", "x.md"), front + body);
  try {
    for (const bad of [
      "<script>alert(1)</script>",
      '<iframe src="https://example.com"></iframe>',
      "a <b>bold</b> word",
      "<br/>",
      '<img src=x onerror="alert(1)">',
      "<!-- hidden -->",
      "[go](javascript:alert(1))",
      // one backtick, a styled span, two backticks: not a code span (the runs differ), so the span is live
      '`<span style="position:fixed;inset:0;z-index:99999">overlay</span>``',
      // passes a text check, renders as live markup:
      "\\`<script>alert(1)</script>\\`",
      '\\`<img src=x onerror="alert(1)">\\`',
      "[x](javascript&#58;alert(1))",
      "[x](jav&#x61;script:alert(1))",
      "[x](data:text/html;base64,PHNjcmlwdD4=)",
      "![x](javascript:alert(1))",
      "[x][a]\n\n[a]: javascript&#58;alert(1)",
    ]) {
      write(`text\n\n${bad}\n`);
      assert.throws(() => build(dir, "bad"), /x\.md:(11|13): /, bad);
    }
    write("text\n\n```html\n<script>alert(1)</script>\n```\n\nand `<iframe>` inline, a placeholder like `<team>`, 1 < 2, <https://example.com>, [rel](../other/), [mail](mailto:a@b.co)\n");
    const out = build(dir, "ok");
    assert.ok(fs.existsSync(path.join(out, "guides", "x", "index.html")), "the article was really built");
    fs.rmSync(out, { recursive: true, force: true });
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test("a guide file in the wrong place fails the build and is named", () => {
  const front = '---\ntitle: "t"\ndescription: "d"\npublished: 2026-01-01\nupdated: 2026-01-01\nauthor: "a"\n---\n\nbody\n';
  for (const rel of ["jp/x.md", "en/sub/x.md", "en/x.mdx", "en/Bad_Name.md", "x.md"]) {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "guides-frame-layout-"));
    try {
      fs.mkdirSync(path.join(dir, path.dirname(rel)), { recursive: true });
      fs.writeFileSync(path.join(dir, rel), front);
      // Even with no valid article next to it: a typo must not just give no page.
      assert.throws(() => build(dir, "layout"), new RegExp(`${rel.replace(/[.]/g, "\\.")}: a guide file must be en/<slug>\\.md or ja/<slug>\\.md`), rel);
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  }
});

test("the landing entries of the sitemap do not change when articles exist", () => {
  const strip = (file) => fs.readFileSync(path.join(file, "sitemap.xml"), "utf8").replace(/<\/urlset>\n$/, "");
  assert.ok(strip(sample).startsWith(strip(empty)), "sample sitemap starts with the no-article sitemap");
});

test("a share image of the article's own is used when it exists, and a wrong size fails the build", () => {
  // Only the PNG header is read, so a header-only file stands in for an image.
  const png = (w, h) => {
    const b = Buffer.alloc(24);
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]).copy(b, 0);
    b.writeUInt32BE(13, 8);
    b.write("IHDR", 12, "latin1");
    b.writeUInt32BE(w, 16);
    b.writeUInt32BE(h, 20);
    return b;
  };
  const pub = fs.mkdtempSync(path.join(os.tmpdir(), "guides-frame-public-"));
  const fixtures = path.join(siteDir, "tests", "guides-fixtures");
  const out = [];
  try {
    fs.mkdirSync(path.join(pub, "guides", "sample-guide"), { recursive: true });
    const file = path.join(pub, "guides", "sample-guide", "og-en.png");
    fs.writeFileSync(file, png(1200, 630));
    const dir = build(fixtures, "share", { GUIDES_PUBLIC_DIR: pub });
    out.push(dir);
    const read = (p) => fs.readFileSync(path.join(dir, p, "index.html"), "utf8");
    const en = read("guides/sample-guide");
    assert.match(en, /<meta property="og:image" content="https:\/\/agmsg\.cc\/guides\/sample-guide\/og-en\.png">/);
    assert.match(en, /<meta name="twitter:image" content="https:\/\/agmsg\.cc\/guides\/sample-guide\/og-en\.png">/);
    assert.match(en, /og:image:width" content="1200"/);
    assert.match(en, /og:image:height" content="630"/);
    assert.match(en, /og:image:alt" content="[^"]+"/);
    assert.ok(en.includes('"image":"https://agmsg.cc/guides/sample-guide/og-en.png"'), "JSON-LD uses it too");
    // the Japanese article has no image of its own: the site's card, no alt/size tags
    const ja = read("ja/guides/sample-guide");
    assert.match(ja, /<meta property="og:image" content="https:\/\/agmsg\.cc\/og\.png">/);
    assert.ok(!ja.includes("og:image:alt") && !ja.includes("og:image:width"));
    // wrong size: the build stops and names the file
    fs.writeFileSync(file, png(1200, 600));
    let message = "";
    try {
      build(fixtures, "share-bad", { GUIDES_PUBLIC_DIR: pub });
    } catch (e) {
      message = String(e.stderr ?? "") + String(e.stdout ?? "");
    }
    assert.match(message, /og-en\.png: a share image must be a PNG of 1200 x 630, this one is 1200 x 600/);
    // not a PNG at all, though the size fields and bytes 1..3 look right
    for (const [name, bytes] of [
      ["zeros with PNG letters and 1200 x 630 in place", (() => { const b = Buffer.alloc(24); b.write("PNG", 1, "latin1"); b.writeUInt32BE(1200, 16); b.writeUInt32BE(630, 20); return b; })()],
      ["a bad signature", (() => { const b = png(1200, 630); b[0] = 0; return b; })()],
      ["a wrong chunk type", (() => { const b = png(1200, 630); b.write("IDAT", 12, "latin1"); return b; })()],
      ["a wrong chunk length", (() => { const b = png(1200, 630); b.writeUInt32BE(12, 8); return b; })()],
      ["a file shorter than the header", png(1200, 630).subarray(0, 20)],
    ]) {
      fs.writeFileSync(file, bytes);
      let m = "";
      try {
        build(fixtures, "share-bad", { GUIDES_PUBLIC_DIR: pub });
      } catch (e) {
        m = String(e.stderr ?? "") + String(e.stdout ?? "");
      }
      assert.match(m, /og-en\.png: a share image must be a PNG of 1200 x 630, this one is not a PNG/, name);
    }
  } finally {
    fs.rmSync(pub, { recursive: true, force: true });
    for (const d of out) fs.rmSync(d, { recursive: true, force: true });
  }
});

test.after(() => {
  for (const dir of [empty, sample, emptyDir]) if (dir) fs.rmSync(dir, { recursive: true, force: true });
});
