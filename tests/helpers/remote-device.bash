#
# Connecting by device approval: the server says it offers it in the
# `features` array of its unauthenticated GET /v1/health; the user approves
# at a URL with a short code; the server hands the machine a data address.
# The server here is the fixture in helpers/mock_remote_server.py, standing in
# for any server that speaks the protocol.

load "$BATS_TEST_DIRNAME/test_helper.bash"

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

# start_two_origin_mock [VAR=value ...]: agmsg cloud's api/sync host split -- two
# independent mock processes standing in for one shared backend (MOCK_SHARED_DEVICE_FILE
# lets the sync side verify a device it never itself approved). Sets API_ENDPOINT and
# SYNC_ENDPOINT; ENDPOINT is left at API_ENDPOINT, the address a test passes to --endpoint.
start_two_origin_mock() {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval MOCK_DATA_PLANE_URL="$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  API_ENDPOINT="$ENDPOINT"
}

# start_two_origin_mock_with_escrow [VAR=value ...]: the same split, with both hosts
# listing key-escrow (connect's own escrow check reads the control origin's health).
start_two_origin_mock_with_escrow() {
  local shared="$TEST_SKILL_DIR/shared-device.json"
  rm -f "$shared"
  start_second_mock MOCK_ROLE=sync MOCK_FEATURES=key-escrow MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  SYNC_ENDPOINT="$ENDPOINT2"
  start_mock MOCK_ROLE=api MOCK_FEATURES=device-approval,key-escrow MOCK_DATA_PLANE_URL="$SYNC_ENDPOINT" \
    MOCK_SHARED_DEVICE_FILE="$shared" "$@"
  API_ENDPOINT="$ENDPOINT"
}

# saved_approvals: the saved approval files of the test's install.
saved_approvals() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-address.* 2>/dev/null || true; }

device_state() { curl -sS "$ENDPOINT/_test/device-state"; }
authz_state() { curl -sS "$ENDPOINT/_test/authz-state"; }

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

recorded_device_endpoint() {   # [team]
  jq -r '.remote_binding.device_endpoint // empty' "$TEST_SKILL_DIR/teams/${1:-testteam}/config.json"
}


# What the client sends to POST /v1/device/code, in each situation, is pinned here: the
# body must be EXACTLY the expected shape (so a field that is dropped fails as much as one
# that is added). The two public keys are the install's own and are checked by their format.
_sent_shape() {   # <machine-name> <team-id>: the last body, values normalized
  device_state | jq -cS --arg m "$1" --arg t "$2" \
    '.last_code_body | .machine_name = (if .machine_name == $m then "$MACHINE" else .machine_name end)
     | .device_recipient = (if (.device_recipient | startswith("age1")) then "$AGE" else "bad" end)
     | .device_sign_key = (if (.device_sign_key | test("^[A-Za-z0-9_-]{43}$")) then "$KEY" else "bad" end)
     | if has("team_ids") then .team_ids = [.team_ids[] | if . == $t then "$TEAM" else . end] else . end'
}
_expect_shape() {   # <machine-name> <team-id> <expected normalized body>
  local sent
  sent="$(_sent_shape "$1" "$2")"
  [ "$sent" = "$(printf '%s' "$3" | jq -cS .)" ]
}


# A marker that matches on this machine: the shipped list names a path no test
# machine has, so the test installs its own list in its own copy of the scripts.
marker_dir() {
  mkdir -p "$BATS_TEST_TMPDIR/hosted/skills"
  printf '# test list\nhosted dir %s\nabsent dir %s\n' \
    "$BATS_TEST_TMPDIR/hosted/skills" "$BATS_TEST_TMPDIR/not-there" > "$SCRIPTS/drivers/env-markers.conf"
}


# Every external program the device flow starts, not only node: the approval's
# device code and the approved address are secrets, and an argument is readable
# by every process on the machine. The shell helpers that pick fields out of a
# server's answer used to put the whole answer in an sqlite3 argument.
spy_path() {
  local spy="$BATS_TEST_TMPDIR/spy" tool real
  mkdir -p "$spy"
  for tool in sqlite3 node curl python3 sed grep cat tr cut head tail mktemp rm chmod age age-keygen; do
    real="$(command -v "$tool")" || continue
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> %s/argv.log\nexec %s "$@"\n' "$BATS_TEST_TMPDIR" "$real" > "$spy/$tool"
    chmod +x "$spy/$tool"
  done
  printf '%s' "$spy"
}


