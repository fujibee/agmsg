#!/usr/bin/env bats
#
# Key escrow on a device-approved connect and pull: a server that lists
# `key-escrow` in its unauthenticated GET /v1/health keeps a wrapped copy of the
# team key. The server here is the fixture in helpers/mock_remote_server.py,
# which seals the key bundle with the real age tool.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  MOCK_PYTHON3="$(command -v python3)"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  MOCK_PID=""
  MOCK_PID2=""
  TIMEOUT_LOOP_PID=""
  TIMEOUT_RELEASE=""
}

teardown() {
  cleanup_timeout_loop
  if [ -f "$TEST_SKILL_DIR/run/install.db" ]; then
    bash "$SCRIPTS/daemon.sh" stop >/dev/null 2>&1 || true
  fi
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
  for pidfile in "$BATS_TEST_TMPDIR/old-computer/run"/remote-sync.*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || continue
    kill_if_ours "$pid" "$BATS_TEST_TMPDIR/old-computer/scripts/internal/remote-sync.mjs"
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

# Registered before any assertion in the hanging-confirmation test. Release
# its descendant before ending the loop, on success or an early test failure.
cleanup_timeout_loop() {
  [ -z "${TIMEOUT_RELEASE:-}" ] || : > "$TIMEOUT_RELEASE" 2>/dev/null || true
  [ -n "${TIMEOUT_LOOP_PID:-}" ] || return 0
  if [ -f "$TEST_SKILL_DIR/timeout-offers" ]; then
    wait_for_file_contains "$TEST_SKILL_DIR/timeout-descendant-closed" done || true
  fi
  kill_if_ours "$TIMEOUT_LOOP_PID" "$TEST_SKILL_DIR/timeout-loop.mjs"
  wait "$TIMEOUT_LOOP_PID" 2>/dev/null || true
  TIMEOUT_LOOP_PID=""
}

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

push_once() { bash "$SCRIPTS/remote-sync.sh" once --team testteam >/dev/null 2>&1 || true; }

# The message bodies the server holds, one per line. A cipher "none" envelope
# carries the message as the base64 of its JSON.
pushed_bodies() {
  curl -sS "$ENDPOINT/_test/pushed" |
    jq -r '.messages[].envelope.blob | @base64d | fromjson | .body'
}

# count_pushed <exact body> -> how many times the server holds it
count_pushed() {
  pushed_bodies | grep -cxF -- "$1" || true
}

recorded_endpoint() {
  jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json"
}


# These tests drive the real age tool (the fixture seals the key bundle with it,
# and the client makes keys with it). A machine without it skips them; the ubuntu CI shards
# install a pinned age and set AGMSG_REQUIRE_AGE=1, so there a missing age fails them.
skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    agmsg_age_unavailable "age/age-keygen not installed"
}

ESCROW_FEATURES="device-approval,key-escrow"

@test "escrow connect: a new team becomes age-v1, the device key is registered and epoch 1 is sent" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "This server keeps a wrapped copy of the team key"
  lacks "$output" "Back this up now"
  lacks "$output" "AGE-SECRET-KEY"
  lacks "$output" "mocksecret"
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  state="$(curl -sS "$ENDPOINT/_test/escrow-state")"
  # the device's keys were bound at approval, not registered afterwards
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.approved')" = true ]
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.last_code_body | has("machine_name") and has("device_recipient") and has("device_sign_key")')" = true ]
  [ "$(printf '%s' "$state" | jq -r '.epoch_count')" = 1 ]
  [ "$(printf '%s' "$state" | jq -r '.first_epoch.epoch')" = 1 ]
  [ "$(printf '%s' "$state" | jq -r '.first_epoch.key_id')" = "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  stop_engine testteam
}

@test "escrow connect: a plain connect onto an escrowed (age-v1) team still sends Agmsg-Team-Mode default, not own -- the cipher alone does not decide it" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES,team-mode-header"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # Same team this connect just made: age-v1 (escrow put a key on the server for it),
  # but never asked for with --e2ee -- own would be wrong here.
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ "$(jq -r '.remote_binding.team_mode' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "default" ]
  [ "$(device_state | jq -r '.connect_team_headers[0][2]')" = "default" ]
  stop_engine testteam
}

@test "escrow connect: a connect that stopped before the key reached the server is finished by the same line" {
  skip_if_no_age
  # The first configure's health check fails, the way a short outage (or a missing
  # credential) stops it: the binding and the local key are already written, the
  # server holds no key yet.
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  [ "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" != "" ]
  # status names the line that finishes it, not the second-machine fetch
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "not yet sent to the server"
  lacks "$output" "escrow-install"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "finishing the connect"
  lacks "$output" "stays on the manual key"
  state="$(curl -sS "$ENDPOINT/_test/escrow-state")"
  [ "$(printf '%s' "$state" | jq -r '.epoch_count')" = 1 ]
  [ "$(printf '%s' "$state" | jq -r '.first_epoch.key_id')" = "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" ]
  # one approval only: the rerun used the machine's existing approval
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  stop_engine testteam
}

@test "escrow connect: a connect that stopped before its registration is finished by the same line, on the escrow path" {
  skip_if_no_age
  # The key is minted, then the registration fails: no binding yet, but the team
  # already holds a key of its own.
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_CONNECT_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  [ "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" != "" ]
  [ "$(jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "finishing the connect"
  lacks "$output" "stays on the manual key"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.codes')" = 1 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" ]
  stop_engine testteam
}

@test "escrow connect: an unfinished connect is not finished toward another address" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  # Same server under another host name, and the same origin with another path:
  # both are different destinations.
  local other
  for other in "${ENDPOINT/127.0.0.1/localhost}" "$ENDPOINT/t/other"; do
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$other" testteam
    lacks "$output" "finishing the connect"
    [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  done
  # the record is kept for the line that names the first address
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "finishing the connect"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  stop_engine testteam
}

@test "escrow connect: an unreadable record of an unfinished connect stops with its cause and recovery" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  local rec="$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam"
  [ "$(head -n 1 "$rec")" = "escrow-pending-v1" ]
  # truncated: the history line is gone, so the start point cannot be known
  head -n 3 "$rec" > "$rec.cut" && mv "$rec.cut" "$rec"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "cannot be read; nothing was sent"
  has "$output" "remove that file"
  lacks "$output" "finishing the connect"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
}

@test "escrow connect: an unreadable record before registration stops, and the team is never registered unencrypted" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_CONNECT_STATUS=500
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  bash "$SCRIPTS/send.sh" testteam alice alice "written before the retry" >/dev/null
  curl -sS "$ENDPOINT/_test/connect-status?value=" >/dev/null
  local rec="$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam"
  printf 'garbage\n' > "$rec"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "cannot be read; nothing was sent"
  lacks "$output" "plain sync was selected"
  # nothing registered, nothing sent, the key kept
  [ "$(jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  [ "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" != "" ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
}

@test "escrow connect: an expired access token is replaced once by the shell's own requests, and the command still succeeds" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_AUTHZ_EXPIRE_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "tok"
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.expired_answers')" = 1 ]
  # the first token, then one replacement for the refused request; nothing loops
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" -le 3 ]
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" -ge 2 ]
  stop_engine testteam
}

@test "escrow install: broken device metadata stops the command before any request reaches the server" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')"
  printf '%s' '{broken-metadata' > "$TEST_SKILL_DIR/run/device/device.json"
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -ne 0 ]
  lacks "$output" "broken-metadata"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = "$before" ]
}

@test "escrow install: device metadata that is a directory or a dangling link stops the command before any request" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')"
  rm "$TEST_SKILL_DIR/run/device/device.json"
  mkdir "$TEST_SKILL_DIR/run/device/device.json"
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -ne 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = "$before" ]
  rmdir "$TEST_SKILL_DIR/run/device/device.json"
  ln -s "$TEST_SKILL_DIR/run/device/nowhere" "$TEST_SKILL_DIR/run/device/device.json"
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -ne 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = "$before" ]
}

@test "escrow connect: the same key is accepted again, so the retry command is safe to repeat" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" escrow-publish testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  stop_engine testteam
}

@test "escrow connect: a server without key-escrow keeps today's plain device connect" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "none" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  stop_engine testteam
}

@test "escrow connect: a team with its own key stays on the manual key and the command says so" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/key.sh" generate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  has "$output" "has its own key, so this server's key escrow is not used for it"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  stop_engine testteam
}

@test "escrow connect: --e2ee is the manual path, even on an escrow server" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  # the connect itself works through approval and a token, and the binding is age-v1 on the team's own key
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.approved')" = true ]
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" -ge 1 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ -n "$(jq -r '.remote_binding.remote_team_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  # and the server keeps no copy of the key
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = 0 ]
  stop_engine testteam
}

@test "escrow connect: --plain stays unencrypted even though the server offers escrow" {
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --plain testteam
  [ "$status" -eq 0 ]
  has "$output" "--plain was given, so this server's key escrow is not used"
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "none" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = 0 ]
  stop_engine testteam
}

@test "escrow connect: --e2ee and --plain together are refused before any request" {
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee --plain testteam
  [ "$status" -ne 0 ]
  [ "$(jq -r '.remote_binding // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" = 0 ]
}

@test "escrow connect: a different key already held for epoch 1 stops it, saying so, and starts no engine" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_ESCROW_PRELOAD_KEY_ID=someone-elses-key
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "the server already holds a different key for this team's first epoch"
  has "$output" "the team key was not sent and no sync engine was started"
  has "$output" "escrow-publish 'testteam'"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
}

# A machine that connected a team (so the server holds its key) and then pulls the
# same team under another local name, as a second machine would.
second_machine_pull() {
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 "$@"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
}

# The body the client sends to POST /v1/device/code carries both public keys of
# the device and nothing secret: the contract binds them at approval. Exact set,
# so a field that is dropped fails as well as one that is added.
@test "escrow pull: the device/code body carries the machine name and both public keys, and no secret" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --machine-name contract-machine testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --machine-name contract-machine cloned
  [ "$status" -eq 0 ]
  local sent
  sent="$(curl -sS "$ENDPOINT/_test/device-state" | jq -cS '.last_code_body
    | .device_recipient = (if (.device_recipient | test("^age1[0-9a-z]{58}$")) then "$RECIPIENT" else .device_recipient end)
    | .device_sign_key = (if (.device_sign_key | test("^[A-Za-z0-9_-]{43}$")) then "$SIGNKEY" else .device_sign_key end)')"
  [ "$(printf '%s' "$sent" | jq -r '.machine_name')" = contract-machine ]
  [ "$(printf '%s' "$sent" | jq -r '.client_id')" = agmsg-cli ]
  [ "$(printf '%s' "$sent" | jq -r '.device_recipient')" = '$RECIPIENT' ]
  [ "$(printf '%s' "$sent" | jq -r '.device_sign_key')" = '$SIGNKEY' ]
  lacks "$sent" "AGE-SECRET-KEY"
  stop_engine cloned
}

@test "escrow pull: the key bundle is fetched, opened and imported, and the team unlocks" {
  skip_if_no_age
  second_machine_pull
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  lacks "$output" "AGE-SECRET-KEY"
  [ "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")" = \
    "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json").key" ]
  # one read by the first machine's connect (which asks what epochs the server
  # holds before sending) and one by this pull
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = 2 ]
  stop_engine cloned
}

# --sync fetch on a team whose key the server keeps: the roster snapshot is sealed,
# so the key is fetched first and the pull starts from now instead of replaying.
@test "escrow pull --sync fetch: the key comes before the snapshot, so the pull starts from now" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_FEATURES="roster-snapshot" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync fetch cloned
  [ "$status" -eq 0 ]
  has "$output" "starts from now"
  lacks "$output" "cannot start from now"
  has "$output" "The team key came from the server's escrow."
  lacks "$output" "AGE-SECRET-KEY"
  [ "$(sed -n 1p "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" = fetch ]
  [ "$(sed -n 2p "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" = from-now ]
  # the key is installed the usual way, and nothing of the opened bundle is left behind
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json").key" ]
  [ -z "$(ls -d "${TMPDIR:-/tmp}"/agmsg-pull-key.* 2>/dev/null || true)" ]
  # A team that syncs on demand runs no engine, so the key install starts none and
  # does not call that a failure to start one.
  has "$output" "no sync engine was started"
  lacks "$output" "engine running"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
  run bash "$SCRIPTS/remote.sh" escrow-install cloned
  [ "$status" -eq 0 ]
  lacks "$output" "did not become ready"
  has "$output" "no sync engine was started"
}

@test "escrow pull --sync fetch: a key that cannot open the snapshot is a stated full pull, not a silent one" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_FEATURES="roster-snapshot" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_ESCROW_TAMPER=identity
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync fetch cloned
  has "$output" "cannot start from now"
  has "$output" "pulling the full history instead"
  [ "$(sed -n 2p "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" != from-now ]
}

# The opened key bundle is a secret on disk for as long as the bootstrap runs. A
# TERM that reaches the pull in that span must remove it, not only a normal return.
@test "escrow pull --sync fetch: a TERM while the bootstrap runs removes the opened key bundle" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_FEATURES="roster-snapshot" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  # The bootstrap stands in as a script that records where the bundle is and waits.
  mv "$SCRIPTS/remote-sync.sh" "$SCRIPTS/remote-sync.real.sh"
  cat > "$SCRIPTS/remote-sync.sh" <<STUB
#!/usr/bin/env bash
if [ "\$1" = pull-bootstrap ]; then
  printf '%s' "\$AGMSG_PULL_KEY_BUNDLE" > "$BATS_TEST_TMPDIR/bundle.path"
  until [ -e "$BATS_TEST_TMPDIR/go" ]; do sleep 0.2; done
  exit 1
fi
exec bash "$SCRIPTS/remote-sync.real.sh" "\$@"
STUB
  chmod +x "$SCRIPTS/remote-sync.sh"
  rm -f "$BATS_TEST_TMPDIR/go"
  bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync fetch cloned >"$BATS_TEST_TMPDIR/pull.out" 2>&1 3>&- &
  local pull_pid=$!
  wait_for_file_contains "$BATS_TEST_TMPDIR/bundle.path" '/agmsg-pull-key\.'
  local bundle; bundle="$(cat "$BATS_TEST_TMPDIR/bundle.path")"
  [ -s "$bundle" ]
  pid_is_ours "$pull_pid" "$SCRIPTS/remote.sh" " pull " || { : > "$BATS_TEST_TMPDIR/go"; return 1; }
  kill -TERM "$pull_pid"
  : > "$BATS_TEST_TMPDIR/go"
  wait "$pull_pid" || true
  [ ! -e "$bundle" ]
  [ ! -d "$(dirname "$bundle")" ]
}

@test "escrow pull: on an install whose sync mode is agmsgd the key install is not reported as failed" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  lacks "$output" "did not become ready"
  lacks "$output" "its key could not be installed"
  has "$output" "agmsgd runs the sync engine for this team"
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json").key" ]
  # nothing was started here, and a second escrow-install is a clean repeat
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
  run bash "$SCRIPTS/remote.sh" escrow-install cloned
  [ "$status" -eq 0 ]
  lacks "$output" "did not become ready"
}

@test "escrow pull under agmsgd mode does not wait for a live agmsgd to act on the restart request" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  # A supervisor that is alive and fresh but has not acted on any request.
  printf '{"state":"awaiting_unlock","supervisor_pid":%s,"updated_at":"%s"}\n' "$$" \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" > "$TEST_SKILL_DIR/run/sync-supervisor/cloned.json"
  local started=$SECONDS
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  [ $((SECONDS - started)) -lt 12 ]
  has "$output" "Asked agmsgd to restart the sync engine for 'cloned'"
  [ -s "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart" ]
}

