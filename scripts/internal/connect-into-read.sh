#!/usr/bin/env bash
# connect --into: mark the cloud team's EARLIER messages as read for the local members.
#
#   connect-into-read.sh <team> <position> <cutoff> <member>...
#
# A message counts as "earlier cloud" when it sits after <position> in the local log (so it came in through the
# pull, not from this machine) and was sent at or before <cutoff> (an ISO-8601 UTC time, the moment the connect
# began). Anything later stays unread, and so does every message that was already here. Prints
# "marked=N seen=M": how many were marked read and how many such messages there were.
set -euo pipefail

SCRIPT_DIR="$(_d="$0"; case "$_d" in (*/*) _d="${_d%/*}"; [ -n "$_d" ] || _d=/ ;; (*) _d=. ;; esac; cd "$_d" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
export SKILL_DIR
# shellcheck disable=SC1091
. "$SKILL_DIR/scripts/lib/storage.sh"
agmsg_storage_load
agmsg_sqlite_warm

team="${1:-}"; pos="${2:-}"; cutoff="${3:-}"
[ -n "$team" ] && [ $# -ge 4 ] || { echo "usage: connect-into-read.sh <team> <position> <cutoff> <member>..." >&2; exit 2; }
shift 3
case "$pos" in ''|*[!0-9]*) echo "connect-into-read.sh: bad position" >&2; exit 2 ;; esac
case "$cutoff" in [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T*Z) ;; *) echo "connect-into-read.sh: bad cutoff" >&2; exit 2 ;; esac

marked=0; seen=0
[ -f "$(_sqlite_db "$team")" ] || { echo "marked=0 seen=0"; exit 0; }
tl="$(_sqlite_lit "$team")"; cl="$(_sqlite_lit "$cutoff")"
for member in "$@"; do
  al="$(_sqlite_lit "$member")"
  after="$(agmsg_sqlite "$(_sqlite_db "$team")" "
    SELECT e.id FROM events e
     WHERE e.type='message_sent' AND e.team='$tl' AND e.to_agent='$al'
       AND e.seq>$pos AND e.at<='$cl'
       AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
             AND r.team=e.team AND r.agent='$al' AND r.msg_id=e.id)
     ORDER BY e.seq;" 2>/dev/null)" || after=""
  [ -n "$after" ] || continue
  n=0
  for _ in $after; do n=$((n + 1)); done
  seen=$((seen + n))
  # shellcheck disable=SC2086
  storage_mark_read_batch "$team" "$member" $after >/dev/null && marked=$((marked + n))
done
printf 'marked=%s seen=%s\n' "$marked" "$seen"
