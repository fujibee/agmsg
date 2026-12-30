#!/usr/bin/env bash
# Private adapter between the Node polling engine and sourced storage drivers.
#
# Exit statuses this adapter itself can end with (the driver's own pass through):
#    2  usage
#   11  the store was BUSY: another writer held it past the busy timeout
#       (sqlite3 "database is locked"). Not a failed check -- the same call with
#       the same input succeeds once that writer is gone -- so the engine waits
#       and retries it (remote-sync.mjs `driver`) instead of giving up. 11 because
#       it is the hole in the storage driver's own 10-14 block (10 jq missing,
#       12 reconcile transaction failed, 13 a check failed, 14 operation
#       unsupported); 15-19 are the roster driver's, and 75 is the test-only
#       abort-after-seal injection -- 75 was the first candidate and would have
#       made that test's assertion mean two things.
#   14  the loaded storage driver has no such operation
set -euo pipefail

# Node passes native paths on Windows (`\` separators). Only paths that start
# with a drive letter or are UNC get normalized; no extra process is started.
SCRIPT_DIR="$(_d="$0"; case "$_d" in ([A-Za-z]:[\\/]*|\\\\*) _d="${_d//\\//}" ;; esac; case "$_d" in (*/*) _d="${_d%/*}"; [ -n "$_d" ] || _d=/ ;; (*) _d=. ;; esac; cd "$_d" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
export SKILL_DIR
# shellcheck disable=SC1091
. "$SKILL_DIR/scripts/lib/storage.sh"
agmsg_storage_load
# Settle the sqlite3 escape probe in this shell before anything runs in a command
# substitution: a probe made inside one dies with it and runs again on the next.
agmsg_sqlite_warm
# One verb is one short process: a team's partition cannot move under it in a
# way it could act on, so look each team up once (see storage.sh).
_AGMSG_PARTITION_PROCESS_CACHE=1

# Every sqlite3 call the driver makes below records how it ended in this file
# (storage.sh `_agmsg_sqlite_recording`), so a non-zero exit can be told apart
# by its cause AFTER the fact. The driver functions return 13 for every failed
# check and discard the statement's stderr where they call it, which is where
# SQLITE_BUSY -- a condition of the moment, not of the input -- was being
# reported as a permanent refusal. That is how #910 lost 4,100 messages for
# five days: an unlock's reprocess was on page 133 of 173 when an engine's first
# prepare took the store for 63 s, the next page's `storage_init` waited out the
# 5 s busy timeout, and the 13 it returned read as "this page cannot be
# processed" rather than "not now".
op="${1:-}"; shift || true
# The two fingerprint operations run every cycle of a quiet team and each is one read-only SELECT, so
# they do not make the file up front: that was a mktemp and two rm per call. They name it (no process
# needed), and `_agmsg_sqlite_recording` creates it only when a statement did not end ok, with the same
# one word in it; nothing exists on disk for a call that succeeded, and the adapter removes it only if
# it does. Windows keeps the file made up front, as before.
AGMSG_SQLITE_OUTCOME_LAZY=""
case "$op:$OSTYPE" in
  push-fingerprint:msys*|push-fingerprint:cygwin*|push-fingerprint:win32*|\
  read-ranges-fingerprint:msys*|read-ranges-fingerprint:cygwin*|read-ranges-fingerprint:win32*) ;;
  push-fingerprint:*|read-ranges-fingerprint:*) AGMSG_SQLITE_OUTCOME_LAZY=1 ;;
esac
if [ -n "$AGMSG_SQLITE_OUTCOME_LAZY" ]; then
  AGMSG_SQLITE_OUTCOME_FILE="${TMPDIR:-/tmp}/agmsg-outcome.$$.$RANDOM$RANDOM"
  export AGMSG_SQLITE_OUTCOME_LAZY
  trap '[ ! -e "$AGMSG_SQLITE_OUTCOME_FILE" ] || rm -f "$AGMSG_SQLITE_OUTCOME_FILE"' EXIT
else
  AGMSG_SQLITE_OUTCOME_FILE="$(mktemp)" || exit 1
  trap 'rm -f "$AGMSG_SQLITE_OUTCOME_FILE"' EXIT
fi
export AGMSG_SQLITE_OUTCOME_FILE

