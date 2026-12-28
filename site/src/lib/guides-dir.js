import path from "node:path";

// Where the guide articles live: src/content/guides under the site root, or
// GUIDES_CONTENT_DIR when set (the guides-frame check builds against its own
// sample articles that way). Used by the content config, the route switch in
// astro.config.mjs and the guide list itself, so they always agree.
export function guidesDir(root) {
  return process.env.GUIDES_CONTENT_DIR
    ? path.resolve(process.env.GUIDES_CONTENT_DIR)
    : path.join(root, "src", "content", "guides");
}
