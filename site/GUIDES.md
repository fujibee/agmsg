# Guides on agmsg.cc

Articles live in `src/content/guides/`, one Markdown file per article and language:

```
src/content/guides/en/<slug>.md      ->  /guides/<slug>/
src/content/guides/ja/<slug>.md      ->  /ja/guides/<slug>/
site/public/guides/<slug>/<image>    ->  /guides/<slug>/<image>   (png, jpg, webp, gif)
```

- A slug uses lowercase letters, digits and hyphens. Plain `.md` only (no `.mdx`).
- An article can exist in one language only; each language has its own list page
  (`/guides/`, `/ja/guides/`), and a list page exists only for a language that has
  at least one article.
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

`npm test` builds the site twice (no articles, and the sample articles in
`tests/guides-fixtures/`) and checks both states. `GUIDES_CONTENT_DIR` points a build
at another directory with the same layout; the test uses it.
