#!/usr/bin/env bats
#
# Connecting a team whose key was changed at least once: the local setup of the
# connect passes the team's whole key chain, in order, not only the newest key.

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

# start_mock [VAR=value ...]: the fixture on an OS-assigned port, with the
# given knobs. Sets ENDPOINT.
# The team the fixture's pull side holds.
PULL_TEAM_ID=018f3f7e-2222-7000-8000-000000000002

start_mock() {
  : > "$TEST_SKILL_DIR/server.port"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$TEST_SKILL_DIR/server.port" \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  ENDPOINT="http://127.0.0.1:$(cat "$TEST_SKILL_DIR/server.port")"
}

# has <text> <needle> / lacks <text> <needle>: plain commands, so a failure
# ends the test on every bash (a non-last [[ ]] does not on 3.2).
has() { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
lacks() { case "$1" in *"$2"*) return 1 ;; esac; return 0; }

# start_second_mock [VAR=value ...]: another server; sets ENDPOINT2.
start_second_mock() {
  local port_file="$TEST_SKILL_DIR/server2.port"
  : > "$port_file"
  env "$@" "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 "$port_file" \
    </dev/null > "$port_file" 2>"$TEST_SKILL_DIR/server2.log" 3>&- &
  MOCK_PID2=$!
  wait_for_file_contains "$port_file" '^[0-9][0-9]*$'
  ENDPOINT2="http://127.0.0.1:$(cat "$port_file")"
}

# saved_approvals: the saved approval files of the test's install.
saved_approvals() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-address.* 2>/dev/null || true; }

device_state() { curl -sS "$ENDPOINT/_test/device-state"; }

# stop_engine [team]: the connect started a background engine; take it down so
# the test, not the clock, decides when a push happens. Verified before
# signalling, like the teardown.
stop_engine() {
  local team="${1:-testteam}" pidfile pid
  pidfile="$TEST_SKILL_DIR/run/remote-sync.$team.pid"
  [ -f "$pidfile" ] || return 0
  pid="$(cat "$pidfile")"
  ours_engine "$pid"
  rm -f "$pidfile"
}
stop_engine_of() { stop_engine "$1"; }


skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    skip "age/age-keygen not installed"
}

PLAIN_FEATURES="device-approval,e2ee-team-flag,team-mode-header"
LISTING_FEATURES="device-approval,e2ee-team-flag,team-mode-header,one-team-kind"

# epoch_team <epochs>: testteam holds that many epochs (keys changed epochs-1 times) and is not connected.
epoch_team() {
  local want="$1" i
  start_mock MOCK_FEATURES="device-approval,key-escrow"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  for ((i = 1; i < want; i++)); do
    bash "$SCRIPTS/key.sh" rotate testteam >/dev/null 2>&1
    bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1 || true
  done
  [ "$(chain_length)" = "$want" ]
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  stop_engine testteam
  ours_mock "$MOCK_PID"; MOCK_PID=""
}

# chain_length: how many snapshots the connected team's sync setup holds
chain_length() {
  local dir
  dir="$(mktemp -d "$BATS_TEST_TMPDIR/chain.XXXXXX")"
  bash "$SCRIPTS/remote-sync.sh" export-age-chain --team testteam --out-dir "$dir" >/dev/null || return 1
  ls "$dir" | wc -l | tr -d ' '
}

# connects_with_whole_chain <epochs>: the team's key was changed epochs-1 times; a connect with --e2ee to a server
# without the name leaves a local setup that holds every epoch.
connects_with_whole_chain() {
  local n="$1"
  epoch_team "$n"
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  lacks "$output" "missing revision"
  stop_engine testteam
  [ "$(chain_length)" = "$n" ]
}

@test "chain: a team with one epoch connects with --e2ee to a server without one-team-kind" {
  skip_if_no_age
  connects_with_whole_chain 1
}

@test "chain: a team with two epochs connects with --e2ee to a server without one-team-kind, and the setup holds both" {
  skip_if_no_age
  connects_with_whole_chain 2
}

@test "chain: a team with three epochs connects with --e2ee to a server without one-team-kind, and the setup holds all three" {
  skip_if_no_age
  connects_with_whole_chain 3
}

@test "chain: a connect that was left with the binding recorded and no engine is finished by the same command run again, chain intact" {
  skip_if_no_age
  epoch_team 3
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  # The state an earlier failed connect left behind: the binding recorded, the engine not running.
  [ "$(chain_length)" = 3 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  lacks "$output" "missing revision"
  stop_engine testteam
  [ "$(chain_length)" = 3 ]
}

@test "chain: after the connect a second computer gets every epoch through the handoff" {
  skip_if_no_age
  epoch_team 3
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote-sync.sh" export-age-handoff --team testteam --out "$BATS_TEST_TMPDIR/handoff.json"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.snapshots | length' "$BATS_TEST_TMPDIR/handoff.json")" = 3 ]
  [ "$(jq -r '.identities | length' "$BATS_TEST_TMPDIR/handoff.json")" = 3 ]
}

# (A server that lists one-team-kind takes a rotated team without --e2ee: see tests/test_remote_one_kind.bats.)

@test "chain: a chain with a hole stops with a stated reason and no engine" {
  skip_if_no_age
  epoch_team 3
  local setup
  setup="$(find "$TEST_SKILL_DIR" -path '*remote-sync/testteam.json' | head -1)"
  [ -n "$setup" ]
  # drop the second snapshot out of the stored chain
  jq 'del(.age_v1.epoch_snapshots[1])' "$setup" > "$setup.new" && mv "$setup.new" "$setup"
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  has "$output" "The key history of team 'testteam' on this computer cannot be read in full"
  has "$output" "so sync was not started. Run the same command on a computer that holds the whole key history."
  lacks "$output" "Connected:"
}

