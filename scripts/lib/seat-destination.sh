#!/usr/bin/env bash
# seat-destination.sh — whether agmsgd can deliver to a Claude Code seat, in one
# place (#2095).
#
# The source of truth is the seat's role-session record
# (run/role-session.<team>__<agent>): either a destination (messaging_socket,
# claude_config_dir, messaging_token) or messaging_blocked=<reason>, or neither.
# agmsgd's Claude Code channel reads exactly these fields
# (scripts/daemon/channels/claude-code-queue-store.mjs).
#
#   agmsg_seat_destination_publish  the ONE writer of those fields. Every path
#                                   that moves a session onto agmsgd calls it
#                                   once the seat is decided: actas-claim.sh
#                                   (actas, and the self-repair in
#                                   self-name.sh, which runs actas-claim.sh)
#                                   and the Claude Code SessionStart plug.
#   agmsg_seat_destination_state    the shell reader. delivery status, team.sh,
#                                   doctor and watch.sh ask this, never the
#                                   project's configuration alone.
#
# Before #2095 the writer was two copies (actas-claim.sh and the SessionStart
# plug), and the readers that print "agmsgd delivers to this project" decided it
# from the project's mode and the daemon's health, so a seat whose record had no
# destination was reported as delivered to while agmsgd logged it unaddressable.
#
# Requires role-session.sh (and, for the writer, daemon-state.sh and compat.sh)
# to be sourceable from $SKILL_DIR/scripts/lib.

[ -n "${_AGMSG_SEAT_DESTINATION_SH:-}" ] && return 0
_AGMSG_SEAT_DESTINATION_SH=1

# agmsg_seat_destination_state <team> <agent>
#
# Prints one word on stdout and returns 0:
#   ok                     the record names a destination agmsgd can try
#   blocked:<reason>       the record says why this session cannot be reached
#                          (agmsgd_not_enabled, seat_pid_unresolved, ...)
#   missing:no_record      there is no record for the seat at all
#   missing:no_destination the record exists (the seat was joined or named)
#                          but no session ever recorded a destination
# Two file reads, no process.
agmsg_seat_destination_state() {
  local team="${1:-}" agent="${2:-}" path blocked socket
  if ! declare -F _agmsg_role_session_path_into >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "${SKILL_DIR:-}/scripts/lib/role-session.sh" 2>/dev/null || { echo "missing:no_record"; return 0; }
  fi
  _agmsg_role_session_path_into "$team" "$agent"
  path="$_AGMSG_ROLE_SESSION_PATH"
  if [ ! -f "$path" ]; then
    echo "missing:no_record"
    return 0
  fi
  blocked="$(_agmsg_role_session_field "$path" messaging_blocked)"
  if [ -n "$blocked" ]; then
    echo "blocked:$blocked"
    return 0
  fi
  socket="$(_agmsg_role_session_field "$path" messaging_socket)"
  if [ -n "$socket" ]; then
    echo "ok"
  else
    echo "missing:no_destination"
  fi
  return 0
}