@test "escrow pull under agmsgd mode says so when the restart request cannot be written" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  # A directory where the request file goes: the write fails, the key is still in.
  mkdir "$TEST_SKILL_DIR/run/sync-supervisor/cloned.restart"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  has "$output" "the restart request for 'cloned' could not be recorded"
  lacks "$output" "its key could not be installed"
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json").key" ]
}

@test "escrow pull: after a rotation on the first machine, a new machine takes every epoch and reads old and new messages" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json" 2>/dev/null || true)"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  local waited=0
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$waited" -lt 60 ]; do
    waited=$((waited + 1))
    bash "$SCRIPTS/remote.sh" escrow-sync testteam >/dev/null 2>&1 || true
    read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 2 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  lacks "$output" "refusing to import"
  has "$output" "this machine holds the key for its current epoch"
  [ "$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | wc -l | tr -d ' ')" = 2 ]
  stop_engine cloned
  # Installing the same bundle again, with a later epoch current, is a no-op.
  cfgfile="$TEST_SKILL_DIR/teams/cloned/config.json"
  second="$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | grep -v "^$(jq -r '.remote_key.current.key_id' "$cfgfile").key$" | head -1)"
  second_recipient="$(age-keygen -y "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$second")"
  jq --arg k "${second%.key}" --arg r "$second_recipient" '.remote_key.current.key_id=$k | .remote_key.current.recipient=$r' "$cfgfile" > "$cfgfile.new"
  mv "$cfgfile.new" "$cfgfile"
  run bash "$SCRIPTS/remote.sh" escrow-install cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  # A key id already held for a different key is never overwritten.
  later="$(ls -t "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | head -1)"
  cfgkey="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")"
  [ "$later.x" != "$cfgkey.key.x" ] || later="$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | grep -v "^$cfgkey.key$" | head -1)"
  cp "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$cfgkey.key" "$BATS_TEST_TMPDIR/other.key"
  other="$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | grep -v "^$cfgkey.key$" | head -1)"
  cp "$BATS_TEST_TMPDIR/other.key" "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$other"
  run bash "$SCRIPTS/remote.sh" escrow-install cloned
  has "$output" "already held for a different key"
}

@test "escrow pull: a bundle whose chain link is not the previous epoch's digest installs nothing after the first epoch" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_ESCROW_TAMPER=chain
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  local waited=0
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$waited" -lt 60 ]; do
    waited=$((waited + 1))
    bash "$SCRIPTS/remote.sh" escrow-sync testteam >/dev/null 2>&1 || true
    read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  has "$output" "its key could not be installed from the server"
  lacks "$output" "holds the key for its current epoch"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
  [ "$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" 2>/dev/null | wc -l | tr -d ' ')" = 0 ]
}

@test "escrow pull: a digest the server reports that is not the bundle's installs nothing" {
  skip_if_no_age
  second_machine_pull MOCK_ESCROW_BUNDLE_DIGEST=wrong
  has "$output" "the key bundle's snapshot digest differs from the one the server reported; nothing was installed"
  has "$output" "escrow-install 'cloned'"
  [ -z "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" ] || [ -z "$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys")" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "escrow pull: a bundle whose private key is not the epoch's installs nothing" {
  skip_if_no_age
  second_machine_pull MOCK_ESCROW_TAMPER=identity
  has "$output" "its key could not be installed from the server"
  lacks "$output" "holds the key for its current epoch"
  has "$output" "This team is local but locked."
  [ -z "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
}

@test "escrow pull: a server that holds no key for the team says so and installs nothing" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_CIPHER_PROFILE=age-v1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  has "$output" "(the server holds no copy of it)"
  [ -z "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
  # The key part opens with the next step, not with the bare "no key" line
  lacks "$output" "the server holds no key for this team yet; nothing was installed."
  [ "$(printf '%s\n' "$output" | grep -m1 '^agmsg: .*key')" = "agmsg: the team was pulled; its key is not on this computer yet (the server holds no copy of it), and sync starts once the key is installed." ]
  # A team that keeps its own key never has one on the server: a normal first pull of
  # such a team, so it reads as the next step, not as a failure, and names the
  # self-hosted route (a handoff file) since this server is not agmsg cloud.
  has "$output" "its key is not on this computer yet (the server holds no copy of it), and sync starts once the key is installed."
  lacks "$output" "its key could not be installed from the server"
  has "$output" "key.sh' handoff 'cloned' --out <file>"
  has "$output" "unlock 'cloned' --bundle <file> --confirm-digest <sha256>"
  has "$output" "escrow-install 'cloned'"
  lacks "$output" "agmsg-cloud"
  # the state line stays; the older unlock route is not printed a second time
  has "$output" "This team is local but locked."
  lacks "$output" "Unlock it with the secret handoff bundle you were given:"
}

@test "escrow pull: on agmsg cloud a team with no key on the server names the agmsg-cloud steps" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_CIPHER_PROFILE=age-v1
  # agmsg cloud's CLI on this computer holds a credential for this server
  mkdir -p "$BATS_TEST_TMPDIR/cloud-home"
  jq -n --arg e "$ENDPOINT" '{credentials: {x: {endpoint: $e}}}' > "$BATS_TEST_TMPDIR/cloud-home/credentials.json"
  run env AGMSG_CLOUD_HOME="$BATS_TEST_TMPDIR/cloud-home" bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  has "$output" "its key is not on this computer yet (the server holds no copy of it), and sync starts once the key is installed."
  has "$output" "agmsg-cloud login, then agmsg-cloud sync 'cloned'"
  has "$output" "agmsg-cloud approve 'cloned', and compare the eight digits"
  lacks "$output" "agmsg-cloud request"
  lacks "$output" "agmsg-cloud fetch"
  lacks "$output" "key.sh' handoff"
  # the handoff-file route stays available on agmsg cloud too
  has "$output" "Unlock it with the secret handoff bundle you were given:"
  has "$output" "unlock 'cloned' --bundle <file> --confirm-digest <sha256>"
  [ -z "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
}

@test "escrow install: with no key on the server it names the route; fetch keeps the reason alone" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_CIPHER_PROFILE=age-v1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  run bash "$SCRIPTS/remote.sh" escrow-install cloned
  [ "$status" -eq 1 ]
  has "$output" "the server holds no key for this team yet; nothing was installed."
  has "$output" "key.sh' handoff 'cloned' --out <file>"
  run env AGMSG_ESCROW_INSTALL_REASON_ONLY=1 bash "$SCRIPTS/remote.sh" escrow-install cloned
  [ "$status" -eq 1 ]
  [ "$(printf '%s\n' "$output" | tail -n 1)" = "agmsg: the server holds no key for this team yet; nothing was installed." ]
}

@test "escrow pull: a pull that is not by device approval never asks the server for a key" {
  start_mock MOCK_FEATURES=key-escrow MOCK_TEAM_CIPHER_PROFILE=age-v1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.codes')" = 0 ]
}

@test "escrow connect: the server is asked once, so a later failing probe cannot turn a listed escrow into a plain team" {
  skip_if_no_age
  # Every health answer after the first is a 503. Two probes would find escrow
  # on the first and "not offered" on the second.
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_HEALTH_FAIL_AFTER=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.curl_health_gets')" = 1 ]
  stop_engine testteam
}

@test "escrow connect: a repeat of epoch 1 with the same key id but another public key is not the same key" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_ESCROW_EXISTS=samekey_otherrecipient
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "the server already holds a different key for this team's first epoch"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "escrow connect: an answer to the team key that is not the expected one is a failure" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_ESCROW_EXISTS=empty
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 1 ]
  has "$output" "the server's answer to the team key was not the expected one"
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

# A PATH with everything the machine has except age and age-keygen.
path_without_age() {
  local dir="$BATS_TEST_TMPDIR/noage" d f name
  mkdir -p "$dir"
  local old_ifs="$IFS"; IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      name="${f##*/}"
      case "$name" in age|age-keygen) continue ;; esac
      [ -e "$dir/$name" ] || ln -s "$f" "$dir/$name" 2>/dev/null || true
    done
  done
  IFS="$old_ifs"
  printf '%s' "$dir"
}

# A new user never installs age: with age and age-keygen missing from PATH the same operations run
# through the bundled age (scripts/internal/age-lib.mjs), and the files are the same format.
@test "escrow connect without age on PATH: the bundled age makes the key, epoch 1 is sent, nothing is asked of the user" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  local nopath; nopath="$(path_without_age)"
  PATH="$nopath" run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "brew install age"
  lacks "$output" "missing: age"
  lacks "$output" "AGE-SECRET-KEY"
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  # the key it made is a real age identity: the age program derives the same recipient from it
  local key_id; key_id="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ "$(age-keygen -y "$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$key_id.key")" = \
    "$(jq -r '.remote_key.current.recipient' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  stop_engine testteam
}

@test "escrow pull without age on PATH: the bundle is opened with the bundled age and the team unlocks" {
  skip_if_no_age
  local nopath; nopath="$(path_without_age)"
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  PATH="$nopath" run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  PATH="$nopath" run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  [ "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")" = \
    "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  stop_engine cloned
}

@test "escrow pull: a team keyed with the age program opens on a machine without it, to the same identity" {
  skip_if_no_age
  local nopath; nopath="$(path_without_age)"
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  PATH="$nopath" run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  # the key the bundled age installed is the same identity the age program made
  local key_id; key_id="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ "$(grep '^AGE-SECRET-KEY-' "$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$key_id.key")" = \
    "$(grep '^AGE-SECRET-KEY-' "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$key_id.key")" ]
}

@test "escrow device key: concurrent first creations end with one key on disk and the same public key for all" {
  skip_if_no_age
  local i pid pids=() dir="$BATS_TEST_TMPDIR/install"
  mkdir -p "$dir"
  for i in 1 2 3 4 5 6 7 8; do
    ( AGMSG_INSTALL_DIR="$dir" node "$SCRIPTS/internal/device-token.mjs" keys > "$BATS_TEST_TMPDIR/r$i" 2>/dev/null ) 3>&- &
    pids+=("$!")
  done
  # A bare wait also waits for Bats' own per-test timeout watchdog.
  for pid in "${pids[@]}"; do wait "$pid"; done
  [ "$(cat "$BATS_TEST_TMPDIR"/r? | sort -u | wc -l | tr -d ' ')" = 1 ]
  [ "$(jq -r '.device_recipient' "$BATS_TEST_TMPDIR/r1")" = "$(age-keygen -y "$dir/run/device/age.key")" ]
  [ "$(find "$dir/run/device" -maxdepth 1 -name '*.key' | wc -l | tr -d ' ')" = 2 ]
  [ -z "$(find "$dir/run/device" -maxdepth 1 -name '.stage.*')" ]
}

@test "escrow scratch: no name is chosen first and written later, and the device keys are made by the one module" {
  # The opened bundle and the device key are written into directories this code
  # made itself. A name picked with `mktemp -u` could be taken by someone else
  # before the write, and a failed write would then delete their file.
  if grep -q 'mktemp -u' "$SCRIPTS/remote.sh"; then return 1; fi
  # And the key bundle's output file is a fixed child of a private directory,
  # for the install and for the pull's key-first step alike.
  grep -q -- '"\$opened_dir/bundle"' "$SCRIPTS/remote.sh"
  grep -q -- '"\$key_dir/bundle"' "$SCRIPTS/remote.sh"
}

@test "escrow sync: sending the newest epoch again is a repeat, not a second epoch" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = 2 ]
}

@test "escrow sync: a team with its own key sends nothing, because the server never held a copy" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/key.sh" generate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = 0 ]
}

@test "escrow sync --fetch: a team connected with --e2ee exits 11, since the server never held its key" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --e2ee --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = age-v1 ]
  before="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam --fetch
  [ "$status" -eq 11 ]
  [ "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$before" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = 0 ]
}

@test "escrow sync --fetch: with no newer epoch on the server it installs nothing and exits 0 so the engine asks again" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  before="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam --fetch
  [ "$status" -eq 0 ]
  lacks "$output" "installing the new key"
  [ "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "$before" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" -ge 1 ]
}

@test "escrow sync: a team that was not joined by device approval is left alone, and an unknown option is refused" {
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  # No approval is not evidence of own-key intent: the newer key could not be checked.
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam --fetch
  [ "$status" -eq 1 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam --nonsense
  [ "$status" -eq 1 ]
  has "$output" "unknown escrow-sync option"
}

# A binding whose endpoint was changed to a plain-http address outside the
# allowlist since it was recorded (the same case #2067 covers for sync start):
# escrow-publish, escrow-sync and escrow-install each read the endpoint
# straight out of the binding, so each must refuse it the same way, before
# any request. 0.0.0.0 on the mock's OWN port, not an unrelated address: it
# is refused by validateEndpoint exactly like an internet host, but still
# reaches the same listening mock, so a guard that let the request through
# would be caught by the "no counter moved" assertions below, not hidden by
# the endpoint simply being unreachable either way.
plaintext_binding_endpoint() {
  local team="$1" port
  port="$(cat "$TEST_SKILL_DIR/server.port")"
  # the device this install holds for the server stays approved for the moved address
  jq --arg o "http://0.0.0.0:$port" --arg f "http://127.0.0.1:$port" '.devices[$o] = .devices[$f]' \
    "$TEST_SKILL_DIR/run/device/device.json" > "$TEST_SKILL_DIR/run/device/device.json.tmp"
  mv "$TEST_SKILL_DIR/run/device/device.json.tmp" "$TEST_SKILL_DIR/run/device/device.json"
  jq ".remote_binding.endpoint = \"http://0.0.0.0:$port\"" \
    "$TEST_SKILL_DIR/teams/$team/config.json" > "$TEST_SKILL_DIR/teams/$team/config.json.tmp"
  mv "$TEST_SKILL_DIR/teams/$team/config.json.tmp" "$TEST_SKILL_DIR/teams/$team/config.json"
}

@test "escrow publish: a binding endpoint outside the allowlist is refused before any request" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')"
  plaintext_binding_endpoint testteam
  run bash "$SCRIPTS/remote.sh" escrow-publish testteam
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = "$before" ]
}

@test "escrow sync: a binding endpoint outside the allowlist is refused before any request, with and without --fetch" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  bundle_gets_before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')"
  epoch_posts_before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')"
  plaintext_binding_endpoint testteam
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam --fetch
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = "$bundle_gets_before" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_posts')" = "$epoch_posts_before" ]
}

@test "escrow install: a binding endpoint outside the allowlist is refused before any request" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  before="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')"
  plaintext_binding_endpoint testteam
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" = "$before" ]
}

@test "key rotate: on a device-approved team it says the key reaches the server, and still shows the manual way" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  has "$output" "the new key is sent to it once this rotation is confirmed"
  has "$output" "carry the new key by hand"
  lacks "$output" "AGE-SECRET-KEY"
}

@test "escrow: no external command is ever started with the team's private key in its arguments" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  spy="$BATS_TEST_TMPDIR/spy"
  mkdir -p "$spy"
  for tool in sqlite3 node curl age age-keygen python3 sed grep cat; do
    real="$(command -v "$tool")" || continue
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %s/argv.log\nexec %s "$@"\n' "$BATS_TEST_TMPDIR" "$real" > "$spy/$tool"
    chmod +x "$spy/$tool"
  done
  run env PATH="$spy:$PATH" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run env PATH="$spy:$PATH" bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ -s "$BATS_TEST_TMPDIR/argv.log" ]
  if grep -q 'AGE-SECRET-KEY-' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  if grep -q 'mocksecret' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  # the access token is never an argument of any command, and no command prints it
  if grep -q 'mocktok' "$BATS_TEST_TMPDIR/argv.log"; then return 1; fi
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.issued')" -ge 1 ]
  lacks "$output" "mocktok"
}

