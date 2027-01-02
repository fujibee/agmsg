#!/usr/bin/env bash
set -euo pipefail

# Usage: history.sh <team> [agent_id] [limit] [--before]
# Shows message history. If agent_id given, shows only that agent's messages.
# --before: on a team synced with a server, first fetch ONE older page from the
# server into the local store (what a machine that started "from now" does not
# hold), then show the history as usual with that page included. Run it again
# to go back another page. A team that is not synced says so and shows what is
# local. Nothing is moved backwards: the sync cursor and read state stay put.

BEFORE=0
_pos=()
for _a in "$@"; do
  case "$_a" in
    --before) BEFORE=1 ;;
    *) _pos+=("$_a") ;;
  esac
done
set -- ${_pos[@]+"${_pos[@]}"}

TEAM="${1:?Usage: history.sh <team> [agent_id] [limit] [--before]}"
AGENT="${2:-}"
LIMIT="${3:-20}"
# A non-numeric limit would otherwise be interpolated straight into the SQL
# text below (e.g. "1; DELETE FROM messages; --"); fall back to the default
# rather than passing it through, mirroring the interval-validation idiom
# used elsewhere (config.sh, watch.sh).
case "$LIMIT" in ''|*[!0-9]*) LIMIT=20 ;; esac

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/validate.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/team-alias.sh"
agmsg_team_resolve_alias_to_dir "$TEAM"; TEAM="$_AGMSG_TEAM_ALIAS_RESULT"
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

FETCH_RC=0
RANGE=""
if [ "$BEFORE" = 1 ]; then
  # One Node process and its storage-driver calls; the page is written in one
  # transaction, so a failure here leaves the local history exactly as it was and
  # the listing below still runs. stderr is the person-facing note.
  _fetched=$("$SCRIPT_DIR/remote-sync.sh" history --team "$TEAM") || FETCH_RC=$?
  RANGE=$(printf '%s\n' "$_fetched" | sed -n 's/^range=\([0-9][0-9]*:[0-9][0-9]*\)$/\1/p' | tail -n 1)
fi

# A history read must not create a store, so a team that has never been written
# to has no file yet. Since the stores split per team that is the ordinary state
# of a freshly joined team rather than a broken install, and it reads out the
# same as an empty history. Driver-level, so it works for jsonl too.
if ! storage_store_exists "$TEAM"; then
  echo "No message history."
  exit "$FETCH_RC"
fi

# History (events ∪ legacy) via the facade; <agent> optional — omitted = whole
# team (§2.1). The driver returns the most recent --limit records already in
# chronological order, so no reversal here.
HIST_JSONL=$(storage_history "$TEAM" "$AGENT" --limit "$LIMIT")

# The page --before just fetched is listed in full, with the usual window: the
# window is the latest N, so an older page would otherwise fall outside it.
MERGED=0
if [ -n "$RANGE" ]; then
  _page_rc=0
  _page=$("$SCRIPT_DIR/internal/storage-sync-driver.sh" history-range "$TEAM" "${RANGE%%:*}" "${RANGE##*:}" "$AGENT") || _page_rc=$?
  if [ "$_page_rc" -ne 0 ]; then
    # The page was fetched and stored, and could not be read back: say so, list
    # the usual window only, and let the status carry it.
    echo "agmsg: history --before: the fetched page (server sequence ${RANGE%%:*}..${RANGE##*:}) could not be read back (exit $_page_rc); showing the usual window only" >&2
    FETCH_RC=$_page_rc
    _page=""
  fi
  if [ -n "$_page" ]; then
    HIST_JSONL="$HIST_JSONL"${HIST_JSONL:+$'\n'}"$_page"
    MERGED=1
  fi
fi

if [ -z "$HIST_JSONL" ]; then
  echo "No message history."
  exit "$FETCH_RC"
fi

# Parse to "from \x1f to \x1f body \x1f at \x1f id" rows (no jq; cf. lib/hooks-json.sh).
# The quote is held in a variable, never written as \' in the pattern: bash 3.2
# (macOS /bin/bash) keeps the backslash of a \' REPLACEMENT, so the inline form
# doubles a quote into \'\' there while producing '' on bash 4+. Same shape as
# _sqlite_sync_lit_into in sqlite-sync.sh, which documents the same hazard.
_AGMSG_SQ="'"
_arr="[$(printf '%s' "$HIST_JSONL" | LC_ALL=C paste -sd, -)]"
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
  if [ "$MERGED" = 1 ]; then
    # The window and the fetched page overlap or sit side by side: one row per
    # message id, in time order.
    printf "FROM (SELECT value, MIN(key) AS k FROM json_each('"
    printf '%s' "${_arr//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
    printf "') GROUP BY json_extract(value,'\$.id')) ORDER BY json_extract(value,'\$.at'), k;\n"
  else
    printf "FROM json_each('"
    printf '%s' "${_arr//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
    printf "');\n"
  fi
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

