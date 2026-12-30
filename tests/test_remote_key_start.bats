#!/usr/bin/env bats
#
# Repro: a message that waits on a machine during a key change.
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
# and the client makes keys with it). A machine without it skips them; the CI job
# that installs age runs them (it picks up every file that calls skip_if_no_age).
skip_if_no_age() {
  command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1 ||
    skip "age/age-keygen not installed"
}

ESCROW_FEATURES="device-approval,key-escrow"

# fault: P (cloned) holds epoch 1 and has a message waiting; Q (testteam) rotates;
# P's next cycle. Everything is printed to fd 3 for the reader; no assertion fails the run.
P_DIR() { echo "$BATS_TEST_TMPDIR/computer-P"; }
# P: another computer = its own connection root
P() { env AGMSG_SYNC_CONNECTION_DIR="$(P_DIR)" "$@"; }
stop_P() {
  local f="$(P_DIR)/run/remote-sync.cloned.pid"
  [ -f "$f" ] || return 0
  ours_engine "$(cat "$f")"; rm -f "$f"
}
rows() { curl -sS "$ENDPOINT/_test/pushed" | jq -r '.messages[] | "\(.server_seq // "-") \(.envelope.key_id)"'; }
evs() { echo "$1" | jq -rc 'select(.event=="push.posted" or .event=="pull.received" or .event=="pull.quarantined" or .event=="fatal" or .event=="push.blocked" or .event=="push.prepared") | [.event,.reason,.status,.server_seq,.message,.count,.after] | map(select(.!=null)) | join(" ")' 2>/dev/null || true; }


# fault A, measured. FA_MODE=fetch|full ; X is another connection root.
kinds_in_journal() { jq -rc 'select(.type=="key_rotated" or .type=="member_joined" or .type=="roster_synced") | [.type,(.server_seq // .seq // .sequence // "?"),(.epoch // "")] | join(" ")' "$1" 2>/dev/null | head -20; }
snap_seq() { curl -sS -H "Agmsg-Team-ID: $tid" "$ENDPOINT/v1/roster-snapshot" | jq -rc '[.sequence,.epoch] | @tsv'; }

