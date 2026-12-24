#!/usr/bin/env bats

# One source of truth for "can agmsgd deliver to this Claude Code seat" (#2095):
# the seat's role-session record, written by agmsg_seat_destination_publish and
# read by agmsg_seat_destination_state (scripts/lib/seat-destination.sh).
#
#   - the writers (actas, SessionStart) leave the same record for the same
#     session; the self-repair writer is covered in test_self_name.bats, since
#     it rides on the self-naming hook's fixtures.
#   - the readers (delivery status, team.sh, doctor) say the same thing about
#     one fixture holding a seat of each state: ok, blocked, missing.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN_DIR="$SKILL_DIR/run"
  mkdir -p "$RUN_DIR"
  export PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ"
}

teardown() { teardown_test_env; }

_mark_daemon_ready() {
  sqlite3 "$RUN_DIR/install.db" < "$SCRIPTS/daemon/schema.sql"
  local boot
  case "$(uname -s)" in
    Darwin) boot="$(sysctl -n kern.bootsessionuuid)" ;;
    Linux) boot="$(tr -d "[:space:]" < /proc/sys/kernel/random/boot_id 2>/dev/null || sed -n "s/^btime //p" /proc/stat)" ;;
    *) skip 'POSIX beta executor evidence' ;;
  esac
  sqlite3 "$RUN_DIR/install.db" "UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_intent SET desired='on';
    UPDATE daemon_owner SET state='ready', executor_pid=$$, executor_boot_id='$boot', executor_started_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');"
}

_state() {   # <team> <agent>
  # shellcheck disable=SC1090
  source "$SCRIPTS/lib/seat-destination.sh"
  agmsg_seat_destination_state "$1" "$2"
}

_field() {   # <team> <agent> <field>
  # shellcheck disable=SC1090
  source "$SCRIPTS/lib/role-session.sh"
  agmsg_role_session_get "$1" "$2" "$3"
}

@test "writer: actas records the destination" {
  _mark_daemon_ready
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  run env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-a.sock" \
    CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude" \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-a
  [ "$status" -eq 0 ]
  grep -qx 'delivery=native' <<<"$output"
  [ "$(_state team alice)" = ok ]
  [ "$(_field team alice messaging_socket)" = /tmp/cc-socks/sid-a.sock ]
  [ "$(_field team alice claude_config_dir)" = "$BATS_TEST_TMPDIR/claude" ]
}

@test "writer: SessionStart records the same destination for the same session" {
  _mark_daemon_ready
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  run env AGMSG_AGENT_PID=$$ AGMSG_RESOLVE_PROJECT=0 CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-a.sock" \
    CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude" \
    bash "$SCRIPTS/session-start.sh" claude-code "$PROJ" <<< '{"session_id":"sid-a"}'
  [ "$status" -eq 0 ]
  grep -qF 'agmsgd is running and will deliver to this session directly' <<<"$output"
  [ "$(_state team alice)" = ok ]
  [ "$(_field team alice messaging_socket)" = /tmp/cc-socks/sid-a.sock ]
  [ "$(_field team alice claude_config_dir)" = "$BATS_TEST_TMPDIR/claude" ]
}

# One fixture, three seats of the same project on agmsgd:
#   alice  ok        recorded by actas
#   bob    blocked   a session whose own process could not be identified
#   carol  missing   joined and named, never given a destination (#2095's case)
_three_seats() {
  _mark_daemon_ready
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team carol claude-code "$PROJ" >/dev/null
  env AGMSG_AGENT_PID=$$ CLAUDE_CODE_MESSAGING_SOCKET="uds:/tmp/cc-socks/sid-a.sock" \
    CLAUDE_CONFIG_DIR="$BATS_TEST_TMPDIR/claude" \
    bash "$SCRIPTS/actas-claim.sh" "$PROJ" claude-code alice sid-a >/dev/null
  # shellcheck disable=SC1090
  source "$SCRIPTS/lib/role-session.sh"
  agmsg_role_session_record team bob sid-b "$PROJ" claude-code
  agmsg_role_session_mark_messaging_blocked team bob seat_pid_unresolved sid-b
  agmsg_role_session_mark_named team carol "tmux:/tmp/s:%9" "pid=1" "$PROJ" claude-code
  [ "$(_state team alice)" = ok ]
  [ "$(_state team bob)" = blocked:seat_pid_unresolved ]
  [ "$(_state team carol)" = missing:no_destination ]
}