# A team that syncs on demand has no engine, so what the recipients have read reaches this
# machine only when something asks the server. One bounded read-state step (no pull, no push,
# no roster) runs before the marks are drawn. When it did not finish, every mark depends on
# state that may be stale and shows "?", with one line saying why; no read time is invented.
_history_refresh_failed=""
if [ -r "$SCRIPT_DIR/lib/fetch-team.sh" ]; then
  # shellcheck source=scripts/lib/fetch-team.sh
  . "$SCRIPT_DIR/lib/fetch-team.sh"
  if agmsg_team_syncs_on_demand "$TEAM"; then
    agmsg_read_flush "$TEAM" "$(agmsg_fetch_bound AGMSG_HISTORY_FETCH_SECONDS 5)" ||
      _history_refresh_failed="${AGMSG_FETCH_REASON:-the read-state step did not finish}"
  fi
fi

# The one place the read state of a recipient is looked up. A lookup that fails
# marks the recipient unknown rather than leaving its messages looking read; the
# server-backed lookup that will replace this keeps the same contract: it prints the
# recipient's unread ids and returns non-zero when the answer is not known.
_history_unread_jsonl() {
  # Test seam, like inbox.sh's mark barrier: make one recipient's lookup fail.
  if [ -n "${AGMSG_TEST_UNREAD_LOOKUP_FAIL:-}" ] && [ "${AGMSG_TEST_UNREAD_LOOKUP_FAIL}" = "$2" ]; then return 1; fi
  storage_list_unread "$1" "$2"
}

UNREAD_IDS=""
UNKNOWN_RECIPIENTS=""
while IFS= read -r r; do
  [ -n "$r" ] || continue
  if ! u=$(_history_unread_jsonl "$TEAM" "$r"); then
    UNKNOWN_RECIPIENTS+="$r"$'\n'
    continue
  fi
  [ -n "$u" ] || continue
  uarr="[$(printf '%s' "$u" | LC_ALL=C paste -sd, -)]"
  # #777: a recipient's unread backlog grows independently of the display limit, so
  # interpolating it into one argv element eventually exceeds the ceiling on a SINGLE
  # argument -- on Linux `MAX_ARG_STRLEN`, 131,072 bytes. Measured: the failing
  # statement for a 2,079-message team was 125,945 bytes, which is nowhere near
  # `ARG_MAX` (2,097,152 here) because ARG_MAX bounds argv plus environment in total,
  # not any one element of it. The distinction decides the repair: splitting one long
  # statement into several shorter arguments satisfies MAX_ARG_STRLEN and leaves
  # ARG_MAX untouched, and a reader who has the wrong limit in mind reaches for the
  # wrong fix. Note also that MAX_ARG_STRLEN is a kernel constant with no getconf key,
  # so the limit that bites is the one the tools cannot show you.
  #
  # Pass the statement on stdin instead, mirroring drivers/storage/sqlite-sync.sh:1082.
  # printf is a bash builtin, so feeding it a large value does not exec at all and can
  # hit neither ceiling.
  _agmsg_unread_sql=$(mktemp "${TMPDIR:-/tmp}/agmsg-history-unread.XXXXXX") || continue
  trap 'rm -f "$_agmsg_unread_sql"' EXIT HUP INT TERM
  {
    printf "SELECT json_extract(value,'\$.id') FROM json_each('"
    printf '%s' "${uarr//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
    printf "');\n"
  } > "$_agmsg_unread_sql"
  ids=$(agmsg_sqlite -batch ':memory:' < "$_agmsg_unread_sql")
  rm -f "$_agmsg_unread_sql"
  trap - EXIT HUP INT TERM
  UNREAD_IDS+="$ids"$'\n'
done <<< "$RECIPIENTS"

while IFS=$'\x1f' read -r from to body ts id; do
  [ -n "$ts$from$to$body" ] || continue
  # Builtin match, not another grep per row: the listing already spawns one.
  if [ -n "$_history_refresh_failed" ] || [[ $'\n'"$UNKNOWN_RECIPIENTS" == *$'\n'"$to"$'\n'* ]]; then status='?'; _history_unknown=1
  elif printf '%s\n' "$UNREAD_IDS" | grep -Fxq "$id"; then status='●'; else status='○'; fi
  # A body's line breaks arrive as \x1e (one row per message); show them as
  # line breaks, indented under the header (#1780).
  echo "  $status [$ts] $from → $to: ${body//$'\x1e'/$'\n'      }"
  _history_rows=1
done <<< "$ROWS"
# One legend line, so nobody reads the circles the wrong way round (on stderr, like the notes
# below, so the listing itself stays one row per message).
[ -z "${_history_rows:-}" ] || echo "agmsg: ● = not yet read by its recipient, ○ = read" >&2
if [ -n "$_history_refresh_failed" ]; then
  echo "agmsg: the read marks could not be refreshed from the server ($_history_refresh_failed); ? = not known whether it was read" >&2
elif [ "${_history_unknown:-0}" = 1 ]; then
  echo "agmsg: ? = the read state could not be looked up, so it is not known whether it was read" >&2
fi
# A fetch that failed was reported above; the listing is still complete for what
# is local, so say so with the exit status rather than hiding it.
exit "$FETCH_RC"
