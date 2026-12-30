#!/usr/bin/env bats
#
# storage_sync_apply_read_state takes the whole answer of one read-state page in ONE jq pass: the number
# of programs it starts does not grow with the number of records (it used to start three jq and two grep
# for every exact line: about 30 ms a line, so 1000 lines took 30 s before SQLite was opened). The same
# lines are refused as before, with status 13 and nothing written, and the store ends the same way.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  M_BOB=018f3f7e-0000-7000-8000-000000000021
  REAL_JQ="$(command -v jq)"
  REAL_GREP="$(command -v grep)"
}

teardown() { teardown_test_env; }

# <count>: that many messages for bob, one pull page (server_seq 1..count)
_pull_messages() {
  jq -nc --argjson n "$1" '
    range(1; $n + 1) as $i
    | {type:"sync_pull_message",server_seq:($i|tostring),
       id:("550e8400-e29b-41d4-a716-" + (("000000000000" + ($i|tostring))[-12:])),
       server_received_at:"2026-07-21T06:00:00.000000Z",
       envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:"importable",
       policy_revision:"0",local_security_revision:"0",
       projection:{body:("m"+($i|tostring)),created_at:"2026-07-21T06:00:00.000000Z",
                   from_agent:"alice",to_agent:"bob"}}' > "$BATS_TEST_TMPDIR/page.json"
  printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$1" >> "$BATS_TEST_TMPDIR/page.json"
  # The driver functions set an EXIT trap: each call runs in its own subshell, not in the test's shell.
  (storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/page.json" >/dev/null)
  jq -nc --arg cur "$1" --arg b "$M_BOB" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:$cur,local_agents:["bob"],
     members:[{member_id:$b,name:"bob"}]}' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
}

# <count> <current seq>: a snapshot and that many exact lines, one for each message above the frontier
_answer() {
  jq -nc --argjson n "$1" --arg cur "$2" --arg b "$M_BOB" '
    {type:"sync_read_snapshot",min_available_seq:"0",current_seq:$cur},
    {type:"sync_read_frontier",member_id:$b,server_seq:"0"},
    (range(1; $n + 1) as $i
      | {type:"sync_read_exact",member_id:$b,
         wire_id:("550e8400-e29b-41d4-a716-" + (("000000000000" + ($i|tostring))[-12:]))})'
}

# Every program the function starts through PATH, one line each (absolute paths inside the shims).
_shims() {
  local name dir="$BATS_TEST_TMPDIR/shims"
  mkdir -p "$dir"
  : > "$BATS_TEST_TMPDIR/spawn.log"
  for name in jq grep sed tr awk cut head tail cat date; do
    local real
    real="$(command -v "$name" 2>/dev/null)" || continue
    printf '#!/bin/bash\nprintf "%s\\n" >> "%s"\nexec "%s" "$@"\n' "$name" "$BATS_TEST_TMPDIR/spawn.log" "$real" > "$dir/$name"
    chmod +x "$dir/$name"
  done
  PATH="$dir:$PATH"
}

# How many programs the log names, counted with shell builtins only: counting with wc and tr would start two more
# shimmed programs, and the shim of tr writes into this same log while wc reads it (a race that made the count
# 4 or 5, seen on the CI runner).
_spawned() {
  local n=0 _line
  while IFS= read -r _line; do n=$((n + 1)); done < "$BATS_TEST_TMPDIR/spawn.log"
  printf '%s' "$n"
}

_unread() { storage_list_unread demo bob | jq -s 'length'; }

