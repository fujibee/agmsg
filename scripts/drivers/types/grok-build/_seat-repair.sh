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
  # A subshell: the libraries sourced below (the witness library, the registry
  # lock's atomic write) must not change the calling command's own functions,
  # traps or lock state. Only the exit status and stderr come back.
  ( _agmsg_grok_seat_repair "$@" )
}

_agmsg_grok_seat_repair() {
  local team="$1" agent="$2" project="$3" sid="${4:-${GROK_SESSION_ID:-}}" wpath="" wsid=""
  [ -n "$sid" ] || return 0
  # The witness library and its path read SCRIPT_DIR and RUN_DIR; the callers of
  # this plug (inbox.sh, send.sh, the hooks) set them differently, so they are
  # pinned to this install here. A library that will not load leaves the seat
  # unrepaired, which is reported to the caller as not consistent.
  local SCRIPT_DIR="${SKILL_DIR:-}/scripts" RUN_DIR="${SKILL_DIR:-}/run"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/hash.sh" 2>/dev/null || return 1
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/internal/grok-session-witness.sh" 2>/dev/null || return 1
  wpath="$(agmsg_grok_witness_path "$team" "$agent" 2>/dev/null)" || return 1
  case "$wpath" in "$RUN_DIR"/*) ;; *) return 1 ;; esac
  local wrote=0 wpid=""
  if [ -f "$wpath" ]; then
    wsid="$(sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
    if [ -n "$wsid" ] && [ "$wsid" != "$sid" ]; then
      # Another session's witness. It is replaced only when that session's
      # process is confirmed gone, the same rule grok-stop.sh applies: a live
      # or unknown owner keeps its witness, and this session says so.
      wpid="$(sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*"\([0-9]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
      if ! agmsg_grok_pid_definitely_dead "$wpid"; then
        echo "agmsg: $agent@$team's session witness belongs to another Grok session (pid ${wpid:-unknown}) that is not confirmed gone, so it was kept; agmsgd reaches that session, not this one" >&2
        return 1
      fi
    fi
  fi
  if [ "$wsid" != "$sid" ]; then
    printf '{"sessionId":"%s"}' "$sid" \
      | GROK_SESSION_ID="$sid" bash "${SKILL_DIR:-}/scripts/internal/grok-session-start.sh" "$project" >/dev/null 2>&1 || true
    wsid=""
    [ -f "$wpath" ] && wsid="$(sed -n 's/.*"session_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$wpath" 2>/dev/null | head -1)"
    wrote=1
  fi
  if [ "$wsid" = "$sid" ]; then
    # Called from a tool call (no Grok hook event in the environment), this
    # session is already inside a turn, so it is past the welcome screen: mark
    # the first turn done, as grok-stop.sh would at the end of it. A Stop hook
    # installed during this session is not run by it, so without this the
    # channel would wait for a turn end it never hears about.
    if [ -z "${GROK_HOOK_EVENT:-}" ] && grep -q '"first_turn_done"[[:space:]]*:[[:space:]]*false' "$wpath" 2>/dev/null; then
      local now
      now="$(LC_ALL=C sed 's/"first_turn_done"[[:space:]]*:[[:space:]]*false/"first_turn_done": true/' "$wpath" 2>/dev/null || true)"
      if [ -n "$now" ]; then
        # shellcheck disable=SC1091
        . "$SCRIPT_DIR/lib/registry-lock.sh" 2>/dev/null && agmsg_write_atomic "$wpath" "$now" 2>/dev/null || true
      fi
    fi
    [ "$wrote" = 0 ] || echo "agmsg: $agent@$team had no session witness for this Grok session; wrote it, so agmsgd can reach this seat without a restart" >&2
    return 0
  fi
  echo "agmsg: $agent@$team has no session witness for this Grok session, and writing it failed; restart this Grok session" >&2
  return 1
}
