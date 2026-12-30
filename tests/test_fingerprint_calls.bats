#!/usr/bin/env bats

# The two read-only calls an idle sync engine makes every cycle (push-fingerprint and
# read-ranges-fingerprint) through the real driver adapter: what they print and exit with, and how
# many processes a call that ends ok starts. A quiet cycle used to start 17 (9 and 8); it starts the
# adapter's bash and two sqlite3 per call.

bats_require_minimum_version 1.5.0
load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  export AGMSG_STORAGE_DRIVER=sqlite
  # The adapter names its working file under TMPDIR: keep it where this test can look.
  export TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  storage_init demo >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  PREPARE='{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true}'
  ADAPTER="$SCRIPTS/internal/storage-sync-driver.sh"
}

teardown() { teardown_test_env; }

bind() {
  printf '%s\n' "$PREPARE" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100 >/dev/null
}

outcome_files() { find "$TMPDIR" -maxdepth 1 -name 'agmsg-outcome.*' | wc -l | tr -d ' '; }

# The check the two calls ran through `printf | grep -Eq` before: the shell's own matcher must give
# the same answer on every input, including the ones grep answered by line.
@test "fingerprint calls: the id check answers as the grep it replaced did, on damaged ids too" {
  local re='^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
  local V=01a2c4c5-3bfc-73e4-9bcb-1b4405d8f88a c want got n=0
  while IFS= read -r -d '' c; do
    n=$((n + 1))
    if printf '%s\n' "$c" | grep -Eq "$re"; then want=0; else want=1; fi
    if _sqlite_sync_uuid7 "$c"; then got=0; else got=1; fi
    [ "$want" = "$got" ] || { printf 'differs for %q: grep %s shell %s\n' "$c" "$want" "$got" >&2; return 1; }
  done < <(printf '%s\0' \
    "$V" "" " $V" "$V " "$(printf '%s' "$V" | tr a-f A-F)" "${V/-7/-4}" "${V/9bcb/cbcb}" "${V:0:35}" "${V}0" "x$V" \
    "garbage
$V" "$V
garbage" "$V
" "
$V" "
" "a
b
c" "$V$(printf '\r')" "01a2c4c53bfc73e49bcb1b4405d8f88a" "é$V")
  [ "$n" -ge 15 ] || { echo "only $n cases" >&2; return 1; }
}

@test "fingerprint calls: both print what the functions print, and the second call is the same" {
  bind
  local op fn direct first again
  for op in push-fingerprint read-ranges-fingerprint; do
    case "$op" in
      push-fingerprint) fn=storage_sync_push_fingerprint ;;
      *) fn=storage_sync_read_ranges_fingerprint ;;
    esac
    direct="$("$fn" demo "$SERVER_ID" "$TEAM_ID" 1)"
    first="$(bash "$ADAPTER" "$op" demo "$SERVER_ID" "$TEAM_ID" 1)"
    again="$(bash "$ADAPTER" "$op" demo "$SERVER_ID" "$TEAM_ID" 1)"
    [ -n "$direct" ]
    [ "$first" = "$direct" ]
    [ "$again" = "$direct" ]
  done
  [ "$(outcome_files)" -eq 0 ]
}

@test "fingerprint calls: before the first prepare the push call fails as it did (no sync table) and the ranges call says null" {
  # What the engine reads as "unknown" and answers with a real prepare.
  run --separate-stderr bash "$ADAPTER" push-fingerprint demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  grep -q 'no such table: sync_store_metadata' <<<"$stderr"
  run bash "$ADAPTER" read-ranges-fingerprint demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$output" = '{"type":"sync_read_ranges_fingerprint","fingerprint":null}' ]
}

@test "fingerprint calls: a damaged id or protocol is refused with 13 and the same line as before, a lines-valid one is not" {
  bind
  local op bad
  for op in push-fingerprint read-ranges-fingerprint; do
    for bad in "$(printf '%s' "$SERVER_ID" | tr a-f A-F)" 018f3f7e-0000-4000-8000-000000000000 \
               018f3f7e-0000-7000-c000-000000000000 "" 018f3f7e-0000-7000-8000-00000000000; do
      run --separate-stderr bash "$ADAPTER" "$op" demo "$bad" "$TEAM_ID" 1
      [ "$status" -eq 13 ] || { printf '%s %q: %s\n' "$op" "$bad" "$status" >&2; return 1; }
      [ -z "$output" ]
      grep -q 'failed at sqlite-sync\.sh:[0-9]' <<<"$stderr"
    done
    run --separate-stderr bash "$ADAPTER" "$op" demo "$SERVER_ID" "$TEAM_ID" x
    [ "$status" -eq 13 ]
    run --separate-stderr bash "$ADAPTER" "$op" demo "$SERVER_ID" "$TEAM_ID" ""
    [ "$status" -eq 13 ]
    # grep answered by line: a value whose second line is a valid id passed, and still does.
    run --separate-stderr bash "$ADAPTER" "$op" demo "garbage
$SERVER_ID" "$TEAM_ID" 1
    [ "$status" -eq 0 ]
  done
  [ "$(outcome_files)" -eq 0 ]
}

