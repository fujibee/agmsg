import { languages, defaultLang, localizedPath } from "../i18n/utils.js";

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

export function GET({ site }) {
  // astro.config.mjs's `site` carries the trailing slash; strip it so
  // localizedPath's own leading "/" is the only one in each URL.
  const origin = site.origin;
  const body = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
${urlEntry(origin, "/")}
</urlset>
`;
  return new Response(body, {
    headers: { "Content-Type": "application/xml" },
  });
}
