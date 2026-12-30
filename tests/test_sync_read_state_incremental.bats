#!/usr/bin/env bats
#
# The read-state step works from the confirmed position, skips a cycle in which nothing changed,
# and holds the writer lock only for a short write. These tests hold it to the results of the step
# as it was before (tests/helpers/sync_read_state_reference.sh, the whole-history version), and pin
# the three behaviours that are new: the idle skip, the change counter that older code's writes also
# raise, and the lost-check path.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  # shellcheck disable=SC1091
  source "$BATS_TEST_DIRNAME/helpers/sync_read_state_reference.sh"
  storage_init demo >/dev/null
  storage_init ref >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  # both teams live in one store file, and a wire id is unique per remote team: the reference team
  # gets its own remote team, so the same stream can be pulled into both
  REF_TEAM_ID=018f3f7e-0000-7000-8000-000000000002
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

# stdin = records; the same page goes to both stores
_pull_both() {
  local page
  page=$(cat)
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  printf '%s\n' "$page" | storage_sync_apply_pull ref "$SERVER_ID" "$REF_TEAM_ID" 1 >/dev/null
}

# <current> <roster seqs, comma separated or empty> [rename-bob]
_context() {
  local roster="${2:-}" bob_name=bob
  [ "${3:-}" != rename-bob ] || bob_name=robert
  jq -nc --arg cur "$1" --arg roster "$roster" --arg bobn "$bob_name" \
    --arg a "$M_ALICE" --arg b "$M_BOB" --arg c "$M_CAROL" --arg d "$M_DAVE" '
    {type:"sync_read_context",min_available_seq:"0",current_seq:$cur,
     local_agents:["alice","bob","carol","dave"],
     members:[{member_id:$a,name:"alice"},{member_id:$b,name:$bobn},
              {member_id:$c,name:"carol"},{member_id:$d,name:"dave"}],
     roster_seqs:(if $roster=="" then [] else ($roster|split(",")) end)}'
}

_records() { jq -c '.' | LC_ALL=C sort; }

_prep_new() { _context "$@" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records; }
_prep_ref() { _context "$@" | storage_sync_prepare_read_state_reference ref "$SERVER_ID" "$REF_TEAM_ID" 1 | _records; }

# <current> <roster> [rename-bob]: both versions on the same context give the same records
_same() {
  local new ref
  new=$(_prep_new "$@") || return 1
  ref=$(_prep_ref "$@") || return 1
  if [ "$new" != "$ref" ]; then
    printf 'DIFFERENT (seed %s, current %s, roster %s)\n%s\n%s\n%s\n%s\n' "${seed:-?}" "$1" "$2" "--- new" "$new" "--- reference" "$ref" >&2
    printf '%s\n%s\n' "--- held in the store (seq status):" "$(sqlite3 "$(agmsg_db_path demo)" \
      "SELECT group_concat(q.server_seq||':'||q.status,' ') FROM (SELECT * FROM sync_quarantine ORDER BY CAST(server_seq AS INTEGER)) q;")" >&2
 printf '%s\n%s\n' "--- mapped in demo / ref:" "$(sqlite3 "$(agmsg_db_path demo)" "SELECT group_concat(server_seq,' ') FROM (SELECT server_seq FROM sync_messages WHERE server_seq IS NOT NULL ORDER BY CAST(server_seq AS INTEGER));") / $(sqlite3 "$(agmsg_db_path ref)" "SELECT group_concat(server_seq,' ') FROM (SELECT server_seq FROM sync_messages WHERE server_seq IS NOT NULL ORDER BY CAST(server_seq AS INTEGER));")" >&2
    printf '%s\n%s\n' "--- reference store:" "$(sqlite3 "$(agmsg_db_path ref)" \
      "SELECT group_concat(q.server_seq||':'||q.status,' ') FROM (SELECT * FROM sync_quarantine ORDER BY CAST(server_seq AS INTEGER)) q;")" >&2
    return 1
  fi
}

# <agent> <how many of its messages, from the oldest>: read them in both stores
_read_first() {
  local team ids
  for team in demo ref; do
    ids=$(storage_history "$team" | jq -r --arg a "$1" 'select(.to==$a)|.id' | sed -n "1,${2}p")
    [ -n "$ids" ] || continue
    # shellcheck disable=SC2086
    storage_read_cursor_consume "$team" "$1" "$(storage_watch_tip "$team:$1")" $ids >/dev/null
  done
}

# <member> <seq>: the server confirms a frontier for that member, in both stores
_remote_frontier() {
  local team remote
  for team in demo ref; do
    remote=$TEAM_ID; [ "$team" = ref ] && remote=$REF_TEAM_ID
    printf '%s\n%s\n' \
      '{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"'"$3"'"}' \
      '{"type":"sync_read_frontier","member_id":"'"$1"'","server_seq":"'"$2"'"}' |
      storage_sync_apply_read_state "$team" "$SERVER_ID" "$remote" 1 >/dev/null
  done
}

_dirty() { sqlite3 "$(agmsg_db_path demo)" "SELECT COALESCE((SELECT n FROM sync_read_dirty),0)||'/'||COALESCE((SELECT n_low FROM sync_read_dirty),0);"; }
_prepared_runs() { _prepared_rowids; }
_prepared_rowids() { sqlite3 "$(agmsg_db_path demo)" "SELECT COALESCE((SELECT runs FROM sync_read_mark),0);"; }  # how many times the answer was worked out

