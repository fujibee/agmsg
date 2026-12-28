#!/usr/bin/env bats
# agmsg_sqlite_capture_ro (lib/sqlite-output.sh): the shared helper that reads
# install.db -- a database agmsgd, a hook, or another command may still be
# writing -- without `sqlite3 -readonly`. On a live WAL database whose
# writer died uncleanly, -readonly can fail to even open the file (a
# read-only connection cannot rebuild a missing -shm or roll a WAL forward),
# where a normal open with `pragma query_only=1` reads it fine and still
# refuses every write from this connection's own SQL. That split has not
# been reproduced on demand on this machine or in CI; see the helper's own
# comment and the PR body. The caller-specific regressions (does a failed
# read get silently read as "off"?) live next to each caller's own test
# file; this one is the helper's own contract.

load test_helper

setup() {
  setup_test_env
}

@test "agmsg_sqlite_capture_ro: reads a row normally, with pragma query_only rather than -readonly" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  run bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 0 ]
  [ "$output" = "on" ]
}

@test "agmsg_sqlite_capture_ro: a failed read never looks like a successful empty one, and carries the real reason through the call's own stdout" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT);"
  # A real, distinctive sqlite3 error (ambiguous column / no such column),
  # not merely "some error happened" -- pins that the text crosses the
  # $(...) subshell boundary this function's own caller invokes it through,
  # not just that the exit code is nonzero.
  run bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; if out="$(agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT nope FROM daemon_intent;")"; then echo "status=ok out=[$out]"; else echo "status=fail out=[$out]"; fi'
  [ "$status" -eq 0 ]
  grep -qF "status=fail" <<<"$output"
  grep -qF "no such column" <<<"$output"
}

@test "agmsg_sqlite_capture_ro: a missing database file is refused without being opened, and stays absent" {
  local db="$TEST_SKILL_DIR/does-not-exist/install.db"
  [ ! -e "$db" ]
  run bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; if out="$(agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT desired FROM daemon_intent;")"; then echo "status=ok out=[$out]"; else echo "status=fail out=[$out]"; fi'
  [ "$status" -eq 0 ]
  grep -qF "status=fail" <<<"$output"
  grep -qF "is not there" <<<"$output"
  # The mutation this pins: a normal sqlite3 open CREATES a missing file --
  # the thing this test proves the helper never lets happen.
  [ ! -e "$db" ]
}

@test "agmsg_sqlite_capture_ro: exactly one sqlite3 invocation on the failure path -- no second call to race with a transient recovery" {
  # A first failing call plus a second call made only to re-fetch the
  # error text can disagree -- the first fails (the real condition), the
  # retry succeeds (exactly the WAL-recovery race this helper exists
  # for), and the second call's empty stderr then overwrites the real
  # failure with nothing, which every caller's "is the reason non-empty"
  # guard then swallows back into silence. Fixed by making exactly one
  # sqlite3 call, ever. This test counts the calls directly: if a
  # regression reintroduces the second call, this goes from 1 to 2 and
  # fails.
  local db="$TEST_SKILL_DIR/install.db"
  local stubbin="$TEST_SKILL_DIR/stubbin"
  local callcount="$TEST_SKILL_DIR/sqlite3-calls"
  mkdir -p "$stubbin"
  : > "$db"
  : > "$callcount"
  cat > "$stubbin/sqlite3" <<STUB
#!/usr/bin/env bash
printf 'x' >> "$callcount"
echo "Error: database is locked" >&2
exit 5
STUB
  chmod +x "$stubbin/sqlite3"

  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; if out="$(agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT desired FROM daemon_intent;")"; then echo "status=ok out=[$out]"; else echo "status=fail out=[$out]"; fi'
  [ "$status" -eq 0 ]
  grep -qF "status=fail" <<<"$output"
  grep -qF "database is locked" <<<"$output"
  refute grep -qF "out=[]" <<<"$output"
  [ "$(wc -c < "$callcount" | tr -d ' ')" -eq 1 ]
}

@test "agmsg_sqlite_capture_ro: a tty stdin with an interactive init file never leaks its banner into the value" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  command -v script >/dev/null || skip "no script (pty helper)"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  local initfile="$TEST_SKILL_DIR/sqliterc-init"
  : > "$initfile"

  # A real sqlite3, a real tty (via `script`, the portable pty allocator),
  # and -init standing in for an interactive user's ~/.sqliterc: with an
  # init file and a tty stdin, sqlite3 itself prints "-- Loading
  # resources from <path>" to stderr before running any SQL, whether or
  # not -batch is given a -init file at all. Without stderr split into
  # its own file, that banner line lands IN the captured value ahead of
  # the real row.
  local cmd='source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro "'"$db"'" -init "'"$initfile"'" "SELECT desired FROM daemon_intent;"'
  if script --version 2>/dev/null | grep -q util-linux; then
    run script -qec "bash -c '$cmd'" /dev/null
  else
    run script -q /dev/null bash -c "$cmd"
  fi
  [ "$status" -eq 0 ]
  grep -qF "on" <<<"$output"
  refute grep -qF "Loading resources" <<<"$output"
}