rc=0
case "$op" in
  capabilities) command -v storage_describe >/dev/null 2>&1 || exit 14
                capabilities=$(storage_describe | sed -n 's/^capabilities=//p')
                jq -nc --arg value "$capabilities" \
                  '{type:"sync_driver_capabilities",capabilities:($value|split(",")|map(select(length>0)))}' ;;
  prepare)   command -v storage_sync_prepare_push >/dev/null 2>&1 || exit 14
             storage_sync_prepare_push "$@" ;;
  push-fingerprint) command -v storage_sync_push_fingerprint >/dev/null 2>&1 || exit 14
                    storage_sync_push_fingerprint "$@" ;;
  reconcile) command -v storage_sync_reconcile_push >/dev/null 2>&1 || exit 14
             storage_sync_reconcile_push "$@" ;;
  apply)     command -v storage_sync_apply_pull >/dev/null 2>&1 || exit 14
             storage_sync_apply_pull "$@" ;;
  reprocess) command -v storage_sync_reprocess >/dev/null 2>&1 || exit 14
             storage_sync_reprocess "$@" ;;
  final-count) command -v storage_sync_final_count >/dev/null 2>&1 || exit 14
               storage_sync_final_count "$@" ;;
  history-position) command -v storage_sync_history_position >/dev/null 2>&1 || exit 14
                    storage_sync_history_position "$@" ;;
  history-count) command -v storage_sync_history_count >/dev/null 2>&1 || exit 14
                 storage_sync_history_count "$@" ;;
  history-bound) command -v storage_sync_history_bound >/dev/null 2>&1 || exit 14
                 storage_sync_history_bound "$@" ;;
  history-range) command -v storage_sync_history_range >/dev/null 2>&1 || exit 14
                 storage_sync_history_range "$@" ;;
  queued-count) command -v storage_sync_queued_count >/dev/null 2>&1 || exit 14
                storage_sync_queued_count "$@" ;;
  start-after) command -v storage_sync_start_after >/dev/null 2>&1 || exit 14
               storage_sync_start_after "$@" ;;
  resync-status) command -v storage_sync_resync_status >/dev/null 2>&1 || exit 14
                 storage_sync_resync_status "$@" ;;
  resync) command -v storage_sync_resync >/dev/null 2>&1 || exit 14
          storage_sync_resync "$@" ;;
  read-prepare) command -v storage_sync_prepare_read_state >/dev/null 2>&1 || exit 14
                storage_sync_prepare_read_state "$@" ;;
  read-apply) command -v storage_sync_apply_read_state >/dev/null 2>&1 || exit 14
              storage_sync_apply_read_state "$@" ;;
  read-ranges-prepare) command -v storage_sync_prepare_read_ranges >/dev/null 2>&1 || exit 14
                       storage_sync_prepare_read_ranges "$@" ;;
  read-ranges-fingerprint) command -v storage_sync_read_ranges_fingerprint >/dev/null 2>&1 || exit 14
                           storage_sync_read_ranges_fingerprint "$@" ;;
  read-ranges-apply) command -v storage_sync_apply_read_ranges >/dev/null 2>&1 || exit 14
                     storage_sync_apply_read_ranges "$@" ;;
  read-block) command -v storage_sync_block_read_state >/dev/null 2>&1 || exit 14
              storage_sync_block_read_state "$@" ;;
  read-unblock) command -v storage_sync_unblock_read_state >/dev/null 2>&1 || exit 14
                storage_sync_unblock_read_state "$@" ;;
  *) echo "usage: storage-sync-driver.sh capabilities|prepare|push-fingerprint|reconcile|apply|reprocess|history-position|history-bound|history-range|queued-count|start-after|resync-status|resync|read-prepare|read-apply|read-ranges-fingerprint|read-ranges-prepare|read-ranges-apply|read-block|read-unblock ..." >&2; exit 2 ;;
esac || rc=$?

# The operation failed and its last statement was the one that ran out of busy
# timeout: say so, on top of whatever the driver already said about the site,
# and exit 11 so the caller can tell this from a check that failed.
if [ "$rc" -ne 0 ] && [ "$(cat "$AGMSG_SQLITE_OUTCOME_FILE" 2>/dev/null)" = busy ]; then
  printf 'agmsg: sqlite-sync: %s: the store is busy -- another writer held it past the %sms busy timeout (SQLITE_BUSY); this is not a failed check, the same call succeeds once that writer is done\n' \
    "$op" "${AGMSG_BUSY_TIMEOUT:-5000}" >&2
  rm -f "$AGMSG_SQLITE_OUTCOME_FILE"
  exit 11
fi
# Explicit, not left to the EXIT trap above: storage_sync_apply_pull and
# storage_sync_apply_read_state each set their OWN `trap ... EXIT INT TERM
# HUP` for their own sql file partway through (sqlite-sync.sh), and a bash
# trap for one signal replaces the previous handler rather than stacking --
# so by the time either of those returns, the EXIT trap above has already
# been silently replaced (or cleared) and no longer removes this file. That
# happens on every ordinary, successful call to either operation, not only
# on a hang or a kill, and was the actual cause of the real /tmp fill this
# guards against -- not stacking traps to recover the old one back is the
# point: it is also depended on directly by every test that calls the
# sqlite-sync.sh functions on their own, without this driver process (and,
# inside this one process, by `_agmsg_sqlite_recording`'s outcome write
# itself needing the file to still exist for the busy check above).
# A fingerprint call that ended ok made no file, so there is nothing to remove (and no process to start).
[ -z "$AGMSG_SQLITE_OUTCOME_LAZY" ] || [ -e "$AGMSG_SQLITE_OUTCOME_FILE" ] || exit "$rc"
# One rm, not two, for the operations that made the file only when needed: they never replaced the
# EXIT trap, and this is the removal, so the trap has nothing left to do. The other operations keep both.
[ -z "$AGMSG_SQLITE_OUTCOME_LAZY" ] || trap - EXIT
rm -f "$AGMSG_SQLITE_OUTCOME_FILE"
exit "$rc"
