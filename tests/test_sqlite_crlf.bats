#!/usr/bin/env bats

# Regression coverage for a Windows-only sqlite3.exe behavior that this
# machine (Linux) cannot reproduce on its own: multi-row SELECT output
# separates rows with \r\n, not \n. Measured on real Windows hardware
# (sqlite3.exe 3.53.4) and reported against inbox.sh's mark-as-read step --
# see scripts/lib/storage.sh's agmsg_sqlite() for the full writeup. This
# file exercises the fix with a PATH-shimmed sqlite3 stub that reproduces
# the \r\n row separator deterministically on Linux, the same "wrapper
# script ahead of the real binary on PATH" technique test_watch_once.bats
# already uses for its slow-awk shim.
#
# No issue number yet -- this was found independently of #777 while
# verifying #777's own fix on Windows hardware, and has not been filed
# upstream.

load test_helper

setup() {
  setup_test_env
  # These tests model Windows, the only platform whose sqlite3 ends rows with
  # \r\n; the strip runs only there, so say so (the platform decision itself is
  # tested at the end of this file).
  export AGMSG_SQLITE_CRLF=1
}

teardown() {
  teardown_test_env
}

# A wrapper named `sqlite3`, placed ahead of the real one on PATH, that
# behaves exactly like the real binary except every line of its stdout
# gets a synthetic \r appended right before the \n -- simulating the \r\n
# Windows' sqlite3.exe emits at each row boundary.
#
# The real binary's path is resolved HERE, before this directory is ever
# prepended to PATH, and baked into the wrapper as a literal exec target.
# Mirrors test_watch_once.bats's `_slow_startup_path` awk shim exactly for
# this reason: a lookup done INSIDE the wrapper, after PATH already
# includes this directory, would resolve back to the wrapper itself.
_stub_sqlite3_crlf() {
  local dir="$BATS_TEST_TMPDIR/crlfbin" real
  real="$(command -v sqlite3)"
  mkdir -p "$dir"
  cat > "$dir/sqlite3" <<EOF
#!/usr/bin/env bash
set -o pipefail
"$real" "\$@" | sed 's/\$/\r/'
EOF
  chmod +x "$dir/sqlite3"
  printf '%s' "$dir"
}

# PATH is exported directly in THIS test's own process (each @test already
# runs in its own bash invocation under bats, so there is nothing to
# restore afterward) rather than threaded through a nested `bash -c
# "...\$PATH..."` string -- that nesting nearly shipped with a nested-quote
# bug where the inner $PATH never actually expanded (nested single quotes
# inside the outer double-quoted script text stayed literal), and every
# call under it failed with "command not found" for a completely unrelated
# reason.
@test "agmsg_sqlite: strips only the trailing CR Windows' sqlite3.exe adds at each row boundary" {
  local stub
  stub="$(_stub_sqlite3_crlf)"
  PATH="$stub:$PATH"
  run bash -c "source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite ':memory:' 'SELECT 1; SELECT 2; SELECT 3;'"
  [ "$status" -eq 0 ]
  [ "$output" = $'1\n2\n3' ]
}

@test "agmsg_sqlite: preserves a genuine mid-body CR under the same CRLF stub" {
  local stub
  stub="$(_stub_sqlite3_crlf)"
  PATH="$stub:$PATH"
  # Shaped like inbox.sh's own row-building SELECT: field, then a body
  # containing an embedded, UNESCAPED char(13), then more fields -- every
  # row-building SELECT in this codebase already replaces char(10) in the
  # body with a literal "\n", but char(13) is untouched, so this exact byte
  # sequence is real and reachable, not a synthetic edge case.
  run bash -c "source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite ':memory:' \"SELECT 'x' || char(31) || 'a' || char(13) || 'b' || char(31) || 'id123';\""
  [ "$status" -eq 0 ]
  [ "$output" = $'x\x1fa\rb\x1fid123' ]
}

@test "agmsg_sqlite: a failing statement still reports non-zero under the CRLF stub" {
  local stub
  stub="$(_stub_sqlite3_crlf)"
  PATH="$stub:$PATH"
  run bash -c "source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite ':memory:' 'not valid sql;'"
  [ "$status" -ne 0 ]
}