@test "agmsg_sqlite_capture_ro: the error file is made exclusively (mktemp, mode 600), beside the database, not a predictable shared-/tmp name" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  command -v mktemp >/dev/null || skip "no mktemp"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT);"
  # A stub `rm` that records what it was asked to delete instead of
  # deleting it, so the error file can still be inspected after the
  # helper's own cleanup line runs -- the helper's behavior, under test,
  # is unaffected by this (it only ever shells out to `rm -f`, same as
  # always; it never checks what rm did).
  local stubbin="$TEST_SKILL_DIR/stubbin2"
  mkdir -p "$stubbin"
  cat > "$stubbin/rm" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in -*) ;; *) printf '%s\\n' "\$a" >> "$TEST_SKILL_DIR/rm-targets" ;; esac
done
STUB
  chmod +x "$stubbin/rm"
  : > "$TEST_SKILL_DIR/rm-targets"

  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT nope FROM daemon_intent;"'
  [ "$status" -ne 0 ]

  local errf; errf="$(head -n 1 "$TEST_SKILL_DIR/rm-targets")"
  [ -n "$errf" ]
  # Beside the database, never a shared /tmp path.
  [ "${errf#"$db".ro-err.}" != "$errf" ]
  # mktemp's own default mode, not whatever the ambient umask would have
  # given a bare `2>path` redirect.
  [ "$(stat -c %a "$errf" 2>/dev/null || stat -f %Lp "$errf" 2>/dev/null)" = "600" ]
}

@test "agmsg_sqlite_capture_ro: a planted symlink at the exact error-file path is never followed or truncated" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  command -v mktemp >/dev/null || skip "no mktemp"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  # mktemp's own exclusive-create contract is what the fix leans on: given
  # a template, it refuses to hand back a name that already exists --
  # whether that name is a symlink an attacker planted or a plain file --
  # rather than opening through it. Pin that contract directly, on the
  # exact template this helper uses, so a future mktemp replacement (or a
  # mis-port to a system whose mktemp lacks O_EXCL) is caught here rather
  # than discovered as a live symlink-following bug.
  local sentinel="$TEST_SKILL_DIR/sentinel-target"
  printf 'sentinel-untouched' > "$sentinel"
  local planted="$db.ro-err.AAAAAA"
  ln -s "$sentinel" "$planted"

  run mktemp "$planted"
  [ "$status" -ne 0 ]
  [ -L "$planted" ]
  [ "$(cat "$sentinel")" = sentinel-untouched ]
}

@test "agmsg_sqlite_capture_ro: a successful read after a forced mktemp failure is reported success, even with a nonzero rc already in the caller's scope" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  command -v mktemp >/dev/null || skip "no mktemp"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
  local stubbin="$TEST_SKILL_DIR/stubbin4"
  mkdir -p "$stubbin"
  cat > "$stubbin/mktemp" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
  chmod +x "$stubbin/mktemp"

  run env PATH="$stubbin:$PATH" bash -c '
    rc=7
    source "'"$SCRIPTS"'/lib/sqlite-output.sh"
    if out="$(agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT desired FROM daemon_intent;")"; then
      printf "%s" "$out"
    else
      printf "FAILED: %s" "$out"
      exit 1
    fi
  '
  [ "$status" -eq 0 ]
  [ "$output" = "on" ]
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

  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/sqlite-output.sh"; agmsg_sqlite_capture_ro "'"$db"'" -cmd ".timeout 100" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 0 ]
  [ "$output" = "on" ]

  # What this pins: the OLD call shape (a bare `sqlite3 -readonly ...`,
  # exactly what every caller used before this fix) fails against the same
  # stub and the same database -- the mutation that turns this red.
  run env PATH="$stubbin:$PATH" bash -c 'command sqlite3 -readonly -cmd ".timeout 100" "'"$db"'" "SELECT desired FROM daemon_intent;"'
  [ "$status" -eq 8 ]
  grep -qF "attempt to write a readonly database" <<<"$output"
}

@test "agmsg_daemon_intent_read never passes -readonly to sqlite3, so a record the killed-writer stub refuses to open read-only is still read" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  local db="$TEST_SKILL_DIR/install.db"
  sqlite3 "$db" "CREATE TABLE daemon_intent (desired TEXT, op_gen INTEGER); INSERT INTO daemon_intent VALUES ('on', 7);"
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

  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/daemon-intent.sh"; agmsg_daemon_intent_read "'"$db"'" 100 "desired || \"|\" || op_gen"'
  [ "$status" -eq 0 ]
  [ "$output" = "on|7" ]

  # The read still refuses to change anything, and a missing record is still not created.
  run env PATH="$stubbin:$PATH" bash -c 'source "'"$SCRIPTS"'/lib/daemon-intent.sh"; agmsg_daemon_intent_read "'"$TEST_SKILL_DIR"'/none.db" 100 desired'
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_SKILL_DIR/none.db" ]
}
