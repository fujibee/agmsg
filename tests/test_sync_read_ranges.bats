#!/usr/bin/env bats
#
# Read state as covered ranges (feature read-state-ranges): read-ranges-prepare works out each
# member's covered ranges from the store, read-ranges-apply stores a page of the server's answer as
# a union and marks read what it covers. The first range is the frontier, so over random histories
# it must end exactly where the frontier step ends, and every read the frontier step would send as
# an exact id must lie inside a range.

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
  M_ALICE=018f3f7e-0000-7000-8000-000000000020
  M_BOB=018f3f7e-0000-7000-8000-000000000021
  M_CAROL=018f3f7e-0000-7000-8000-000000000022
  M_DAVE=018f3f7e-0000-7000-8000-000000000023
}

teardown() { teardown_test_env; }

# --- fixtures -------------------------------------------------------------------------------

# <seq> <to> <status>: one pull record
_rec() {
  jq -nc --arg s "$1" --arg to "$2" --arg st "$3" '
    {type:"sync_pull_message",server_seq:$s,
     id:("550e8400-e29b-41d4-a716-" + ("000000000000" + $s)[-12:]),
     server_received_at:"2026-07-21T06:00:00.000000Z",
     envelope:{v:1,cipher:"none",key_id:null,blob:"e30="},status:$st,
     policy_revision:"0",local_security_revision:"0"}
    + (if $st=="importable" then {projection:{body:("m"+$s),created_at:"2026-07-21T06:00:00.000000Z",
         from_agent:"alice",to_agent:$to}} else {reason:"fixture"} end)'
}

_pull() { storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null; }

# <current> <roster seqs, comma separated or empty> [floor] [rename-bob]
_context() {
  local roster="${2:-}" floor="${3:-0}" bob_name=bob
  [ "${4:-}" != rename-bob ] || bob_name=robert
  jq -nc --arg cur "$1" --arg roster "$roster" --arg floor "$floor" --arg bobn "$bob_name" \
    --arg a "$M_ALICE" --arg b "$M_BOB" --arg c "$M_CAROL" --arg d "$M_DAVE" '
    {type:"sync_read_context",min_available_seq:$floor,current_seq:$cur,
     local_agents:["alice","bob","carol","dave"],
     members:[{member_id:$a,name:"alice"},{member_id:$b,name:$bobn},
              {member_id:$c,name:"carol"},{member_id:$d,name:"dave"}],
     roster_seqs:(if $roster=="" then [] else ($roster|split(",")) end)}'
}

_ranges() { _context "$@" | storage_sync_prepare_read_ranges demo "$SERVER_ID" "$TEAM_ID" 1; }
# <member> <records>: that member's ranges as "lo-hi lo-hi ..."
_of() { printf '%s\n' "$2" | jq -r --arg m "$1" 'select(.member_id==$m and .type=="sync_read_ranges")|.ranges|map(.[0]+"-"+.[1])|join(" ")'; }

# <agent> <how many of its messages, from the oldest>
_read_first() {
  local ids
  ids=$(storage_history demo | jq -r --arg a "$1" 'select(.to==$a)|.id' | sed -n "1,${2}p")
  [ -n "$ids" ] || return 0
  # shellcheck disable=SC2086
  storage_read_cursor_consume demo "$1" "$(storage_watch_tip "demo:$1")" $ids >/dev/null
}

_db() { sqlite3 "$(agmsg_db_path demo)" "$1"; }

# <floor> <current> <member lo hi>...: one page of the server's answer
_page() {
  local floor="$1" current="$2" items="" sep=""; shift 2
  while [ "$#" -ge 3 ]; do
    items="$items$sep{\"member_id\":\"$1\",\"lo\":\"$2\",\"hi\":\"$3\"}"; sep=","; shift 3
  done
  printf '{"type":"sync_read_ranges_page","min_available_seq":"%s","current_seq":"%s","items":[%s]}\n' \
    "$floor" "$current" "$items"
}
_apply() { storage_sync_apply_read_ranges demo "$SERVER_ID" "$TEAM_ID" 1; }
_stored() { _db "SELECT group_concat(lo||'-'||hi,' ') FROM (SELECT lo,hi FROM sync_read_ranges WHERE member_id='$1' ORDER BY lo);"; }
_read_by() { _db "SELECT group_concat(e.body,' ') FROM (SELECT s.body FROM events s WHERE s.type='message_sent' AND s.to_agent='$1'
  AND EXISTS(SELECT 1 FROM events r WHERE r.type='message_read' AND r.agent='$1' AND r.msg_id=s.id) ORDER BY s.seq) e;"; }

