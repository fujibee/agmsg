#!/usr/bin/env bats
#
# The sync schema step runs once per store revision, not once per driver call: a store stamped
# with the current storage and sync revisions, and holding a generation, skips it with one read.
# Anything else runs the full step as before, and the stamp is written only after it succeeds.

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
  PREPARE='{"type":"sync_prepare","envelope_v":1,"cipher":"none","key_id":null,"max_blob_bytes":1048576,"allow_new":true}'
  DB="$(agmsg_db_path demo)"
  EMPTY_PAGE='{"type":"sync_read_ranges_page","min_available_seq":"0","current_seq":"0","items":[]}'
}

teardown() { teardown_test_env; }

_db() { sqlite3 "$DB" "$1" | tr -d '\r'; }

# One driver process, as the engine starts it; prints the sqlite3 starts it made (excluding the
# escape probe, handed over as the engine does).
_driver_starts() {   # <op> [stdin]
  local shim="$BATS_TEST_TMPDIR/shim" log="$BATS_TEST_TMPDIR/sqlite-log" real hint=off
  real="$(command -v sqlite3)"; mkdir -p "$shim"; : > "$log"
  # the answer this machine's sqlite3 gives, as the engine would hand it over
  if "$real" -escape off :memory: "SELECT 1;" >/dev/null 2>&1; then hint=on; fi
  printf '#!/usr/bin/env bash\nprintf "x\\n" >> "%s"\nexec "%s" "$@"\n' "$log" "$real" > "$shim/sqlite3"
  chmod +x "$shim/sqlite3"
  printf '%s\n' "${2:-}" | AGMSG_INTERNAL_SQLITE_ESCAPE="$hint" PATH="$shim:$PATH" \
    bash "$SCRIPTS/internal/storage-sync-driver.sh" "$1" demo "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
  wc -l < "$log" | tr -d ' '
}

@test "sync schema rev: the functions that make the sync schema match the revision they are stamped with" {
  # A change to either function changes this checksum. Bump _SQLITE_SYNC_SCHEMA_REV with it and add
  # a line for the new revision below; never edit an earlier line, since a store stamped with the old
  # number must run the new step. If schema statements ever move into a helper these functions call,
  # that helper joins the awk list.
  local sum known
  sum=$(awk '/^_sqlite_sync_schema_apply\(\) \{/,/^\}/; /^_sqlite_sync_read_dirty_schema\(\) \{/,/^\}/' \
    "$SCRIPTS/drivers/storage/sqlite-sync.sh" | cksum | tr -s ' ' | cut -d' ' -f1)
  known='1 1130087284
2 2425848066'
  # the newest line is the current revision, and no two revisions share a checksum
  [ "$(printf '%s\n' "$known" | tail -n 1)" = "$_SQLITE_SYNC_SCHEMA_REV $sum" ]
  [ "$(printf '%s\n' "$known" | cut -d' ' -f2 | sort | uniq -d)" = "" ]
}

@test "sync schema rev: the first call runs the step and stamps the store; later driver calls skip it with one read" {
  [ "$(_db "SELECT COUNT(*) FROM storage_metadata WHERE key='sync_schema_rev';")" = 0 ]
  local first second
  first=$(_driver_starts read-ranges-apply "$EMPTY_PAGE")
  [ "$(_db "SELECT value FROM storage_metadata WHERE key='sync_schema_rev';")" = 2 ]
  second=$(_driver_starts read-ranges-apply "$EMPTY_PAGE")
  [ "$second" -lt "$first" ] || { echo "first=$first second=$second" >&2; return 1; }
  # one read for the schema step, then the apply itself
  [ "$second" -eq 2 ] || { echo "second=$second" >&2; return 1; }
}

