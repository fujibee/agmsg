#!/usr/bin/env bash
set -euo pipefail

# Usage: history.sh <team> [agent_id] [limit]
# Shows message history. If agent_id given, shows only that agent's messages.

TEAM="${1:?Usage: history.sh <team> [agent_id] [limit]}"
AGENT="${2:-}"
LIMIT="${3:-20}"
# A non-numeric limit would otherwise be interpolated straight into the SQL
# text below (e.g. "1; DELETE FROM messages; --"); fall back to the default
# rather than passing it through, mirroring the interval-validation idiom
# used elsewhere (config.sh, watch.sh).
case "$LIMIT" in ''|*[!0-9]*) LIMIT=20 ;; esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/validate.sh"
# Refuse unknown teams before storage resolution or self-naming side effects.
agmsg_validate_team_name "$TEAM" || exit 1
if [ ! -f "$SCRIPT_DIR/../teams/$TEAM/config.json" ]; then
  echo "agmsg: team not found: $TEAM" >&2
  exit 1
fi
source "$SCRIPT_DIR/lib/storage.sh"
agmsg_storage_load

# <agent> here is only a filter on whose messages to show; the caller is not
# necessarily that seat (a seat reads another seat's history all the time). So
# this does not name the caller's pane or session after <agent> -- doing so
# rewrote the other seat's pane record to the reader's pane (#1756). send.sh
# and inbox.sh take the acting seat's own name and keep the self-naming.

# A history read must not create a store, so a team that has never been written
# to has no file yet. Since the stores split per team that is the ordinary state
# of a freshly joined team rather than a broken install, and it reads out the
# same as an empty history. Driver-level, so it works for jsonl too.
if ! storage_store_exists "$TEAM"; then
  echo "No message history."
  exit 0
fi

# History (events ∪ legacy) via the facade; <agent> optional — omitted = whole
# team (§2.1). The driver returns the most recent --limit records already in
# chronological order, so no reversal here.
HIST_JSONL=$(storage_history "$TEAM" "$AGENT" --limit "$LIMIT")

if [ -z "$HIST_JSONL" ]; then
  echo "No message history."
  exit 0
fi

# Parse to "from \x1f to \x1f body \x1f at \x1f id" rows (no jq; cf. lib/hooks-json.sh).
# The quote is held in a variable, never written as \' in the pattern: bash 3.2
# (macOS /bin/bash) keeps the backslash of a \' REPLACEMENT, so the inline form
# doubles a quote into \'\' there while producing '' on bash 4+. Same shape as
# _sqlite_sync_lit_into in sqlite-sync.sh, which documents the same hazard.
_AGMSG_SQ="'"

# #777: same argv-length exposure on the display path. Capping --limit does not bound this
# one either, because a single long body can carry it past the ceiling on its own.
_agmsg_rows_sql=$(mktemp "${TMPDIR:-/tmp}/agmsg-history-rows.XXXXXX") || exit 13
trap 'rm -f "$_agmsg_rows_sql"' EXIT HUP INT TERM
{
  printf "%s\n" "SELECT json_extract(value,'\$.from') || char(31) ||"
  printf "%s\n" "       json_extract(value,'\$.to') || char(31) ||"
  printf "%s\n" "       replace(replace(${_AGMSG_SQL_BODY_DISPLAY}, char(13), ''), char(10), char(30)) || char(31) ||"
  printf "%s\n" "       json_extract(value,'\$.at') || char(31) ||"
  printf "%s\n" "       json_extract(value,'\$.id')"
  printf "FROM json_each('"
  (
    # In a UTF-8 locale, Bash replacement can be slow on large inputs containing non-ASCII text.
    # Quoting only touches ASCII bytes. Keep the locale change in this subshell.
    export LC_ALL=C
    v=$(paste -sd, - <<< "$HIST_JSONL") || exit
    printf '[%s]' "${v//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
  ) || exit 13
  printf "');\n"
} > "$_agmsg_rows_sql"
# Windows sqlite3.exe may treat redirected stdin as interactive input unless
# batch mode is explicit, returning success without evaluating the SQL. Keep
# the stdin path (it avoids command-line length limits) and make the mode
# explicit on every platform.
ROWS=$(agmsg_sqlite -batch ':memory:' < "$_agmsg_rows_sql")
rm -f "$_agmsg_rows_sql"
trap - EXIT HUP INT TERM

# Read-state for the ●(unread)/○(read) marker (G2(c)): read-state is
# recipient-scoped and not carried on a history record, so derive it by unioning
# storage_list_unread over the distinct recipients in this slice. (Phase 1:
# mark-read still lands in legacy read_at, which the facade UNION reflects.)
RECIPIENTS=$(while IFS=$'\x1f' read -r _f to _rest; do
  [ -n "$to" ] && printf '%s\n' "$to"
done <<< "$ROWS" | sort -u)

_history_unread_ids() {
  if declare -F storage_list_unread_ids >/dev/null; then
    storage_list_unread_ids "$1" "$2"
  else
    # JSONL keeps its existing unread lookup. Send SQL through stdin so a
    # backlog is never passed as a process argument.
    local unread
    unread=$(storage_list_unread "$1" "$2") || return
    [ -n "$unread" ] || return 0
    local sql rc=0
    sql=$(mktemp "${TMPDIR:-/tmp}/agmsg-history-unread.XXXXXX") || return
    {
      printf "SELECT json_extract(value,'\$.id') FROM json_each('"
      (
        export LC_ALL=C
        v=$(paste -sd, - <<< "$unread") || exit
        printf '[%s]' "${v//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
      ) && printf "');\n"
    } > "$sql" && agmsg_sqlite -batch ':memory:' < "$sql" || rc=$?
    rm -f "$sql"
    return "$rc"
  fi
}

UNREAD_IDS=""
while IFS= read -r r; do
  [ -n "$r" ] || continue
  ids=$(_history_unread_ids "$TEAM" "$r") || continue
  UNREAD_IDS+="$ids"$'\n'
done <<< "$RECIPIENTS"

while IFS=$'\x1f' read -r from to body ts id; do
  [ -n "$ts$from$to$body" ] || continue
  if [[ $'\n'"$UNREAD_IDS" == *$'\n'"$id"$'\n'* ]]; then status='●'; else status='○'; fi
  # A body's line breaks arrive as \x1e (one row per message); show them as
  # line breaks, indented under the header (#1780).
  echo "  $status [$ts] $from → $to: ${body//$'\x1e'/$'\n'      }"
done <<< "$ROWS"
