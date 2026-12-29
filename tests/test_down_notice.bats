#!/usr/bin/env bats

# scripts/lib/down-notice.sh: a durable "down or degraded" record under
# run/down/<component>.json that status, doctor and the session-start hook show.

load test_helper

setup() {
  setup_test_env
  unset AGMSG_SYNC_CONNECTION_DIR
  mkdir -p "$TEST_SKILL_DIR/run"
  # shellcheck disable=SC1091
  . "$TEST_SKILL_DIR/scripts/lib/down-notice.sh"
  DIR="$TEST_SKILL_DIR/run/down"
}

teardown() { teardown_test_env; }

@test "set writes run/down/<component>.json; list and print show state, reason and recovery" {
  down_notice_set sync.t1 down "the engine is down" "bash remote.sh sync start t1"
  [ -f "$DIR/sync.t1.json" ]
  grep -qF '"state":"down"' "$DIR/sync.t1.json"
  run down_notice_list
  [ "$(printf '%s\n' "$output" | awk -F'\t' '{print $1 "|" $2 "|" $4 "|" $5}')" = "sync.t1|down|the engine is down|bash remote.sh sync start t1" ]
  run down_notice_print
  printf '%s\n' "$output" | grep -qF "sync.t1 is down since"
  printf '%s\n' "$output" | grep -qF "recover with: bash remote.sh sync start t1"
}

@test "the install root is the helper's own, not the caller's SKILL_DIR" {
  export SKILL_DIR="$BATS_TEST_TMPDIR/somewhere-else"
  down_notice_set c0 degraded "r" "c"
  [ -f "$TEST_SKILL_DIR/run/down/c0.json" ]
  [ ! -e "$BATS_TEST_TMPDIR/somewhere-else" ]
}

@test "since is kept while the state is the same, restarts when the state changes; clear removes only that record" {
  down_notice_set c1 degraded "first" "do x"
  down_notice_set other down "x" "y"
  local before after
  before="$(down_notice_list | awk -F'\t' '$1 == "c1" {print $3}')"
  sleep 1
  down_notice_set c1 degraded "second" "do y"
  after="$(down_notice_list | awk -F'\t' '$1 == "c1" {print $3}')"
  [ "$before" = "$after" ]
  grep -qF "second" "$DIR/c1.json"
  sleep 1
  down_notice_set c1 down "worse" "do z"
  [ "$(down_notice_list | awk -F'\t' '$1 == "c1" {print $3}')" != "$before" ]
  down_notice_clear c1
  [ ! -e "$DIR/c1.json" ]
  [ -f "$DIR/other.json" ]
}

@test "free text with quotes, backslashes, newlines and tabs stays one valid JSON line" {
  down_notice_set c2 down $'two\nlines\tand "quotes" and \\ slash' "cmd"
  [ "$(wc -l < "$DIR/c2.json" | tr -d ' ')" -eq 1 ]
  run sqlite_mem "SELECT json_valid(CAST(readfile('$DIR/c2.json') AS TEXT));"
  [ "$output" = 1 ]
  run sqlite_mem "SELECT json_extract(CAST(readfile('$DIR/c2.json') AS TEXT), '\$.component');"
  [ "$output" = c2 ]
  # The quote, the lone backslash AND the control characters are all
  # JSON-escaped, not rewritten into other characters -- sqlite's own JSON
  # decoder recovers the exact original text, newline/tab included.
  run sqlite_mem "SELECT json_extract(CAST(readfile('$DIR/c2.json') AS TEXT), '\$.reason');"
  [ "$output" = $'two\nlines\tand "quotes" and \\ slash' ]
}

@test "set -> list/print round trip preserves space, apostrophe, backslash and double quote exactly (down-notice.sh escaping fix)" {
  local reason
  reason=$'a line with a space, an apostrophe (it'"'"'s), a "quote" and a \\backslash'
  down_notice_set c3 down "$reason" "recover"
  run sqlite_mem "SELECT json_valid(CAST(readfile('$DIR/c3.json') AS TEXT));"
  [ "$output" = 1 ]
  run sqlite_mem "SELECT json_extract(CAST(readfile('$DIR/c3.json') AS TEXT), '\$.reason');"
  [ "$output" = "$reason" ]
  run down_notice_list
  local field
  field="$(printf '%s\n' "$output" | awk -F'\t' '{print $4}')"
  [ "$field" = "$reason" ]
}

