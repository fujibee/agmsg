#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  # Pin bare instance-id keying (#93): no test here is about agent-pid
  # resolution, and with no agent ancestor (CI) the ps walk to pid 1 finds
  # nothing anyway, at about 30 ps calls per join.sh. Deterministic under an
  # agent process too.
  export AGMSG_AGENT_PID=""
  # Reset here, not at the end of the case that changes it: bats runs every
  # test in this same shell, so a knob left set would quietly reconfigure the
  # server for each later test — and a case that fails early never gets to
  # put it back.
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  MOCK_CONNECT_STATUS=""
  export MOCK_CONNECT_STATUS
  MOCK_CONNECT_MESSAGE=""
  export MOCK_CONNECT_MESSAGE
  MOCK_CONNECT_CODE=""
  export MOCK_CONNECT_CODE
  MOCK_PULL_MIN_AVAILABLE_SEQ=""
  export PEER_SKILL_DIR=""
  # Some cases deliberately remove python3 from PATH to verify the control-plane
  # gate. Resolve the fixture interpreter in each test process before that
  # system under test changes its environment.
  MOCK_PYTHON3="$(command -v python3)"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a

  # Start the mock remote server on an OS-assigned port.
  MOCK_PULL_MIXED="${MOCK_PULL_MIXED:-}" \
  MOCK_PULL_AGE="${MOCK_PULL_AGE:-}" \
  MOCK_PULL_AGE_ENVELOPE_FILE="${MOCK_PULL_AGE_ENVELOPE_FILE:-}" \
  MOCK_PULL_TEAM_ID="${MOCK_PULL_TEAM_ID:-}" \
  MOCK_HEALTH_TEAM_ID="${MOCK_HEALTH_TEAM_ID:-}" \
  MOCK_CONNECT_NO_AGE="${MOCK_CONNECT_NO_AGE:-}" \
  MOCK_CONNECT_TEAM_NAME="${MOCK_CONNECT_TEAM_NAME:-}" \
  MOCK_CONNECT_STATUS="${MOCK_CONNECT_STATUS:-}" \
  MOCK_CONNECT_MESSAGE="${MOCK_CONNECT_MESSAGE:-}" \
  MOCK_CONNECT_CODE="${MOCK_CONNECT_CODE:-}" \
  MOCK_TEAM_CIPHER_PROFILE="${MOCK_TEAM_CIPHER_PROFILE-age-v1}" \
  MOCK_TEAM_FEATURES="${MOCK_TEAM_FEATURES:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_STATUS="${MOCK_ROSTER_SNAPSHOT_WRITE_STATUS:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_CODE="${MOCK_ROSTER_SNAPSHOT_WRITE_CODE:-}" \
  MOCK_PULL_MIN_AVAILABLE_SEQ="${MOCK_PULL_MIN_AVAILABLE_SEQ:-}" \
    "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 \
    </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_SERVER_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  MOCK_PORT="$(cat "$TEST_SKILL_DIR/server.port")"
  ENDPOINT="http://127.0.0.1:$MOCK_PORT"
  CAPABILITY_SECRET="agsy_do_not_print_this_token"
}

cleanup_sync_engines() {
  local root="$1" label="$2" cleanup_status=0 pidfile pid
  [ -d "$root" ] || return 0
  for pidfile in "$root"/run/remote-sync.*.pid; do
    [ -f "$pidfile" ] || continue
    pid="$(cat "$pidfile" 2>/dev/null || true)"
    if ! [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]]; then
      echo "invalid $label sync engine PID in $pidfile: $pid" >&2
      cleanup_status=1
      continue
    fi
    kill "$pid" 2>/dev/null || true
    if ! wait_for_pid_exit "$pid"; then
      echo "$label sync engine $pid did not exit after TERM; sending KILL" >&2
      kill -KILL "$pid" 2>/dev/null || true
      if ! wait_for_pid_exit "$pid"; then
        echo "$label sync engine $pid survived KILL; preserving $root" >&2
        cleanup_status=1
      fi
    fi
  done
  return "$cleanup_status"
}

# The #1941 tests below run a launcher in a session of its own, started with perl's
# setsid (the same tool remote.sh itself uses on macOS): the launcher is its own
# session and process-group leader, so signalling its group reaches exactly what it
# started. There is no bash job control, no trap and no control subshell here: an
# earlier version had those, and one ubuntu run of it spun a shell at 100% CPU for
# the 30-minute job limit.
#
# A pid is NOT safe to signal just because this shell started it: bash reaps a
# finished child on SIGCHLD, after which the number can belong to anybody. So every
# signal is preceded by a check that the group is still the launcher's -- some live
# process whose group id is the launcher's pid carries this test's nonce -- and a
# group that has been signalled is not signalled again.
_perl_for_1941() {
  command -v perl >/dev/null 2>&1 && return 0
  # CI must have it: a skip there would turn the guarantee into a green no-op.
  [ -z "${CI:-}" ] || { echo "#1941: perl is required in CI to give the launcher a session of its own" >&2; return 1; }
  skip "#1941: needs perl to give the launcher a session of its own"
}

# Is the launcher's group still alive and ours? (a nonce-carrying member in group $_C1941)
_launcher_group_alive_1941() {
  [ -n "${_C1941:-}" ] || return 1
  ps -axo pgid=,command= 2>/dev/null \
    | awk -v g="$_C1941" -v n="$_N1941" '$1 == g && index($0, n) && !/awk/ { found = 1 } END { exit found ? 0 : 1 }'
}

_start_1941_launcher() {
  _N1941="agmsg-1941-$$-$RANDOM"
  _S1941=""
  local dir="$TEST_SKILL_DIR"
  # The sleeper is a shell of its own so that it carries the nonce too, and a
  # leak of it is visible to _count_1941_survivors. The command after the
  # sleep keeps bash from replacing itself with the sleep. $3 is created once
  # `sync start` has returned successfully: that is the moment #1941's trigger
  # reaps the group (the command that started the engine has ended), and the
  # engine's pidfile alone appears earlier, before the engine has left the
  # group. The marker is named after this run's nonce, so no earlier run's
  # marker can stand in for it.
  _M1941="$dir/1941.started.$_N1941"
  perl -MPOSIX -e 'POSIX::setsid() or die "setsid: $!"; exec @ARGV' \
    bash -c 'bash "$1" sync start testteam && : > "$3"; bash -c "sleep 120; : \"\$1\"" sleeper "$2" & wait' \
    launcher "$SCRIPTS/remote.sh" "$_N1941" "$_M1941" &
  _C1941=$!
  # Until perl has called setsid the launcher is still in this shell's group, and
  # signalling "its" group would reach nothing (or worse). Wait for it to lead a
  # group of its own -- bounded in wall-clock time, not in loop counts -- and treat
  # anything else as a failure.
  local began=$SECONDS
  while [ "$SECONDS" -lt $((began + 5)) ]; do
    [ "$(ps -o pgid= -p "$_C1941" 2>/dev/null | tr -d ' ')" = "$_C1941" ] && break
    sleep 0.02
  done
  if [ "$(ps -o pgid= -p "$_C1941" 2>/dev/null | tr -d ' ')" != "$_C1941" ]; then
    # Not separated: clean up what is certainly ours (its argv carries the nonce)
    # as a single process, never as a group.
    if ps -o command= -p "$_C1941" 2>/dev/null | grep -qF -- "$_N1941"; then
      kill -TERM "$_C1941" 2>/dev/null || true
    fi
    wait "$_C1941" 2>/dev/null || true
    _C1941=""
    echo "#1941: the launcher did not become the leader of its own group within 5 s" >&2
    return 1
  fi
  echo "$_C1941" > "$dir/1941.launcher.pid"
}

# Signal the launcher's group once, and only while it is verifiably still ours.
# Returns 0 only when a signal was actually sent; 1 when the group was not
# verifiably the launcher's (nothing sent), 2 when the signal itself failed. The
# token is spent either way, so a second call does nothing. Cleanup paths ignore
# the result (best effort); the main test requires it.
_signal_1941_group() {
  [ -n "${_C1941:-}" ] && [ -z "${_S1941:-}" ] || return 1
  _S1941=1
  _launcher_group_alive_1941 || return 1
  kill -TERM -- "-$_C1941" 2>/dev/null || return 2
  return 0
}

_reap_1941_launcher() {
  [ -n "${_C1941:-}" ] || return 0
  local began=$SECONDS
  _signal_1941_group || true
  wait "$_C1941" 2>/dev/null || true
  _C1941=""
  _R1941=$((SECONDS - began))
}

# The bystander of the "never signals a group that is not the launcher's" test: it
# carries a nonce of its own, is registered before anything can fail, and is only
# ever signalled after its argv is seen to carry that nonce.
_reap_bystander_1941() {
  [ -n "${_V1941:-}" ] || return 0
  # The bystander leads a group of its own and its shell waits on a child, so the
  # whole group goes -- but only while some live member of that group carries the
  # bystander's nonce (the same proof as for the launcher's group).
  if ps -axo pgid=,command= 2>/dev/null \
       | awk -v g="$_V1941" -v n="$_VN1941" '$1 == g && index($0, n) && !/awk/ { found = 1 } END { exit found ? 0 : 1 }'; then
    kill -TERM -- "-$_V1941" 2>/dev/null || true
  fi
  wait "$_V1941" 2>/dev/null || true
  _V1941=""
}

# How many processes still carry the launcher's nonce in their arguments.
_count_1941_survivors() {
  ps -axo command= | awk -v n="$_N1941" 'index($0, n) && !/awk/ { c++ } END { print c + 0 }'
}

teardown() {
  _reap_1941_launcher
  _reap_bystander_1941
  kill "$MOCK_SERVER_PID" 2>/dev/null || true
  wait "$MOCK_SERVER_PID" 2>/dev/null || true
  if [ -n "${MOCK_SERVER_B_PID:-}" ]; then
    kill "$MOCK_SERVER_B_PID" 2>/dev/null || true
    wait "$MOCK_SERVER_B_PID" 2>/dev/null || true
    MOCK_SERVER_B_PID=""
  fi

  local cleanup_status=0
  if ! cleanup_sync_engines "$TEST_SKILL_DIR" "primary"; then
    cleanup_status=1
  fi
  if [ -n "${PEER_SKILL_DIR:-}" ] && [ -d "$PEER_SKILL_DIR" ]; then
    if cleanup_sync_engines "$PEER_SKILL_DIR" "peer"; then
      rm -rf "$PEER_SKILL_DIR"
    else
      cleanup_status=1
    fi
  fi
  if [ "$cleanup_status" -eq 0 ]; then
    teardown_test_env
  fi
  return "$cleanup_status"
}

restart_mock_server() {
  kill "$MOCK_SERVER_PID" 2>/dev/null || true
  wait "$MOCK_SERVER_PID" 2>/dev/null || true
  : > "$TEST_SKILL_DIR/server.port"
  MOCK_PULL_MIXED="${MOCK_PULL_MIXED:-}" \
  MOCK_PULL_AGE="${MOCK_PULL_AGE:-}" \
  MOCK_PULL_AGE_ENVELOPE_FILE="${MOCK_PULL_AGE_ENVELOPE_FILE:-}" \
  MOCK_PULL_TEAM_ID="${MOCK_PULL_TEAM_ID:-}" \
  MOCK_HEALTH_TEAM_ID="${MOCK_HEALTH_TEAM_ID:-}" \
  MOCK_CONNECT_NO_AGE="${MOCK_CONNECT_NO_AGE:-}" \
  MOCK_CONNECT_TEAM_NAME="${MOCK_CONNECT_TEAM_NAME:-}" \
  MOCK_CONNECT_STATUS="${MOCK_CONNECT_STATUS:-}" \
  MOCK_TEAM_CIPHER_PROFILE="${MOCK_TEAM_CIPHER_PROFILE-age-v1}" \
  MOCK_TEAM_FEATURES="${MOCK_TEAM_FEATURES:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_STATUS="${MOCK_ROSTER_SNAPSHOT_WRITE_STATUS:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_CODE="${MOCK_ROSTER_SNAPSHOT_WRITE_CODE:-}" \
  MOCK_PULL_MIN_AVAILABLE_SEQ="${MOCK_PULL_MIN_AVAILABLE_SEQ:-}" \
    "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 \
      </dev/null > "$TEST_SKILL_DIR/server.port" 2>"$TEST_SKILL_DIR/server.log" 3>&- &
  MOCK_SERVER_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server.port" '^[0-9][0-9]*$'
  MOCK_PORT="$(cat "$TEST_SKILL_DIR/server.port")"
  ENDPOINT="http://127.0.0.1:$MOCK_PORT"
}

skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    agmsg_age_unavailable "age/age-keygen not installed"
}

# --- doctor ------------------------------------------------------------

@test "remote doctor: passes when age is installed" {
  command -v age >/dev/null 2>&1 || agmsg_age_unavailable "age not installed"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"age / age-keygen on PATH"* ]]
  [[ "$output" == *"All prerequisite checks passed."* ]]
}

@test "remote doctor: is read-only (no token required, no state touched)" {
  run bash "$SCRIPTS/remote.sh" doctor testteam
  run grep -c "remote_binding" "$SCRIPTS/../teams/testteam/config.json"
  [ "$output" -eq 0 ]
}

# --- connect: endpoint/response validation (B6) --------------------------

@test "connect: refuses a non-HTTPS, non-loopback endpoint" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://example.invalid" good-token myteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be https://"* ]]
}

@test "connect: refuses an endpoint with no scheme at all" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "example.invalid" good-token myteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"must start with https://"* ]]
}

@test "connect: http://127.0.0.1 (loopback) is accepted without https" {
  # Loopback passes endpoint validation, then connect proceeds to register a
  # real local team. testteam was minted with a team_id in setup().
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
}

# --- roster-snapshot: connect writes the first one, when offered -----------

@test "connect: writes the first roster snapshot when the server lists the feature" {
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -qF 'roster snapshot could not be written' <<<"$output"
  local team_id
  team_id="$(_binding_field testteam remote_team_id)"
  run curl -sS "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $team_id" -H "Agmsg-Protocol-Version: 1"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"sequence": "0"'* ]]
}

@test "connect: without the feature, nothing is written and today's path is unchanged" {
  # MOCK_TEAM_FEATURES is unset (default empty) in setup(): no features field
  # at all, same as a server that predates roster-snapshot.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local team_id
  team_id="$(_binding_field testteam remote_team_id)"
  run curl -sS "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $team_id" -H "Agmsg-Protocol-Version: 1"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"sequence": null'* ]]
}

@test "connect: a server that keeps encrypted teams only refuses a plain snapshot, and the line names the way out instead of a retry" {
  MOCK_TEAM_FEATURES="roster-snapshot"
  MOCK_ROSTER_SNAPSHOT_WRITE_STATUS="403"
  MOCK_ROSTER_SNAPSHOT_WRITE_CODE="e2ee_required"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "stores end-to-end encrypted teams only" <<<"$output"
  grep -qF "connect it again without --plain" <<<"$output"
  refute grep -qF "write-roster-snapshot --team" <<<"$output"
  # The engine command itself says why, in a form a caller can branch on.
  run bash "$SCRIPTS/remote-sync.sh" write-roster-snapshot --team testteam
  [ "$status" -eq 15 ]
  grep -qF '"reason":"e2ee_required"' <<<"$output"
}

@test "connect: a roster snapshot write that fails is a stated line, not a silent drop, and connect still succeeds" {
  MOCK_TEAM_FEATURES="roster-snapshot"
  MOCK_ROSTER_SNAPSHOT_WRITE_STATUS="500"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "roster snapshot could not be written" <<<"$output"
  grep -qF "write-roster-snapshot --team" <<<"$output"
  # Not just a string that mentions the command -- the exact line printed,
  # run as-is, must actually resolve and run the real script (bare
  # "remote-sync.sh" is not on PATH, which fails as "command not found", exit
  # 127, before ever reaching the network -- this catches that regression
  # directly rather than trusting a substring match). The mock still answers
  # 500 here, so this run fails too, but for the SAME reason the first one
  # did (the server refused the write), not because the shell could not find
  # the script.
  local retry_cmd
  retry_cmd="$(grep -o 'Run: .*to retry\.' <<<"$output" | sed -e 's/^Run: //' -e 's/ to retry\.$//')"
  [ -n "$retry_cmd" ]
  run bash -c "$retry_cmd"
  [ "$status" -ne 127 ]
  [[ "$output" == *"HTTP 500"* ]]
}

@test "connect: without --e2ee, an address outside the allowlist is still refused (control)" {
  # 0.0.0.0 is not in the private-range allowlist (10/8, 172.16/12, 192.168/16,
  # 169.254/16, 127/8) and nothing listens on port 1 there, so this fails fast
  # either way. The control for the next test: plain sync must still refuse it.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://0.0.0.0:1" testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be https://"* ]]
}

@test "connect --e2ee: an address the plaintext check would refuse is accepted, since e2ee seals the body before it leaves" {
  skip_if_no_age
  # Same address as the control above. Without --e2ee this fails validation
  # before ever reaching the network. Under --e2ee it must get past the check
  # and fail at the network instead, for an unrelated reason (nothing listens
  # on 0.0.0.0:1), never for the address (#1019).
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://0.0.0.0:1" --e2ee testteam
  [ "$status" -ne 0 ]
  refute grep -qF 'must be https://' <<<"$output"
  grep -qF 'agmsg: connect failed' <<<"$output"
}

@test "connect: a 403 carrying the server's own sentence (over_teams_cap) shows it, not just the bare status" {
  MOCK_CONNECT_STATUS=403
  MOCK_CONNECT_CODE=over_teams_cap
  MOCK_CONNECT_MESSAGE="Free allows one team; upgrade to connect a second one."
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  grep -qF 'agmsg: Free allows one team; upgrade to connect a second one.' <<<"$output"
  grep -qF 'agmsg: connect failed' <<<"$output"
  # Nothing half-connected: the refused connect never wrote a binding.
  [ -z "$(_binding_field testteam remote_team_id)" ] || [ "$(_binding_field testteam remote_team_id)" = "null" ]
}

@test "connect: a 403 with no server sentence shows only the bare status, as today" {
  MOCK_CONNECT_STATUS=403
  MOCK_CONNECT_CODE=over_teams_cap
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  grep -qF 'agmsg: connect failed' <<<"$output"
  refute grep -qF 'upgrade' <<<"$output"
}

@test "connect: the server's sentence is cut at 400 characters, never mid-word" {
  MOCK_CONNECT_STATUS=403
  MOCK_CONNECT_CODE=over_teams_cap
  MOCK_CONNECT_MESSAGE="$(python3 -c 'print("word " * 100)')"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  local shown
  shown="$(grep -oE 'agmsg: (word ){1,}word?' <<<"$output" | head -1)"
  [ -n "$shown" ]
  [ "${#shown}" -le 407 ] # "agmsg: " prefix (7) + 400
  [[ "$shown" != *"wor agmsg"* ]] # never cut a word in half
}

# A real ESC or C1 byte cannot be pinned through the full connect round trip:
# _remote_json_field's sqlite3 extraction (shared by every reader of a server
# body, not something this change touches) already rewrites a raw control
# byte as a literal two-character "^X" caret notation before anything sees
# it, in its own list-mode output -- a separate, pre-existing issue, not
# refusalDetail's or this test's to fix. What DOES survive that extraction
# intact, and so is pinned here, is a multi-byte sequence: U+2028 (the one
# refusalDetail strips that the old bash tr never touched at all), plus
# quotes and a backslash kept as ordinary text.
@test "connect: the server's sentence strips U+2028 and keeps quotes/backslash as text -- the same rule refusalDetail uses, not a looser bash copy" {
  MOCK_CONNECT_STATUS=403
  MOCK_CONNECT_CODE=over_teams_cap
  MOCK_CONNECT_MESSAGE="$(python3 -c 'print("free plan\u2028 limit reached \"quoted\" and a \\backslash\\")')"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  grep -qF 'agmsg: free plan limit reached "quoted" and a \backslash\' <<<"$output"
  refute grep -qP '\xe2\x80\xa8' <<<"$output"
}

@test "connect: a sentence of exactly 400 characters is shown whole, not cut one short" {
  MOCK_CONNECT_STATUS=403
  MOCK_CONNECT_CODE=over_teams_cap
  MOCK_CONNECT_MESSAGE="$(python3 -c 'print("a" * 400)')"
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  grep -qF "agmsg: $(python3 -c 'print("a" * 400)')" <<<"$output"
}

# --- #143: a connect that already registered must not dead-end -------------
#
# Registration commits on the server in one transaction, and the binding is
# written locally only after a 200. So the only thing a failed connect can
# leave behind is local, derived state -- and the way back in is to skip the
# step that is already done, never to undo it.

_binding_field() {  # $1 = team, $2 = json path under remote_binding
  local cfg="$TEST_SKILL_DIR/teams/$1/config.json" resolved escaped
  resolved="$(rf "$cfg")"
  # Double the quotes: a team name may contain one, and the path goes inside a
  # SQL string literal. The unescaped form ends the literal on such a team --
  # the same class of bug this test exists to catch, one layer up.
  escaped="$(printf '%s' "$resolved" | sed "s/'/''/g")"
  sqlite_mem "SELECT coalesce(json_extract(CAST(readfile('$escaped') AS TEXT), '\$.remote_binding.$2'), '');"
}

@test "connect: a POST that committed but lost its response recovers on retry" {
  # Arm the cut: the next /v1/connect registers the team and answers nothing.
  run curl -sS "$ENDPOINT/_test/drop-next-connect"
  [ "$status" -eq 0 ]

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  # Nothing recorded: the binding is only ever written after a 200. This is
  # exactly the state a lost response leaves -- registered there, unknown here.
  [ "$(_binding_field testteam server_instance_id)" = "" ]

  # Before #143 this retry was a 409 dead end with no way out but recreating
  # the team (and losing its local history).
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "adopting that registration" <<<"$output"
  [ -n "$(_binding_field testteam server_instance_id)" ]
  [ "$(_binding_field testteam remote_team_name)" = "testteam" ]
}

@test "connect: re-attaches to a rebuilt server at the same address and says so (#2035)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local anchored
  anchored="$(_binding_field testteam server_instance_id)"
  [ -n "$anchored" ]

  # Same address, different server. The registration is still there and the
  # team_id, name and roster all still match -- the recorded instance id is
  # the only thing that can tell these apart, which is why requiring it to
  # merely EXIST is not the same as checking it.
  run curl -sS "$ENDPOINT/_test/rotate-server-id"
  [ "$status" -eq 0 ]

  # #1176: this assertion goes red on CI roughly 3 times in 16 runs and has
  # never once reproduced locally (15 isolated repeats, a whole-file run, a
  # deliberate 6s delay here to give the background sync engine's poll a
  # chance to fire, and the exact 4-file combination the age-v1-contract leg
  # runs -- all green). Whatever the CI-only condition is, the state that
  # would show it is gone the moment teardown() runs rm -rf on
  # $TEST_SKILL_DIR. Dump it into the test's own output NOW, unconditionally
  # -- bats only surfaces this stream when the test actually fails, so it
  # costs nothing on the green runs and is exactly what the next red one is
  # missing today.
  echo "DIAG(#1176) pre-reconnect: date=$(date -u +%Y-%m-%dT%H:%M:%S.%NZ 2>/dev/null || date -u)"
  echo "DIAG(#1176) pre-reconnect: live server /v1/health = $(curl -sS "$ENDPOINT/v1/health" 2>&1)"
  echo "DIAG(#1176) pre-reconnect: anchored=$anchored"
  echo "DIAG(#1176) pre-reconnect: server.log tail:"
  { tail -n 20 "$TEST_SKILL_DIR/server.log" 2>&1 | sed 's/^/DIAG(#1176)   /'; } || true
  echo "DIAG(#1176) pre-reconnect: sync engine pidfile: $(cat "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" 2>&1 || true)"
  echo "DIAG(#1176) pre-reconnect: sync engine log tail:"
  { tail -n 20 "$TEST_SKILL_DIR/run/remote-sync.testteam.log" 2>&1 | sed 's/^/DIAG(#1176)   /'; } || true

  local log="$TEST_SKILL_DIR/run/remote-sync.testteam.log" before
  before="$(wc -l < "$log" 2>/dev/null || echo 0)"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  echo "DIAG(#1176) reconnect: status=$status output=$output"
  [ "$status" -eq 0 ]
  grep -Fq "now answers as server instance" <<<"$output"
  grep -Fq "was bound to $anchored" <<<"$output"
  refute grep -Fq "Refusing" <<<"$output"
  # The binding moved to the server answering now.
  [ "$(_binding_field testteam server_instance_id)" != "$anchored" ]
  [ -n "$(_binding_field testteam server_instance_id)" ]
  # And sync runs against it: the engine restarts on the new instance and a
  # cycle succeeds there, starting from that instance's own cursor.
  local waited=0
  until tail -n +"$((before + 1))" "$log" | grep -q '"event":"read-state.applied"'; do
    [ "$waited" -lt 150 ] || break
    sleep 0.2; waited=$((waited + 1))
  done
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -Fq "engine running" <<<"$output"
  grep -Fq "last successful sync" <<<"$output"
  # The roster went to the new instance: pushed and acknowledged there, from
  # that instance's first sequence.
  tail -n +"$((before + 1))" "$log" | grep -q '"event":"push.ack","acks":\[{"id":"[^"]*","server_seq":"1"'
}

@test "connect: an encrypted team is not re-attached to a rebuilt server, and nothing is written (#2035, #2037)" {
  skip_if_no_age
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  local anchored
  anchored="$(_binding_field testteam server_instance_id)"
  run curl -sS "$ENDPOINT/_test/rotate-server-id"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  grep -Fq "cannot be re-attached to a new server instance yet" <<<"$output"
  grep -Fq "issues/2037" <<<"$output"
  grep -Fq "remote.sh connect --endpoint <the same endpoint> --e2ee 'testteam'" <<<"$output"
  [ "$(_binding_field testteam server_instance_id)" = "$anchored" ]
}

@test "connect: a repeat run cannot restate the registered cipher profile" {
  # Declaring age-v1 means minting a key, so this one needs age. The refusal
  # itself does not -- the quoting it prints is covered without age in
  # test_shquote.bats, at the function that owns it.
  skip_if_no_age
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  [ "$(_binding_field testteam cipher_profile)" = "age-v1" ]

  # Plain re-run of an age-v1 registration. Recording 'none' here would be a
  # downgrade written by a retry, against a server that still says age-v1.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"registered on"*"as 'age-v1'"* ]]
  [ "$(_binding_field testteam cipher_profile)" = "age-v1" ]

  # The refusal must name a change this CLI accepts, and then that change must
  # actually work. It names the flag rather than a whole command because the
  # endpoint can carry a capability and this line is read off a terminal --
  # so the test performs the named change instead of pasting a printed string.
  [[ "$output" != *"Re-run connect for"* ]]
  [[ "$output" == *"re-run the same connect for"* ]]
  [[ "$output" == *"with --e2ee added"* ]]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  [ "$(_binding_field testteam cipher_profile)" = "age-v1" ]
}

# --- set-endpoint: move a live binding's address (#718) --------------------
#
# The binding's identity is (server_instance_id, remote_team_id,
# protocol_version); the endpoint is the address used to reach it. These tests
# pin the three properties the address move must have: same-identity moves
# succeed (history and all), a different server instance at the new address is
# refused with both ids named, and there is no path that writes an unverified
# address.

# NOT COVERED, measured rather than assumed (#730): "set-endpoint reports a
# failed engine restart instead of claiming one".
#
# The capture is in cmd_set_endpoint because the helper can now return non-zero
# and a bare call would abort the command under `set -e`. No test drives it,
# and not for want of trying:
#
#   read-only pidfile  -- cmd_set_endpoint calls _remote_sync_engine_stop itself
#                         (remote.sh, inside cmd_set_endpoint) before the
#                         restart, and that ends in `rm -f "$pidfile"`, which
#                         succeeds in a writable run dir. Observed: the file
#                         went -r--r--r-- -> -rw-r--r-- across the command and
#                         the restart claimed success.
#   directory at that   -- survives the rm, but `[ -f ]` is then false when
#   path                  was_running is captured a few lines earlier, so the
#                         restart branch is never entered at all.
#   unwritable run dir  -- the stop's own `rm -f` fails first and the command
#                         exits on that instead.
#
# Reaching it needs the run dir to become unwritable BETWEEN the stop and the
# start. What was measured is narrower than "impossible": these three injections
# do not reach it, and the code as it stands offers no seam between the stop and
# the start for a test to drive. A dedicated barrier or hook in that gap would
# stage it deterministically -- not proposed here, and said plainly so the limit
# reads as the current shape of the code rather than a law. Left uncovered and
# said so, rather than shipping a test that passes against the bare call -- the
# mutation reverting this call site reds nothing today.

@test "set-endpoint: moves a connected team with history to a new address of the same server (#718)" {
  # bob joins BEFORE connect so the server roster matches the local one: the
  # identity re-check compares rosters, and this test is about the address.
  run bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # History is exactly what makes the disconnect-then-pull workaround refuse
  # (#718's dead end), so the team here has some: the move must not care.
  run bash "$SCRIPTS/send.sh" testteam alice bob "history row"
  [ "$status" -eq 0 ]
  local anchored revision_before
  anchored="$(_binding_field testteam server_instance_id)"
  revision_before="$(_binding_field testteam binding_revision)"

  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "moved: http://127.0.0.1:$MOCK_PORT -> http://localhost:$MOCK_PORT" <<<"$output"
  grep -Fq "Sync engine restarted" <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "http://localhost:$MOCK_PORT" ]
  # The ADDRESS moved; the identity did not, and the write was versioned.
  [ "$(_binding_field testteam server_instance_id)" = "$anchored" ]
  [ "$(_binding_field testteam binding_revision)" -gt "$revision_before" ]

  # Same address again: a recorded no-op, not an error and not a rewrite.
  revision_before="$(_binding_field testteam binding_revision)"
  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "nothing to change" <<<"$output"
  [ "$(_binding_field testteam binding_revision)" = "$revision_before" ]
}

@test "set-endpoint: an unclearable cycle record does not cost the running engine (#756)" {
  # A restart clears the previous engine's cycle record, and refuses if it
  # cannot: left behind, `status` would report a predecessor's success as the new
  # engine's. The refusal has to happen BEFORE the old engine is signalled --
  # otherwise a bookkeeping problem has stopped a working engine, which is worse
  # than the misattribution it avoids, because syncing stops.
  #
  # This lives here rather than beside the other #756 tests because it needs a
  # restart path that actually reaches the kill: `sync start` reports "already
  # running" and returns first (measured), so it never gets there. set-endpoint
  # does, and needs the mock server this file has.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local pidfile engine_pid stamp
  pidfile="$TEST_SKILL_DIR/run/remote-sync.testteam.pid"
  engine_pid="$(cat "$pidfile")"
  kill -0 "$engine_pid"
  stamp="$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  mkdir -p "$stamp"          # `rm -f` cannot take a directory: unclearable

  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam
  # The move is the operation; the record is bookkeeping. Written as a bare
  # `rm -f`, the cleanup became the stop function's exit status, so an unclearable
  # record made a successful stop report failure and set-endpoint refused to move
  # at all -- after the engine was already down. The stop kept its promise in
  # every one of those cases.
  refute grep -qF -- "the sync engine did not stop" <<<"$output"
  # And the failure does not leak as a bare rm(1) complaint with no subject.
  refute grep -qF -- "is a directory" <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "http://localhost:$MOCK_PORT" ]
  # The restart is what refuses, which is the right place: a stale record can
  # only be misread by an engine that starts.
  grep -Fq "did not restart" <<<"$output"

  kill "$engine_pid" 2>/dev/null || true
}

@test "set-endpoint: refuses a different server instance at the new address, naming both ids (#718)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local anchored
  anchored="$(_binding_field testteam server_instance_id)"
  [ -n "$anchored" ]

  # A second, different server at the new address. The original server is left
  # alone so the running engine keeps running up to the set-endpoint call.
  start_second_mock_server
  kill -0 "$(cat "$TEST_SKILL_DIR/run/remote-sync.testteam.pid")"

  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "$ENDPOINT_B" testteam
  [ "$status" -ne 0 ]
  # What differed is SAID, both sides of it -- not a bare "refused".
  grep -Fq "is now server instance 018f3f7e-2222-7000-8000-0000000000ff" <<<"$output"
  grep -Fq "bound to $anchored" <<<"$output"
  grep -Fq "Refusing to re-anchor" <<<"$output"
  grep -Fq "remote.sh disconnect 'testteam', then remote.sh connect --endpoint <the new endpoint> 'testteam'" <<<"$output"
  # And nothing was written: the binding still names the verified address.
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT" ]
  [ "$(_binding_field testteam server_instance_id)" = "$anchored" ]
  # A refused move leaves the engine running, as it found it (#1512).
  grep -Fq "the sync engine was restarted" <<<"$output"
  kill -0 "$(cat "$TEST_SKILL_DIR/run/remote-sync.testteam.pid")"
}