# seqs 1..8: alice gets 1, bob 2 3 5 7, carol 4 6, 8 is a roster sequence (not pulled)
_basic_stream() {
  { _rec 1 alice importable; _rec 2 bob importable; _rec 3 bob importable; _rec 4 carol importable
    _rec 5 bob importable; _rec 6 carol importable; _rec 7 bob importable
    printf '{"type":"sync_pull_cursor","next_after":"8"}\n'; } | _pull
}

# --- compute --------------------------------------------------------------------------------

@test "read ranges: a message purged above the floor with its mapping kept is a hole for every member" {
  _basic_stream
  # 3 (bob's) is gone from the store, its mapping is still there: its recipient is unknown now
  _db "DELETE FROM events WHERE type='message_sent' AND body='m3';"
  [ "$(_db "SELECT COUNT(*) FROM sync_messages WHERE server_seq='3';")" = 1 ]
  run _ranges 8 8
  [ "$status" -eq 0 ]
  [ "$(_of "$M_DAVE" "$output")" = "0-2 4-8" ]
  [ "$(_of "$M_CAROL" "$output")" = "0-2 5-5 7-8" ]
}


@test "read ranges: a member's unread messages split its coverage; reads close the holes" {
  _basic_stream
  run _ranges 8 8
  [ "$status" -eq 0 ]
  # nobody has read anything: each member's own messages are holes, the rest is covered
  [ "$(_of "$M_ALICE" "$output")" = "0-0 2-8" ]
  [ "$(_of "$M_BOB" "$output")" = "0-1 4-4 6-6 8-8" ]
  [ "$(_of "$M_CAROL" "$output")" = "0-3 5-5 7-8" ]
  [ "$(_of "$M_DAVE" "$output")" = "0-8" ]
  _read_first bob 2
  run _ranges 8 8
  [ "$(_of "$M_BOB" "$output")" = "0-4 6-6 8-8" ]
  # the frontier stops at 4, but bob's later read of 7 is still covered once read
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" \
    "$(storage_history demo | jq -r 'select(.to=="bob" and .body=="m7")|.id')" >/dev/null
  run _ranges 8 8
  [ "$(_of "$M_BOB" "$output")" = "0-4 6-8" ]
}

@test "read ranges: a sequence without a known outcome is a hole for every member; nothing above the pulled tip is covered" {
  { _rec 1 bob importable; _rec 2 none malformed; _rec 4 carol importable; _rec 5 alice importable
    printf '{"type":"sync_pull_cursor","next_after":"5"}\n'; } | _pull
  run _ranges 9 ""
  [ "$status" -eq 0 ]
  # 2 failed on its own, 3 was never received, 6..9 are above what was pulled
  [ "$(_of "$M_DAVE" "$output")" = "0-1 4-5" ]
  [ "$(_of "$M_BOB" "$output")" = "0-0 4-5" ]
  [ "$(_of "$M_ALICE" "$output")" = "0-1 4-4" ]
  # a roster sequence named by the engine is known
  run _ranges 9 3
  [ "$(_of "$M_DAVE" "$output")" = "0-1 3-5" ]
}

@test "read ranges: everything at or below the floor is covered, and a run starting just above it joins the floor range" {
  _basic_stream
  run _ranges 8 8 3
  [ "$(_of "$M_DAVE" "$output")" = "0-8" ]
  [ "$(_of "$M_BOB" "$output")" = "0-4 6-6 8-8" ]
  [ "$(_of "$M_CAROL" "$output")" = "0-3 5-5 7-8" ]
}

@test "read ranges: a member whose name does not match a local agent is sent nothing and reported" {
  _basic_stream
  run _ranges 8 8 0 rename-bob
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | jq -r --arg m "$M_BOB" 'select(.member_id==$m)|.type+" "+(.reason//"")')" = "sync_read_blocked member-name-mismatch" ]
  [ "$(_of "$M_DAVE" "$output")" = "0-8" ]
}