@test "fingerprint calls: a store another connection holds is busy (11) for the push call, as before, and nothing is left behind" {
  bind
  local db holder
  db=$(agmsg_db_path demo)
  ( printf 'PRAGMA locking_mode=EXCLUSIVE;\nBEGIN EXCLUSIVE;\nSELECT 1;\n'; sleep 3; printf 'COMMIT;\n' ) | sqlite3 "$db" >/dev/null 2>&1 &
  holder=$!
  sleep 0.5
  export AGMSG_BUSY_TIMEOUT=200
  run --separate-stderr bash "$ADAPTER" push-fingerprint demo "$SERVER_ID" "$TEAM_ID" 1
  unset AGMSG_BUSY_TIMEOUT
  wait "$holder" || true
  [ "$status" -eq 11 ]
  [ -z "$output" ]
  grep -q 'push-fingerprint: the store is busy' <<<"$stderr"
  [ "$(outcome_files)" -eq 0 ]
  # Once the other connection is gone the same call answers.
  run bash "$ADAPTER" push-fingerprint demo "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ -n "$output" ]
}

@test "fingerprint calls: an outcome name that is already a link is not written through, and a free name is made exclusively" {
  local link="$TMPDIR/agmsg-outcome.planted"
  printf 'untouched\n' > "$BATS_TEST_TMPDIR/watched"
  ln -s "$BATS_TEST_TMPDIR/watched" "$link"
  run bash -c 'source "$1/lib/storage.sh"; AGMSG_SQLITE_OUTCOME_LAZY=1 AGMSG_SQLITE_OUTCOME_FILE="$2" agmsg_sqlite :memory: "SELECT * FROM no_such_table"' _ "$SCRIPTS" "$link"
  [ "$status" -ne 0 ]
  [ "$(cat "$BATS_TEST_TMPDIR/watched")" = untouched ]
  rm -f "$link"
  # A free name: nothing is made for a statement that ended ok, the word is made for one that did not.
  local free="$TMPDIR/agmsg-outcome.free"
  bash -c 'source "$1/lib/storage.sh"; AGMSG_SQLITE_OUTCOME_LAZY=1 AGMSG_SQLITE_OUTCOME_FILE="$2" agmsg_sqlite :memory: "SELECT 1" >/dev/null' _ "$SCRIPTS" "$free"
  [ ! -e "$free" ]
  run bash -c 'source "$1/lib/storage.sh"; AGMSG_SQLITE_OUTCOME_LAZY=1 AGMSG_SQLITE_OUTCOME_FILE="$2" agmsg_sqlite :memory: "SELECT * FROM no_such_table"' _ "$SCRIPTS" "$free"
  [ "$status" -ne 0 ]
  [ "$(cat "$free")" = failed ]
  rm -f "$free"
}

# Counting shims: each logs one line and runs the real program by ABSOLUTE path (a shim that looks
# its own name up on PATH starts itself again).
make_shims() {
  local dir="$BATS_TEST_TMPDIR/shims" prog real
  mkdir -p "$dir"
  : > "$BATS_TEST_TMPDIR/starts.log"
  for prog in mktemp rm grep sqlite3 sed cat tr dirname jq; do
    real="$(command -v "$prog" 2>/dev/null)" || continue
    case "$real" in "$dir"/*) continue ;; esac
    printf '#!/bin/bash\necho %s >> "%s"\nexec "%s" "$@"\n' "$prog" "$BATS_TEST_TMPDIR/starts.log" "$real" > "$dir/$prog"
    chmod +x "$dir/$prog"
  done
  SHIM_DIR="$dir"
}

count_of() { grep -c "^$1\$" "$BATS_TEST_TMPDIR/starts.log" || true; }

@test "fingerprint calls: a call that ends ok starts no mktemp, rm or grep, and two sqlite3 (the partition and the SELECT)" {
  bind
  make_shims
  local op
  for op in push-fingerprint read-ranges-fingerprint; do
    : > "$BATS_TEST_TMPDIR/starts.log"
    PATH="$SHIM_DIR:$PATH" bash "$ADAPTER" "$op" demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
    [ "$(count_of mktemp)" -eq 0 ] || { cat "$BATS_TEST_TMPDIR/starts.log" >&2; return 1; }
    [ "$(count_of rm)" -eq 0 ]
    [ "$(count_of grep)" -eq 0 ]
    [ "$(count_of sqlite3)" -eq 2 ] || { printf '%s: ' "$op" >&2; cat "$BATS_TEST_TMPDIR/starts.log" >&2; return 1; }
  done
  [ "$(outcome_files)" -eq 0 ]
}

# The other operations keep what they had: the file made up front, and both removals.
@test "fingerprint calls: the other operations still make their file up front and remove it" {
  bind
  make_shims
  : > "$BATS_TEST_TMPDIR/starts.log"
  PATH="$SHIM_DIR:$PATH" bash "$ADAPTER" history-position demo >/dev/null
  [ "$(count_of mktemp)" -ge 1 ]
  [ "$(count_of rm)" -ge 1 ]
  [ "$(outcome_files)" -eq 0 ]
}