@test "inbox.sh: a full backlog is marked read in one run under the CRLF stub" {
  local stub
  stub="$(_stub_sqlite3_crlf)"
  bash "$SCRIPTS/join.sh" crlfteam alice claude-code /tmp/project-crlf >/dev/null
  bash "$SCRIPTS/join.sh" crlfteam bob claude-code /tmp/project-crlf >/dev/null
  local n
  for n in $(seq 1 20); do
    bash "$SCRIPTS/send.sh" crlfteam bob alice "CRLF-$n" >/dev/null
  done

  PATH="$stub:$PATH"
  run bash "$SCRIPTS/inbox.sh" crlfteam alice
  [ "$status" -eq 0 ]
  grep -qF -- "20 new message(s):" <<< "$output"
  for n in $(seq 1 20); do
    [[ "$output" == *"CRLF-$n"* ]]
  done

  # The real symptom: with the pre-fix agmsg_sqlite, only the LAST id in a
  # multi-row unread scan kept a clean (unmangled) trailing field, so all
  # but one mark-as-read update silently matched no real msg_id and every
  # other message stayed unread. Fixed, the whole backlog clears.
  local left
  # `grep -c .` exits 1 when the count is 0 (no matching lines) -- correct
  # and expected here, but bats runs test bodies under `set -e`, so without
  # `|| true` that exit status would abort the test right at this
  # assignment before the assertion below ever ran.
  left="$(bash -c '
    source "'"$SCRIPTS"'/lib/storage.sh"
    agmsg_storage_load
    storage_list_unread crlfteam alice
  ' | grep -c . || true)"
  [ "$left" -eq 0 ]
}

# --- AGMSG_SQLITE_OUTCOME_FILE (recording) path -------------------------
#
# agmsg_sqlite() takes a completely different branch when
# AGMSG_SQLITE_OUTCOME_FILE is set (_agmsg_sqlite_recording -- only the
# sync driver adapter sets this, scripts/internal/storage-sync-driver.sh),
# so the fix above does not automatically cover it: it needs, and got, its
# own copy of the same trailing-CR normalization. A codex review of the
# first version of this fix caught the gap. Reproduces via the same
# _stub_sqlite3_crlf, plus a second, fully synthetic stub
# (_stub_sqlite3_fixed) for deterministically exercising the ok/busy/failed
# classification without depending on real SQLITE_BUSY lock-contention
# timing.

@test "agmsg_sqlite (recording path): strips only the trailing CR, same as the non-recording path" {
  local stub outfile
  stub="$(_stub_sqlite3_crlf)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  run bash -c "source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'SELECT 1; SELECT 2; SELECT 3;'"
  [ "$status" -eq 0 ]
  [ "$output" = $'1\n2\n3' ]
  [ "$(cat "$outfile")" = ok ]
}

@test "agmsg_sqlite (recording path): preserves a genuine mid-body CR under the same CRLF stub" {
  local stub outfile
  stub="$(_stub_sqlite3_crlf)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  run bash -c "source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' \"SELECT 'x' || char(31) || 'a' || char(13) || 'b' || char(31) || 'id123';\""
  [ "$status" -eq 0 ]
  [ "$output" = $'x\x1fa\rb\x1fid123' ]
  [ "$(cat "$outfile")" = ok ]
}

# A stub that ignores the real database entirely and just emits FIXED
# stdout/stderr/exit-code content read back from two plain files -- for
# testing _agmsg_sqlite_recording's own ok/busy/failed classification and
# exit-status passthrough in isolation from any real SQL execution or lock
# timing. The desired bytes are written to files by the CALLER (ordinary
# $'...' quoting there, no heredoc-embedding hazards) rather than baked into
# the generated script's own text.
_stub_sqlite3_fixed() {
  local dir="$BATS_TEST_TMPDIR/fixedbin" stdout_file="$1" stderr_file="$2" exitcode="$3"
  mkdir -p "$dir"
  cat > "$dir/sqlite3" <<EOF
#!/usr/bin/env bash
cat "$stdout_file"
cat "$stderr_file" >&2
exit $exitcode
EOF
  chmod +x "$dir/sqlite3"
  printf '%s' "$dir"
}

@test "agmsg_sqlite (recording path): ok classification, outcome file, and exit code are unchanged" {
  local stub outfile stdout_file stderr_file
  stdout_file="$BATS_TEST_TMPDIR/out.txt"; stderr_file="$BATS_TEST_TMPDIR/err.txt"
  printf 'row1\nrow2\n' > "$stdout_file"
  printf '' > "$stderr_file"
  stub="$(_stub_sqlite3_fixed "$stdout_file" "$stderr_file" 0)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  run bash -c "source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'irrelevant, the stub ignores it;'"
  [ "$status" -eq 0 ]
  [ "$output" = $'row1\nrow2' ]
  [ "$(cat "$outfile")" = ok ]
}

