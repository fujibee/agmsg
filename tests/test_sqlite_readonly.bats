#!/usr/bin/env bats
# agmsg_sqlite_capture_ro (lib/sqlite-output.sh): the shared helper that reads
# install.db -- a database agmsgd, a hook, or another command may still be
# writing -- without `sqlite3 -readonly`. On a live WAL database whose
# writer died uncleanly, -readonly can fail to even open the file ("attempt
# to write a readonly database" / "unable to open database file", measured
# and already documented in lib/codex-own-pane.sh's own comment), where a
# normal open with `pragma query_only=1` reads it fine and still refuses
# every write from this connection's own SQL. The caller-specific
# regressions (does a failed read get silently read as "off"?) live next to
# each caller's own test file; this one is the helper's own contract.

load test_helper

setup() {
  setup_test_env
}

@test "agmsg_sqlite_capture_ro: reads a row normally, with pragma query_only rather than -readonly" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  run bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro -cmd ".timeout 100" "'"$db"'" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 0 ]
  [ "$output" = "on" ]
}

@test "agmsg_sqlite_capture_ro: a failed read never looks like a successful empty one" {
  run bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro -cmd ".timeout 100" "'"$TEST_SKILL_DIR"'/does-not-exist/install.db" "SELECT desired FROM daemon_intent;"; echo "rc=$?"; echo "err=[$AGMSG_SQLITE_RO_ERR]"'
  grep -qE '^rc=[1-9]' <<<"$output"
  refute grep -qF "err=[]" <<<"$output"
}

@test "agmsg_sqlite_capture_ro never passes -readonly to sqlite3, where a plain -readonly open fails against the killed-writer stub" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  local stubbin="$TEST_SKILL_DIR/stubbin"
  mkdir -p "$stubbin"
  local real_sqlite3; real_sqlite3="$(command -v sqlite3)"
  cat > "$stubbin/sqlite3" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = "-readonly" ]; then
    echo "Error: in prepare, attempt to write a readonly database (8)" >&2
    exit 8
  fi
done
exec "$real_sqlite3" "\$@"
STUB
  chmod +x "$stubbin/sqlite3"

  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro -cmd ".timeout 100" "'"$db"'" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 0 ]
  [ "$output" = "on" ]

  # What this pins: the OLD call shape (a bare `sqlite3 -readonly ...`,
  # exactly what every caller used before this fix) fails against the same
  # stub and the same database -- the mutation that turns this red.
  run env PATH="$stubbin:$PATH" bash -c 'command sqlite3 -readonly -cmd ".timeout 100" "'"$db"'" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 8 ]
  grep -qF "attempt to write a readonly database" <<<"$output"
}