@test "read ranges: more ranges than the limit are clipped to the lowest ones, and the last one sent is named" {
  # The limit is the server's 4,096; this test lowers it in its own shell so that a small history
  # crosses it (importing 8,200 messages takes minutes).
  [ "$_SQLITE_SYNC_RANGES_ABOVE_FLOOR" -eq 4096 ]
  _SQLITE_SYNC_RANGES_ABOVE_FLOOR=4
  local seq
  { for seq in $(seq 1 20); do
      if [ $((seq % 2)) -eq 1 ]; then _rec "$seq" bob importable; else _rec "$seq" carol importable; fi
    done; printf '{"type":"sync_pull_cursor","next_after":"20"}\n'; } | _pull
  run _ranges 20 ""
  [ "$status" -eq 0 ]
  # bob's unread messages are the odd sequences: the floor range, then one per even sequence
  [ "$(_of "$M_BOB" "$output")" = "0-0 2-2 4-4 6-6 8-8" ]
  [ "$(printf '%s\n' "$output" | jq -r --arg m "$M_BOB" 'select(.member_id==$m)|.clipped_above')" = 8 ]
  [ "$(printf '%s\n' "$output" | jq -r --arg m "$M_DAVE" 'select(.member_id==$m)|.clipped_above')" = null ]
  # exactly at the limit is not clipped
  _read_first bob 6
  run _ranges 20 ""
  [ "$(_of "$M_BOB" "$output")" = "0-12 14-14 16-16 18-18 20-20" ]
  [ "$(printf '%s\n' "$output" | jq -r --arg m "$M_BOB" 'select(.member_id==$m)|.clipped_above')" = null ]
}

@test "read ranges: compute marks nothing read and stores no ranges" {
  _basic_stream
  _read_first bob 1
  local before
  before=$(_db "SELECT (SELECT COUNT(*) FROM events WHERE type='message_read')||'/'||(SELECT COUNT(*) FROM sync_read_ranges)||'/'||(SELECT group_concat(team||agent||local_position) FROM read_cursors);")
  _ranges 8 8 >/dev/null
  _ranges 8 8 >/dev/null
  [ "$(_db "SELECT (SELECT COUNT(*) FROM events WHERE type='message_read')||'/'||(SELECT COUNT(*) FROM sync_read_ranges)||'/'||(SELECT group_concat(team||agent||local_position) FROM read_cursors);")" = "$before" ]
}

# --- the first range is the frontier ----------------------------------------------------------

# Random histories: for every member, the first range ends at the frontier step's frontier, and
# each read the frontier step would send as an exact id lies inside one of the member's ranges.
_frontier_matches() {   # <current> <roster> [floor]
  local ranges old m f
  ranges=$(_ranges "$@") || return 1
  old=$(_context "$@" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1) || return 1
  for m in "$M_ALICE" "$M_BOB" "$M_CAROL" "$M_DAVE"; do
    f=$(printf '%s\n' "$old" | jq -r --arg m "$m" 'select(.type=="sync_read_frontier" and .member_id==$m)|.server_seq')
    [ "$(printf '%s\n' "$ranges" | jq -r --arg m "$m" 'select(.member_id==$m)|.ranges[0][1]')" = "$f" ] || {
      printf 'member %s: frontier %s, ranges %s\n' "$m" "$f" "$(_of "$m" "$ranges")" >&2; return 1; }
    printf '%s\n' "$old" | jq -r --arg m "$m" 'select(.type=="sync_read_exact" and .member_id==$m)|.wire_id' |
    while IFS= read -r wire; do
      [ -n "$wire" ] || continue
      s=$(_db "SELECT server_seq FROM sync_messages WHERE wire_id='$wire';")
      printf '%s\n' "$ranges" | jq -e --arg m "$m" --argjson s "$s" \
        'select(.member_id==$m)|any(.ranges[]; (.[0]|tonumber)<=$s and $s<=(.[1]|tonumber))' >/dev/null || {
        printf 'member %s: exact read at %s is not covered: %s\n' "$m" "$s" "$(_of "$m" "$ranges")" >&2; return 1; }
    done || return 1
  done
}

