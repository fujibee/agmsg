import { languages, defaultLang, localizedPath } from "../i18n/utils.js";
import { getGuides, guideLangs, guidesIn, langsWith, alternatesFor, indexPath, articlePath } from "../lib/guides.js";

const langs = Object.keys(languages);

function alternates(site, path) {
  const links = langs
    .map(
      (lang) =>
        `    <xhtml:link rel="alternate" hreflang="${lang}" href="${site}${localizedPath(lang, path)}" />`,
    )
    .join("\n");
  const xDefault = `    <xhtml:link rel="alternate" hreflang="x-default" href="${site}${localizedPath(defaultLang, path)}" />`;
  return `${links}\n${xDefault}`;
}

function urlEntry(site, path) {
  return langs
    .map(
      (lang) => `  <url>
    <loc>${site}${localizedPath(lang, path)}</loc>
${alternates(site, path)}
  </url>`,
    )
    .join("\n");
}

// Guide entries come from the content only. A page lists hreflang alternates
// for the languages that really have it, plus x-default when English exists;
// a page that exists in one language alone has none. With no articles this is
// empty and the sitemap is the landing-page entries exactly as before.
function guideEntries(site, guides) {
  const day = (d) => d.toISOString().slice(0, 10);
  const entry = (path, lastmod, links) => {
    const alt = links
      .map((l) => `    <xhtml:link rel="alternate" hreflang="${l.hreflang}" href="${site}${l.path}" />`)
      .join("\n");
    return `  <url>
    <loc>${site}${path}</loc>
    <lastmod>${day(lastmod)}</lastmod>${alt ? `\n${alt}` : ""}
  </url>`;
  };
  const out = [];
  const listLangs = langsWith(guides);
  for (const lang of guideLangs) {
    const own = guidesIn(guides, lang);
    if (own.length === 0) continue;
    const newest = own.reduce((m, g) => (g.data.updated > m ? g.data.updated : m), own[0].data.updated);
    out.push(entry(indexPath(lang), newest, alternatesFor(listLangs, indexPath)));
    for (const g of own) {
      out.push(
        entry(
          articlePath(lang, g.slug),
          g.data.updated,
          alternatesFor(langsWith(guides, g.slug), (l) => articlePath(l, g.slug)),
        ),
      );
    }
  }
  return out.join("\n");
}

export async function GET({ site }) {
  // astro.config.mjs's `site` carries the trailing slash; strip it so
  // localizedPath's own leading "/" is the only one in each URL.
  const origin = site.origin;
  const guides = guideEntries(origin, await getGuides());
  const body = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
${urlEntry(origin, "/")}${guides ? `\n${guides}` : ""}
</urlset>
`;
  return new Response(body, {
    headers: { "Content-Type": "application/xml" },
  });
}