@test "set-endpoint: re-running from the partial state repairs the stored sync config (#739 P1-1)" {
  # The partial state a failure between the two writes leaves behind:
  # binding=new address, stored sync config=old address. The printed remedy is
  # to re-run set-endpoint, so the same-address path must repair the stored
  # config rather than return on the binding comparison alone.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local sid tid stored="$TEST_SKILL_DIR/db/remote-sync/testteam.json"
  sid="$(_binding_field testteam server_instance_id)"
  tid="$(_binding_field testteam remote_team_id)"
  mkdir -p "$TEST_SKILL_DIR/db/remote-sync"
  printf '%s\n' "{\"format_version\":1,\"local_team\":\"testteam\",\"server_url\":\"http://127.0.0.1:9\",\"server_instance_id\":\"$sid\",\"remote_team_id\":\"$tid\",\"protocol_version\":1,\"cipher_profile\":\"none\",\"local_security_history\":[{\"local_security_revision\":\"0\",\"effective_from_seq\":\"1\",\"minimum_security_mode\":\"plaintext-allowed\"}]}" > "$stored"

  # Same address as the binding: before the fix this exited "nothing to
  # change" without ever looking at the stored config.
  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "aligned" <<<"$output"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$stored")') AS TEXT), '\$.server_url');")" = "$ENDPOINT" ]
}

@test "set-endpoint: a concurrent disconnect is not overwritten by the verified write (#739 P1-2)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local barrier="$TEST_SKILL_DIR/se-barrier" se_rc=0
  AGMSG_TEST_SET_ENDPOINT_BARRIER="$barrier" \
    bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam \
    > "$TEST_SKILL_DIR/se.out" 2>&1 3>&- &
  local se_pid=$!
  # A wider ceiling than wait_for_file's 10s: under full-suite load the
  # background command's cold start (node endpoint validation, sqlite reads)
  # has been measured past 10s, and a barrier miss here fails the test for
  # timing, not behavior.
  for _ in $(seq 1 300); do [ -e "$barrier.reached" ] && break; sleep 0.1; done
  [ -e "$barrier.reached" ]
  # The race: the operator disconnects while set-endpoint is verifying. The
  # disconnect advances binding_revision, so the verified write must refuse
  # rather than land disconnected_at:null over the newer state.
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ]
  : > "$barrier.release"
  wait "$se_pid" || se_rc=$?
  [ "$se_rc" -ne 0 ]
  grep -Fq "changed while this command was running" "$TEST_SKILL_DIR/se.out"
  # The disconnect survived, and the address did not move.
  [ "$(_binding_field testteam disconnected_at)" != "" ]
  [ "$(_binding_field testteam disconnected_at)" != "null" ]
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT" ]
}

@test "api messages <id>: on_server follows the CURRENT binding through a real disconnect and a connect to another server" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/send.sh" testteam alice alice "api binding probe" >/dev/null
  local id server remote db
  id="$(bash "$SCRIPTS/api.sh" get teams testteam messages --agent alice --limit 1 | jq -r .id)"
  server="$(_binding_field testteam server_instance_id)"
  remote="$(_binding_field testteam remote_team_id)"
  db="$(bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path testteam' _ "$SCRIPTS")"
  # Queued: connected, nothing acknowledged yet.
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$id" | jq -c .on_server)" = false ]
  # The server acknowledges it (the row the real prepare reserved, now carrying a server sequence).
  SKILL_DIR="$TEST_SKILL_DIR" bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load
    printf "%s\n" "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true}" |
      storage_sync_prepare_push testteam "$2" "$3" 1 100 >/dev/null' _ "$SCRIPTS" "$server" "$remote"
  sqlite3 "$db" "UPDATE sync_messages SET server_seq='9' WHERE local_id='$id' AND direction='push';"
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$id" | jq -c .on_server)" = true ]
  # Disconnected: not synced, whatever the old rows say.
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$id" | jq -c .on_server)" = null ]
  # Connected again, to another server at the same address: the old acknowledgement is about the old server.
  run curl -sS "$ENDPOINT/_test/rotate-server-id"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(_binding_field testteam server_instance_id)" != "$server" ]
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$id" | jq -c .on_server)" = false ]
}

@test "set-endpoint: a legacy binding without a revision still cannot overwrite a concurrent disconnect (#739)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # Make the binding legacy: bindings written before revisions existed carry
  # none, and an empty expected revision made both CAS functions skip their
  # comparison -- disabling the lifecycle guard for exactly these teams.
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  sqlite_mem "SELECT json_remove(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.binding_revision');" > "$cfg.tmp"
  mv "$cfg.tmp" "$cfg"
  [ "$(_binding_field testteam binding_revision)" = "" ]

  local barrier="$TEST_SKILL_DIR/se-barrier3" se_rc=0
  AGMSG_TEST_SET_ENDPOINT_BARRIER="$barrier" \
    bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam \
    > "$TEST_SKILL_DIR/se3.out" 2>&1 3>&- &
  local se_pid=$!
  for _ in $(seq 1 300); do [ -e "$barrier.reached" ] && break; sleep 0.1; done
  [ -e "$barrier.reached" ]
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ]
  : > "$barrier.release"
  wait "$se_pid" || se_rc=$?
  [ "$se_rc" -ne 0 ]
  grep -Fq "changed while this command was running" "$TEST_SKILL_DIR/se3.out"
  [ "$(_binding_field testteam disconnected_at)" != "" ]
  [ "$(_binding_field testteam disconnected_at)" != "null" ]
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT" ]
}

@test "set-endpoint: an engine started while it runs ends up running on the new address (#739 P1-2)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # Put the engine into the stopped state first, so the concurrent start is
  # the only thing that makes it run.
  local pidfile="$TEST_SKILL_DIR/run/remote-sync.testteam.pid" engine_pid
  engine_pid="$(cat "$pidfile")"
  kill "$engine_pid"
  wait_for_pid_exit "$engine_pid"
  local barrier="$TEST_SKILL_DIR/se-barrier2" se_rc=0
  AGMSG_TEST_SET_ENDPOINT_BARRIER="$barrier" \
    bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam \
    > "$TEST_SKILL_DIR/se2.out" 2>&1 3>&- &
  local se_pid=$!
  # Same wider ceiling as the disconnect-race test above.
  for _ in $(seq 1 300); do [ -e "$barrier.reached" ] && break; sleep 0.1; done
  [ -e "$barrier.reached" ]
  run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -eq 0 ]
  : > "$barrier.release"
  wait "$se_pid" || se_rc=$?
  [ "$se_rc" -eq 0 ]
  grep -Fq "Sync engine restarted" "$TEST_SKILL_DIR/se2.out"
  [ "$(_binding_field testteam endpoint)" = "http://localhost:$MOCK_PORT" ]
  # The operator's engine is not silently gone: one is alive at the end.
  engine_pid="$(cat "$pidfile")"
  kill -0 "$engine_pid"
}

@test "set-endpoint: refuses a disconnected team and names connect as the deliberate move (#718)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://localhost:$MOCK_PORT" testteam
  [ "$status" -ne 0 ]
  grep -Fq "disconnected" <<<"$output"
  grep -Fq "connect with the new endpoint" <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT" ]
}

@test "connect: the printed recovery command is shell-safe for a hostile team name" {
  # This asserts the CALL SITE, not the helper. tests/test_shquote.bats pins
  # what agmsg_shq does; nothing there stops remote.sh from going back to a
  # bare '$team', and the case that would catch it needs age and so never runs
  # in CI. This one needs nothing installed: the server's declaration is set
  # directly, so the client is never asked to MAKE an age-v1 declaration.
  local team="it's a team"
  run bash "$SCRIPTS/join.sh" "$team" alice claude-code /tmp/project-quote
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "$team"
  [ "$status" -eq 0 ]

  run curl -sS --get --data-urlencode "team_name=$team" --data-urlencode "profile=age-v1" \
    "$ENDPOINT/_test/declare-cipher"
  [ "$status" -eq 0 ]
  [[ "$output" == *"age-v1"* ]]

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "$team"
  [ "$status" -ne 0 ]
  # Hold the refusal itself: $output is about to be the eval's result, and
  # asserting the endpoint's absence against THAT would be true of anything.
  local msg="$output" printed
  printed="$(printf '%s\n' "$msg" \
    | sed -n "s/.*re-run the same connect for \(.*\) with --e2ee added\..*/\1/p")"
  [ -n "$printed" ]

  # The real assertion: a shell parsing that fragment gets the team back as ONE
  # argument, byte for byte. With a bare '$team' the quote closes early and
  # this either fails to parse or splits into several arguments.
  run eval "set -- $printed; printf '%s|%s' \"\$#\" \"\$1\""
  [ "$status" -eq 0 ]
  [ "$output" = "1|$team" ]

  # And the endpoint is not reproduced in the refusal: it can carry a
  # capability, and this line is meant to be read off a terminal.
}

# --- #143: nothing this path prints may carry the capability ---------------
#
# A hosted endpoint is `https://host/t/<token>` and that token IS the
# permission. These assert on the BYTES OF A RUN, not on the source. An
# earlier version of this guard read remote.sh looking for output statements
# and was wrong three times running: it saw only a literal `$endpoint` on the
# same physical line as `echo`, then only `echo|printf` -- while `${endpoint}`,
# line continuations, `cat` with a here-doc, `tee` and a redirected block are
# all ordinary ways to write the same leak. Enumerating how a program can
# print something loses by one, every time. What the user sees does not depend
# on which primitive produced it, so that is what is checked.
#
# Every branch of _remote_adopt_registration that prints the endpoint is driven
# below. A new branch belongs here too.

# Fails if the capability appears in anything the command wrote. The expected
# substring is required as well: "the token is absent" is trivially true of no
# output, and would keep passing if the message were deleted or renamed.
assert_no_capability() {  # $1 = expected substring, rest = command
  local expect="$1"; shift
  run "$@"
  [[ "$output" == *"$expect"* ]] || {
    echo "expected to see: $expect"; echo "actual output: $output"; return 1; }
  [[ "$output" != *"$CAPABILITY_SECRET"* ]] || {
    echo "TOKEN LEAKED in: $output"; return 1; }
  [[ "$output" != *"/t/"* ]] || {
    echo "capability PATH leaked in: $output"; return 1; }
}

# NOT a command substitution: that runs in a subshell, so an assignment inside
# it is thrown away and the secret would be the empty string -- which every
# output contains, making the leak check pass on anything. CAPABILITY_SECRET is
# set in setup() instead.
_capability_endpoint() {
  printf '%s' "$ENDPOINT/t/$CAPABILITY_SECRET"
}

@test "redaction: adoption success does not print the capability" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  assert_no_capability "adopting that registration" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: an unreadable capabilities response does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  curl -sS "$ENDPOINT/_test/fail-next?route=capabilities" >/dev/null
  assert_no_capability "capabilities could not be read" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: an unreadable roster response does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  curl -sS "$ENDPOINT/_test/fail-next?route=members" >/dev/null
  assert_no_capability "roster could not be read" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: a server-instance mismatch does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  curl -sS "$ENDPOINT/_test/rotate-server-id" >/dev/null
  assert_no_capability "now answers as server instance" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: a team-name mismatch does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  curl -sS --get --data-urlencode "from=testteam" --data-urlencode "to=someone-elses" \
    "$ENDPOINT/_test/rename-team" >/dev/null
  assert_no_capability "under the name 'someone-elses'" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: a roster mismatch does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" updated
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.intruder', json_object('member_id', '018f3f7e-9999-7000-8000-00000000cafe'));")"
  printf '%s' "$updated" > "$cfg"
  assert_no_capability "differs from this team's roster" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "redaction: a cipher-profile mismatch does not print it" {
  local cap; cap="$(_capability_endpoint)"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  curl -sS --get --data-urlencode "team_name=testteam" --data-urlencode "profile=age-v1" \
    "$ENDPOINT/_test/declare-cipher" >/dev/null
  assert_no_capability "Refusing to record a profile" \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
}

@test "a 1.9 cloud address derives the approval origin only for agmsg cloud's own host names" {
  eval "$(sed -n '/^_remote_endpoint_origin() {/,/^}/p' "$SCRIPTS/remote.sh")"
  eval "$(sed -n '/^_remote_legacy_cloud_device_origin() {/,/^}/p' "$SCRIPTS/remote.sh")"
  export AGMSG_CLOUD_HOME="$BATS_TEST_TMPDIR/no-cloud-home"
  [ "$(_remote_legacy_cloud_device_origin 'https://sync.agmsg.cloud/t/agsy_x')" = "https://api.agmsg.cloud" ]
  [ "$(_remote_legacy_cloud_device_origin 'https://sync.stg.agmsg.cloud/t/agsy_x')" = "https://api.stg.agmsg.cloud" ]
  # A self-hosted server named sync.<something> keeps its single origin: nothing is derived.
  [ -z "$(_remote_legacy_cloud_device_origin 'https://sync.example.org/t/opaque')" ]
  [ -z "$(_remote_legacy_cloud_device_origin 'https://sync.agmsg.cloud.example.org/t/opaque')" ]
  # Not a 1.9 cloud address at all.
  [ -z "$(_remote_legacy_cloud_device_origin 'https://sync.agmsg.cloud')" ]
  [ -z "$(_remote_legacy_cloud_device_origin 'http://192.168.1.10:8787')" ]
}

@test "redaction: the helper drops path, query, fragment and userinfo" {
  # The one source-level claim kept: it is about the helper's own behaviour,
  # not about who remembers to call it.
  eval "$(sed -n '/^_remote_endpoint_display() {/,/^}/p' "$SCRIPTS/remote.sh")"
  [ "$(_remote_endpoint_display 'https://host/t/secret')" = "https://host" ]
  [ "$(_remote_endpoint_display 'https://user:tok@host/t/secret')" = "https://host" ]
  [ "$(_remote_endpoint_display 'https://host/t/secret?q=1#frag')" = "https://host" ]
  [ "$(_remote_endpoint_display 'http://127.0.0.1:8080')" = "http://127.0.0.1:8080" ]
  [ "$(_remote_endpoint_display 'https://host/a@b/c')" = "https://host" ]
}

@test "connect: a member the server does not list is reported and connect continues (#2035)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]

  # Give the local team a member the server's registration does not have. The
  # team_id still matches, so the member ids are what
  # say how the two lists differ, and the difference is reported, not refused.
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  local updated
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.intruder', json_object('member_id', '018f3f7e-9999-7000-8000-00000000dead'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "differs from this team's roster (1 in both; 1 only here, joined after the registration; 0 on the server that left this team; 0 on the server with no record here)" <<<"$output"
  grep -Fq "adopting that registration" <<<"$output"
  refute grep -Fq "is on the server's list" <<<"$output"
}

# The server's member list stays at the roster the team registered with; later
# joins and leaves travel in the roster journal. A team whose roster changed
# after connecting must still be able to adopt its own registration (#2030).
# These tests write the roster journal by hand and then connect again. The
# first connect starts a sync engine, and its cycles append roster_synced
# records to that same journal, so a cycle that lands between the edit and
# the second connect rewrites the evidence under test (a slow macOS runner
# saw an emptied journal vouch for the registration). Stop it first.
_connect_then_stop_engine() {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null
}

_journal_for_registration() {
  local team_id="$1" server_instance="$2" journal="$TEST_SKILL_DIR/teams/testteam/roster.jsonl" mid
  : > "$journal"
  printf '{"type":"roster_synced","server_seq":"1","server_instance_id":"%s","remote_team_id":"%s"}\n' "$server_instance" "$team_id" >> "$journal"
  for mid in $(curl -sS -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $team_id" "$ENDPOINT/v1/members" | jq -r '.members[].member_id'); do
    printf '{"type":"member_joined","member_id":"%s","name":"x"}\n' "$mid" >> "$journal"
  done
}

@test "connect: adopts its own registration after the roster changed, when the journal shows it synced there (#2030)" {
  _connect_then_stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" team_id instance updated
  team_id="$(jq -r '.team_id' "$cfg")"
  instance="$(curl -sS -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $team_id" "$ENDPOINT/v1/capabilities" | jq -r '.server_instance_id')"
  [ -n "$instance" ] && [ "$instance" != null ]
  _journal_for_registration "$team_id" "$instance"
  # A member joined after connecting: the server's list no longer matches.
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.newcomer', json_object('member_id', '018f3f7e-9999-7000-8000-00000000beef'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "is an earlier state of this team's roster" <<<"$output"
}

@test "connect: a journal that synced to another server instance is not taken as proof; the drift is reported (#2030, #2035)" {
  _connect_then_stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" team_id updated
  team_id="$(jq -r '.team_id' "$cfg")"
  _journal_for_registration "$team_id" "00000000-0000-7000-8000-000000000000"
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.newcomer', json_object('member_id', '018f3f7e-9999-7000-8000-00000000beef'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -Fq "is an earlier state of this team's roster" <<<"$output"
  grep -Fq "1 only here, joined after the registration" <<<"$output"
}

@test "connect: a journal with no join for a server member is not taken as proof; the drift is reported (#2030, #2035)" {
  _connect_then_stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" team_id instance journal
  team_id="$(jq -r '.team_id' "$cfg")"
  instance="$(curl -sS -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $team_id" "$ENDPOINT/v1/capabilities" | jq -r '.server_instance_id')"
  journal="$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  # Synced to this registration, but no member the server lists ever joined here.
  printf '{"type":"roster_synced","server_seq":"1","server_instance_id":"%s","remote_team_id":"%s"}\n' "$instance" "$team_id" > "$journal"
  local updated
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.newcomer', json_object('member_id', '018f3f7e-9999-7000-8000-00000000beef'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -Fq "is an earlier state of this team's roster" <<<"$output"
  grep -Fq "1 only here, joined after the registration" <<<"$output"
}

@test "connect: a join entry with no member id is not taken as proof; the drift is reported (#2030, #2035)" {
  _connect_then_stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" team_id instance journal updated
  team_id="$(jq -r '.team_id' "$cfg")"
  instance="$(curl -sS -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $team_id" "$ENDPOINT/v1/capabilities" | jq -r '.server_instance_id')"
  journal="$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  # The sync is recorded, but the only join lacks a member id: in SQL a NULL in
  # a NOT IN list makes the test unknown, which once let every member through.
  printf '{"type":"roster_synced","server_seq":"1","server_instance_id":"%s","remote_team_id":"%s"}\n{"type":"member_joined","name":"x"}\n' "$instance" "$team_id" > "$journal"
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.newcomer', json_object('member_id', '018f3f7e-9999-7000-8000-00000000beef'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -Fq "is an earlier state of this team's roster" <<<"$output"
  grep -Fq "1 only here, joined after the registration" <<<"$output"
}

# Drift is reported by member id, and connect continues (#2035).
_drop_local_member() {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" updated
  updated="$(sqlite_mem "SELECT json_remove(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.$1');")"
  printf '%s' "$updated" > "$cfg"
}

@test "connect: a server member this team's journal records as left is reported as left (#2035)" {
  _connect_then_stop_engine
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" mid
  mid="$(jq -r '.agents.alice.member_id' "$cfg")"
  [ -n "$mid" ] && [ "$mid" != null ]
  printf '{"type":"member_left","member_id":"%s","name":"alice"}\n' "$mid" > "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
  _drop_local_member alice

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "(0 in both; 1 only here, joined after the registration; 1 on the server that left this team; 0 on the server with no record here)" <<<"$output"
}

@test "connect: a plain team that shares no member with the registration is reported with the command to stop (#2035)" {
  _connect_then_stop_engine
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
  _drop_local_member alice
  # No journal to vouch for the registration (lost, or a different team).
  : > "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "0 on the server that left this team; 1 on the server with no record here" <<<"$output"
  grep -Fq "no member of team 'testteam' is on the server's list for this team id" <<<"$output"
  grep -Fq "remote.sh disconnect 'testteam'" <<<"$output"
}

@test "connect: an unreadable roster journal is named, and the drift and the stop command are still printed (#2035)" {
  _connect_then_stop_engine
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
  _drop_local_member alice
  printf '{not json\n' > "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "(0 in both; 1 only here, joined after the registration; 1 on the server and not here)" <<<"$output"
  grep -Fq "roster journal ($TEST_SKILL_DIR/teams/testteam/roster.jsonl) could not be read" <<<"$output"
  grep -Fq "remote.sh disconnect 'testteam'" <<<"$output"
}

@test "connect: a renamed member keeps its id and is not reported as drift (#2035)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" updated
  # Same member id under a new name: the server still lists it as alice.
  updated="$(sqlite_mem "SELECT json_set(json_remove(j, '\$.agents.alice'), '\$.agents.alicia', json_extract(j, '\$.agents.alice')) FROM (SELECT CAST(readfile('$(rf "$cfg")') AS TEXT) AS j);")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -Fq "differs from this team's roster" <<<"$output"
}

@test "connect: a different team name on the registration is reported and connect continues (#2035)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  curl -sS --get --data-urlencode "from=testteam" --data-urlencode "to=other-name" \
    "$ENDPOINT/_test/rename-team" >/dev/null

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "under the name 'other-name'; this team is 'testteam'. The team id matches, so continuing." <<<"$output"
  grep -Fq "adopting that registration" <<<"$output"
}

@test "connect: the capability path never reaches the terminal" {
  # A hosted endpoint is `https://host/t/<token>` and that token IS the
  # capability -- read it off a terminal, a screen share or a pasted log and you
  # can connect as this team. `connect` printed the whole URL twice, on every
  # run, for every user.
  #
  # The assertion is that the secret is ABSENT, so it has to also assert that
  # the line was printed at all: "no token in the output" is trivially true of
  # no output, and would keep passing if the message were deleted or renamed.
  local secret="agsy_do_not_print_this_token"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT/t/$secret" testteam
  [[ "$output" == *"Connecting team 'testteam' to"* ]]
  [[ "$output" == *"127.0.0.1:$MOCK_PORT"* ]]
  [[ "$output" != *"$secret"* ]]
  [[ "$output" != *"/t/"* ]]
}

@test "connect: the capability path is absent from the FAILURE message too" {
  # The failure line matters more than the progress line: successful output
  # scrolls past, failing output gets pasted -- into a bug report, a chat, a
  # screenshot -- and is then stored, forwarded and searchable.
  #
  # The status is forced by the fixture rather than by pointing at a port
  # nobody is listening on. A free port is not state this test owns: anything
  # on the runner may be bound to it, and then the POST succeeds and the branch
  # under test never runs. The mock is started by this suite, so its answer is
  # ours to decide.
  #
  # Reaching the line is asserted too. "The token is not in the output" is also
  # true of output that never mentioned the endpoint at all.
  MOCK_CONNECT_STATUS=503
  export MOCK_CONNECT_STATUS
  restart_mock_server
  local secret="agsy_do_not_print_this_token"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT/t/$secret" testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"connect failed"* ]]
  [[ "$output" == *"returned HTTP 503"* ]]
  [[ "$output" == *"127.0.0.1:$MOCK_PORT"* ]]
  [[ "$output" != *"$secret"* ]]
  [[ "$output" != *"/t/"* ]]
}

@test "the endpoint shown on the terminal keeps only scheme, host and port" {
  # Unit-level, because `connect` cannot reach the interesting inputs: the
  # validator refuses userinfo outright (see the loopback-bypass test below),
  # so that branch of the redactor is defence in depth and has to be exercised
  # here or not at all. Query and fragment are the same -- no endpoint carries
  # one today, which is exactly why one would slip through when it does.
  # shellcheck disable=SC1090
  eval "$(sed -n '/^_remote_endpoint_display()/,/^}/p' "$SCRIPTS/remote.sh")"
  [ "$(_remote_endpoint_display "http://127.0.0.1:8797/t/SECRET")" = "http://127.0.0.1:8797" ]
  [ "$(_remote_endpoint_display "https://u:pa55@example.com/t/SECRET")" = "https://example.com" ]
  [ "$(_remote_endpoint_display "https://example.com?token=SECRET")" = "https://example.com" ]
  [ "$(_remote_endpoint_display "https://example.com#SECRET")" = "https://example.com" ]
  # An `@` inside the path must not be read as the end of the userinfo.
  [ "$(_remote_endpoint_display "https://a@b@evil.example/t/SECRET")" = "https://evil.example" ]
  [ "$(_remote_endpoint_display "http://[::1]:8080/t/SECRET")" = "http://[::1]:8080" ]
  # Port survives -- it is how two local servers are told apart.
  [ "$(_remote_endpoint_display "https://host.example.com:443")" = "https://host.example.com:443" ]
}

@test "pull: a caller that owns the guidance keeps the state and loses the route" {
  skip_if_no_age
  # The team is locked either way, and saying so is not optional: drop it and
  # a finished pull reads as a usable team, which is the worse of the two
  # failures -- the messages are here and none of them can be read yet.
  #
  # What goes is the route. `remote.sh` is not on a caller's operator's PATH,
  # and "the secret handoff bundle you were given" describes material they
  # were never handed; theirs arrives through a different ceremony. Sending
  # them to look for a bundle sends them looking for something that does not
  # exist.
  MOCK_PULL_AGE=1
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server

  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" pull \
    --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]

  # The state survives.
  [[ "$output" == *"This team is encrypted"* ]]
  [[ "$output" == *"local but locked"* ]]

  # The route does not.
  [[ "$output" != *"handoff bundle you were given"* ]]
  [[ "$output" != *"--confirm-digest"* ]]
  [[ "$output" != *"scripts/remote.sh"*"unlock"* ]]
}

@test "pull: a truly unreachable server is reported as such (#726)" {
  # Direction 1 of the negative control: nothing listens on this port, so
  # resolve-team's child process fails before ever reaching a server. name
  # resolution runs because no --team-id is given.
  #
  # Asserting the wrapper's own line is not enough on its own: that line is
  # printed on ANY non-zero exit, including the old redirected one, so it
  # cannot tell "the fix works" apart from "the fix was reverted". The
  # child's own transport-specific message (what fetch() actually reports
  # for a refused connection, node's "fetch failed") is what only reaches
  # the operator because the redirect is gone -- that is the actual claim
  # this PR makes, so it is what has to be pinned.
  run bash "$SCRIPTS/remote.sh" pull --endpoint "http://127.0.0.1:1" newteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"fetch failed"* ]] &&
    [[ "$output" == *"could not look up 'newteam'"* ]]
}

@test "pull: a reachable server whose lookup answer fails validation names that reason, not \"unreachable\" (#726)" {
  # Direction 2: the mock server answers (HTTP 200, protocol_version wrong),
  # so this is not a transport failure -- it is the OTHER cause the old
  # message collapsed into the same sentence as "unreachable". The specific
  # reason has to surface, and the collapsed wording must not appear at all,
  # or this is indistinguishable from before the fix.
  MOCK_LOOKUP_BAD=protocol restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" newteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"team lookup answer is not a lookup result"* ]] &&
    [[ "$output" != *"unreachable"* ]]
}

@test "pull: an untrusted server's raw error text does not reach the terminal (#726/#728)" {
  # A third case, neither transport failure nor a malformed-but-200 body: the
  # server answers with a real HTTP error whose error.code is server-supplied
  # text with no format guarantee. Now that resolve-team's stderr is no
  # longer redirected away, that text is one un-sanitized field away from
  # reaching the operator's terminal raw -- the same class of risk
  # resolveTeam's own validation path already guards against for a 200
  # ("messages quote no server value"). The status and a safe reason still
  # have to get through; the injected marker must not.
  MOCK_LOOKUP_BAD=http_error restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" newteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"HTTP 503"* ]] &&
    [[ "$output" != *"MARKER-INJECTED"* ]]
}

@test "pull: a malformed (non-JSON) answer does not leak its raw bytes either (#726/#728)" {
  # A fourth case, and a different mechanism from the one above: not a
  # well-formed body with a bad field, but a body that is not JSON at all.
  # Node's own JSON.parse SyntaxError can quote a fragment of the offending
  # input in its message, which would carry the same marker straight to the
  # terminal through a path the error.code sanitization above does not
  # touch -- the parse never gets that far.
  MOCK_LOOKUP_BAD=malformed_json restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" newteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"HTTP 200"*"invalid JSON"* ]] &&
    [[ "$output" != *"MARKER-INJECTED"* ]]
}

@test "connect: the handoff-bundle line is printed by default" {
  # #668: this named the snapshot pair while `pull` on the other machine asked
  # for the bundle, so each side named the other's route. It names the bundle
  # now -- the same artifact pull asks for.
  skip_if_no_age
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ] || return 1
  printf '%s\n' "$output" | grep -q 'secret handoff bundle' || return 1
  # And no longer sends the reader after the artifact the other side will not
  # accept. An absence, because both routes still exist in `unlock`: what
  # changed is which one is advertised, and an advertisement creeping back
  # would be invisible to a presence check.
  run bash -c 'printf "%s\n" "$1" | grep -q -- "--snapshot"' _ "$output"
  [ "$status" -ne 0 ] || return 1
}

@test "connect: the handoff line survives a team with a space and a quote" {
  # The route the operator actually takes, proven the way #667 proved the
  # others: parse the printed command with a shell and compare argv byte for
  # byte. A substring cannot tell correct quoting from a line that merely
  # contains the right words.
  skip_if_no_age
  local qteam="it's a team"
  bash "$SCRIPTS/join.sh" "$qteam" alice claude-code /tmp/project-quoted-team >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee "$qteam"
  [ "$status" -eq 0 ] || return 1
  line="$(printf '%s\n' "$output" | grep -F -- "key.sh' handoff " | head -1)"
  [ -n "$line" ] || return 1
  # Everything up to the first placeholder. `<new-name>` and `<file>` are for
  # the reader to replace; left in, a shell reads them as redirections and the
  # parse dies. What must survive a shell is the part that is already complete.
  eval "set -- ${line%%<*}"
  [ "$1" = bash ] || return 1
  [ -f "$2" ] || return 1
  [ "$3" = handoff ] || return 1
  [ "$4" = "$qteam" ] || return 1
  [ "$5" = --out ] || return 1
}

@test "connect: the handoff export it prints names a key.sh that exists" {
  # The line is the first step of getting a second machine in, and `key.sh` is
  # not on PATH (#667). Existence, not spelling: a path into the wrong install
  # would match any substring check and still not run.
  #
  # `[ ]` and `grep -q`, not `[[ ]]`: on bash 3.2 a failing `[[ ]]` in the
  # middle of a body does not trip errexit (#670).
  skip_if_no_age
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q 'secret handoff bundle'
  path="$(printf '%s\n' "$output" | sed -n "s/.*bash '\([^']*key\.sh\)'.*/\1/p" | head -1)"
  [ -n "$path" ]
  [ -f "$path" ]
}

@test "connect: a caller that owns the guidance does not get the out-of-band line" {
  skip_if_no_age
  # Carrying the key by hand is this install's answer to adding a machine. A
  # tool with a ceremony for that would have its operator talked out of it --
  # into doing by hand exactly what the ceremony exists to prevent.
  #
  # Paired with the test above deliberately: absence alone would pass for a
  # connect that printed nothing, and presence alone would pass for a
  # suppression that never fires.
  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" connect \
    --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  # The result is still reported -- only the next step is withheld.
  [[ "$output" == *"Connected: team 'testteam'"* ]]
  # The route moved to the handoff bundle (#668); the gate still withholds it.
  # `grep -q` + status, not `[[ ]]`: a failing `[[ ]]` mid-body is not enforced
  # on bash 3.2 (#670), and these are the assertions that just moved.
  # Captured first: `run` overwrites $output, so the second check below would
  # otherwise grep the first grep's empty stdout and pass for that reason.
  out="$output"
  run bash -c 'printf "%s\n" "$1" | grep -q "secret handoff bundle"' _ "$out"
  [ "$status" -ne 0 ] || return 1
  run bash -c 'printf "%s\n" "$1" | grep -q "key.sh"' _ "$out"
  [ "$status" -ne 0 ] || return 1
}

@test "connect: requires the response protocol header" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" missing-protocol-header-token myteam
  [ "$status" -ne 0 ]
  [ ! -f "$SCRIPTS/../run/remote-credentials/myteam.json" ]

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" wrong-protocol-header-token myteam
  [ "$status" -ne 0 ]
  [ ! -f "$SCRIPTS/../run/remote-credentials/myteam.json" ]
}

@test "connect: rejects capability limits that differ from the engine validator" {
  for token in max-blob-zero-token max-blob-over-token future-policy-boundary-token; do
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "$token" myteam
    [ "$status" -ne 0 ]
    [ ! -f "$SCRIPTS/../run/remote-credentials/myteam.json" ]
  done
}

@test "connect: bounds response body and header capture before validation" {
  for token in large-body-token large-header-token; do
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "$token" myteam
    [ "$status" -ne 0 ]
    [ ! -f "$SCRIPTS/../run/remote-credentials/myteam.json" ]
  done
}

@test "connect: refuses subdomain-suffix bypass of the loopback exception (127.0.0.1.evil.com)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://127.0.0.1.evil.invalid:${MOCK_PORT}" good-token myteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be https://"* ]]
}

