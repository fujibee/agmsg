#!/usr/bin/env bash
# Rebuilds the checker into a scratch directory and fails if it differs from the
# committed one. Needs network. Run it in the release procedure and in CI.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-checker-check.XXXXXX")"
bash "$HERE/build.sh" "$SCRATCH" >/dev/null
status=0
if cmp -s "$SCRATCH/agmsg-check.mjs" "$REPO/scripts/internal/vendor/agmsg-check.mjs"; then
  echo "same: agmsg-check.mjs"
else
  echo "DIFFERS: agmsg-check.mjs (run tools/checker/build.sh and commit the result)" >&2; status=1
fi
echo "scratch directory left for you to delete: $SCRATCH"
exit $status
