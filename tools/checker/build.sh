#!/usr/bin/env bash
# Builds scripts/internal/vendor/agmsg-check.mjs: the one file the keys-only
# checker runs from, bundled from the same sources as the installed code.
# Needs network (npm ci, for the pinned esbuild only). Usage: build.sh [output-dir]
#   no argument: writes into scripts/internal/vendor/ (the committed bundle)
#   output-dir : writes there instead (check.sh uses this to compare)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="${1:-$REPO/scripts/internal/vendor}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-checker-build.XXXXXX")"
cp "$HERE/package.json" "$HERE/package-lock.json" "$WORK/"
(cd "$WORK" && npm ci --no-audit --no-fund --silent)
mkdir -p "$OUT"
# The entry imports the repository's own sources by relative path, so it is
# bundled from where it is, not from the scratch copy.
"$WORK/node_modules/.bin/esbuild" "$HERE/entry.mjs" --bundle --format=esm --platform=node \
  --target=node18 --legal-comments=none --minify-whitespace --minify-syntax \
  --outfile="$OUT/agmsg-check.mjs" --log-level=warning
echo "built $OUT/agmsg-check.mjs ($(wc -c < "$OUT/agmsg-check.mjs") bytes)"
echo "scratch files left in $WORK; delete that directory when you are done"