@test "a computer approved earlier by another pull of the same team, pulling after a key change, is not left locked: it reads, and Q reads its sends" {
  skip_if_no_age
  FA_MODE=fetch; FA_KEYED=keyed; FA_WARM=1; FA_SNAP=on
  mkdir -p "$(P_DIR)"
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json" 2>/dev/null || true)"
  local feats="$ESCROW_FEATURES"
  local reqgrant=""
  [ "${FA_KEYED:-keyed}" = locked ] && reqgrant="MOCK_KEYS_REQUIRE_GRANT=1"
  local snapfeat="roster-snapshot"
  [ "${FA_SNAP:-on}" = off ] && snapfeat=""
  start_mock MOCK_FEATURES="$feats" MOCK_TEAM_FEATURES="$snapfeat" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1 $reqgrant
  [ -z "$reqgrant" ] || curl -sS "$ENDPOINT/_test/grant?ids=$tid" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  stop_engine testteam
  run bash "$SCRIPTS/key.sh" rotate testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  local i=0
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$i" -lt 60 ]; do
    i=$((i + 1))
    esout="$(bash "$SCRIPTS/remote.sh" escrow-sync testteam 2>&1 || true)"
    [ "$i" -le 2 ] && echo "## escrow-sync try $i: $(echo "$esout" | tail -3 | tr '\n' '|')" >&3
    read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  echo "## escrow-sync last: $(echo "$esout" | tail -3 | tr '\n' '|')" >&3
  echo "## escrow epoch_count on the server after Q's change: $(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count') (loops $i)" >&3
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  bash "$SCRIPTS/send.sh" testteam alice bob "after-change-from-Q" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice xan "to-xan-after-change" --force >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  echo "## server rows (seq key_id):" >&3; rows >&3
  echo "## Q key_rotated record: $(jq -c 'select(.type=="key_rotated") | del(.fingerprint)' "$TEST_SKILL_DIR/teams/testteam/roster.jsonl" 2>/dev/null | head -2)" >&3
  echo "## Q journal (type seq epoch):" >&3
  kinds_in_journal "$TEST_SKILL_DIR/teams/testteam/roster.jsonl" >&3
  echo "## snapshot the server holds (sequence epoch): $(snap_seq)" >&3
  echo "## Q key files: $(ls "$TEST_SKILL_DIR/run/remote-credentials/testteam/keys" 2>/dev/null | tr '\n' ' ')" >&3
  [ -z "$reqgrant" ] || curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  if [ "${FA_MODE:-fetch}" = fetch ]; then PULLOPT="--sync fetch"; else PULLOPT=""; fi
  if [ "${FA_WARM:-0}" = 1 ]; then
    # the machine is approved before this pull, so the key bundle is there from the first read
    run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" --sync fetch warmup
    echo "## X warm-up pull (approves the machine) status=$status: $(echo "$output" | tail -2 | tr '\n' '|' | cut -c1-200)" >&3
    P bash "$SCRIPTS/remote.sh" disconnect warmup >/dev/null 2>&1 || true
  fi
  run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" $PULLOPT cloned
  echo "## X pull ($PULLOPT) status=$status" >&3
  echo "$output" | sed 's/^/##   /' | head -30 >&3
  echo "## X key files after pull: $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  stop_P
  P bash "$SCRIPTS/join.sh" cloned xan claude-code /tmp/project-x >/dev/null 2>&1 || true
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  echo "## X first cycle: status=$status" >&3
  echo "$output" | jq -rc 'select(.event!=null) | select(.event|test("history|pull\\.|fatal|bootstrap|rotat|key")) | [.event,.reason,.status,.server_seq,.left_out,.count,.message] | map(select(.!=null)) | join(" ")' 2>/dev/null | head -25 >&3 || true
  echo "## X key files: $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  if [ "${FA_KEYED:-keyed}" = locked ]; then
    run bash "$SCRIPTS/key.sh" handoff testteam --out "$BATS_TEST_TMPDIR/handoff.json"
    echo "## handoff status=$status: $(echo "$output" | head -4 | cut -c1-160 | tr '\n' '|')" >&3
    dg="$(echo "$output" | sed -n 's/^Snapshot SHA-256: *//p' | head -1)"
    run P bash "$SCRIPTS/remote.sh" unlock cloned --bundle "$BATS_TEST_TMPDIR/handoff.json" --confirm-digest "$dg"
    echo "## X unlock by handoff: status=$status" >&3; echo "$output" | tail -4 | sed 's/^/##   /' >&3
  else
    run P bash "$SCRIPTS/remote.sh" escrow-install cloned
    echo "## X escrow-install: status=$status" >&3; echo "$output" | tail -3 | sed 's/^/##   /' >&3
  fi
  stop_P
  echo "## X key files after install: $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  echo "## X cycle with keys: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.left_out]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';')" >&3
  echo "## server rows BEFORE X sends (seq key_id):" >&3; rows >&3
  for n in 1 2 3; do
    P bash "$SCRIPTS/send.sh" cloned xan alice "from-X-$n" --force >/dev/null 2>&1 || true
    run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
    echo "## X send $n, cycle: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  done
  echo "## server rows AFTER X sent 3 (seq key_id):" >&3; rows >&3
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  echo "## Q after X sent: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';')" >&3
  echo "## X key_rotated record in X journal: $(jq -c 'select(.type=="key_rotated") | del(.fingerprint)' "$(P_DIR)/teams/cloned/roster.jsonl" 2>/dev/null | head -2)" >&3
  echo "## X journal (type seq epoch):" >&3; kinds_in_journal "$(P_DIR)/teams/cloned/roster.jsonl" >&3
  echo "## X holds Q's two messages (count of bodies in X history): $(P bash "$SCRIPTS/history.sh" cloned xan 2>/dev/null | grep -c 'after-change-from-Q\|from-X-after-start')" >&3
  echo "## X READS Q's message to xan (count of 'to-xan-after-change' in X inbox/history): $(P bash "$SCRIPTS/inbox.sh" cloned xan 2>/dev/null | grep -c 'to-xan-after-change') / $(P bash "$SCRIPTS/history.sh" cloned xan 2>/dev/null | grep -c 'to-xan-after-change')" >&3
  echo "## X history all: $(P bash "$SCRIPTS/history.sh" cloned xan 2>/dev/null | tr '\n' '|' | cut -c1-400)" >&3
  echo "## Q (alice) reads X's messages (of 3): $(bash "$SCRIPTS/inbox.sh" testteam alice 2>/dev/null | grep -c 'from-X-')" >&3
  # What the page promises: not locked, reads, and what it sends is read by Q.
  [ "$(P bash "$SCRIPTS/history.sh" cloned xan 2>/dev/null | grep -c 'to-xan-after-change')" -ge 1 ]
  [ "$(bash "$SCRIPTS/history.sh" testteam alice 2>/dev/null | grep -c 'from-X-')" -eq 3 ]
  [ "$(jq -rc 'select(.type=="key_rotated") | .epoch' "$(P_DIR)/teams/cloned/roster.jsonl" 2>/dev/null | head -n 1)" = 1 ]
}

