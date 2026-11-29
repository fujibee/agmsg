#!/usr/bin/env bash
# Claude Code's own part of the seat self-repair (scripts/lib/seat-self-repair.sh):
# a seat whose record has no delivery destination records this session as it,
# through actas-claim.sh --no-takeover, the same claim and the same writer
# (lib/seat-destination.sh) that actas uses (#2095).
#
#   agmsg_type_seat_repair <team> <agent> <project> [<session_id>]
#
# Only for a project this install delivers to through agmsgd. A recorded
# destination, or a recorded reason the session cannot be reached, is left alone:
# the common case is the two field reads of agmsg_seat_destination_state. A seat
# held by another live session is reported, never taken over.
#
# Returns 1 when the seat is left without a destination (so the caller does not
# call it consistent), else 0. Never exits the caller.

agmsg_type_seat_repair() {
  local team="$1" agent="$2" project="$3" sid="${4:-${CLAUDE_CODE_SESSION_ID:-}}"
  local state out rc=0 status_line delivery_line
  [ -n "$sid" ] || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/seat-destination.sh" 2>/dev/null || return 0
  state="$(agmsg_seat_destination_state "$team" "$agent")"
  case "$state" in missing:*) ;; *) return 0 ;; esac
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/daemon-state.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  command -v _agmsg_detect_platform >/dev/null 2>&1 || . "${SKILL_DIR:-}/scripts/lib/compat.sh" 2>/dev/null || return 0
  _agmsg_detect_platform
  agmsg_daemon_read_state
  agmsg_daemon_apply_project_choice claude-code "$project"
  [ "${AGMSGD_DESIRED:-}" = on ] || return 0
  out="$(bash "${SKILL_DIR:-}/scripts/actas-claim.sh" \
    "$project" claude-code "$agent" "$sid" --no-takeover 2>/dev/null)" || rc=$?
  status_line="$(printf '%s\n' "$out" | grep -m1 '^status=' || true)"
  delivery_line="$(printf '%s\n' "$out" | grep -m1 '^delivery=' || true)"
  case "$status_line" in
    status=ok*)
      if [ "$delivery_line" = delivery=native ]; then
        echo "agmsg: $agent@$team had no delivery destination; this session is now recorded as it, and agmsgd delivers here" >&2
      else
        echo "agmsg: $agent@$team had no delivery destination; this session's answer is recorded (${delivery_line:-no delivery line}). Check it with: agmsg delivery status" >&2
      fi
      return 0
      ;;
    status=not_registered*)
      # The seat is not registered in this session's project, so this session
      # is not that seat here (a send from another project names the pane but
      # proves nothing about the destination). Nothing to say.
      return 0
      ;;
    status=held*)
      echo "agmsg: $agent@$team has no delivery destination, and another live session holds this name (${status_line#status=held }), so this session was not recorded. Run /agmsg actas $agent in the session that is $agent" >&2
      ;;
    *)
      echo "agmsg: $agent@$team has no delivery destination, and recording this session failed (${status_line:-actas-claim exited $rc}). Run /agmsg actas $agent" >&2
      ;;
  esac
  return 1
}
