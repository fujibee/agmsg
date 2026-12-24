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
# file once its last writer dies without a clean shutdown: a read-only
# connection cannot rebuild a missing -shm or roll a WAL forward
# (SQLITE_READONLY_RECOVERY / READONLY_CANTINIT), and both are needed to
# answer a consistent read. A normal open with `pragma query_only=1` can do
# that recovery and then refuses every write from this connection's own SQL,
# which is the actual property callers want (see lib/codex-own-pane.sh's
# longer-standing comment on the same fact). This split has not been
# reproduced on demand on this machine or in CI (see the PR body); it is
# applied on the documented sqlite3 behavior above, not a local measurement.
#
# Unlike -readonly, a normal open CREATES the file when it is missing -- so
# this helper takes the database path as its own first argument (not folded
# into the sqlite3 arglist) and refuses to open at all when that path is not
# a file, rather than silently manufacturing an empty install.db that every
# later `[ -f install.db ]` check would then read as "a record exists".
#
# Usage: agmsg_sqlite_capture_ro <db_path> [sqlite3 args...] <sql>
# -- db_path is always first; everything between it and the final SQL
# argument (-cmd, -separator, ...) is passed through to sqlite3 unchanged.
#
# The error, on failure, comes back through the SAME channel as the normal
# result (this function's own stdout) rather than a side-effect variable:
# every caller invokes this through `x="$(agmsg_sqlite_capture_ro ...)"`,
# which runs the whole function in a subshell, so a variable this function
# assigns is gone the moment that subshell exits -- only its stdout and its
# exit code cross that boundary. Check the exit code; `$out` (or whatever the
# caller named it) IS the reason on failure, already one line.
#
# ONE sqlite3 invocation, stdout and stderr merged into the same capture --
# not a first call for the result and a second, on failure, to re-fetch the
# error text. A second, separate invocation races the thing this helper
# exists to handle: install.db recovering from a killed writer is exactly a
# condition that can fail once and succeed on an immediate retry, so a
# second call made only after the first failed can succeed itself, hand
# back an empty error string for a failure that really happened, and have
# every caller's "is this reason non-empty" guard swallow it right back into
# silence. Capturing everything from the one call that actually failed
# removes the chance of the two calls disagreeing: there is only one.
agmsg_sqlite_capture_ro() {
  local db="$1" n sql out rc
  shift
  if [ ! -f "$db" ]; then
    printf '%s is not there' "$db"
    return 1
  fi
  n=$#
  sql="${!n}"
  set -- "${@:1:$((n-1))}"
  rc=0
  out="$(sqlite3 "$@" "$db" "pragma query_only=1; $sql" 2>&1)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s' "${out%%$'\n'*}"
    return "$rc"
  fi
  out="${out%$'\r'}"
  printf '%s' "$out"
}