# Sends the epochs a server lacks, oldest first, and a run that stopped part way
# is finished by running it again. remote.sh is sourced and the calls that touch
# the network or the key chain are replaced by recorders.
@test "escrow publish: epochs go to the server in order from its next one, and a rerun after a failure sends only what is missing" {
  run bash -c '
    . "'"$SCRIPTS"'/remote.sh" 2>/dev/null
    SENT="'"$BATS_TEST_TMPDIR"'/sent"; : > "$SENT"
    # From epoch 2 on the publish first asks which body form the server takes (the v2 probe of
    # remote-sync.sh); this team is not connected, so a stand-in answers it v1 (an account with no key).
    mkdir -p "'"$BATS_TEST_TMPDIR"'/probe"
    printf "#!/bin/bash\necho v1\n" > "'"$BATS_TEST_TMPDIR"'/probe/remote-sync.sh"
    SCRIPT_DIR="'"$BATS_TEST_TMPDIR"'/probe"
    _remote_escrow_local_epoch() { echo 3; }
    _remote_escrow_register_device() { return 0; }
    _remote_escrow_query_epoch() { _REMOTE_ESCROW_EPOCH="$(cat "'"$BATS_TEST_TMPDIR"'/server_epoch")"; }
    _remote_escrow_send_epoch() {
      # the server needs epoch N-1 before N, and the first send of epoch 3 fails
      local have; have="$(cat "'"$BATS_TEST_TMPDIR"'/server_epoch")"
      [ "$4" -eq $((have + 1)) ] || { echo "out of order: $4 after $have" >&2; return 1; }
      if [ "$4" -eq 3 ] && [ ! -f "'"$BATS_TEST_TMPDIR"'/failed" ]; then : > "'"$BATS_TEST_TMPDIR"'/failed"; return 1; fi
      echo "$4" >> "$SENT"; echo "$4" > "'"$BATS_TEST_TMPDIR"'/server_epoch"
    }
    echo 1 > "'"$BATS_TEST_TMPDIR"'/server_epoch"
    _remote_escrow_publish_epoch team cfg http://o http://o/t/s team-id && echo "first run ok" || echo "first run stopped"
    _remote_escrow_publish_epoch team cfg http://o http://o/t/s team-id && echo "second run ok"
    tr "\n" " " < "$SENT"; echo
  '
  [ "$status" -eq 0 ]
  has "$output" "first run stopped"
  has "$output" "second run ok"
  has "$output" "2 3 "
}

@test "escrow publish: when the server takes the v2 body, the own bundle is refreshed once before the first epoch is sent, then epochs go in order" {
  run bash -c '
    . "'"$SCRIPTS"'/remote.sh" 2>/dev/null
    # One log for every event, so the order itself is what is checked.
    EVENTS="'"$BATS_TEST_TMPDIR"'/events"; : > "$EVENTS"
    # From epoch 2 on the publish first asks which body form the server takes (the v2 probe of
    # remote-sync.sh); this team is not connected, so a stand-in answers it v2 (an account with a key).
    mkdir -p "'"$BATS_TEST_TMPDIR"'/probe"
    printf "#!/bin/bash\necho v2\n" > "'"$BATS_TEST_TMPDIR"'/probe/remote-sync.sh"
    SCRIPT_DIR="'"$BATS_TEST_TMPDIR"'/probe"
    _remote_escrow_install_bundle() { echo refresh >> "$EVENTS"; return 0; }
    _remote_escrow_local_epoch() { echo 3; }
    _remote_escrow_register_device() { return 0; }
    _remote_escrow_query_epoch() { _REMOTE_ESCROW_EPOCH="$(cat "'"$BATS_TEST_TMPDIR"'/server_epoch")"; }
    _remote_escrow_send_epoch() {
      # the server needs epoch N-1 before N
      local have; have="$(cat "'"$BATS_TEST_TMPDIR"'/server_epoch")"
      [ "$4" -eq $((have + 1)) ] || { echo "out of order: $4 after $have" >&2; return 1; }
      echo "send-$4" >> "$EVENTS"; echo "$4" > "'"$BATS_TEST_TMPDIR"'/server_epoch"
    }
    echo 1 > "'"$BATS_TEST_TMPDIR"'/server_epoch"
    _remote_escrow_publish_epoch team cfg http://o http://o/t/s team-id && echo "run ok"
    echo "events: $(tr "\n" "," < "$EVENTS")"
  '
  [ "$status" -eq 0 ]
  has "$output" "run ok"
  # The whole last line, not a part of it: one refresh up front, then each epoch once, nothing after.
  [ "${lines[${#lines[@]}-1]}" = "events: refresh,send-2,send-3," ]
}

LIMIT_TEXT='This org is at its terminal limit: 0 of 0 terminals on the free plan. No terminal was added. Open Billing in your agmsg cloud console (localhost:15180) to move to a plan that allows more.'

# limit_refusal_on <route> <connect|pull>: the server answers that one route with a 403 that states a limit.
limit_refusal_on() {
  skip_if_no_age
  if [ "$2" = pull ]; then
    tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
    start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
      MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_LIMIT_ROUTE="$1" MOCK_LIMIT_SHAPE=flat MOCK_LIMIT_MESSAGE="$LIMIT_TEXT"
    run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  else
    start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_LIMIT_ROUTE="$1" MOCK_LIMIT_SHAPE=flat MOCK_LIMIT_MESSAGE="$LIMIT_TEXT"
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  fi
  stop_engine testteam
  stop_engine cloned
  has "$output" "agmsg: $LIMIT_TEXT"
  has "$output" "HTTP 403"
}

@test "escrow: a limit refusal on /v1/keys/epochs prints the server's message exactly" {
  limit_refusal_on key-epochs connect
}

@test "escrow: a limit refusal on /v1/keys/bundle prints the server's message exactly" {
  limit_refusal_on key-bundle pull
}

# -- fetch: a team that holds no key yet takes it from the server -------------------

# A device team pulled in fetch mode before any key is on the server: it is
# local but locked, and no engine runs.
pull_fetch_team_before_key() {
  # the team the key will be published for: testteam's id, so the key fits the pulled team
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1 \
    MOCK_PULL_TEAM_ID="$tid" "$@"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync fetch cloned
  [ "$status" -eq 0 ]
  [ -z "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/cloned/config.json")" = age-v1 ]
  [ "$(sed -n 1p "$TEST_SKILL_DIR/run/remote-sync.cloned.mode")" = fetch ]
}

# Another machine of the team puts the key on the server (here: a connect of a
# team of this install, which publishes epoch 1 sealed to the registered device).
publish_key_from_elsewhere() {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
}

# A bash that records the remote.sh subcommands it is asked to run, so a test can
# count what a command started. Everything else runs as usual.
shim_bash_log() {
  local real; real="$(command -v bash)"
  mkdir -p "$BATS_TEST_TMPDIR/shim"
  : > "$BATS_TEST_TMPDIR/subcommands.log"
  cat > "$BATS_TEST_TMPDIR/shim/bash" <<SHIM
#!$real
case "\$*" in
  *remote.sh*escrow-install*) echo escrow-install >> "$BATS_TEST_TMPDIR/subcommands.log" ;;
  *remote.sh*escrow-sync*) echo escrow-sync >> "$BATS_TEST_TMPDIR/subcommands.log" ;;
esac
exec $real "\$@"
SHIM
  chmod +x "$BATS_TEST_TMPDIR/shim/bash"
  PATH="$BATS_TEST_TMPDIR/shim:$PATH"
}

count_subcommand() { grep -cx "$1" "$BATS_TEST_TMPDIR/subcommands.log" || true; }

@test "escrow fetch: a team pulled before any key was on the server unlocks on the next fetch, with no user step" {
  skip_if_no_age
  pull_fetch_team_before_key
  publish_key_from_elsewhere
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 0 ]
  lacks "$output" "no team key on this machine yet"
  lacks "$output" "AGE-SECRET-KEY"
  kid="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")"
  [ -n "$kid" ]
  [ "$kid" = "$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")" ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$kid.key" ]
  # fetch mode runs no engine: the install started none
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" ]
  [ -z "$(ls -d "${TMPDIR:-/tmp}"/agmsg-pull-key.* 2>/dev/null || true)" ]
}

@test "escrow fetch: with no key on the server it fails with the reason and changes nothing, and the next fetch tries again" {
  skip_if_no_age
  pull_fetch_team_before_key
  before="$(cat "$TEST_SKILL_DIR/teams/cloned/config.json")"
  run bash "$SCRIPTS/remote.sh" fetch cloned
  # 12 is "no sync configuration yet": the supervisor reads it as awaiting_unlock
  [ "$status" -eq 12 ]
  has "$output" "no team key on this machine yet ("
  has "$output" "the server holds no key for this team yet"
  has "$output" "it is tried again at the next fetch"
  [ "$(cat "$TEST_SKILL_DIR/teams/cloned/config.json")" = "$before" ]
  [ -z "$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" 2>/dev/null || true)" ]
  gets="$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')"
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 12 ]
  has "$output" "no team key on this machine yet ("
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.bundle_gets')" -gt "$gets" ]
  # and once the key is there, the very next fetch takes it
  publish_key_from_elsewhere
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 0 ]
  [ -n "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/cloned/config.json")" ]
}

@test "escrow fetch: a team that holds its key keeps the old path and never runs escrow-install" {
  skip_if_no_age
  pull_fetch_team_before_key
  publish_key_from_elsewhere
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 0 ]
  # the key is held now: from here on fetch only asks for newer epochs
  shim_bash_log
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 0 ]
  [ "$(count_subcommand escrow-install)" = 0 ]
  [ "$(count_subcommand escrow-sync)" = 1 ]
}

@test "escrow fetch: a key id in the config whose key file is gone is fetched again, and --no-keys touches neither path" {
  skip_if_no_age
  pull_fetch_team_before_key
  publish_key_from_elsewhere
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$status" -eq 0 ]
  kid="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/cloned/config.json")"
  shim_bash_log
  run bash "$SCRIPTS/remote.sh" fetch cloned --no-keys
  [ "$(count_subcommand escrow-install)" = 0 ]
  [ "$(count_subcommand escrow-sync)" = 0 ]
  rm -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$kid.key"
  run bash "$SCRIPTS/remote.sh" fetch cloned
  [ "$(count_subcommand escrow-install)" = 1 ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys/$kid.key" ]
  [ "$status" -eq 0 ]
}

@test "escrow fetch: a team that is not age-v1 never runs escrow-install" {
  start_mock MOCK_FEATURES=device-approval MOCK_TEAM_CIPHER_PROFILE=none MOCK_PULL_TEAM_ID="$PULL_TEAM_ID" MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch plain
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile // "none"' "$TEST_SKILL_DIR/teams/plain/config.json")" != age-v1 ]
  shim_bash_log
  run bash "$SCRIPTS/remote.sh" fetch plain
  [ "$(count_subcommand escrow-install)" = 0 ]
}

@test "escrow sync: a 429 from the key route hands the server's wait to the engine that schedules the next try" {
  skip_if_no_age
  # The connect's own publish passes; the later one is limited, with the cloud's header-only shape and
  # a wait of 600 s, which the engine must not undercut.
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_RATE_LIMIT_PATHS=/v1/keys/epochs MOCK_RATE_LIMIT_SKIP=1 \
    MOCK_RATE_LIMIT_HEADER_ONLY=1 MOCK_RATE_LIMIT_RETRY_AFTER=600
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash -c 'bash "$1/remote.sh" escrow-sync testteam 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  [ "$output" = "retry-after 600" ]
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash -c 'bash "$1/remote.sh" escrow-sync testteam 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  has "$output" "escrow-result 429 rate_limited"
  has "$output" "retry-after 600"
}

@test "escrow sync: a failure with no wait named prints no wait line" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_RATE_LIMIT_PATHS=/v1/keys/epochs MOCK_RATE_LIMIT_SKIP=1 \
    MOCK_RATE_LIMIT_BARE=1 MOCK_RATE_LIMIT_NO_WAIT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash -c 'bash "$1/remote.sh" escrow-sync testteam 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash -c 'bash "$1/remote.sh" escrow-sync testteam 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  has "$output" "escrow-result 429 -"
  lacks "$output" "retry-after"
}

@test "escrow sync: a 429 on the epoch query (GET keys/bundle) hands the server's wait to the engine too" {
  skip_if_no_age
  # The routes the connect uses pass (SKIP); the sync's own epoch query is limited, header only, 600 s.
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_RATE_LIMIT_PATHS=/v1/keys/bundle MOCK_RATE_LIMIT_SKIP=1 \
    MOCK_RATE_LIMIT_HEADER_ONLY=1 MOCK_RATE_LIMIT_RETRY_AFTER=600
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash -c 'bash "$1/remote.sh" escrow-sync testteam 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  [ "$output" = "retry-after 600" ]
  # The --fetch form asks the same question and says the same.
  run bash -c 'bash "$1/remote.sh" escrow-sync testteam --fetch 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  [ "$output" = "retry-after 600" ]
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=0 bash -c 'bash "$1/remote.sh" escrow-sync testteam --fetch 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 1 ]
  has "$output" "escrow-result 429 -"
  has "$output" "retry-after 600"
}

# --encrypted-only: the team is never registered with cipher none.


team_stays_unregistered() {
  [ "$(jq -r '.remote_binding.endpoint // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  [ "$(jq -r '.remote_binding.cipher_profile // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
}

@test "encrypted-only: escrow listed -> the team is registered as age-v1" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 1 ]
  stop_engine testteam
}

@test "encrypted-only: a team that connects with its own key sends e2ee_team_ids in the code request" {
  start_mock MOCK_FEATURES=device-approval,e2ee-team-flag
  jq '.remote_key = {current: {key_id: "k-own-key"}}' "$TEST_SKILL_DIR/teams/testteam/config.json" > "$TEST_SKILL_DIR/cfg.tmp" && mv "$TEST_SKILL_DIR/cfg.tmp" "$TEST_SKILL_DIR/teams/testteam/config.json"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam >/dev/null 2>&1 || true
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.last_code_body.e2ee_team_ids | length')" = 1 ]
}

@test "plain connect of a team that already keeps its own key sends that team in e2ee_team_ids, not an empty list" {
  start_mock MOCK_FEATURES=device-approval,key-escrow,e2ee-team-flag
  jq '.remote_key = {current: {key_id: "k-own-key"}}' "$TEST_SKILL_DIR/teams/testteam/config.json" > "$TEST_SKILL_DIR/cfg.tmp" && mv "$TEST_SKILL_DIR/cfg.tmp" "$TEST_SKILL_DIR/teams/testteam/config.json"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam >/dev/null 2>&1 || true
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.last_code_body.e2ee_team_ids | length')" = 1 ]
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.last_code_body.e2ee_team_ids[0] == .last_code_body.team_ids[0]')" = true ]
}

@test "encrypted-only: escrow not listed -> stops before any registration, nothing stored as plain" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -ne 0 ]
  has "$output" "--encrypted-only"
  has "$output" "key escrow"
  has "$output" "connect --endpoint"
  has "$output" "--e2ee"
  team_stays_unregistered
  [ "$(curl -sS "$ENDPOINT/_test/device-state" | jq -r '.last_code_body // empty')" = "" ]
  [ "$(curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages | length')" = 0 ]
}

