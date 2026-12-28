import fs from "node:fs";
import path from "node:path";
import { getCollection } from "astro:content";
import { guidesDir } from "./guides-dir.js";
import { localizedPath } from "../i18n/utils.js";

// Languages a guide can be written in. The collection loader accepts only
// these two directories, so anything else is never built.
export const guideLangs = ["en", "ja"];

const slugPattern = /^[a-z0-9-]+$/;

// A file anywhere else than <en|ja>/<slug>.md would be skipped without a word
// (a typo like jp/x.md, a sub directory, .mdx), so the build stops on it and
// names it. Files that start with a dot (.gitkeep, .DS_Store) are ignored.
function checkLayout() {
  const dir = guidesDir(__PROJECT_ROOT__);
  if (!fs.existsSync(dir)) return;
  for (const item of fs.readdirSync(dir, { recursive: true, withFileTypes: true })) {
    if (!item.isFile() || item.name.startsWith(".")) continue;
    const rel = path.relative(dir, path.join(item.parentPath, item.name)).split(path.sep).join("/");
    if (!/^(en|ja)\/[a-z0-9-]+\.md$/.test(rel)) {
      throw new Error(
        `${path.relative(__PROJECT_ROOT__, path.join(dir, rel))}: a guide file must be en/<slug>.md or ja/<slug>.md (slug: a-z, 0-9 and hyphens; plain .md, no sub directory)`,
      );
    }
  }
}

