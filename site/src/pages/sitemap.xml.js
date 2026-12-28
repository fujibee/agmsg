import { languages, defaultLang, localizedPath } from "../i18n/utils.js";

const site = "https://agmsg.cc";
const langs = Object.keys(languages);

function alternates(path) {
  const links = langs
    .map(
      (lang) =>
        `    <xhtml:link rel="alternate" hreflang="${lang}" href="${site}${localizedPath(lang, path)}" />`,
    )
    .join("\n");
  const xDefault = `    <xhtml:link rel="alternate" hreflang="x-default" href="${site}${localizedPath(defaultLang, path)}" />`;
  return `${links}\n${xDefault}`;
}

function urlEntry(path) {
  return langs
    .map(
      (lang) => `  <url>
    <loc>${site}${localizedPath(lang, path)}</loc>
${alternates(path)}
  </url>`,
    )
    .join("\n");
}

export function GET() {
  const body = `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9" xmlns:xhtml="http://www.w3.org/1999/xhtml">
${urlEntry("/")}
</urlset>
`;
  return new Response(body, {
    headers: { "Content-Type": "application/xml" },
  });
}