@test "a control character in free text is JSON-escaped and kept (not flattened to a space), but down_notice_list shows its literal escape text, not a raw control byte" {
  down_notice_set c3b down $'a\tb\nc' "recover"
  run sqlite_mem "SELECT json_valid(CAST(readfile('$DIR/c3b.json') AS TEXT));"
  [ "$output" = 1 ]
  # The RECORD holds the real control characters (sqlite's own JSON decoder,
  # unescaping \t and \n, recovers the raw bytes) --
  run sqlite_mem "SELECT json_extract(CAST(readfile('$DIR/c3b.json') AS TEXT), '\$.reason');"
  [ "$output" = $'a\tb\nc' ]
  # -- but down_notice_list is one-record-per-line TSV, so ITS OWN decoder
  # leaves \t/\n as that literal two-character escape text rather than
  # turning them back into a real tab/newline, which would break the
  # framing. An install path (or any other free text) containing a literal
  # control character is accordingly not a supported case for an
  # executable saved recovery command -- nothing refuses or fails over it.
  run down_notice_list
  local field
  field="$(printf '%s\n' "$output" | awk -F'\t' '{print $4}')"
  [ "$field" = 'a\tb\nc' ]
}

@test "set -> list persists a single-quote-escaped recovery command for an apostrophe-containing path, executable as-is (down-notice.sh escaping fix)" {
  local side path shq recovery
  side="$BATS_TEST_TMPDIR/dn-test-side's install"
  path="$side/scripts/agmsg"
  shq="'$(printf '%s' "$path" | sed "s/'/'\\\\''/g")'"
  recovery="$shq daemon start"
  down_notice_set c4 down "stopped" "$recovery"
  run down_notice_list
  local decoded
  decoded="$(printf '%s\n' "$output" | awk -F'\t' '{print $5}')"
  [ "$decoded" = "$recovery" ]
  mkdir -p "$side/scripts"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$#:$*" >> %q\n' "$side/argv-log" > "$path"
  chmod +x "$path"
  eval "$decoded"
  [ "$(cat "$side/argv-log")" = "2:daemon start" ]
}

@test "an invalid component or state is refused with status 2 and writes nothing" {
  run down_notice_set "../evil" down "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_set "Upper" down "r" "c"
  [ "$status" -eq 2 ]
  # the same under a collating locale, where a-z can match uppercase
  LC_ALL=en_US.UTF-8 run down_notice_set "Upper" down "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_set "a b" down "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_set ".hidden" down "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_set ok-key broken "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_clear "../evil"
  [ "$status" -eq 2 ]
  [ ! -e "$DIR" ] || [ -z "$(ls -A "$DIR")" ]
}

@test "down_notice_key makes a valid key from free text" {
  local k
  k="$(down_notice_key sync "My Team/1")"
  case "$k" in sync.my-team-1-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;; *) echo "$k"; return 1 ;; esac
  down_notice_set "$k" down r c
  [ -f "$DIR/$k.json" ]
}

@test "down_notice_key: texts that fold alike get different keys, and the same text the same key" {
  [ "$(down_notice_key sync "My Team")" != "$(down_notice_key sync "my-team")" ]
  [ "$(down_notice_key sync "My Team")" != "$(down_notice_key sync "my team")" ]
  [ "$(down_notice_key sync "My Team")" = "$(down_notice_key sync "My Team")" ]
  down_notice_set "$(down_notice_key sync "My Team")" down r c
  down_notice_set "$(down_notice_key sync "my-team")" down r c
  down_notice_clear "$(down_notice_key sync "my-team")"
  [ -f "$DIR/$(down_notice_key sync "My Team").json" ]
}