@test "connect: refuses subdomain-suffix bypass of the loopback exception (localhost.evil.com)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://localhost.evil.invalid:${MOCK_PORT}" good-token myteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"must be https://"* ]]
}

@test "connect: refuses the userinfo bypass of the loopback exception (localhost@evil.com)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://localhost@evil.invalid" good-token myteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"userinfo"* ]]
}

# --- connect -------------------------------------------------------------

@test "connect: registers a client-owned team (happy path, Done-when 1)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # Same name on both sides — the ordinary case — so the line says it once.
  [[ "$output" == *"Connected: team 'testteam' (plain)."* ]]
  [[ "$output" != *"org"* ]]
  # A binding is recorded on the team config, and it carries no credential:
  # the register model writes none and none is fetched back.
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$SCRIPTS/../teams/testteam/config.json') AS TEXT), '\$.remote_binding.connected_at');")" != "" ]
  [ ! -f "$SCRIPTS/../run/remote-credentials/testteam.json" ]
}

@test "connect: when the server's name differs, it is quoted AS the server's — never as an org" {
  # Every other connect case here asks for a team whose remote name comes back
  # identical, so the two names cannot be told apart in the output. That is how
  # this line spent its life calling the server's TEAM name an "org": while the
  # strings match, a wrong label reads as a redundant one. Only a differing
  # pair can see it, so this test makes them differ.
  MOCK_CONNECT_TEAM_NAME="renamed-upstream"
  export MOCK_CONNECT_TEAM_NAME
  teardown
  setup

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # The local name leads; the server's is offered as the server's.
  [[ "$output" == *"Connected: team 'testteam' (on the server: 'renamed-upstream') (plain)."* ]]
  # And nothing in this output claims to be an org: the connect response
  # carries server_instance_id / team_id / team_name / min_available_seq, and
  # no org at all, so there is nothing here that could honestly be labelled one.
  [[ "$output" != *"org"* ]]
}

@test "connect --e2ee generates a key and establishes age-v1 before engine start" {
  skip_if_no_age

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"Connected: team 'testteam' (age-v1 encrypted)."* ]]
  [[ "$output" == *"Back this up now"* ]]
  # The route moved from the snapshot pair to the handoff bundle (#668); the
  # path and quoting it gained in #667 stay. `grep -q`, not `[[ ]]`: a failing
  # `[[ ]]` mid-body is not enforced on bash 3.2 (#670).
  printf '%s\n' "$output" | grep -q -F -- "key.sh' handoff 'testteam' --out <file>"
  sync_config="$TEST_SKILL_DIR/db/remote-sync/testteam.json"
  [ -f "$sync_config" ]
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$sync_config")') AS TEXT), '\$.cipher_profile');")" = "age-v1" ]
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$sync_config")') AS TEXT), '\$.local_security_history[0].minimum_security_mode');")" = "e2ee-required" ]
  [ -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"encryption: age-v1, key present"* ]]
}

@test "status (text and JSON) counts messages sealed with an older key on their own line, and never a missing-key row" {
  skip_if_no_age
  local cfg server remote row n
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  server=$(jq -r '.remote_binding.server_instance_id' "$cfg")
  remote=$(jq -r '.remote_binding.remote_team_id' "$cfg")
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$(printf '%s\n' "$output" | grep -c -F "messages not shown")" -eq 0 ]
  [ "$(bash "$SCRIPTS/remote.sh" status testteam --json | jq -r '.messages_sealed_with_older_key')" = 0 ]
  for n in 1 2; do
    row=$(jq -nc --arg seq "9$n" --arg id "550e8400-e29b-41d4-a716-4466554400f$n" '
      {type:"sync_pull_message",server_seq:$seq,id:$id,server_received_at:"2026-07-20T13:05:00.000000Z",
       envelope:{v:1,cipher:"age-v1",key_id:"epoch-1",blob:"YWdl"},
       status:"policy_violation",reason:"key-older-than-in-force",policy_revision:"0",local_security_revision:"0"}')
    printf '%s\n%s\n' "$row" "$(jq -nc --arg n "9$n" '{type:"sync_pull_cursor",next_after:$n}')" |
      bash "$SCRIPTS/internal/storage-sync-driver.sh" apply testteam "$server" "$remote" 1 >/dev/null
  done
  row=$(jq -nc '{type:"sync_pull_message",server_seq:"93",id:"550e8400-e29b-41d4-a716-4466554400f3",
     server_received_at:"2026-07-20T13:05:00.000000Z",envelope:{v:1,cipher:"age-v1",key_id:"epoch-2",blob:"YWdl"},
     status:"pending_key",reason:"age identity missing",policy_revision:"0",local_security_revision:"0"}')
  printf '%s\n%s\n' "$row" '{"type":"sync_pull_cursor","next_after":"93"}' |
    bash "$SCRIPTS/internal/storage-sync-driver.sh" apply testteam "$server" "$remote" 1 >/dev/null
  # A key change is known here (a journal line): only then is the store asked.
  printf '%s\n' '{"type":"key_rotated","id":"018f0000-0000-7000-8000-0000000000a1","epoch":"1","key_id":"epoch-2","fingerprint":"0000000000000000000000000000000000000000000000000000000000000000","at":"2026-07-30T00:00:00Z"}' \
    >> "$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q -F "messages not shown: 2 (sent with an older key after the key was changed)"
  printf '%s\n' "$output" | grep -q -F "encryption: age-v1, key present"
  [ "$(bash "$SCRIPTS/remote.sh" status testteam --json | jq -r '.messages_sealed_with_older_key')" = 2 ]
}

@test "connect --e2ee: one engine cycle accepts an endpoint outside the plaintext allowlist" {
  skip_if_no_age
  local public_endpoint="http://0.0.0.0:$MOCK_PORT"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$public_endpoint" --e2ee testteam
  [ "$status" -eq 0 ]
  grep -qF "Connected: team 'testteam' (age-v1 encrypted)." <<<"$output"

  # connect waits only for the engine's capabilities marker. The cycle stamp
  # is stronger evidence: it is written only after a complete health,
  # capability, pull, and push cycle has returned successfully.
  wait_for_file "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  grep -qF '"type":"sync_cycle_stamp"' \
    "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
}

@test "set-endpoint: an age-v1 team may move to an address outside the plaintext allowlist, decided by its own binding (#1019)" {
  skip_if_no_age
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://0.0.0.0:$MOCK_PORT" testteam
  [ "$status" -eq 0 ]
  refute grep -qF 'must be https://' <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "http://0.0.0.0:$MOCK_PORT" ]
}

@test "set-endpoint: a plaintext team is still refused a move to an address outside the allowlist" {
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" set-endpoint --endpoint "http://0.0.0.0:$MOCK_PORT" testteam
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT" ]
}

@test "connect defaults to plain even when the team already has a key" {
  skip_if_no_age
  bash "$SCRIPTS/key.sh" generate testteam

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"plain sync was selected"* ]]
  [[ "$output" == *"pass --e2ee"* ]]
  [ ! -f "$TEST_SKILL_DIR/db/remote-sync/testteam.json" ]
  [ -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"encryption: none (local key is not used by this binding)"* ]]
}

@test "connect: a keyed team fails closed when the remote disallows age-v1" {
  skip_if_no_age
  MOCK_CONNECT_NO_AGE=1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not allow age-v1"* ]]
  [[ "$output" == *"refusing to fall back to plaintext"* ]]
  [ ! -f "$TEST_SKILL_DIR/db/remote-sync/testteam.json" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "connect: moves the team into its own per-team store (Done-when 2)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  # A connected team's rows are migrated out of the shared store into a
  # per-team one; connect exits non-zero if that migration fails.
  run find "$TEST_SKILL_DIR" -path '*teams/testteam/messages.db'
  [ -n "$output" ]
}

@test "sync engine outlives the process group of the command that started it (#1941)" {
  # Native Windows process groups/signals do not map onto POSIX the way this
  # test needs (same reason skip_on_windows exists elsewhere); the fix's
  # Git-Bash fallback is deliberately the unchanged prior behavior there, so
  # there is nothing to prove on that platform anyway.
  skip_on_windows "#1941: no setsid/perl fallback claimed on native Windows"
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  local pidfile="$SCRIPTS/../run/remote-sync.testteam.pid"
  wait_for_file "$pidfile"
  bash "$SCRIPTS/remote.sh" sync stop testteam
  wait_for_missing "$pidfile"

  # Stand in for a command (a Codex shell tool call, #1941's own trigger)
  # that runs in its own process group and is reaped as a whole group when
  # it ends. The launcher gets its group from perl's setsid (see
  # _start_1941_launcher): that is only how this TEST gives it a process group
  # of its own, portably (there is no setsid binary on macOS); it is not the
  # fix under test (scripts/remote.sh's own setsid/perl use).
  #
  # The launcher stays alive (it sleeps after `sync start` returns) and carries
  # a nonce in its arguments, so the group that is signalled below is one this
  # test can prove is its own. A group id taken from a process that has already
  # exited can be reused by anybody on a shared machine.
  _perl_for_1941
  _start_1941_launcher
  local nonce="$_N1941"
  wait_for_file "$TEST_SKILL_DIR/1941.launcher.pid"
  local launcher_pid
  launcher_pid="$(cat "$TEST_SKILL_DIR/1941.launcher.pid")"
  wait_for_file "$pidfile"
  # Signal only after `sync start` has returned successfully, as #1941's
  # trigger does. The pidfile is written right after the fork, before setsid
  # has run in the engine, so signalling on the pidfile alone could reach an
  # engine that is still in the launcher's group: a test race, not the bug
  # (ubuntu CI).
  wait_for_file "$_M1941"
  local engine_pid
  engine_pid="$(cat "$pidfile")"

  # Signal the launcher's group only after checking, immediately before, that
  # its leader is still this test's own job: it is one of this shell's jobs, its
  # group id is its own pid, and its arguments carry the nonce.
  # On unfixed code the engine still carries that group (this is #1941's own
  # repro), so sending it this signal is exactly what Codex ending the command
  # would do. On fixed code nothing else is left in the group to catch it.
  local leader
  leader="$(ps -o pgid=,command= -p "$launcher_pid" 2>/dev/null)"
  grep -qF -- "$nonce" <<<"$leader"
  [ "$(awk '{print $1}' <<<"$leader")" = "$launcher_pid" ]
  jobs -p | grep -qx "$launcher_pid"
  _signal_1941_group || { echo "#1941: the launcher's group was not signalled (rc=$?)" >&2; return 1; }
  _reap_1941_launcher
  # the signal really reached the launcher's whole group (the sleeper carries the nonce)
  [ "$_R1941" -lt 10 ]
  [ "$(_count_1941_survivors)" = 0 ]
  sleep 0.3
  kill -0 "$engine_pid" 2>/dev/null
  [ "$(cat "$pidfile")" = "$engine_pid" ]
  bash "$SCRIPTS/remote.sh" sync stop testteam
}

@test "the #1941 launcher is reaped by teardown even when a check ends the test early" {
  skip_on_windows "#1941: no process-group claim on native Windows"
  # Start the launcher and stop at once, before it has had time to start its
  # sleep and before anything has been recorded about it -- the earliest point
  # a failing check could end the test. What teardown runs must leave nothing.
  _perl_for_1941
  _start_1941_launcher
  _reap_1941_launcher
  [ "$_R1941" -lt 10 ]
  [ "$(_count_1941_survivors)" = 0 ]

  # And again after the launcher has got as far as sleeping, which is the state
  # a later failing check would leave behind.
  _start_1941_launcher
  wait_for_file "$TEST_SKILL_DIR/1941.launcher.pid"
  local n=0
  while [ "$(_count_1941_survivors)" -lt 2 ] && [ "$n" -lt 100 ]; do
    n=$((n + 1))
    sleep 0.1
  done
  [ "$(_count_1941_survivors)" -ge 1 ]
  _reap_1941_launcher
  [ "$_R1941" -lt 10 ]
  [ "$(_count_1941_survivors)" = 0 ]

  # And it is what teardown actually calls.
  declare -f teardown | grep -q '_reap_1941_launcher'
}

@test "the #1941 cleanup never signals a group that is not verifiably the launcher's" {
  _perl_for_1941
  # A bystander that leads a group of its own, as a recycled launcher pid could.
  # Its argv carries a nonce of its own and it is registered at once, so that
  # teardown removes it whatever fails below.
  _VN1941="agmsg-1941-bystander-$$-$RANDOM"
  perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' bash -c 'sleep 30; : "$1"' bystander "$_VN1941" &
  _V1941=$!
  local victim="$_V1941" i=0
  while [ "$(ps -o pgid= -p "$victim" 2>/dev/null | tr -d ' ')" != "$victim" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.05; done
  [ "$(ps -o pgid= -p "$victim" | tr -d ' ')" = "$victim" ]
  # the launcher token points at the bystander's group, but the nonce is not its
  _C1941="$victim"; _N1941="agmsg-1941-not-this-one-$RANDOM"; _S1941=""
  run _signal_1941_group
  [ "$status" -eq 1 ]
  # the token is spent by the attempt as well, and the bystander is untouched
  _signal_1941_group || true
  [ "$_S1941" = 1 ]
  kill -0 "$victim"
  _C1941=""
  # and the bystander cleanup takes its children with it
  _reap_bystander_1941
  sleep 0.3
  [ "$(ps -axo pgid= 2>/dev/null | tr -d ' ' | grep -cx "$victim")" = 0 ]
}

@test "connect: starts a background sync engine that disconnect stops (Done-when 4)" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  local pidfile="$SCRIPTS/../run/remote-sync.testteam.pid"
  wait_for_file "$pidfile"
  bash "$SCRIPTS/remote.sh" disconnect testteam
  wait_for_missing "$pidfile"
}

@test "connect: mints team_id and member_ids for a team that predates local ids" {
  # A legacy team: agents but no team_id, members with no member_id. Give it an
  # initialized store so the connect-time migration has something to move.
  mkdir -p "$TEST_SKILL_DIR/teams/legacyteam"
  printf '{"name":"legacyteam","agents":{"alice":{"type":"claude-code"},"bob":{"type":"codex"}},"created_at":"2026-01-01T00:00:00Z"}\n' \
    > "$TEST_SKILL_DIR/teams/legacyteam/config.json"
  bash -c '. "$1/scripts/lib/storage.sh"; agmsg_storage_load; storage_init "$2" >/dev/null' \
    x "$SCRIPTS/.." legacyteam
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" legacyteam
  [ "$status" -eq 0 ]
  local cfg="$TEST_SKILL_DIR/teams/legacyteam/config.json"
  # The whole roster is now id-holding (all-or-none): a team_id and a member_id
  # for every member, minted at connect.
  [[ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.team_id');")" =~ ^[0-9a-f]{8}- ]]
  [ -n "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.alice.member_id');")" ]
  [ -n "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents.bob.member_id');")" ]
}

@test "connect: a second connect does not re-register, it resumes (Done-when 5, #143)" {
  # This test used to assert the opposite -- that a repeat connect FAILED with
  # "already registered". That assertion was the dead end #143 reports: the
  # same team, with the same roster, could never finish a connect whose later
  # steps had failed. The server's rule is unchanged and still right (a team_id
  # registers once, refused like a non-fast-forward push); what changed is that
  # the client no longer sends a registration it can see is already done.
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  local first_revision
  first_revision="$(_binding_field testteam binding_revision)"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -Fq "adopting that registration" <<<"$output"
  # No POST was attempted: the announcement that precedes it is absent, and a
  # POST here would have been refused 409.
  [[ "$output" != *"Connecting team"* ]]
  [[ "$output" != *"already registered on this remote"* ]]
  [ "$(_binding_field testteam binding_revision)" -gt "$first_revision" ]
}

# --- status --------------------------------------------------------------

@test "status: reports 'never connected' for an unknown team" {
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"never been connected"* ]]
}

@test "status: with no <team> lists every locally-known connected team" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  bash "$SCRIPTS/join.sh" secondteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" secondteam >/dev/null
  run bash "$SCRIPTS/remote.sh" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"testteam"* ]]
  [[ "$output" == *"secondteam"* ]]
}

# --- connect: pending/resume (B5) -----------------------------------------

# --- disconnect ------------------------------------------------------------

@test "disconnect: stops the engine and clears local state" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"Disconnected 'testteam'. Local sync state cleared"* ]]
  [[ "$output" != *"Revoking credential"* ]]
  [[ "$output" != *"revoke it from the console"* ]]
  # The binding is marked disconnected locally. No server round-trip is needed
  # because the current connect model does not create a server credential.
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$SCRIPTS/../teams/testteam/config.json') AS TEXT), '\$.remote_binding.disconnected_at');")" != "" ]
}

@test "disconnect: a pulled no-auth team does not report a failed credential revoke" {
  local pull_team_id="018f3f7e-2222-7000-8000-000000000002"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" \
    --team-id "$pull_team_id" cloned
  [ "$status" -eq 0 ]

  run bash "$SCRIPTS/remote.sh" disconnect cloned
  [ "$status" -eq 0 ]
  [[ "$output" == *"Disconnected 'cloned'. Local sync state cleared"* ]]
  [[ "$output" != *"Revoking credential"* ]]
  [[ "$output" != *"revoke it from the console"* ]]
}

@test "disconnect: refuses when the binding was replaced after it chose one" {
  # The generation guard, on a binding with no credential -- which is every
  # binding now. disconnect decides what to unbind from one snapshot, then stops
  # the engine, then writes. A reconnect landing in that gap installs a NEWER
  # binding, and marking THAT disconnected would tear down a connection this
  # call never touched.
  #
  # Ordered by a synchronisation primitive, not by a delay. The stand-in engine
  # traps TERM and reports it: receiving TERM proves disconnect has already
  # taken its snapshot and is inside the engine stop, which is exactly the gap.
  # The replacement lands there, and only then is the engine let go.
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  local cfg="$SCRIPTS/../teams/testteam/config.json"
  local pidfile="$SCRIPTS/../run/remote-sync.testteam.pid"
  local termed="$TEST_SKILL_DIR/engine-termed"
  local release="$TEST_SKILL_DIR/engine-release"

  # Replace the real engine with one that stops when we say so. Its argv has to
  # end the way the status check expects, or the stop declines to reap it.
  local real_pid; real_pid="$(cat "$pidfile" 2>/dev/null || true)"
  [ -n "$real_pid" ] && kill "$real_pid" 2>/dev/null
  TERMED="$termed" RELEASE="$release" bash -c '
    trap "touch \"$TERMED\"" TERM
    while [ ! -f "$RELEASE" ]; do sleep 0.02; done
  ' "$SCRIPTS/internal/remote-sync.mjs" run --team testteam &
  local fake=$!
  echo "$fake" > "$pidfile"

  bash "$SCRIPTS/remote.sh" disconnect testteam > "$TEST_SKILL_DIR/dc.out" 2>&1 &
  local dc=$!

  # Wait for the seam itself, not for a duration.
  local i
  for i in $(seq 1 300); do
    [ -f "$termed" ] && break
    sleep 0.02
  done
  [ -f "$termed" ] || { echo "disconnect never reached the engine stop"; false; }

  # A concurrent reconnect: same team, newer generation.
  python3 - "$cfg" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    document = json.load(handle)
binding = document["remote_binding"]
binding["binding_revision"] = int(binding.get("binding_revision") or 0) + 1
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(document, handle)
    handle.write("\n")
PY

  touch "$release"
  local dc_status=0
  wait "$dc" || dc_status=$?
  wait "$fake" 2>/dev/null || true
  local out; out="$(cat "$TEST_SKILL_DIR/dc.out")"
  echo "disconnect exited $dc_status; output: $out"

  [ "$dc_status" -ne 0 ] || { echo "disconnect succeeded against a replaced binding"; false; }
  [[ "$out" == *"binding changed to something else during disconnect"* ]]
  # ...and the newer binding is still active.
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$cfg') AS TEXT), '\$.remote_binding.disconnected_at');")" = "" ]
}

@test "disconnect: no replacement can land while the engine it chose is being stopped" {
  # The half the generation check cannot cover. connect writes its binding under
  # the team lock and starts the engine after releasing it, so a reconnect
  # landing between disconnect's snapshot and an unlocked stop would have ITS
  # engine killed by a call that then refuses to write. The stop therefore
  # happens inside the same hold as the snapshot.
  #
  # Observed by exclusion rather than by racing: while disconnect is inside the
  # stop, a separate process asks for the same lock with a short retry budget
  # and must be refused. Nothing here depends on who wins a lock -- being shut
  # out IS the invariant.
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  local pidfile="$SCRIPTS/../run/remote-sync.testteam.pid"
  local termed="$TEST_SKILL_DIR/engine-termed"
  local release="$TEST_SKILL_DIR/engine-release"

  local real_pid; real_pid="$(cat "$pidfile" 2>/dev/null || true)"
  [ -n "$real_pid" ] && kill "$real_pid" 2>/dev/null
  # argv has to end the way _remote_sync_engine_status expects, or the stop
  # declines to reap it and the seam is never reached.
  TERMED="$termed" RELEASE="$release" bash -c '
    trap "touch \"$TERMED\"" TERM
    while [ ! -f "$RELEASE" ]; do sleep 0.02; done
  ' "$SCRIPTS/internal/remote-sync.mjs" run --team testteam &
  local engine=$!
  echo "$engine" > "$pidfile"

  bash "$SCRIPTS/remote.sh" disconnect testteam > "$TEST_SKILL_DIR/dc.out" 2>&1 &
  local dc=$!

  local i
  for i in $(seq 1 300); do [ -f "$termed" ] && break; sleep 0.02; done
  [ -f "$termed" ] || { echo "disconnect never reached the engine stop"; false; }

  # A would-be replacement writer, while the stop is in progress.
  run env AGMSG_LOCK_TRIES=5 SCRIPTS="$SCRIPTS" bash -c '
    . "$SCRIPTS/lib/registry-lock.sh"
    agmsg_lock_acquire "$SCRIPTS/../teams/testteam"
  '
  [ "$status" -ne 0 ] || {
    echo "the lock was available during the engine stop: a reconnect could have landed"
    false
  }
  [[ "$output" == *"timed out acquiring registry lock"* ]]

  touch "$release"
  local dc_status=0
  wait "$dc" || dc_status=$?
  wait "$engine" 2>/dev/null || true
  # Nothing was contending, so the disconnect itself completes normally.
  [ "$dc_status" -eq 0 ] || { echo "disconnect failed: $(cat "$TEST_SKILL_DIR/dc.out")"; false; }
}

@test "disconnect: fails for a team that isn't connected" {
  run bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not connected"* ]]
}

# --- status --json (ADR 0007 addendum) --------------------------------------

@test "status --json: reports the strict schema for an active connection" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.local_team');")" = "testteam" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.endpoint');")" = "$ENDPOINT" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.state');")" = "active" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.engine_state');")" = "running" ]
  [ "$(sqlite_mem "SELECT json_type('$(echo "$output" | sed "s/'/''/g")', '\$.engine_pid');")" = "integer" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.server_instance_id');")" != "" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.remote_team_id');")" != "" ]
  # The register binding carries no credential; the field is still emitted for
  # a stable schema, but as null (removed with the credential/E2EE cleanup).
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.credential_id');")" = "" ]
}

@test "status --json: reports state=disconnected after disconnect" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  bash "$SCRIPTS/remote.sh" disconnect testteam
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.state');")" = "disconnected" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.engine_state');")" = "stopped" ]
  [ "$(sqlite_mem "SELECT json_type('$(echo "$output" | sed "s/'/''/g")', '\$.engine_pid');")" = "null" ]
}

@test "status --json: the endpoint is scheme, host and port only, as in the text status" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  bash "$SCRIPTS/remote.sh" disconnect testteam
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" updated
  updated="$(jq '.remote_binding.endpoint = "http://user:pw@127.0.0.1:1/t/path-part/x?q=1#frag"' "$cfg")"
  printf '%s' "$updated" > "$cfg"
  run bash "$SCRIPTS/remote.sh" status testteam --json
  [ "$status" -eq 0 ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.endpoint');")" = "http://127.0.0.1:1" ]
  refute grep -Fq 'path-part' <<<"$output"
  refute grep -Fq 'user:pw' <<<"$output"
  refute grep -Fq 'q=1' <<<"$output"
  run bash "$SCRIPTS/remote.sh" status --json
  [ "$status" -eq 0 ]
  refute grep -Fq 'path-part' <<<"$output"
}

@test "status --json: errors for a team that has never been connected" {
  run bash "$SCRIPTS/remote.sh" status ghostteam --json
  [ "$status" -ne 0 ]
  [[ "$output" == *"has never been connected"* ]]
}

@test "status --json: with no <team>, empty output when nothing is connected" {
  run bash "$SCRIPTS/remote.sh" status --json
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "status --json: with no <team>, emits one JSONL line per connected team" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  bash "$SCRIPTS/join.sh" otherteam bob claude-code /tmp/project-b
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" otherteam
  run bash "$SCRIPTS/remote.sh" status --json
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 2 ]
  local testteam_line otherteam_line
  testteam_line="$(echo "$output" | grep testteam | grep -v otherteam)"
  otherteam_line="$(echo "$output" | grep otherteam)"
  [ -n "$testteam_line" ]
  [ -n "$otherteam_line" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$testteam_line" | sed "s/'/''/g")', '\$.local_team');")" = "testteam" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$otherteam_line" | sed "s/'/''/g")', '\$.local_team');")" = "otherteam" ]
}

@test "status: a team name containing a single quote doesn't break status or status --json (#87-class / .param set fix)" {
  local team="o'brien-team"
  bash "$SCRIPTS/join.sh" "$team" carol claude-code /tmp/project-c
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" "$team"
  [ "$status" -eq 0 ]
  [[ ! "$output" =~ ".parameter" ]]
  run bash "$SCRIPTS/remote.sh" status "$team"
  [ "$status" -eq 0 ]
  [[ ! "$output" =~ ".parameter" ]]
  [[ "$output" == *"connected"* ]]
  run bash "$SCRIPTS/remote.sh" status "$team" --json
  [ "$status" -eq 0 ]
  [[ ! "$output" =~ ".parameter" ]]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$output" | sed "s/'/''/g")', '\$.local_team');")" = "$team" ]
}

_truncate_team_config() {  # $1 = team -> replaces its config.json with malformed JSON
  local cfg="$TEST_SKILL_DIR/teams/$1/config.json"
  [ -f "$cfg" ] || { echo "no config.json for $1 to truncate" >&2; return 1; }
  printf '{"remote_binding": {"connected_at": "2026-01-01T00:00' > "$cfg"
}

@test "status --json (aggregate): a team whose config could not be read gets an explicit line, not silence (#650)" {
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  _truncate_team_config beta
  bash "$SCRIPTS/join.sh" gamma erin claude-code /tmp/project-gamma  # joined, never connected

  run bash "$SCRIPTS/remote.sh" status --json
  [ "$status" -eq 0 ]
  [ "$(echo "$output" | wc -l | tr -d ' ')" -eq 2 ]
  local testteam_line beta_line
  testteam_line="$(echo "$output" | grep testteam)"
  beta_line="$(echo "$output" | grep beta)"
  [ -n "$testteam_line" ]
  [ -n "$beta_line" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$beta_line" | sed "s/'/''/g")', '\$.local_team');")" = "beta" ]
  [ "$(sqlite_mem "SELECT json_extract('$(echo "$beta_line" | sed "s/'/''/g")', '\$.state');")" = "unreadable" ]
  # gamma was joined but never connected -- ordinary, stays silent. Its
  # absence here is the OTHER half of #650: a line must not be manufactured
  # for a team that was genuinely never bound, only for one that failed to
  # read.
  [[ "$output" != *"gamma"* ]]
}

@test "status <team> --json: an unreadable config is distinguishable from a genuinely unconnected team (#650)" {
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  _truncate_team_config beta

  run bash "$SCRIPTS/remote.sh" status beta --json
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not be read"* ]] && [[ "$output" != *"has never been connected"* ]]

  run bash "$SCRIPTS/remote.sh" status ghostteam --json
  [ "$status" -eq 1 ]
  [[ "$output" == *"has never been connected"* ]] && [[ "$output" != *"could not be read"* ]]
}

@test "status <team>: the text form distinguishes unreadable from unconnected too, with no leaked sqlite error (#650)" {
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  _truncate_team_config beta

  run bash "$SCRIPTS/remote.sh" status beta
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not be read"* ]] && [[ "$output" != *"has never been connected"* ]]
  # The pre-fix leak: a raw sqlite parse error reached stdout/stderr before
  # the (wrong) "has never been connected" line. The malformed check now
  # short-circuits before any field read is attempted.
  [[ "$output" != *"Error: stepping"* ]]
}

@test "status (aggregate, text): an unreadable team is reported and suppresses the false-reassuring 'No teams are connected' (#650)" {
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  _truncate_team_config beta

  run bash "$SCRIPTS/remote.sh" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"beta"* ]] && [[ "$output" == *"could not be read"* ]]
  [[ "$output" != *"No teams are connected."* ]]
}

@test "status <team> --json: a lock that cannot be acquired is reported as unreadable, not never-connected (#650)" {
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  local lock="$TEST_SKILL_DIR/teams/beta/.config.lock"
  mkdir "$lock"

  run env AGMSG_LOCK_TRIES=2 bash "$SCRIPTS/remote.sh" status beta --json
  rmdir "$lock"
  [ "$status" -eq 2 ]
  [[ "$output" == *"could not be read"* ]] && [[ "$output" != *"has never been connected"* ]]
}

@test "status <team> [--json]: the human and --json forms classify every config shape identically (#650 review)" {
  # a review finding: _remote_config_malformed checked json_valid but not the
  # top-level TYPE, so [] / null / 42 / "text" -- valid JSON, not an object
  # -- passed it, then fell through to json_extract-returns-null same as a
  # genuinely empty binding: rc=1 "never connected". The --json path's
  # python isinstance(dict) check already rejected these (rc=2), so the
  # same file classified differently on the two paths.
  #
  # Fixing the bash side alone (tightening its check to match python's)
  # would leave two independent implementations of one question, the exact
  # shape that produced this gap in the first place -- the same structural
  # mistake as #722 (also fixed by collapsing to one implementation both
  # callers use). This test pins that AGREEMENT, not just each side's own
  # correctness: it fails if either side's classifier ever changes without
  # the other, even though _remote_config_shape_ok is now the single
  # implementation both call, in case a future edit reintroduces a
  # divergent path.
  bash "$SCRIPTS/join.sh" beta dave claude-code /tmp/project-beta
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" beta
  local cfg="$TEST_SKILL_DIR/teams/beta/config.json"
  local valid_cfg
  valid_cfg="$(cat "$cfg")"

  local shape content expect
  for shape in valid never_connected array null number string truncated; do
    case "$shape" in
      valid)           content="$valid_cfg"; expect=0 ;;
      never_connected) content='{}'; expect=1 ;;
      array)           content='[]'; expect=2 ;;
      null)            content='null'; expect=2 ;;
      number)          content='42'; expect=2 ;;
      string)          content='"text"'; expect=2 ;;
      truncated)       content='{"remote_binding": {"connected_at": "2026-01-01T00:00'; expect=2 ;;
    esac
    printf '%s' "$content" > "$cfg"

    run bash "$SCRIPTS/remote.sh" status beta
    local human_status="$status"
    run bash "$SCRIPTS/remote.sh" status beta --json
    local json_status="$status"

    [ "$human_status" -eq "$expect" ] \
      || { echo "shape=$shape: human form expected exit $expect, got $human_status" >&2; false; }
    [ "$json_status" -eq "$expect" ] \
      || { echo "shape=$shape: --json form expected exit $expect, got $json_status" >&2; false; }
  done
}











#
# Deterministic, single-threaded simulation of the race flagged in review (see
# feat/remote-connect-onboarding's PR #479): rather than actually racing two
# live processes, pre-insert a row in the runtime `locks` table matching
# exactly what `_remote_pending_lock_acquire` would have written, then
# assert the OTHER operation either blocks (live owner) or reclaims (dead
# owner) as appropriate. AGMSG_PENDING_LOCK_TRIES keeps the timeout fast.