@test "encrypted-only: a server with no device approval and no escrow stops the same way" {
  start_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -ne 0 ]
  has "$output" "--e2ee"
  team_stays_unregistered
}

@test "encrypted-only: escrow dropped between the capability read and the registration stops, nothing stored" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_ESCROW_LISTED_HEALTH_CALLS=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -ne 0 ]
  has "$output" "stopped offering"
  has "$output" "--e2ee"
  # the approval had completed before the server dropped escrow: it is kept, and the text says so
  has "$output" "approval on the server was already completed and is kept"
  [ "$(curl -sS "$ENDPOINT/_test/authz-state" | jq -r '.approved')" = true ]
  [ -n "$(saved_approvals)" ]
  team_stays_unregistered
  [ ! -e "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" ]
  [ "$(jq -r '.remote_key.current.key_id // empty' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "" ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
}

@test "encrypted-only: a record of an unfinished connect for another address stops with the command" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  start_second_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT2" --encrypted-only testteam
  [ "$status" -ne 0 ]
  has "$output" "recorded for another address"
  has "$output" "connect --endpoint"
  has "$output" "--encrypted-only"
  [ "$(curl -sS "$ENDPOINT2/_test/escrow-state" | jq -r '.epoch_count')" = 0 ]
}

@test "encrypted-only: an unreadable record stops with its recovery" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  printf 'garbage\n' > "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -ne 0 ]
  has "$output" "cannot be read; nothing was sent"
  has "$output" "--e2ee"
}

@test "encrypted-only: a team with its own key and no escrow is registered with that key (age-v1)" {
  skip_if_no_age
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/key.sh" generate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "age-v1" ]
  stop_engine testteam
}

@test "encrypted-only and --plain together are refused before any request" {
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only --plain testteam
  [ "$status" -ne 0 ]
  has "$output" "opposites"
  team_stays_unregistered
}

@test "without the option a plain connect to a server without escrow is unchanged (none)" {
  start_mock MOCK_FEATURES=device-approval
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "none" ]
  stop_engine testteam
}

@test "without the option a connect to a server with no device approval stays plain (none)" {
  start_mock
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(jq -r '.remote_binding.cipher_profile' "$TEST_SKILL_DIR/teams/testteam/config.json")" = "none" ]
  stop_engine testteam
}

@test "encrypted-only: remote.sh with no arguments lists the option in its connect usage line" {
  run bash "$SCRIPTS/remote.sh"
  [ "$status" -ne 0 ]
  has "$output" "  connect: remote.sh connect --endpoint <url> [--device-endpoint <url>] [--org <org_id>] [--e2ee|--plain] [--encrypted-only] [--with-history] [--sync fetch|engine] [--machine-name <name>] [--agent-name <name>] <team>"
}

@test "encrypted-only: connect --help prints the usage line with the option, exits 0, writes nothing" {
  before="$(find "$TEST_SKILL_DIR/run" 2>/dev/null | sort | md5sum)"
  run bash "$SCRIPTS/remote.sh" connect --help
  [ "$status" -eq 0 ]
  has "$output" "Usage: remote.sh connect --endpoint <url> [--device-endpoint <url>] [--org <org_id>] [--e2ee|--plain] [--encrypted-only] [--with-history]"
  [ "$(find "$TEST_SKILL_DIR/run" 2>/dev/null | sort | md5sum)" = "$before" ]
}

@test "encrypted-only: --help is answered only as the first argument, never as a value of another option" {
  run bash "$SCRIPTS/remote.sh" connect --agent-name --help --endpoint http://127.0.0.1:1 testteam
  lacks "$output" "Usage: remote.sh connect --endpoint <url> [--device-endpoint"
}

@test "encrypted-only: a record of an unfinished connect with no approved device here stops with a command that does not stop again" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  # same address, but the approval is gone
  command rm -f "$TEST_SKILL_DIR/run/device/device.json"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --encrypted-only testteam
  [ "$status" -ne 0 ]
  lacks "$output" "recorded for another address"
  has "$output" "--e2ee"
  has "$output" "no approved device"
}

@test "encrypted-only: the missing-team line lists the option too" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint http://127.0.0.1:1
  [ "$status" -ne 0 ]
  has "$output" "[--e2ee|--plain] [--encrypted-only] [--with-history]"
}

@test "key file: a rotation saves the new team key in the file, read back, with no loose device key" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  [ ! -e "$TEST_SKILL_DIR/run/device/age.key" ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  lacks "$output" "AGE-SECRET-KEY"
  run node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));const t=Object.values(d.teams)[0];process.stdout.write(String(t?Object.keys(t.keys).length:0))' "$AGMSG_KEY_FILE"
  [ "$output" -ge 1 ]
  [ ! -e "$TEST_SKILL_DIR/run/device/age.key" ]
}

@test "key file: a rotation stops, announcing nothing, when the file cannot take the new key" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  chmod 500 "$BATS_TEST_TMPDIR/keys"
  run bash "$SCRIPTS/key.sh" rotate testteam
  chmod 700 "$BATS_TEST_TMPDIR/keys"
  [ "$status" -ne 0 ]
  has "$output" "was not saved in the key file"
  lacks "$output" "Generated replacement key"
}

@test "key file: escrow-install opens the bundle with the key file's device key and saves the team key as a service key" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -eq 0 ]
  lacks "$output" "AGE-SECRET-KEY"
  [ ! -e "$TEST_SKILL_DIR/run/device/age.key" ]
  run node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));const t=Object.values(d.teams)[0];process.stdout.write(t?t.kind:"none")' "$AGMSG_KEY_FILE"
  [ "$output" = "service-key" ]
  [ "$(ls "$TEST_SKILL_DIR/run" | grep -c 'escrow-key')" -eq 0 ]
}

@test "deliver: a team whose key is a service key in the key file brings its own id up" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -eq 0 ]
  run node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(Object.values(d.teams)[0].kind)' "$AGMSG_KEY_FILE"
  [ "$output" = "service-key" ]
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  local id; id="$(storage_send testteam alice alice "service key message")"
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 10
  [ "${output#'{"type":"delivered","id":"'"$id"'","server_seq":'}" != "$output" ]
}

@test "key file: the private copy of the device key is gone after a failed open and after an interrupt, and no key is printed" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  local scratch="$BATS_TEST_TMPDIR/scratch"
  mkdir -p "$scratch"

  # A device key the opener cannot use: the open fails and nothing is left behind.
  local good_file="$BATS_TEST_TMPDIR/good.json"
  cp "$AGMSG_KEY_FILE" "$good_file"
  run env TMPDIR="$scratch" bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -eq 0 ]
  [ "$(ls "$TEST_SKILL_DIR/run" | grep -c 'escrow-key')" -eq 0 ]

  # An interrupt while the opener runs: the opener of this test's own install copy waits.
  printf '#!/bin/bash\nif [ "$1" = escrow-open-bundle ]; then ls "$TEST_SKILL_DIR/run" > "$TEST_SKILL_DIR/seen"; sleep 30; fi\nexit 0\n' > "$SCRIPTS/remote-sync.sh"
  set -m
  bash "$SCRIPTS/remote.sh" escrow-install testteam > "$BATS_TEST_TMPDIR/out.txt" 2>&1 &
  local pid=$!
  local n=0
  while [ ! -e "$TEST_SKILL_DIR/seen" ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$TEST_SKILL_DIR/seen" ]
  [ "$(grep -c 'escrow-key' "$TEST_SKILL_DIR/seen")" -eq 1 ]
  kill -TERM -- "-$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  set +m
  n=0
  while [ "$(ls "$TEST_SKILL_DIR/run" | grep -c 'escrow-key')" -ne 0 ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
  [ "$(ls "$TEST_SKILL_DIR/run" | grep -c 'escrow-key')" -eq 0 ]
  [ "$(grep -c 'AGE-SECRET-KEY' "$BATS_TEST_TMPDIR/out.txt")" -eq 0 ]
}


# --- what a connect leaves behind, and what a pull counts ----------------------

# A first computer with two messages written BEFORE it connects, and a second one that pulls the team.
# The server is the fixture, extended to hand back what was pushed to the pull fixture's team.
two_computers() {  # [connect args...]; sets tid, leaves the server up
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1
}

@test "connect by approval says how many earlier messages stay here, before it asks for approval" {
  skip_if_no_age
  bash "$SCRIPTS/send.sh" testteam alice alice "before-1" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice alice "before-2" >/dev/null
  two_computers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "2 earlier message(s) of this team stay on this computer and are not sent"
  has "$output" "run the same connect again with --with-history"
  # before the approval: the line comes ahead of the prompt that waits for it
  [ "$(printf '%s\n' "$output" | grep -n "earlier message" | head -1 | cut -d: -f1)" -lt "$(printf '%s\n' "$output" | grep -n "Waiting for approval" | head -1 | cut -d: -f1)" ]
  stop_engine testteam
}

@test "connect by approval under a caller that gives its own guidance says they stay, and names no command" {
  skip_if_no_age
  bash "$SCRIPTS/send.sh" testteam alice alice "before-1" >/dev/null
  two_computers
  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "1 earlier message(s) of this team stay on this computer and are not sent"
  lacks "$output" "--with-history"
  stop_engine testteam
}

@test "connect by approval says nothing about earlier messages when there are none, or with --with-history" {
  skip_if_no_age
  two_computers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "earlier message(s)"
  stop_engine testteam
  bash "$SCRIPTS/send.sh" testteam alice alice "before-1" >/dev/null
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --with-history testteam
  lacks "$output" "earlier message(s)"
  stop_engine testteam
}

@test "second computer: messages sent after connecting arrive, and the counts tell messages from roster records" {
  skip_if_no_age
  two_computers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  bash "$SCRIPTS/send.sh" testteam alice alice "after-connect-1" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice alice "after-connect-2" >/dev/null
  push_once; push_once
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  # the roster record is not a message: 2 messages, 1 roster record, in both lines
  has "$output" "imported 3 envelope(s) (2 message(s), 1 roster record(s))"
  has "$output" "(3 record(s) fetched and opened with the team key)."
  run bash "$SCRIPTS/history.sh" cloned alice
  has "$output" "after-connect-1"
  has "$output" "after-connect-2"
}

@test "second computer: a team connected from now has only roster records to bring, and the counts say 0 messages" {
  skip_if_no_age
  bash "$SCRIPTS/send.sh" testteam alice alice "before-1" >/dev/null
  two_computers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  push_once; push_once
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  has "$output" "imported 1 envelope(s) (0 message(s), 1 roster record(s))"
  lacks "$output" "1 message(s)"
  run bash "$SCRIPTS/history.sh" cloned alice
  lacks "$output" "before-1"
}

@test "second computer: messages sent before connecting arrive when the connect asked for history" {
  skip_if_no_age
  bash "$SCRIPTS/send.sh" testteam alice alice "before-1" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice alice "before-2" >/dev/null
  two_computers
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --with-history testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  push_once; push_once
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  has "$output" "(2 message(s), 1 roster record(s))"
  run bash "$SCRIPTS/history.sh" cloned alice
  has "$output" "before-1"
  has "$output" "before-2"
}

@test "key file: an old private key copy left by a killed run is removed at the next open, a recent one is kept" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  mkdir -p "$TEST_SKILL_DIR/run/escrow-key.OLD000" "$TEST_SKILL_DIR/run/escrow-key.NEW000"
  : > "$TEST_SKILL_DIR/run/escrow-key.OLD000/identity"
  : > "$TEST_SKILL_DIR/run/escrow-key.NEW000/identity"
  touch -t 202001010000 "$TEST_SKILL_DIR/run/escrow-key.OLD000"
  run bash "$SCRIPTS/remote.sh" escrow-install testteam
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/escrow-key.OLD000" ]
  [ -e "$TEST_SKILL_DIR/run/escrow-key.NEW000/identity" ]
}

@test "key file: the sweep of old key copies works under an install path with a space and leaves unrelated files alone" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  local spaced="$BATS_TEST_TMPDIR/John Doe"
  cp -R "$TEST_SKILL_DIR" "$spaced"
  mkdir -p "$BATS_TEST_TMPDIR/John" "$spaced/run/escrow-key.OLD000"
  : > "$BATS_TEST_TMPDIR/John/identity"
  : > "$spaced/run/escrow-key.OLD000/identity"
  touch -t 202001010000 "$spaced/run/escrow-key.OLD000"
  run bash "$spaced/scripts/remote.sh" escrow-install testteam
  [ ! -e "$spaced/run/escrow-key.OLD000" ]
  [ -e "$BATS_TEST_TMPDIR/John/identity" ]
}

@test "key file: the sweep of old key copies works under an install path with a newline and leaves unrelated files alone" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  export AGMSG_KEY_FILE="$BATS_TEST_TMPDIR/keys/agmsg-keys.json"
  run node "$SCRIPTS/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  local split="$BATS_TEST_TMPDIR/John
Doe"
  cp -R "$TEST_SKILL_DIR" "$split"
  mkdir -p "$BATS_TEST_TMPDIR/John" "$split/run/escrow-key.OLD000"
  : > "$BATS_TEST_TMPDIR/John/identity"
  : > "$split/run/escrow-key.OLD000/identity"
  touch -t 202001010000 "$split/run/escrow-key.OLD000"
  run bash "$split/scripts/remote.sh" escrow-install testteam
  [ ! -e "$split/run/escrow-key.OLD000" ]
  [ -e "$BATS_TEST_TMPDIR/John/identity" ]
}

# --- account key: the epoch is registered with a v2 body (no readable key) -----------------------

# account_server <devices_next_count> <change_after>: a server whose account has a key; prints nothing.
# Sets ACCT_IDENTITY (the account's identity) and DEV_IDENTITY (one live device's identity).
account_server() {
  local change_after="${1:-0}" ids
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from process.argv[1];
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity(), n = await jsGenerateIdentity();
    console.log([a.identity, a.recipient, d.identity, d.recipient, n.recipient].join(" "));' "$SCRIPTS/internal/age-lib.mjs" 2>/dev/null || true)"
  [ -n "$ids" ] || ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity(), n = await jsGenerateIdentity();
    console.log([a.identity, a.recipient, d.identity, d.recipient, n.recipient].join(" "));')"
  set -- $ids
  ACCT_IDENTITY="$1"; DEV_IDENTITY="$3"
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$2\",\"version\":3,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$4\",\"state\":\"ok\"}],\"change_after\":$change_after,\"devices_next\":[{\"device_id\":\"dev_one\",\"recipient\":\"$4\",\"state\":\"ok\"},{\"device_id\":\"dev_two\",\"recipient\":\"$5\",\"state\":\"ok\"}]}" >/dev/null
}

@test "account key: the first epoch is registered with a v2 body that holds no readable key, sealed to the account and the device" {
  skip_if_no_age
  account_server 0
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local posts
  posts="$(curl -sS "$ENDPOINT/_test/account-posts")"
  [ "$(printf '%s' "$posts" | jq '.posts | length')" -eq 1 ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0].v')" = 2 ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0] | has("identity")')" = false ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0].account.account_key_version')" = 3 ]
  [ "$(printf '%s' "$posts" | jq -c '.posts[0].account.epochs')" = "[1]" ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0].device_copies | length')" -eq 1 ]
  lacks "$posts" "AGE-SECRET-KEY"
  # The device's copy opens with the device's own identity to the handoff document the bundle route serves.
  printf '%s' "$posts" | jq -r '.posts[0].device_copies[0].sealed_b64' | base64 -d > "$BATS_TEST_TMPDIR/copy.age"
  printf '%s\n' "$DEV_IDENTITY" > "$BATS_TEST_TMPDIR/dev.key"
  run age --decrypt --identity "$BATS_TEST_TMPDIR/dev.key" "$BATS_TEST_TMPDIR/copy.age"
  [ "$status" -eq 0 ]
  has "$output" '"type":"agmsg_age_v1_handoff"'
}

