#!/usr/bin/env bash
# Capture one sqlite3 result while normalizing the CR from native Windows
# sqlite3.exe's CRLF line ending. Callers use this for scalar or JSON output.

[ -n "${_AGMSG_SQLITE_OUTPUT_SH:-}" ] && return 0
_AGMSG_SQLITE_OUTPUT_SH=1

agmsg_sqlite_capture() {
  local output
  output="$(sqlite3 "$@" 2>/dev/null)" || return $?
  output="${output%$'\r'}"
  printf '%s' "$output"
}

# A read-only query against a database that may be the live WAL file a
# daemon or hook is also writing. `sqlite3 -readonly` cannot even OPEN such a
# file after its last writer was killed without a clean shutdown (measured:
# "attempt to write a readonly database" / "unable to open database file") --
# -readonly still has to roll the WAL forward to read a consistent snapshot,
# and rolling forward is a write. A normal open with `pragma query_only=1`
# can do that roll-forward and then refuses every write from this
# connection's own SQL, which is the actual property callers want (see
# lib/codex-own-pane.sh's longer-standing comment on the same fact).
#
# The last positional argument is the SQL; everything before it (db path,
# -cmd, -separator, ...) is passed through unchanged. On success, prints the
# captured row(s) exactly like agmsg_sqlite_capture. On failure, prints
# nothing, returns the sqlite3 exit code, and sets AGMSG_SQLITE_RO_ERR to a
# one-line reason -- fetched with one extra sqlite3 call, made only on this
# already-rare failure path, never on the success path.
agmsg_sqlite_capture_ro() {
  local n=$# sql out rc
  sql="${!n}"
  set -- "${@:1:$((n-1))}"
  rc=0
  out="$(sqlite3 "$@" "pragma query_only=1; $sql" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    AGMSG_SQLITE_RO_ERR="$(sqlite3 "$@" "pragma query_only=1; $sql" 2>&1 1>/dev/null)"
    AGMSG_SQLITE_RO_ERR="${AGMSG_SQLITE_RO_ERR%%$'\n'*}"
    return "$rc"
  fi
  out="${out%$'\r'}"
  printf '%s' "$out"
}
