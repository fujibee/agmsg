#!/usr/bin/env bash
# Rebuilds the bundle into a scratch directory and fails if it differs from the committed one.
# Needs network. Usage: tools/vendor-age/check.sh
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-vendor-age-check.XXXXXX")"
bash "$HERE/build.sh" "$SCRATCH" >/dev/null
status=0
for f in age.mjs LICENSES-age.txt; do
  if cmp -s "$SCRATCH/$f" "$REPO/scripts/internal/vendor/$f"; then echo "same: $f"; else echo "DIFFERS: $f" >&2; status=1; fi
done
echo "scratch directory left for you to delete: $SCRATCH"
exit $status
