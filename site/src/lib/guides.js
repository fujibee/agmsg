import fs from "node:fs";
import path from "node:path";
import { getCollection } from "astro:content";
import { guidesDir } from "./guides-dir.js";
import { localizedPath } from "../i18n/utils.js";

// Languages a guide can be written in. The collection loader accepts only
// these two directories, so anything else is never built.
export const guideLangs = ["en", "ja"];

const slugPattern = /^[a-z0-9-]+$/;

// All guides as { lang, slug, data, entry }, sorted newest-updated first and
// then by slug so the order never depends on file system order.
export async function getGuides() {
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