# a new store for each round of a loop, in the test's own directory (the old one is simply left behind)
_fresh_stores() {
  AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store-$1"; export AGMSG_STORAGE_PATH
  _AGMSG_STORAGE_DIR_CACHE=""
  storage_init demo >/dev/null; storage_init ref >/dev/null
}

# --- equivalence ----------------------------------------------------------------------------

# macOS runs only the first seed pair of each random-history walk; Linux runs every seed. The logic
# is the same on both; on macOS the kept pair shows that its own bash, sqlite3 and tools behave, and
# the full set there would cost about 15 minutes of a capped macOS shard. The skip line says so.
_random_seeds_on_linux_only() {
  case "$(uname -s)" in
    Darwin) skip "random-history seeds beyond the first pair run on Linux only (macOS keeps seeds 11, 23 and 5, 17)" ;;
  esac
}

# Random histories, compared with the whole-history step. Each seed starts fresh stores and its own
# RANDOM sequence, so the seeds are split over several tests: one test stays well inside the
# per-test time limit on a slow runner, and every seed still runs.
_equivalence_over_random_histories() {   # <seed>...
  local seed seq n r to roster page step
  for seed in "$@"; do
    RANDOM=$seed
    # fresh stores per seed
    _fresh_stores "$seed"
    n=$((18 + RANDOM % 14)); roster=""; page=""
    for seq in $(seq 1 "$n"); do
      r=$((RANDOM % 10)); to=""
      case $r in
        0) continue ;;                                             # a hole
        1) roster="${roster:+$roster,}$seq"; continue ;;           # a roster sequence, not pulled
        2) page="$page$(_rec "$seq" none malformed)"$'\n' ;;       # a message that fails on its own
        *) case $((RANDOM % 4)) in 0) to=alice ;; 1) to=bob ;; 2) to=carol ;; *) to=dave ;; esac
           page="$page$(_rec "$seq" "$to" importable)"$'\n' ;;
      esac
    done
    page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"%s"}' "$n")
    printf '%s\n' "$page" | _pull_both
    _same "$n" "$roster"
    # reads, a confirmed frontier, a second page with a late hole, a rename: the answers stay equal
    _read_first bob $((RANDOM % 4)); _read_first carol $((RANDOM % 3))
    _same "$n" "$roster"
    _remote_frontier "$M_ALICE" $((RANDOM % n)) "$n"
    _same "$n" "$roster"
    step=$((n + 1 + RANDOM % 3))
    { _rec "$step" bob importable; _rec $((step + 1)) carol importable
      printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' $((step + 1)); } | _pull_both
    _same $((step + 1)) "$roster"
    _read_first bob 9; _read_first dave 2; _read_first alice 3
    _remote_frontier "$M_BOB" $((RANDOM % (step + 1))) $((step + 1))
    _same $((step + 1)) "$roster"
    _same $((step + 1)) "$roster" rename-bob
    _same $((step + 1)) "$roster"
  done
}

@test "read state: the new step gives the same frontiers and exact lists as the whole-history step, over random histories (seeds 11, 23)" {
  _equivalence_over_random_histories 11 23
}

@test "read state: the new step gives the same frontiers and exact lists as the whole-history step, over random histories (seeds 37, 41)" {
  _random_seeds_on_linux_only
  _equivalence_over_random_histories 37 41
}

@test "read state: the new step gives the same frontiers and exact lists as the whole-history step, over random histories (seeds 59, 67)" {
  _random_seeds_on_linux_only
  _equivalence_over_random_histories 59 67
}

@test "read state: the new step gives the same frontiers and exact lists as the whole-history step, over random histories (seeds 73, 89)" {
  _random_seeds_on_linux_only
  _equivalence_over_random_histories 73 89
}

# --- idle skip ------------------------------------------------------------------------------