@test "down_notice_key: a long or non-ASCII text still yields a valid key of at most 100 characters" {
  local k
  k="$(down_notice_key sync "$(printf 'x%.0s' $(seq 1 300))")"
  [ "${#k}" -le 100 ]
  run down_notice_set "$k" down r c
  [ "$status" -eq 0 ]
  [ -f "$DIR/$k.json" ]
  k="$(down_notice_key sync "チーム")"
  run down_notice_set "$k" down r c
  [ "$status" -eq 0 ]
  [ -f "$DIR/$k.json" ]
}

@test "no ambient variable redirects the records; only AGMSG_DOWN_NOTICE_ROOT, set by the caller, does" {
  export AGMSG_SYNC_CONNECTION_DIR="$BATS_TEST_TMPDIR/elsewhere"
  down_notice_set c9 down r c
  [ -f "$TEST_SKILL_DIR/run/down/c9.json" ]
  [ ! -e "$BATS_TEST_TMPDIR/elsewhere" ]
  AGMSG_DOWN_NOTICE_ROOT="$BATS_TEST_TMPDIR/own" down_notice_set c9 down r c
  [ -f "$BATS_TEST_TMPDIR/own/run/down/c9.json" ]
}

@test "print_once shows a record once, and again only when it changes" {
  down_notice_set c3 down "down" "fix"
  run down_notice_print_once
  printf '%s\n' "$output" | grep -qF "c3 is down since"
  run down_notice_print_once
  [ -z "$output" ]
  down_notice_set c3 down "down differently" "fix"
  run down_notice_print_once
  printf '%s\n' "$output" | grep -qF "down differently"
}

@test "print_once does not show a record again just because it was set again unchanged" {
  down_notice_set c5 down "same reason" "same fix"
  run down_notice_print_once
  printf '%s\n' "$output" | grep -qF "c5 is down since"
  sleep 1
  down_notice_set c5 down "same reason" "same fix"
  run down_notice_print_once
  [ -z "$output" ]
}

@test "set and clear return 0 when done and verified, 1 on an I/O failure, 2 on invalid input" {
  run down_notice_set ok1 down "r" "c"
  [ "$status" -eq 0 ]
  [ -f "$DIR/ok1.json" ]
  run down_notice_clear ok1
  [ "$status" -eq 0 ]
  [ ! -e "$DIR/ok1.json" ]
  run down_notice_clear never-there
  [ "$status" -eq 0 ]
  run down_notice_set "Bad Key" down "r" "c"
  [ "$status" -eq 2 ]
  run down_notice_clear "Bad Key"
  [ "$status" -eq 2 ]
}

@test "set returns 1, with one line on stderr, when the run directory cannot be created" {
  : > "$TEST_SKILL_DIR/run/down"      # a file where the directory should be
  run down_notice_set c4 down "r" "c"
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -qF "could not record that c4 is down"
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  run down_notice_print
  [ "$status" -eq 0 ]
}

@test "set returns 1 when the directory exists but cannot be written" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  mkdir -p "$DIR"
  chmod 500 "$DIR"
  run down_notice_set c6 down "r" "c"
  chmod 700 "$DIR"
  [ "$status" -eq 1 ]
  [ ! -e "$DIR/c6.json" ]
}

@test "clear returns 1 when the record cannot be removed" {
  mkdir -p "$DIR/c7.json/inside"      # rm -f cannot remove a non-empty directory
  run down_notice_clear c7
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -qF "could not clear the record for c7"
}

@test "clear returns 1 when the directory cannot be searched: absence is established, not inferred" {
  [ "$(id -u)" -ne 0 ] || skip "root can search anywhere"
  down_notice_set c9 down "r" "c"
  chmod 000 "$DIR"
  run down_notice_clear c9
  chmod 700 "$DIR"
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -qF "could not clear the record for c9"
  [ -f "$DIR/c9.json" ]
}

@test "a failed write prints exactly one line, whichever way it fails" {
  [ "$(id -u)" -ne 0 ] || skip "root can write anywhere"
  mkdir -p "$DIR"
  chmod 500 "$DIR"
  run down_notice_set c10 down "r" "c"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
  run /bin/bash -c '. "$1"; down_notice_set c10 down r c' _ "$SCRIPTS/lib/down-notice.sh"
  chmod 700 "$DIR"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
}