_insert_pending_lock_row() {
  local key="$1" owner_pid="$2" db="$SCRIPTS/../db/messages.db"
  sqlite3 "$db" "
CREATE TABLE IF NOT EXISTS locks (
  resource TEXT PRIMARY KEY,
  owner_pid INTEGER NOT NULL,
  acquired_at TEXT NOT NULL
);
INSERT OR REPLACE INTO locks(resource, owner_pid, acquired_at)
VALUES ('remote-pending.$key', $owner_pid, strftime('%Y-%m-%dT%H:%M:%SZ','now'));
"
}




# --- dispatch --------------------------------------------------------------

@test "remote.sh: unknown subcommand prints usage and exits non-zero" {
  run bash "$SCRIPTS/remote.sh" bogus
  [ "$status" -ne 0 ]
  [[ "$output" == *"Usage:"* ]]
  [[ "$output" == *"pull"* ]]
}

# --- python3 preflight (dependency tiering: remote = +python3) -------------

@test "remote status: fails fast with an install message when python3 is absent, never hangs" {
  local no_py3; no_py3="$(path_without_python3)"
  run env PATH="$no_py3" bash "$SCRIPTS/remote.sh" status
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires python3"* ]]
  [[ "$output" == *"brew install python3"* ]]
}

@test "remote connect: fails fast with an install message when python3 is absent" {
  local no_py3; no_py3="$(path_without_python3)"
  run env PATH="$no_py3" bash "$SCRIPTS/remote.sh" connect testteam https://example.invalid tok
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires python3"* ]]
}

@test "remote disconnect: fails fast with an install message when python3 is absent" {
  local no_py3; no_py3="$(path_without_python3)"
  run env PATH="$no_py3" bash "$SCRIPTS/remote.sh" disconnect testteam
  [ "$status" -eq 1 ]
  [[ "$output" == *"requires python3"* ]]
}


@test "remote doctor: still runs without python3, and reports it as a failed check (not a crash)" {
  local no_py3; no_py3="$(path_without_python3)"
  run env PATH="$no_py3" bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"[ ] python3 on PATH"* ]]
  [[ "$output" == *"Some checks failed"* ]]
}

@test "remote doctor: reports python3 as present when it is available" {
  run bash "$SCRIPTS/remote.sh" doctor
  [[ "$output" == *"[x] python3 on PATH"* ]]
}

# --- delta review P1: doctor must also check node (sync data plane) ----
# Node is a SEPARATE, independent dependency from python3 (remote sync data
# plane vs. remote control plane) -- doctor claiming "All checks passed"
# with age+python3 present but node missing would contradict reality, since
# remote-sync.sh cannot run without node.

@test "remote doctor: reports node as a failed check (not silently ignored) when unusable, and does not claim overall success" {
  run env AGMSG_NODE=/definitely/does/not/exist/node bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"[ ] node on PATH"* ]]
  [[ "$output" == *"Some checks failed"* ]]
}

@test "remote doctor: reports node as present when it resolves to a usable binary" {
  run bash "$SCRIPTS/remote.sh" doctor
  [[ "$output" == *"[x] node on PATH"* ]]
}

@test "remote doctor: passes with the full toolchain installed" {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 \
    && command -v python3 >/dev/null 2>&1 && command -v node >/dev/null 2>&1 \
    || skip "all doctor prerequisites are not installed"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"All prerequisite checks passed."* ]]
}

PULL_TEAM_ID=018f3f7e-2222-7000-8000-000000000002

@test "remote pull: clones a team, keeping the id the server gave" {
  # This team is a PLAIN one: say so. The fixture's default declaration is
  # age-v1, and the engine now follows the declaration rather than the
  # envelope count -- a team declared sealed with no key on this machine is
  # locked, correctly, and that is a different test from this one.
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  local cmd_name
  cmd_name="$(basename "$TEST_SKILL_DIR")"
  # This fixture's stream carries no roster events, so this machine cannot name
  # a single member -- and the advice that used to print here was "join with a
  # new agent name", which is precisely what cannot be done safely from an empty
  # roster: every name looks free, including the ones already answering
  # elsewhere (#743). The pull is still a success; what it may not do is call
  # the team ready.
  # `grep`/`refute`, not `[[ ]]`: a non-last `[[ ]]` cannot fail the test on
  # bash 3.2, so on macOS these would be decoration (#670).
  printf '%s\n' "$output" | grep -q -F -- "This team is local, but not yet usable for joining."
  printf '%s\n' "$output" | grep -q -F -- "No members are known here yet."
  refute grep -qF -- "This team is now local and ready for normal use." <<<"$output"
  refute grep -qF -- "then join with a new agent name" <<<"$output"
  # And NOT the locked branch's guidance. Asserting only that the right line is
  # present would pass for an output carrying both, which is what a reader
  # cannot reconcile -- the shape reported in #147.
  [[ "$output" != *"local but locked"* ]]
  [[ "$output" != *"unlock"* ]]
  local cfg
  cfg="$TEST_SKILL_DIR/teams/cloned/config.json"
  [ -f "$cfg" ]
  # Not minted here: the id is the one the server answered with.
  [ "$(sqlite_mem "SELECT json_extract(readfile('$(rf "$cfg")'), '\$.team_id');")" = "$PULL_TEAM_ID" ]
  [ "$(sqlite_mem "SELECT json_extract(readfile('$(rf "$cfg")'), '\$.drivers.partition');")" = "per-team" ]
  [ -f "$TEST_SKILL_DIR/db/teams/cloned/messages.db" ]
  # Pull arrives into an empty local team, so it can select the isolated partition
  # before bootstrap. Imported remote rows must never leak into the shared
  # store that local-only teams and external readers still use.
  if sqlite3 "$TEST_SKILL_DIR/db/messages.db" \
      "SELECT name FROM sqlite_master WHERE type='table' AND name='events';" |
      grep -qx events; then
    [ "$(sqlite3 "$TEST_SKILL_DIR/db/messages.db" \
      "SELECT COUNT(*) FROM events WHERE team='cloned';")" -eq 0 ]
  fi
}

# #963's sibling: the client announces its own version on every request, so a
# server can eventually tell an unannounced (pre-1.3.1) client apart from one
# that announced and could not read VERSION. Covers both call surfaces that
# reach the agmsg server -- remote-sync.mjs's fetch() (through pull, which
# also exercises the engine's own requests) and remote.sh's own curl helpers
# (through connect's POST /v1/connect and pull's GET /v1/capabilities +
# /v1/members) -- and both directions: VERSION present names its value,
# VERSION absent still sends the fixed "unknown" string rather than an empty
# value or no header at all.
@test "remote pull and connect: announce the client version, and 'unknown' when VERSION cannot be read" {
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server

  printf 'v1.3.1-test\n' > "$TEST_SKILL_DIR/VERSION"
  # connect: both curl helpers in one call -- _remote_http_post_json for
  # POST /v1/connect itself, then _remote_http_get_json (via
  # _remote_adopt_registration) for the capabilities/members follow-up. pull
  # does NOT go through either: it reaches the server through
  # remote-sync.sh pull-bootstrap, i.e. remote-sync.mjs's fetch() path only
  # -- confirmed by grepping cmd_pull for both curl helper names and finding
  # neither. testteam already exists locally (setup()) and was minted with
  # this mock server's team_id, so this is the cheapest way to reach it.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/last-client-version" | jq -r '.value')" = "v1.3.1-test" ]
  # connect started a background engine that keeps polling with the version it
  # read at spawn time, cached for its own process life -- left running, its
  # next cycle would overwrite the check below with this stale value. Same
  # reason every step below also disconnects before the next check.
  bash "$SCRIPTS/remote.sh" disconnect testteam

  # pull: remote-sync.mjs's fetch() path only (see above).
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" versioned1
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/last-client-version" | jq -r '.value')" = "v1.3.1-test" ]
  bash "$SCRIPTS/remote.sh" disconnect versioned1

  rm -f "$TEST_SKILL_DIR/VERSION"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" versioned2
  [ "$status" -eq 0 ]
  [ "$(curl -sS "$ENDPOINT/_test/last-client-version" | jq -r '.value')" = "unknown" ]
  bash "$SCRIPTS/remote.sh" disconnect versioned2

  # An invalid byte in VERSION, under a UTF-8 locale, through connect again --
  # a pull here would not exercise the bug this covers, per the note above.
  # The curl helpers' sanitize step is a two-command pipeline (printf | sed),
  # and LC_ALL=C binding to only the first of the two left sed running in the
  # caller's own locale, where an invalid multibyte byte can make it fail
  # outright ("illegal byte sequence" on stderr) instead of just not matching
  # it (#1290 review). Forcing the locale here reproduces that even when the
  # suite's own environment happens to be C already. testteam was
  # disconnected, not forgotten, so it can be connected again.
  printf 'v1.3.1-\xc3-bad\n' > "$TEST_SKILL_DIR/VERSION"
  run env LANG=en_US.UTF-8 LC_ALL=en_US.UTF-8 \
    bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  refute grep -qF -- "illegal byte sequence" <<<"$output"
  refute grep -qF -- "sed:" <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/last-client-version" | jq -r '.value')" = "v1.3.1--bad" ]
}

# The three callers changed by #730, each with a start refusal injected.
#
# The refusal itself is covered in tests/test_remote_engine_start_refusal.bats,
# but only through `sync start`. Without these, the four-path asymmetry that
# change is about -- unlock fails, pull and connect report and carry on -- is
# only prose in the commit message. Found in review.
#
# The injection is a read-only pidfile rather than an unwritable run dir: the
# rest of connect and pull write under run/ too, and taking the whole directory
# away would stop them for reasons that have nothing to do with the engine.
_deny_engine_pidfile() {
  # Two statements, not one. `local a="$1" b="…$a…"` builds b before a is
  # visible, so the pidfile came out as `remote-sync..pid` and the injection
  # silently missed -- the test then measured an ordinary pull and reported the
  # claim it was written to catch.
  local team="$1"
  local pidfile="$TEST_SKILL_DIR/run/remote-sync.$team.pid"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '%s\n' 2147483647 > "$pidfile"
  chmod a-w "$pidfile"
}

@test "remote pull: a start refusal is reported, and the pull still succeeds (#730)" {
  [ "$(id -u)" -ne 0 ] || skip "chmod does not restrict root"
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  _deny_engine_pidfile cloned

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  chmod u+w "$TEST_SKILL_DIR/run/remote-sync.cloned.pid" 2>/dev/null || true
  # Pull's purpose is to bring the team here, and it did.
  [ "$status" -eq 0 ]
  grep -qF "Pulled" <<<"$output"
  # But it must not claim an engine it could not start.
  refute grep -qF "Sync engine start requested" <<<"$output"
  grep -qF "The sync engine did not start" <<<"$output"
  grep -qF "could not start the sync engine" <<<"$output"
}

@test "remote connect: a start refusal is reported, and the binding still stands (#730)" {
  [ "$(id -u)" -ne 0 ] || skip "chmod does not restrict root"
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  bash "$SCRIPTS/join.sh" bound alice claude-code /tmp/project-bound >/dev/null
  _deny_engine_pidfile bound

  run bash "$SCRIPTS/remote.sh" connect bound --endpoint "$ENDPOINT"
  chmod u+w "$TEST_SKILL_DIR/run/remote-sync.bound.pid" 2>/dev/null || true
  # Connect's purpose is the binding, and it is written by this point.
  [ "$status" -eq 0 ]
  grep -qF "Connected:" <<<"$output"
  refute grep -qF "Sync engine start requested" <<<"$output"
  grep -qF "The sync engine did not start" <<<"$output"
  grep -qF "could not start the sync engine" <<<"$output"
}

@test "remote pull: starts a background sync engine that disconnect stops" {
  # This team is a PLAIN one: say so. The fixture's default declaration is
  # age-v1, and the engine now follows the declaration rather than the
  # envelope count -- a team declared sealed with no key on this machine is
  # locked, correctly, and that is a different test from this one.
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  # "Machine two ... pulls the team down, and continues" — continuing IS the
  # engine. A pulled team that only cloned would report a send as "Sent" and
  # stay local while status answered "connected"; pin the engine running and the
  # binding it continues against. This is what a green 56/0 slipped past.
  # "start requested", not "running": this path spawns the engine and records
  # its pid, and does not wait to see it come up (#730).
  [[ "$output" == *"Sync engine start requested"* ]]
  local pidfile="$SCRIPTS/../run/remote-sync.cloned.pid"
  wait_for_file "$pidfile"
  local cfg="$TEST_SKILL_DIR/teams/cloned/config.json"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.endpoint');")" = "$ENDPOINT" ]
  bash "$SCRIPTS/remote.sh" disconnect cloned
  wait_for_missing "$pidfile"
}

@test "remote pull: does not take a roster from the server" {
  # The server holds no membership -- it travels inside the envelope, so under
  # e2ee the server cannot read it. A roster invented here would be a guess
  # presented as fact; it is derived by replaying the team journal instead.
  #
  # The mock deliberately still answers with a members array, so this fails if
  # the client starts trusting one again rather than merely because none was
  # offered.
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  local cfg agents
  cfg="$TEST_SKILL_DIR/teams/cloned/config.json"
  agents="$(sqlite_mem "SELECT json_extract(readfile('$(rf "$cfg")'), '\$.agents');")"
  [ "$agents" = "{}" ]
}

@test "remote pull: refuses a team that already has history" {
  bash "$SCRIPTS/join.sh" occupied alice claude-code /tmp/project-b >/dev/null
  bash "$SCRIPTS/send.sh" occupied alice alice "already mine" >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" occupied
  [ "$status" -ne 0 ]
  [[ "$output" == *"already has history"* ]]
}

@test "remote pull: refuses a team whose history is in the LEGACY table" {
  # The shape the old guard could not see. It counted the event log only, so a
  # store whose history lives in the legacy `messages` table read as empty --
  # and this is the one case the guard exists to refuse. Asking the driver
  # instead means whichever shape that driver keeps is the shape that answers.
  bash "$SCRIPTS/join.sh" legacyteam alice claude-code /tmp/project-legacy >/dev/null
  local db
  db="$(cd "$TEST_SKILL_DIR" && bash -c '. scripts/lib/storage.sh; agmsg_db_path legacyteam')"
  sqlite3 "$db" "INSERT INTO messages (team, from_agent, to_agent, body, created_at)
                 VALUES ('legacyteam','alice','alice','old news','2026-01-01T00:00:00Z');"

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" legacyteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"already has history"* ]]
}

@test "remote pull: a same-named different team is refused WITH a way out (#680)" {
  # The refusal was right and said nothing else. An operator learned that two
  # things disagreed -- not which, not that their own team was untouched, not
  # that there are two ways forward.
  #
  # A team joined locally mints its own id, so this is the everyday collision:
  # same name, different team, no history to trip the earlier guard.
  bash "$SCRIPTS/join.sh" clash alice claude-code /tmp/project-clash >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" clash
  [ "$status" -ne 0 ] || return 1

  # Both ids, labelled, so the operator can tell which is which.
  printf '%s\n' "$output" | grep -q 'local id:' || return 1
  printf '%s\n' "$output" | grep -q -F -- "$PULL_TEAM_ID" || return 1
  # And that nothing was half-done.
  printf '%s\n' "$output" | grep -q 'Nothing local was changed' || return 1
  # The ordering point, which is the one that is expensive to learn late.
  printf '%s\n' "$output" | grep -q 'does not tell the server' || return 1

  # The first route is RUN, with its placeholder replaced by a free local name.
  # Parsing argv only shows the line survives a shell; it does not show the
  # line goes anywhere. The previous version of this route re-ran the command
  # that had just failed -- it parsed perfectly and returned the same refusal
  # forever. A way out has to come out.
  line="$(printf '%s\n' "$output" | grep -F -- "remote.sh' pull " | head -1)"
  [ -n "$line" ] || return 1
  run bash -c "${line%%<*}rescued"
  [ "$status" -eq 0 ] || { echo "the printed way out did not run: $output" >&2; return 1; }
  [ -f "$TEST_SKILL_DIR/teams/rescued/config.json" ] || return 1
  # And the local team it refused to touch is still theirs, still its own id.
  [ -f "$TEST_SKILL_DIR/teams/clash/config.json" ] || return 1
  still="$(python3 -c "import json;print(json.load(open('$TEST_SKILL_DIR/teams/clash/config.json'))['team_id'])")"
  [ "$still" != "$PULL_TEAM_ID" ] || return 1
}

@test "remote pull: a CONNECTED local team is not told to rename itself (#680)" {
  # Only one of the two states can take the rename route, and which one is
  # knowable here -- so it is decided here rather than handed over as a caveat.
  # rename-team.sh is local only: it never reads or writes `remote_binding` and
  # never tells the server, so renaming a connected team leaves the binding
  # naming the team the server still knows by the old name.
  bash "$SCRIPTS/join.sh" clashconn alice claude-code /tmp/project-clash-connected >/dev/null
  python3 - "$TEST_SKILL_DIR/teams/clashconn/config.json" <<'PY_BIND'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['remote_binding'] = {'endpoint': 'https://elsewhere.example',
                       'server_instance_id': '018f3f7e-9999-7000-8000-000000000000',
                       'remote_team_id': d['team_id'],
                       'connected_at': '2026-07-30T00:00:00Z',
                       'disconnected_at': None}
open(p, 'w').write(json.dumps(d) + '\n')
PY_BIND
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" clashconn
  [ "$status" -ne 0 ] || return 1
  # Captured before anything else runs. `run` overwrites $output, so a second
  # `run` used to check an ABSENCE would be greping the previous grep's empty
  # stdout -- and passing for that reason.
  out="$output"

  # The route that still works is offered.
  printf '%s\n' "$out" | grep -q -F -- "remote.sh' pull " || return 1
  # The one that would break their binding is not.
  run bash -c 'printf "%s\n" "$1" | grep -q "rename-team.sh"' _ "$out"
  [ "$status" -ne 0 ] || { echo "a connected team was told to rename itself" >&2; return 1; }
  # And it says why, rather than just going quiet.
  printf '%s\n' "$out" | grep -q 'it is connected' || return 1
}

@test "remote pull: a DISCONNECTED local team is still offered the rename (#680)" {
  # "has ever connected" is not "is connected". A disconnected team keeps its
  # connected_at and gains a disconnected_at, and reading the first alone
  # withheld a route it is entitled to. Its name is free to move: the
  # binding it would leave behind is already dead.
  bash "$SCRIPTS/join.sh" clashoff alice claude-code /tmp/project-clash-disconnected >/dev/null
  python3 - "$TEST_SKILL_DIR/teams/clashoff/config.json" <<'PY_BIND'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d['remote_binding'] = {'endpoint': 'https://elsewhere.example',
                       'server_instance_id': '018f3f7e-9999-7000-8000-000000000000',
                       'remote_team_id': d['team_id'],
                       'connected_at': '2026-07-30T00:00:00Z',
                       'disconnected_at': '2026-07-31T00:00:00Z'}
open(p, 'w').write(json.dumps(d) + '\n')
PY_BIND
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" clashoff
  [ "$status" -ne 0 ] || return 1
  out="$output"
  printf '%s\n' "$out" | grep -q -F -- "rename-team.sh' " || return 1
  printf '%s\n' "$out" | grep -q 'not connected' || return 1
  run bash -c 'printf "%s\n" "$1" | grep -q "it is connected"' _ "$out"
  [ "$status" -ne 0 ] || { echo "a disconnected team was called connected" >&2; return 1; }
}

@test "remote pull: the way out survives a team with a space and a quote (#680)" {
  # The printed `pull --team-id` line carries the team name back to a shell.
  local qteam="it's a clash"
  bash "$SCRIPTS/join.sh" "$qteam" alice claude-code /tmp/project-clash-quoted >/dev/null
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" "$qteam"
  [ "$status" -ne 0 ] || return 1
  out="$output"
  # The pull route no longer carries the local name -- it deliberately ends in
  # a placeholder for a FREE one -- so what has to survive a shell there is the
  # endpoint and the id.
  line="$(printf '%s\n' "$out" | grep -F -- "remote.sh' pull " | head -1)"
  [ -n "$line" ] || return 1
  # Everything up to the first placeholder: `<a-free-local-name>` is for the
  # reader to replace, and a shell reads it as a redirection.
  eval "set -- ${line%%<*}"
  [ "$1" = bash ] || return 1
  [ -f "$2" ] || return 1
  [ "$5" = "$ENDPOINT" ] || return 1
  [ "$7" = "$PULL_TEAM_ID" ] || return 1

  # The rename route is where the awkward name has to come back intact.
  line="$(printf '%s\n' "$out" | grep -F -- "rename-team.sh' " | head -1)"
  [ -n "$line" ] || return 1
  eval "set -- ${line%%<*}"
  [ "$1" = bash ] || return 1
  [ -f "$2" ] || return 1
  [ "$3" = "$qteam" ] || return 1
}

@test "remote pull: a caller that owns the guidance gets the ids, not the routes" {
  # Same split as everywhere else: the facts are true however agmsg was
  # invoked; the routes are this install's.
  bash "$SCRIPTS/join.sh" clash2 alice claude-code /tmp/project-clash2 >/dev/null
  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" pull \
    --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" clash2
  [ "$status" -ne 0 ] || return 1
  printf '%s\n' "$output" | grep -q 'local id:' || return 1
  printf '%s\n' "$output" | grep -q 'Nothing local was changed' || return 1
  run bash -c 'printf "%s\n" "$1" | grep -q "Two ways forward"' _ "$output"
  [ "$status" -ne 0 ] || return 1
}

@test "remote pull: requires an endpoint, a team id and a local name" {
  run bash "$SCRIPTS/remote.sh" pull --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" cloned
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID"
  [ "$status" -ne 0 ]
}

@test "remote pull: the cloned team can be read with the ordinary commands" {
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" cloned
  [ "$status" -eq 0 ]
  # The point of the whole step: the history is here, not just the team.
  [[ "$output" == *"2 message(s)"* ]]
  run bash "$SCRIPTS/history.sh" cloned alice
  [ "$status" -eq 0 ]
  [[ "$output" == *"history one"* ]]
  [[ "$output" == *"history two"* ]]
}

@test "remote pull: applies seven roster events alongside seventy-three messages" {
  MOCK_PULL_MIXED=1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" mixed
  [ "$status" -eq 0 ]
  [[ "$output" == *"73 message(s), 7 roster record(s)"* ]]

  local cfg journal
  cfg="$TEST_SKILL_DIR/teams/mixed/config.json"
  journal="$TEST_SKILL_DIR/teams/mixed/roster.jsonl"
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 7 ]
  [ "$(jq -s '[.[] | select(.type=="member_joined")] | length' "$journal")" -eq 7 ]
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  [ "$(storage_history mixed | jq -s 'length')" -eq 73 ]
}

@test "remote pull: seeds the roster from a snapshot and still applies later roster events" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server

  # A snapshot at sequence "5" covering the first 5 of the fixture's 7
  # member_joined events (member-1..member-5); server_seq 6 and 7 are
  # deliberately left out, so a correct pull must get them from replay, not
  # from the snapshot.
  local blob
  blob="$(node -e '
    const { pathToFileURL } = await import("node:url");
    const { sealRosterSnapshot } = await import(pathToFileURL(process.argv[1]).href);
    const members = Array.from({ length: 5 }, (_, i) => ({
      member_id: `018f3f7e-4444-7000-8000-${String(i + 1).padStart(12, "0")}`,
      name: `member-${i + 1}`,
    }));
    const blob = sealRosterSnapshot({
      teamId: process.argv[2], epoch: "0", sequence: "5", cipher: "none",
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "5", members },
    });
    process.stdout.write(blob);
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs" "$PULL_TEAM_ID")"
  run curl -sS -X POST "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $PULL_TEAM_ID" -H "Agmsg-Protocol-Version: 1" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg blob "$blob" '{sequence: "5", epoch: 0, blob: $blob}')"
  [ "$status" -eq 0 ]

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" seeded
  [ "$status" -eq 0 ]
  grep -qF "73 message(s), 7 roster record(s)" <<<"$output"

  local cfg
  cfg="$TEST_SKILL_DIR/teams/seeded/config.json"
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 7 ]
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  [ "$(storage_history seeded | jq -s 'length')" -eq 73 ]
}

@test "remote pull: a roster snapshot that cannot be read fails the pull, not silently, once retention has cut the history" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  # Past the mixed fixture's own roster events (server_seq 1-7): retention
  # has cut the history a replay would otherwise reconstruct the roster
  # from, so a snapshot that cannot be read must stop the pull rather than
  # fall back to that now-incomplete replay.
  MOCK_PULL_MIN_AVAILABLE_SEQ="8"
  restart_mock_server
  run curl -sS "$ENDPOINT/_test/fail-next?route=roster-snapshot"
  [ "$status" -eq 0 ]

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" unreadable
  [ "$status" -ne 0 ]
  grep -qF "snapshot could not be read" <<<"$output"
  grep -qF "remote.sh' pull --endpoint" <<<"$output"

  # Not just a string that mentions a command -- the exact line printed, run
  # as-is, must resolve (an absolute, shell-quoted path to remote.sh) rather
  # than fail with "command not found" before ever reaching the network.
  local retry_cmd
  retry_cmd="$(grep -o 'Rerun: .*$' <<<"$output" | sed -e 's/^Rerun: //')"
  [ -n "$retry_cmd" ]
  run bash -c "$retry_cmd"
  [ "$status" -ne 127 ]
}

@test "remote pull: a roster snapshot that cannot be read still succeeds, with one warning, when the full history is on the server" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  # MOCK_PULL_MIN_AVAILABLE_SEQ left unset ("0"): nothing has been
  # retention-cut, so the ordinary replay below reconstructs the whole
  # roster correctly on its own even without the snapshot.
  restart_mock_server
  run curl -sS "$ENDPOINT/_test/fail-next?route=roster-snapshot"
  [ "$status" -eq 0 ]

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" warned
  [ "$status" -eq 0 ]
  grep -qF "roster snapshot could not be read" <<<"$output"
  grep -qF "full roster history is still on the server" <<<"$output"
  grep -qF "73 message(s), 7 roster record(s)" <<<"$output"

  local cfg
  cfg="$TEST_SKILL_DIR/teams/warned/config.json"
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 7 ]
}

@test "remote pull: a stream that carried the roster keeps the ordinary advice (#743)" {
  # The positive control for the warning asserted in "clones a team". Without a
  # pull that DOES materialise a roster, a warning printed on every pull and one
  # printed on the right pulls look identical.
  #
  # Both knobs are needed and neither is incidental: MIXED supplies the roster
  # events, and the plain profile keeps this out of the locked branch, which
  # prints neither message. (Setting only MIXED lands in that branch -- which is
  # how this control was found to be measuring nothing.)
  MOCK_PULL_MIXED=1
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" named
  [ "$status" -eq 0 ]
  local cfg
  cfg="$TEST_SKILL_DIR/teams/named/config.json"
  # The premise of the control, asserted rather than assumed: this machine can
  # name members. If the fixture ever stops carrying them, this fails here
  # instead of silently turning the rest into a test of the empty case.
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 7 ]

  local cmd_name
  cmd_name="$(basename "$TEST_SKILL_DIR")"
  printf '%s\n' "$output" | grep -q -F -- "This team is now local and ready for normal use."
  printf '%s\n' "$output" | grep -q -F -- \
    "Open your agent and invoke its installed '$cmd_name' command, then join with a new agent name."
  refute grep -qF -- "No members are known here yet." <<<"$output"
  refute grep -qF -- "not yet usable for joining" <<<"$output"
}

@test "remote pull: a stream that carried the roster prints no next-step line when the caller has taken the guidance on" {
  # The positive control for the warning asserted in "clones a team". Without a
  # pull that DOES materialise a roster, a warning printed on every pull and one
  # printed on the right pulls look identical.
  #
  # Both knobs are needed and neither is incidental: MIXED supplies the roster
  # events, and the plain profile keeps this out of the locked branch, which
  # prints neither message. (Setting only MIXED lands in that branch -- which is
  # how this control was found to be measuring nothing.)
  MOCK_PULL_MIXED=1
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server

  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" named
  [ "$status" -eq 0 ]
  local cfg
  cfg="$TEST_SKILL_DIR/teams/named/config.json"
  # The premise of the control, asserted rather than assumed: this machine can
  # name members. If the fixture ever stops carrying them, this fails here
  # instead of silently turning the rest into a test of the empty case.
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 7 ]

  local cmd_name
  cmd_name="$(basename "$TEST_SKILL_DIR")"
  printf '%s\n' "$output" | grep -q -F -- "This team is now local and ready for normal use."
  refute grep -qF -- "Open your agent and invoke its installed" <<<"$output"
  refute grep -qF -- "No members are known here yet." <<<"$output"
  refute grep -qF -- "not yet usable for joining" <<<"$output"
}

@test "remote pull: an empty roster under caller-owned guidance keeps the facts and prints no re-run or join advice" {
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  AGMSG_OPERATOR_GUIDANCE=caller run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" emptycaller
  [ "$status" -eq 0 ]
  grep -qF 'No members are known here yet.' <<<"$output"
  grep -qF 'not yet usable for joining' <<<"$output"
  refute grep -qF 'Re-run:' <<<"$output"
  refute grep -qF 'and join once it lists the members you expect.' <<<"$output"
}

@test "remote pull: an encrypted team with NO messages is still recorded as encrypted" {
  # The case the old inference got wrong. It set the profile from the number of
  # age-v1 envelopes this pull carried, so a team that had sent nothing yet was
  # recorded 'none' — and `unlock` then refused a team that really was sealed.
  # Here the server declares age-v1 and the pull carries zero envelopes.
  MOCK_PULL_AGE=0
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]

  local cfg
  cfg="$TEST_SKILL_DIR/teams/encrypted/config.json"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.cipher_profile');")" = "age-v1" ]
}

@test "sync start: an age-v1 team that 1.9.3 stopped for its internet http address syncs again, with no set-endpoint (#1019)" {
  skip_if_no_age
  # The state 1.9.3 left behind: an age-v1 team connected (as 1.9.2 allowed)
  # to an internet http:// address, its engine down, and the refusal as the
  # last fatal in its log. Starting it again is enough.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "http://0.0.0.0:$MOCK_PORT" --e2ee testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam
  printf '%s\n' '{"at":"2026-11-30T08:00:00.000Z","event":"fatal","message":"connected team endpoint is refused: it must be https://, or http:// to a private IP address. Move the team with `remote.sh set-endpoint --endpoint <url> <team>`."}' \
    >> "$TEST_SKILL_DIR/run/remote-sync.testteam.log"
  run bash "$SCRIPTS/remote.sh" status testteam
  grep -qF 'last fatal: connected team endpoint is refused' <<<"$output"

  run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" status testteam
  grep -qF 'engine running' <<<"$output"
  refute grep -qF 'last fatal' <<<"$output"
  [ "$(_binding_field testteam endpoint)" = "http://0.0.0.0:$MOCK_PORT" ]
}

@test "remote pull: without --e2ee an address outside the allowlist is refused before any request, and the refusal names --e2ee" {
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "http://0.0.0.0:$MOCK_PORT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -ne 0 ]
  grep -qF 'must be https://' <<<"$output"
  grep -qF -- '--e2ee' <<<"$output"
  # Refused by the address, before the team snapshot: pull's own progress
  # lines (the first is printed before the first request) never start.
  refute grep -qF 'pulling encrypted' <<<"$output"
}

@test "remote pull --e2ee: an encrypted team is pulled from an address outside the plaintext allowlist" {
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --e2ee --endpoint "http://0.0.0.0:$MOCK_PORT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]
  refute grep -qF 'must be https://' <<<"$output"
  local cfg="$TEST_SKILL_DIR/teams/encrypted/config.json"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.cipher_profile');")" = "age-v1" ]
  [ "$(_binding_field encrypted endpoint)" = "http://0.0.0.0:$MOCK_PORT" ]
}

@test "remote pull --e2ee: a team the server declares plaintext is refused after the snapshot, before any message is fetched" {
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --e2ee --endpoint "http://0.0.0.0:$MOCK_PORT" --team-id "$PULL_TEAM_ID" plainteam
  [ "$status" -ne 0 ]
  grep -qF "pull --e2ee: the server declares team 'plainteam' as not encrypted" <<<"$output"
  # The snapshot was asked for (its progress line printed) and nothing after it.
  grep -qF 'pulling plainteam' <<<"$output"
  refute grep -qF 'fetching messages' <<<"$output"
}

@test "remote pull: a declared-sealed EMPTY team without the key does not start its engine" {
  # The hole the envelope count left. Zero sealed envelopes arrive, so a
  # count-based gate never asks about the key at all and starts the engine --
  # on a machine that cannot read a word of what this team is about to
  # receive. Whether a key is needed is the server's DECLARATION, not the
  # traffic so far.
  MOCK_PULL_AGE=0
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]
  [[ "$output" != *"Sync engine running"* ]]
  [[ "$output" == *"does not hold the key"* ]]
  [[ "$output" == *"local but locked"* ]]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.encrypted.pid" ]
}