@test "a computer that holds only the old key and pulls the team again after a key change does not send with the old key" {
  skip_if_no_age
  mkdir -p "$(P_DIR)"
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json" 2>/dev/null || true)"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl" MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_FEATURES="roster-snapshot" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  curl -sS "$ENDPOINT/_test/grant?ids=$tid" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  stop_engine testteam
  # P joins by a first pull (old key, granted)
  run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  echo "## P first pull status=$status: $(echo "$output" | tail -2 | tr '\n' '|' | cut -c1-200)" >&3
  stop_P
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  P bash "$SCRIPTS/join.sh" cloned xan claude-code /tmp/project-x >/dev/null 2>&1 || true
  echo "## P history rows after first pull+cycle: $(P bash "$SCRIPTS/history.sh" cloned xan 2>&1 | head -4 | cut -c1-160 | tr '\n' '|')" >&3
  echo "## P what the refusal sees (storage_history --limit 1): $(P bash -c ". \"$SCRIPTS/lib/storage.sh\"; storage_history cloned --limit 1" 2>&1 | cut -c1-220 | tr '\n' '|')" >&3
  echo "## P key files (old): $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  # Q changes the key; server holds both epochs; P's approval no longer covers the team
  run bash "$SCRIPTS/key.sh" rotate testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  local i=0
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$i" -lt 60 ]; do
    i=$((i + 1)); esout="$(bash "$SCRIPTS/remote.sh" escrow-sync testteam 2>&1 || true)"; read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  echo "## Q escrow-sync loops=$i last: $(echo "$esout" | tail -2 | tr '\n' '|' | cut -c1-240)" >&3
  echo "## server escrow epoch_count (counts only): $(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" >&3
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  echo "## server rows (seq key_id):" >&3; rows >&3
  # P pulls again by hand, no approval for the new key
  run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  echo "## P second pull by name status=$status" >&3; echo "$output" | tail -8 | cut -c1-240 | sed 's/^/##   /' >&3
  echo "## P key files: $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  echo "## P journal:" >&3; kinds_in_journal "$(P_DIR)/teams/cloned/roster.jsonl" >&3
  P bash "$SCRIPTS/join.sh" cloned xan claude-code /tmp/project-x >/dev/null 2>&1 || true
  # engine cycles on P, then P sends two messages
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  echo "## P cycle: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-500)" >&3
  P bash "$SCRIPTS/send.sh" cloned xan alice "P-msg-1" --force >/dev/null 2>&1
  P bash "$SCRIPTS/send.sh" cloned xan alice "P-msg-2" --force >/dev/null 2>&1
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  echo "## P cycle after sends: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  run P bash "$SCRIPTS/remote-sync.sh" once --team cloned
  echo "## P cycle 2: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  echo "## server rows after P sent (seq key_id):" >&3; rows >&3
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  echo "## Q cycle: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  echo "## Q (alice) sees P's messages: $(bash "$SCRIPTS/inbox.sh" testteam alice 2>/dev/null | grep -c 'P-msg')" >&3
  # Only the two rows made before the change may carry the old key id: nothing P sent does.
  local old_id; old_id="$(rows | head -n 1 | cut -d' ' -f2)"
  [ "$(rows | grep -c " $old_id\$")" -eq 2 ]
  echo "## P status:" >&3
  P bash "$SCRIPTS/remote.sh" status cloned 2>&1 | cut -c1-240 | sed 's/^/##   /' >&3
  P bash "$SCRIPTS/inbox.sh" cloned xan 2>&1 | head -5 | cut -c1-200 | sed 's/^/##   inbox: /' >&3
}