_random_histories() {   # <seed>...
  local seed seq n r to roster page
  for seed in "$@"; do
    RANDOM=$seed
    AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-$seed"; export AGMSG_STORAGE_PATH
    _AGMSG_STORAGE_DIR_CACHE=""; storage_init demo >/dev/null
    n=$((18 + RANDOM % 14)); roster=""; page=""
    for seq in $(seq 1 "$n"); do
      r=$((RANDOM % 10)); to=""
      case $r in
        0) continue ;;
        1) roster="${roster:+$roster,}$seq"; continue ;;
        2) page="$page$(_rec "$seq" none malformed)"$'\n' ;;
        *) case $((RANDOM % 4)) in 0) to=alice ;; 1) to=bob ;; 2) to=carol ;; *) to=dave ;; esac
           page="$page$(_rec "$seq" "$to" importable)"$'\n' ;;
      esac
    done
    page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"%s"}' "$n")
    printf '%s\n' "$page" | _pull
    _frontier_matches "$n" "$roster" || { echo "seed $seed" >&2; return 1; }
    _read_first bob $((RANDOM % 4)); _read_first carol $((RANDOM % 3)); _read_first dave $((RANDOM % 5))
    _frontier_matches "$n" "$roster" || { echo "seed $seed (after reads)" >&2; return 1; }
    _read_first alice 9; _read_first bob 9
    _frontier_matches "$n" "$roster" || { echo "seed $seed (after more reads)" >&2; return 1; }
  done
}

@test "read ranges: over random histories the first range ends at the frontier and every exact read is covered (seeds 11, 23, 37)" {
  _random_histories 11 23 37
}

@test "read ranges: over random histories the first range ends at the frontier and every exact read is covered (seeds 41, 59, 67)" {
  case "$(uname -s)" in Darwin) skip "seeds beyond the first test run on Linux only" ;; esac
  _random_histories 41 59 67
}

# --- apply ----------------------------------------------------------------------------------

@test "read ranges apply: a page is unioned with what is stored and coalesced, and the floor range is always there" {
  _basic_stream
  _ranges 8 8 >/dev/null
  _page 0 8 "$M_BOB" 2 3 "$M_BOB" 6 6 | _apply >/dev/null
  [ "$(_stored "$M_BOB")" = "0-0 2-3 6-6" ]
  [ "$(_stored "$M_DAVE")" = "0-0" ]
  _page 0 8 "$M_BOB" 4 5 | _apply >/dev/null
  [ "$(_stored "$M_BOB")" = "0-0 2-6" ]
  # a raised floor folds everything below it
  _page 3 8 | _apply >/dev/null
  [ "$(_stored "$M_BOB")" = "0-6" ]
  [ "$(_stored "$M_DAVE")" = "0-3" ]
}

@test "read ranges apply: a covered message addressed to the member is marked read; one outside every range is not" {
  _basic_stream
  _ranges 8 8 >/dev/null
  run _apply < <(_page 0 8 "$M_BOB" 0 3 "$M_BOB" 7 7 "$M_CAROL" 4 4)
  [ "$status" -eq 0 ]
  [ "$(_read_by bob)" = "m2 m3 m7" ]
  [ "$(_read_by carol)" = "m4" ]
  [ "$(_read_by alice)" = "" ]
  # the cursor moved past what is now read, up to the first unread message
  [ "$(_db "SELECT local_position FROM read_cursors WHERE agent='bob';")" -eq "$(_db "SELECT seq-1 FROM events WHERE type='message_sent' AND body='m5';")" ]
  # applying the same page again changes nothing
  local reads
  reads=$(_db "SELECT COUNT(*) FROM events WHERE type='message_read';")
  _page 0 8 "$M_BOB" 0 3 "$M_BOB" 7 7 "$M_CAROL" 4 4 | _apply >/dev/null
  [ "$(_db "SELECT COUNT(*) FROM events WHERE type='message_read';")" -eq "$reads" ]
}

@test "read ranges apply: a message pulled later under a covered range is marked read by the next apply" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } | _pull
  _ranges 3 "" >/dev/null
  _page 0 3 "$M_BOB" 0 3 | _apply >/dev/null
  [ "$(_read_by bob)" = "m1" ]
  { _rec 3 bob importable; printf '{"type":"sync_pull_cursor","next_after":"3"}\n'; } | _pull
  [ "$(_read_by bob)" = "m1" ]
  _page 0 3 | _apply >/dev/null
  [ "$(_read_by bob)" = "m1 m3" ]
}

