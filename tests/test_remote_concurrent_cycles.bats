#!/usr/bin/env bats
#
# Two or more sync cycles for one team at once (a running engine and a one-off `once`,
# or two of either): the server must not receive any message twice, and a second round
# must push nothing. Nothing serialises cycles but the storage driver's SQLite
# transactions and the wire-id idempotence; this is the test of that.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  MOCK_PYTHON3="$(command -v python3)"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  MOCK_PID=""
  MOCK_PID2=""
}

teardown() {
  # Let a stand-in that waits on this file finish, whatever the test did.
  : > "$BATS_TEST_TMPDIR/go" 2>/dev/null || true
  # Only a process whose command line still names what this test started is
  # signalled: a pid read from a file, or kept from a launch, may have been
  # reused by something else since.
  local pidfile pid
  for pidfile in "$TEST_SKILL_DIR"/run/remote-sync.*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
    ours_engine "$pid"
  done
  [ -z "$MOCK_PID" ] || ours_mock "$MOCK_PID"
  [ -z "$MOCK_PID2" ] || ours_mock "$MOCK_PID2"
  teardown_test_env
}

# pid_is_ours <pid> <fragment>...: true only when the pid's CURRENT command line
# contains every fragment. The fragments name what only this test started: its
# own install's absolute script path, or its own port file. A bare program name
# would also match another seat's or install's process after a pid is reused.
pid_is_ours() {
  local pid="$1" cmdline fragment; shift
  # shellcheck disable=SC1091
  . "$SCRIPTS/lib/compat.sh"
  cmdline="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  [ -n "$cmdline" ] || return 1
  for fragment in "$@"; do
    case "$cmdline" in *"$fragment"*) ;; *) return 1 ;; esac
  done
  return 0
}

# kill_if_ours <pid> <fragment>...: TERM, wait, and KILL only if it is STILL ours
# when the wait ends (the pid may have been recycled while we waited).
kill_if_ours() {
  local pid="$1"
  pid_is_ours "$@" || return 0
  kill "$pid" 2>/dev/null || true
  if ! wait_for_pid_exit "$pid"; then
    if pid_is_ours "$@"; then kill -KILL "$pid" 2>/dev/null || true; fi
  fi
}

# the engine this install started, and the mock this test started
ours_engine() { kill_if_ours "$1" "$SCRIPTS/internal/remote-sync.mjs"; }
ours_mock() { kill_if_ours "$1" "mock_remote_server.py" "$TEST_SKILL_DIR/"; }

start_mock() {
  : > "$TEST_SKILL_DIR/server.port"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$TEST_SKILL_DIR/server.port" \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  ENDPOINT="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
}

stop_engine() {
  local pidfile pid
  pidfile="$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  ours_engine "$pid"
  rm -f "$pidfile"
}

pushed_bodies() {
  curl -sS "$ENDPOINT/_test/pushed" |
    jq -r '.messages[].envelope.blob | @base64d | fromjson | .body'
}

@test "four cycles in flight at once push every message exactly once, each call succeeds, and a later cycle pushes nothing" {
  # The server holds every push until all four are in flight, so this only passes if the four
  # cycles really overlapped.
  start_mock MOCK_PUSH_GATE=4
  local n=6 i p
  for i in $(seq 1 "$n"); do
    bash "$SCRIPTS/send.sh" testteam alice alice "concurrent message $i" >/dev/null
  done
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null
  stop_engine
  local pids=()
  for i in 1 2 3 4; do
    ( bash "$SCRIPTS/remote-sync.sh" once --team testteam >"$BATS_TEST_TMPDIR/once.$i.out" 2>&1; echo "$?" >"$BATS_TEST_TMPDIR/once.$i.status" ) &
    pids+=("$!")
  done
  for p in "${pids[@]}"; do wait "$p" || true; done
  for i in 1 2 3 4; do
    [ "$(cat "$BATS_TEST_TMPDIR/once.$i.status")" = 0 ] || { cat "$BATS_TEST_TMPDIR/once.$i.out" >&2; return 1; }
  done
  # They overlapped: the server saw four pushes in flight together, and released them.
  [ "$(curl -sS "$ENDPOINT/_test/push-gate" | jq -r '.reached')" = true ]
  [ "$(curl -sS "$ENDPOINT/_test/push-gate" | jq -r '.max_in_flight')" = 4 ]
  # Counted straight after the parallel calls, with no serial cycle in between.
  [ "$(pushed_bodies | grep -c 'concurrent message' || true)" = "$n" ]
  [ "$(pushed_bodies | grep 'concurrent message' | sort -u | wc -l | tr -d ' ')" = "$n" ]
  # A later round has nothing left to push.
  bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1
  [ "$(pushed_bodies | grep -c 'concurrent message' || true)" = "$n" ]
}