@test "read state: a cycle in which nothing changed returns the stored answer, writes nothing and needs no writer lock" {
  { _rec 1 bob importable; _rec 2 carol importable; _rec 3 bob importable
    printf '{"type":"sync_pull_cursor","next_after":"3"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local first second rows_before rows_after db gate="$BATS_TEST_TMPDIR/holder-gate" pid
  first=$(_context 3 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ -n "$first" ]
  db=$(agmsg_db_path demo)
  rows_before=$(_prepared_rowids)
  # another writer holds the store's write lock for the whole cycle
  rm -f "$gate"
  printf 'BEGIN IMMEDIATE;\n.shell while [ ! -e %s ]; do sleep 0.1; done\nROLLBACK;\n' "$gate" | sqlite3 "$db" &
  pid=$!
  sleep 0.5
  kill -0 "$pid"
  second=$(_context 3 "" | AGMSG_BUSY_TIMEOUT=400 storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  : > "$gate"
  wait "$pid"
  rows_after=$(_prepared_rowids)
  [ "$first" = "$second" ]
  # the stored rows were not deleted and written again
  [ "$rows_before" = "$rows_after" ]
}

@test "read state: a changed context, a read mark, a new message and a moved base each make the next cycle work again" {
  { _rec 1 bob importable; _rec 2 carol importable
    printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local before
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  before=$(_prepared_rowids)
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" = "$before" ]
  # a different context (a rename)
  _context 2 "" rename-bob | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" != "$before" ]
  # a read mark
  before=$(_prepared_rowids)
  _context 2 "" rename-bob | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" = "$before" ]
  local ids
  ids=$(storage_history demo | jq -r 'select(.to=="bob")|.id')
  # shellcheck disable=SC2086
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" $ids >/dev/null
  _context 2 "" rename-bob | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" != "$before" ]
  # a new message above the cursor
  before=$(_prepared_rowids)
  { _rec 3 carol importable; printf '{"type":"sync_pull_cursor","next_after":"3"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _context 3 "" rename-bob | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" != "$before" ]
  # a base that moved
  before=$(_prepared_rowids)
  printf '%s\n%s\n' '{"type":"sync_read_snapshot","min_available_seq":"0","current_seq":"3"}' \
    '{"type":"sync_read_frontier","member_id":"'"$M_CAROL"'","server_seq":"1"}' |
    storage_sync_apply_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _context 3 "" rename-bob | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(_prepared_rowids)" != "$before" ]
}

# --- the counter is in the store, so another writer raises it too ----------------------------

@test "read state: a write by code that knows nothing of the counter still makes the next cycle work again (new, old, new)" {
  { _rec 1 bob importable; _rec 2 bob importable
    printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local db runs n0 first third
  db=$(agmsg_db_path demo)
  first=$(_context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$(printf '%s\n' "$first" | jq -r 'select(.type=="sync_read_frontier" and .member_id=="'"$M_BOB"'")|.server_seq')" = 0 ]
  runs=$(_prepared_rowids); n0=$(_dirty)
  # what an older install does when bob reads his mail: plain statements, no knowledge of the counter
  sqlite3 "$db" "INSERT INTO events(type,id,team,agent,msg_id,at)
      SELECT 'message_read','old-'||id,team,'bob',id,'2026-01-01T00:00:00Z' FROM events
       WHERE type='message_sent' AND to_agent='bob';
    UPDATE read_cursors SET local_position=(SELECT MAX(seq) FROM events) WHERE agent='bob';
    INSERT OR IGNORE INTO read_cursors(team,agent,local_position) SELECT 'demo','bob',MAX(seq) FROM events;"
  [ "$(_dirty)" != "$n0" ]
  third=$(_context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$(_prepared_rowids)" -gt "$runs" ]
  # bob's frontier moved on, because his mail is read
  [ "$(printf '%s\n' "$third" | jq -r 'select(.type=="sync_read_frontier" and .member_id=="'"$M_BOB"'")|.server_seq')" = 2 ]
}

@test "read state: what only raises an answer raises the counter, and what could lower one raises the low counter too" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local db low
  db=$(agmsg_db_path demo)
  _context 1 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  low() { sqlite3 "$db" "SELECT COALESCE((SELECT n_low FROM sync_read_dirty),0);"; }
  low=$(low)
  # a message above the cursor
  { _rec 2 bob importable; printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(low)" = "$low" ]
  # a read mark moving forward
  local ids
  ids=$(storage_history demo | jq -r 'select(.to=="bob")|.id' | sed -n 1p)
  # shellcheck disable=SC2086
  storage_read_cursor_consume demo bob "$(storage_watch_tip demo:bob)" $ids >/dev/null
  [ "$(low)" = "$low" ]
  # a held mapping changed, a mapping removed, a cursor moved back: each could lower an answer
  sqlite3 "$db" "UPDATE sync_messages SET wire_id=wire_id WHERE server_seq='2';"
  [ "$(low)" -gt "$low" ]
  low=$(low)
  sqlite3 "$db" "DELETE FROM sync_messages WHERE server_seq='2';"
  [ "$(low)" -gt "$low" ]
  low=$(low)
  sqlite3 "$db" "UPDATE read_cursors SET local_position=0;"
  [ "$(low)" -gt "$low" ]
}

# --- the short write and the lost check -----------------------------------------------------

_bump_n()     { echo "UPDATE sync_read_dirty SET n=n+1; INSERT INTO sync_read_dirty(local_team,n,n_low) SELECT 'demo',1,0 WHERE changes()=0;"; }
_bump_n_low() { echo "UPDATE sync_read_dirty SET n=n+1,n_low=n_low+1; INSERT INTO sync_read_dirty(local_team,n,n_low) SELECT 'demo',1,1 WHERE changes()=0;"; }

@test "read state: a change that lands between the snapshot and the write makes it work again once, and the answer is the fresh one" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local out sql="$BATS_TEST_TMPDIR/bump.sql" once="$BATS_TEST_TMPDIR/once"
  _bump_n > "$sql"
  : > "$once"
  # the seam raises the counter on the first attempt only
  out=$(_context 1 "" | AGMSG_TEST_READ_PREPARE_BETWEEN=".shell if [ -e '$once' ]; then rm '$once'; cp '$sql' '$sql.now'; else : > '$sql.now'; fi
.read '$sql.now'" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ -n "$out" ]
  [ ! -e "$once" ]
  refute grep -q sync_read_skipped <<<"$out"
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_read_frontier" and .member_id=="'"$M_BOB"'")|.server_seq')" = 0 ]
}

@test "read state: a counter that keeps moving skips the cycle, writes nothing, and says so; it never takes the long lock" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local out before
  _context 1 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  before=$(_prepared_rowids)
  # something that could lower an answer lands every time: all three attempts lose the check
  out=$(_context 1 "" rename-bob |
    AGMSG_TEST_READ_PREPARE_BETWEEN="$(_bump_n_low)" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1)
  [ "$(printf '%s\n' "$out" | jq -r '.type')" = sync_read_skipped ]
  [ "$(printf '%s\n' "$out" | jq -r '.reason')" = changed-while-preparing ]
  [ "$(_prepared_rowids)" = "$before" ]
}

@test "read state: changes that can only raise an answer do not stop the third attempt from writing its snapshot" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local out
  out=$(_context 1 "" |
    AGMSG_TEST_READ_PREPARE_BETWEEN="$(_bump_n)" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  refute grep -q sync_read_skipped <<<"$out"
  [ "$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_read_frontier" and .member_id=="'"$M_BOB"'")|.server_seq')" = 0 ]
}

@test "read state: a send is not held up while the answer is being worked out" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local gate="$BATS_TEST_TMPDIR/gate" started="$BATS_TEST_TMPDIR/started" pid
  rm -f "$gate" "$started"
  # the read phase waits on the gate INSIDE its snapshot; a send must go through meanwhile
  (
    _context 1 "" | AGMSG_TEST_READ_PREPARE_DURING=".shell : > '$started'; while [ ! -e '$gate' ]; do sleep 0.1; done" \
      storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  ) &
  pid=$!
  local i=0
  while [ ! -e "$started" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); done
  [ -e "$started" ]
  # still running, and a write to the same store is accepted
  kill -0 "$pid"
  AGMSG_BUSY_TIMEOUT=1500 storage_send demo alice bob "sent while preparing" >/dev/null
  kill -0 "$pid"
  : > "$gate"
  wait "$pid"
  [ "$(storage_history demo | jq -r 'select(.body=="sent while preparing")|.body')" = "sent while preparing" ]
}

# --- writers that know nothing of the counter, and a cycle that can never get through -----------

_frontier() { jq -r --arg m "$1" 'select(.type=="sync_read_frontier" and .member_id==$m)|.server_seq'; }

@test "read state: a base raised by a plain write (older code's apply) is never answered below" {
  { _rec 1 alice importable; _rec 2 bob importable; printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local first second
  first=$(_context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  # bob's own unread message at 2 stops him at 1
  [ "$(printf '%s\n' "$first" | _frontier "$M_BOB")" = 1 ]
  # an older install's read-apply: a plain UPDATE of the confirmed position, no read event, no cursor move
  sqlite3 "$(agmsg_db_path demo)" "UPDATE sync_read_members SET remote_server_seq='2' WHERE member_id='$M_BOB';"
  second=$(_context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$(printf '%s\n' "$second" | _frontier "$M_BOB")" = 2 ]
}

@test "read state: a member renamed or republished by another writer is not answered from the stale mark" {
  { _rec 1 alice importable; _rec 2 bob importable; _rec 3 carol importable
    printf '{"type":"sync_pull_cursor","next_after":"3"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local c third expected
  _context 3 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # another writer (the whole-history version) republishes the members and prepared rows for a changed context
  _context 3 "" rename-bob | storage_sync_prepare_read_state_reference demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  third=$(_context 3 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  expected=$(_context 3 "" | storage_sync_prepare_read_state_reference demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$third" = "$expected" ]
  [ "$(_prepared_runs)" -ge 2 ]
}

@test "read state: a base that moves after the snapshot is never written below, even on the last attempt" {
  { _rec 1 alice importable; _rec 2 bob importable; printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local out db seam
  db=$(agmsg_db_path demo)
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null   # the member rows exist
  # every attempt: something that can only raise an answer moves the counter; on the third the base moves too
  seam=".shell :
CREATE TABLE IF NOT EXISTS t_attempt(x);
INSERT INTO t_attempt VALUES(1);
INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES('demo',1,0) ON CONFLICT(local_team) DO UPDATE SET n=n+1;
UPDATE sync_read_members SET remote_server_seq='2' WHERE member_id='$M_BOB' AND (SELECT count(*) FROM t_attempt)>=3;"
  # a changed context, so the cycle has to work (the idle skip would otherwise answer)
  out=$(_context 3 "" | AGMSG_TEST_READ_PREPARE_BETWEEN="$seam" \
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$(printf '%s\n' "$out" | _frontier "$M_BOB")" = 2 ]
}

@test "read state: a cycle that is skipped again and again is computed under the lock after the third, once" {
  { _rec 1 bob importable; printf '{"type":"sync_pull_cursor","next_after":"1"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local i out seam
  seam="$(_bump_n_low)"
  for i in 1 2 3; do
    out=$(_context 1 "" | AGMSG_TEST_READ_PREPARE_BETWEEN="$seam" \
      storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
    grep -q sync_read_skipped <<<"$out"
  done
  out=$(_context 1 "" | AGMSG_TEST_READ_PREPARE_BETWEEN="$seam" \
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  refute grep -q sync_read_skipped <<<"$out"
  [ "$(printf '%s\n' "$out" | _frontier "$M_BOB")" = 0 ]
  # the locked cycle wrote, so the count started over
  [ "$(sqlite3 "$(agmsg_db_path demo)" "SELECT skips FROM sync_read_dirty;")" = 0 ]
  out=$(_context 2 "" | AGMSG_TEST_READ_PREPARE_BETWEEN="$seam" \
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  grep -q sync_read_skipped <<<"$out"
  [ "$(sqlite3 "$(agmsg_db_path demo)" "SELECT skips FROM sync_read_dirty;")" = 1 ]
}

@test "read state: a row whose team key is changed by a plain write counts for the team it left" {
  { _rec 1 bob importable; _rec 2 bob importable; printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } |
    storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local db before
  db=$(agmsg_db_path demo)
  sqlite3 "$db" "INSERT OR IGNORE INTO read_cursors(team,agent,local_position) VALUES('demo','bob',2);"
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # the read evidence of the team 'demo' is moved to another team: that can lower an answer for 'demo'
  before=$(_dirty)
  sqlite3 "$db" "UPDATE read_cursors SET team='elsewhere' WHERE team='demo' AND agent='bob';"
  [ "$(_dirty)" != "$before" ]
  [ "$(sqlite3 "$db" "SELECT n_low FROM sync_read_dirty WHERE local_team='demo';")" -gt "${before#*/}" ]
  before=$(_dirty)
  sqlite3 "$db" "UPDATE sync_messages SET local_team='elsewhere' WHERE server_seq='2';"
  [ "$(sqlite3 "$db" "SELECT n_low FROM sync_read_dirty WHERE local_team='demo';")" -gt "${before#*/}" ]
}

# --- the pin cache -------------------------------------------------------------------------------

_pins() { sqlite3 "$(agmsg_db_path demo)" "SELECT COALESCE(group_concat(agent||':'||bad||':'||kind,' '),'') FROM (SELECT * FROM sync_read_pin ORDER BY agent);"; }

# The same split as above: each seed is independent, and each half still has to show that the walk
# kept pins of both kinds for the members that never read.
_steps_with_members_that_never_read() {   # <seed>...
  local seed seq n r to roster page cur op holes hole rename pinned_seen=0 global_seen=0 own_seen=0 i p
  for seed in "$@"; do
    RANDOM=$seed
    _fresh_stores "$seed"
    n=$((20 + RANDOM % 10)); roster=""; page=""; holes=""
    for seq in $(seq 1 "$n"); do
      r=$((RANDOM % 12)); to=""
      case $r in
        0) holes="$holes $seq"; continue ;;                           # a hole, filled later
        1) roster="${roster:+$roster,}$seq"; continue ;;
        2) page="$page$(_rec "$seq" none malformed)"$'\n' ;;
        *) case $((RANDOM % 4)) in 0) to=alice ;; 1) to=bob ;; 2) to=carol ;; *) to=dave ;; esac
           page="$page$(_rec "$seq" "$to" importable)"$'\n' ;;
      esac
    done
    page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"%s"}' "$n")
    printf '%s\n' "$page" | _pull_both
    cur=$n; rename=""
    _same "$cur" "$roster" $rename
    for i in $(seq 1 14); do
      op=$((RANDOM % 7))
      case $op in
        0) cur=$((cur + 1))                                            # a new message above the tip
           case $((RANDOM % 4)) in 0) to=alice ;; 1) to=bob ;; 2) to=carol ;; *) to=dave ;; esac
           { _rec "$cur" "$to" importable; printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$cur"; } | _pull_both ;;
        1) _read_first bob $((1 + RANDOM % 3)) ;;                      # bob and dave read; alice and carol never do
        2) _read_first dave $((1 + RANDOM % 3)) ;;
        3) _remote_frontier "$M_BOB" $((RANDOM % (cur + 1))) "$cur" ;;
        4) set -- $holes                                                # a late arrival into a hole
           if [ "$#" -gt 0 ]; then
             hole=$1; shift; holes="$*"
             { _rec "$hole" carol importable; printf '{"type":"sync_pull_cursor","next_after":"%s"}\n' "$cur"; } | _pull_both
           fi ;;
        5) if [ -z "$rename" ]; then rename=rename-bob; else rename=""; fi ;;
        *) : ;;                                                         # nothing: an idle cycle
      esac
      _same "$cur" "$roster" $rename
      p=$(_pins); [ -z "$p" ] || pinned_seen=1
      case "$p" in *:global*) global_seen=1 ;; esac
      case "$p" in *:own*) own_seen=1 ;; esac
    done
  done
  # the walk did keep pins for the members that never read, so the comparison covered them
  [ "$pinned_seen" = 1 ]
  [ "$global_seen" = 1 ]
  [ "$own_seen" = 1 ]
}