@test "sync schema rev: a store migrated by another install under a running engine gets the full step on the next call" {
  _sqlite_sync_schema demo
  [ "$(_db "SELECT value FROM storage_metadata WHERE key='sync_schema_rev';")" = 2 ]
  # an install of another revision rewrote the stamp and its tables between two calls
  _db "UPDATE storage_metadata SET value='0' WHERE key='sync_schema_rev'; DROP TABLE sync_read_dirty;"
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" read-ranges-apply demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$EMPTY_PAGE"
  [ "$status" -eq 0 ]
  # the step ran: the table is back and the stamp is current again
  [ "$(_db "SELECT COUNT(*) FROM sqlite_master WHERE name='sync_read_dirty';")" = 1 ]
  [ "$(_db "SELECT value FROM storage_metadata WHERE key='sync_schema_rev';")" = 2 ]
  # a store an older build wrote, with no stamp at all, runs it too
  _db "DELETE FROM storage_metadata WHERE key='sync_schema_rev'; DROP TABLE sync_read_dirty;"
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" read-ranges-apply demo "$SERVER_ID" "$TEAM_ID" 1 <<< "$EMPTY_PAGE"
  [ "$status" -eq 0 ]
  [ "$(_db "SELECT COUNT(*) FROM sqlite_master WHERE name='sync_read_dirty';")" = 1 ]
  [ "$(_db "SELECT value FROM storage_metadata WHERE key='sync_schema_rev';")" = 2 ]
}

@test "sync schema rev: a stamp without a generation, or a failed read, never skips the step" {
  _sqlite_sync_schema demo
  _db "DELETE FROM sync_store_metadata;"
  _SQLITE_SYNC_SCHEMA_DB=; _SQLITE_SYNC_GENERATION=
  _sqlite_sync_schema demo
  [ -n "$(_db "SELECT generation FROM sync_store_metadata;")" ]
  [ "$(_sqlite_sync_generation demo)" = "$(_db "SELECT generation FROM sync_store_metadata;")" ]
  # the storage revision no longer current: the step runs (storage_init included)
  _db "PRAGMA user_version=0;"
  _SQLITE_SYNC_SCHEMA_DB=; _SQLITE_SYNC_GENERATION=
  _sqlite_sync_schema demo
  [ "$(_db "PRAGMA user_version;")" = "$_AGMSG_STORAGE_SCHEMA_REV" ]
}

@test "sync schema rev: a resync between two calls of a running engine leaves the next call working on the same generation" {
  storage_send demo alice bob "local survives retention" >/dev/null
  printf '%s\n' "$PREPARE" | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100 >/dev/null
  local before after
  before=$(bash "$SCRIPTS/internal/storage-sync-driver.sh" resync-status demo "$SERVER_ID" "$TEAM_ID" 1 5 </dev/null | jq -r .driver_generation)
  bash "$SCRIPTS/internal/storage-sync-driver.sh" resync demo "$SERVER_ID" "$TEAM_ID" 1 \
    <<< '{"type":"sync_resync","expected_transport_cursor":"0","min_available_seq":"5","current_seq":"7","reason":"retention-gap-accepted"}' >/dev/null
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" resync-status demo "$SERVER_ID" "$TEAM_ID" 1 5 </dev/null
  [ "$status" -eq 0 ]
  after=$(jq -r .driver_generation <<< "$output")
  [ "$after" = "$before" ]
  [ "$(jq -r .transport_cursor <<< "$output")" = 5 ]
}

@test "sync schema rev: a failed step says what sqlite3 said, on one line, and stamps nothing" {
  _sqlite_sync_schema demo
  # a table where the step wants an index of that name: its statement fails, the rest of the step does not run
  _db "DELETE FROM storage_metadata WHERE key='sync_schema_rev'; DROP INDEX sync_quarantine_seq_int; CREATE TABLE sync_quarantine_seq_int(x);"
  _SQLITE_SYNC_SCHEMA_DB=; _SQLITE_SYNC_GENERATION=
  run _sqlite_sync_schema demo
  [ "$status" -eq 13 ] || { echo "status=$status output=$output" >&2; return 1; }
  [ "$(printf '%s\n' "$output" | grep -c 'failed at')" -eq 1 ]
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  printf '%s\n' "$output" | grep -Eq '^agmsg: sqlite-sync: _sqlite_sync_schema_apply failed at sqlite-sync\.sh:[0-9]+: .*already a table named sync_quarantine_seq_int'
  [ "$(printf '%s' "$output" | LC_ALL=C tr -d '[:print:]' | wc -c | tr -d ' ')" -eq 0 ]
  [ "$(_db "SELECT COUNT(*) FROM storage_metadata WHERE key='sync_schema_rev';")" = 0 ]
  # put back: the next call runs the step whole and stamps
  _db "DROP TABLE sync_quarantine_seq_int;"
  _sqlite_sync_schema demo
  [ "$(_db "SELECT value FROM storage_metadata WHERE key='sync_schema_rev';")" = 2 ]
}