@test "with no install root, set and clear fail with one line instead of claiming success" {
  run /bin/bash -c '. "$1"; unset AGMSG_DOWN_NOTICE_ROOT; _AGMSG_DOWN_NOTICE_ROOT=""; down_notice_set c11 down r c; echo "set=$?"; down_notice_clear c11; echo "clear=$?"' _ "$SCRIPTS/lib/down-notice.sh"
  printf '%s\n' "$output" | grep -qF "set=1"
  printf '%s\n' "$output" | grep -qF "clear=1"
  [ "$(printf '%s\n' "$output" | grep -c 'could not')" -eq 2 ]
}

@test "a caller that guards the call with || : keeps going on a failed write" {
  : > "$TEST_SKILL_DIR/run/down"
  run bash -c '. "$1"; down_notice_set c8 down r c 2>/dev/null || :; echo after' _ "$SCRIPTS/lib/down-notice.sh"
  [ "$status" -eq 0 ]
  [ "$output" = after ]
}

@test "agmsg doctor lists every record as a warning, and exits 1" {
  down_notice_set sync.t1 down "the engine is down" "bash remote.sh sync start t1"
  down_notice_set watch.s1 degraded "slow" "restart it"
  run bash "$SCRIPTS/doctor.sh"
  [ "$status" -eq 1 ]
  printf '%s\n' "$output" | grep -qF "sync.t1 is down since"
  printf '%s\n' "$output" | grep -qF "recover with: bash remote.sh sync start t1"
  printf '%s\n' "$output" | grep -qF "watch.s1 is degraded since"
  printf '%s\n' "$output" | grep -qF "2 warning(s)"
}

@test "agmsg doctor is unchanged when there is no record" {
  run bash "$SCRIPTS/doctor.sh"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "no warnings."
}

@test "remote.sh doctor shows its own family only, from the root it passes" {
  down_notice_set sync.t1 down "the engine is down" "bash remote.sh sync start t1"
  down_notice_set watch.s1 degraded "slow" "restart it"
  run bash "$SCRIPTS/remote.sh" doctor
  printf '%s\n' "$output" | grep -qF "AGMSG: sync.t1 is down since"
  refute grep -qF "watch.s1" <<<"$output"
}

@test "remote.sh doctor reads the sync records from its connection root, not the install root" {
  local other="$BATS_TEST_TMPDIR/conn"
  mkdir -p "$other/run/down"
  printf '{"component":"sync.t2","state":"down","reason":"r","recovery":"c","since":"2026-11-04T00:00:00Z","updated":"2026-11-04T00:00:00Z"}\n' > "$other/run/down/sync.t2.json"
  down_notice_set watch.s1 degraded "slow" "restart it"
  run env AGMSG_SYNC_CONNECTION_DIR="$other" bash "$SCRIPTS/remote.sh" doctor
  printf '%s\n' "$output" | grep -qF "AGMSG: sync.t2 is down since"
  refute grep -qF "watch.s1" <<<"$output"
}

@test "the session-start hook shows a record once, and again after it changes" {
  export SKILL_DIR="$TEST_SKILL_DIR"
  export RUN_DIR="$SKILL_DIR/run"
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a >/dev/null
  down_notice_set sync.testteam down "the engine is down" "bash remote.sh sync start testteam"
  run bash -c 'printf "{\"session_id\":\"sid-one\"}" | bash "$1" claude-code /tmp/project-a' _ "$SCRIPTS/session-start.sh"
  printf '%s\n' "$output" | grep -qF "AGMSG: sync.testteam is down since"
  run bash -c 'printf "{\"session_id\":\"sid-two\"}" | bash "$1" claude-code /tmp/project-a' _ "$SCRIPTS/session-start.sh"
  refute grep -qF "AGMSG: sync.testteam is down since" <<<"$output"
  down_notice_set sync.testteam down "now for another reason" "bash remote.sh sync start testteam"
  run bash -c 'printf "{\"session_id\":\"sid-three\"}" | bash "$1" claude-code /tmp/project-a' _ "$SCRIPTS/session-start.sh"
  printf '%s\n' "$output" | grep -qF "now for another reason"
}