@test "remote pull: a declared-sealed EMPTY team WITH the key starts its engine" {
  skip_if_no_age
  # The other side of the same gate: same declaration, same zero envelopes,
  # and the key present. Without this case a version that simply never starts
  # the engine for a sealed team would pass the test above.
  MOCK_PULL_AGE=0
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server

  # The state a caller leaves behind when it delivers key material first: the
  # team exists locally and empty, its config names an epoch, and the identity
  # for that epoch is on disk. Created through join.sh so the team has a real
  # (empty) store -- pull's "already has history" guard reads one, and a
  # hand-written config with no store makes it abort with nothing to show.
  bash "$SCRIPTS/join.sh" encrypted alice claude-code /tmp/project-keyed >/dev/null
  local key_id="epoch-preinstalled" identity recipient cfg updated
  identity="$TEST_SKILL_DIR/run/remote-credentials/encrypted/keys/$key_id.key"
  mkdir -p "$(dirname "$identity")"
  age-keygen -o "$identity" 2>/dev/null
  chmod 600 "$identity"
  recipient="$(age-keygen -y "$identity")"
  cfg="$TEST_SKILL_DIR/teams/encrypted/config.json"
  # The team_id has to be the server's: pull keeps an existing config but
  # refuses one whose id names a different team. A caller pre-seeding this has
  # already resolved the same id, so matching it is what really happens.
  updated="$(sqlite_mem "SELECT json_set(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.team_id', '$PULL_TEAM_ID', '\$.remote_key.current', json_object('key_id', '$key_id', 'recipient', '$recipient'));")"
  printf '%s' "$updated" > "$cfg"

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]
  [[ "$output" == *"Sync engine start requested"* ]]
  [[ "$output" == *"holds the key for its current epoch"* ]]
  [[ "$output" != *"does not hold the key"* ]]
  [[ "$output" != *"local but locked"* ]]
}

@test "remote pull: an unreadable local history stops the pull, loudly" {
  # An unknown history is not an empty one. Rounding it down is how the
  # non-fast-forward guard stops guarding -- the single case it exists to
  # refuse would sail through it. And the old code did worse than round: the
  # failed count aborted the script under set -e with its reason discarded, so
  # the operator saw exit 1 and a blank screen.
  MOCK_TEAM_CIPHER_PROFILE=none
  restart_mock_server
  bash "$SCRIPTS/join.sh" broken alice claude-code /tmp/project-broken >/dev/null

  # A store that exists and cannot be read as one.
  local db
  db="$(cd "$TEST_SKILL_DIR" && bash -c '. scripts/lib/storage.sh; agmsg_db_path broken')"
  mkdir -p "$(dirname "$db")"
  printf 'not a database' > "$db"

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" broken
  [ "$status" -ne 0 ]
  # It says something at all -- the defect was silence.
  [ -n "$output" ]
  [[ "$output" == *"cannot read the local history of team 'broken'"* ]]
  # Names the backend, not a path: the guard asks the driver now, and the
  # driver owns where its store lives. A path would be this file guessing.
  [[ "$output" == *"store"* ]]
  [[ "$output" == *"rather than treat an unreadable history as an empty one"* ]]
}

@test "remote pull: no declaration is recorded as unknown, and unlock names the fix" {
  # A team connected before the declaration was carried. The server answers
  # null. Writing 'none' here is what made the binding unfixable, so it is
  # written as unknown instead, and the refusal says who can settle it.
  MOCK_TEAM_CIPHER_PROFILE=""
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" undeclared
  [ "$status" -eq 0 ]

  local cfg
  cfg="$TEST_SKILL_DIR/teams/undeclared/config.json"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.cipher_profile');")" = "unknown" ]

  # Well-formed on purpose: an incomplete invocation would be refused by an
  # argument check ahead of this one, and the test would pass without ever
  # reaching the refusal it names.
  run bash "$SCRIPTS/remote.sh" unlock --bundle /dev/null \
    --confirm-digest 0000000000000000000000000000000000000000000000000000000000000000 undeclared
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not known to the server"* ]]
  # Stopping is right; stopping without a next move is not — and the move named
  # has to be one that works. A repeat connect deliberately writes nothing for a
  # team that already exists, so naming it would be advice that cannot succeed.
  # What settles the declaration is the owning machine sending a message.
  [[ "$output" == *"send.sh"* ]]
  [[ "$output" != *"remote.sh connect"* ]]
  [[ "$output" != *"not an encrypted pulled team awaiting unlock"* ]]
}

@test "remote pull: an observed age envelope prevents plaintext push" {
  MOCK_PULL_AGE=1
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]
  [[ "$output" == *"This team is encrypted"* ]]
  # The remedy, in a form that can be typed: an absolute path (remote.sh is
  # not on PATH) and both flags unlock actually requires.
  [[ "$output" == *"$SCRIPTS/remote.sh"*"unlock"*"--bundle"*"--confirm-digest"* ]]
  [[ "$output" != *"Run remote.sh unlock"* ]]

  local cfg before after
  cfg="$TEST_SKILL_DIR/teams/encrypted/config.json"
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.remote_binding.cipher_profile');")" = "age-v1" ]
  [ ! -f "$TEST_SKILL_DIR/run/remote-sync.encrypted.pid" ]

  before="$(curl -sS "$ENDPOINT/v1/teams/$PULL_TEAM_ID" | jq -r '.current_seq')"
  bash "$SCRIPTS/send.sh" encrypted member-1 member-1 "stays local" >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" once --team encrypted
  [ "$status" -ne 0 ]
  [[ "$output" == *"selected age-v1"* ]]
  after="$(curl -sS "$ENDPOINT/v1/teams/$PULL_TEAM_ID" | jq -r '.current_seq')"
  [ "$after" = "$before" ]
}

@test "pull decision: the engine follows the key, not the ciphertext" {
  skip_if_no_age
  # The predicate on its own. The pull fixture cannot produce a team that is
  # both freshly pulled AND already keyed -- that state is created by a caller
  # delivering key material before the pull, which is exactly the case the old
  # test (ciphertext arrived -> halt) got wrong. So this drives the real
  # function against the three states that decide it.
  local probe="$BATS_TEST_TMPDIR/probe.sh"
  {
    echo 'set -euo pipefail'
    echo 'SCRIPT_DIR="$1"; CONNECTION_ROOT="$2"; cfg="$3"'
    echo '. "$SCRIPT_DIR/lib/storage.sh"'
    echo '. "$SCRIPT_DIR/lib/node.sh"'
    echo '. "$SCRIPT_DIR/lib/age.sh"'
    sed -n '/^_remote_sql() {/p' "$SCRIPTS/remote.sh"
    sed -n '/^_remote_read_config_field() {/,/^}/p' "$SCRIPTS/remote.sh"
    sed -n '/^_remote_holds_current_key() {/,/^}/p' "$SCRIPTS/remote.sh"
    echo '_remote_holds_current_key keyed "$cfg"'
  } > "$probe"

  local cfg="$TEST_SKILL_DIR/teams/keyed/config.json"
  local key_id="epoch-here" identity recipient
  identity="$TEST_SKILL_DIR/run/remote-credentials/keyed/keys/$key_id.key"
  mkdir -p "$(dirname "$cfg")" "$(dirname "$identity")"
  age-keygen -o "$identity" 2>/dev/null
  recipient="$(age-keygen -y "$identity")"

  # Present and matching the recorded epoch: this machine can read.
  jq -nc --arg k "$key_id" --arg r "$recipient" \
    '{name:"keyed", remote_key:{current:{key_id:$k, recipient:$r}}}' > "$cfg"
  run bash "$probe" "$SCRIPTS" "$TEST_SKILL_DIR" "$cfg"
  [ "$status" -eq 0 ]

  # The file is still there, but it is not the key this epoch is sealed to.
  # Presence alone must not answer yes -- that is the difference between
  # "a key is here" and "the key is here".
  jq -nc --arg k "$key_id" \
    '{name:"keyed", remote_key:{current:{key_id:$k, recipient:"age1qqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq"}}}' > "$cfg"
  run bash "$probe" "$SCRIPTS" "$TEST_SKILL_DIR" "$cfg"
  [ "$status" -ne 0 ]

  # And with no identity file at all.
  rm -f "$identity"
  jq -nc --arg k "$key_id" --arg r "$recipient" \
    '{name:"keyed", remote_key:{current:{key_id:$k, recipient:$r}}}' > "$cfg"
  run bash "$probe" "$SCRIPTS" "$TEST_SKILL_DIR" "$cfg"
  [ "$status" -ne 0 ]
}

# unlock, with a start refusal injected (#730). Review ruled this had to be
# pinned rather than described: unlock is the only caller that discards the
# helper's status with `|| true` and converts it, through
# REMOTE_SYNC_ENGINE_PID and the readiness loop, into its own failure. A
# regression that drops the `|| true` or unhooks the readiness handler passes
# every sync-start, pull and connect test in the tree.
#
# The injection is a DIRECTORY at the pidfile path, not a read-only file.
# unlock runs `_remote_sync_engine_stop` first, which ends in
# `rm -f "$pidfile"` -- that succeeds on a read-only file in a writable
# directory and clears the injection before the start it was meant to reach.
# A directory survives: `[ -f ]` is false so stop returns 0 without touching
# it, `rm -f` cannot remove it, and `: > "$pidfile"` fails. Measured.
#
# The fixture is this test's own rather than one lifted out of the two unlock
# tests above. They look alike and are not the same: different bundle and
# envelope paths, a different snapshot export, different ciphertext. Turning
# them into one parameterised helper is a change to two passing tests in a file
# that already flakes under load, and it is not what this PR is about.
@test "remote unlock: a start refusal fails the unlock, and says why (#730)" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg snapshot bundle key_id recipient identity team_id envelope digest
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  envelope="$TEST_SKILL_DIR/handed-envelope.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  identity="$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$key_id.key"
  jq -nc \
    --arg key_id "$key_id" \
    --arg recipient "$recipient" \
    --arg team_id "$team_id" \
    '{
      type:"sync_seal", envelope_v:1, cipher:"age-v1",
      key_id:$key_id, recipients:[$recipient], max_blob_bytes:1048576,
      wire_id:"20000000-0000-4000-8000-000000000001",
      team_id:$team_id, protocol_version:1,
      projection:{
        body:"handed ciphertext", created_at:"2026-01-02T00:00:00.000000Z",
        from_agent:"member-1", to_agent:"member-1"
      }
    }' | node "$SCRIPTS/internal/sync-cipher-cli.mjs" seal > "$envelope"
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_AGE=1
  MOCK_PULL_AGE_ENVELOPE_FILE="$envelope"
  MOCK_PULL_TEAM_ID="$team_id"
  restart_mock_server

  # Machine B gets an independent install root. Reusing Machine A's root would
  # reuse its retained checkpoint and would not test a first trust import.
  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" encrypted
  [ "$status" -eq 0 ]

  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"
  mkdir -p "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid"

  run bash "$peer_scripts/remote.sh" unlock encrypted \
    --bundle "$bundle" --confirm-digest "$digest"
  rmdir "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid" 2>/dev/null || true

  # unlock's purpose IS to start syncing the team, so unlike pull and connect it
  # fails rather than reporting.
  [ "$status" -ne 0 ]
  # The cause, from the refusal ...
  grep -qF "could not start the sync engine" <<<"$output"
  # ... and the outcome, from unlock's own handler. Both, not one: they are
  # different facts and collapsing them is what this change is about.
  grep -qF "did not become ready" <<<"$output"
  refute grep -qF "ready for normal use" <<<"$output"
}

@test "remote unlock: confirms handed authority, reprocesses, and resumes age-v1 sync" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg snapshot bundle key_id recipient identity team_id envelope digest
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  envelope="$TEST_SKILL_DIR/handed-envelope.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  identity="$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$key_id.key"
  jq -nc \
    --arg key_id "$key_id" \
    --arg recipient "$recipient" \
    --arg team_id "$team_id" \
    '{
      type:"sync_seal", envelope_v:1, cipher:"age-v1",
      key_id:$key_id, recipients:[$recipient], max_blob_bytes:1048576,
      wire_id:"20000000-0000-4000-8000-000000000001",
      team_id:$team_id, protocol_version:1,
      projection:{
        body:"handed ciphertext", created_at:"2026-01-02T00:00:00.000000Z",
        from_agent:"member-1", to_agent:"member-1"
      }
    }' | node "$SCRIPTS/internal/sync-cipher-cli.mjs" seal > "$envelope"
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_AGE=1
  MOCK_PULL_AGE_ENVELOPE_FILE="$envelope"
  MOCK_PULL_TEAM_ID="$team_id"
  restart_mock_server

  # Machine B gets an independent install root. Reusing Machine A's root would
  # reuse its retained checkpoint and would not test a first trust import.
  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" encrypted
  [ "$status" -eq 0 ]
  [[ "$output" == *"local but locked"* ]]
  # The remedy has to be typable. `remote.sh` is not on PATH, and --bundle
  # without --confirm-digest is refused by unlock itself, so a line naming
  # either alone sends the operator into a wall.
  [[ "$output" == *"$peer_scripts/remote.sh"* ]]
  [[ "$output" == *"unlock"*"--bundle"*"--confirm-digest"* ]]
  [[ "$output" != *"Run remote.sh unlock"* ]]
  # And NOT the plaintext branch's guidance -- the same output must not also
  # say the team is ready.
  [[ "$output" != *"ready for normal use"* ]]

  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"
  run bash "$peer_scripts/remote.sh" unlock encrypted \
    --snapshot "$snapshot" --identity "$identity" \
    --confirm-digest "0000000000000000000000000000000000000000000000000000000000000000"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match"* ]]
  [ "$(sqlite_mem "SELECT json_type(json_extract(CAST(readfile('$(rf "$PEER_SKILL_DIR/teams/encrypted/config.json")') AS TEXT), '\$.remote_key'));")" = "" ]

  local wrong_identity="$TEST_SKILL_DIR/wrong-identity.key"
  age-keygen -o "$wrong_identity" >/dev/null 2>&1
  run bash "$peer_scripts/remote.sh" unlock encrypted \
    --snapshot "$snapshot" --identity "$wrong_identity" --confirm-digest "$digest"
  [ "$status" -ne 0 ]
  [[ "$output" == *"does not match the authority-confirmed snapshot"* ]]
  [ "$(sqlite_mem "SELECT json_type(json_extract(CAST(readfile('$(rf "$PEER_SKILL_DIR/teams/encrypted/config.json")') AS TEXT), '\$.remote_key'));")" = "" ]
  [ ! -e "$PEER_SKILL_DIR/run/remote-credentials/encrypted" ]
  [ ! -e "$PEER_SKILL_DIR/db/remote-sync/encrypted.json" ]
  [ ! -d "$PEER_SKILL_DIR/run/remote-trust" ]

  run bash "$peer_scripts/remote.sh" unlock encrypted \
    --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -eq 0 ]
  [[ "$output" == *"imported 1 envelope(s) ("*"); engine running (pid "* ]]
  local pidfile first_pid second_pid
  pidfile="$PEER_SKILL_DIR/run/remote-sync.encrypted.pid"
  wait_for_file "$pidfile"
  first_pid="$(cat "$pidfile")"
  [ -d "$PEER_SKILL_DIR/run/remote-trust" ]
  run bash "$peer_scripts/remote.sh" unlock encrypted \
    --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -eq 0 ]
  [[ "$output" == *"imported 0 envelope(s) ("*"); engine running (pid "* ]]
  second_pid="$(cat "$pidfile")"
  [ "$second_pid" != "$first_pid" ]
  refute kill -0 "$first_pid" 2>/dev/null
  kill -0 "$second_pid" 2>/dev/null

  run bash "$peer_scripts/history.sh" encrypted member-1
  [ "$status" -eq 0 ]
  [[ "$output" == *"handed ciphertext"* ]]

  local before after pushed_cipher
  kill "$second_pid" 2>/dev/null || true
  wait_for_pid_exit "$second_pid"
  rm -f "$pidfile"
  before="$(curl -sS "$ENDPOINT/v1/teams/$team_id" | jq -r '.current_seq')"
  bash "$peer_scripts/send.sh" encrypted member-1 member-1 "encrypted outbound" >/dev/null
  bash "$peer_scripts/remote-sync.sh" once --team encrypted >/dev/null 2>&1 || true
  after="$(curl -sS "$ENDPOINT/v1/teams/$team_id" | jq -r '.current_seq')"
  [ "$after" -gt "$before" ]
  pushed_cipher="$(curl -sS "$ENDPOINT/_test/pushed" |
    jq -r '.messages[-1].envelope.cipher')"
  [ "$pushed_cipher" = "age-v1" ]
}

@test "key file: unlock saves the team key and reads it back before it reports success" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg snapshot bundle key_id recipient identity team_id envelope digest
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  envelope="$TEST_SKILL_DIR/handed-envelope.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  identity="$TEST_SKILL_DIR/run/remote-credentials/testteam/keys/$key_id.key"
  jq -nc \
    --arg key_id "$key_id" \
    --arg recipient "$recipient" \
    --arg team_id "$team_id" \
    '{
      type:"sync_seal", envelope_v:1, cipher:"age-v1",
      key_id:$key_id, recipients:[$recipient], max_blob_bytes:1048576,
      wire_id:"20000000-0000-4000-8000-000000000001",
      team_id:$team_id, protocol_version:1,
      projection:{
        body:"handed ciphertext", created_at:"2026-01-02T00:00:00.000000Z",
        from_agent:"member-1", to_agent:"member-1"
      }
    }' | node "$SCRIPTS/internal/sync-cipher-cli.mjs" seal > "$envelope"
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_AGE=1
  MOCK_PULL_AGE_ENVELOPE_FILE="$envelope"
  MOCK_PULL_TEAM_ID="$team_id"
  restart_mock_server

  # Machine B gets an independent install root. Reusing Machine A's root would
  # reuse its retained checkpoint and would not test a first trust import.
  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" encrypted
  [ "$status" -eq 0 ]

  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"
  export AGMSG_KEY_FILE="$PEER_SKILL_DIR/keys/agmsg-keys.json"
  run node "$peer_scripts/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE"
  [ "$status" -eq 0 ]

  # A file that cannot take the write: no success line, no key record, one sentence.
  chmod 400 "$AGMSG_KEY_FILE"; chmod 500 "$PEER_SKILL_DIR/keys"
  run bash "$peer_scripts/remote.sh" unlock encrypted --bundle "$bundle" --confirm-digest "$digest"
  chmod 700 "$PEER_SKILL_DIR/keys"; chmod 600 "$AGMSG_KEY_FILE"
  [ "$status" -ne 0 ]
  [ "${output#*was not saved in the key file}" != "$output" ]
  [ "${output#*fresh handoff}" != "$output" ]
  [ "${output#*recovery key}" != "$output" ]
  [ "${output#*imported}" = "$output" ]
  [ "${output#*AGE-SECRET-KEY-}" = "$output" ]
  [ "$(sqlite_mem "SELECT json_type(json_extract(CAST(readfile('$(rf "$PEER_SKILL_DIR/teams/encrypted/config.json")') AS TEXT), '\$.remote_key'));")" = "" ]

  # A team the file records as a service key stays one when a holder's handoff is unlocked.
  node --input-type=module -e 'const { readKeyFile, putTeamKey } = await import(process.argv[1]); const f=process.argv[2]; putTeamKey(f, readKeyFile(f).revision, process.argv[3], "service-key", "seed", "AGE-SECRET-KEY-SEED")' "$peer_scripts/internal/key-file.mjs" "$AGMSG_KEY_FILE" "$team_id"
  run bash "$peer_scripts/remote.sh" unlock encrypted --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -eq 0 ]
  [ "${output#*imported 1 envelope(s)}" != "$output" ]
  [ "${output#*AGE-SECRET-KEY-}" = "$output" ]
  run node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));const t=d.teams[process.argv[2]];process.stdout.write(t&&t.kind==="service-key"&&t.keys[process.argv[3]].startsWith("AGE-SECRET-KEY-")?"saved":"missing")' "$AGMSG_KEY_FILE" "$team_id" "$key_id"
  [ "$output" = "saved" ]
  if [ -f "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid" ]; then
    kill "$(cat "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid")" 2>/dev/null || true
  fi
}

@test "remote unlock on a --sync fetch own-key team: a catch-up failure says the real reason and heals on the next fetch" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg bundle key_id recipient team_id snapshot digest blob
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"

  blob="$(node -e '
    const { pathToFileURL } = await import("node:url");
    const { sealRosterSnapshot } = await import(pathToFileURL(process.argv[1]).href);
    process.stdout.write(sealRosterSnapshot({
      teamId: process.argv[2], epoch: "0", sequence: "0", cipher: "age-v1",
      keyId: process.argv[3], recipients: [process.argv[4]],
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "0",
        members: [{ member_id: "018f3f7e-4444-7000-8000-000000000001", name: "member-1" }] },
    }));
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs" "$team_id" "$key_id" "$recipient")"

  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_TEAM_ID="$team_id"
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  run curl -sS -X POST "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $team_id" -H "Agmsg-Protocol-Version: 1" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg blob "$blob" '{sequence: "0", epoch: 0, blob: $blob}')"
  [ "$status" -eq 0 ]

  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" --sync fetch testteam
  [ "$status" -eq 0 ]
  grep -qF "key is not installed yet" <<<"$output"

  # Arm one, and only one, failure of the roster-snapshot read this own-key
  # team's unlock depends on -- the retry below must not need a second one.
  run curl -sS "$ENDPOINT/_test/roster-snapshot-fail-next?count=1"
  [ "$status" -eq 0 ]

  run bash "$peer_scripts/remote.sh" unlock testteam --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -ne 0 ]
  # The real reason, not a blanket connectivity guess: the server WAS reached,
  # and said so (a 503 from the armed failure), which is not "the server is
  # unreachable" and must not be reported as that.
  refute grep -qF "once the server is reachable" <<<"$output"
  grep -qF "retries it by itself" <<<"$output"
  # The key import, the one part of unlock that already succeeded, is not
  # undone by the later catch-up failure.
  [ "$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$PEER_SKILL_DIR/teams/testteam/config.json")') AS TEXT), '\$.remote_key.current.key_id');")" = "$key_id" ]
  [ -e "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed" ]

  # The next fetch -- not a second manual unlock -- retries it, and this time
  # nothing is armed to fail.
  run bash "$peer_scripts/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed" ]
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$PEER_SKILL_DIR/teams/testteam/config.json")'), '\$.agents'));")" -eq 1 ]
}

@test "remote unlock on a --sync fetch own-key team: a catch-up failure says so plainly when the owed marker itself cannot be recorded" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg bundle key_id recipient team_id snapshot digest blob
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"

  blob="$(node -e '
    const { pathToFileURL } = await import("node:url");
    const { sealRosterSnapshot } = await import(pathToFileURL(process.argv[1]).href);
    process.stdout.write(sealRosterSnapshot({
      teamId: process.argv[2], epoch: "0", sequence: "0", cipher: "age-v1",
      keyId: process.argv[3], recipients: [process.argv[4]],
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "0",
        members: [{ member_id: "018f3f7e-4444-7000-8000-000000000001", name: "member-1" }] },
    }));
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs" "$team_id" "$key_id" "$recipient")"

  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_TEAM_ID="$team_id"
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  run curl -sS -X POST "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $team_id" -H "Agmsg-Protocol-Version: 1" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg blob "$blob" '{sequence: "0", epoch: 0, blob: $blob}')"
  [ "$status" -eq 0 ]

  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" --sync fetch testteam
  [ "$status" -eq 0 ]

  run curl -sS "$ENDPOINT/_test/roster-snapshot-fail-next?count=1"
  [ "$status" -eq 0 ]

  # The marker's own path, pre-created as a directory: ": > file" cannot write
  # into it, so the marker write genuinely fails -- without touching
  # permissions on run/ as a whole, which unlock also uses for other things.
  mkdir -p "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed"

  run bash "$peer_scripts/remote.sh" unlock testteam --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -ne 0 ]
  grep -qF "bringing in the roster and this member's read position failed" <<<"$output"
  # The false promise this test exists to catch: claiming automatic retry
  # when the thing that makes it automatic was never actually written.
  refute grep -qF "retries it by itself" <<<"$output"
  grep -qF "cannot be retried automatically without a place to record" <<<"$output"
  grep -qF "unlock-catch-up --team" <<<"$output"

  rmdir "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed"
}

@test "remote fetch on a --sync fetch own-key team: a still-owed catch-up does not stop the round trip itself" {
  skip_if_no_age

  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg bundle key_id recipient team_id snapshot digest blob
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  snapshot="$TEST_SKILL_DIR/handed-snapshot.json"
  bundle="$TEST_SKILL_DIR/handed-bundle.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"

  blob="$(node -e '
    const { pathToFileURL } = await import("node:url");
    const { sealRosterSnapshot } = await import(pathToFileURL(process.argv[1]).href);
    process.stdout.write(sealRosterSnapshot({
      teamId: process.argv[2], epoch: "0", sequence: "0", cipher: "age-v1",
      keyId: process.argv[3], recipients: [process.argv[4]],
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: "0",
        members: [{ member_id: "018f3f7e-4444-7000-8000-000000000001", name: "member-1" }] },
    }));
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs" "$team_id" "$key_id" "$recipient")"

  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_TEAM_ID="$team_id"
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  run curl -sS -X POST "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $team_id" -H "Agmsg-Protocol-Version: 1" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg blob "$blob" '{sequence: "0", epoch: 0, blob: $blob}')"
  [ "$status" -eq 0 ]

  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" --sync fetch testteam
  [ "$status" -eq 0 ]

  run curl -sS "$ENDPOINT/_test/roster-snapshot-fail-next?count=1"
  [ "$status" -eq 0 ]
  run bash "$peer_scripts/remote.sh" unlock testteam --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -ne 0 ]
  [ -e "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed" ]

  # Arm a SECOND failure, so the automatic retry cmd_fetch makes on this call
  # fails too -- the catch-up is still owed going into, and coming out of,
  # this fetch.
  run curl -sS "$ENDPOINT/_test/roster-snapshot-fail-next?count=1"
  [ "$status" -eq 0 ]

  run bash "$peer_scripts/remote.sh" fetch testteam
  # Neither "the round trip is fine" (0) nor "the whole fetch failed" (1): a
  # still-owed catch-up after a still-failing retry is its own distinct exit
  # (13), precisely so a caller can tell "the round trip ran" from "it did
  # not" -- collapsing this to exit 1 is the bug this test pins.
  [ "$status" -eq 13 ]
  [ -e "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed" ]
  # The round trip genuinely ran: its real counts are said, the same as any
  # other clean fetch -- a failed round trip never prints them, so this is
  # the proof that "once" was not skipped. Only the single word "failed"
  # must not describe it: that word is reserved for the round trip itself
  # failing, a different fact from a gap still being owed.
  grep -qE "Fetched team 'testteam': sent [0-9]+, received [0-9]+ message\(s\)" <<<"$output"
  refute grep -qF "failed" <<<"$output"

  # Nothing armed this time: the SAME team's next fetch, not a special
  # command, is what finally closes the gap -- proving the round trip above
  # did not wedge the team into needing anything but an ordinary fetch.
  run bash "$peer_scripts/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$PEER_SKILL_DIR/run/remote-sync.testteam.catch-up-owed" ]
}

@test "remote fetch: a still-owed catch-up overrides the ordinary 'something queued' outcome too, not just a clean round" {
  # Review finding: the owed check used to run only after blocked/unsent had
  # already decided the exit code, so an owed catch-up alongside a queued
  # send fell through to the ordinary exit 3 with no mention of the gap --
  # and exit 3, unlike this fix's exit 13, is read by inbox.sh and
  # entry-lookup.sh as "the check still counts". No age/e2ee needed: this is
  # about cmd_fetch's own exit-code priority, so a plain pulled team with a
  # hand-set marker and a stand-in remote-sync.sh exercise it directly.
  MOCK_PULL_MIXED=1
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch ownedtest
  [ "$status" -eq 0 ]

  mkdir -p "$TEST_SKILL_DIR/run"
  : > "$TEST_SKILL_DIR/run/remote-sync.ownedtest.catch-up-owed"

  cat > "$SCRIPTS/remote-sync.sh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  unlock-catch-up) echo "agmsg: still broken" >&2; exit 1 ;;
  once) echo '{"event":"fetch.summary","sent":0,"queued":2,"pulled":0,"more_waiting":false}'; exit 0 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$SCRIPTS/remote-sync.sh"

  run bash "$SCRIPTS/remote.sh" fetch ownedtest --no-keys
  # Owed, not "just queued": the whole-round reading this test pins.
  [ "$status" -eq 13 ]
  grep -qF "2 still queued for the next round trip -- the roster/read-position gap from before unlock is still owed" <<<"$output"
  refute grep -qF "failed" <<<"$output"
}

@test "remote unlock --authenticated-bundle-stdin: takes exact bytes, refuses everything else" {
  skip_if_no_age

  # Same handed-authority setup as the --bundle test above, kept separate rather
  # than factored out: a shared fixture would let a change made for one mode
  # quietly redefine what the other one is asserting.
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg bundle key_id recipient team_id envelope
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  bundle="$TEST_SKILL_DIR/auth-bundle.json"
  envelope="$TEST_SKILL_DIR/auth-envelope.json"
  # Export the snapshot first: the handoff bundle carries the *confirmed* chain,
  # and the epoch is only confirmed once a snapshot has been exported. Skipping
  # this hands over a bundle that cannot open what the envelope was sealed to.
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$TEST_SKILL_DIR/auth-snapshot.json" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  # wire_id must be exactly this: tests/helpers/mock_remote_server.py:83 serves a
  # row with that id, and an envelope carrying any other one is pulled but never
  # matched — which surfaces as "envelopes remain blocked after reprocessing",
  # i.e. as an unlock failure rather than as a fixture mismatch.
  jq -nc \
    --arg key_id "$key_id" \
    --arg recipient "$recipient" \
    --arg team_id "$team_id" \
    '{
      type:"sync_seal", envelope_v:1, cipher:"age-v1",
      key_id:$key_id, recipients:[$recipient], max_blob_bytes:1048576,
      wire_id:"20000000-0000-4000-8000-000000000001",
      team_id:$team_id, protocol_version:1,
      projection:{
        body:"authenticated ciphertext", created_at:"2026-01-02T00:00:00.000000Z",
        from_agent:"member-1", to_agent:"member-1"
      }
    }' | node "$SCRIPTS/internal/sync-cipher-cli.mjs" seal > "$envelope"
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_AGE=1
  MOCK_PULL_AGE_ENVELOPE_FILE="$envelope"
  MOCK_PULL_TEAM_ID="$team_id"
  restart_mock_server

  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  chmod +x "$PEER_SKILL_DIR/scripts/"*.js 2>/dev/null || true
  chmod +x "$PEER_SKILL_DIR/scripts/drivers/types/codex/"*.sh 2>/dev/null || true
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" encrypted
  [ "$status" -eq 0 ]

  # Combining the new mode with any other input mode is an error, not a
  # precedence rule: two authorities disagreeing about which bytes were
  # authenticated must not resolve silently in either direction.
  local digest; digest="$(shasum -a 256 "$bundle" | awk '{print $1}')"
  run bash -c "bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin --confirm-digest '$digest' < '$bundle'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot be combined"* ]]
  run bash -c "bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin --bundle '$bundle' < '$bundle'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot be combined"* ]]

  # Empty stdin must fail closed rather than fall through to some other mode.
  run bash -c "bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin < /dev/null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"no bundle bytes on stdin"* ]]

  # Truncated and trailing-garbage input must fail too: "we did not authenticate
  # this" has to lose, and a partial read that merely looked like a bundle is
  # exactly what a fail-open would accept.
  head -c 64 "$bundle" > "$TEST_SKILL_DIR/partial.json"
  run bash -c "bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin < '$TEST_SKILL_DIR/partial.json'"
  [ "$status" -ne 0 ]
  cat "$bundle" > "$TEST_SKILL_DIR/trailing.json"
  printf 'garbage\n' >> "$TEST_SKILL_DIR/trailing.json"
  run bash -c "bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin < '$TEST_SKILL_DIR/trailing.json'"
  [ "$status" -ne 0 ]

  # None of the failures above may have imported trust or key material.
  [ "$(sqlite_mem "SELECT json_type(json_extract(CAST(readfile('$(rf "$PEER_SKILL_DIR/teams/encrypted/config.json")') AS TEXT), '\$.remote_key'));")" = "" ]
  [ ! -e "$PEER_SKILL_DIR/run/remote-credentials/encrypted" ]

  # The success path, fed through a PIPE rather than a redirect. A pipe has no
  # pathname, so this also proves the bytes are taken from the stream and not
  # re-opened by name — which is the entire reason this mode is stdin-only.
  run bash -c "cat '$bundle' | bash '$peer_scripts/remote.sh' unlock encrypted --authenticated-bundle-stdin"
  [ "$status" -eq 0 ]
  [[ "$output" == *"imported 1 envelope(s) ("*"); engine running (pid "* ]]
  # It must NOT have asked for, or accepted, a digest along the way.
  [[ "$output" != *"separate live channel"* ]]
  wait_for_file "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid"
  [ -d "$PEER_SKILL_DIR/run/remote-trust" ]

  run bash "$peer_scripts/history.sh" encrypted member-1
  [ "$status" -eq 0 ]
  [[ "$output" == *"authenticated ciphertext"* ]]

  # The decrypted bundle must not survive as a plaintext file: taking it on stdin
  # is pointless if we then leave a copy behind.
  run bash -c "ls -d \${TMPDIR:-/tmp}/agmsg-handoff.* 2>/dev/null | wc -l"
  [ "$(echo "$output" | tr -d '[:space:]')" = "0" ]

  local pid; pid="$(cat "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid")"
  kill "$pid" 2>/dev/null || true
  wait_for_pid_exit "$pid"
}