@test "agmsg_sqlite (recording path): busy classification, outcome file, exit code, and verbatim stderr are unchanged" {
  local stub outfile stdout_file stderr_file
  stdout_file="$BATS_TEST_TMPDIR/out.txt"; stderr_file="$BATS_TEST_TMPDIR/err.txt"
  printf '' > "$stdout_file"
  printf 'Error: database is locked\n' > "$stderr_file"
  stub="$(_stub_sqlite3_fixed "$stdout_file" "$stderr_file" 5)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  # --separate-stderr (bats-core, same idiom test_remote_sync.bats already
  # uses) so stdout and stderr can be asserted apart -- the sed fix touches
  # stdout only, so the classification text must arrive on $stderr
  # byte-for-byte, not just be classified correctly.
  run --separate-stderr bash -c "source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'irrelevant, the stub ignores it;'"
  [ "$status" -eq 5 ]
  [ "$(cat "$outfile")" = busy ]
  [[ "$stderr" == *"Error: database is locked"* ]]
}

@test "agmsg_sqlite (recording path): failed classification, outcome file, exit code, and verbatim stderr are unchanged" {
  local stub outfile stdout_file stderr_file
  stdout_file="$BATS_TEST_TMPDIR/out.txt"; stderr_file="$BATS_TEST_TMPDIR/err.txt"
  printf '' > "$stdout_file"
  printf 'Error: near "not": syntax error\n' > "$stderr_file"
  stub="$(_stub_sqlite3_fixed "$stdout_file" "$stderr_file" 1)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  run --separate-stderr bash -c "source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'irrelevant, the stub ignores it;'"
  [ "$status" -eq 1 ]
  [ "$(cat "$outfile")" = failed ]
  [[ "$stderr" == *"syntax error"* ]]
}

@test "agmsg_sqlite (recording path): busy classification survives a caller with -e/pipefail already on (storage-sync-driver.sh's own setting)" {
  # _agmsg_sqlite_recording is a plain function call, not a subshell -- it
  # runs IN the calling script's own shell, inheriting whatever `set -e` /
  # `set -o pipefail` that shell already has. storage-sync-driver.sh, the
  # ONLY real caller that ever sets AGMSG_SQLITE_OUTCOME_FILE, has
  # `set -euo pipefail` at its own top, so this is the actual condition in
  # production, not a hypothetical.
  #
  # A prior version of this fix guarded the pipeline with `pipeline ||
  # true` to keep a pipefail-inheriting caller's `set -e` from aborting
  # right there. That guard is safe on its own, but this call site ALSO
  # reads `${PIPESTATUS[0]}` afterward -- and PIPESTATUS is overwritten by
  # the very next command this shell runs, of any kind. With pipefail on,
  # the pipeline's own exit status became sqlite3's non-zero one, which is
  # exactly when `|| true` runs `true` -- so `${PIPESTATUS[0]}` was read
  # back as `true`'s (0), not sqlite3's, and every busy/failed call quietly
  # became "ok". Only a caller with pipefail already on triggers `|| true`
  # in the first place, which is why the tests above -- run from a plain
  # `bash -c` with no pipefail -- stayed green through this: they never
  # replicated the one caller shape that actually breaks it. Caught for
  # real by test_remote_sync.bats's busy-timeout contract test, which does
  # go through the real adapter and hence its `-o pipefail`.
  local stub outfile stdout_file stderr_file
  stdout_file="$BATS_TEST_TMPDIR/out.txt"; stderr_file="$BATS_TEST_TMPDIR/err.txt"
  printf '' > "$stdout_file"
  printf 'Error: database is locked\n' > "$stderr_file"
  stub="$(_stub_sqlite3_fixed "$stdout_file" "$stderr_file" 5)"
  outfile="$BATS_TEST_TMPDIR/outcome"
  PATH="$stub:$PATH"
  run --separate-stderr bash -c "set -euo pipefail; source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'irrelevant, the stub ignores it;'"
  [ "$status" -eq 5 ]
  [ "$(cat "$outfile")" = busy ]
  [[ "$stderr" == *"Error: database is locked"* ]]
}

# --- the strip runs only where sqlite3 ends rows with \r\n --------------------

# A sed that records each run, ahead of the real one on PATH.
_logging_sed_path() {
  local dir="$BATS_TEST_TMPDIR/sedbin" real
  real="$(command -v sed)"
  mkdir -p "$dir"
  printf '#!/usr/bin/env bash\necho run >> "%s/sed.log"\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR" "$real" > "$dir/sed"
  chmod +x "$dir/sed"
  printf '%s' "$dir"
}

@test "agmsg_sqlite: where sqlite3 ends rows with a plain newline, no sed process runs" {
  unset AGMSG_SQLITE_CRLF
  local stub
  stub="$(_logging_sed_path)"
  PATH="$stub:$PATH"
  run bash -c "OSTYPE=darwin24; source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite ':memory:' 'SELECT 1; SELECT 2;'; agmsg_sqlite ':memory:' 'SELECT 3;'"
  [ "$status" -eq 0 ]
  [ "$output" = $'1\n2\n3' ]
  [ ! -e "$BATS_TEST_TMPDIR/sed.log" ]
}

