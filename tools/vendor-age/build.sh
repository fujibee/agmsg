#!/usr/bin/env bash
# Rebuilds scripts/internal/vendor/age.mjs and LICENSES-age.txt from the pinned packages in
# package-lock.json. Needs network (npm ci). Usage: build.sh [output-dir]
#   no argument: writes into scripts/internal/vendor/ (the committed bundle)
#   output-dir : writes there instead (check.sh uses this to compare)
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
OUT="${1:-$REPO/scripts/internal/vendor}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-vendor-age.XXXXXX")"
cp "$HERE/package.json" "$HERE/package-lock.json" "$HERE/entry.mjs" "$HERE/pq-stub.mjs" "$WORK/"
(cd "$WORK" && npm ci --no-audit --no-fund --silent)
mkdir -p "$OUT"
(cd "$WORK" && ./node_modules/.bin/esbuild entry.mjs --bundle --format=esm --platform=node \
  --target=node18 --legal-comments=none --minify-whitespace --minify-syntax \
  --alias:@noble/post-quantum/hybrid.js=./pq-stub.mjs --outfile="$OUT/age.mjs" --log-level=warning)
{
  echo "Licenses of the packages bundled into age.mjs (see tools/vendor-age/README.md)."
  for pkg in age-encryption @noble/ciphers @noble/curves @noble/hashes @scure/base; do
    echo; echo "=== $pkg $(node -p "require('$WORK/node_modules/$pkg/package.json').version") ==="; echo
    cat "$WORK/node_modules/$pkg/LICENSE"
  done
} > "$OUT/LICENSES-age.txt"
rm -f "$WORK/package.json" "$WORK/package-lock.json" "$WORK/entry.mjs" "$WORK/pq-stub.mjs"
echo "built $OUT/age.mjs ($(wc -c < "$OUT/age.mjs") bytes)"
echo "work directory left for you to delete: $WORK"