# Agmsg cloud's api/sync host split: device code/token/approval, grant-add and
# reapprove go to the address given (the api host); data, registration and key
# calls move to the data_plane_url the device/token poll names (the sync host).
# A single-origin server (no data_plane_url) is every other test in this file --
# unchanged, since MOCK_ROLE/MOCK_DATA_PLANE_URL are both empty there.


# The seed is byte-for-byte what the 50de9a0c engine writes: same file, type, status, code null, ISO instant with
# milliseconds, endpoint_host.


# A machine whose last token answer was a stop (removed, or idle past the expiry) with a dead pidfile.
stale_engine_with_refusal() {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null 2>&1 || true
  printf '999999\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  jq --arg a "$ENDPOINT" --arg s "$1" '.last_refusal = {($a): {state: $s, expected: null}}' \
    "$TEST_SKILL_DIR/run/device/device.json" > "$BATS_TEST_TMPDIR/dev.json"
  cp "$BATS_TEST_TMPDIR/dev.json" "$TEST_SKILL_DIR/run/device/device.json"
}


# A limit the server states is shown as it came: the limit, the count and the step to take.
LIMIT_TEXT='This org is at its terminal limit: 0 of 0 terminals on the free plan. No terminal was added. Open Billing in your agmsg cloud console (localhost:15180) to move to a plan that allows more.'


# -- the install anchor in the device-code body (one builder, device-token.mjs code-body) ------------

last_code_field() { device_state | jq -r ".last_code_body | $1"; }

# The body the CLI path builds for this install at the mock's origin, from the same module.
cli_body() {
  AGMSG_INSTALL_DIR="$TEST_SKILL_DIR" "$(command -v node)" "$SCRIPTS/internal/device-token.mjs" code-body "$ENDPOINT" \
    --machine contract-machine --features "device-approval machine-anchor env-markers"
}


# ---- the e2ee flag on the device-code body: sent only for a team connected with --e2ee ------------


# ---- agent_name on the device-code body: display only, sent when the server lists agent-name ------


# The server counts UTF-16 units after NFC (JS length). The check runs in the module with the
# same rule, so the shell's locale and its own character counting never decide.


# --all approves only the teams that need it (as with --machine-name); each of those runs the
# per-team reapprove with the name passed on.

# ---- a 429 while connecting: asked again after the server's wait, stated when it stays ----------
#
# MOCK_RATE_LIMIT_PATHS names the routes that answer 429 (the server contract's shape: Retry-After, the
# agmsg JSON body with retry_after_s, the protocol header); MOCK_RATE_LIMIT_FIRST says how many answers
# each gives before it lets the request through (0 = never). retry_after_s is 1, which the client takes
# as the wait, so these run in seconds.


# A `sleep` that records what it was asked for and returns at once, first on PATH: the waits the client
# requests are asserted, not only that the run ends well.
sleep_recorder() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$1" >> "%s/sleeps"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/sleep"
  : > "$BATS_TEST_TMPDIR/sleeps"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
}
# The whole-second waits asked for (the engine's own sub-second polling is not a rate-limit wait).
waits() { grep -E '^[1-9][0-9]*$' "$BATS_TEST_TMPDIR/sleeps" || true; }


# Key proof on the code request (rc.11), re-signed on every attempt (rc.12): a 429 or a
# key_proof_reused is retried with a freshly-signed issued_at/key_proof, never the same body twice.


# A device approval another run left waiting is finished by the next run: the request (its device code
# is a polling secret) is kept in a private record, and a rerun polls that same grant first.
_grant_records() { ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* 2>/dev/null || true; }

_start_waiting_connect() {   # leaves CONNECT_PID, waiting at its first poll
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam > "$BATS_TEST_TMPDIR/first.out" 2>&1 &
  CONNECT_PID=$!
  local waited=0
  until [ "$(device_state | jq -r '.polls')" -ge 1 ]; do
    sleep 1; waited=$((waited + 1))
    [ "$waited" -lt 30 ]
  done
}

_stop_connect() {   # the run is cut off while it waits
  kill "$CONNECT_PID" 2>/dev/null || true
  wait "$CONNECT_PID" 2>/dev/null || true
}


_resumed_poll_fails_then_approved() {   # <status>
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_PENDING=1000000 MOCK_DEVICE_INTERVAL=1
  _start_waiting_connect
  _stop_connect
  curl -sS "$ENDPOINT/_test/device-approve" >/dev/null
  curl -sS "$ENDPOINT/_test/device-poll-fail?status=$1&count=2" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  lacks "$output" "asking for a new one"
  [ "$(device_state | jq -r '.codes')" = 1 ]
  [ "$(device_state | jq -r '.last_polled_code')" = "mockdevicecode-1" ]
  [ "$(device_state | jq -r '.polls')" -ge 4 ]
  [ -z "$(_grant_records)" ]
}


