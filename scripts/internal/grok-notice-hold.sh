#!/usr/bin/env bash
# Resolve only this Grok session before touching its bounded hold.
set -eu
PROJECT="${1:?project required}"
ACTION="${2:?action required}"
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
RUN_DIR="$SKILL_DIR/run"
source "$SCRIPT_DIR/lib/hash.sh"
source "$SCRIPT_DIR/internal/grok-session-witness.sh"
INPUT="$(cat 2>/dev/null || true)"
SESSION_ID="${GROK_SESSION_ID:-}"
if [ -z "$SESSION_ID" ]; then
  SESSION_ID="$(printf '%s' "$INPUT" | sed -n 's/.*"sessionId"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
fi
[ -n "$SESSION_ID" ] || exit 0
SEAT="$(agmsg_grok_resolve_seat_for_session "$PROJECT" "$SESSION_ID" 2>/dev/null || true)"
[ -n "$SEAT" ] || exit 0
WITNESS="$(agmsg_grok_witness_path "${SEAT%%	*}" "${SEAT#*	}")"
source "$SCRIPT_DIR/lib/node.sh"
ACTIVE_SESSION=""
RESOLVED_SOCKET=""
if [ "$ACTION" = begin ] && [ -z "${GROK_LEADER_SOCKET:-}" ]; then
  GROK_HOME_RESOLVED="${GROK_HOME:-$HOME/.grok}"
  ACTIVE_SESSION="$(agmsg_grok_active_session_lookup "$GROK_HOME_RESOLVED/active_sessions.json" "$SESSION_ID" 2>/dev/null || true)"
  SESSION_PID="$(printf '%s' "$ACTIVE_SESSION" | sed -n 's/.*"pid"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)"
  if [ -n "$SESSION_PID" ]; then
    agmsg_grok_resolve_leader_socket "$SESSION_PID" "$GROK_HOME_RESOLVED"
    RESOLVED_SOCKET="${LEADER_SOCKET:-}"
  fi
fi
printf '%s' "$ACTIVE_SESSION" | "$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/grok-notice-hold.mjs" \
  "$ACTION" "$WITNESS" "$SESSION_ID" "${3:-}" "$RESOLVED_SOCKET" 2>/dev/null || true