@test "account key: a device list that moved is sealed again and sent once more, nothing shown" {
  skip_if_no_age
  account_server 1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "devices_changed"
  local posts
  posts="$(curl -sS "$ENDPOINT/_test/account-posts")"
  [ "$(printf '%s' "$posts" | jq '.posts | length')" -eq 2 ]
  [ "$(printf '%s' "$posts" | jq '.posts[0].device_copies | length')" -eq 1 ]
  [ "$(printf '%s' "$posts" | jq '.posts[1].device_copies | length')" -eq 2 ]
}

@test "account key: a second devices_changed is stated and the epoch is not registered" {
  skip_if_no_age
  account_server 2
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  has "$output" "list of computers changed twice"
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 2 ]
}

@test "account key: an account with no key yet (404 no_account_key) keeps the v1 body" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.last_epoch_body_keys | index("identity") != null')" = true ]
}

@test "account key: an older server with no account route (404 not_found) keeps the v1 body" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d '{"account_pub":"x","devices":[],"read":"absent"}' >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.last_epoch_body_keys | index("identity") != null')" = true ]
}

@test "account key: a new server whose account-key read fails is a stated stop and nothing is sent" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d '{"account_pub":"x","devices":[],"read":"fail"}' >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "nothing was sent"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" -eq 0 ]
}

@test "account key: a malformed 200 answer is a stated stop, not a v1 fallback" {
  skip_if_no_age
  account_server 0
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d '{"account_pub":"bad","devices":[]}' >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  has "$output" "nothing was sent"
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" -eq 0 ]
}

# connect with no account key (v1 registers epoch 1), then the account gets a key: a repeat send is v2.
account_after_connect() {
  local covers_less="$1" fail_reads="${2:-0}" ids
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity();
    console.log([a.recipient, d.recipient].join(" "));')"
  set -- $ids
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$1\",\"version\":2,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$2\",\"state\":\"ok\"}],\"covers_less\":$covers_less,\"fail_reads\":$fail_reads}" >/dev/null
}

@test "account key: copy_covers_less fetches this computer's own bundle once and sends again, nothing shown" {
  skip_if_no_age
  account_after_connect 1
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  lacks "$output" "copy_covers_less"
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 2 ]
}

@test "account key: a second copy_covers_less is stated and the epoch stays on this computer" {
  skip_if_no_age
  account_after_connect 2
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -ne 0 ]
  has "$output" "still holds more of this team's key history"
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 2 ]
}

# A rotation the next escrow-sync has to register, set up without a running engine: the connect
# starts no engine (--sync fetch), the rotation is sent by one explicit round, and the key snapshot
# is waited for (with a limit) until it holds epoch 2. Only then is the account given its key and
# the fault armed, so the engine can neither answer the armed fault nor race the rotation.
account_after_rotation() {
  local fail_reads="${1:-0}" ids snap i epoch=""
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  push_once
  snap="$BATS_TEST_TMPDIR/snapshot.json"
  for i in $(seq 1 100); do
    rm -f "$snap"
    bash "$SCRIPTS/remote-sync.sh" export-age-snapshot --team testteam --out "$snap" >/dev/null 2>&1 || true
    epoch="$(jq -r '.history[-1].epoch_revision // empty' "$snap" 2>/dev/null || true)"
    [ "$epoch" = 1 ] && break
    sleep 0.2
  done
  [ "$epoch" = 1 ]
  if [ "${2:-0}" = 1 ]; then
    run bash "$SCRIPTS/remote.sh" escrow-sync testteam
    [ "$status" -eq 0 ]
  fi
  ids="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity();
    console.log([a.recipient, d.recipient].join(" "));')"
  set -- $ids
  ACCOUNT_ROTATION_SETUP="{\"account_pub\":\"$1\",\"version\":2,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$2\",\"state\":\"ok\"}],\"covers_less\":0,\"fail_reads\":$fail_reads}"
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "$ACCOUNT_ROTATION_SETUP" >/dev/null
}

start_escrow_daemon() {
  node "$BATS_TEST_DIRNAME/helpers/seed_daemon_install.mjs" "$TEST_SKILL_DIR"
  run bash "$SCRIPTS/daemon.sh" start
  [ "$status" -eq 0 ]
}

@test "account key: standalone confirmation leaves the same engine running and consumes private markers" {
  skip_if_no_age
  export MOCK_PULL_TEAM_ID="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  # Audit only these two private flags in this fixture's children, never the
  # child's environment or credentials. All work still uses the real engine.
  mv "$SCRIPTS/remote-sync.sh" "$SCRIPTS/remote-sync.actual.sh"
  cat > "$SCRIPTS/remote-sync.sh" <<'SH'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")" && pwd)"
printf '%s\t%s\t%s\n' "$1" "${AGMSG_ESCROW_ENGINE_CONFIRMATION-unset}" "${AGMSG_UNLOCK_BACKGROUND_CONFIRMATION-unset}" >> "$here/../marker-audit"
exec bash "$here/remote-sync.actual.sh" "$@"
SH
  chmod +x "$SCRIPTS/remote-sync.sh"
  account_after_rotation 0 1
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 2 ]
  export AGMSG_SYNC_TRUST_DIR="$TEST_SKILL_DIR/run/pulled-trust"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --sync fetch pulled-team
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  run bash "$SCRIPTS/remote.sh" sync-mode pulled-team engine
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" sync start pulled-team
  [ "$status" -eq 0 ]
  local pid i count logfile="$TEST_SKILL_DIR/run/remote-sync.pulled-team.log"
  pid="$(cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.pid")"
  [ "$pid" -gt 1 ]
  for i in $(seq 1 45); do
    sleep 1
    count="$(grep -c '"event":"engine.start"' "$logfile")"
    if [ "$count" -ne 1 ] || [ "$(cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.pid")" != "$pid" ]; then
      cat "$logfile" >&3
      return 1
    fi
  done
  grep -q '"event":"escrow.sync".*"status":0' "$logfile"
  grep -q '^run' "$TEST_SKILL_DIR/marker-audit"
  awk -F '\t' '$2 != "unset" || $3 != "unset" { bad=1 } END { exit bad }' "$TEST_SKILL_DIR/marker-audit"
  # Exercise the existing user-unit status road with the real engine's PID;
  # this fixture does not install or start a systemd service.
  cat > "$TEST_SKILL_DIR/fake-systemctl" <<'SH'
#!/usr/bin/env bash
root="${0%/*}"
printf '%s\n' "$*" >> "$root/systemctl-audit"
printf 'LoadState=loaded\nActiveState=active\nSubState=running\nMainPID=%s\n' "$(cat "$root/run/remote-sync.pulled-team.pid")"
SH
  chmod +x "$TEST_SKILL_DIR/fake-systemctl"
  run env AGMSG_SYSTEMCTL="$TEST_SKILL_DIR/fake-systemctl" AGMSG_ESCROW_ENGINE_CONFIRMATION=1 \
    bash "$SCRIPTS/remote.sh" escrow-sync pulled-team
  [ "$status" -eq 0 ]
  grep -q -- '--user show agmsg-remote-sync-pulled-team.service' "$TEST_SKILL_DIR/systemctl-audit"
  [ "$(cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.pid")" = "$pid" ]
  [ "$(grep -c '"event":"engine.start"' "$logfile")" = 1 ]
  # A person's command still replaces this healthy standalone engine once.
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.pid")" != "$pid" ]
  sleep 12
  [ "$(grep -c '"event":"engine.start"' "$logfile")" = 2 ]
  run node "$BATS_TEST_DIRNAME/helpers/escrow_process_counts.mjs" "$TEST_SKILL_DIR" pulled-team
  [ "$output" = '{"engines":1,"escrow":0}' ]
}

# After a key import under agmsgd: wait until the supervisor has served the import's restart
# request and its engine runs, then check that the engine started once or twice more (never
# more), and that the pid and the count then stay put for longer than one supervisor tick.
#
# Twice is what the system does when the import is slower than a tick (a loaded machine): the
# supervisor starts the engine as soon as the configuration is there, with the new key, and the
# restart request, written by the import a little later, then ends that engine and starts
# another five seconds on. It is one needless restart, never lost data, so it is allowed; a
# third start after the import is a fault. (Sets ESCROW_SETTLED_PID.)
escrow_import_settle() {
  local view="$1" before="$2" tries="${3:-300}" request="$TEST_SKILL_DIR/run/sync-supervisor/pulled-team.restart"
  local log="$TEST_SKILL_DIR/run/remote-sync.pulled-team.log" i served stamp count
  for i in $(seq 1 "$tries"); do
    served="$(jq -r 'select(.state == "running") | (.restart_served // 0) / 1000 | floor' "$view" 2>/dev/null)"
    stamp="$(date -r "$request" +%s 2>/dev/null)"
    if [ -n "$served" ] && [ "$served" != 0 ] && [ "$served" = "$stamp" ]; then break; fi
    sleep 0.2
  done
  # A timeout must fail here: both values numeric, non-zero and equal (two empty strings are not "served").
  case "$served$stamp" in ''|*[!0-9]*) return 1 ;; esac
  [ "$served" -gt 0 ] || return 1
  [ "$served" = "$stamp" ] || return 1
  ESCROW_SETTLED_PID="$(jq -r 'select(.state == "running") | .pid' "$view")"
  case "$ESCROW_SETTLED_PID" in ''|*[!0-9]*|0) return 1 ;; esac
  count="$(grep -c '"event":"engine.start"' "$log")"
  [ "$count" -ge $((before + 1)) ] || return 1
  [ "$count" -le $((before + 2)) ] || return 1
  sleep 7
  [ "$(jq -r 'select(.state == "running") | .pid' "$view")" = "$ESCROW_SETTLED_PID" ] || return 1
  [ "$(grep -c '"event":"engine.start"' "$log")" = "$count" ] || return 1
}

# The settle helper must fail, not pass, when the engine never settles: a state that is not
# running, or a running state with no pid, even when the two request times agree.
@test "account key: the import settle check fails on a state that is not running" {
  local dir="$TEST_SKILL_DIR/run/sync-supervisor" view="$TEST_SKILL_DIR/run/sync-supervisor/pulled-team.json"
  mkdir -p "$dir"
  printf '2026-12-30T00:00:00Z\n' > "$dir/pulled-team.restart"
  printf '{"state":"starting","pid":null,"restart_served":null}\n' > "$view"
  printf '{"event":"engine.start"}\n' > "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log"
  run escrow_import_settle "$view" 0 2
  [ "$status" -ne 0 ]
}

@test "account key: the import settle check fails on a running state with no pid" {
  local dir="$TEST_SKILL_DIR/run/sync-supervisor" view="$TEST_SKILL_DIR/run/sync-supervisor/pulled-team.json" stamp
  mkdir -p "$dir"
  printf '2026-12-30T00:00:00Z\n' > "$dir/pulled-team.restart"
  stamp="$(date -r "$dir/pulled-team.restart" +%s)"
  printf '{"state":"running","pid":null,"restart_served":%s000}\n' "$stamp" > "$view"
  printf '{"event":"engine.start"}\n' > "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log"
  run escrow_import_settle "$view" 0 2
  [ "$status" -ne 0 ]
}

@test "account key: user imports wake waiting, running and stopped engines under real agmsgd" {
  skip_if_no_age
  export MOCK_PULL_TEAM_ID="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  account_after_rotation 0 1
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "$(printf '%s' "$ACCOUNT_ROTATION_SETUP" | jq '.bundle_fail=true | .bundle_fail_after=0')" >/dev/null
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  has "$output" "local but locked"
  start_escrow_daemon
  local view="$TEST_SKILL_DIR/run/sync-supervisor/pulled-team.json" pid before starts
  local log="$TEST_SKILL_DIR/run/remote-sync.pulled-team.log"
  wait_for_file_contains "$view" '"state":"awaiting_unlock"'
  starts="$(grep -c '"event":"engine.start"' "$log")"
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "$ACCOUNT_ROTATION_SETUP" >/dev/null
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  wait_for_file_contains "$view" '"state":"running"'
  escrow_import_settle "$view" "$starts"
  pid="$ESCROW_SETTLED_PID"
  # A previous import could have stored its key and died before asking for a
  # restart, leaving an engine with old in-memory keys. A person's equal import
  # must still replace a live engine rather than silently trusting its PID.
  starts="$(grep -c '"event":"engine.start"' "$log")"
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  local live_replacement=""
  for i in $(seq 1 100); do
    live_replacement="$(jq -r '.pid // empty' "$view")"
    if [ -n "$live_replacement" ] && [ "$live_replacement" != "$pid" ]; then break; fi
    sleep 0.2
  done
  [ -n "$live_replacement" ]
  [ "$live_replacement" != "$pid" ]
  escrow_import_settle "$view" "$starts"
  pid="$ESCROW_SETTLED_PID"
  # The same command also wakes a stopped keyed team.
  run bash "$SCRIPTS/remote.sh" sync stop pulled-team
  [ "$status" -eq 0 ]
  starts="$(grep -c '"event":"engine.start"' "$log")"
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  wait_for_file_contains "$view" '"state":"running"'
  escrow_import_settle "$view" "$starts"
  before="$ESCROW_SETTLED_PID"
  [ "$before" != "$pid" ]
}

prepare_confirming_peer() {
  skip_if_no_age
  export MOCK_PULL_TEAM_ID="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  account_after_rotation 0 1
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 2 ]
  # These local aliases stand in for separate computers. Their retained trust
  # checkpoints must be separate too, or advancing the source looks like a
  # rollback on the receiving alias before it has imported the new bundle.
  CONFIRM_SOURCE_TRUST="${AGMSG_SYNC_TRUST_DIR:-$TEST_SKILL_DIR/run/remote-trust}"
  export AGMSG_SYNC_TRUST_DIR="$TEST_SKILL_DIR/run/pulled-trust"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
  : > "$TEST_SKILL_DIR/run/sync-supervisor/testteam.hold"
  start_escrow_daemon
  CONFIRM_VIEW="$TEST_SKILL_DIR/run/sync-supervisor/pulled-team.json"
  local view="$CONFIRM_VIEW" pid
  wait_for_file_contains "$view" '"state":"running"'
  pid="$(jq -r '.pid' "$view")"
  CONFIRM_PID="$pid"
  [ "$pid" -gt 1 ]
  wait_for_file_contains "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log" '"event":"escrow.sync".*"status":0'
}