@test "remote unlock --authenticated-bundle-stdin: the captured bundle is 0600 whatever the umask" {
  # The capture holds a team's key history in the clear until the trap fires, so
  # its mode must not depend on how the caller's shell happened to be configured.
  # Observed at the real boundary: remote.sh hands the path to remote-sync.sh, so
  # a stand-in there reports the mode of the actual file remote.sh created. A
  # structural "is there a chmod" grep would pass on code that chmods the wrong
  # path, or too late.
  local peer; peer="$(mktemp -d)"
  mkdir -p "$peer"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$peer/scripts/"
  chmod +x "$peer/scripts/"*.sh
  bash "$peer/scripts/internal/init-db.sh"

  # A team the unlock will accept as an encrypted pulled team, so it reaches the
  # capture. Nothing beyond the capture needs to succeed.
  bash "$peer/scripts/join.sh" locked alice claude-code "$peer" >/dev/null 2>&1
  local cfg="$peer/teams/locked/config.json"
  python3 - "$cfg" <<'PY'
import json, sys
p = sys.argv[1]
cfg = json.load(open(p))
cfg["remote_binding"] = {"cipher_profile": "age-v1", "connected_at": "2026-01-01T00:00:00Z"}
json.dump(cfg, open(p, "w"))
PY

  local seen="$peer/observed-mode"
  cat > "$peer/scripts/remote-sync.sh" <<PY
#!/usr/bin/env bash
# Stand-in: report the mode of the file remote.sh captured, then stop the unlock.
for a in "\$@"; do
  if [ "\$prev" = "--bundle" ]; then
    if stat -f '%Lp' "\$a" >/dev/null 2>&1; then stat -f '%Lp' "\$a" > "$seen"
    else stat -c '%a' "\$a" > "$seen"; fi
  fi
  prev="\$a"
done
exit 1
PY
  chmod +x "$peer/scripts/remote-sync.sh"

  # A deliberately permissive umask: without the fix the capture inherits it.
  run bash -c "umask 000; printf 'BUNDLE BYTES' | bash '$peer/scripts/remote.sh' unlock locked --authenticated-bundle-stdin"
  [ "$status" -ne 0 ]          # the stand-in refuses; only the capture matters here
  [ -f "$seen" ]               # and it must actually have been reached
  [ "$(cat "$seen")" = "600" ]
  rm -rf "$peer"
}

@test "remote unlock: a health response naming another team stops the configure" {
  skip_if_no_age

  # `configure` is the only caller of health(), and `cmd_unlock` is the only
  # caller of configure — so this is the path where reading the answer back can
  # be observed at all. Before this check, remote_team_id was whatever was passed
  # in and was never compared against the server, so a disagreement stayed
  # invisible until the first push failed, far from the step that caused it.
  bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam >/dev/null
  local source_cfg bundle key_id recipient team_id envelope snapshot digest
  source_cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  bundle="$TEST_SKILL_DIR/hm-bundle.json"
  snapshot="$TEST_SKILL_DIR/hm-snapshot.json"
  envelope="$TEST_SKILL_DIR/hm-envelope.json"
  bash "$SCRIPTS/key.sh" show testteam --snapshot --out "$snapshot" 2>/dev/null
  bash "$SCRIPTS/key.sh" handoff testteam --out "$bundle" >/dev/null 2>&1
  key_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.key_id');")"
  recipient="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.remote_key.current.recipient');")"
  team_id="$(sqlite_mem "SELECT json_extract(CAST(readfile('$(rf "$source_cfg")') AS TEXT), '\$.team_id');")"
  jq -nc --arg key_id "$key_id" --arg recipient "$recipient" --arg team_id "$team_id" \
    '{ type:"sync_seal", envelope_v:1, cipher:"age-v1",
       key_id:$key_id, recipients:[$recipient], max_blob_bytes:1048576,
       wire_id:"20000000-0000-4000-8000-000000000001",
       team_id:$team_id, protocol_version:1,
       projection:{ body:"hm ciphertext", created_at:"2026-01-02T00:00:00.000000Z",
         from_agent:"member-1", to_agent:"member-1" } }' |
    node "$SCRIPTS/internal/sync-cipher-cli.mjs" seal > "$envelope"
  bash "$SCRIPTS/remote.sh" disconnect testteam >/dev/null 2>&1 || true

  MOCK_PULL_AGE=1
  MOCK_PULL_AGE_ENVELOPE_FILE="$envelope"
  MOCK_PULL_TEAM_ID="$team_id"
  # The server answers /v1/health with a DIFFERENT team than the one this
  # machine is bound to.
  MOCK_HEALTH_TEAM_ID="018f3f7e-9999-7999-8999-999999999999"
  restart_mock_server

  PEER_SKILL_DIR="$(mktemp -d)"
  export PEER_SKILL_DIR
  mkdir -p "$PEER_SKILL_DIR"/{scripts,db,teams}
  cp -R "$BATS_TEST_DIRNAME"/../scripts/. "$PEER_SKILL_DIR/scripts/"
  chmod +x "$PEER_SKILL_DIR/scripts/"*.sh
  bash "$PEER_SKILL_DIR/scripts/internal/init-db.sh"
  local peer_scripts="$PEER_SKILL_DIR/scripts"

  run bash "$peer_scripts/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$team_id" encrypted
  [ "$status" -eq 0 ]

  digest="$(shasum -a 256 "$snapshot" | awk '{print $1}')"
  run bash "$peer_scripts/remote.sh" unlock encrypted --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -ne 0 ]
  [[ "$output" == *"health team does not match"* ]]

  # Fail closed: no sync state and no engine for a binding the server disowns.
  [ ! -e "$PEER_SKILL_DIR/db/remote-sync/encrypted.json" ]
  [ ! -e "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid" ]

  # The same unlock succeeds once the server agrees, so the failure above is the
  # mismatch and not something else in this setup. Switched in place rather than
  # by restarting: a restart moves the port, and the peer would then fail to
  # reach the endpoint it recorded at pull time — a green-looking pass for the
  # wrong reason, or a red one.
  curl -sS "$ENDPOINT/_test/health-team=" >/dev/null
  run bash "$peer_scripts/remote.sh" unlock encrypted --bundle "$bundle" --confirm-digest "$digest"
  [ "$status" -eq 0 ]
  local pid; pid="$(cat "$PEER_SKILL_DIR/run/remote-sync.encrypted.pid" 2>/dev/null || true)"
  [ -n "$pid" ] && { kill "$pid" 2>/dev/null || true; wait_for_pid_exit "$pid"; }
}

@test "remote unlock: --bundle still requires a matching --confirm-digest" {
  # The ordinary gate is unchanged by the new mode. Asserted on its own so that a
  # regression here cannot hide inside the larger handed-authority test.
  run bash "$SCRIPTS/remote.sh" unlock testteam --bundle /dev/null
  [ "$status" -ne 0 ]
  [[ "$output" == *"requires --confirm-digest"* ]]
}

@test "remote doctor: age is optional — its absence does not fail the run" {
  # cipher "none" is the base and e2ee is available rather than required, so a
  # new user running doctor must not be told they are missing something they
  # were never obliged to have.
  local no_age; no_age="$(path_without_age)"
  run env PATH="$no_age" bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  [[ "$output" == *"All prerequisite checks passed"* ]]
  [[ "$output" == *"optional"* ]]
  [[ "$output" != *"is required for end-to-end encryption"* ]]
}

@test "remote doctor: python3 stays required while age is optional" {
  # The three are not interchangeable: without python3 the remote control plane
  # does not run at all, so it keeps failing the check.
  local no_py3; no_py3="$(path_without_python3)"
  run env PATH="$no_py3" bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 1 ]
  [[ "$output" == *"[ ] python3 on PATH"* ]]
  [[ "$output" == *"Some checks failed"* ]]
}

# --- SHA-256 availability (#861) -------------------------------------------

# All three arms present but failing. Shadowing rather than emptying PATH:
# connect needs most of the toolchain to reach the point under test, and a
# PATH stripped far enough to hide these would stop it much earlier for
# reasons that have nothing to do with #861.
broken_digest_path() {
  local dir tool
  dir="$(mktemp -d)"
  for tool in shasum sha256sum openssl; do
    printf '#!/bin/sh\nexit 1\n' > "$dir/$tool"
    chmod +x "$dir/$tool"
  done
  printf '%s' "$dir"
}

@test "remote doctor: reports a SHA-256 tool, and its absence does not fail the run" {
  local broken; broken="$(broken_digest_path)"
  run env PATH="$broken:$PATH" bash "$SCRIPTS/remote.sh" doctor
  # Optional, exactly like age: a team on cipher "none" never computes one.
  [ "$status" -eq 0 ]
  # "usable", not "on PATH": this shim IS on PATH and fails when run, which is
  # the distinction the line was reworded to keep -- see hash.sh.
  grep -qF -- '[ ] usable SHA-256 tool' <<<"$output"
  # grep, not `[[ ]]`: a non-last `[[ ]]` cannot fail a test on bash 3.2 (#670).
  # The summary was narrowed to "prerequisite" when doctor gained the lock
  # report (#865): an unqualified "All checks passed." sitting above a stale
  # lock and a removal command reads as cancelling the diagnosis.
  grep -qF -- 'All prerequisite checks passed' <<<"$output"
}

@test "remote doctor: reports the SHA-256 tool as usable when one works" {
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- '[x] usable SHA-256 tool' <<<"$output"
}

# The bug this preflight exists for: the first SHA-256 in a `connect --e2ee`
# happens after the team is registered with the server, so the operator's news
# of a missing tool arrived as a half-finished connect.
@test "remote connect --e2ee: refuses BEFORE registering when no SHA-256 works" {
  local broken; broken="$(broken_digest_path)"
  run env PATH="$broken:$PATH" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --e2ee testteam
  [ "$status" -ne 0 ]
  grep -qF -- 'SHA-256' <<<"$output"
  # And the team is still unregistered. This is the half that makes it a
  # PREflight: asserting only the message would pass just as well if the
  # check ran after the POST.
  run python3 -c "import json;print(json.load(open('$SCRIPTS/../teams/testteam/config.json')).get('remote_binding'))"
  [ "$output" = "None" ]
}

# Plain sync never computes a SHA-256, so the same broken machine must still
# be able to connect. Without this the preflight could be moved ahead of the
# --e2ee test and nothing would notice.
@test "remote connect without --e2ee: a broken SHA-256 tool does not block it" {
  local broken; broken="$(broken_digest_path)"
  run env PATH="$broken:$PATH" bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
}

@test "remote pull: a name is enough — no UUID is carried by hand" {
  # The team_id requirement existed to stand in for authentication, and this
  # server has none to stand in for. The second machine should never need a
  # UUID typed across from the first.
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -eq 0 ]
  local cfg
  cfg="$TEST_SKILL_DIR/teams/pulled-team/config.json"
  [ -f "$cfg" ]
  # And the id still ends up recorded, resolved rather than typed.
  [ "$(sqlite_mem "SELECT json_extract(readfile('$(rf "$cfg")'), '\$.team_id');")" = "$PULL_TEAM_ID" ]
}

@test "remote pull: an unknown name fails without inventing a team" {
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" nosuchteam
  [ "$status" -ne 0 ]
  [[ "$output" == *"no team named"* ]]
  [ ! -d "$TEST_SKILL_DIR/teams/nosuchteam" ]
}

@test "remote pull: two teams sharing a name list the candidates and stop" {
  # Not bad data — a question only the operator can answer. The listing has to
  # carry what tells them apart, and must not pull one of them on a guess.
  MOCK_DUPLICATE_NAME=pulled-team restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -ne 0 ]
  [[ "$output" == *"2 teams are named"* ]]
  [[ "$output" == *"$PULL_TEAM_ID"* ]]
  [[ "$output" == *"018f3f7e-2222-7000-8000-0000000000ff"* ]]
  # What distinguishes them, and only from outside the envelope.
  [[ "$output" == *"registered 2026-07-29"* ]]
  [[ "$output" == *"registered 2026-07-12"* ]]
  [[ "$output" == *"messages"* ]]
  [[ "$output" == *"--team-id"* ]]
  # Nothing was pulled on a guess.
  [ ! -d "$TEST_SKILL_DIR/teams/pulled-team" ]
}

@test "remote pull: a server without name lookup says so and prints the --team-id retry line" {
  MOCK_LOOKUP_BAD=not_found restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -ne 0 ]
  printf '%s' "$output" | grep -q 'cannot find teams by name'
  printf '%s' "$output" | grep -q "pull --endpoint .* --team-id <team-id> 'pulled-team'"
  printf '%s' "$output" | grep -q 'remote_team_id'
  refute grep -q 'HTTP 404' <<<"$output"
  refute grep -q 'could not look up' <<<"$output"
  [ ! -d "$TEST_SKILL_DIR/teams/pulled-team" ]
}

@test "remote pull: the --team-id retry line carries the server address only, never a path" {
  MOCK_LOOKUP_BAD=not_found restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT/t/old_private_marker" pulled-team
  [ "$status" -ne 0 ]
  printf '%s' "$output" | grep -q 'cannot find teams by name'
  refute grep -q 'old_private_marker' <<<"$output"
}

@test "remote pull: --team-id still resolves a shared name" {
  MOCK_DUPLICATE_NAME=pulled-team restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" pulled-team
  [ "$status" -eq 0 ]
  [ -f "$TEST_SKILL_DIR/teams/pulled-team/config.json" ]
}

# A lookup answer decides this machine's team identity and gets printed for an
# operator to read, so each of these asserts three things: the command failed,
# no local team was built from the answer, and the poisoned value never reached
# the terminal. The message is pinned too -- a bare non-zero status would also
# be produced by the very fail-open this guards against.
assert_lookup_rejected() {
  local mode="$1"
  MOCK_LOOKUP_BAD="$mode" restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" pulled-team
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not look up 'pulled-team'"* ]]
  [[ "$output" != *"MARKER-INJECTED"* ]]
  [ ! -d "$TEST_SKILL_DIR/teams/pulled-team" ]
}

@test "remote pull: a candidate failing field validation is refused, not shown" {
  # team_id/timestamp/sequence are the fields that would reach a terminal or a
  # config; name_mismatch is a server answering about a different team.
  assert_lookup_rejected team_id
  assert_lookup_rejected timestamp
  assert_lookup_rejected sequence
  assert_lookup_rejected name_mismatch
}

@test "remote pull: an otherwise valid candidate with an extra field is refused" {
  # The strongest of these cases: everything the client uses is well formed, so
  # without the key-set check the pull would succeed and the unasked-for field
  # would have travelled with it.
  assert_lookup_rejected extra_field
}

@test "remote pull: a poisoned second candidate is refused before listing" {
  # The duplicate-name path prints candidates, which is exactly where an
  # unvalidated value would be rendered.
  assert_lookup_rejected multiple
}

@test "remote pull: more candidates than the bound are refused, not listed" {
  # Forty candidates. Without the client-side bound this lists all of them.
  assert_lookup_rejected flood
}

@test "remote pull: a wrong protocol, server id, or root name is refused" {
  assert_lookup_rejected protocol
  assert_lookup_rejected server_id
  assert_lookup_rejected root_name
}

@test "remote pull: the unlock line it prints can actually be run" {
  # Typed, not read. A remedy line is only worth printing if a shell can run
  # it: this takes the line out of the output, fills the placeholders, and
  # requires the failure to be about the BUNDLE -- never "command not found"
  # (remote.sh is not on PATH) and never a usage error (--bundle alone is
  # refused, so a line naming only --bundle is a dead end with extra steps).
  MOCK_PULL_AGE=1
  MOCK_TEAM_CIPHER_PROFILE=age-v1
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" encrypted
  [ "$status" -eq 0 ]

  local printed
  printed="$(printf '%s\n' "$output" | grep -F 'remote.sh' | grep -F 'unlock' | head -1 | sed 's/^ *//')"
  [ -n "$printed" ]

  local runnable="${printed//<file>/\/nonexistent\/bundle.json}"
  runnable="${runnable//<sha256>/0000000000000000000000000000000000000000000000000000000000000000}"
  run eval "$runnable"
  [ "$status" -ne 0 ]
  [[ "$output" != *"command not found"* ]]
  [[ "$output" != *"No such file or directory"*"remote.sh"* ]]
  [[ "$output" != *"Usage: remote.sh unlock"* ]]
}

# --- doctor names the wedged lock, and removes nothing (#865) ---------------
#
# A registry lock left by a killed process is never broken: acquire waits out
# its budget and says "timed out acquiring registry lock", which describes
# contention, and no message anywhere names the directory to remove. `doctor` is
# where that becomes findable.

doctor_lock_dead_pid() {  # a pid that is genuinely not running
  local p
  sleep 0 &
  p=$!
  wait "$p" 2>/dev/null || true
  printf '%s' "$p"
}

make_lock() {  # make_lock <team> [pid]
  mkdir -p "$TEST_SKILL_DIR/teams/$1"
  mkdir -p "$TEST_SKILL_DIR/teams/$1/.config.lock"
  if [ -n "${2:-}" ]; then
    printf 'token t\npid %s\ncommand join.sh\nhost h\n' "$2" \
      > "$TEST_SKILL_DIR/teams/$1/.config.lock.holder"
  fi
}

@test "remote doctor: a lock whose holder is gone is named, with the way out (#865)" {
  local gone; gone="$(doctor_lock_dead_pid)"
  # CONTROL: the pid really is not running, asserted before it is written into
  # the holder — a number that merely happened to be free would make this pass
  # for a reason that has nothing to do with the report.
  run bash -c ". \"$SCRIPTS/lib/instance-id.sh\"; _agmsg_pid_alive_local $gone"
  [ "$status" -ne 0 ]

  make_lock wedged "$gone"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "wedged: stale — pid $gone is not running" <<<"$output"
  grep -qF -- "rm -r " <<<"$output"
  # REPORTS ONLY. The whole point of doing this before an automatic sweep is
  # that a wrong verdict must not cost anything.
  [ -d "$TEST_SKILL_DIR/teams/wedged/.config.lock" ]
}

@test "remote doctor: a lock whose holder is alive is not called stale (#865)" {
  sleep 30 &
  local live=$!
  # CONTROL: alive at the moment doctor runs, not merely spawned.
  run bash -c ". \"$SCRIPTS/lib/instance-id.sh\"; _agmsg_pid_alive_local $live"
  [ "$status" -eq 0 ]

  make_lock busy "$live"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "busy: held — pid $live is running" <<<"$output"
  # And it must NOT offer to remove a lock somebody is using.
  refute grep -qF -- "if no agmsg command is running for this team" <<<"$output"
  kill "$live" 2>/dev/null || true
}

@test "remote doctor: a lock with no holder record says it cannot tell (#865)" {
  # Neither "held" nor "gone": written by a version that recorded nothing, or by
  # a process killed between creating the lock and writing its record. Guessing
  # here is what would cost a live lock.
  make_lock unknown
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "unknown: cannot tell — no holder recorded" <<<"$output"
  grep -qF -- "rm -r " <<<"$output"
}

@test "remote doctor: says nothing about locks when there are none (#865)" {
  # The negative control for the three above: the section is absent on a healthy
  # install, so "Registry locks:" appearing at all is a finding.
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  refute grep -qF -- "Registry locks:" <<<"$output"
}

@test "remote doctor: a lock does not fail the run (#865)" {
  # A team being locked is not a failed prerequisite. If it set the exit code,
  # doctor would fail every time somebody is joining.
  local gone; gone="$(doctor_lock_dead_pid)"
  make_lock wedged "$gone"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "All prerequisite checks passed." <<<"$output"
}

@test "remote doctor <team>: reports that team's lock and not another's (#865)" {
  local gone; gone="$(doctor_lock_dead_pid)"
  make_lock mine "$gone"
  make_lock theirs "$gone"
  run bash "$SCRIPTS/remote.sh" doctor mine
  [ "$status" -eq 0 ]
  grep -qF -- "mine: stale" <<<"$output"
  refute grep -qF -- "theirs: stale" <<<"$output"
}

@test "remote doctor: a pid that was never asked about is not called stale (#865)" {
  # THE VERDICT AND THE REMOVAL RIDE TOGETHER, so "false" from the liveness
  # helper is not enough on its own: it is also false for a value the helper
  # refused to put to the process table at all. `pid not-a-pid` and a number
  # past the POSIX ceiling were being reported as stale, with `rm -r` beside
  # them (raised in review).
  make_lock badpid
  printf 'token t\npid not-a-pid\ncommand join.sh\nhost h\n' \
    > "$TEST_SKILL_DIR/teams/badpid/.config.lock.holder"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "badpid: cannot tell" <<<"$output"
  refute grep -qF -- "badpid: stale" <<<"$output"

  # CONTROL: the helper does answer false for it, so this case is measuring the
  # validation and not some other difference.
  run bash -c ". \"$SCRIPTS/lib/instance-id.sh\"; _agmsg_pid_alive_local not-a-pid"
  [ "$status" -ne 0 ]
}

@test "remote doctor: a pid past the POSIX ceiling is not called stale (#865)" {
  make_lock hugepid
  printf 'token t\npid 2147483648\ncommand join.sh\nhost h\n' \
    > "$TEST_SKILL_DIR/teams/hugepid/.config.lock.holder"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "hugepid: cannot tell" <<<"$output"
  refute grep -qF -- "hugepid: stale" <<<"$output"
}

@test "remote doctor: a team whose name begins with a dot is swept too (#865)" {
  # `*` does not match a leading dot, and the team validator allows one — so the
  # sweep walked past `.hidden` entirely (raised in review). The validator
  # rejects empty, `.`, `..`, a leading `-`, `/`, `\` and control characters,
  # and nothing else.
  local gone; gone="$(doctor_lock_dead_pid)"
  make_lock .hidden "$gone"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- ".hidden: stale" <<<"$output"
}

@test "remote doctor: the summary does not cancel a lock finding (#865)" {
  # "All checks passed." above a stale lock and a removal command reads as
  # withdrawing them. The exit code deliberately stays 0 — a locked team is not
  # a failed prerequisite — so the wording is what has to carry the distinction.
  local gone; gone="$(doctor_lock_dead_pid)"
  make_lock wedged "$gone"
  run bash "$SCRIPTS/remote.sh" doctor
  [ "$status" -eq 0 ]
  grep -qF -- "All prerequisite checks passed." <<<"$output"
  refute grep -qE '^All checks passed\.$' <<<"$output"
}

@test "remote doctor <team>: a traversal argument is refused and reads nothing (#865)" {
  # The named-team lookup builds a path from the argument, and until this was
  # added nothing had ever validated it — `cmd_doctor` only ever put the value
  # in a header sentence. A sentinel outside the store proves the refusal is
  # about reach and not about the string.
  local outside="$BATS_TEST_TMPDIR/outside"
  mkdir -p "$outside/.config.lock"
  printf 'token t\npid 1\ncommand join.sh\nhost h\n' > "$outside/.config.lock.holder"
  # CONTROL: the sentinel is real and would be reported if it were reached —
  # the same shape, under a team name, IS reported (the case above).
  [ -d "$outside/.config.lock" ]

  run bash "$SCRIPTS/remote.sh" doctor "../../$(basename "$BATS_TEST_TMPDIR")/outside"
  [ "$status" -ne 0 ]
  refute grep -qF -- "Registry locks:" <<<"$output"
  refute grep -qF -- "rm -r " <<<"$output"
  grep -qF -- "invalid team name" <<<"$output"
  # And it must not claim the prerequisites verdict for a question it refused.
  refute grep -qF -- "All prerequisite checks passed." <<<"$output"
}

@test "remote doctor <team>: a slash in the name is refused (#865)" {
  run bash "$SCRIPTS/remote.sh" doctor "a/b"
  [ "$status" -ne 0 ]
  grep -qF -- "invalid team name" <<<"$output"
}

@test "remote doctor <team>: an ordinary and a dot-leading name still resolve (#865)" {
  # The validator allows both, and the direct lookup has to keep working for
  # them — a refusal that took the legitimate names with it would be the
  # cheapest way to pass the two cases above.
  local gone; gone="$(doctor_lock_dead_pid)"
  make_lock plain "$gone"
  make_lock .dotted "$gone"
  run bash "$SCRIPTS/remote.sh" doctor plain
  [ "$status" -eq 0 ]
  grep -qF -- "plain: stale" <<<"$output"
  run bash "$SCRIPTS/remote.sh" doctor .dotted
  [ "$status" -eq 0 ]
  grep -qF -- ".dotted: stale" <<<"$output"
}

# --- #849: pointing a team at a different server keeps the old binding ------
#
# The local sync rows and keys for a server are keyed on (server_instance_id,
# remote_team_id, protocol_version) and survive a re-point untouched; the
# endpoint string in the binding is the only pointer back to them. Before
# #849, connect's wholesale json_set on $.remote_binding overwrote that
# pointer, orphaning data that was still on disk.

start_second_mock_server() {
  : > "$TEST_SKILL_DIR/server-b.port"
  MOCK_TEAM_CIPHER_PROFILE="${MOCK_TEAM_CIPHER_PROFILE-age-v1}" \
  MOCK_TEAM_FEATURES="${MOCK_TEAM_FEATURES:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_STATUS="${MOCK_ROSTER_SNAPSHOT_WRITE_STATUS:-}" \
  MOCK_ROSTER_SNAPSHOT_WRITE_CODE="${MOCK_ROSTER_SNAPSHOT_WRITE_CODE:-}" \
  MOCK_PULL_MIN_AVAILABLE_SEQ="${MOCK_PULL_MIN_AVAILABLE_SEQ:-}" \
    "$MOCK_PYTHON3" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py" 0 \
      </dev/null > "$TEST_SKILL_DIR/server-b.port" 2>"$TEST_SKILL_DIR/server-b.log" 3>&- &
  MOCK_SERVER_B_PID=$!
  wait_for_file_contains "$TEST_SKILL_DIR/server-b.port" '^[0-9][0-9]*$'
  MOCK_PORT_B="$(cat "$TEST_SKILL_DIR/server-b.port")"
  ENDPOINT_B="http://127.0.0.1:$MOCK_PORT_B"
  # A different address is not a different server until the identity differs:
  # rotate B's instance id so the two mocks are two servers, not one server
  # reachable on two ports.
  run curl -sS "$ENDPOINT_B/_test/rotate-server-id"
  [ "$status" -eq 0 ]
}

_config_json_path() {  # $1 = team, $2 = full json path (no leading $.)
  local cfg="$TEST_SKILL_DIR/teams/$1/config.json" resolved escaped
  resolved="$(rf "$cfg")"
  escaped="$(printf '%s' "$resolved" | sed "s/'/''/g")"
  sqlite_mem "SELECT coalesce(json_extract(CAST(readfile('$escaped') AS TEXT), '\$.$2'), '');"
}

_previous_count() {  # $1 = team
  local cfg="$TEST_SKILL_DIR/teams/$1/config.json" resolved escaped
  resolved="$(rf "$cfg")"
  escaped="$(printf '%s' "$resolved" | sed "s/'/''/g")"
  sqlite_mem "SELECT coalesce(json_array_length(json_extract(CAST(readfile('$escaped') AS TEXT), '\$.previous_bindings')), 0);"
}

@test "connect: pointing at a different server archives the replaced binding (#849)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local instance_a revision_a
  instance_a="$(_binding_field testteam server_instance_id)"
  [ -n "$instance_a" ]
  revision_a="$(_binding_field testteam binding_revision)"

  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]

  # The live binding is B's.
  [ "$(_binding_field testteam endpoint)" = "$ENDPOINT_B" ]
  # A's binding is in the archive: same identity and endpoint it had, stamped
  # with when it was replaced. Its capability snapshot is not carried along --
  # capabilities are refetched on every connect, and an archived copy would be
  # the one stale snapshot nobody re-reads.
  [ "$(_previous_count testteam)" = "1" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].endpoint')" = "$ENDPOINT" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].server_instance_id')" = "$instance_a" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].binding_revision')" = "$revision_a" ]
  [ -n "$(_config_json_path testteam 'previous_bindings[0].replaced_at')" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].capabilities')" = "" ]
}

@test "connect: a round trip A -> B -> A restores A's binding and its partition rows (#849)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local instance_a team_id journal
  instance_a="$(_binding_field testteam server_instance_id)"
  [ -n "$instance_a" ]
  team_id="$(_config_json_path testteam team_id)"
  [ -n "$team_id" ]

  # A row in A's partition of the local journal: the archived binding is the
  # pointer back to rows like this one.
  journal="$TEST_SKILL_DIR/teams/testteam/roster.jsonl"
  printf '%s\n' "{\"type\":\"roster_synced\",\"mutation_id\":\"m-849\",\"server_seq\":\"8\",\"wire_id\":\"550e8400-e29b-41d4-a716-446655440849\",\"server_instance_id\":\"$instance_a\",\"remote_team_id\":\"$team_id\"}" >> "$journal"

  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]

  # The archived endpoint string is the value the repair needs; connect to it.
  local archived_endpoint
  archived_endpoint="$(_config_json_path testteam 'previous_bindings[0].endpoint')"
  [ "$archived_endpoint" = "$ENDPOINT" ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$archived_endpoint" testteam
  [ "$status" -eq 0 ]

  # The SAME server instance, adopted -- not a fresh registration.
  [ "$(_binding_field testteam server_instance_id)" = "$instance_a" ]
  # B is archived now; A's entry left the archive when A became current again.
  [ "$(_previous_count testteam)" = "1" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].endpoint')" = "$ENDPOINT_B" ]
  # The row in A's partition survived the whole dance.
  grep -qF -- "\"server_instance_id\":\"$instance_a\"" "$journal"
}

@test "connect: flipping between two servers keeps one archive entry per server (#849)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local instance_a
  instance_a="$(_binding_field testteam server_instance_id)"
  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]
  # Two servers ever seen; the one not currently bound is the only entry, no
  # matter how many times the team moved between them.
  [ "$(_previous_count testteam)" = "1" ]
  [ "$(_config_json_path testteam 'previous_bindings[0].server_instance_id')" = "$instance_a" ]
}

@test "connect: reconnecting to the same server does not create an archive entry (#849)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  [ "$(_config_json_path testteam previous_bindings)" = "" ]
}

@test "remote status: shows the replaced endpoint after a re-point (#849)" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local endpoint_a="$ENDPOINT"
  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  grep -qF -- "previous: was bound to $endpoint_a" <<<"$output"
  grep -qF -- "kept under previous_bindings in this team's config.json" <<<"$output"
}

@test "remote status: a path-bearing archived endpoint is displayed host-only, kept exact in config (#849)" {
  # For a hosted endpoint the path IS the capability. The archive must carry
  # the exact value (it is the input to the restore), and status must not
  # print it.
  local cap; cap="$(_capability_endpoint)"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$cap" testteam
  [ "$status" -eq 0 ]
  local instance_a
  instance_a="$(_binding_field testteam server_instance_id)"
  [ -n "$instance_a" ]

  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]

  # The archive holds the exact path-bearing endpoint, verbatim.
  [ "$(_config_json_path testteam 'previous_bindings[0].endpoint')" = "$cap" ]

  # Status shows the host-only form plus the pointer to the config -- and
  # leaks neither the token nor the capability path.
  assert_no_capability "previous: was bound to $ENDPOINT until" \
    bash "$SCRIPTS/remote.sh" status testteam

  # The archived exact value is the restore input: reconnecting with it
  # re-anchors to the same server instance.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$(_config_json_path testteam 'previous_bindings[0].endpoint')" testteam
  [ "$status" -eq 0 ]
  [ "$(_binding_field testteam server_instance_id)" = "$instance_a" ]
}