# An organization reset, as the server does it: the device is revoked at once (a token still cached
# here stops working) and the reset's teams are gone. The teams below sync by fetch, so no engine
# runs in the background and records the refusal before the command under test asks.
# One origin (MOCK_DEVICE_ID_PER_APPROVAL, so a new approval is a new device row, as on the real
# server) or the api/sync split: every mock the test started is told.
reset_org() {
  local o
  for o in "$ENDPOINT" ${ENDPOINT2:+"$ENDPOINT2"}; do
    curl -sS "$o/_test/revoke-device" >/dev/null
  done
}

start_one_origin_device_mock() {
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ID_PER_APPROVAL=1
  API_ENDPOINT="$ENDPOINT"
}


# --- reapprove --link-only: open the request, show the one link, keep it, return ---------------

_revoked_and_waiting() {   # a connected team whose approval was removed; every poll now says pending
  start_mock MOCK_FEATURES=device-approval MOCK_DEVICE_ID_PER_APPROVAL=1
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  curl -sS "$ENDPOINT/_test/revoke-device" >/dev/null
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
}


# --- keys in a key file (AGMSG_KEY_FILE): written before the approval, resumed after a reset ----

_keyfile_path() { printf '%s' "$BATS_TEST_TMPDIR/keys/agmsg-keys.json"; }


# --- an approval asked for a bound team says what that team's binding says it is ----------------

_kind_team() {   # <own|default|unrecorded> [extra mock settings]: a connected team whose approval was removed
  local kind="$1"; shift
  start_mock MOCK_FEATURES=device-approval,e2ee-team-flag MOCK_DEVICE_ID_PER_APPROVAL=1 "$@"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  case "$kind" in
    own|default) jq --arg k "$kind" '.remote_binding.team_mode = $k' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg" ;;
    unrecorded) jq 'del(.remote_binding.team_mode)' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg" ;;
  esac
  curl -sS "$ENDPOINT/_test/revoke-device" >/dev/null
}

_sent_form() { device_state | jq -r '.last_code_body | if has("e2ee_team_ids") then (if (.e2ee_team_ids | length) > 0 and .e2ee_team_ids[0] == .team_ids[0] then "listed" else "empty" end) else "absent" end'; }


# --- the same on a server that lists one-team-kind: the kind travels in own_key_team_ids ------------

ONE_KIND_NOW="device-approval,e2ee-team-flag,team-mode-header,one-team-kind"

_kind_team_one() {   # <own|default|unrecorded>: _kind_team, then the server starts listing one-team-kind
  _kind_team "$1"
  curl -sS "$ENDPOINT/_test/features?value=$ONE_KIND_NOW" >/dev/null
}

# what a request body says about the team's kind on such a server: listed, empty, or absent (both fields)
_sent_form_one() { device_state | jq -r '.last_code_body | if has("e2ee_team_ids") then "WRONG-e2ee_team_ids" elif has("own_key_team_ids") then (if (.own_key_team_ids | length) > 0 and .own_key_team_ids[0] == .team_ids[0] then "listed" else "empty" end) else "absent" end'; }


# The saved request keeps one word for the form it sent (its 10th line); the resume rule reads it.
_saved_form() { awk 'NR==10' "$(ls "$TEST_SKILL_DIR"/run/remote-credentials/device-grant.* | head -1)"; }

_saved_form_of() {   # <own|default|unrecorded> <word>: the request saved while it waits says that word
  _kind_team_one "$1"
  curl -sS "$ENDPOINT/_test/device-pending" >/dev/null
  AGMSG_TEST_REAPPROVE_NO_ENGINE=1 run bash "$SCRIPTS/remote.sh" reapprove --link-only testteam
  [ "$status" -eq 0 ]
  [ "$(_saved_form)" = "$2" ]
}


# The by-id pull lines the core prints. Behind agmsg cloud's api/sync split a bare
# `--endpoint <sync address>` opens its approval at the sync host, which does not serve it, so
# every line that names the next pull carries the control address too, and each is run here
# exactly as printed (only the placeholder replaced).

printed_pull_line() { printf '%s\n' "$1" | grep -F -- "remote.sh' pull " | head -1; }