@test "account key: a real agmsgd keeps the same engine after a two-epoch pull and repeated own-bundle refreshes" {
  prepare_confirming_peer
  local view="$CONFIRM_VIEW" pid="$CONFIRM_PID" i starts
  # Several real engine and supervisor cycles fit below the CI deadline. Fail as
  # soon as a replacement is observed; a repeating import must never order it.
  for i in $(seq 1 45); do
    sleep 1
    starts="$(grep -c '"event":"engine.start"' "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log" || true)"
    if [ "$starts" -ne 1 ] || [ "$(jq -r '.pid' "$view")" != "$pid" ]; then
      cat "$TEST_SKILL_DIR/run/agmsgd.log" >&3
      cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log" >&3
      return 1
    fi
  done
  grep -q '"event":"escrow.sync".*"status":0' "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log"
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash "$SCRIPTS/remote.sh" escrow-sync pulled-team
  [ "$status" -eq 0 ]
  sleep 6
  [ "$(jq -r '.pid' "$view")" = "$pid" ]
  [ "$(grep -c '"event":"engine.start"' "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log")" = 1 ]
  run node "$BATS_TEST_DIRNAME/helpers/escrow_process_counts.mjs" "$TEST_SKILL_DIR" pulled-team
  [ "$status" -eq 0 ]
  [ "$output" = '{"engines":1,"escrow":0}' ]

  run bash "$SCRIPTS/daemon.sh" stop
  [ "$status" -eq 0 ]
  run node "$BATS_TEST_DIRNAME/helpers/escrow_process_counts.mjs" "$TEST_SKILL_DIR" pulled-team
  [ "$output" = '{"engines":0,"escrow":0}' ]
}

@test "account key: a new epoch replaces the real agmsgd engine once and subsequent confirmations leave it running" {
  prepare_confirming_peer
  local view="$CONFIRM_VIEW" pid="$CONFIRM_PID" source_trust="$CONFIRM_SOURCE_TRUST" i
  # Publish one more real epoch using the fixture's readable-key form, then
  # restore its account key. The running peer must wake ONCE for that change.
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "$(printf '%s' "$ACCOUNT_ROTATION_SETUP" | jq '.read="absent"')" >/dev/null
  run env AGMSG_SYNC_TRUST_DIR="$source_trust" bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  AGMSG_SYNC_TRUST_DIR="$source_trust" push_once
  run env AGMSG_SYNC_TRUST_DIR="$source_trust" bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 3 ]
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "$ACCOUNT_ROTATION_SETUP" >/dev/null
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  local replacement=""
  for i in $(seq 1 150); do
    replacement="$(jq -r '.pid // empty' "$view")"
    if [ -n "$replacement" ] && [ "$replacement" != "$pid" ]; then break; fi
    sleep 0.2
  done
  if [ -z "$replacement" ] || [ "$replacement" = "$pid" ]; then
    cat "$TEST_SKILL_DIR/run/agmsgd.log" >&3
    cat "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log" >&3
  fi
  [ -n "$replacement" ]
  [ "$replacement" != "$pid" ]
  for i in $(seq 1 45); do
    sleep 1
    [ "$(jq -r '.pid' "$view")" = "$replacement" ]
    [ "$(grep -c '"event":"engine.start"' "$TEST_SKILL_DIR/run/remote-sync.pulled-team.log")" = 2 ]
  done
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash "$SCRIPTS/remote.sh" escrow-sync pulled-team
  [ "$status" -eq 0 ]
  run node "$BATS_TEST_DIRNAME/helpers/escrow_process_counts.mjs" "$TEST_SKILL_DIR" pulled-team
  [ "$output" = '{"engines":1,"escrow":0}' ]
  run bash "$SCRIPTS/daemon.sh" stop
  [ "$status" -eq 0 ]
  run node "$BATS_TEST_DIRNAME/helpers/escrow_process_counts.mjs" "$TEST_SKILL_DIR" pulled-team
  [ "$output" = '{"engines":0,"escrow":0}' ]
}

@test "account key: a rotation whose first account-key read fails sends nothing, and the next run fetches its bundle, then registers v2" {
  skip_if_no_age
  account_after_rotation 1
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -ne 0 ]
  has "$output" "could not tell which form of the team key the server takes"
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq -c '.posts[-1].account.epochs')" = "[1,2]" ]
}

@test "account key: a rotation whose own-bundle refresh fails says so and still registers when this computer's history is complete" {
  skip_if_no_age
  account_after_rotation 0
  curl -sS -X POST "$ENDPOINT/_test/account-bundle-corrupt" -d '{}' >/dev/null
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  has "$output" "could not be refreshed before rotating"
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq -c '.posts[-1].account.epochs')" = "[1,2]" ]
}

@test "account key: the normal truncation refusal of the own-bundle import is not said" {
  skip_if_no_age
  account_after_connect 0
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  lacks "$output" "could not be refreshed"
}

# C5: an unfinished connect is finished by running its line again, and the registration seals to
# the account key and the devices served at that time, not the ones served when it started.
@test "account key: finishing an unfinished connect seals to the account key served now" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_SYNC_HEALTH_FAIL_FIRST=1
  local first posts
  first="$(node --input-type=module -e '
    import { jsGenerateIdentity } from "'"$SCRIPTS"'/internal/age-lib.mjs";
    const a = await jsGenerateIdentity(), d = await jsGenerateIdentity(), b = await jsGenerateIdentity(), e = await jsGenerateIdentity();
    console.log([a.recipient, d.recipient, b.recipient, e.recipient].join(" "));')"
  set -- $first
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$1\",\"version\":1,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$2\",\"state\":\"ok\"}]}" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/escrow-pending.testteam" ]
  [ "$(curl -sS "$ENDPOINT/_test/account-posts" | jq '.posts | length')" -eq 0 ]
  # the key is replaced and a second computer is approved while the connect is unfinished
  curl -sS -X POST "$ENDPOINT/_test/account-set" -d "{\"account_pub\":\"$3\",\"version\":2,\"devices\":[{\"device_id\":\"dev_one\",\"recipient\":\"$2\",\"state\":\"ok\"},{\"device_id\":\"dev_two\",\"recipient\":\"$4\",\"state\":\"ok\"}]}" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  has "$output" "finishing the connect"
  posts="$(curl -sS "$ENDPOINT/_test/account-posts")"
  [ "$(printf '%s' "$posts" | jq '.posts | length')" -eq 1 ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0].account.account_pub')" = "$3" ]
  [ "$(printf '%s' "$posts" | jq -r '.posts[0].account.account_key_version')" = 2 ]
  [ "$(printf '%s' "$posts" | jq '.posts[0].device_copies | length')" -eq 2 ]
  stop_engine testteam
}

# A device with an account key gets a team's key only when its approval NAMED that team
# (MOCK_KEYS_REQUIRE_GRANT=1 is that rule). An approved computer that pulls another default
# team has no such grant yet: the pull itself asks for an approval that names the team.
@test "escrow pull: an approved computer pulling a second default team by name is approved for that team, then gets its key" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  # this computer was approved for its own team only
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  local codes_before
  codes_before="$(device_state | jq -r '.codes')"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  [ "$(device_state | jq -r '.codes')" = "$((codes_before + 1))" ]
  [ "$(device_state | jq -c '.last_code_body.team_ids')" = "[\"$tid\"]" ]
  [ -f "$TEST_SKILL_DIR/run/remote-credentials/pulled-team/keys/$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/pulled-team/config.json").key" ]
  stop_engine pulled-team
}

@test "escrow pull: a first pull by name from a new computer ends with the one command that finishes it, and that command gets the key" {
  skip_if_no_age
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  # a different computer: its own connection root, so no approval is held
  export AGMSG_SYNC_CONNECTION_DIR="$BATS_TEST_TMPDIR/second-computer"
  mkdir -p "$AGMSG_SYNC_CONNECTION_DIR"
  local codes_before
  codes_before="$(device_state | jq -r '.codes')"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  # one approval, and it named no team (a pull by name does not know the id yet)
  [ "$(device_state | jq -r '.codes')" = "$((codes_before + 1))" ]
  has "$output" "escrow-install 'pulled-team'"
  lacks "$output" "The team key came from the server's escrow."
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  has "$output" "Asking for one more approval, for this team."
  has "$output" "Unlocked 'pulled-team'"
  [ "$(device_state | jq -r '.codes')" = "$((codes_before + 2))" ]
  [ "$(device_state | jq -c '.last_code_body.team_ids')" = "[\"$tid\"]" ]
  stop_engine pulled-team
}

# The same setup for the cases below: a team on the server whose key the server holds, and a
# computer approved for no team.
keyed_server_and_new_computer() {
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  export AGMSG_SYNC_CONNECTION_DIR="$BATS_TEST_TMPDIR/second-computer"
  mkdir -p "$AGMSG_SYNC_CONNECTION_DIR"
  codes_before="$(device_state | jq -r '.codes')"
}

@test "escrow pull: a first pull by team id names the team in its one approval and gets the key with no second approval" {
  skip_if_no_age
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" pulled-team
  [ "$status" -eq 0 ]
  has "$output" "The team key came from the server's escrow."
  lacks "$output" "does not name"
  [ "$(device_state | jq -r '.codes')" = "$((codes_before + 1))" ]
  stop_engine pulled-team
}

@test "escrow pull: an --e2ee pull is never given an extra approval for a key the server does not hand out" {
  skip_if_no_age
  keyed_server_and_new_computer
  # an approved computer pulling an --e2ee team: the 404 is not answered with an approval
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" pulled-team
  [ "$status" -eq 0 ]
  stop_engine pulled-team
  run bash "$SCRIPTS/remote.sh" forget pulled-team
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  codes_before="$(device_state | jq -r '.codes')"
  run bash "$SCRIPTS/remote.sh" pull --e2ee --endpoint "$ENDPOINT" pulled-team
  lacks "$output" "Asking for one more approval"
  [ "$(device_state | jq -r '.codes')" = "$codes_before" ]
}

@test "escrow-install: a background run (the reason-only ask fetch makes) never opens an approval; it says the command to run" {
  skip_if_no_age
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  has "$output" "escrow-install 'pulled-team'"
  local after_pull
  after_pull="$(device_state | jq -r '.codes')"
  AGMSG_ESCROW_INSTALL_REASON_ONLY=1 run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -ne 0 ]
  has "$output" "run: bash"
  has "$output" "escrow-install 'pulled-team'"
  [ "$(device_state | jq -r '.codes')" = "$after_pull" ]
}

@test "escrow-install under agmsgd: after the key is installed the retry is asked for at once, and status no longer says to unlock" {
  skip_if_no_age
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  mkdir -p "$AGMSG_SYNC_CONNECTION_DIR/run/sync-supervisor"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  export AGMSG_TEST_DAEMON_HEALTH=ready
  # agmsgd reported the team as waiting for its key, a moment ago
  printf '{"state":"awaiting_unlock","reason":"the team has no sync configuration yet; run remote.sh unlock for it","supervisor_pid":%s,"updated_at":"%s"}\n' "$$" \
    "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" > "$AGMSG_SYNC_CONNECTION_DIR/run/sync-supervisor/pulled-team.json"
  sleep 1
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  local keyfile restartfile
  keyfile="$AGMSG_SYNC_CONNECTION_DIR/run/remote-credentials/pulled-team/keys/$(jq -r '.remote_key.current.key_id' "$AGMSG_SYNC_CONNECTION_DIR/teams/pulled-team/config.json").key"
  restartfile="$AGMSG_SYNC_CONNECTION_DIR/run/sync-supervisor/pulled-team.restart"
  # the order of events: the key is in place first, then agmsgd is asked to try again
  [ -f "$keyfile" ]
  [ -s "$restartfile" ]
  [ "$restartfile" -nt "$keyfile" ] || [ "$(stat -f %m "$restartfile" 2>/dev/null || stat -c %Y "$restartfile")" -ge "$(stat -f %m "$keyfile" 2>/dev/null || stat -c %Y "$keyfile")" ]
  run bash "$SCRIPTS/remote.sh" status pulled-team
  lacks "$output" "awaiting_unlock"
  lacks "$output" "run remote.sh unlock"
  has "$output" "state starting"
}

@test "escrow-install: the one more approval names only the asked team and keeps the device and the grants of the other teams, one of them an own-key team" {
  skip_if_no_age
  keyed_server_and_new_computer
  # two other teams this computer already reads at this server, granted to its device
  local other
  for other in teamA teamB; do
    mkdir -p "$AGMSG_SYNC_CONNECTION_DIR/teams/$other"
    printf '{"name":"%s","members":[],"remote_binding":{"endpoint":"%s","remote_team_id":"id-%s","disconnected_at":null,"cipher_profile":"age-v1","team_mode":"%s"}}' \
      "$other" "$ENDPOINT" "$other" "$([ "$other" = teamA ] && echo own || echo default)" > "$AGMSG_SYNC_CONNECTION_DIR/teams/$other/config.json"
  done
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  curl -sS "$ENDPOINT/_test/grant?ids=id-teamA,id-teamB" >/dev/null
  local key_before
  key_before="$(device_state | jq -r '.last_code_body.device_sign_key')"
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  # same device keys as the first approval: the server keeps the device row and the grants it holds
  [ "$(device_state | jq -r '.last_code_body.device_sign_key')" = "$key_before" ]
  # the approval names only the asked team; the grants of A (own key) and B are still there
  [ "$(device_state | jq -c '.last_code_body.team_ids')" = "[\"$tid\"]" ]
  [ "$(curl -sS "$ENDPOINT/_test/granted" | jq -c '.granted')" = "[\"$tid\",\"id-teamA\",\"id-teamB\"]" ]
  stop_engine pulled-team
}

@test "escrow-install: a key refused with another code than not_found (the open-source server answers team-not-found) never opens an approval page" {
  skip_if_no_age
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  local codes_after_pull
  codes_after_pull="$(device_state | jq -r '.codes')"
  curl -sS "$ENDPOINT/_test/refusal-code?value=team-not-found" >/dev/null
  # the answer's code contains the letters but is not the exact code
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -ne 0 ]
  lacks "$output" "Asking for one more approval"
  [ "$(device_state | jq -r '.codes')" = "$codes_after_pull" ]
}

@test "escrow-install: a team that keeps its own key is never asked for an approval" {
  skip_if_no_age
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  local codes_after_pull cfg
  cfg="$(find "$TEST_SKILL_DIR" "$AGMSG_SYNC_CONNECTION_DIR" -path '*teams/pulled-team/config.json' 2>/dev/null | head -1)"
  [ -f "$cfg" ]
  jq '.remote_binding.team_mode="own"' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  codes_after_pull="$(device_state | jq -r '.codes')"
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -ne 0 ]
  lacks "$output" "Asking for one more approval"
  [ "$(device_state | jq -r '.codes')" = "$codes_after_pull" ]
}

# What the repair's approval says about the team's kind: the same as reapprove, from the binding.
repair_body_for_recorded_kind() {   # <mode, or "none"> -> runs the repair, leaves the sent body in device_state
  local mode="$1" cfg
  # a server that takes the kind of each named team
  ESCROW_FEATURES="$ESCROW_FEATURES,e2ee-team-flag"
  keyed_server_and_new_computer
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  cfg="$(find "$AGMSG_SYNC_CONNECTION_DIR" -path '*teams/pulled-team/config.json' | head -1)"
  [ -f "$cfg" ]
  if [ "$mode" = none ]; then
    jq 'del(.remote_binding.team_mode)' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  else
    jq --arg m "$mode" '.remote_binding.team_mode=$m' "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  fi
  run bash "$SCRIPTS/remote.sh" escrow-install pulled-team
  [ "$status" -eq 0 ]
  has "$output" "Unlocked 'pulled-team'"
  stop_engine pulled-team
}

@test "escrow-install: the repair's approval for a team of no recorded kind leaves e2ee_team_ids out, and the team still gets its key" {
  skip_if_no_age
  repair_body_for_recorded_kind none
  [ "$(device_state | jq -c '.last_code_body | has("e2ee_team_ids")')" = false ]
  lacks "$(device_state | jq -c '.last_code_body')" "e2ee"
  [ "$(device_state | jq -c '.last_code_body.team_ids')" = "[\"$tid\"]" ]
}