@test "connect: refuses an endpoint carrying a raw control byte (#849)" {
  # The WHATWG parser deletes TAB/LF before parsing, so without the explicit
  # refusal the raw stored endpoint and the URL actually used would disagree
  # -- and the stored value would split any line-framed reader.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT/t/pa	th" testteam
  [ "$status" -ne 0 ]
  grep -qF -- "must not contain control characters" <<<"$output"
  # Control for the refusal's reach: the same endpoint without the control
  # byte is accepted (the refusal is about the byte, not the path). /t/ is
  # the path shape the mock serves the API beneath.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT/t/path" testteam
  [ "$status" -eq 0 ]
}

@test "remote status: an archived endpoint stored by an older version with raw control bytes leaks nothing (#849)" {
  # validateEndpoint refuses control bytes NOW, but a binding written by an
  # older version can still hold them, and the archive keeps whatever the
  # binding held. The fixture below is such a binding: a capability-style
  # path with a raw TAB inside it, and a raw LF in the host region.
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  MOCK_PORT="$MOCK_PORT" python3 - "$cfg" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    document = json.load(handle)
port = os.environ["MOCK_PORT"]
document["remote_binding"]["endpoint"] = (
    "http://127.0.0.1\n:" + port + "/t/agsy_legacy_secret_849\ttail")
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(document, handle)
    handle.write("\n")
PY

  start_second_mock_server
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT_B" testteam
  [ "$status" -eq 0 ]
  # The archive keeps the legacy value verbatim (it is still the only pointer
  # back), control bytes and all.
  [ "$(_config_json_path testteam 'previous_bindings[0].server_instance_id')" != "" ]

  run bash "$SCRIPTS/remote.sh" status testteam
  [ "$status" -eq 0 ]
  # No token, no capability path, exactly one previous line, and the
  # replaced_at field intact beside it -- a raw TAB or LF in the stored
  # endpoint must not split the line or bleed fragments into the output.
  [ "$(grep -cF -- "previous: was bound to" <<<"$output")" -eq 1 ]
  grep -qF -- "until 2" <<<"$output"
  refute grep -qF -- "agsy_legacy_secret_849" <<<"$output"
  refute grep -qF -- "/t/" <<<"$output"
  refute grep -qF -- "tail" <<<"$output"
}

@test "pull: re-pointing an already-bound team archives the replaced binding too (#849)" {
  # $.remote_binding has TWO wholesale writers -- _remote_write_binding and
  # cmd_pull's bind-after-bootstrap write. The invariant "a re-point does not
  # destroy the binding it replaces" has to hold at the writer boundary, so
  # this drives the pull entry, not connect.
  #
  # The team pull re-points: a local team with a binding to another server
  # and NO history -- cmd_pull's own guard names this the continue case ("a
  # local shell with nothing in it"). Built the way an older install leaves
  # it: config in place, binding written directly.
  local pull_team_id="018f3f7e-2222-7000-8000-000000000002"
  bash "$SCRIPTS/join.sh" rebound alice claude-code /tmp/project-a
  local cfg="$TEST_SKILL_DIR/teams/rebound/config.json" old_instance
  old_instance="018f3f7e-9999-7000-8000-00000000dead"
  OLD_INSTANCE="$old_instance" PULL_TEAM_ID="$pull_team_id" python3 - "$cfg" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as handle:
    document = json.load(handle)
document["team_id"] = os.environ["PULL_TEAM_ID"]
document["remote_binding"] = {
    "endpoint": "https://old-server.example:8443/t/former_home",
    "server_instance_id": os.environ["OLD_INSTANCE"],
    "remote_team_id": os.environ["PULL_TEAM_ID"],
    "remote_team_name": "rebound",
    "protocol_version": 1,
    "cipher_profile": "none",
    "connected_at": "2026-01-01T00:00:00Z",
    "disconnected_at": None,
    "binding_revision": 3,
}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(document, handle)
    handle.write("\n")
PY

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" \
    --team-id "$pull_team_id" rebound
  [ "$status" -eq 0 ] || { echo "pull refused: $output"; false; }

  # The pull re-bound the team (different identity), and the binding it
  # replaced is in the archive, not gone.
  [ "$(_binding_field rebound server_instance_id)" != "$old_instance" ]
  [ "$(_previous_count rebound)" = "1" ]
  [ "$(_config_json_path rebound 'previous_bindings[0].server_instance_id')" = "$old_instance" ]
  [ "$(_config_json_path rebound 'previous_bindings[0].endpoint')" = "https://old-server.example:8443/t/former_home" ]
  [ -n "$(_config_json_path rebound 'previous_bindings[0].replaced_at')" ]
}

# --- --sync fetch: start from now, a mode per team, no engine ----------------

# seed_roster_snapshot <sequence> [<member count>]: the server holds a roster
# snapshot valid as of that sequence.
seed_roster_snapshot() {
  local seq="$1" count="${2:-5}" blob
  blob="$(node -e '
    const { pathToFileURL } = await import("node:url");
    const { sealRosterSnapshot } = await import(pathToFileURL(process.argv[1]).href);
    const count = Number(process.argv[4]);
    const members = Array.from({ length: count }, (_, i) => ({
      member_id: `018f3f7e-4444-7000-8000-${String(i + 1).padStart(12, "0")}`,
      name: `member-${i + 1}`,
    }));
    process.stdout.write(sealRosterSnapshot({
      teamId: process.argv[2], epoch: "0", sequence: process.argv[3], cipher: "none",
      maxBlobBytes: 1048576, protocolVersion: 1,
      projection: { kind: "roster_snapshot", epoch: "0", sequence: process.argv[3], members },
    }));
  ' --input-type=module "$SCRIPTS/internal/sync-cipher.mjs" "$PULL_TEAM_ID" "$seq" "$count")"
  run curl -sS -X POST "$ENDPOINT/v1/roster-snapshot" \
    -H "Agmsg-Team-ID: $PULL_TEAM_ID" -H "Agmsg-Protocol-Version: 1" \
    -H "Content-Type: application/json" \
    -d "$(jq -nc --arg blob "$blob" --arg seq "$seq" '{sequence: $seq, epoch: 0, blob: $blob}')"
  [ "$status" -eq 0 ]
}

# The transport cursor the local store holds for a team.
fetch_cursor() {
  # shellcheck disable=SC1091
  . "$SCRIPTS/lib/storage.sh"
  sqlite3 "$(agmsg_db_path "$1")" "SELECT transport_cursor FROM sync_bindings;" | tr -d '\r' | head -1
}

mode_file() { printf '%s' "$TEST_SKILL_DIR/run/remote-sync.$1.mode"; }

@test "remote pull --sync fetch: starts from now on a server that lists roster-snapshot, with no message pulled" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_CIPHER_PROFILE=none
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  seed_roster_snapshot 5

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch fromnow
  [ "$status" -eq 0 ]
  grep -qF "starts from now" <<<"$output"
  grep -qF "0 message(s)" <<<"$output"
  grep -qF "syncs on demand" <<<"$output"
  # The roster came from the snapshot; no history row was written.
  local cfg="$TEST_SKILL_DIR/teams/fromnow/config.json"
  [ "$(sqlite_mem "SELECT COUNT(*) FROM json_each(
      json_extract(readfile('$(rf "$cfg")'), '\$.agents'));")" -eq 5 ]
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  [ "$(storage_history fromnow | jq -s 'length')" -eq 0 ]
  [ "$(fetch_cursor fromnow)" = "5" ]
  [ "$(head -n 1 "$(mode_file fromnow)")" = "fetch" ]
  [ "$(sed -n 2p "$(mode_file fromnow)")" = "from-now" ]
  [ "$(stat -c %a "$(mode_file fromnow)" 2>/dev/null || stat -f %Lp "$(mode_file fromnow)")" = "600" ]
  # Nothing runs in the background for it.
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.fromnow.pid" ]
}

@test "remote pull --sync fetch: a retention floor above the snapshot sets the cursor to the floor" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  MOCK_PULL_MIN_AVAILABLE_SEQ="9"
  restart_mock_server
  seed_roster_snapshot 5

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch floored
  [ "$status" -eq 0 ]
  [ "$(fetch_cursor floored)" = "9" ]
}

@test "remote pull --sync fetch: a server without roster-snapshot says so and pulls in full" {
  MOCK_PULL_MIXED=1
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch nofeature
  [ "$status" -eq 0 ]
  grep -qF "cannot start from now (the server does not list roster-snapshot)" <<<"$output"
  grep -qF "73 message(s), 7 roster record(s)" <<<"$output"
  # The mode is still the one that was asked for, and the file says how it started.
  [ "$(head -n 1 "$(mode_file nofeature)")" = "fetch" ]
  [ "$(sed -n 2p "$(mode_file nofeature)")" = "full: the pull could not start from now" ]
}

@test "remote pull --sync fetch: a server that holds no snapshot yet says so and pulls in full" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server

  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch nosnapshot
  [ "$status" -eq 0 ]
  grep -qF "the server holds no roster snapshot yet" <<<"$output"
  grep -qF "73 message(s), 7 roster record(s)" <<<"$output"
}

@test "remote pull: --sync takes fetch or engine, and without it nothing is recorded" {
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync bogus bad
  [ "$status" -ne 0 ]
  grep -qF -e "--sync takes fetch or engine" <<<"$output"

  MOCK_PULL_MIXED=1
  restart_mock_server
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" plain
  [ "$status" -eq 0 ]
  [ ! -e "$(mode_file plain)" ]
}

@test "remote sync start|stop|restart on a fetch team say it syncs on demand and start nothing" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  seed_roster_snapshot 5
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch ondemand
  [ "$status" -eq 0 ]

  for action in start stop restart; do
    run bash "$SCRIPTS/remote.sh" sync "$action" ondemand
    [ "$status" -eq 0 ]
    [ "$output" = "Team 'ondemand' syncs on demand; nothing runs in the background." ]
  done
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.ondemand.pid" ]
}

@test "remote sync-mode: switching keeps the cursor and the binding, and says what it did" {
  MOCK_PULL_MIXED=1
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  seed_roster_snapshot 5
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch switch
  [ "$status" -eq 0 ]
  local cfg="$TEST_SKILL_DIR/teams/switch/config.json" before after
  before="$(jq -c '.remote_binding' "$cfg")"

  run bash "$SCRIPTS/remote.sh" sync-mode switch
  [ "$output" = "Team 'switch' sync mode: fetch" ]
  run bash "$SCRIPTS/remote.sh" sync-mode switch fetch
  [ "$status" -eq 0 ]
  grep -qF "already syncs in fetch mode" <<<"$output"

  run bash "$SCRIPTS/remote.sh" sync-mode switch engine
  [ "$status" -eq 0 ]
  grep -qF "now syncs with the resident engine, from the cursor it has" <<<"$output"
  [ "$(head -n 1 "$(mode_file switch)")" = "engine" ]
  [ "$(fetch_cursor switch)" = "5" ]

  run bash "$SCRIPTS/remote.sh" sync-mode switch fetch
  [ "$status" -eq 0 ]
  grep -qF "now syncs on demand" <<<"$output"
  grep -qF "The cursor and the binding are kept" <<<"$output"
  [ "$(fetch_cursor switch)" = "5" ]
  after="$(jq -c '.remote_binding' "$cfg")"
  [ "$before" = "$after" ]

  run bash "$SCRIPTS/remote.sh" sync-mode switch bogus
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/remote.sh" sync-mode nosuchteam fetch
  [ "$status" -ne 0 ]
}

@test "remote connect --sync fetch: records the mode and starts no engine" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
  grep -qF "This team syncs on demand; nothing runs in the background." <<<"$output"
  [ "$(head -n 1 "$(mode_file testteam)")" = "fetch" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "remote connect under agmsgd mode starts agmsgd when it is not running, and says so" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=ok run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "agmsgd was not running; it is started now and runs the engine for 'testteam'" <<<"$output"
  grep -qF "agmsg daemon enable" <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "remote connect under agmsgd mode says plainly when agmsgd could not be started" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "agmsgd is not running and could not be started, so 'testteam' is not syncing" <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "remote connect under agmsgd mode says why agmsgd could not be started" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_HEALTH=stopped AGMSG_TEST_DAEMON_START=fail \
    AGMSG_TEST_DAEMON_START_ERROR='agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite), so agmsgd cannot start.' \
    run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "so 'testteam' is not syncing" <<<"$output"
  grep -qF "  why: agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite)" <<<"$output"
  # The summary does not then claim an engine start was requested.
  grep -qF "Connected: team 'testteam'" <<<"$output"
  grep -qF "It is not syncing yet: agmsgd could not be started" <<<"$output"
  refute grep -qF "Sync engine start requested" <<<"$output"
}

@test "remote sync start under agmsgd mode says why agmsgd cannot run here" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -ne 0 ]
  # agmsgd is turned on but cannot start: the start is tried, and its own reason is shown.
  grep -qF "agmsgd is turned on but is not running, and starting it failed:" <<<"$output"
  grep -qF "remote.sh sync mode standalone" <<<"$output"
  grep -qF "run/install.db does not exist" <<<"$output"
}

@test "remote sync start under agmsgd mode adds no reason when agmsgd could run" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_OFFER='agmsgd=available' run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -ne 0 ]
  refute grep -qF "  why:" <<<"$output"
}

@test "remote connect under agmsgd mode with agmsgd running starts nothing here" {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  AGMSG_TEST_DAEMON_HEALTH=ready run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  grep -qF "agmsgd runs the engine for 'testteam'; nothing was started here" <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

# The pid the engine of a team holds, empty when it has none.
engine_pid_of() { cat "$TEST_SKILL_DIR/run/remote-sync.$1.pid" 2>/dev/null || true; }

@test "connect --sync fetch on a team whose engine is running stops that engine before it reports fetch" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local pid
  pid="$(engine_pid_of testteam)"
  [ -n "$pid" ]
  kill -0 "$pid"

  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
  grep -qF "nothing runs in the background" <<<"$output"
  # Not "gone from the pidfile": the process itself has ended.
  wait_for_pid_exit "$pid"
  [ "$(head -n 1 "$(mode_file testteam)")" = "fetch" ]
}

@test "sync-mode fetch stops a running engine, and a start that races it finds the mode already fetch" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  local pid
  pid="$(engine_pid_of testteam)"
  [ -n "$pid" ]
  run bash "$SCRIPTS/remote.sh" sync-mode testteam fetch
  [ "$status" -eq 0 ]
  wait_for_pid_exit "$pid"
  # Whatever asks for an engine now is told it syncs on demand, and none starts.
  run bash "$SCRIPTS/remote.sh" sync start testteam
  [ "$status" -eq 0 ]
  [ "$output" = "Team 'testteam' syncs on demand; nothing runs in the background." ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ] || wait_for_pid_exit "$(engine_pid_of testteam)"
}

@test "a sync mode record that cannot be written fails, and starts nothing, on connect, pull and sync-mode" {
  mkdir -p "$TEST_SKILL_DIR/run"
  mkdir "$(mode_file testteam)"
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -ne 0 ]
  grep -qF "not a regular file" <<<"$output"
  grep -qF "nothing was started" <<<"$output"
  [ -z "$(engine_pid_of testteam)" ]
  [ -d "$(mode_file testteam)" ]
  # No stray temporary file was moved into the directory.
  [ -z "$(ls -A "$(mode_file testteam)")" ]

  MOCK_PULL_MIXED=1
  MOCK_TEAM_CIPHER_PROFILE=none
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  seed_roster_snapshot 5
  mkdir "$(mode_file blocked)"
  run bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$PULL_TEAM_ID" --sync fetch blocked
  [ "$status" -ne 0 ]
  grep -qF "nothing was started" <<<"$output"
  [ -z "$(engine_pid_of blocked)" ]
}

@test "sync autostart skips a fetch team without starting any process for it" {
  # shellcheck disable=SC1091
  . "$SCRIPTS/lib/sync-autostart.sh"
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'fetch\nfrom-now\n' > "$(mode_file ondemand)"
  local fake="$TEST_SKILL_DIR/scripts/remote.sh" calls="$BATS_TEST_TMPDIR/calls"
  cp "$fake" "$fake.real"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$calls" > "$fake"
  chmod +x "$fake"
  run agmsg_sync_autostart "$fake" ondemand
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -s "$calls" ]
  mv -f "$fake.real" "$fake"
}

# --- remote.sh fetch, and send/inbox on a team that syncs on demand ----------

# A process is signalled only when its CURRENT command line still names what only
# this test started (its own absolute script path): a pid read from a variable may
# have been reused by something else since. Fails the test when it is not ours.
signal_ours() {
  local signal="$1" pid="$2" cmdline fragment; shift 2
  # shellcheck disable=SC1091
  . "$SCRIPTS/lib/compat.sh"
  cmdline="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  for fragment in "$@"; do
    case "$cmdline" in
      *"$fragment"*) ;;
      *) echo "refusing to signal pid $pid: its command line does not name $fragment" >&2; return 1 ;;
    esac
  done
  kill "-$signal" "$pid"
}
mock_signal() { signal_ours "$1" "$MOCK_SERVER_PID" "$BATS_TEST_DIRNAME/helpers/mock_remote_server.py"; }


# A connected team that syncs on demand, with a second member to talk to.
fetch_team() {
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch testteam
  [ "$status" -eq 0 ]
}

pushed_count() { curl -sS "$ENDPOINT/_test/pushed" | jq '.messages | length'; }

# hold_fetch_lock: a live process whose command line names `remote.sh fetch testteam`
# holds the team's fetch lock, recorded the way the lock records it.
hold_fetch_lock() {
  mkdir -p "$BATS_TEST_TMPDIR/decoy" "$TEST_SKILL_DIR/run"
  printf 'sleep 30\n' > "$BATS_TEST_TMPDIR/decoy/remote.sh"
  # The holder's command line is the valid CLI form with options before the team.
  bash "$BATS_TEST_TMPDIR/decoy/remote.sh" fetch --bound 10 testteam &
  HOLDER=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"held","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    "$HOLDER" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
}
release_holder() {
  signal_ours TERM "$HOLDER" "$BATS_TEST_TMPDIR/decoy/remote.sh"
  wait "$HOLDER" 2>/dev/null || true
}
# How many pushed messages carry this text (a cipher "none" blob is the base64 of its JSON).
pushed_with() {
  curl -sS "$ENDPOINT/_test/pushed" |
    jq --arg text "$1" '[.messages[] | select((.envelope.blob | @base64d | fromjson | .body? // "") == $text)] | length'
}

# --- a push in the middle of a paged round, through the engine and the real storage driver --------------------
# After the next round every server sequence up to the cursor has a row (sync_messages or sync_quarantine), no
# sequence has two, and the message pushed from here is in the local history once and on the server once.

_db() { bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; agmsg_db_path testteam' _ "$SCRIPTS"; }
_cursor() { sqlite3 "$(_db)" "SELECT transport_cursor FROM sync_bindings;" | tr -d '\r' | head -1; }

# The sequences up to the cursor that have no row in sync_messages or sync_quarantine, comma separated.
_missing() {
  sqlite3 "$(_db)" "
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<$(_cursor))
    SELECT COALESCE(group_concat(i),'') FROM n
     WHERE NOT EXISTS(SELECT 1 FROM sync_messages m WHERE CAST(m.server_seq AS INTEGER)=n.i)
       AND NOT EXISTS(SELECT 1 FROM sync_quarantine q WHERE CAST(q.server_seq AS INTEGER)=n.i);" | tr -d '\r'
}
# The sequences of roster records (member announcements), which the roster driver applies and no message table holds.
_roster_seqs() {
  { curl -sS "$ENDPOINT/_test/pushed" |
      jq -r '.messages[] | select((.envelope.blob | @base64d | fromjson | has("kind"))) | .server_seq'
    curl -sS "$ENDPOINT/_test/injected-roster" | jq -r '.seqs[]'; } | sort -n | paste -sd, -
}
# Every roster record of the stream, the ones this computer pushed and the ones it read from others, is a
# roster_synced record in the team's roster journal, and has no row in either message table.
_roster_journal_has_all() {
  local seq
  for seq in $(_roster_seqs | tr ',' ' '); do
    jq -e --arg s "$seq" 'select(.type=="roster_synced" and .server_seq==$s)' "$TEST_SKILL_DIR/teams/testteam/roster.jsonl" >/dev/null || {
      echo "no roster_synced record for $seq" >&2; return 1; }
  done
}
# Duplicates, in the union of sync_messages and sync_quarantine: one sequence naming two wire ids, one wire id on
# two sequences (the same (sequence, wire id) pair in both tables is the normal pair of an imported message and is
# counted once), then a sequence held twice within sync_messages itself.
_twice() {
  sqlite3 "$(_db)" "
    WITH pairs AS (SELECT CAST(server_seq AS INTEGER) s, wire_id w FROM sync_messages WHERE server_seq IS NOT NULL
                   UNION SELECT CAST(server_seq AS INTEGER), wire_id FROM sync_quarantine)
    SELECT (SELECT COUNT(*) FROM (SELECT s FROM pairs GROUP BY s HAVING COUNT(*)>1))
         + (SELECT COUNT(*) FROM (SELECT w FROM pairs GROUP BY w HAVING COUNT(*)>1));
    SELECT COALESCE(SUM(c-1),0) FROM (SELECT COUNT(*) c FROM sync_messages
      WHERE server_seq IS NOT NULL GROUP BY server_seq HAVING COUNT(*)>1);" | tr -d '\r' | tr '\n' ' '
}
# The newest sequence the server holds: what clients pushed plus what the fixture stored for other computers.
_server_head() {
  echo $(( $(curl -sS "$ENDPOINT/_test/pushed" | jq '.messages | length') + $(curl -sS "$ENDPOINT/_test/injected-roster" | jq '.injected') ))
}
# How many times a text is in the local history of the team.
_history_count() {
  bash -c 'source "$1/lib/storage.sh"; agmsg_storage_load; storage_history testteam' _ "$SCRIPTS" |
    jq -s --arg t "$1" '[.[] | select(.body == $t)] | length'
}
_complete() {
  # The cursor has read to the end of the server's stream: the backlog, the own copy of the push, everything.
  [ "$(_cursor)" -eq "$(_server_head)" ] || { echo "cursor $(_cursor), server head $(_server_head)" >&2; return 1; }
  _roster_journal_has_all
  # Within sync_messages no sequence and no wire id is held twice (a sequence may be in sync_quarantine as well:
  # that is the normal pair of an imported message, not a second copy).
  # A sequence with no row must be a roster record (those the roster driver applies, and that this computer pushed
  # itself, have no message row); every other sequence up to the cursor has one.
  local seq roster=",$(_roster_seqs),"
  for seq in $(_missing | tr ',' ' '); do
    case "$roster" in *",$seq,"*) ;; *) echo "no row for $seq, which is not a roster record (roster: $roster; cursor $(_cursor))" >&2; return 1 ;; esac
  done
  [ "$(_twice)" = "0 0 " ]
}

@test "paged round with a push in the middle: the acknowledgement arrives" {
  fetch_team
  # A roster record (a member joined) sits in the middle of the pages, at the 120th place.
  curl -sS "$ENDPOINT/_test/inject?count=250&body=first&roster_at=119" >/dev/null
  bash "$SCRIPTS/send.sh" testteam bob carol "mine A" --force >/dev/null || true
  run bash "$SCRIPTS/remote.sh" fetch --bound 30 testteam
  run bash "$SCRIPTS/remote.sh" fetch --bound 30 testteam
  [ "$status" -eq 0 ]
  [ "$(_cursor)" -ge 251 ]
  _complete
  [ "$(pushed_with 'mine A')" -eq 1 ]
  [ "$(_history_count 'mine A')" -eq 1 ]
  [ "$(sqlite3 "$(_db)" "SELECT COUNT(*) FROM sync_messages WHERE direction='push' AND server_seq IS NULL;" | tr -d '\r')" -eq 0 ]
}

@test "paged round with a push in the middle: the acknowledgement is lost, the message is stored once and every sequence has a row" {
  fetch_team
  curl -sS "$ENDPOINT/_test/inject?count=250&body=first&roster_at=119" >/dev/null
  # send on a fetch team runs a bounded round (pull, then push) itself: the knob goes in first. The engine retries a
  # cut connection, so the reply is lost on every try of that round (count 6), not on the first alone.
  curl -sS "$ENDPOINT/_test/push-drop-reply?count=6" >/dev/null
  bash "$SCRIPTS/send.sh" testteam bob carol "mine B" --force >/dev/null || true
  [ "$(pushed_with 'mine B')" -eq 1 ]
  # The server stored it and the reply was lost: the rows of that push have no sequence yet.
  [ "$(sqlite3 "$(_db)" "SELECT COUNT(*) FROM sync_messages WHERE direction='push' AND server_seq IS NULL;" | tr -d '\r')" -ge 1 ]
  run bash "$SCRIPTS/remote.sh" fetch --bound 30 testteam
  run bash "$SCRIPTS/remote.sh" fetch --bound 30 testteam
  [ "$status" -eq 0 ]
  _complete
  [ "$(pushed_with 'mine B')" -eq 1 ]
  [ "$(_history_count 'mine B')" -eq 1 ]
  [ "$(sqlite3 "$(_db)" "SELECT COUNT(*) FROM sync_messages WHERE direction='push' AND server_seq IS NULL;" | tr -d '\r')" -eq 0 ]
}

@test "paged round with a push in the middle: another computer's message stored between the last page and the push" {
  fetch_team
  curl -sS "$ENDPOINT/_test/inject?count=250&body=first&roster_at=119" >/dev/null
  # The round of the send reads the 250 first, then pushes; two messages of another computer land in between.
  curl -sS "$ENDPOINT/_test/inject-on-next-push?count=2&body=between" >/dev/null
  bash "$SCRIPTS/send.sh" testteam bob carol "mine C" --force >/dev/null || true
  run bash "$SCRIPTS/remote.sh" fetch --bound 30 testteam
  [ "$status" -eq 0 ]
  _complete
  [ "$(pushed_with 'mine C')" -eq 1 ]
  [ "$(_history_count 'mine C')" -eq 1 ]
  [ "$(_history_count 'between 0')" -eq 1 ]
  [ "$(_history_count 'between 1')" -eq 1 ]
  # The two messages stored between the last page and the push were read by the next round, once each.
  [ "$(sqlite3 "$(_db)" "SELECT COUNT(*) FROM sync_messages WHERE direction='pull';" | tr -d '\r')" -eq 251 ]
}

@test "remote fetch: one round trip sends what is queued and says so" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam alice bob "queued before the fetch" --force >/dev/null || true
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  grep -qF "Fetched team 'testteam'" <<<"$output"
  [ "$(pushed_count)" -ge 1 ]
  # Nothing is left behind: no lock file, no engine.
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-sync.testteam.pid" ]
}

@test "remote fetch: a real 413 over_capacity from the server records the refusal (not a hand-written record) and the next round clears it" {
  fetch_team
  # Arms the next 3 POST /v1/messages (no restart, no re-registration: the
  # same live server, so this is the real client round trip against a real
  # refusal, not a fixture that hand-writes the client's own refusal file).
  curl -sS "$ENDPOINT/_test/push-fail-next?count=3&status=413&code=over_capacity&message=$(
    node -e 'process.stdout.write(encodeURIComponent("Free allows 100 messages; delete some or upgrade."))'
  )" >/dev/null
  # send.sh's OWN bounded round trip (a fetch-mode team never waits on an
  # engine) is what hits the refusal here, not a separate `fetch` call --
  # the same real `once` path send/inbox already run in the ordinary case.
  run bash "$SCRIPTS/send.sh" testteam alice bob "queued before the fetch" --force
  [ "$status" -eq 0 ]
  grep -qF 'Free allows 100 messages; delete some or upgrade.' <<<"$output"
  local refusal="$TEST_SKILL_DIR/run/remote-sync.testteam.refusal.json"
  [ -f "$refusal" ]
  grep -qF '"code":"over_capacity"' "$refusal"
  grep -qF 'Free allows 100 messages; delete some or upgrade.' "$refusal"
  run bash "$SCRIPTS/send.sh" testteam alice bob "another message, still queued"
  grep -qF 'Free allows 100 messages; delete some or upgrade.' <<<"$output"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  grep -qF 'Free allows 100 messages; delete some or upgrade.' <<<"$output"
  # Space frees: 3 refusals were armed and the send/send/inbox rounds above
  # spent all 3 (each is its own real round trip on a fetch-mode team), so
  # this 4th round is the one that lands.
  run bash "$SCRIPTS/send.sh" testteam alice bob "sent normally now" --json
  grep -qF '"on_server":true' <<<"$output"
  [ ! -f "$refusal" ]
}

@test "remote fetch: on a server that lists roster-snapshot the round trip checks the snapshot and says nothing when it is current" {
  MOCK_TEAM_FEATURES="roster-snapshot"
  restart_mock_server
  fetch_team
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  grep -qF "Fetched team 'testteam'" <<<"$output"
  [ "${output#*"could not be checked"}" = "$output" ]
}

@test "remote fetch: a team that syncs continuously is refused with the way out" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 2 ]
  grep -qF "syncs continuously (engine mode)" <<<"$output"
  grep -qF "remote.sh sync-mode testteam fetch" <<<"$output"
}

@test "remote fetch: a busy lock is stated and exits 75; a gone holder, or a pid some other command now owns, is stale and replaced" {
  fetch_team
  hold_fetch_lock
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 75 ]
  grep -qF "a fetch of team 'testteam' is already running; it will deliver what arrives" <<<"$output"
  grep -qF "This is not an error" <<<"$output"
  [ "$(pushed_count)" -eq 0 ]
  # The busy answer leaves the holder's lock alone.
  grep -qF '"token":"held"' "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  release_holder
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]

  # A live pid whose command line is not a fetch of this team (a reused pid) is stale.
  printf 'sleep 30\n' > "$BATS_TEST_TMPDIR/decoy/other.sh"
  bash "$BATS_TEST_TMPDIR/decoy/other.sh" &
  local other=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"reused","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    "$other" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  signal_ours TERM "$other" "$BATS_TEST_TMPDIR/decoy/other.sh"
  wait "$other" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
}

@test "remote fetch: a lock file that is empty or not JSON has no live holder and is replaced, never kept as busy" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run"
  : > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  printf 'not json at all\n' > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
  # The lock is never visible half written: it is linked into place whole.
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.$$.tmp" ]
}

@test "remote fetch: a lock path that is a directory, or a symlink to one, is refused with a reason and nothing is linked inside it" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run"
  mkdir "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 1 ]
  grep -qF "is not a regular file" <<<"$output"
  [ -z "$(ls -A "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock")" ]
  rmdir "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  mkdir "$BATS_TEST_TMPDIR/elsewhere"
  ln -s "$BATS_TEST_TMPDIR/elsewhere" "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 1 ]
  grep -qF "is not a regular file" <<<"$output"
  [ -z "$(ls -A "$BATS_TEST_TMPDIR/elsewhere")" ]
}

@test "remote fetch: the takeover of a stale lock is refused when another taker holds the takeover directory, and a stale one is cleared" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '{"format":1,"team":"testteam","pid":999999,"token":"old","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  mkdir "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 75 ]
  grep -qF "is being started by another command" <<<"$output"
  grep -qF '"token":"old"' "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  # A takeover directory older than 30 s is itself stale.
  touch -t 202601010000 "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover" ]
}

@test "remote fetch: a mkdir that reports success for an existing directory does not let a second taker through the take-over" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run" "$BATS_TEST_TMPDIR/lying-bin"
  printf '{"format":1,"team":"testteam","pid":999999,"token":"old","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  # another taker is inside the take-over: its directory and its marker
  mkdir "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover"
  : > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover/.owner"
  # a mkdir that says yes to a directory that is already there (uutils, racing callers)
  printf '#!/bin/bash\nexec %q -p "$@"\n' "$(command -v mkdir)" > "$BATS_TEST_TMPDIR/lying-bin/mkdir"
  chmod +x "$BATS_TEST_TMPDIR/lying-bin/mkdir"
  PATH="$BATS_TEST_TMPDIR/lying-bin:$PATH" run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 75 ]
  grep -qF "is being started by another command" <<<"$output"
  grep -qF '"token":"old"' "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
}

@test "remote fetch: a take-over directory left without its marker is cleared once it is old, and the stale lock is then replaced" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '{"format":1,"team":"testteam","pid":999999,"token":"old","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  mkdir "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover"
  : > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover/.owner"
  touch -t 202601010000 "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover"
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock.takeover" ]
}