# Run on the system bash too: bash 3.2 differs from bash 5 in replacement
# quoting and in how it reads a byte above 0x7f.
@test "free text JSON-escapes a quoted recovery command rather than rewriting it (system bash and this bash)" {
  local sh
  for sh in /bin/bash bash; do
    run "$sh" -c '. "$1"; _down_notice_clean "bash \"/tmp/a b/tool.sh\" restart"' _ "$SCRIPTS/lib/down-notice.sh"
    [ "$output" = 'bash \"/tmp/a b/tool.sh\" restart' ]
  done
}

@test "_down_notice_clean doubles an embedded backslash exactly (not silently halved by the replacement side of a parameter expansion)" {
  local sh
  for sh in /bin/bash bash; do
    run "$sh" -c '. "$1"; _down_notice_clean "a\\b"' _ "$SCRIPTS/lib/down-notice.sh"
    [ "$output" = 'a\\b' ]
  done
}

@test "every control character in free text is \\u00XX-escaped, so the record is valid JSON and the raw byte round-trips" {
  local sh
  for sh in /bin/bash bash; do
    "$sh" -c '. "$1"; down_notice_set esc degraded $'"'"'colored\033[31m error\bx\001y'"'"' "agmsg doctor"' _ "$SCRIPTS/lib/down-notice.sh"
    run sqlite_mem "SELECT json_valid(CAST(readfile('$TEST_SKILL_DIR/run/down/esc.json') AS TEXT));"
    [ "$output" = 1 ]
    # Not sqlite3's own CLI output for the control-character byte check: the
    # sqlite3 binary renders control characters as ^X caret notation in its
    # own query output, which looks deceptively similar but is NOT the raw
    # byte -- python's json module gives the actual decoded byte.
    run python3 -I -c "
import json
with open('$TEST_SKILL_DIR/run/down/esc.json') as f:
    d = json.load(f)
print('MATCH' if d['reason'] == 'colored\x1b[31m error\bx\x01y' else repr(d['reason']))
"
    [ "$output" = MATCH ]
  done
}

@test "every non-NUL ASCII control code (1-31, 127) round-trips through down_notice_set/list: valid JSON, exact decoded byte, no raw control byte in list output" {
  # NUL (0x00) is excluded: bash cannot hold it in a variable at all, so there
  # is nothing this helper's own text path could do differently for it -- a
  # representational limit of the shell, not something to pretend to test.
  local code
  for code in $(seq 1 31) 127; do
    local ch
    # $() strips trailing newlines, which would silently drop code 10 (and
    # only code 10) entirely -- append a sentinel byte and strip it back off,
    # rather than lose the one byte this whole test exists to check.
    ch="$(python3 -I -c "import sys; sys.stdout.buffer.write(bytes([$code]) + b'X')")"
    ch="${ch%X}"
    down_notice_set "cc$code" down "a${ch}b" "r"
    local f="$DIR/cc$code.json"
    run python3 -I -c "
import json
with open('$f', 'rb') as fh:
    raw = fh.read()
json.loads(raw)  # raises if invalid
d = json.loads(raw)
print('MATCH' if d['reason'] == 'a' + chr($code) + 'b' else repr(d['reason']))
"
    [ "$output" = MATCH ] || { echo "code=$code output=$output" >&2; false; }
    run down_notice_list
    # The TSV row must contain the ESCAPE TEXT (at least a literal backslash
    # where the control char would be), never the raw control byte itself --
    # list/print are one-record-per-line and a raw byte in 1-31/127 would
    # either break that framing (newline/tab) or just not display.
    printf '%s' "$output" > "$BATS_TEST_TMPDIR/cc-list-$code.raw"
    # This test accumulates one record per control code across iterations
    # (key "cc" + the code number), so down_notice_list returns every row
    # seen so far -- check THIS code's own row, by key, not just whichever
    # row comes first.
    run python3 -I -c "
import sys
with open('$BATS_TEST_TMPDIR/cc-list-$code.raw', 'rb') as f:
    raw = f.read()
want = b'cc$code'
rows = [r for r in raw.split(b'\n') if r]
matches = [r for r in rows if r.split(b'\t', 1)[0] == want]
if len(matches) != 1:
    print('ROWCOUNT', len(matches)); sys.exit()
row = matches[0]
fields = row.split(b'\t')
if len(fields) != 5:
    print('FIELDCOUNT', len(fields)); sys.exit()
# The format's own field (tab) and record (newline) separators are not what
# this checks for -- only a raw control byte WITHIN a field's content, which
# a decoded escape sequence must never produce.
bad = [b for f in fields for b in f if b in range(1, 32) or b == 127]
print('CLEAN' if not bad else repr(bad))
"
    [ "$output" = CLEAN ] || { echo "code=$code list=$output" >&2; false; }
  done
}