@test "escrow-install: the repair's approval for a default team sends an empty e2ee_team_ids" {
  skip_if_no_age
  repair_body_for_recorded_kind default
  [ "$(device_state | jq -c '.last_code_body.e2ee_team_ids')" = "[]" ]
}


@test "stale recovery key: pull fetches the newer epoch with the existing approval before asking again" {
  skip_if_no_age
  local tid old_key approvals
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  old_key="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  # Model only the old key that a recovery backup imports, without running a
  # recovery command or touching any platform secure store.
  bash "$SCRIPTS/join.sh" cloned restored claude-code /tmp/restored-project >/dev/null
  jq --arg tid "$tid" '.team_id=$tid' "$TEST_SKILL_DIR/teams/cloned/config.json" > "$TEST_SKILL_DIR/teams/cloned/config.json.new"
  mv "$TEST_SKILL_DIR/teams/cloned/config.json.new" "$TEST_SKILL_DIR/teams/cloned/config.json"
  grep '^AGE-SECRET-KEY-' "$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$old_key.key" |
    bash "$SCRIPTS/key.sh" import cloned --key-id "$old_key" --identity-stdin >/dev/null
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 2 ]
  approvals="$(device_state | jq -r '.codes')"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  [ "$(ls "$TEST_SKILL_DIR/run/remote-credentials/cloned/keys" | wc -l | tr -d ' ')" = 2 ]
  [ "$(device_state | jq -r '.codes')" = "$approvals" ]
  lacks "$output" "Asking for an approval"
  has "$output" "this machine holds the key for its current epoch"
}

@test "stale key status survives a stopped engine and says the one approval command in text and JSON" {
  # No engine or network is needed to show its last persisted key state.
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  jq '.remote_binding={endpoint:"https://sync.example.test", connected_at:"2026-12-29T00:00:00Z", disconnected_at:null, cipher_profile:"age-v1"} | .remote_key.current={key_id:"old", recipient:"age1test"}' "$cfg" > "$cfg.new"
  mv "$cfg.new" "$cfg"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '%s\n' '{"type":"sync_refusal","status":null,"code":"key-approval-required","key_route":"approval","at":"2026-12-29T09:00:00Z","endpoint_host":"sync.example.test"}' > "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  has "$output" "Messages sent since the key was changed cannot be read"
  has "$output" "escrow-install 'testteam'"
  lacks "$output" "encryption: age-v1, key present"
  # Another status invocation is another process: no in-memory engine state is
  # available. JSON must preserve the same actionable public state.
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.key_status.state')" = approval_required ]
  [ "$(printf '%s' "$output" | jq -r '.key_status.command')" != null ]
  [ "$(printf '%s' "$output" | jq 'has("messages_sealed_with_older_key")')" = true ]
  [ "$(printf '%s' "$output" | jq '.messages_sealed_with_older_key')" = 0 ]
  has "$output" "escrow-install"
}

# Each state is reached after the real pull has retained the confirmed rotation
# but this computer still lacks its new snapshot/key. New mail must remain local.
# A restored computer has its own scripts, database, credentials and retained
# checkpoints. Two local aliases in one install would share the latter.
waiting_b_env() {
  env -u AGMSG_SYNC_STORAGE_DIR -u AGMSG_SYNC_TRUST_DIR -u AGMSG_SYNC_LOG_FILE \
    SKILL_DIR="$WAITING_B_ROOT" AGMSG_SYNC_CONNECTION_DIR="$WAITING_B_ROOT" \
    AGMSG_STORAGE_PATH="$WAITING_B_ROOT/db" AGMSG_CONFIG="$WAITING_B_ROOT/config.json" \
    AGMSG_DUET_IN_ACTION=1 "$@"
}

waiting_b() {
  local script="$1"; shift
  waiting_b_env bash "$WAITING_B_ROOT/scripts/$script" "$@"
}

