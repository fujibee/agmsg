import fs from "node:fs";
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

// Is there at least one article file under dir/<en|ja>/?
export function hasGuideFiles(dir) {
  return ["en", "ja"].some((lang) => {
    try {
      return fs.readdirSync(path.join(dir, lang)).some((f) => f.endsWith(".md"));
    } catch {
      return false;
    }
  });
}

// Where the public files live: public/ under the site root, or GUIDES_PUBLIC_DIR
// when set (the guides-frame check builds against its own sample files that way).
export function publicDir(root) {
  return process.env.GUIDES_PUBLIC_DIR
    ? path.resolve(process.env.GUIDES_PUBLIC_DIR)
    : path.join(root, "public");
}