@test "down_notice_key gives the same key on every bash: known FNV-1a vectors, ASCII and non-ASCII" {
  local sh
  for sh in /bin/bash bash; do
    run "$sh" -c '. "$1"; down_notice_key sync "My Team"; down_notice_key sync "チーム"' _ "$SCRIPTS/lib/down-notice.sh"
    [ "${lines[0]}" = "sync.my-team-8a879198" ]
    [ "${lines[1]}" = "sync.----------4da668f2" ]
  done
}

# doctor runs on a PATH with no python3, and so no awk, cat or anything else: the
# readers are shell builtins, and with no record they return at once.
@test "list, print and print_once work on an empty PATH, with and without a record" {
  local lib="$SCRIPTS/lib/down-notice.sh" out
  out="$(env -i PATH=/nonexistent /bin/bash -c '. "$1"; down_notice_list; down_notice_print; down_notice_print sync.; down_notice_print_once; echo rc=$?' _ "$lib" 2>&1)"
  [ "$out" = "rc=0" ]
  down_notice_set sync.t1 down "the engine is down" "bash remote.sh sync start t1"
  down_notice_set watch.s1 degraded "slow" "restart it"
  out="$(env -i PATH=/nonexistent /bin/bash -c '. "$1"; down_notice_list; down_notice_print sync.; down_notice_print_once' _ "$lib" 2>&1)"
  printf '%s\n' "$out" | grep -qF "sync.t1	down	"
  printf '%s\n' "$out" | grep -qF "AGMSG: sync.t1 is down since"
  printf '%s\n' "$out" | grep -qF "recover with: bash remote.sh sync start t1"
  refute grep -qF "command not found" <<<"$out"
}

# The seat a daemon down record is about hears it at every start of its own
# session; print_once had marked it shown at the first start of ANY session.
@test "print_seats shows this session's own seat record every time, says this session, and print_once then skips it" {
  key="$(down_notice_key agmsgd.seat "crew/dana")"
  down_notice_set "$key" down "agmsgd cannot reach dana@crew (role_session_project_mismatch); messages are stored but not delivered" "run /agmsg actas dana in that session"
  other="$(down_notice_key agmsgd.seat "agmsg/someone")"
  down_notice_set "$other" down "agmsgd cannot reach someone@agmsg (x); messages are stored but not delivered" "run /agmsg actas someone in that session"
  pairs="$(printf 'crew\tdana')"
  run down_notice_print_seats "$pairs"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "AGMSG: agmsgd is not delivering to this seat (dana@crew) since"
  printf '%s\n' "$output" | grep -qF "(role_session_project_mismatch). Messages sent to it are stored but not delivered."
  printf '%s\n' "$output" | grep -qF "recover with: run /agmsg actas dana in this session"
  refute grep -qF "someone" <<<"$output"
  run down_notice_print_seats "$pairs"
  printf '%s\n' "$output" | grep -qF "(dana@crew)"
  run down_notice_print_once
  refute grep -qF "dana@crew" <<<"$output"
  printf '%s\n' "$output" | grep -qF "someone@agmsg"
}

@test "print_seats with no pairs or no record prints nothing" {
  run down_notice_print_seats ""
  [ -z "$output" ]
  run down_notice_print_seats "$(printf 'crew\tdana')"
  [ -z "$output" ]
}