waiting_key_keeps_new_mail() {
  local route="$1" entry="${2:-engine}" tid old_key new_key db id wire before_codes bundle digest key_route attempt before_pushed
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl" MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  if [ "$route" = own ]; then
    run bash "$SCRIPTS/remote.sh" connect --e2ee --endpoint "$ENDPOINT" testteam
  else
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  fi
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  old_key="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  bundle="$TEST_SKILL_DIR/old-handoff.json"
  if [ "$route" = own ]; then
    run bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle"
    [ "$status" -eq 0 ]
  fi
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  if [ "$route" = own ]; then
    jq '.remote_binding.team_mode="own"' "$TEST_SKILL_DIR/teams/cloned/config.json" > "$TEST_SKILL_DIR/teams/cloned/config.json.new"
    mv "$TEST_SKILL_DIR/teams/cloned/config.json.new" "$TEST_SKILL_DIR/teams/cloned/config.json"
    bash "$SCRIPTS/remote-sync.sh" export-age-snapshot --team testteam --out "$TEST_SKILL_DIR/public-snapshot.json" >/dev/null
    digest="$(shasum -a 256 "$TEST_SKILL_DIR/public-snapshot.json" | awk '{print $1}')"
    run bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$bundle" --confirm-digest "$digest"
    [ "$status" -eq 0 ]
    stop_engine cloned
  fi
  WAITING_B_ROOT="$BATS_TEST_TMPDIR/old-computer"
  case "$WAITING_B_ROOT" in "$TEST_SKILL_DIR"/*) return 1 ;; esac
  [ ! -e "$WAITING_B_ROOT" ]
  cp -R "$TEST_SKILL_DIR" "$WAITING_B_ROOT"
  # Only filesystem paths in the copied public configurations are relocated;
  # the snapshots, checkpoints and generated identities retain their bytes.
  python3 - "$TEST_SKILL_DIR" "$WAITING_B_ROOT" <<'PYCONFIG'
import json, os, pathlib, sys
old, new = sys.argv[1:]
pairs = [(os.path.realpath(old), os.path.realpath(new)), (old, new)]
def relocate(value):
    if isinstance(value, str):
        for before, after in pairs:
            if value == before or value.startswith(before + "/"):
                return after + value[len(before):]
        return value
    if isinstance(value, list): return [relocate(item) for item in value]
    if isinstance(value, dict): return {key: relocate(item) for key, item in value.items()}
    return value
root = pathlib.Path(new)
for pattern in ("db/remote-sync/*.json", "teams/*/config.json", "run/device/*.json"):
    for path in root.glob(pattern):
        data = json.loads(path.read_text())
        path.write_text(json.dumps(relocate(data)))
PYCONFIG
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote-sync.sh" export-age-snapshot --team testteam --out "$TEST_SKILL_DIR/public-snapshot.json" >/dev/null
  new_key="$(jq -r '.history[-1].key_id' "$TEST_SKILL_DIR/public-snapshot.json")"
  [ "$new_key" != "$old_key" ]
  if [ "$route" != own ]; then
    run bash "$SCRIPTS/remote.sh" escrow-sync testteam
    [ "$status" -eq 0 ]
  fi
  # Start with the old, still-loadable snapshot; the running loop receives
  # the confirmed rotation and enters its wait before any new mail is sent.
  if [ "$route" != own ]; then
    curl -fsS "$ENDPOINT/_test/clear-grants" >/dev/null
    if [ "$route" = checking ]; then curl -fsS "$ENDPOINT/_test/refusal-code?value=temporary_failure" >/dev/null; fi
  fi
  if [ "$entry" = full-pull ]; then
    node --input-type=module - "$TEST_SKILL_DIR" "$ENDPOINT" <<'SEQUENCES' >&3
import { readFile } from 'node:fs/promises';
const [root, endpoint] = process.argv.slice(2);
const { openEnvelope } = await import(`${root}/scripts/internal/sync-cipher.mjs`);
const config = JSON.parse(await readFile(`${root}/db/remote-sync/testteam.json`, 'utf8'));
const { messages } = await (await fetch(`${endpoint}/_test/pushed`)).json();
for (const message of messages) {
  const epoch = config.age_v1.epoch_snapshots.at(-1).history.find(e => e.key_id === message.envelope.key_id);
  const projection = await openEnvelope({envelope: message.envelope,
    protocol_version: config.protocol_version, team_id: config.remote_team_id,
    wire_id: message.id, identity_file: config.age_v1.identity_files[epoch.key_id],
    expected_recipients: epoch.recipients, max_blob_bytes: 1048576});
  console.log(JSON.stringify({server_seq: message.server_seq, kind: projection.kind, epoch: projection.epoch}));
}
SEQUENCES
    run waiting_b remote.sh pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  else
    run waiting_b remote.sh sync start cloned
  fi
  [ "$status" -eq 0 ]
  key_route=""
  for attempt in $(seq 1 80); do
    key_route="$(jq -r '.key_route // empty' "$WAITING_B_ROOT/run/remote-sync.cloned.refusal.json" 2>/dev/null || true)"
    [ "$key_route" != "$route" ] || break
    sleep 0.1
  done
  if [ "$entry" = full-pull ] && [ "$key_route" != "$route" ]; then
    printf 'Full-pull fixture: old=%s new=%s route=%s\n' "$old_key" "$new_key" "$key_route" >&3
    printf 'This fixture does not advertise roster-snapshot.\n' >&3
    jq -c 'select(.type=="key_rotated" or .type=="roster_synced") | {type,epoch,server_seq,mutation_id,id}' \
      "$WAITING_B_ROOT/teams/cloned/roster.jsonl" >&3
    tail -15 "$WAITING_B_ROOT/run/remote-sync.cloned.log" >&3
  fi
  [ "$key_route" = "$route" ]
  if [ "$route" = approval ] && [ "$entry" != full-pull ]; then
    run waiting_b remote.sh pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
    [ "$status" -eq 0 ]
    lacks "$output" "fetched and opened"
    lacks "$output" "This team is now local and ready for normal use"
  fi
  before_pushed="$(curl -fsS "$ENDPOINT/_test/pushed" | jq '.messages | length')"
  run waiting_b send.sh cloned alice alice "held-while-$route"
  [ "$status" -eq 0 ]
  sleep 0.3
  local previous_wait_at
  previous_wait_at="$(jq -r '.at' "$WAITING_B_ROOT/run/remote-sync.cloned.refusal.json")"
  waiting_b remote.sh sync stop cloned >/dev/null
  # A restart now cannot become ready without the new snapshot, but it must
  # preserve the same wait and not repeat its start log or seal the queued row.
  run waiting_b remote.sh sync start cloned
  [ "$status" -eq 1 ]
  for attempt in $(seq 1 80); do
    [ "$(jq -r '.at' "$WAITING_B_ROOT/run/remote-sync.cloned.refusal.json" 2>/dev/null || true)" = "$previous_wait_at" ] || break
    sleep 0.1
  done
  [ "$(jq -r '.at' "$WAITING_B_ROOT/run/remote-sync.cloned.refusal.json")" != "$previous_wait_at" ]
  waiting_b remote.sh sync stop cloned >/dev/null
  [ "$(curl -fsS "$ENDPOINT/_test/pushed" | jq '.messages | length')" = "$before_pushed" ]
  db="$(waiting_b_env bash -c 'source "$1/scripts/lib/storage.sh"; agmsg_db_path cloned' _ "$WAITING_B_ROOT")"
  [ "$(sqlite3 "$db" "SELECT count(*) FROM messages WHERE team='cloned' AND body='held-while-$route';")" = 1 ]
  # Projection may not have run yet. No cached wire body means the durable
  # message was not even sealed under the old key, before or after restart.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_messages m JOIN events e ON m.local_id=e.id WHERE m.local_team='cloned' AND e.body='held-while-$route';")" = 0 ]
  if [ "$route" = approval ]; then
    run waiting_b remote.sh sync-mode cloned fetch
    [ "$status" -eq 0 ]
    run waiting_b remote.sh fetch cloned --bound 1
    [ "$status" -ne 0 ]
    [ "$(printf '%s\n' "$output" | grep -c 'this computer needs the newer key of team')" = 1 ]
  fi
  before_codes="$(device_state | jq -r '.codes')"
  if [ "$route" = own ]; then
    run bash "$SCRIPTS/key.sh" handoff testteam --out "$TEST_SKILL_DIR/new-handoff.json"
    [ "$status" -eq 0 ]
    bash "$SCRIPTS/remote-sync.sh" export-age-snapshot --team testteam --out "$TEST_SKILL_DIR/public-snapshot.json" >/dev/null
    digest="$(shasum -a 256 "$TEST_SKILL_DIR/public-snapshot.json" | awk '{print $1}')"
    run waiting_b remote.sh unlock cloned --bundle "$TEST_SKILL_DIR/new-handoff.json" --confirm-digest "$digest"
    [ "$status" -eq 0 ]
  else
    if [ "$route" = checking ]; then
      curl -fsS "$ENDPOINT/_test/refusal-code?value=not_found" >/dev/null
      curl -fsS "$ENDPOINT/_test/grant?ids=$tid" >/dev/null
    fi
    run waiting_b remote.sh escrow-install cloned
    [ "$status" -eq 0 ]
  fi
  waiting_b remote.sh sync stop cloned >/dev/null
  run waiting_b remote-sync.sh once --team cloned
  [ "$status" -eq 0 ]
  id="$(sqlite3 "$db" "SELECT id FROM events WHERE team='cloned' AND type='message_sent' AND body='held-while-$route';")"
  [ -n "$id" ]
  wire="$(sqlite3 "$db" "SELECT wire_id FROM sync_messages WHERE local_team='cloned' AND local_id='$id' AND key_id='$new_key' AND server_seq IS NOT NULL;")"
  [ -n "$wire" ]
  [ "$(curl -fsS "$ENDPOINT/_test/pushed" | jq --arg wire "$wire" '[.messages[] | select(.id==$wire)] | length')" = 1 ]
  run waiting_b remote-sync.sh once --team cloned
  [ "$status" -eq 0 ]
  [ "$(curl -fsS "$ENDPOINT/_test/pushed" | jq --arg wire "$wire" '[.messages[] | select(.id==$wire)] | length')" = 1 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  local receiver_db
  receiver_db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_db_path testteam' _ "$SCRIPTS")"
  [ "$(sqlite3 "$receiver_db" "SELECT count(*) FROM messages WHERE team='testteam' AND body='held-while-$route';")" = 1 ]
  [ "$(grep -c 'this computer now holds the newer key' "$WAITING_B_ROOT/run/remote-sync.cloned.log")" = 1 ]
  if [ "$route" = approval ]; then
    [ "$(grep -c 'this computer needs the newer key of team' "$WAITING_B_ROOT/run/remote-sync.cloned.log")" = 1 ]
    [ "$(device_state | jq -r '.codes')" = "$((before_codes + 1))" ]
  else
    [ "$(device_state | jq -r '.codes')" = "$before_codes" ]
  fi
}

@test "key approval wait: new mail is held without an old-key seal and arrives exactly once after approval" {
  skip_if_no_age
  waiting_key_keeps_new_mail approval
}

@test "known full pull: an old computer must apply a fetched key change before sending" {
  # With no message history, a repeated pull is allowed and can leave a
  # held-key-readable change sealed. This also occurs on the product base;
  # the separate activation fix enables this case.
  [ "${AGMSG_TEST_KNOWN_FULL_PULL:-0}" = 1 ] || skip "known: full pull can advance past an unapplied key change"
  skip_if_no_age
  waiting_key_keeps_new_mail approval full-pull
}

@test "unknown key wait: new mail is held without an old-key seal and arrives exactly once after the server returns" {
  skip_if_no_age
  waiting_key_keeps_new_mail checking
}

@test "own-key wait: new mail is held without an old-key seal and arrives exactly once after a current handoff" {
  skip_if_no_age
  waiting_key_keeps_new_mail own
}

@test "pull with a held key: a failed freshness question keeps the engine running and requests no approval" {
  skip_if_no_age
  local tid codes
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES,team-mode-header" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  codes="$(device_state | jq -r '.codes')"
  curl -fsS "$ENDPOINT/_test/key-bundle-status?value=500" >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" testteam
  [ "$status" -eq 0 ]
  has "$output" "could not check with the server whether team 'testteam' has a newer key"
  lacks "$output" "This team is local but locked"
  [ "$(device_state | jq -r '.codes')" = "$codes" ]
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.engine_state')" = running ]
  stop_engine testteam
}

@test "pull with a held legacy own key: no server copy keeps the existing engine path without a freshness warning" {
  skip_if_no_age
  local tid
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl"
  run bash "$SCRIPTS/remote.sh" connect --e2ee --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "could not check with the server"
  lacks "$output" "This team is local but locked"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.engine_state')" = running ]
  stop_engine testteam
}

empty_pull_two_held_epochs() {
  local mode="$1" tid attempt
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES,team-mode-header" MOCK_TEAM_FEATURES=roster-snapshot MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" write-roster-snapshot --team testteam
  [ "$status" -eq 0 ]

  WAITING_B_ROOT="$BATS_TEST_TMPDIR/old-computer"
  mkdir "$WAITING_B_ROOT"
  cp -R "$SCRIPTS" "$WAITING_B_ROOT/scripts"
  printf '{}\n' > "$WAITING_B_ROOT/config.json"
  run waiting_b remote.sh pull --endpoint "$ENDPOINT" --sync "$mode" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  lacks "$output" "canonical initial age epoch"
  lacks "$output" "could not check with the server"
  lacks "$output" "has to be approved once more"
  run waiting_b remote-sync.sh held-age-state --team cloned
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.epoch')" -eq 2 ]
  [ "$(printf '%s' "$output" | jq -r '.source')" = chain ]
}

@test "empty computer pull: two imported epochs cause no initial-epoch or newer-key notice" {
  skip_if_no_age
  empty_pull_two_held_epochs engine
}

@test "empty fetch pull: two imported epochs cause no initial-epoch or newer-key notice" {
  skip_if_no_age
  empty_pull_two_held_epochs fetch
}

@test "pull with a held key: a listed newer key and denial without a change record keep mail flowing under the key in force" {
  skip_if_no_age
  local tid old_key before_codes db receiver_db wire="" attempt
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES,team-mode-header" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --sync fetch --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  old_key="$(jq -r '.remote_key.current.key_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  before_codes="$(device_state | jq -r '.codes')"
  curl -fsS "$ENDPOINT/_test/newer-key-then-denied" >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --sync engine --team-id "$tid" testteam
  [ "$status" -eq 0 ]
  has "$output" "the server has a newer key for team 'testteam'"
  has "$output" "has to be approved once more to get it"
  has "$output" "escrow-install"
  lacks "$output" "local but locked"
  lacks "$output" "messages you send are kept and go out after"
  lacks "$output" "has a newer key. Your messages are kept"
  [ "$(device_state | jq -r '.codes')" = "$before_codes" ]
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.engine_state')" = running ]
  [ "$(printf '%s' "$output" | jq -r '.key_status // null')" = null ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json" ]
  run bash "$SCRIPTS/send.sh" testteam alice alice "no-change-key-in-force"
  [ "$status" -eq 0 ]
  db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_db_path testteam' _ "$SCRIPTS")"
  for attempt in $(seq 1 100); do
    wire="$(sqlite3 -cmd '.timeout 5000' "$db" "SELECT m.wire_id FROM sync_messages m JOIN events e ON m.local_id=e.id WHERE m.local_team='testteam' AND e.body='no-change-key-in-force' AND m.server_seq IS NOT NULL LIMIT 1;")"
    [ -z "$wire" ] || break
    sleep 0.1
  done
  [ -n "$wire" ]
  [ "$(curl -fsS "$ENDPOINT/_test/pushed" | jq -r --arg id "$wire" '.messages[] | select(.id==$id) | .envelope.key_id')" = "$old_key" ]
  stop_engine testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team cloned
  [ "$status" -eq 0 ]
  receiver_db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_db_path cloned' _ "$SCRIPTS")"
  [ "$(sqlite3 "$receiver_db" "SELECT count(*) FROM messages WHERE team='cloned' AND body='no-change-key-in-force';")" = 1 ]
}

@test "an unchanged engine confirmation neither creates nor clears a newer-key wait" {
  skip_if_no_age
  account_after_rotation 0 1
  local refusal="$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  [ ! -f "$refusal" ]
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ ! -f "$refusal" ]
  run bash -c '. "$1/remote.sh"; _remote_key_wait_record testteam approval' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$(jq -r '.held_epoch' "$refusal")" != null ]
  cp "$refusal" "$BATS_TEST_TMPDIR/wait-before.json"
  run env AGMSG_ESCROW_ENGINE_CONFIRMATION=1 bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  cmp "$BATS_TEST_TMPDIR/wait-before.json" "$refusal"
}

@test "escrow pull after a rotation: a computer that started above the change counts messages sealed with the older key, from the epochs the pull itself kept" {
  skip_if_no_age
  local tid cloned_cfg server remote row waited=0
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json" 2>/dev/null || true)"
  start_mock MOCK_FEATURES="$ESCROW_FEATURES" MOCK_PULL_TEAM_ID="$tid" MOCK_TEAM_CIPHER_PROFILE=age-v1 \
    MOCK_ESCROW_DEVICE_REPLACE=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$waited" -lt 60 ]; do
    waited=$((waited + 1))
    bash "$SCRIPTS/remote.sh" escrow-sync testteam >/dev/null 2>&1 || true
    read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" = 2 ]
  stop_engine testteam
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  [ "$status" -eq 0 ]
  stop_engine cloned
  cloned_cfg="$TEST_SKILL_DIR/teams/cloned/config.json"
  server=$(jq -r '.remote_binding.server_instance_id' "$cloned_cfg")
  remote=$(jq -r '.remote_binding.remote_team_id' "$cloned_cfg")
  # This computer started above the change: model the journal that has no key_rotated line.
  if [ -f "$TEST_SKILL_DIR/teams/cloned/roster.jsonl" ]; then
    grep -v '"key_rotated"' "$TEST_SKILL_DIR/teams/cloned/roster.jsonl" > "$BATS_TEST_TMPDIR/roster.keep" || true
    cp "$BATS_TEST_TMPDIR/roster.keep" "$TEST_SKILL_DIR/teams/cloned/roster.jsonl"
  fi
  row=$(jq -nc '{type:"sync_pull_message",server_seq:"91",id:"550e8400-e29b-41d4-a716-4466554400f1",
    server_received_at:"2026-07-20T13:05:00.000000Z",envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
    status:"policy_violation",reason:"key-older-than-in-force",policy_revision:"0",local_security_revision:"0"}')
  printf '%s\n%s\n' "$row" '{"type":"sync_pull_cursor","next_after":"91"}' |
    bash "$SCRIPTS/internal/storage-sync-driver.sh" apply cloned "$server" "$remote" 1 >/dev/null
  [ "$(bash "$SCRIPTS/remote.sh" status cloned --json | jq -r '.messages_sealed_with_older_key')" = 1 ]
}

@test "a returned escrow confirmation failure preserves later message delivery and read marks" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq '.epoch_count')" -eq 2 ]
  # Only the background confirmation boundary is refused. The engine, stores,
  # message transport and read-state exchange remain their real implementations.
  mv "$SCRIPTS/remote.sh" "$SCRIPTS/remote.actual.sh"
  cat > "$SCRIPTS/remote.sh" <<'WRAPPER'
#!/usr/bin/env bash
if [ "${1:-}" = escrow-sync ]; then
  printf '%s\n' 'escrow-result 503 escrow_not_configured'
  exit 1
fi
exec bash "$(dirname "$0")/remote.actual.sh" "$@"
WRAPPER
  chmod +x "$SCRIPTS/remote.sh"
  run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -eq 0 ]
  local pending="$TEST_SKILL_DIR/run/remote-sync.testteam.escrow-pending.json"
  if ! wait_for_file_contains "$pending" 'server_confirmation_failed'; then
    cat "$TEST_SKILL_DIR/run/remote-sync.testteam.log" >&2
    [ ! -f "$pending" ] || cat "$pending" >&2
    return 1
  fi
  run bash "$SCRIPTS/remote.sh" status testteam
  has "$output" "could not confirm that the server has this machine's newest team key"
  has "$output" "(queued messages are kept)"
  bash "$SCRIPTS/send.sh" testteam alice bob pending-does-not-hold >/dev/null
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  local db seq="" deadline bob
  db="$(agmsg_db_path testteam)"
  deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    seq="$(sqlite3 -cmd '.timeout 5000' "$db" "SELECT m.server_seq FROM sync_messages m JOIN events e ON e.id=m.local_id WHERE e.body='pending-does-not-hold' AND m.server_seq IS NOT NULL LIMIT 1;")"
    [ -z "$seq" ] || break
    sleep 0.1
  done
  [ -n "$seq" ]
  [ -f "$pending" ]
  bob="$(jq -r '.agents.bob.member_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ -n "$bob" ]
  [ "$bob" != null ]
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  has "$output" pending-does-not-hold
  deadline=$((SECONDS + 20))
  local marked=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    marked="$(curl -sS "$ENDPOINT/_test/read-state-posts" |
      jq --arg member "$bob" --argjson n "$seq" '[.posts[].updates[]? | select(.member_id==$member and (.server_seq|tonumber)>=$n)]|length')"
    [ "$marked" -eq 0 ] || break
    sleep 0.1
  done
  [ "$marked" -gt 0 ]
  [ -f "$pending" ]
  stop_engine testteam
}

@test "a hanging escrow descendant does not stop message delivery or overlap the next confirmation" {
  skip_if_no_age
  start_mock MOCK_FEATURES="$ESCROW_FEATURES"
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine testteam
  run bash "$SCRIPTS/key.sh" rotate testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" escrow-sync testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq '.epoch_count')" -eq 2 ]
  # Only the background confirmation boundary is refused. The engine, stores,
  # message transport and read-state exchange remain their real implementations.
  mv "$SCRIPTS/remote.sh" "$SCRIPTS/remote.actual.sh"
  cat > "$SCRIPTS/remote.sh" <<'WRAPPER'
#!/usr/bin/env bash
if [ "${1:-}" = escrow-sync ]; then
  root="$(dirname "$0")/.."
  printf 'started\n' >> "$root/timeout-offers"
  if [ ! -f "$root/timeout-release" ]; then
    node -e 'const fs=require("node:fs");const t=setInterval(()=>{if(fs.existsSync(process.argv[1])){clearInterval(t);process.exit(0)}},20)' "$root/timeout-release"
    printf 'done\n' > "$root/timeout-descendant-closed"
    exit 1
  fi
  printf 'done\n' > "$root/timeout-descendant-closed"
  exit 0
fi
exec bash "$(dirname "$0")/remote.actual.sh" "$@"
WRAPPER
  chmod +x "$SCRIPTS/remote.sh"
  cat > "$TEST_SKILL_DIR/timeout-loop.mjs" <<'LOOP'
import { pathToFileURL } from "node:url";
import { spawn } from "node:child_process";
const scripts = process.env.SCRIPTS;
const {loadConfig, runLoop, runEscrowSync} = await import(pathToFileURL(`${scripts}/internal/remote-sync.mjs`));
let clock = Date.now();
await runLoop(await loadConfig("testteam"), {}, {
  scriptsRoot: scripts, clockMsCall: () => clock,
  sleepCall: async () => { clock += 16 * 60_000; await new Promise(resolve => setTimeout(resolve, 100)); },
  escrowSyncCall: (team, fetch, report) => runEscrowSync(team, scripts, fetch, spawn, report, {timeoutMs: 500}),
});
LOOP
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  TIMEOUT_RELEASE="$TEST_SKILL_DIR/timeout-release"
  SKILL_DIR="$TEST_SKILL_DIR" AGMSG_SYNC_STORAGE_DIR="$(agmsg_storage_dir)" \
    AGMSG_SYNC_TRUST_DIR="$TEST_SKILL_DIR/run/remote-trust" \
    AGMSG_SYNC_DRIVER="$SCRIPTS/internal/storage-sync-driver.sh" AGMSG_SYNC_NODE_BIN="$(command -v node)" \
    AGMSG_SYNC_CIPHER_HELPER="$SCRIPTS/internal/sync-cipher-cli.mjs" \
    AGMSG_SYNC_LOG_FILE="$TEST_SKILL_DIR/timeout-loop.log" \
    node "$TEST_SKILL_DIR/timeout-loop.mjs" > "$TEST_SKILL_DIR/timeout-loop.stderr" 2>&1 &
  TIMEOUT_LOOP_PID=$!
  local pending="$TEST_SKILL_DIR/run/remote-sync.testteam.escrow-pending.json"
  if ! wait_for_file_contains "$pending" 'timed_out'; then
    cat "$TEST_SKILL_DIR/timeout-loop.stderr" >&2
    [ ! -f "$TEST_SKILL_DIR/timeout-loop.log" ] || cat "$TEST_SKILL_DIR/timeout-loop.log" >&2
    cat "$TEST_SKILL_DIR/run/remote-sync.testteam.log" >&2
    [ ! -f "$pending" ] || cat "$pending" >&2
    return 1
  fi
  bash "$SCRIPTS/send.sh" testteam alice bob pending-does-not-hold >/dev/null
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  local db seq="" deadline bob
  db="$(agmsg_db_path testteam)"
  deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    seq="$(sqlite3 -cmd '.timeout 5000' "$db" "SELECT m.server_seq FROM sync_messages m JOIN events e ON e.id=m.local_id WHERE e.body='pending-does-not-hold' AND m.server_seq IS NOT NULL LIMIT 1;")"
    [ -z "$seq" ] || break
    sleep 0.1
  done
  [ -n "$seq" ]
  [ -f "$pending" ]
  bob="$(jq -r '.agents.bob.member_id' "$TEST_SKILL_DIR/teams/testteam/config.json")"
  [ -n "$bob" ]
  [ "$bob" != null ]
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  has "$output" pending-does-not-hold
  deadline=$((SECONDS + 20))
  local marked=0
  while [ "$SECONDS" -lt "$deadline" ]; do
    marked="$(curl -sS "$ENDPOINT/_test/read-state-posts" |
      jq --arg member "$bob" --argjson n "$seq" '[.posts[].updates[]? | select(.member_id==$member and (.server_seq|tonumber)>=$n)]|length')"
    [ "$marked" -eq 0 ] || break
    sleep 0.1
  done
  [ "$marked" -gt 0 ]
  [ -f "$pending" ]
  [ "$(wc -l < "$TEST_SKILL_DIR/timeout-offers" | tr -d ' ')" -eq 1 ]
  touch "$TIMEOUT_RELEASE"
  deadline=$((SECONDS + 20))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ -f "$pending" ] || break
    sleep 0.1
  done
  [ ! -f "$pending" ]
  [ "$(wc -l < "$TEST_SKILL_DIR/timeout-offers" | tr -d ' ')" -eq 2 ]
  cleanup_timeout_loop
}