@test "read ranges apply: a malformed page changes nothing and fails" {
  _basic_stream
  _ranges 8 8 >/dev/null
  _page 0 8 "$M_BOB" 0 1 | _apply >/dev/null
  local snap
  snap=$(_db "SELECT (SELECT group_concat(member_id||lo||hi) FROM sync_read_ranges)||'|'||(SELECT COUNT(*) FROM events WHERE type='message_read');")
  local bad
  for bad in \
    "$(_page 0 8 "$M_BOB" 0 3 "$M_BOB" 5 4)" \
    "$(_page 0 8 "$M_BOB" 0 3 "$M_BOB" 9 9)" \
    "$(_page 0 8 "$M_BOB" 0 3 "$M_BOB" 05 6)" \
    "$(_page 0 8 "$M_BOB" 0 3 018f3f7e-0000-7000-8000-000000000099 1 1)" \
    "$(_page 0 8 "$M_BOB" 0 3 "$M_BOB" 1 9223372036854775808)" \
    "$(_page 9 8 "$M_BOB" 0 3)" \
    '{"type":"sync_read_ranges_page","min_available_seq":0,"current_seq":"8","items":[]}' \
    '{"type":"sync_read_ranges_page","min_available_seq":"0","current_seq":"8","items":[{"member_id":"'"$M_BOB"'","lo":1,"hi":"2"}]}' \
    '{"type":"other","min_available_seq":"0","current_seq":"8","items":[]}' \
    'not json'; do
    run _apply <<<"$bad"
    [ "$status" -ne 0 ] || { echo "accepted: $bad" >&2; return 1; }
    [ "$(_db "SELECT (SELECT group_concat(member_id||lo||hi) FROM sync_read_ranges)||'|'||(SELECT COUNT(*) FROM events WHERE type='message_read');")" = "$snap" ]
  done
}

@test "read ranges fingerprint: moves with a read, a pull and the apply's own writes, not with a compute; the apply returns it" {
  # a store the sync step has never touched: unknown, which the engine answers with a compute
  storage_init fresh >/dev/null
  [ "$(storage_sync_read_ranges_fingerprint fresh "$SERVER_ID" "$TEAM_ID" 1)" = '{"type":"sync_read_ranges_fingerprint","fingerprint":null}' ]
  _basic_stream
  _ranges 8 8 >/dev/null
  local f0 f1 f2 f3
  f0=$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)
  _ranges 8 8 >/dev/null
  [ "$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)" = "$f0" ]
  _read_first bob 1
  f1=$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)
  [ "$f1" != "$f0" ]
  { _rec 9 bob importable; printf '{"type":"sync_pull_cursor","next_after":"9"}\n'; } | _pull
  f2=$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)
  [ "$f2" != "$f1" ]
  f3=$(_page 0 9 "$M_BOB" 0 9 | _apply | jq -c .fingerprint)
  [ "$f3" != "$f2" ]
  [ "$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)" = "$f3" ]
}

@test "read ranges apply: the fingerprint it returns is taken inside its own transaction, so a change landing after the commit is not counted as applied" {
  _basic_stream
  _ranges 8 8 >/dev/null
  local real shim
  real=$(command -v sqlite3); shim="$BATS_TEST_TMPDIR/shim"; mkdir -p "$shim"
  # a writer that lands right after the apply's commit, in the same sqlite3 run
  cat > "$shim/sqlite3" <<EOF
#!/usr/bin/env bash
case "\$*" in *-bail*-batch*)
  sql=\$(cat)
  case "\$sql" in *sync_read_ranges_apply_result*)
    sql="\${sql%COMMIT;*}COMMIT;
UPDATE sync_read_dirty SET n=n+1000;\${sql##*COMMIT;}" ;;
  esac
  printf '%s\n' "\$sql" | exec "$real" "\$@" ;;
esac
exec "$real" "\$@"
EOF
  chmod +x "$shim/sqlite3"
  local returned now
  returned=$(_page 0 8 "$M_BOB" 0 8 | PATH="$shim:$PATH" _apply | jq -c .fingerprint)
  now=$(storage_sync_read_ranges_fingerprint demo "$SERVER_ID" "$TEAM_ID" 1 | jq -c .fingerprint)
  [ "$returned" != null ]
  [ "$returned" != "$now" ]
}

@test "read ranges apply: a member whose name does not match its local agent gets no read marks from the ranges" {
  _basic_stream
  _ranges 8 8 >/dev/null
  _ranges 8 8 "" rename-bob >/dev/null
  [ "$(_db "SELECT name_mismatch FROM sync_read_members WHERE member_id='$M_BOB';")" = 1 ]
  _page 0 8 "$M_BOB" 0 8 | _apply >/dev/null
  [ "$(_read_by bob)" = "" ]
}