@test "chain: when the private working directory cannot be made nothing is written or deleted outside it, and the stop is stated" {
  skip_if_no_age
  epoch_team 2
  local real stub cwd
  real="$(command -v mktemp)"
  stub="$BATS_TEST_TMPDIR/stubbin"; mkdir -p "$stub"
  printf '#!/bin/sh\ncase "$*" in *agmsg-age-chain*) exit 1 ;; esac\nexec %s "$@"\n' "$real" > "$stub/mktemp"
  chmod +x "$stub/mktemp"
  cwd="$BATS_TEST_TMPDIR/cwd"; mkdir -p "$cwd"
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run env PATH="$stub:$PATH" bash -c "cd '$cwd' && bash '$SCRIPTS/remote.sh' connect --endpoint '$ENDPOINT' --e2ee testteam"
  [ "$status" -ne 0 ]
  has "$output" "Could not make a private working directory for the key history of team 'testteam'"
  [ -z "$(ls -A "$cwd")" ]
  stop_engine testteam
}

@test "chain: with a TMPDIR that ends in a slash the working directory is made and then removed, after a success and after a stop" {
  skip_if_no_age
  epoch_team 2
  local tmp="$BATS_TEST_TMPDIR/slashtmp"; mkdir -p "$tmp"
  start_mock MOCK_FEATURES="$PLAIN_FEATURES"
  run env TMPDIR="$tmp/" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ -z "$(ls -A "$tmp" | grep agmsg-age-chain || true)" ]
  # and after a stop: a hole in the stored chain
  local setup
  setup="$(find "$TEST_SKILL_DIR" -path '*remote-sync/testteam.json' | head -1)"
  jq 'del(.age_v1.epoch_snapshots[1])' "$setup" > "$setup.new" && mv "$setup.new" "$setup"
  run env TMPDIR="$tmp/" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  stop_engine testteam
  [ -z "$(ls -A "$tmp" | grep agmsg-age-chain || true)" ]
}

# A real handoff from the first computer, pulled without its key on the second.
# The existing daemon test hooks keep every daemon start inside the fixture.
locked_team() {
  command -v age >/dev/null && command -v age-keygen >/dev/null || {
    [ "${AGMSG_REQUIRE_AGE:-}" != 1 ] || return 1
    skip "age/age-keygen not installed"
  }
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  start_mock MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_PULL_TEAM_ID="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ] || return 1
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  local tid
  tid="$(jq -r '.team_id' "$cfg")"
  BUNDLE="$BATS_TEST_TMPDIR/handoff.json"
  SNAPSHOT="$BATS_TEST_TMPDIR/snapshot.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$SNAPSHOT" >/dev/null 2>&1 || return 1
  bash "$SCRIPTS/key.sh" handoff testteam --out "$BUNDLE" >/dev/null 2>&1 || return 1
  DIGEST="$(shasum -a 256 "$SNAPSHOT" | awk '{print $1}')"
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ] || return 1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync "${1:-engine}" cloned
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
  lacks "$output" "ready for normal use" || return 1
}

key_is_installed() {
  local id
  id="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")"
  [ -s "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$id.key" ] || return 1
}

@test "unlock under agmsgd starts a stopped daemon after installing the handed key" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=ok
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd was not running; it is started now and runs the engine for 'cloned'"
  has "$output" "ready for normal use"
  [ -s "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock under agmsgd keeps the key but says not syncing when the daemon cannot start" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail
  export AGMSG_TEST_DAEMON_START_ERROR="fixture daemon start refused"
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd is not running and could not be started, so 'cloned' is not syncing"
  has "$output" "why: fixture daemon start refused"
  lacks "$output" "agmsgd runs the sync engine for this team"
  lacks "$output" "ready for normal use"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock under a running agmsgd only requests the engine retry without another daemon line" {
  locked_team
  export AGMSG_TEST_DAEMON_HEALTH=ready AGMSG_TEST_DAEMON_START=fail
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "agmsgd runs the sync engine for this team"
  lacks "$output" "nothing was started here"
  lacks "$output" "agmsgd was not running"
  [ -s "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock on demand installs the key without trying to start agmsgd" {
  locked_team fetch
  export AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail
  export AGMSG_TEST_DAEMON_START_ERROR="fixture must not try starting"
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  has "$output" "this team syncs on demand, so no sync engine was started"
  lacks "$output" "fixture must not try starting"
  lacks "$output" "agmsgd was not running"
  lacks "$output" "could not be started"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "unlock invokes daemon start once with the installed key and restart request already present" {
  locked_team
  unset AGMSG_TEST_DAEMON_HEALTH AGMSG_TEST_DAEMON_START
  # No install.db means the real health reader finds no daemon. Replace only
  # this fixture's command, so no resident process is started by the test.
  cat > "$SCRIPTS/agmsg" <<'STUB'
#!/usr/bin/env bash
[ "$*" = 'daemon start' ] || exit 9
root="${BASH_SOURCE[0]%/scripts/agmsg}"
key_id="$(jq -r '.remote_key.current.key_id' "$root/teams/cloned/config.json")"
[ -s "$root/run/remote-credentials/cloned/keys/$key_id.key" ] || exit 8
[ -s "$root/run/sync-supervisor/cloned.restart" ] || exit 7
printf 'daemon start\n' >> "$root/run/daemon-start-calls"
STUB
  run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BUNDLE" --confirm-digest "$DIGEST"
  [ "$status" -eq 0 ]
  key_is_installed
  [ "$(cat "$TEST_SKILL_DIR/run/daemon-start-calls")" = 'daemon start' ]
  has "$output" "agmsgd was not running; it is started now"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}