@test "read-state apply: the number of programs started does not grow with the number of exact lines" {
  _pull_messages 60
  _answer 20 60 > "$BATS_TEST_TMPDIR/small.json"
  _answer 60 60 > "$BATS_TEST_TMPDIR/large.json"
  _shims
  : > "$BATS_TEST_TMPDIR/spawn.log"
  (storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/small.json" >/dev/null)
  small=$(_spawned)
  : > "$BATS_TEST_TMPDIR/spawn.log"
  (storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/large.json" >/dev/null)
  large=$(_spawned)
  printf 'programs: 20 lines -> %s, 60 lines -> %s\n' "$small" "$large" >&2
  # The names, so a failure says WHICH programs were started (counted from the last run, the large one).
  printf 'programs started by the large run: %s\n' "$(sort "$BATS_TEST_TMPDIR/spawn.log" | uniq -c | paste -sd, -)" >&2
  # What matters: the count does not grow with the input. The fixed part is the driver call's own handful of
  # programs (one jq reads the answer, one probes jq, a store query goes through cat and tr): 4 here. The CI runner
  # once counted 5: the measurement itself used `wc | tr`, whose shimmed tr wrote into this log while wc read it.
  # The count is now taken with builtins. The ceiling stays loose (8) because the fixed part can differ by a
  # program or two between platforms; the names are printed above. The old per-line loop gave 110 and 310.
  [ "$small" -eq "$large" ]
  [ "$large" -le 8 ]
}

@test "read-state apply: 1000 exact lines are applied in one pass and mark every message read" {
  _pull_messages 1000
  [ "$(_unread)" -eq 1000 ]
  _answer 1000 1000 > "$BATS_TEST_TMPDIR/answer.json"
  SECONDS=0
  run storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/answer.json"
  printf 'apply of 1000 exact lines: %s s\n' "$SECONDS" >&2
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r '.member_count')" = 1 ]
  [ "$(_unread)" -eq 0 ]
  [ "$SECONDS" -lt 10 ]
}

@test "read-state apply: the same lines are refused as before, with 13 and nothing written" {
  _pull_messages 3
  local good='{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"3"}'
  local exact='{"type":"sync_read_exact","member_id":"'"$M_BOB"'","wire_id":"550e8400-e29b-41d4-a716-000000000001"}'
  local frontier='{"type":"sync_read_frontier","member_id":"'"$M_BOB"'","server_seq":"3"}'
  local row input
  for row in \
    "no snapshot|$exact" \
    "two snapshots|$good"$'\n'"$good" \
    "snapshot with a letter in the floor|{\"type\":\"sync_read_snapshot\",\"min_available_seq\":\"0x\",\"current_seq\":\"3\"}" \
    "floor above current|{\"type\":\"sync_read_snapshot\",\"min_available_seq\":\"4\",\"current_seq\":\"3\"}" \
    "current past int64|{\"type\":\"sync_read_snapshot\",\"min_available_seq\":\"0\",\"current_seq\":\"9223372036854775808\"}" \
    "frontier above current|$good"$'\n'"{\"type\":\"sync_read_frontier\",\"member_id\":\"$M_BOB\",\"server_seq\":\"4\"}" \
    "frontier with a negative seq|$good"$'\n'"{\"type\":\"sync_read_frontier\",\"member_id\":\"$M_BOB\",\"server_seq\":\"-1\"}" \
    "member that is not a v7 uuid|$good"$'\n'"{\"type\":\"sync_read_exact\",\"member_id\":\"018f3f7e-0000-4000-8000-000000000021\",\"wire_id\":\"550e8400-e29b-41d4-a716-000000000001\"}" \
    "wire id that is not a v4 uuid|$good"$'\n'"{\"type\":\"sync_read_exact\",\"member_id\":\"$M_BOB\",\"wire_id\":\"550e8400-e29b-71d4-a716-000000000001\"}" \
    "missing member|$good"$'\n'"{\"type\":\"sync_read_exact\",\"wire_id\":\"550e8400-e29b-41d4-a716-000000000001\"}" \
    "unknown type|$good"$'\n'"{\"type\":\"sync_read_other\"}" \
    "no type|$good"$'\n'"{\"member_id\":\"$M_BOB\"}" \
    "not json|$good"$'\n'"this is not json" \
    "a json array|$good"$'\n'"[1,2]" \
    "a whitespace-only line|$good"$'\n'"   " \
    "good lines, then one bad one|$good"$'\n'"$exact"$'\n'"$frontier"$'\n'"{\"type\":\"nope\"}" ; do
    input="${row#*|}"
    run storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$input"
    if [ "$status" -ne 13 ]; then
      printf 'NOT REFUSED (status %s): %s\n' "$status" "${row%%|*}" >&2
      return 1
    fi
    [ "$(_unread)" -eq 3 ]
  done
}

@test "read-state apply: an accepted answer marks the exact message and the frontier's messages read, nothing else" {
  _pull_messages 5
  printf '%s\n' \
    '{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"5"}' \
    '' \
    '{"type":"sync_read_frontier","member_id":"'"$M_BOB"'","server_seq":"2"}' \
    '{"type":"sync_read_exact","member_id":"'"$M_BOB"'","wire_id":"550e8400-e29b-41d4-a716-000000000005"}' |
    storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # messages 1 and 2 (the frontier) and 5 (the exact line) are read; 3 and 4 are still unread
  [ "$(_unread)" -eq 2 ]
  [ "$(storage_list_unread demo bob | jq -r '.body' | tr '\n' ' ')" = "m3 m4 " ]
}

@test "push acknowledgements: the number of programs started does not grow with the number of acks, bad lines are still refused with 13" {
  _pull_messages 3
  acks() { jq -nc --argjson n "$1" 'range(1;$n+1) as $i | {type:"sync_push_ack",local_position:$i,id:("550e8400-e29b-41d4-a716-" + (("000000000000" + ($i|tostring))[-12:])),server_seq:($i|tostring),disposition:"stored"}'; }
  acks 20 > "$BATS_TEST_TMPDIR/a20.json"
  acks 60 > "$BATS_TEST_TMPDIR/a60.json"
  _shims
  : > "$BATS_TEST_TMPDIR/spawn.log"
  (storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/a20.json" >/dev/null 2>&1) || true
  small=$(_spawned)
  : > "$BATS_TEST_TMPDIR/spawn.log"
  (storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 < "$BATS_TEST_TMPDIR/a60.json" >/dev/null 2>&1) || true
  large=$(_spawned)
  [ "$small" -eq "$large" ]
  run storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 <<< '{"type":"sync_push_ack","local_position":1,"id":"550e8400-e29b-41d4-a716-000000000001","server_seq":"x","disposition":"stored"}'
  [ "$status" -eq 13 ]
  run storage_sync_reconcile_push demo "$SERVER_ID" "$TEAM_ID" 1 <<< '{"type":"sync_push_ack","local_position":1} {"type":"sync_push_ack"}'
  [ "$status" -eq 13 ]
}