@test "read state: with members that never read, every step of a random history still gives the answers of the whole-history step (seeds 5, 17)" {
  _steps_with_members_that_never_read 5 17
}

@test "read state: with members that never read, every step of a random history still gives the answers of the whole-history step (seeds 29, 43)" {
  _random_seeds_on_linux_only
  _steps_with_members_that_never_read 29 43
}

@test "read state: with members that never read, every step of a random history still gives the answers of the whole-history step (seeds 61, 77)" {
  _random_seeds_on_linux_only
  _steps_with_members_that_never_read 61 77
}

@test "read state: a pin is dropped when its message is read, when a late row arrives below it, and when its member is renamed or removed" {
  { _rec 1 bob importable; _rec 2 carol importable; _rec 3 carol importable; _rec 5 alice importable
    printf '{"type":"sync_pull_cursor","next_after":"5"}\n'; } | _pull_both
  # seq 4 is a hole: everyone is held at 3, and carol is also held by her own unread message at 2
  _same 5 ""
  _context 5 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ -n "$(_pins)" ]
  # the message is read: carol's pin must go and her frontier moves with the others
  _read_first carol 2
  _same 5 ""
  # a late arrival fills the hole: every pin below it must be recomputed
  { _rec 4 dave importable; printf '{"type":"sync_pull_cursor","next_after":"5"}\n'; } | _pull_both
  _same 5 ""
  # a rename and a removal of a pinned member
  _same 5 "" rename-bob
  _same 5 ""
  _context 5 "" | jq -c '.members|=map(select(.name!="carol"))|.local_agents|=map(select(.!="carol"))' |
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ "$(sqlite3 "$(agmsg_db_path demo)" "SELECT count(*) FROM sync_read_pin WHERE agent='carol';")" = 0 ]
  # one row per member, whatever happened
  [ "$(sqlite3 "$(agmsg_db_path demo)" "SELECT count(*)-count(DISTINCT member_id) FROM sync_read_pin;")" = 0 ]
}

