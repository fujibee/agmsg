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
    .replace(/`[^`\n]*`/g, blank);
  const m = /<\/?[A-Za-z][A-Za-z0-9-]*(?=[\s\/>])|<!|<\?|javascript:/i.exec(prose);
  if (m) {
    const line = prose.slice(0, m.index).split("\n").length;
    throw new Error(
      `${entry.filePath}:${line}: raw HTML or a javascript: link ("${m[0]}") is not allowed in a guide; write it as text or put it in a code block`,
    );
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
  for (const entry of entries) rejectRawHtml(entry);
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
