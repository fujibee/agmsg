#!/usr/bin/env bash
# connect --into: mark the cloud team's EARLIER messages as read for the local members.
#
#   connect-into-read.sh <team> <server_instance_id> <remote_team_id> <boundary> <wait_seconds> <member>...
#
# "Earlier" is decided by where a message came from, not by a clock or a local position: the rows of
# sync_messages that were PULLED from this server and team and carry a server sequence at or below <boundary>
# (the team's current sequence, read once when the connect began). The script first waits, at most <wait_seconds>,
# until the pull cursor of this pair has reached <boundary> (a boundary of 0 needs no wait), then marks those
# messages read for each member. Prints "marked=N seen=M reached=0|1" and exits 0; it never fails the connect.
set -euo pipefail

SCRIPT_DIR="$(_d="$0"; case "$_d" in (*/*) _d="${_d%/*}"; [ -n "$_d" ] || _d=/ ;; (*) _d=. ;; esac; cd "$_d" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
export SKILL_DIR
# shellcheck disable=SC1091
. "$SKILL_DIR/scripts/lib/storage.sh"
agmsg_storage_load
agmsg_sqlite_warm

usage() { echo "usage: connect-into-read.sh <team> <server_instance_id> <remote_team_id> <boundary> <wait_seconds> <member>..." >&2; exit 2; }
[ $# -ge 6 ] || usage
team="$1"; sid="$2"; rid="$3"; boundary="$4"; wait_s="$5"; shift 5
case "$boundary" in ''|*[!0-9]*) usage ;; esac
case "$wait_s" in ''|*[!0-9]*) usage ;; esac
[ -n "$team" ] && [ -n "$sid" ] && [ -n "$rid" ] || usage

db="$(_sqlite_db "$team")"
tl="$(_sqlite_lit "$team")"; sl="$(_sqlite_lit "$sid")"; rl="$(_sqlite_lit "$rid")"
marked=0; seen=0; reached=0

# the pull cursor of this pair has reached the boundary
cursor_reached() {
  local c
  [ "$boundary" != 0 ] || return 0
  [ -f "$db" ] || return 1
  c="$(agmsg_sqlite "$db" "SELECT COALESCE(MAX(CAST(transport_cursor AS INTEGER)),-1) FROM sync_bindings
        WHERE local_team='$tl' AND server_instance_id='$sl' AND remote_team_id='$rl';" 2>/dev/null)" || return 1
  case "$c" in ''|*[!0-9-]*) return 1 ;; esac
  [ "$c" -ge "$boundary" ]
}

waited=0
while :; do
  if cursor_reached; then reached=1; break; fi
  [ "$waited" -lt "$wait_s" ] || break
  sleep 1
  waited=$((waited + 1))
done

if [ "$boundary" != 0 ] && [ -f "$db" ]; then
  for member in "$@"; do
    al="$(_sqlite_lit "$member")"
    ids="$(agmsg_sqlite "$db" "
      SELECT e.id FROM sync_messages m JOIN events e ON e.id=m.local_id
       WHERE m.local_team='$tl' AND m.server_instance_id='$sl' AND m.remote_team_id='$rl'
         AND m.direction='pull' AND CAST(m.server_seq AS INTEGER)<=$boundary
         AND e.type='message_sent' AND e.team='$tl' AND e.to_agent='$al'
         AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
               AND r.team=e.team AND r.agent='$al' AND r.msg_id=e.id)
       ORDER BY e.seq;" 2>/dev/null)" || ids=""
    [ -n "$ids" ] || continue
    n=0
    for _ in $ids; do n=$((n + 1)); done
    seen=$((seen + n))
    # shellcheck disable=SC2086
    if storage_mark_read_batch "$team" "$member" $ids >/dev/null 2>&1; then marked=$((marked + n)); fi
  done
fi
printf 'marked=%s seen=%s reached=%s\n' "$marked" "$seen" "$reached"