@test "remote fetch: when agmsgd's own background fetch holds the team, wait for it and report what it received" {
  fetch_team
  mkdir -p "$BATS_TEST_TMPDIR/decoy" "$TEST_SKILL_DIR/run"
  printf 'sleep 2\n' > "$BATS_TEST_TMPDIR/decoy/remote.sh"
  bash "$BATS_TEST_TMPDIR/decoy/remote.sh" fetch --bound 10 testteam &
  HOLDER=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"held","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam","by":"agmsgd"}\n' \
    "$HOLDER" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  printf '{"last_success_at":"2026-12-01T00:00:00Z"}\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  ( while kill -0 "$HOLDER" 2>/dev/null; do sleep 0.2; done; printf '{"last_success_at":"2026-12-01T00:00:05Z"}\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
    printf '{"event":"fetch.summary","sent":0,"queued":0,"pulled":3}\n' >> "$TEST_SKILL_DIR/run/remote-sync.testteam.log" ) &
  run bash "$SCRIPTS/remote.sh" fetch testteam --bound 20
  [ "$status" -eq 0 ]
  grep -qF "Fetched team 'testteam' by the background round trip just now: received 3 message(s)" <<<"$output"
  wait "$HOLDER" 2>/dev/null || true
}

@test "remote fetch: agmsgd's background fetch that ends without a success is the not-an-error busy answer, exit 75" {
  fetch_team
  mkdir -p "$BATS_TEST_TMPDIR/decoy" "$TEST_SKILL_DIR/run"
  printf 'sleep 1\n' > "$BATS_TEST_TMPDIR/decoy/remote.sh"
  bash "$BATS_TEST_TMPDIR/decoy/remote.sh" fetch --bound 10 testteam &
  HOLDER=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"held","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam","by":"agmsgd"}\n' \
    "$HOLDER" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  run bash "$SCRIPTS/remote.sh" fetch testteam --bound 20
  [ "$status" -eq 75 ]
  grep -qF "is already running; it will deliver what arrives" <<<"$output"
  wait "$HOLDER" 2>/dev/null || true
}

@test "remote fetch: two at once run one round trip and the other says busy" {
  fetch_team
  mock_signal STOP
  bash "$SCRIPTS/remote.sh" fetch testteam --bound 6 >"$BATS_TEST_TMPDIR/first.out" 2>&1 &
  local first=$!
  wait_for_file_contains "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" 'token'
  run bash "$SCRIPTS/remote.sh" fetch testteam --bound 2
  local second_status=$status
  mock_signal CONT
  wait "$first" || true
  [ "$second_status" -eq 75 ]
  grep -qF "a fetch of team 'testteam' is already running; it will deliver what arrives" <<<"$output"
  grep -qF "This is not an error" <<<"$output"
  # The first one's lock is gone once it finishes.
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
}

@test "remote fetch: a TERM ends it with 143, no 'No such file' from the files it removed, and frees the lock" {
  fetch_team
  mock_signal STOP
  bash "$SCRIPTS/remote.sh" fetch testteam --bound 20 >"$BATS_TEST_TMPDIR/term.out" 2>&1 &
  local fetch_pid=$!
  wait_for_file_contains "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" 'token'
  signal_ours TERM "$fetch_pid" "$SCRIPTS/remote.sh" " fetch " || { mock_signal CONT; return 1; }
  mock_signal CONT
  local rc=0
  wait "$fetch_pid" || rc=$?
  [ "$rc" -eq 143 ]
  if grep -q "No such file" "$BATS_TEST_TMPDIR/term.out"; then return 1; fi
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
  # and the next fetch is fine
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -eq 0 ]
}

@test "send on a fetch team says on the server only when the server acknowledged it" {
  fetch_team
  run bash "$SCRIPTS/send.sh" testteam alice bob "to the server"
  [ "$status" -eq 0 ]
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  [ "$(pushed_with "to the server")" -eq 1 ]
}

@test "send on a fetch team says queued, with the reason, when the server cannot be reached" {
  fetch_team
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/send.sh" testteam alice bob "while the server is down"
  [ "$status" -eq 0 ]
  grep -qF "Stored for bob in team testteam: queued on this machine, not sent yet:" <<<"$output"
  [ "${output#*"(on the server)"}" = "$output" ]
  # The message is stored here and nothing was lost.
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_history testteam | grep -qF "while the server is down"
  # No address in the reason.
  [ "${output#*"agsy_"}" = "$output" ]
}

@test "send on a fetch team says on the server when the server took it, even if a later step of the round trip failed" {
  fetch_team
  curl -sS "$ENDPOINT/_test/fail-next?route=read-state" >/dev/null
  run bash "$SCRIPTS/send.sh" testteam alice bob "taken, then a later step failed"
  [ "$status" -eq 0 ]
  [ "$(pushed_with "taken, then a later step failed")" -eq 1 ]
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  refute grep -qF "queued on this machine" <<<"$output"
}

@test "send on a fetch team says unknown, not on the server, when its own acknowledgement cannot be read" {
  fetch_team
  _fail_ack_lookup_shim
  PATH="$BATS_TEST_TMPDIR/shim:$PATH" run bash "$SCRIPTS/send.sh" testteam alice bob "ack unreadable"
  [ "$status" -eq 0 ]
  [ "$(pushed_with "ack unreadable")" -eq 1 ]
  grep -qF "whether the server has it is unknown" <<<"$output"
  refute grep -qF "(on the server)" <<<"$output"
}

@test "send --json on a fetch team: true when the server took it, false when queued, null when the record cannot be read" {
  fetch_team
  run bash -c 'bash "$1/send.sh" testteam alice bob "json to the server" --json 2>"$2"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/e1"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  [ "$(printf '%s' "$output" | jq -c .on_server)" = true ]
  [ "$(printf '%s' "$output" | jq -r .id)" = "$(bash "$SCRIPTS/api.sh" get teams testteam messages --limit 1 | jq -r .id)" ]
  grep -qF "Sent to bob in team testteam (on the server)" "$BATS_TEST_TMPDIR/e1"
  # The answer a later lookup gives is the same.
  [ "$(bash "$SCRIPTS/api.sh" get teams testteam messages "$(printf '%s' "$output" | jq -r .id)" | jq -c .on_server)" = true ]
  _fail_ack_lookup_shim
  PATH="$BATS_TEST_TMPDIR/shim:$PATH" run bash -c 'bash "$1/send.sh" testteam alice bob "json ack unreadable" --json 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -c .on_server)" = null ]
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash -c 'bash "$1/send.sh" testteam alice bob "json while the server is down" --json 2>/dev/null' _ "$SCRIPTS"
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -c .on_server)" = false ]
}

_dot_backup_fixture() {
  mkdir -p "$TEST_SKILL_DIR/run"
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  printf '#!/bin/bash\necho "$*" >> "%s/dots-wake.calls"\n' "$BATS_TEST_TMPDIR" > "$SCRIPTS/dots-wake.sh"
  rm -f "$BATS_TEST_TMPDIR/dots-wake.calls"
}

_fail_ack_lookup_shim() {
  local real; real="$(command -v sqlite3)"
  mkdir -p "$BATS_TEST_TMPDIR/shim"
  cat > "$BATS_TEST_TMPDIR/shim/sqlite3" <<SHIM
#!/bin/bash
for a in "\$@"; do case "\$a" in *"direction='push' AND server_seq IS NOT NULL"*) exit 1 ;; esac; done
exec "$real" "\$@"
SHIM
  chmod +x "$BATS_TEST_TMPDIR/shim/sqlite3"
}

# --- deliver: an always-on host asks agmsgd to bring the one id up -------------------------

_ack_seq_shim() {   # a sqlite3 whose server-sequence lookup (deliver's) fails
  local real; real="$(command -v sqlite3)"
  mkdir -p "$BATS_TEST_TMPDIR/shim"
  cat > "$BATS_TEST_TMPDIR/shim/sqlite3" <<SHIM
#!/bin/bash
for a in "\$@"; do case "\$a" in *"MAX(CAST(server_seq"*) exit 1 ;; esac; done
exec "$real" "\$@"
SHIM
  chmod +x "$BATS_TEST_TMPDIR/shim/sqlite3"
}

_stored_id() {   # the id of the newest stored message
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_sync_message_server_seq testteam "$1"
}

_send_stored() {   # store one message without any round trip; prints its id
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_send testteam alice bob "$1"
}

# A stand-in for the client: answers with the canned line and exit code, and logs each call.
_agent_stub() {   # <exit code> [answer line template with @ID@]
  cat > "$SCRIPTS/internal/agent-request.mjs" <<STUB
import { appendFileSync } from "node:fs";
appendFileSync("$BATS_TEST_TMPDIR/agent.calls", process.argv.slice(2).join(" ") + "\\n");
const m = JSON.parse(process.argv[4]);
const line = ${2:-"''"}.replace("@ID@", m.id);
if (line) process.stdout.write(line + "\\n");
process.exit($1);
STUB
  rm -f "$BATS_TEST_TMPDIR/agent.calls"
}

@test "deliver: the id's own server sequence is delivered, and a retry of the same id finds it without a second round trip" {
  fetch_team
  local id; id="$(_send_stored "deliver me")"
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 10
  [ "$status" -eq 0 ]
  [ "${output#'{"type":"delivered","id":"'"$id"'","server_seq":'}" != "$output" ]
  [ "$(pushed_with "deliver me")" -eq 1 ]
  # The answer is lost; the server goes away; the same id is asked again.
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 10
  [ "${output#'{"type":"delivered","id":"'"$id"'","server_seq":'}" != "$output" ]
}

@test "deliver: queued with the reason, no address, when the server cannot be reached; the message stays stored" {
  fetch_team
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  local id; id="$(_send_stored "server is down")"
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 5
  [ "$status" -eq 0 ]
  [ "${output#'{"type":"queued","id":"'"$id"'","reason":"'}" != "$output" ]
  [ "${output#*agsy_}" = "$output" ]
  [ "$(_stored_id "$id")" = none ]
}

@test "deliver: unknown, never delivered, when the record of the id cannot be read or the id is not valid" {
  fetch_team
  # One round trip first, so the store has its sync table; then the server goes away.
  run bash "$SCRIPTS/remote.sh" fetch testteam
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  local id; id="$(_send_stored "unreadable")"
  _ack_seq_shim
  PATH="$BATS_TEST_TMPDIR/shim:$PATH" run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 5
  [ "${output#'{"type":"unknown","id":"'"$id"'"'}" != "$output" ]
  [ "$(_stored_id "$id")" = none ]
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "not an id" 5
  [ "${output#'{"type":"unknown"'}" != "$output" ]
}

@test "deliver: an encrypted team brings its own id up like a plain one" {
  skip_if_no_age
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" --sync fetch --e2ee testteam
  [ "$status" -eq 0 ]
  local before; before="$(pushed_count)"
  local id; id="$(_send_stored "sealed message")"
  run bash "$SCRIPTS/internal/deliver-one.sh" testteam "$id" 10
  [ "${output#'{"type":"delivered","id":"'"$id"'","server_seq":'}" != "$output" ]
  [ "$(pushed_count)" -gt "$before" ]
}

@test "send on an always-on host: agmsgd's delivered answer is what says on the server" {
  fetch_team
  _dot_backup_fixture
  _agent_stub 0 "'{\"type\":\"delivered\",\"id\":\"@ID@\",\"server_seq\":7}'"
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/send.sh" testteam alice bob "through agmsgd"
  [ "$status" -eq 0 ]
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  [ "$(grep -c deliver "$BATS_TEST_TMPDIR/agent.calls")" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/dots-wake.calls" ]
}

@test "send on an always-on host: queued and unknown answers keep today's sentences and run no second round trip" {
  fetch_team
  _dot_backup_fixture
  _agent_stub 0 "'{\"type\":\"queued\",\"id\":\"@ID@\",\"reason\":\"server unreachable\"}'"
  run bash "$SCRIPTS/send.sh" testteam alice bob "agmsgd says queued"
  grep -qF "Stored for bob in team testteam: queued on this machine, not sent yet: server unreachable" <<<"$output"
  [ "$(pushed_with "agmsgd says queued")" -eq 0 ]
  _agent_stub 0 "'{\"type\":\"unknown\",\"id\":\"@ID@\",\"reason\":\"x\"}'"
  # An unknown answer is settled by this machine's own record of the id: unreadable stays unknown.
  run bash "$SCRIPTS/remote.sh" fetch testteam   # the store gets its sync table
  _fail_ack_lookup_shim
  PATH="$BATS_TEST_TMPDIR/shim:$PATH" run bash "$SCRIPTS/send.sh" testteam alice bob "agmsgd says unknown"
  grep -qF "whether the server has it is unknown" <<<"$output"
  refute grep -qF "(on the server)" <<<"$output"
  [ "$(pushed_with "agmsgd says unknown")" -eq 0 ]
  # Readable and not acknowledged: queued, with agmsgd's reason, no second round trip.
  run bash "$SCRIPTS/send.sh" testteam alice bob "agmsgd unknown, not on server"
  grep -qF "queued on this machine, not sent yet: x" <<<"$output"
  [ "$(pushed_with "agmsgd unknown, not on server")" -eq 0 ]
}

@test "send on an always-on host: an old agmsgd, none running, or an answer for another id runs today's round trip" {
  fetch_team
  _dot_backup_fixture
  local code line
  for code in 10 11; do
    _agent_stub "$code"
    run bash "$SCRIPTS/send.sh" testteam alice bob "fallback $code"
    grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
    [ "$(pushed_with "fallback $code")" -eq 1 ]
  done
  _agent_stub 0 "'{\"type\":\"delivered\",\"id\":\"deadbeef\",\"server_seq\":1}'"
  run bash "$SCRIPTS/send.sh" testteam alice bob "other id"
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  [ "$(pushed_with "other id")" -eq 1 ]
}

@test "send on an always-on host: a lost answer for an id the server already took starts no round trip" {
  fetch_team
  _dot_backup_fixture
  # The stand-in takes the message to the server itself, then loses its answer (exit 11).
  cat > "$SCRIPTS/internal/agent-request.mjs" <<STUB
import { execFileSync } from "node:child_process";
const m = JSON.parse(process.argv[4]);
execFileSync("bash", ["$SCRIPTS/internal/deliver-one.sh", m.team, m.id, "10"]);
process.exit(11);
STUB
  # Any round trip started after that would call remote.sh fetch: make that visible.
  mv "$SCRIPTS/remote.sh" "$SCRIPTS/remote.real.sh"
  printf '#!/bin/bash\necho "$*" >> "%s/rounds.log"\nexec bash "%s/remote.real.sh" "$@"\n' "$BATS_TEST_TMPDIR" "$SCRIPTS" > "$SCRIPTS/remote.sh"
  run bash "$SCRIPTS/send.sh" testteam alice bob "answer lost"
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  [ "$(grep -c fetch "$BATS_TEST_TMPDIR/rounds.log")" -eq 1 ]
}

@test "send on a PC never asks agmsgd to deliver" {
  fetch_team
  _agent_stub 0 "'{\"type\":\"delivered\",\"id\":\"@ID@\",\"server_seq\":7}'"
  run bash "$SCRIPTS/send.sh" testteam alice bob "pc send"
  grep -qF "Sent to bob in team testteam (on the server)" <<<"$output"
  [ "$(pushed_with "pc send")" -eq 1 ]
  [ ! -e "$BATS_TEST_TMPDIR/agent.calls" ]
}

@test "send on a Dot asks for a backup when the state is unknown or queued, and not when it is on the server" {
  fetch_team
  _dot_backup_fixture
  run bash "$SCRIPTS/send.sh" testteam alice bob "dot confirmed"
  [ "$status" -eq 0 ]
  grep -qF "(on the server)" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/dots-wake.calls" ]

  _fail_ack_lookup_shim
  PATH="$BATS_TEST_TMPDIR/shim:$PATH" run bash "$SCRIPTS/send.sh" testteam alice bob "dot unknown"
  [ "$status" -eq 0 ]
  grep -qF "whether the server has it is unknown" <<<"$output"
  grep -qx -- "--after-change" "$BATS_TEST_TMPDIR/dots-wake.calls"

  rm -f "$BATS_TEST_TMPDIR/dots-wake.calls"
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/send.sh" testteam alice bob "dot queued"
  [ "$status" -eq 0 ]
  grep -qF "queued on this machine, not sent yet:" <<<"$output"
  grep -qx -- "--after-change" "$BATS_TEST_TMPDIR/dots-wake.calls"
}

@test "send on a fetch team does not take agmsgd's background 'nothing queued' as its own acknowledgement" {
  # The background round trip counted nothing unsent before this message was stored,
  # then finished while this send waited for its lock: the message is still only here.
  fetch_team
  mkdir -p "$BATS_TEST_TMPDIR/decoy" "$TEST_SKILL_DIR/run"
  printf 'sleep 2\n' > "$BATS_TEST_TMPDIR/decoy/remote.sh"
  bash "$BATS_TEST_TMPDIR/decoy/remote.sh" fetch --bound 10 testteam &
  HOLDER=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"held","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam","by":"agmsgd"}\n' \
    "$HOLDER" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  printf '{"last_success_at":"2026-12-01T00:00:00Z"}\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
  ( while kill -0 "$HOLDER" 2>/dev/null; do sleep 0.2; done; printf '{"last_success_at":"2026-12-01T00:00:05Z"}\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
    printf '{"event":"fetch.summary","sent":0,"queued":0,"pulled":0}\n' >> "$TEST_SKILL_DIR/run/remote-sync.testteam.log" ) &
  AGMSG_SEND_FETCH_SECONDS=20 run bash "$SCRIPTS/send.sh" testteam alice bob "stored after the background count"
  wait "$HOLDER" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "$(pushed_with "stored after the background count")" -eq 0 ]
  grep -qF "Stored for bob in team testteam: queued on this machine, not sent yet:" <<<"$output"
  refute grep -qF "(on the server)" <<<"$output"
}

@test "send on a fetch team is queued, not sent, while another fetch holds the team" {
  fetch_team
  hold_fetch_lock
  AGMSG_SEND_FETCH_SECONDS=2 run bash "$SCRIPTS/send.sh" testteam alice bob "behind a busy fetch"
  release_holder
  [ "$status" -eq 0 ]
  grep -qF "queued on this machine, not sent yet: another fetch of this team is running" <<<"$output"
  [ "${output#*"(on the server)"}" = "$output" ]
}

@test "send on a fetch team waits for a running fetch that ends within its bound, then sends" {
  fetch_team
  mkdir -p "$BATS_TEST_TMPDIR/decoy" "$TEST_SKILL_DIR/run"
  printf 'sleep 2\n' > "$BATS_TEST_TMPDIR/decoy/remote.sh"
  bash "$BATS_TEST_TMPDIR/decoy/remote.sh" fetch --bound 10 testteam &
  HOLDER=$!
  printf '{"format":1,"team":"testteam","pid":%s,"token":"held","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    "$HOLDER" > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  AGMSG_SEND_FETCH_SECONDS=8 run bash "$SCRIPTS/send.sh" testteam alice bob "after the other fetch"
  wait "$HOLDER" 2>/dev/null || true
  [ "$status" -eq 0 ]
  grep -qF "(on the server)" <<<"$output"
  [ "$(pushed_with "after the other fetch")" -eq 1 ]
}

@test "send on a fetch team does not wait on a lock whose holder is gone" {
  fetch_team
  mkdir -p "$TEST_SKILL_DIR/run"
  printf '{"format":1,"team":"testteam","pid":999999,"token":"stale","host":"x","started_at":"2026-12-01T00:00:00Z","command":"remote.sh fetch testteam"}\n' \
    > "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock"
  SECONDS=0
  AGMSG_SEND_FETCH_SECONDS=8 run bash "$SCRIPTS/send.sh" testteam alice bob "past a stale lock"
  [ "$status" -eq 0 ]
  grep -qF "(on the server)" <<<"$output"
  [ "$SECONDS" -lt 6 ]
}

@test "inbox on a fetch team behind a busy fetch shows what it has with the stated line" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "already here" >/dev/null
  hold_fetch_lock
  AGMSG_INBOX_FETCH_SECONDS=2 run bash "$SCRIPTS/inbox.sh" testteam alice
  release_holder
  [ "$status" -eq 0 ]
  grep -qF "could not reach the server (another fetch of this team is running)" <<<"$output"
  grep -qF "already here" <<<"$output"
}

@test "inbox on a fetch team with nothing unread still says it could not reach the server" {
  fetch_team
  hold_fetch_lock
  AGMSG_INBOX_FETCH_SECONDS=2 run bash "$SCRIPTS/inbox.sh" testteam alice
  release_holder
  [ "$status" -eq 0 ]
  grep -qF "could not reach the server (another fetch of this team is running)" <<<"$output"
  # A check that did not finish never reads as "nothing new".
  grep -qF "I could not check for new messages" <<<"$output"
  refute grep -qF "No new messages." <<<"$output"
}

@test "inbox on a fetch team whose fetch timed out says it could not check, not that there are no new messages" {
  fetch_team
  mock_signal STOP
  AGMSG_INBOX_FETCH_SECONDS=1 run bash "$SCRIPTS/inbox.sh" testteam alice
  mock_signal CONT
  [ "$status" -eq 0 ]
  grep -qF "I could not check for new messages: could not reach the server (timed out after 1 s (bound 1 s))" <<<"$output"
  refute grep -qF "No new messages." <<<"$output"
}

# A slow read-state answer: the bound (4 s) ends the round and nothing more is asked of the server in that
# round. Wall time and the number of read-state requests are both counted. The time limit is 8 s: one wait
# of the bound plus a slow machine passes, two waits (4 s + 4 s, a second read-state or flush) do not.
read_state_posts() { curl -sS "$ENDPOINT/_test/read-state-posts" | jq '.posts | length'; }

@test "inbox on a fetch team with a slow read-state answer ends near its bound and asks the server only a few times" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "already here" >/dev/null
  curl -sS "$ENDPOINT/_test/read-state-delay?seconds=30" >/dev/null
  before="$(read_state_posts)"
  SECONDS=0
  AGMSG_INBOX_FETCH_SECONDS=4 run bash "$SCRIPTS/inbox.sh" testteam alice
  took=$SECONDS
  [ "$status" -eq 0 ]
  [ "$(( $(read_state_posts) - before ))" -le 1 ]
  grep -qF "already here" <<<"$output"
  # One bounded step, not two: the read mark was put off by the round, so no read-flush follows.
  [ "$took" -lt 8 ]
  grep -qF "read here, not confirmed to the sender yet (timed out after 4 s (bound 4 s))" <<<"$output"
  # An idle round after it: nothing new, the same bound.
  before="$(read_state_posts)"
  SECONDS=0
  AGMSG_INBOX_FETCH_SECONDS=4 run bash "$SCRIPTS/inbox.sh" testteam alice
  took=$SECONDS
  [ "$status" -eq 0 ]
  [ "$(( $(read_state_posts) - before ))" -le 1 ]
  [ "$took" -lt 8 ]
}

@test "inbox on a fetch team with mail still queued and a slow read-state answer also ends near its bound" {
  fetch_team
  curl -sS "$ENDPOINT/_test/push-fail-next?count=20&status=413&code=over_capacity&message=full" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice bob "stays queued" --force >/dev/null || true
  bash "$SCRIPTS/send.sh" testteam bob alice "already here" >/dev/null
  curl -sS "$ENDPOINT/_test/read-state-delay?seconds=30" >/dev/null
  SECONDS=0
  AGMSG_INBOX_FETCH_SECONDS=4 run bash "$SCRIPTS/inbox.sh" testteam alice
  took=$SECONDS
  [ "$status" -eq 0 ]
  grep -qF "already here" <<<"$output"
  [ "$took" -lt 8 ]
}

@test "inbox on a fetch team whose check finished and found nothing still says no new messages" {
  fetch_team
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "No new messages." <<<"$output"
  refute grep -qF "could not check" <<<"$output"
}

@test "inbox on a fetch team fetches first, and shows what it had with one line when the server is unreachable" {
  fetch_team
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  [ "${output#*"could not reach the server"}" = "$output" ]

  # A message for alice already on this machine, then the server goes away.
  bash "$SCRIPTS/send.sh" testteam bob alice "left here earlier" >/dev/null
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "could not reach the server" <<<"$output"
  grep -qE "showing what this machine had at [0-9]{4}-[0-9]{2}-[0-9]{2}T" <<<"$output"
  grep -qF "left here earlier" <<<"$output"
}

@test "inbox --quiet on a fetch team reads only what this machine has" {
  fetch_team
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "send and inbox on an engine team do not fetch" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/send.sh" testteam alice bob "engine team"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team testteam" ]
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "${output#*"could not reach the server"}" = "$output" ]
}

@test "inbox and send on a fetch team stop waiting at their bound when the server does not answer" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "held on this machine" >/dev/null
  # A stopped server accepts the connection and never answers.
  mock_signal STOP
  local started=$SECONDS
  AGMSG_INBOX_FETCH_SECONDS=1 run bash "$SCRIPTS/inbox.sh" testteam alice
  mock_signal CONT
  [ "$status" -eq 0 ]
  grep -qF "could not reach the server (timed out after 1 s (bound 1 s))" <<<"$output"
  grep -qF "held on this machine" <<<"$output"
  [ $((SECONDS - started)) -lt 10 ]

  mock_signal STOP
  started=$SECONDS
  AGMSG_SEND_FETCH_SECONDS=1 run bash "$SCRIPTS/send.sh" testteam alice bob "sent into a stopped server"
  mock_signal CONT
  [ "$status" -eq 0 ]
  grep -qF "queued on this machine, not sent yet: timed out after 1 s (bound 1 s)" <<<"$output"
  [ $((SECONDS - started)) -lt 10 ]
  # The lock a timed-out round trip held is gone.
  [ ! -e "$TEST_SKILL_DIR/run/remote-fetch.testteam.lock" ]
}

@test "a slow server: a terminal install keeps the short inbox bound and says it timed out; a host nobody waits at (dots) takes the longer one and completes" {
  fetch_team
  curl -sS "$ENDPOINT/_test/response-delay?value=2" >/dev/null
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  grep -qF "could not reach the server (timed out after 5 s (bound 5 s))" <<<"$output"
  printf 'dots\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/inbox.sh" testteam bob
  [ "$status" -eq 0 ]
  refute grep -qF "could not reach the server" <<<"$output"
  # the round trip's length is recorded and said
  run bash "$SCRIPTS/remote.sh" status testteam
  grep -qE 'last round trip took [0-9]+ s' <<<"$output"
}

@test "a fetch that cannot reach the server says why: the cause code follows 'fetch failed', never an address" {
  fetch_team
  kill "$MOCK_SERVER_PID"; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/remote.sh" fetch testteam
  [ "$status" -ne 0 ]
  grep -qF "fetch failed (ECONNREFUSED, connecting)" <<<"$output"
  refute grep -qF "$ENDPOINT" <<<"$output"
}


# Read marks reach the server as a member's read frontier in a read-state post. Prints
# how many members' frontiers in the LAST post are past everything an earlier post said.
read_frontiers_advanced_in_last_post() {
  curl -sS "$ENDPOINT/_test/read-state-posts" | jq '
    [.posts[] | select(. != null)] as $p
    | if ($p | length) < 2 then 0 else
        ($p[-1].updates // []) as $last
        | [$p[:-1][] | (.updates // [])[]] as $earlier
        | [$last[] | . as $u
            | select(($u.server_seq | tonumber) > ([$earlier[] | select(.member_id == $u.member_id) | (.server_seq | tonumber)] | max // -1))]
        | length
      end'
}

@test "inbox on a fetch team has sent the read mark to the server before it returns" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "for the read mark" >/dev/null
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "for the read mark" <<<"$output"
  refute grep -qF "not confirmed to the sender" <<<"$output"
  # Already on the server when the command returned, with no later fetch to carry it.
  [ "$(read_frontiers_advanced_in_last_post)" -ge 1 ]
}

@test "inbox on a fetch team says the read mark is not confirmed when the round that carries it fails" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "read while the server is away" >/dev/null
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "read while the server is away" <<<"$output"
  grep -qF "read here, not confirmed to the sender yet" <<<"$output"
}

@test "inbox on a fetch team with nothing unread runs one round, not two" {
  fetch_team
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  refute grep -qF "not confirmed" <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/read-state-posts" | jq '.posts | length')" -eq 1 ]
}

@test "inbox on a fetch team sends only the read marks after showing messages: no pull, no push, no roster" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "marks only" >/dev/null
  # Everything up to the first round of the inbox (it also pushed the message).
  bash "$SCRIPTS/remote.sh" fetch testteam >/dev/null
  local before; before="$(curl -sS "$ENDPOINT/_test/requests" | jq '.requests | length')"
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  grep -qF "marks only" <<<"$output"
  # What came after the inbox's own first round: the last requests are the flush.
  curl -sS "$ENDPOINT/_test/requests" | jq -r --argjson n "$before" '.requests[$n:] | join("\n")' > "$BATS_TEST_TMPDIR/inbox-requests"
  grep -qxF "POST /v1/read-state/sync" "$BATS_TEST_TMPDIR/inbox-requests"
  # After the inbox's own pull (GET /v1/messages) only read-state steps run (the first
  # round's own and the flush's, two POSTs): no second pull, no message push, no roster.
  local pulled_at; pulled_at="$(grep -nxF 'GET /v1/messages' "$BATS_TEST_TMPDIR/inbox-requests" | tail -1 | cut -d: -f1)"
  tail -n +"$((pulled_at + 1))" "$BATS_TEST_TMPDIR/inbox-requests" > "$BATS_TEST_TMPDIR/after-pull"
  refute grep -qE "/v1/messages|roster" "$BATS_TEST_TMPDIR/after-pull"
  [ "$(grep -cxF 'POST /v1/read-state/sync' "$BATS_TEST_TMPDIR/after-pull")" -eq 2 ]
}

@test "entry.sh on a fetch team reaches the read flush: the mark is on the server before it returns" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam bob alice "read through the entry" >/dev/null
  run bash "$SCRIPTS/entry.sh" testteam alice
  [ "$status" -eq 0 ]
  refute grep -qF "not confirmed to the sender" <<<"$output"
  [ "$(read_frontiers_advanced_in_last_post)" -ge 1 ]
}

# What a reader on another machine does when it shows a message: it posts its read frontier.
other_machine_reads_everything_for() {
  local member="$1" mid cur tid cfg="$TEST_SKILL_DIR/teams/testteam/config.json"
  mid="$(jq -r --arg m "$member" '.agents[$m].member_id' "$cfg")"
  tid="$(jq -r '.remote_binding.remote_team_id' "$cfg")"
  cur="$(curl -sS -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $tid" "$ENDPOINT/v1/capabilities" | jq -r '.current_seq')"
  curl -sS -X POST -H 'Content-Type: application/json' -H 'Agmsg-Protocol-Version: 1' -H "Agmsg-Team-ID: $tid" \
    -d "{\"updates\":[{\"member_id\":\"$mid\",\"server_seq\":\"$cur\",\"exact_wire_ids\":[]}],\"page_after\":null,\"page_limit\":1000}" \
    "$ENDPOINT/v1/read-state/sync" >/dev/null
}

@test "history on a fetch team shows a message the recipient read elsewhere as read, with no other command in between" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam alice bob "did bob read this" >/dev/null
  bash "$SCRIPTS/remote.sh" fetch testteam >/dev/null
  run bash "$SCRIPTS/history.sh" testteam
  grep -qE "● .*did bob read this" <<<"$output"
  other_machine_reads_everything_for bob
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qE "○ .*did bob read this" <<<"$output"
  refute grep -qF "could not be refreshed" <<<"$output"
}

@test "history on a fetch team shows ? and says the marks could not be refreshed when the server does not answer" {
  fetch_team
  bash "$SCRIPTS/send.sh" testteam alice bob "while the server is away" >/dev/null
  mock_signal TERM; wait "$MOCK_SERVER_PID" 2>/dev/null || true
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qE "\? .*while the server is away" <<<"$output"
  refute grep -qE "[●○] .*while the server is away" <<<"$output"
  grep -qF "the read marks could not be refreshed from the server" <<<"$output"
}

@test "history on a team that is not synced on demand does not touch the server" {
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  bash "$SCRIPTS/remote.sh" sync stop testteam >/dev/null
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice bob "engine team" >/dev/null
  local before; before="$(curl -sS "$ENDPOINT/_test/requests" | jq '.requests | length')"
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  grep -qE "● .*engine team" <<<"$output"
  [ "$(curl -sS "$ENDPOINT/_test/requests" | jq '.requests | length')" -eq "$before" ]
}
