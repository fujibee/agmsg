#!/usr/bin/env bash
# lock-break-stale.sh <lock-dir>
#
# How the Node side asks the one judgement in scripts/lib/registry-lock.sh
# whether a team registry lock is held by nobody, and breaks it when so
# (claim first, judge second). Run only by a caller that is already waiting:
# the free path costs no process.
#
# The caller passes its own record and token in AGMSG_TAKEOVER_RECORD / AGMSG_TAKEOVER_TOKEN.
# Exit 0 and one line (the reason) on stdout: the lock was TAKEN OVER, and the
# ownership marker now holds that record (the directory is never removed).
# Exit 1, nothing printed: it is held, or nothing here can tell.
set -u
LOCK="${1:-}"
[ -n "$LOCK" ] || exit 1
HERE="${BASH_SOURCE[0]%/*}"
# shellcheck source=../lib/registry-lock.sh
. "$HERE/../lib/registry-lock.sh" || exit 1
if _agmsg_lock_break_stale "$LOCK" "${AGMSG_TAKEOVER_RECORD:-}" "${AGMSG_TAKEOVER_TOKEN:-}"; then
  printf '%s\n' "$_AGMSG_LOCK_BREAK_REASON"
  exit 0
fi
exit 1