@test "read state: a cycle with pinned members holds only the sequences above the members that are walked" {
  local seq page="" db held
  for seq in $(seq 1 40); do
    # carol never reads: her first message pins her at the start; alice reads everything she is sent
    case $((seq % 2)) in 0) page="$page$(_rec "$seq" carol importable)"$'\n' ;; *) page="$page$(_rec "$seq" alice importable)"$'\n' ;; esac
  done
  page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"40"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  db=$(agmsg_db_path demo)
  _read_first alice 100 2>/dev/null || true
  _context 40 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ -n "$(_pins)" ]
  # the confirmed bases of the members who can advance are at the tip; carol's is not
  sqlite3 "$db" "UPDATE sync_read_members SET remote_server_seq='39' WHERE member_id IN ('$M_ALICE','$M_BOB','$M_DAVE');"
  # one new message above the tip: the next cycle works the answer out, and carol's pin is reused
  { _rec 41 alice importable; printf '{"type":"sync_pull_cursor","next_after":"41"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  held="$BATS_TEST_TMPDIR/held.out"
  _context 41 "" | AGMSG_TEST_READ_PREPARE_DURING=".output $held
SELECT count(*) FROM read_held;
.output stdout" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # only the sequences above 39 are held, not the 40 messages of carol's span
  [ "$(cat "$held")" -le 3 ]
}