# A record can hold NUL bytes: a file the OS zero-filled after a hard reset (Windows), one written
# as UTF-16, or a good record with a NUL tail. The shell drops them and, on bash 4.4 and newer,
# warns on stderr for every read. The records are read without that noise, and a record that is
# nothing but NUL bytes lost its content, but not its name: it shows as a damaged record of that
# component, once at session start, and the component's own clear removes it.
@test "records with NUL bytes: read silently, the readable ones shown, an all-NUL one shown as damaged by its name" {
  down_notice_set good down "the engine is down" "bash remote.sh sync start t1"
  python3 - "$DIR" <<'PY'
import sys
d = sys.argv[1]
rec = open(d + '/good.json', 'rb').read()
open(d + '/nulfill.json', 'wb').write(b'\0' * len(rec))
open(d + '/nultail.json', 'wb').write(rec.replace(b'good', b'nultail') + b'\0' * 40)
open(d + '/utf16.json', 'wb').write(rec.replace(b'good', b'utf16').decode().encode('utf-16-le'))
PY
  down_notice_list >"$BATS_TEST_TMPDIR/list.out" 2>"$BATS_TEST_TMPDIR/list.err"
  [ ! -s "$BATS_TEST_TMPDIR/list.err" ]
  [ "$(wc -l <"$BATS_TEST_TMPDIR/list.out" | tr -d ' ')" -eq 4 ]
  refute grep -q "^$(printf '\t')" "$BATS_TEST_TMPDIR/list.out"
  cut -f1 "$BATS_TEST_TMPDIR/list.out" | sort | tr '\n' ' ' | grep -qF "good nulfill nultail utf16 "
  [ "$(grep '^nulfill' "$BATS_TEST_TMPDIR/list.out")" = "$(printf 'nulfill\tdown\t-\t-\t')" ]
  down_notice_print >"$BATS_TEST_TMPDIR/print.out" 2>"$BATS_TEST_TMPDIR/print.err"
  [ ! -s "$BATS_TEST_TMPDIR/print.err" ]
  [ "$(grep -c '^AGMSG: ' "$BATS_TEST_TMPDIR/print.out")" -eq 4 ]
  grep -qxF "AGMSG: nulfill may be down: its record is damaged and cannot be read." "$BATS_TEST_TMPDIR/print.out"
  down_notice_print_once >"$BATS_TEST_TMPDIR/once.out" 2>"$BATS_TEST_TMPDIR/once.err"
  [ ! -s "$BATS_TEST_TMPDIR/once.err" ]
  [ "$(grep -c '^AGMSG: ' "$BATS_TEST_TMPDIR/once.out")" -eq 4 ]
  # shown once: the second start prints nothing for any of them
  down_notice_print_once >"$BATS_TEST_TMPDIR/once2.out" 2>"$BATS_TEST_TMPDIR/once2.err"
  [ ! -s "$BATS_TEST_TMPDIR/once2.out" ]
  [ ! -s "$BATS_TEST_TMPDIR/once2.err" ]
  # the component's own clear removes the record and its shown marker by the same name
  down_notice_clear nulfill
  [ ! -e "$DIR/nulfill.json" ]
  [ ! -e "$DIR/nulfill.json.shown" ]
  down_notice_list | cut -f1 | refute grep -qx nulfill
}

@test "a damaged agmsgd.seat record is named at that seat's start, without a recovery line" {
  local key
  key="$(down_notice_key agmsgd.seat "t/a")"
  mkdir -p "$DIR"
  printf '\0\0\0\0\0\0\0\0' > "$DIR/$key.json"
  run down_notice_print_seats "$(printf 't\ta')"
  [ "$output" = "AGMSG: agmsgd may not be delivering to this seat (a@t): its record is damaged and cannot be read." ]
}

@test "a record without a trailing newline is read whole" {
  mkdir -p "$DIR"
  printf '{"component":"nonl","state":"down","reason":"r","recovery":"c","since":"2026-12-29T00:00:00Z","updated":"2026-12-29T00:00:00Z"}' > "$DIR/nonl.json"
  run down_notice_list
  [ "$output" = "$(printf 'nonl\tdown\t2026-12-29T00:00:00Z\tr\tc')" ]
}
