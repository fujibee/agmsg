# Guides on agmsg.cc

Articles live in `src/content/guides/`, one Markdown file per article and language:

```
src/content/guides/en/<slug>.md      ->  /guides/<slug>/
src/content/guides/ja/<slug>.md      ->  /ja/guides/<slug>/
site/public/guides/<slug>/<image>    ->  /guides/<slug>/<image>   (png, jpg, webp, gif)
```

- A slug uses lowercase letters, digits and hyphens. Plain `.md` only (no `.mdx`).
  A file anywhere else than `en/<slug>.md` or `ja/<slug>.md` (a typo like `jp/`, a
  sub directory, another extension) fails the build and is named, so a mistake
  never just gives "no page". Files that start with a dot are ignored.
- **No raw HTML.** Articles are merged on a read of the text, so what a reader of
  the text cannot see must not get in. The build parses each article with the
  parser Astro renders it with and fails, naming the file and line, on any raw
  HTML node (a tag, a comment) and on any link, image or reference definition
  whose address does not start with `http:`, `https:` or `mailto:` (a relative
  address is fine). Code blocks, inline code (so `<team>` in backticks is fine) and
  autolinks like `<https://example.com>` are allowed, because the parser says
  what is code. If an article needs something Markdown cannot do, it becomes part
  of the layout instead.
- Front matter, all required:

  ```yaml
  title: "..."
  description: "..."
  published: 2026-01-05
  updated: 2026-02-10
  author: "Name as it is shown"
  ```

- The sitemap, the `hreflang` links, the list pages and the footer language list
  are all derived from the files. Nothing is registered by hand.
- With no article at all, no guide route, layout, link or sitemap entry is built,
  and the existing pages come out unchanged.

`npm test` builds the site with no articles and with the sample articles in
`tests/guides-fixtures/` and checks both states, the raw-HTML and file-place
rules, the JSON-LD escaping and what the copy button puts on the clipboard (the
shipped script is run against a stand-in for the page; the same was also checked in
a real browser). `GUIDES_CONTENT_DIR` points a build
at another directory with the same layout; the test uses it.