# A pinned member's reads are found from that member's read events. When the planner was free to
# choose, it walked every mapped message of the team and, for each, every read of the team: on a
# store of 48,500 messages a changed cycle took about eleven minutes, and nothing was pushed while it
# ran. The plan is asserted, not the time, so the test fails on that query at any store size.
@test "read state: a pinned member's reads are looked up by that member, not by every read of the team against every message" {
  local seq page="" db sql="$BATS_TEST_TMPDIR/prepare.sql" plan="$BATS_TEST_TMPDIR/plan.out"
  for seq in $(seq 1 40); do
    # carol never reads, so her first message pins her; alice reads everything she is sent
    case $((seq % 2)) in 0) page="$page$(_rec "$seq" carol importable)"$'\n' ;; *) page="$page$(_rec "$seq" alice importable)"$'\n' ;; esac
  done
  page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"40"}')
  printf '%s\n' "$page" | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  db=$(agmsg_db_path demo)
  _read_first alice 100 2>/dev/null || true
  _context 40 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  [ -n "$(_pins)" ]
  { _rec 41 alice importable; printf '{"type":"sync_pull_cursor","next_after":"41"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # the changed cycle's transaction, kept as it was sent, then planned again on the same store and rolled back
  _sqlite_exec_stdin() { printf '%s\n' "$2" > "$sql"; agmsg_sqlite_warm; printf '%s\n' "$2" | agmsg_sqlite -bail -batch "$1"; }
  _context 41 "" | AGMSG_TEST_READ_PREPARE_DURING="-- plan ends here" \
    storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  grep -q 'FROM pin_ok po' "$sql"
  # everything up to the pinned members' reads (the statement just before the test hook), then rolled back
  { printf '.eqp on\n'; sed '/^-- plan ends here$/q' "$sql"; printf 'ROLLBACK;\n'; } | sqlite3 "$db" > "$plan" 2>&1 || { cat "$plan" >&2; return 1; }
  grep -q 'events_read (type=? AND team=? AND agent=?' "$plan"
  # no lookup of the team's reads by type and team alone (the walk of every read)
  if grep -q 'events_read (type=? AND team=?)' "$plan"; then
    grep -n 'events_read' "$plan" >&2
    return 1
  fi
}

# --- a store left by the build that only had the idle skip, and pins with nothing of the member's own ---

