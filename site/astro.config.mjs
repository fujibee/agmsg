import { defineConfig } from 'astro/config';
import tailwindcss from '@tailwindcss/vite';
import { fileURLToPath } from 'node:url';
import fs from 'node:fs';
import path from 'node:path';
import { guidesDir } from './src/lib/guides-dir.js';

// Prototype site for agmsg.cc (#213). Source lives in site/; future CI builds
// this to the Pages artifact. Does not touch the live docs/.

// astro.config.mjs is loaded directly by Node (not bundled by Astro's prerender
// step), so import.meta.url here reliably points at site/ regardless of the
// process's invocation cwd. Injected as a build-time constant so components
// (e.g. Home.astro's agent-types gallery) can resolve paths outside src/
// without depending on process.cwd() or a bundler-relocated import.meta.url.
const projectRoot = fileURLToPath(new URL('.', import.meta.url));

// Guides (src/content/guides/<en|ja>/<slug>.md): the guide pages are routed only
// when at least one article exists, so with none the build holds no guide route,
// no guide layout and no guide stylesheet, and the existing pages come out
// byte for byte as before. GUIDES_CONTENT_DIR (same layout) is what the
// guides-frame check builds against.
function guides() {
  const dir = guidesDir(projectRoot);
  const hasArticles = ['en', 'ja'].some((lang) => {
    try {
      return fs.readdirSync(path.join(dir, lang)).some((f) => f.endsWith('.md'));
    } catch {
      return false;
    }
  });
  return {
    name: 'guides',
    hooks: {
      'astro:config:setup': ({ injectRoute }) => {
        if (hasArticles) injectRoute({ pattern: '/[...guide]', entrypoint: './src/guide-routes/guides.astro' });
      },
    },
  };
}

export default defineConfig({
  site: 'https://agmsg.cc',
  integrations: [guides()],
  vite: {
    plugins: [tailwindcss()],
    define: { __PROJECT_ROOT__: JSON.stringify(projectRoot) },
  },
  // English stays unprefixed at "/" (existing URLs/SEO untouched); every other
  // locale is generated under its own "/xx/" prefix by src/pages/[lang]/*.astro.
  i18n: {
    defaultLocale: 'en',
    locales: ['en', 'ja', 'zh-CN', 'zh-TW', 'ko', 'es', 'fr', 'de', 'pt-BR'],
    routing: { prefixDefaultLocale: false },
  },
});
