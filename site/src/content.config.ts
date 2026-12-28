import { defineCollection } from "astro:content";
import { glob } from "astro/loaders";
import { z } from "astro/zod";
import { guidesDir } from "./lib/guides-dir.js";

declare const __PROJECT_ROOT__: string;

// Guides live at src/content/guides/<lang>/<slug>.md (plain Markdown only).
// See lib/guides-dir.js for GUIDES_CONTENT_DIR.
const base = guidesDir(__PROJECT_ROOT__);

const guides = defineCollection({
  loader: glob({ pattern: "{en,ja}/*.md", base }),
  schema: z.object({
    title: z.string().min(1),
    description: z.string().min(1),
    published: z.coerce.date(),
    updated: z.coerce.date(),
    author: z.string().min(1),
  }),
});

export const collections = { guides };