@test "read state: a store whose mark table was made without the roster column is upgraded by one full cycle" {
  { _rec 1 alice importable; _rec 2 bob importable; printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } | _pull_both
  local db
  db=$(agmsg_db_path demo)
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # the exact table the landed build created: no roster column, and a row written under its algorithm
  # tag; that build stamped no sync schema revision
  sqlite3 "$db" "DROP TABLE sync_read_mark;
    CREATE TABLE sync_read_mark (
      local_team TEXT NOT NULL, server_instance_id TEXT NOT NULL, remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL, driver_generation TEXT NOT NULL, algo TEXT NOT NULL,
      n INTEGER NOT NULL, n_low INTEGER NOT NULL, ctx TEXT NOT NULL, ctx_raw TEXT NOT NULL DEFAULT '',
      runs INTEGER NOT NULL DEFAULT 1,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation));
    DROP TABLE sync_read_pin;
    INSERT INTO sync_read_mark SELECT '"demo"','$SERVER_ID','$TEAM_ID',1,
      (SELECT generation FROM sync_store_metadata),'read-v2',0,0,'x','x',5;
    DELETE FROM storage_metadata WHERE key='sync_schema_rev';"
  local out
  out=$(_context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 | _records)
  [ "$(printf '%s\n' "$out" | _frontier "$M_BOB")" = 1 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM pragma_table_info('sync_read_mark') WHERE name='roster';")" = 1 ]
  [ "$(sqlite3 "$db" "SELECT algo FROM sync_read_mark;")" = read-v3 ]
}

@test "read state: the schema step on an up-to-date store starts one sqlite3 and no tr" {
  local db shim="$BATS_TEST_TMPDIR/shim" log="$BATS_TEST_TMPDIR/spawn.log"
  _sqlite_sync_schema demo
  db=$(agmsg_db_path demo)
  mkdir -p "$shim"; : > "$log"
  printf '#!/bin/sh\necho sqlite3 >> "%s"\nexec "%s" "$@"\n' "$log" "$(command -v sqlite3)" > "$shim/sqlite3"
  printf '#!/bin/sh\necho tr >> "%s"\nexec "%s" "$@"\n' "$log" "$(command -v tr)" > "$shim/tr"
  chmod +x "$shim/sqlite3" "$shim/tr"
  PATH="$shim:$PATH" _sqlite_sync_read_dirty_schema "$db"
  [ "$(grep -c '^sqlite3$' "$log")" = 1 ]
  [ "$(grep -c '^tr$' "$log")" = 0 ]
}

# A counting stand-in for each named command, first on PATH; one line per start in <log>.
_count_shims() {   # <dir> <log> <command>...
  local dir="$1" log="$2" c; shift 2
  mkdir -p "$dir"; : > "$log"
  for c in "$@"; do
    printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$c" "$log" "$(command -v "$c")" > "$dir/$c"
    chmod +x "$dir/$c"
  done
}

@test "read state: a changed cycle checks and reads its context in one jq start (four jq in all, nine before)" {
  { _rec 1 bob importable; _rec 2 carol importable
    printf '{"type":"sync_pull_cursor","next_after":"2"}\n'; } | storage_sync_apply_pull demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  _context 2 "" | storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  local ctx shim="$BATS_TEST_TMPDIR/count-shim" log="$BATS_TEST_TMPDIR/count.log" runs
  ctx=$(_context 2 "1" rename-bob)
  runs=$(_prepared_runs)
  _count_shims "$shim" "$log" jq sqlite3
  printf '%s\n' "$ctx" | PATH="$shim:$PATH" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # it worked the answer out again (a changed cycle), not the stored-answer shortcut
  [ "$(_prepared_runs)" != "$runs" ]
  # the context check with its fields, the members list, the local agents and the output step:
  # four jq starts (nine when each field had its own call)
  [ "$(grep -c '^jq$' "$log")" -le 4 ]
}

@test "read state: a context that is two JSON values, or whose sequence is not plain digits, is refused as before" {
  local one two
  one=$(_context 2 "")
  two=$(printf '%s\n%s\n' "$one" "$one")
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$two"
  [ "$status" -eq 13 ]
  # a trailing newline after the digits was dropped when each field had its own call; still so
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(printf '%s\n' "$one" | jq -c '.current_seq="2\n"')"
  [ "$status" -eq 0 ]
  # a newline inside is refused, as before
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(printf '%s\n' "$one" | jq -c '.current_seq="2\n3"')"
  [ "$status" -eq 13 ]
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(printf '%s\n' "$one" | jq -c '.min_available_seq="\"0"')"
  [ "$status" -eq 13 ]
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(printf '%s\n' "$one" | jq -c '.roster_seqs=["end"]')"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q "roster_seqs is not a list"
  run storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 <<<"$(printf '%s\n' "$one" | jq -c '.roster_seqs=["01"]')"
  [ "$status" -eq 13 ]
  printf '%s\n' "$output" | grep -q "roster_seqs is not a list"
}

# The members table of the build before it had remote_agent, name_mismatch and blocked_reason.
_old_members_table() {
  sqlite3 "$1" "DROP TABLE sync_read_members;
    CREATE TABLE sync_read_members (
      local_team TEXT NOT NULL, server_instance_id TEXT NOT NULL, remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL, driver_generation TEXT NOT NULL, member_id TEXT NOT NULL,
      agent TEXT NOT NULL, active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1)),
      remote_server_seq TEXT NOT NULL DEFAULT '0', min_available_seq TEXT NOT NULL DEFAULT '0',
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,member_id),
      UNIQUE(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,agent));
    DELETE FROM storage_metadata WHERE key='sync_schema_rev';"
}