@test "readers: delivery status says each seat's own state, and that the SessionStart hook is missing" {
  _three_seats
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJ"
  [ "$status" -eq 0 ]
  grep -qF "mode: agmsgd (agmsgd delivers directly to this project's seats that have a recorded destination; no Monitor is started)" <<<"$output"
  grep -qF 'note: this project has no SessionStart hook' <<<"$output"
  grep -qxF 'seat alice@team: destination recorded' <<<"$output"
  grep -qxF 'seat bob@team: not reachable by agmsgd (seat_pid_unresolved); run /agmsg actas bob in that session' <<<"$output"
  grep -qxF 'seat carol@team: no destination recorded: no session of carol has said where agmsgd can reach it; run /agmsg actas carol in that session' <<<"$output"
  # With the hook installed, that note goes and the seat lines stay.
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJ" >/dev/null
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJ"
  refute grep -qF 'no SessionStart hook' <<<"$output"
  grep -qxF 'seat carol@team: no destination recorded: no session of carol has said where agmsgd can reach it; run /agmsg actas carol in that session' <<<"$output"
}

@test "readers: team.sh, doctor and delivery status agree on the same record" {
  _three_seats
  run bash "$SCRIPTS/team.sh" team --json
  [ "$status" -eq 0 ]
  local alice bob carol
  alice="$(jq -r '.[] | select(.member=="alice") | .delivery' <<<"$output")"
  bob="$(jq -r '.[] | select(.member=="bob") | .delivery' <<<"$output")"
  carol="$(jq -r '.[] | select(.member=="carol") | .delivery' <<<"$output")"
  [ "$alice" = 'agmsgd (destination recorded)' ]
  [ "$bob" = 'agmsgd (not reachable by agmsgd (seat_pid_unresolved); run /agmsg actas bob in that session)' ]
  [ "$carol" = 'agmsgd (no destination recorded: no session of carol has said where agmsgd can reach it; run /agmsg actas carol in that session)' ]

  run bash "$SCRIPTS/doctor.sh"
  refute grep -qE 'alice@team: (not reachable by agmsgd|no destination recorded)' <<<"$output"
  grep -qF 'bob@team: not reachable by agmsgd (seat_pid_unresolved); run /agmsg actas bob in that session' <<<"$output"
  grep -qF 'carol@team: no destination recorded: no session of carol has said where agmsgd can reach it; run /agmsg actas carol in that session' <<<"$output"
}

# The destination line reads the seat's own record and said "recorded" for a
# seat agmsgd had refused for 17 days; the daemon's down record now stands next
# to it.
@test "readers: delivery status adds agmsgd's own verdict for a seat it refuses, with the fix" {
  _three_seats
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/down-notice.sh"
  key="$(down_notice_key agmsgd.seat "team/alice")"
  down_notice_set "$key" down "agmsgd cannot reach alice@team (role_session_project_mismatch); messages are stored but not delivered" "run /agmsg actas alice in that session"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJ"
  [ "$status" -eq 0 ]
  grep -qxF 'seat alice@team: destination recorded' <<<"$output"
  grep -qE '^seat alice@team: NOT DELIVERING since [0-9TZ:-]+: agmsgd cannot reach alice@team \(role_session_project_mismatch\); messages are stored but not delivered; recover with: run /agmsg actas alice in that session$' <<<"$output"
  refute grep -qF 'seat bob@team: NOT DELIVERING' <<<"$output"
  down_notice_clear "$key"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJ"
  refute grep -qF 'NOT DELIVERING' <<<"$output"
}