@test "agmsg_sqlite: under MSYS (OSTYPE=msys) the CR strip runs, once per call" {
  unset AGMSG_SQLITE_CRLF
  local stub
  stub="$(_logging_sed_path)"
  PATH="$stub:$PATH"
  run bash -c "OSTYPE=msys; source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite ':memory:' 'SELECT 1;'; agmsg_sqlite ':memory:' 'SELECT 2;'"
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$BATS_TEST_TMPDIR/sed.log" | tr -d ' ')" -eq 2 ]
}

@test "agmsg_sqlite_mem: a failing statement reads as nothing, and fails only for a caller with pipefail" {
  unset AGMSG_SQLITE_CRLF
  run bash -c "OSTYPE=darwin24; source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite_mem 'not valid sql;' >/dev/null 2>&1; echo plain=\$?"
  [ "$output" = "plain=0" ]
  run bash -c "OSTYPE=darwin24; source '$SCRIPTS/lib/storage.sh'; set -o pipefail; agmsg_sqlite_mem 'not valid sql;' >/dev/null 2>&1; echo piped=\$?"
  [ "$output" != "piped=0" ]
}

@test "agmsg_sqlite_mem: takes -separator ahead of the database, as the roster readers use it" {
  unset AGMSG_SQLITE_CRLF
  run bash -c "OSTYPE=darwin24; source '$SCRIPTS/lib/storage.sh'; agmsg_sqlite_mem -separator '|' \"SELECT 'a','b';\""
  [ "$status" -eq 0 ]
  [ "$output" = "a|b" ]
}

@test "send and inbox start no tr process to strip a CR on a platform without CRLF" {
  unset AGMSG_SQLITE_CRLF
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" crteam alice claude-code /tmp/project-cr-a >/dev/null
  bash "$SCRIPTS/join.sh" crteam bob claude-code /tmp/project-cr-b >/dev/null
  local dir="$BATS_TEST_TMPDIR/trbin" real
  real="$(command -v tr)"
  mkdir -p "$dir"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/tr.log"\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR" "$real" > "$dir/tr"
  chmod +x "$dir/tr"
  PATH="$dir:$PATH"
  bash "$SCRIPTS/send.sh" crteam alice bob "hello" >/dev/null
  bash "$SCRIPTS/inbox.sh" crteam bob >/dev/null
  # No tr of any kind strips a CR or whitespace from sqlite3 output any more.
  ! LC_ALL=C grep -q -e '-d \\r' -e "-d \\[:space:\\]" "$BATS_TEST_TMPDIR/tr.log" 2>/dev/null
}

# The sync engine sets AGMSG_SQLITE_OUTCOME_FILE for every SQL call of a cycle, so a temp file per
# call for stderr was three process starts more per call (mktemp, cat, rm) on every cycle (#2426).
_logging_tools_path() {   # <command>...: a logging wrapper for each, ahead of the real one
  local dir="$BATS_TEST_TMPDIR/toolsbin" c
  mkdir -p "$dir"
  for c in "$@"; do
    printf '#!/usr/bin/env bash\necho %s >> "%s/tools.log"\nexec "%s" "$@"\n' "$c" "$BATS_TEST_TMPDIR" "$(command -v "$c")" > "$dir/$c"
    chmod +x "$dir/$c"
  done
  printf '%s' "$dir"
}

@test "agmsg_sqlite (recording path): a call starts no mktemp, cat or rm, ok and failed alike, with or without the CR strip" {
  local stub outfile="$BATS_TEST_TMPDIR/outcome" ostype
  for ostype in darwin24 msys; do
    unset AGMSG_SQLITE_CRLF
    stub="$(_logging_tools_path mktemp cat rm)"
    rm -f "$BATS_TEST_TMPDIR/tools.log"
    run env PATH="$stub:$PATH" bash -c "OSTYPE=$ostype; source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'SELECT 1; SELECT 2;'"
    [ "$status" -eq 0 ]
    [ "$output" = $'1\n2' ]
    [ "$(cat "$outfile")" = ok ]
    run env PATH="$stub:$PATH" bash -c "OSTYPE=$ostype; source '$SCRIPTS/lib/storage.sh'; AGMSG_SQLITE_OUTCOME_FILE='$outfile' agmsg_sqlite ':memory:' 'SELECT nope FROM missing_table;'"
    [ "$status" -ne 0 ]
    [ "$(cat "$outfile")" = failed ]
    printf '%s\n' "$output" | grep -q 'no such table'
    [ ! -e "$BATS_TEST_TMPDIR/tools.log" ]
  done
}