# A sqlite3 stand-in on PATH for the ALTER races: a call whose SQL adds <column> does what another
# process doing the same first run would have done (mode "winner-first": the real call runs once
# before this one, so this one fails on a duplicate column; mode "fail": it fails and adds nothing).
_alter_race_shim() {   # <column> <mode>
  local shim="$BATS_TEST_TMPDIR/race-shim" real
  real="$(command -v sqlite3)"
  mkdir -p "$shim"
  cat > "$shim/sqlite3" <<EOF
#!/bin/sh
case "\$*" in
  *"ADD COLUMN $1"*)
    if [ "$2" = winner-first ]; then "$real" "\$@" >/dev/null 2>&1; fi
    if [ "$2" = fail ]; then exit 1; fi
    exec "$real" "\$@" ;;
esac
exec "$real" "\$@"
EOF
  chmod +x "$shim/sqlite3"
  printf '%s' "$shim"
}

# The mark table of the build that had no roster column, in the db of team demo.
_old_mark_table() {
  sqlite3 "$1" "DROP TABLE sync_read_mark;
    CREATE TABLE sync_read_mark (
      local_team TEXT NOT NULL, server_instance_id TEXT NOT NULL, remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL, driver_generation TEXT NOT NULL, algo TEXT NOT NULL,
      n INTEGER NOT NULL, n_low INTEGER NOT NULL, ctx TEXT NOT NULL, ctx_raw TEXT NOT NULL DEFAULT '',
      runs INTEGER NOT NULL DEFAULT 1,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation));"
}

@test "read state: two upgrades of the same store at once: the one whose ALTER finds the column already added still succeeds" {
  local db
  _sqlite_sync_schema demo
  db=$(agmsg_db_path demo)
  _old_mark_table "$db"
  # the other process adds the column between this one's check and its ALTER
  PATH="$(_alter_race_shim roster winner-first):$PATH"
  run _sqlite_sync_read_dirty_schema "$db"
  [ "$status" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM pragma_table_info('sync_read_mark') WHERE name='roster';")" = 1 ]
}

@test "read state: an ALTER that fails with the column still missing is a failure of the schema step" {
  local db
  _sqlite_sync_schema demo
  db=$(agmsg_db_path demo)
  _old_mark_table "$db"
  PATH="$(_alter_race_shim roster fail):$PATH"
  run _sqlite_sync_read_dirty_schema "$db"
  [ "$status" -ne 0 ]
}

@test "read state: a whole schema call on an up-to-date store starts no cut and no grep for the member columns" {
  local shim="$BATS_TEST_TMPDIR/shim2" log="$BATS_TEST_TMPDIR/spawn2.log" c
  _sqlite_sync_schema demo
  mkdir -p "$shim"; : > "$log"
  for c in cut grep; do
    printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$c" "$log" "$(command -v "$c")" > "$shim/$c"
    chmod +x "$shim/$c"
  done
  PATH="$shim:$PATH" _sqlite_sync_schema demo
  [ ! -s "$log" ]
}

@test "read state: two first runs at once: the one whose member-column ALTER finds the columns already added still succeeds" {
  local db
  _sqlite_sync_schema demo
  db=$(agmsg_db_path demo)
  _old_members_table "$db"
  PATH="$(_alter_race_shim remote_agent winner-first):$PATH"
  run _sqlite_sync_schema demo
  [ "$status" -eq 0 ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name='remote_agent';")" = 1 ]
}

@test "read state: a member-column ALTER that fails with the columns still missing is a failure of the schema step" {
  local db
  _sqlite_sync_schema demo
  db=$(agmsg_db_path demo)
  _old_members_table "$db"
  PATH="$(_alter_race_shim remote_agent fail):$PATH"
  run _sqlite_sync_schema demo
  [ "$status" -ne 0 ]
}

@test "read state: a pin that is not the member's own unread message is kept and reused after a message above the tip" {
  local seq page="" db held
  # nobody here is addressed, so no member has an unread message of their own; a failed row at 11 stops everyone
  for seq in $(seq 1 40); do
    if [ "$seq" = 11 ]; then page="$page$(_rec "$seq" none malformed)"$'\n'
    else page="$page$(_rec "$seq" zed importable)"$'\n'; fi
  done
  page="$page"$(printf '{"type":"sync_pull_cursor","next_after":"40"}')
  printf '%s\n' "$page" | _pull_both
  db=$(agmsg_db_path demo)
  _same 40 ""
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_read_pin WHERE kind='global' AND bad=11;")" = 4 ]
  local runs
  runs=$(_prepared_runs)
  { _rec 41 zed importable; printf '{"type":"sync_pull_cursor","next_after":"41"}\n'; } | _pull_both
  held="$BATS_TEST_TMPDIR/held-global.out"
  _context 41 "" | AGMSG_TEST_READ_PREPARE_DURING=".output $held
SELECT count(*) FROM read_held;
.output stdout" storage_sync_prepare_read_state demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  # the cycle worked the answer out again, kept the four pins, and held nothing: all four were reused
  [ "$(_prepared_runs)" -gt "$runs" ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM sync_read_pin WHERE kind='global' AND bad=11;")" = 4 ]
  [ "$(cat "$held")" = 0 ]
  _same 41 ""
}
