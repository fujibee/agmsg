import fs from "node:fs";
import path from "node:path";
import { getCollection } from "astro:content";
import { markdownToMdast } from "satteri";
import { guidesDir, hasGuideFiles, publicDir } from "./guides-dir.js";
import { guideStrings } from "../i18n/guides.js";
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
// reader of the text cannot see must not get in. The Markdown is parsed with
// the parser Astro renders it with (same features), and the tree is checked:
// no raw HTML node at all (any tag, comment or processing instruction), and no
// link, image or definition whose address, as the parser decoded it, has a
// scheme other than http, https or mailto (a relative address is fine). The
// parser is what tells code from raw HTML, so code blocks, inline code and
// Markdown autolinks stay allowed. Nothing else about the text is checked.
function rejectUnsafeMarkdown(entry) {
  const raw = fs.readFileSync(path.resolve(__PROJECT_ROOT__, entry.filePath), "utf8");
  const tree = markdownToMdast(raw, { features: { gfm: true, frontmatter: true }, position: true });
  const fail = (node, what) => {
    throw new Error(
      `${entry.filePath}:${node.position?.start.line ?? "?"}: ${what} is not allowed in a guide; write it as text or put it in a code block`,
    );
  };
  const walk = (node) => {
    if (node.type === "html") fail(node, `raw HTML (${String(node.value).trim().slice(0, 40)})`);
    if (["link", "image", "definition"].includes(node.type) && !safeUrl(node.url)) {
      fail(node, `a ${node.type} to "${String(node.url).slice(0, 40)}"`);
    }
    for (const child of node.children ?? []) walk(child);
  };
  walk(tree);
}

function safeUrl(url) {
  // Browsers ignore tabs, line breaks and control characters inside a scheme.
  const bare = String(url ?? "").replace(/[\u0000-\u0020\u007f-\u009f]/g, "");
  const scheme = /^([a-z][a-z0-9+.-]*):/i.exec(bare);
  return !scheme || ["http", "https", "mailto"].includes(scheme[1].toLowerCase());
}

// All guides as { lang, slug, data, entry }, sorted newest-updated first and
// then by slug so the order never depends on file system order.
export async function getGuides() {
  checkLayout();
  // Nothing to read (and no empty-collection warning) when there are no files.
  if (!hasGuideFiles(guidesDir(__PROJECT_ROOT__))) return [];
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
  for (const entry of entries) rejectUnsafeMarkdown(entry);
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

// The "Guides" link of the header and footer: only for a language that has at
// least one article, so with no article nothing is linked.
export async function guidesLinkFor(lang) {
  const guides = await getGuides();
  return guidesIn(guides, lang).length > 0
    ? { href: indexPath(lang), label: guideStrings[lang].listTitle }
    : null;
}

// The share image of one article: public/guides/<slug>/og-<lang>.png when it
// exists (1200 x 630, checked here because a card of another size is cropped
// without a word on the networks); otherwise null and the site's own card stays.
export const SHARE_IMAGE_SIZE = { width: 1200, height: 630 };
export function shareImageFor(lang, slug) {
  const file = path.join(publicDir(__PROJECT_ROOT__), "guides", slug, `og-${lang}.png`);
  if (!fs.existsSync(file)) return null;
  const head = Buffer.alloc(24);
  const fd = fs.openSync(file, "r");
  let got = 0;
  try {
    got = fs.readSync(fd, head, 0, 24, 0);
  } finally {
    fs.closeSync(fd);
  }
  // A PNG starts with an 8-byte signature, then the IHDR chunk (length 13,
  // type "IHDR") whose first two fields are the width and the height.
  const isPng =
    got === 24 &&
    head.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])) &&
    head.readUInt32BE(8) === 13 &&
    head.subarray(12, 16).toString("latin1") === "IHDR";
  const width = isPng ? head.readUInt32BE(16) : 0;
  const height = isPng ? head.readUInt32BE(20) : 0;
  if (width !== SHARE_IMAGE_SIZE.width || height !== SHARE_IMAGE_SIZE.height) {
    throw new Error(
      `${file}: a share image must be a PNG of ${SHARE_IMAGE_SIZE.width} x ${SHARE_IMAGE_SIZE.height}, this one is ${isPng ? `${width} x ${height}` : "not a PNG"}`,
    );
  }
  return { path: `/guides/${slug}/og-${lang}.png`, ...SHARE_IMAGE_SIZE };
}