@test "the start check asks for a reprocess of rows a pull stored while the sync was not set up, and widens the scope only for them" {
  local d="$BATS_TEST_TMPDIR/pre"
  mkdir -p "$d"
  sqlite3 "$d/messages.db" "CREATE TABLE sync_quarantine (local_team TEXT, status TEXT, reason TEXT); INSERT INTO sync_quarantine VALUES ('demo','unsupported_cipher','some other reason');"
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_PATH="$2" _remote_quarantine_has_malformed demo' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/pre"
  [ "$status" -eq 1 ]
  sqlite3 "$d/messages.db" "INSERT INTO sync_quarantine VALUES ('demo','malformed','');"
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_PATH="$2" _remote_quarantine_has_malformed demo; rc=$?; echo "$rc $_REMOTE_REPROCESS_SCOPE"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/pre"
  [ "$output" = "0 malformed" ]
  sqlite3 "$d/messages.db" "INSERT INTO sync_quarantine VALUES ('demo','unsupported_cipher','age-v1 is not configured');"
  run bash -c 'source "$1/remote.sh"; AGMSG_STORAGE_PATH="$2" _remote_quarantine_has_malformed demo; rc=$?; echo "$rc $_REMOTE_REPROCESS_SCOPE"' _ "$SCRIPTS" "$BATS_TEST_TMPDIR/pre"
  [ "$output" = "0 all" ]
}

