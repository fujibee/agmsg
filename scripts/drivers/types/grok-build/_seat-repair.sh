#!/usr/bin/env bash
# Grok Build's own part of the seat self-repair (scripts/lib/seat-self-repair.sh):
# agmsgd's grok-queue channel finds a seat through its session witness
# (run/grok-seat.<sha1(team\x1fagent)>.json), which only grok's SessionStart wrote.
# A seat that was registered after its session started had none, and agmsgd
# reported "no SessionStart has run" until the session restarted. When the
# witness is missing, or names another session, this runs the same writer,
# scripts/internal/grok-session-start.sh, for this session.
#
#   agmsg_type_seat_repair <team> <agent> <project> [<session_id>]
#
# The common case is one file test and one read of the witness's session_id.
# first_turn_done is kept as grok-session-start.sh keeps it; grok-stop.sh sets it
# when this turn ends.
#
# Returns 1 when the witness is still missing afterwards, else 0.

agmsg_type_seat_repair() {
  local team="$1" agent="$2" project="$3" sid="${4:-${GROK_SESSION_ID:-}}" wpath wsid
  [ -n "$sid" ] || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/hash.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/internal/grok-session-witness.sh" 2>/dev/null || return 0
  wpath="$(agmsg_grok_witness_path "$team" "$agent" 2>/dev/null)" || return 0
  if [ -f "$wpath" ]; then
    wsid="$(sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
    [ "$wsid" = "$sid" ] && return 0
  fi
  printf '{"sessionId":"%s"}' "$sid" \
    | GROK_SESSION_ID="$sid" bash "${SKILL_DIR:-}/scripts/internal/grok-session-start.sh" "$project" >/dev/null 2>&1 || true
  wsid=""
  [ -f "$wpath" ] && wsid="$(sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
  if [ "$wsid" = "$sid" ]; then
    echo "agmsg: $agent@$team had no session witness for this Grok session; wrote it, so agmsgd can reach this seat without a restart" >&2
    return 0
  fi
  echo "agmsg: $agent@$team has no session witness for this Grok session, and writing it failed; restart this Grok session" >&2
  return 1
}