# agmsg_seat_destination_publish <teams> <name> <bare_sid> <project_phys>
#
# <teams> is one team per line. The caller has already claimed the seat (its
# actas lock) and written the record's session fields. This decides, from the
# daemon's state and this project's delivery choice, whether this session
# becomes the seat's destination, and writes the answer into every listed
# team's record: the destination, or messaging_blocked=<reason>.
#
# Sets, for the caller to report:
#   SEAT_DEST_NATIVE         1 when every team's destination was recorded and
#                            agmsgd is ready to deliver to it, else 0
#   SEAT_DEST_MONITOR_REASON set when this project does not use agmsgd
#                            (agmsgd_not_enabled, agmsgd_not_ready_<health>)
#   SEAT_DEST_AGMSGD_STATE   blocked | stopped, when the project is on agmsgd
#   SEAT_DEST_AGMSGD_REASON  why agmsgd cannot deliver yet
agmsg_seat_destination_publish() {
  local teams="$1" name="$2" bare_sid="$3" project_phys="$4"
  local team native_target health
  SEAT_DEST_NATIVE=0
  SEAT_DEST_MONITOR_REASON=""
  SEAT_DEST_AGMSGD_STATE=""
  SEAT_DEST_AGMSGD_REASON=""
  # Sourced only when not already loaded, as the SessionStart plug always did:
  # a caller (or a test) that already has these functions keeps its own.
  if ! declare -F agmsg_daemon_read_state >/dev/null 2>&1; then
    # shellcheck disable=SC1091
    . "${SKILL_DIR:-}/scripts/lib/daemon-state.sh"
  fi
  # shellcheck disable=SC1091
  command -v _agmsg_detect_platform >/dev/null 2>&1 || . "${SKILL_DIR:-}/scripts/lib/compat.sh"
  _agmsg_detect_platform
  agmsg_daemon_read_state
  # A project that chose something other than agmsgd keeps the Monitor path.
  agmsg_daemon_apply_project_choice claude-code "$project_phys"
  # A restart may still be publishing readiness. Recheck once, never wait
  # indefinitely and never override an explicit project opt-out.
  if [ "${AGMSGD_DESIRED:-}" = on ] && [ "${AGMSGD_HEALTH:-}" != ready ]; then
    sleep 0.2
    agmsg_daemon_read_state
    agmsg_daemon_apply_project_choice claude-code "$project_phys"
  fi
  health="${AGMSGD_HEALTH:-unknown}"
  # An explicit character list, not a [!a-z_] range: ranges are
  # locale-dependent (#2117).
  case "$health" in *[!abcdefghijklmnopqrstuvwxyz_]*|'') health=unknown ;; esac
  if [ "${AGMSGD_DESIRED:-}" != on ]; then
    # agmsgd turned off (even while the owner is still shutting down), or this
    # project chose another mode: the project's own mode decides, whatever the
    # daemon's health.
    if [ "${AGMSGD_HEALTH:-}" = ready ]; then
      SEAT_DEST_MONITOR_REASON=agmsgd_not_enabled
    else
      SEAT_DEST_MONITOR_REASON="agmsgd_not_ready_$health"
    fi
  elif ! native_target="$(agmsg_claude_code_native_target 2>/dev/null)"; then
    SEAT_DEST_AGMSGD_STATE=blocked
    SEAT_DEST_AGMSGD_REASON=messaging_destination_unusable
  elif ! agmsg_claude_code_native_storage_ready; then
    SEAT_DEST_AGMSGD_STATE=blocked
    SEAT_DEST_AGMSGD_REASON=native_storage_not_ready
  fi
  if [ -n "$SEAT_DEST_MONITOR_REASON" ] || [ -n "$SEAT_DEST_AGMSGD_REASON" ]; then
    while IFS= read -r team; do
      [ -z "$team" ] && continue
      agmsg_role_session_mark_messaging_blocked "$team" "$name" "${SEAT_DEST_MONITOR_REASON:-$SEAT_DEST_AGMSGD_REASON}" "$bare_sid" || true
    done <<< "$teams"
    return 0
  fi
  # agmsgd is on and this session has a usable destination. Record it whether
  # or not agmsgd is running: a stopped agmsgd delivers to it as soon as it
  # starts, with no restart.
  SEAT_DEST_NATIVE=1
  while IFS= read -r team; do
    [ -z "$team" ] && continue
    agmsg_role_session_publish_messaging "$team" "$name" "${native_target%%$'\t'*}" "${native_target#*$'\t'}" "$bare_sid" "${CLAUDE_CODE_MESSAGING_TOKEN:-}" || SEAT_DEST_NATIVE=0
  done <<< "$teams"
  if [ "$SEAT_DEST_NATIVE" -eq 0 ]; then
    SEAT_DEST_AGMSGD_STATE=blocked
    SEAT_DEST_AGMSGD_REASON=delivery_record_did_not_take
  elif [ "${AGMSGD_HEALTH:-}" != ready ]; then
    SEAT_DEST_NATIVE=0
    SEAT_DEST_AGMSGD_STATE=stopped
    SEAT_DEST_AGMSGD_REASON="agmsgd_not_ready_$health"
  fi
  return 0
}

# agmsg_seat_destination_describe <state> <agent>
#
# The one wording of agmsg_seat_destination_state's answer, so delivery status,
# team.sh and doctor say the same thing about the same record.
agmsg_seat_destination_describe() {
  local state="$1" agent="$2"
  case "$state" in
    ok) echo "destination recorded" ;;
    blocked:*) echo "not reachable by agmsgd (${state#blocked:}); run /agmsg actas $agent in that session" ;;
    missing:no_destination) echo "no destination recorded: no session of $agent has said where agmsgd can reach it; run /agmsg actas $agent in that session" ;;
    missing:*) echo "no destination recorded: $agent has not started a session here yet" ;;
    *) echo "destination unknown ($state)" ;;
  esac
}
