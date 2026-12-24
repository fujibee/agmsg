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
# ONE sqlite3 invocation, ever -- not a first call for the result and a
# second, on failure, to re-fetch the error text. A second, separate
# invocation races the thing this helper exists to handle: install.db
# recovering from a killed writer is exactly a condition that can fail
# once and succeed on an immediate retry, so a second call made only
# after the first failed can succeed itself, hand back an empty error
# string for a failure that really happened, and have every caller's "is
# this reason non-empty" guard swallow it right back into silence.
#
# stderr is captured to a file, read only when sqlite3's own exit code is
# non-zero, and never merged into the captured value (no `2>&1`): sqlite3
# writes to stderr on a SUCCESSFUL run too, under an interactive stdin --
# "-- Loading resources from ~/.sqliterc" when stdin is a tty and the user
# has one. `-batch` turns that off regardless of the caller's stdin, as a
# second line of defense; the file split means even an stderr write
# `-batch` does not cover never reaches the value on the success path.
#
# That file is made with `mktemp` INSIDE the install's own private
# directory, beside the database ("$db.ro-err.XXXXXX"), not a bare
# constructed name in a shared /tmp: mktemp creates it exclusively (no
# following an attacker-planted symlink, unlike a bare `2>path` on a
# predictable name) at mode 0600, and the private run/ directory this
# helper already requires $db to exist in is not shared with other local
# users in the first place -- a symlink-planting attack needs a directory
# an attacker can write to, which this one is not. Belt and suspenders:
# wrong location defeats the attack even without exclusive create; wrong
# create mode is caught even in a directory that turned out to be shared.
#
# Cost, stated plainly: one sqlite3 call per read (as before `-batch` was
# added) plus one `mktemp` plus one `rm`, on every call -- not zero extra
# processes, and not scaled by anything this function doesn't already
# scale by (once per read, never on a timer, never by N).
agmsg_sqlite_capture_ro() {
  local db="$1" n sql out rc errf
  shift
  if [ ! -f "$db" ]; then
    printf '%s is not there' "$db"
    return 1
  fi
  n=$#
  sql="${!n}"
  set -- "${@:1:$((n-1))}"
  if ! errf="$(mktemp "$db.ro-err.XXXXXX" 2>/dev/null)"; then
    # mktemp itself failed (directory gone, out of space, ...): read
    # without a stderr capture rather than risk reading a stale or
    # attacker-controlled path. The result is unaffected; only the
    # failure-path reason degrades to the generic fallback below.
    out="$(sqlite3 -batch "$@" "$db" "pragma query_only=1; $sql" 2>/dev/null)" || rc=$?
    rc="${rc:-0}"
    if [ "$rc" -ne 0 ]; then
      printf '%s' "sqlite3 exited $rc and its error file could not be made"
      return "$rc"
    fi
    out="${out%$'\r'}"
    printf '%s' "$out"
    return 0
  fi
  rc=0
  out="$(sqlite3 -batch "$@" "$db" "pragma query_only=1; $sql" 2>"$errf")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    local err
    err="$(<"$errf")" 2>/dev/null
    rm -f "$errf"
    err="${err%%$'\n'*}"
    [ -n "$err" ] || err="sqlite3 exited $rc with no message"
    printf '%s' "$err"
    return "$rc"
  fi
  rm -f "$errf"
  out="${out%$'\r'}"
  printf '%s' "$out"
}
