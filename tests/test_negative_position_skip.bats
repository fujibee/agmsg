#!/usr/bin/env bats

load test_helper

# A legacy message (history projected from the old `messages` table) sits at a
# NEGATIVE local position. When such a row cannot be sent (here: a recipient
# name the wire does not accept), cycle 1 reports it as skipped; from cycle 2 the
# engine hands its position back as skip_positions (and, on a retry cycle, as
# recheck_positions). The driver must accept a negative position there.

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
}

teardown() { teardown_test_env; }

prepare_with() {
  # $1 = extra JSON members for the prepare record (may be empty)
  printf '%s\n' "{\"type\":\"sync_prepare\",\"envelope_v\":1,\"cipher\":\"none\",\"key_id\":null,\"max_blob_bytes\":1048576,\"allow_new\":true$1}" \
    | storage_sync_prepare_push demo "$SERVER_ID" "$TEAM_ID" 1 100
}

seed_legacy_with_bad_recipient() {
  local db; db=$(agmsg_db_path demo)
  agmsg_sqlite "$db" "
    PRAGMA user_version=0;
    DELETE FROM storage_metadata WHERE key='read_cursor_v1';
    INSERT INTO messages(team,from_agent,to_agent,body,created_at) VALUES
      ('demo','alice','bob','legacy one','2026-01-01T00:00:00Z'),
      ('demo','alice','bad/name','legacy two','2026-01-02T00:00:00Z'),
      ('demo','alice','bob','legacy three','2026-01-03T00:00:00Z');
  " >/dev/null
  storage_init demo >/dev/null
}

@test "negative position: cycle 1 reports a legacy row it cannot send, at a negative position" {
  seed_legacy_with_bad_recipient
  local out pos
  out=$(prepare_with "")
  [ "$(printf '%s\n' "$out" | grep -c '"type":"sync_skipped"')" = 1 ]
  pos=$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_skipped") | .local_position')
  case "$pos" in -[0-9]*) ;; *) printf 'expected a negative position, got %s\n' "$pos" >&2; return 1 ;; esac
}

@test "negative position: cycle 2 hands the skipped position back and is not refused" {
  seed_legacy_with_bad_recipient
  local out pos
  out=$(prepare_with "")
  pos=$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_skipped") | .local_position')
  [ -n "$pos" ]
  # What the engine sends from its second prepare on.
  run prepare_with ",\"skip_positions\":[$pos]"
  if [ "$status" -ne 0 ]; then printf 'skip_positions [%s] refused, status %s\n' "$pos" "$status" >&2; fi
  [ "$status" -eq 0 ]
  # The skipped row is not offered again, the good ones still are.
  [ "$(printf '%s\n' "$output" | grep -c '"type":"sync_skipped"')" = 0 ]
}

@test "negative position: a retry cycle rechecks the skipped position and is not refused" {
  seed_legacy_with_bad_recipient
  local out pos
  out=$(prepare_with "")
  pos=$(printf '%s\n' "$out" | jq -r 'select(.type=="sync_skipped") | .local_position')
  run prepare_with ",\"skip_positions\":[$pos],\"recheck_positions\":[$pos]"
  if [ "$status" -ne 0 ]; then printf 'recheck_positions [%s] refused, status %s\n' "$pos" "$status" >&2; fi
  [ "$status" -eq 0 ]
  # Still unsendable, so it is reported again by the recheck.
  [ "$(printf '%s\n' "$output" | grep -c '"type":"sync_skipped"')" = 1 ]
}

@test "negative position: malformed position lists are still refused" {
  local bad
  # Each element is interpolated into SQL, so anything but an integer (an
  # optional leading minus allowed) is refused, as is an empty element.
  for bad in '["-"]' '["--1"]' '["1-"]' '[" 1"]' '["1;x"]' '["1","",2]' '[1.5]'; do
    run prepare_with ",\"skip_positions\":$bad"
    if [ "$status" -ne 13 ]; then printf 'skip_positions %s: status %s, expected 13\n' "$bad" "$status" >&2; return 1; fi
    run prepare_with ",\"recheck_positions\":$bad"
    if [ "$status" -ne 13 ]; then printf 'recheck_positions %s: status %s, expected 13\n' "$bad" "$status" >&2; return 1; fi
  done
  # Well-formed lists, negative and positive mixed, are taken.
  run prepare_with ',"skip_positions":[-3,-2,5],"recheck_positions":[-2]'
  [ "$status" -eq 0 ]
}