// Articles are merged on a read of the text, with no code review, so what the
// reader of the text cannot see must not get in: a guide body may carry no raw
// HTML at all (any tag, comment or processing instruction) and no javascript:
// link. Markdown autolinks like <https://example.com> are not HTML. Code
// samples (fenced blocks and inline code) are not looked at, so an article can
// still show markup; anywhere else, write it as text.
function rejectRawHtml(entry) {
  const raw = fs.readFileSync(path.resolve(__PROJECT_ROOT__, entry.filePath), "utf8");
  const blank = (m) => m.replace(/[^\n]/g, " "); // keeps every line where it is
  const prose = raw
    .replace(/^---\n[\s\S]*?\n---[ \t]*(\n|$)/, blank)
    .replace(/^(`{3,}|~{3,})[^\n]*\n[\s\S]*?^\1[ \t]*$/gm, blank)
    .replace(/(?<!\\)`[^`\n]*(?<!\\)`/g, blank); // an escaped backtick does not open a code span
  const m = /<\/?[A-Za-z][A-Za-z0-9-]*(?=[\s\/>])|<!|<\?|javascript:/i.exec(prose);
  if (m) {
    const line = prose.slice(0, m.index).split("\n").length;
    throw new Error(
      `${entry.filePath}:${line}: raw HTML or a javascript: link ("${m[0]}") is not allowed in a guide; write it as text or put it in a code block`,
    );
  }
}

// The source check above reads text, and text can be written so that it passes
// and still renders as live markup (escaped backticks around a tag, a link
// scheme spelled with entities). So the page the parser produced is checked
// too: only the elements Markdown itself produces, no on...= or style outside
// the highlighted code, and links and images only to http, https, mailto or a
// relative address. (A remark plugin would see the tree, but in Astro 7 it
// needs an extra package; the rendered HTML is the parser's own output.)
const markdownTags = new Set(
  "a blockquote br code del em h1 h2 h3 h4 h5 h6 hr img input li ol p pre section span strong sup table tbody td th thead tr ul".split(" "),
);
const urlAttrs = new Set(["href", "src", "action", "formaction", "xlink:href", "poster", "srcset", "data", "cite", "background"]);
const entities = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", colon: ":", tab: "\t", newline: "\n", lpar: "(", rpar: ")" };

function decodeEntities(value) {
  return value.replace(/&(?:#x([0-9a-f]+)|#(\d+)|([a-z]+));?/gi, (whole, hex, dec, name) => {
    if (hex || dec) {
      const code = hex ? parseInt(hex, 16) : parseInt(dec, 10);
      return code <= 0x10ffff ? String.fromCodePoint(code) : "";
    }
    return entities[name.toLowerCase()] ?? whole;
  });
}

function safeUrl(value) {
  // Browsers ignore tabs, line breaks and control characters inside a scheme.
  const url = decodeEntities(value).replace(/[\u0000-\u0020\u007f-\u009f]/g, "");
  const scheme = /^([a-z][a-z0-9+.-]*):/i.exec(url);
  return !scheme || ["http", "https", "mailto"].includes(scheme[1].toLowerCase());
}

function rejectLiveMarkup(entry) {
  const html = entry.rendered?.html;
  if (typeof html !== "string") {
    throw new Error(`${entry.filePath}: the rendered page is not available to check, so the guide cannot be published`);
  }
  const raw = fs.readFileSync(path.resolve(__PROJECT_ROOT__, entry.filePath), "utf8").split("\n");
  const fail = (what, hint) => {
    const i = raw.findIndex((l, n) => n > 0 && hint.test(l));
    throw new Error(
      `${entry.filePath}:${i < 0 ? "?" : i + 1}: ${what} would be live on the page; write it as text or put it in a code block`,
    );
  };
  for (const tag of html.matchAll(/<\/?([A-Za-z][A-Za-z0-9-]*)((?:[^>"']|"[^"]*"|'[^']*')*)>/g)) {
    const name = tag[1].toLowerCase();
    if (!markdownTags.has(name)) fail(`the element <${name}>`, new RegExp(`<\\s*/?${name}\\b`, "i"));
    for (const attr of tag[2].matchAll(/([^\s"'<>\/=]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/g)) {
      const key = attr[1].toLowerCase();
      const value = attr[2] ?? attr[3] ?? attr[4] ?? "";
      if (key.startsWith("on")) fail(`the attribute ${key}`, new RegExp(`\\b${key}\\s*=`, "i"));
      if (key === "style" && name !== "pre" && name !== "span") fail(`a style attribute on <${name}>`, /style\s*=/i);
      if (urlAttrs.has(key) && !safeUrl(value)) {
        fail(`a link to "${decodeEntities(value).slice(0, 40)}"`, /javascript|vbscript|data:|&#|&[a-z]+;|\]\(|^\s*\[[^\]]+\]:/i);
      }
    }
  }
}

// All guides as { lang, slug, data, entry }, sorted newest-updated first and
// then by slug so the order never depends on file system order.
export async function getGuides() {
  checkLayout();
  // Astro keeps collection entries in a cache between builds and does not drop
  // them when the last article is deleted or the content directory changes, so
  // only entries whose file is still in the guides directory count.
  // __PROJECT_ROOT__ is defined in astro.config.mjs (the site/ directory).
  const base = guidesDir(__PROJECT_ROOT__) + path.sep;
  const entries = (await getCollection("guides")).filter(
    (entry) =>
      entry.filePath &&
      path.resolve(__PROJECT_ROOT__, entry.filePath).startsWith(base) &&
      fs.existsSync(path.resolve(__PROJECT_ROOT__, entry.filePath)),
  );
  for (const entry of entries) {
    rejectRawHtml(entry);
    rejectLiveMarkup(entry);
  }
  const guides = entries.map((entry) => {
    const [lang, slug] = entry.id.split("/");
    if (!guideLangs.includes(lang) || !slugPattern.test(slug)) {
      throw new Error(
        `guides: "${entry.id}" must be <en|ja>/<slug>.md with a slug of a-z, 0-9 and hyphens`,
      );
    }
    return { lang, slug, data: entry.data, entry };
  });
  return guides.sort(
    (a, b) =>
      b.data.updated - a.data.updated || (a.slug < b.slug ? -1 : a.slug > b.slug ? 1 : 0),
  );
}

export const guidesIn = (guides, lang) => guides.filter((g) => g.lang === lang);

// The languages that have this slug (for an article) or any article (no slug).
export function langsWith(guides, slug) {
  return guideLangs.filter((lang) =>
    guides.some((g) => g.lang === lang && (slug === undefined || g.slug === slug)),
  );
}

export const indexPath = (lang) => localizedPath(lang, "/guides/");
export const articlePath = (lang, slug) => localizedPath(lang, `/guides/${slug}/`);

// hreflang alternates for one page, derived from what exists: only the
// languages that have it, plus x-default when English exists. A single
// language gets no alternates at all.
export function alternatesFor(langs, pathFor) {
  if (langs.length < 2) return [];
  const links = langs.map((lang) => ({ hreflang: lang, path: pathFor(lang) }));
  if (langs.includes("en")) links.push({ hreflang: "x-default", path: pathFor("en") });
  return links;
}
