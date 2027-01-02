#!/usr/bin/env bash
# daemon-intent.sh — read agmsgd's intent (daemon_intent in run/install.db) from a shell.
#
# Three answers, kept apart: the value, "there is no record", and "there is a record and it could
# not be read". A writer holding the store for a moment (agmsgd claiming or ending, a start or stop
# under the install lock) is waited out up to the caller's timeout; a read that still fails is
# never taken for "off" or "never turned on", which is how an update used to leave agmsgd stopped
# without a word.
#
# No dependencies and no process besides the one sqlite3: it is read on session start and on the
# send path.

[ -n "${_AGMSG_DAEMON_INTENT_SH:-}" ] && return 0
_AGMSG_DAEMON_INTENT_SH=1

# agmsg_daemon_intent_read <install.db> <timeout ms> <select expression>
#   Prints the expression's value for the intent row (CR stripped, for sqlite3.exe).
#   0: read.  1: no install.db (nothing is created).  2: install.db is there but could not be read.
agmsg_daemon_intent_read() {
  local db="$1" ms="$2" expr="$3" out
  [ -f "$db" ] || return 1
  case "$ms" in ''|*[!0-9]*) ms=5000 ;; esac
  # Read-only without -readonly: a -readonly open cannot recover a live WAL file whose last writer
  # died uncleanly (see lib/sqlite-output.sh), which would read as "could not be read" here. A
  # normal open with query_only refuses every write from this connection, and the file is known to
  # exist (above), so nothing is created.
  out="$(sqlite3 -batch -cmd ".timeout $ms" "$db" "pragma query_only=1; SELECT $expr FROM daemon_intent;" 2>/dev/null)" || return 2
  printf '%s' "${out//$'\r'/}"
}