@test "a computer that holds only the old key and pulls the team again after a key change in fetch mode, with the pull's own reprocess lost, does not send with the old key" {
  skip_if_no_age
  mkdir -p "$(P_DIR)"
  tid="$(jq -r '.team_id' "$TEST_SKILL_DIR/teams/testteam/config.json" 2>/dev/null || true)"
  : > "$BATS_TEST_TMPDIR/empty.jsonl"
  start_mock MOCK_PULL_FILE="$BATS_TEST_TMPDIR/empty.jsonl" MOCK_FEATURES="$ESCROW_FEATURES" MOCK_TEAM_FEATURES="roster-snapshot" MOCK_PULL_TEAM_ID="$tid" \
    MOCK_TEAM_CIPHER_PROFILE=age-v1 MOCK_ESCROW_DEVICE_REPLACE=1 MOCK_KEYS_REQUIRE_GRANT=1
  curl -sS "$ENDPOINT/_test/grant?ids=$tid" >/dev/null
  run bash "$SCRIPTS/remote.sh" connect --endpoint "$ENDPOINT" testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  stop_engine testteam
  # P joins by a first pull (old key, granted)
  run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  echo "## P first pull status=$status: $(echo "$output" | tail -2 | tr '\n' '|' | cut -c1-200)" >&3
  stop_P
  run P bash "$SCRIPTS/remote.sh" fetch cloned
  P bash "$SCRIPTS/join.sh" cloned xan claude-code /tmp/project-x >/dev/null 2>&1 || true
  echo "## P history rows after first pull+cycle: $(P bash "$SCRIPTS/history.sh" cloned xan 2>&1 | head -4 | cut -c1-160 | tr '\n' '|')" >&3
  echo "## P what the refusal sees (storage_history --limit 1): $(P bash -c ". \"$SCRIPTS/lib/storage.sh\"; storage_history cloned --limit 1" 2>&1 | cut -c1-220 | tr '\n' '|')" >&3
  echo "## P key files (old): $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  # Q changes the key; server holds both epochs; P's approval no longer covers the team
  run bash "$SCRIPTS/key.sh" rotate testteam
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  local i=0
  while [ "$(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" != 2 ] && [ "$i" -lt 60 ]; do
    i=$((i + 1)); esout="$(bash "$SCRIPTS/remote.sh" escrow-sync testteam 2>&1 || true)"; read -r -t 1 < /dev/zero 2>/dev/null || true
  done
  echo "## Q escrow-sync loops=$i last: $(echo "$esout" | tail -2 | tr '\n' '|' | cut -c1-240)" >&3
  echo "## server escrow epoch_count (counts only): $(curl -sS "$ENDPOINT/_test/escrow-state" | jq -r '.epoch_count')" >&3
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b >/dev/null
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  curl -sS "$ENDPOINT/_test/clear-grants" >/dev/null
  echo "## server rows (seq key_id):" >&3; rows >&3
  # P pulls again by hand, no approval for the new key
  run P bash "$SCRIPTS/remote.sh" pull --endpoint "$ENDPOINT" --team-id "$tid" cloned
  echo "## P second pull by name status=$status" >&3; echo "$output" | tail -8 | cut -c1-240 | sed 's/^/##   /' >&3
  echo "## P key files: $(ls "$(P_DIR)/run/remote-credentials/cloned/keys" 2>/dev/null | tr '\n' ' ')" >&3
  echo "## P journal:" >&3; kinds_in_journal "$(P_DIR)/teams/cloned/roster.jsonl" >&3
  P bash "$SCRIPTS/remote.sh" sync-mode cloned fetch >/dev/null 2>&1 || true
  # Put back what a pull broken off before its reprocess leaves: the change record sealed and unread.
  local db
  for db in $(find "$BATS_TEST_TMPDIR" "$TEST_SKILL_DIR" -name "*.db" 2>/dev/null); do
    if [ "$(sqlite3 "$db" "SELECT COUNT(*) FROM sqlite_master WHERE name='sync_quarantine'" 2>/dev/null)" = 1 ]; then
      sqlite3 "$db" "UPDATE sync_quarantine SET status='unsupported_cipher', reason='age-v1 is not configured' WHERE local_team='cloned' AND server_seq='2';"
    fi
  done
  grep -v '"key_rotated"' "$(P_DIR)/teams/cloned/roster.jsonl" > "$BATS_TEST_TMPDIR/j.jsonl" || true
  cp "$BATS_TEST_TMPDIR/j.jsonl" "$(P_DIR)/teams/cloned/roster.jsonl"
  run P bash -c 'source "$1/remote.sh"; rc=0; _remote_quarantine_has_malformed cloned || rc=$?; echo "rc=$rc scope=${_REMOTE_REPROCESS_SCOPE:-unset}"' _ "$SCRIPTS"
  run P bash "$SCRIPTS/remote.sh" fetch cloned

  P bash "$SCRIPTS/join.sh" cloned xan claude-code /tmp/project-x >/dev/null 2>&1 || true
  # engine cycles on P, then P sends two messages
  run P bash "$SCRIPTS/remote.sh" fetch cloned
  echo "## P cycle: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-500)" >&3
  P bash "$SCRIPTS/send.sh" cloned xan alice "P-msg-1" --force >/dev/null 2>&1
  P bash "$SCRIPTS/send.sh" cloned xan alice "P-msg-2" --force >/dev/null 2>&1
  run P bash "$SCRIPTS/remote.sh" fetch cloned
  echo "## P cycle after sends: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  run P bash "$SCRIPTS/remote.sh" fetch cloned
  echo "## P cycle 2: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  echo "## server rows after P sent (seq key_id):" >&3; rows >&3
  run bash "$SCRIPTS/remote-sync.sh" once --team testteam
  echo "## Q cycle: $(echo "$output" | jq -rc 'select(.event!=null)|[.event,.reason,.status,.server_seq,.message]|map(select(.!=null))|join(" ")' 2>/dev/null | tr '\n' ';' | cut -c1-300)" >&3
  echo "## Q (alice) sees P's messages: $(bash "$SCRIPTS/inbox.sh" testteam alice 2>/dev/null | grep -c 'P-msg')" >&3
  # Only the two rows made before the change may carry the old key id: nothing P sent does.
  local old_id; old_id="$(rows | head -n 1 | cut -d' ' -f2)"
  [ "$(rows | grep -c " $old_id\$")" -eq 2 ]
  echo "## P status:" >&3
  P bash "$SCRIPTS/remote.sh" status cloned 2>&1 | cut -c1-240 | sed 's/^/##   /' >&3
  P bash "$SCRIPTS/inbox.sh" cloned xan 2>&1 | head -5 | cut -c1-200 | sed 's/^/##   inbox: /' >&3
}
