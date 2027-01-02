#!/usr/bin/env bash
set -euo pipefail

# Usage: inbox.sh <team> <agent_id> [--quiet | --wait [SECONDS]] [--notice-nonce <nonce>]
# Shows unread messages and marks them as read.
# --quiet: only output if there are unread messages (for hooks)
# --wait [SECONDS]: when nothing is unread, ask agmsgd to wait up to SECONDS for a message
#   (bare --wait: delivery.agent.wait_seconds, default 600), then show it as usual. Without a
#   running agmsgd that knows the request, this is the plain check.
# --notice-nonce: acknowledge the Codex notice that prompted this check.

TEAM="${1:?Usage: inbox.sh <team> <agent_id> [--quiet | --wait [SECONDS]] [--notice-nonce <nonce>]}"
AGENT="${2:?Missing agent_id}"
QUIET=false
WAIT_SECONDS=""
WAIT_SESSION=""
NOTICE_NONCE=""
shift 2
while [ $# -gt 0 ]; do
  case "$1" in
    --quiet) QUIET=true ;;
    --wait)
      if [ -n "${2:-}" ] && [ "${2#-}" = "$2" ]; then WAIT_SECONDS="$2"; shift; else WAIT_SECONDS="default"; fi ;;
    --wait=*) WAIT_SECONDS="${1#--wait=}" ;;
    --session) WAIT_SESSION="${2:-}"; [ $# -gt 1 ] && shift ;;
    --notice-nonce)
      if [[ ! "${2:-}" =~ ^[A-Za-z0-9-]{1,80}$ ]]; then
        echo "agmsg: --notice-nonce requires a notice nonce" >&2
        exit 1
      fi
      NOTICE_NONCE="$2"
      shift
      ;;
    *) ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# On a Duet container, start agmsgd when it is turned on and not running (lib/duet-life.sh).
# shellcheck source=lib/duet-life.sh
. "$SCRIPT_DIR/lib/duet-life.sh" && agmsg_duet_life_support "${SCRIPT_DIR%/scripts}"
source "$SCRIPT_DIR/lib/validate.sh"
# Refuse unknown teams before storage resolution or self-naming side effects.
agmsg_validate_team_name "$TEAM" || exit 1
if [ ! -f "$SCRIPT_DIR/../teams/$TEAM/config.json" ]; then
  echo "agmsg: team not found: $TEAM" >&2
  exit 1
fi
source "$SCRIPT_DIR/lib/storage.sh"
# storage-full-notice.sh is sourced lazily inside _agmsg_say_storage_full,
# only once a refusal record's own path tests present with a bare [ -f ].
agmsg_storage_load

# Acknowledgement is best-effort: the inbox still works with an old daemon,
# without Node, or from a shell that cannot connect to the control socket.
acknowledge_notice() {
  [ -n "$NOTICE_NONCE" ] || return 0
  local install_root="${SCRIPT_DIR%/scripts}" node_path
  [ -f "$install_root/run/install.db" ] || return 0
  node_path="$(agmsg_sqlite -readonly -cmd '.timeout 100' "$install_root/run/install.db" 'SELECT node_path FROM meta;' 2>/dev/null)" || return 0
  node_path="${node_path%$'\r'}"
  [ -x "$node_path" ] || return 0
  "$node_path" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/heartbeat.mjs" \
    "$install_root" --codex-notice-ack "$TEAM" "$AGENT" "$NOTICE_NONCE" >/dev/null 2>&1 || :
}

# A seat that reads its inbox names its own pane if it is not named
# (self-name.sh); see send.sh. Best-effort, never fails the read.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/self-name.sh"
agmsg_self_name_on_action "$TEAM" "$AGENT"
# Fix its own CLI session name once, early (self-rename.sh, #1081). Best-effort.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/self-rename.sh"
agmsg_self_rename_on_action "$TEAM" "$AGENT"

# A team that syncs on demand reads what the server holds first, for at most a
# few seconds. A hook's --quiet check reads only what this machine has. When the
# server cannot be reached the cached unread is shown, with one line saying so.
_agmsg_fetch_note=""
_agmsg_on_demand=false
if [ "$QUIET" != true ] && [ -r "$SCRIPT_DIR/lib/fetch-team.sh" ]; then
  # shellcheck source=scripts/lib/fetch-team.sh
  . "$SCRIPT_DIR/lib/fetch-team.sh"
  if agmsg_team_syncs_on_demand "$TEAM"; then
    _agmsg_on_demand=true
    if [ "${AGMSG_INBOX_SKIP_FETCH:-}" = 1 ]; then
      # Internal (set by entry.sh, which has just run its own round trip): no second read of the
      # server, so one entry is one round trip. A reason in AGMSG_INBOX_SKIP_FETCH_NOTE says that
      # round did not finish; the read mark below then does not try the same round again.
      if [ -n "${AGMSG_INBOX_SKIP_FETCH_NOTE:-}" ]; then
        _agmsg_fetch_note="${AGMSG_INBOX_SKIP_FETCH_NOTE}"
        AGMSG_FETCH_REASON="${AGMSG_INBOX_SKIP_FETCH_NOTE}"
      fi
    else
    _agmsg_fetch_started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    _agmsg_fetch_rc=0
    agmsg_fetch_round "$TEAM" "$(agmsg_fetch_bound AGMSG_INBOX_FETCH_SECONDS 5)" || _agmsg_fetch_rc=$?
    # 3: the round trip finished and received; only an unsent message is left, which
    # is the sender's concern and not a reason to say the server was unreachable.
    if [ "$_agmsg_fetch_rc" -ne 0 ] && [ "$_agmsg_fetch_rc" -ne 3 ]; then
      if [ "$_agmsg_fetch_rc" -eq 4 ]; then
        _agmsg_fetch_note="Still reading older messages of team \"$TEAM\": about ${AGMSG_FETCH_BEHIND:-many} to go. Run this command again to read on. (showing what this machine had at $_agmsg_fetch_started)"
      elif [ "$_agmsg_fetch_rc" -eq 18 ]; then
        _agmsg_fetch_note="${AGMSG_FETCH_REASON:-a newer team key is needed}; showing messages already on this computer"
      else
        _agmsg_fetch_note="could not reach the server (${AGMSG_FETCH_REASON:-}); showing what this machine had at $_agmsg_fetch_started"
      fi
    fi
    fi
  fi
fi

# A check that did not finish must not read as "nothing new": when the server could
# not be asked, say so (what this machine had at that time was empty), and keep
# "No new messages." for a check that did run.
# --wait: ask agmsgd to wait for a message. On a message the script re-runs itself as the plain
# read (exec): that rerun carries neither --wait nor --session on purpose, so it never waits again,
# and it does its own fetch round for a team that syncs on demand. Returns 0 when one arrived (the caller then reads the
# inbox the ordinary way, which shows and marks it); otherwise prints what the wait ended with
# (or nothing, for "busy") and returns 2: the caller exits without its own "nothing new". No
# agmsgd, an old one, or no node: returns 1 quietly and the caller's plain "nothing new" stands.
_agmsg_wait_for_message() {
  [ -n "$WAIT_SECONDS" ] && [ "$QUIET" != true ] || return 1
  # A team that syncs on demand is waited on like any other: agmsgd holds the team's sync engine for
  # the wait and answers nothing only after a round that began after the question. An agmsgd that
  # cannot do that says so at its hello (server_synced below) and this is the ordinary check.
  local secs="$WAIT_SECONDS" node_path result kind reason
  if [ "$secs" = default ]; then secs="$("$SCRIPT_DIR/config.sh" get delivery.agent.wait_seconds 600 2>/dev/null || echo 600)"; fi
  case "$secs" in ''|*[!0-9]*) echo "agmsg: --wait takes a whole number of seconds" >&2; return 1 ;; esac
  if [ "$secs" -lt 1 ] || [ "$secs" -gt 3600 ]; then echo "agmsg: --wait takes 1 to 3600 seconds" >&2; return 1; fi
  node_path="$(command -v node 2>/dev/null || true)"
  [ -n "$node_path" ] || return 1
  # Ensure agmsgd is up only on an always-on host -- it owns starting it there.
  # Off a host this stays today's behaviour: try the client; a down agmsgd is
  # the ordinary "failed"/absent case the switch below already handles.
  if _agmsg_always_on_host 2>/dev/null; then
    # shellcheck disable=SC1091
    { . "$SCRIPT_DIR/lib/terminal-registry.sh" && . "$SCRIPT_DIR/lib/sqlite-output.sh" && . "$SCRIPT_DIR/lib/agent-ready.sh"; } 2>/dev/null || true
    _agmsg_ready_rc=0; agmsg_agent_role_ready "${SCRIPT_DIR%/scripts}" || _agmsg_ready_rc=$?
    # 2: agmsgd is off on purpose (daemon_intent desired != on); nothing was
    # attempted, so the direct path is taken silently, not with a line that
    # would say a start was tried when none was.
    case "$_agmsg_ready_rc" in
      0) : ;;
      2) return 1 ;;
      *) echo "agmsg: agmsgd did not come up in time; reading directly"; return 1 ;;
    esac
  fi
  result="$("$node_path" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/agent-wait-client.mjs" "${SCRIPT_DIR%/scripts}" "$TEAM" "$AGENT" "$secs" ${WAIT_SESSION:+"$WAIT_SESSION"} 2>/dev/null)" || return 1
  kind="$(printf '%s' "$result" | sed -n 's/^{"type":"\([a-z_]*\)".*/\1/p')"
  case "$kind" in
    messages)
      # Messages already on this machine, answered before any round covered the server (or with the
      # server out of reach): say so, with the time the server was last checked when the answer has it.
      case "$result" in
        *'"stale":true'*)
          reason="$(printf '%s' "$result" | sed -n 's/.*"checked_at":"[0-9-]*T\([0-9:]*\).*/\1/p')"
          if [ -n "$reason" ]; then reason="since $reason UTC"; else reason="yet"; fi
          echo "agmsg: not checked with the server ${reason}; these are the messages already on this machine." ;;
      esac
      return 0 ;;
    server_synced)
      # The agmsgd answering is still the version from before an update; this install's own command
      # path is what the person types, so a second install on the machine is not mixed up with it.
      _agmsg_cmd="$(printf '%q' "$SCRIPT_DIR/agmsg")"
      echo "agmsg: agmsgd is still the version from before the update. Restart it: $_agmsg_cmd daemon stop && $_agmsg_cmd daemon start"
      return 1 ;;
    nothing)
      # A nothing that a later round could not confirm: say how old the server check is.
      case "$result" in
        *'"stale":true'*)
          reason="$(printf '%s' "$result" | sed -n 's/.*"checked_at":"[0-9-]*T\([0-9:]*\).*/\1/p')"
          if [ -n "$reason" ]; then reason="since $reason UTC"; else reason="yet"; fi
          echo "agmsg: not checked with the server ${reason}." ;;
      esac
      return 1 ;;
    busy) return 2 ;;
    failed)
      # The wait was sent and did not finish (error answer, socket error, no answer in time):
      # never "nothing new".
      reason="$(printf '%s' "$result" | sed -n 's/.*"reason":"\([^"]*\)".*/\1/p')"
      echo "agmsg: the wait did not finish: ${reason:-no answer}"
      return 2 ;;
    ended)
      # Rule 4: a wait replaced by the person's newer conversation ends silently. Only a connection
      # that dropped with no answer at all gets its own line.
      case "$result" in *'"reason":"superseded"'*) return 2 ;; esac
      echo "agmsg: the wait ended without an answer (agmsgd went away or the connection dropped)"
      return 2 ;;
    could_not_check)
      reason="$(printf '%s' "$result" | sed -n 's/.*"reason":"\([^"]*\)".*/\1/p')"
      # Storage agmsgd does not serve (jsonl): the plain check above already ran, so this is
      # the plain "nothing new", not a failed check.
      case "$reason" in *"not yet supported"*) return 1 ;; esac
      echo "agmsg: I could not check for new messages: ${reason:-the wait did not finish}"
      return 2 ;;
    *) return 1 ;;
  esac
}

_agmsg_say_none() {
  if [ -n "$_agmsg_fetch_note" ]; then
    case "$_agmsg_fetch_note" in
      "Still reading older messages of team"*)
        # The server was reached; the messages are being read page by page (not an unreachable server).
        echo "agmsg: $_agmsg_fetch_note" ;;
      *) echo "agmsg: I could not check for new messages: $_agmsg_fetch_note (nothing was waiting on this machine)" ;;
    esac
  else
    echo "No new messages."
  fi
  _agmsg_say_storage_full
  _agmsg_say_reach
}

# One line about THIS team's own last refused push (the engine's record, or
# the fetch round just above's own refusal if it carried one) -- said once
# per inbox call, whether or not there were any new messages to show, and
# skipped the same way the existing fetch note is: --quiet (a hook's own
# silent mode) and the AGMSG_INBOX_STATUS_FILE relay (entry.sh says it in its
# own sentence instead, so it is not said twice).
_agmsg_say_storage_full() {
  [ "$QUIET" != true ] || return 0
  [ -z "${AGMSG_INBOX_STATUS_FILE:-}" ] || return 0
  local root="${AGMSG_SYNC_CONNECTION_DIR:-${SCRIPT_DIR%/scripts}}" record json detail
  record="$root/run/remote-sync.$TEAM.refusal.json"
  [ -f "$record" ] || return 0
  . "$SCRIPT_DIR/lib/storage-full-notice.sh"
  json="$(storage_full_record "$TEAM" "$root")" || return 0
  detail="$(storage_full_detail_from "$json")"
  if [ -n "$detail" ]; then
    echo "agmsg: $detail"
  elif declare -F agmsg_team_syncs_on_demand >/dev/null 2>&1 && agmsg_team_syncs_on_demand "$TEAM"; then
    if storage_full_is_cloud_from "$json"; then
      echo "agmsg: Your agmsg cloud storage is full. Messages you send are saved on this computer, not sent yet. They go out with your next send or inbox check once space is free."
    else
      echo "agmsg: The storage of this account is full. Messages you send are saved on this computer, not sent yet. They go out with your next send or inbox check."
    fi
  elif storage_full_is_cloud_from "$json"; then
    echo "agmsg: Your agmsg cloud storage is full. Messages you send are saved on this computer, not sent yet. They go out when space frees up, or right away after an upgrade."
  else
    echo "agmsg: The storage of this account is full. Messages you send are saved on this computer, not sent yet. They go out by themselves when space frees up."
  fi
}

# One line when this computer has not reached the server for a while
# (lib/sync-reach.sh, shared with the per-turn hook). Said with the storage-full
# line, under the same two skips: --quiet, and the entry.sh status relay.
_agmsg_say_reach() {
  [ "$QUIET" != true ] || return 0
  [ -z "${AGMSG_INBOX_STATUS_FILE:-}" ] || return 0
  [ -r "$SCRIPT_DIR/lib/sync-reach.sh" ] || return 0
  local line
  . "$SCRIPT_DIR/lib/sync-reach.sh"
  line="$(agmsg_sync_reach_line "$TEAM" 2>/dev/null)" || return 0
  [ -z "$line" ] || echo "agmsg: $line"
  return 0
}

# Rule 4 on an always-on host: a plain inbox asks agmsgd's `check` BEFORE it reads the store. A wait
# open for this member answers busy (a scheduled run prints nothing and marks nothing); a check that
# carries --session ends that older wait. On a PC (no recorded host terminal) this is one file test:
# nothing is started and the read below is as it always was. On a host it is one node client and one
# read of the recorded terminal. Also before a --wait run, so it cannot read or mark past an open
# wait either. Not asked: --quiet (a hook), and the exec rerun after a wait.
_agmsg_always_on_host() {
  [ -f "$SCRIPT_DIR/../run/install-terminal" ] || return 1
  local t
  SKILL_DIR="${SKILL_DIR:-${SCRIPT_DIR%/scripts}}"
  # shellcheck disable=SC1091
  { . "$SCRIPT_DIR/lib/type-registry.sh" && . "$SCRIPT_DIR/lib/terminal-registry.sh" && . "$SCRIPT_DIR/lib/delivery-terminal.sh"; } 2>/dev/null || return 1
  t="$(agmsg_install_terminal_read 2>/dev/null)" || return 1
  [ "$(agmsg_terminal_get "$t" host 2>/dev/null)" = 1 ]
}
if [ "$QUIET" != true ] && [ "${AGMSG_INBOX_AFTER_WAIT:-}" != 1 ] && _agmsg_always_on_host; then
  _agmsg_node="$(command -v node 2>/dev/null || true)"
  # shellcheck disable=SC1091
  { . "$SCRIPT_DIR/lib/terminal-registry.sh" && . "$SCRIPT_DIR/lib/sqlite-output.sh" && . "$SCRIPT_DIR/lib/agent-ready.sh"; } 2>/dev/null || true
  _agmsg_ready_rc=1
  if [ -n "$_agmsg_node" ]; then
    agmsg_agent_role_ready "${SCRIPT_DIR%/scripts}" && _agmsg_ready_rc=0 || _agmsg_ready_rc=$?
  fi
  if [ "$_agmsg_ready_rc" = 0 ]; then
    _agmsg_ck="$("$_agmsg_node" --disable-warning=ExperimentalWarning "$SCRIPT_DIR/daemon/agent-wait-client.mjs" --check "${SCRIPT_DIR%/scripts}" "$TEAM" "$AGENT" ${WAIT_SESSION:+"$WAIT_SESSION"} 2>/dev/null || true)"
    case "$_agmsg_ck" in
      '{"type":"busy"}'*) exit 0 ;;
      # Asked and not answered (delivery is never blocked by a broken agmsgd): one line, then
      # the store is read directly as before. Only busy stops the read.
      '{"type":"failed"'*) echo "agmsg: agmsgd did not answer the check; reading directly" ;;
    esac
  elif [ -n "$_agmsg_node" ] && [ "$_agmsg_ready_rc" != 2 ]; then
    # 2: agmsgd is off on purpose; the direct path is silent, not a line
    # claiming a start was tried when none was.
    echo "agmsg: agmsgd did not come up in time; reading directly"
  fi
fi

# An inbox check must not create the store, so a team that has never been
# written to has no file yet. Since the stores split per team that is the
# ORDINARY state of a freshly joined team, not a broken install — before the
# split one store was created for everyone at install time, so its absence
# really did mean something was wrong. Report it as what it is: no messages.
# Driver-level, so it covers jsonl's events.jsonl as well as sqlite's file.
if ! storage_store_exists "$TEAM"; then
  acknowledge_notice
  if [ "$QUIET" = true ]; then exit 0; fi
  _agmsg_wait_rc=0; _agmsg_wait_for_message || _agmsg_wait_rc=$?
  if [ "$_agmsg_wait_rc" = 0 ]; then AGMSG_INBOX_AFTER_WAIT=1 exec "$0" "$TEAM" "$AGENT"; fi
  if [ "$_agmsg_wait_rc" = 2 ]; then exit 0; fi
  _agmsg_say_none
  exit 0
fi

# Unread comes from the storage facade (§2.1 storage_list_unread = the event log
# UNION the legacy messages table), as one JSONL record per line in delivery
# order. Parse it with sqlite's JSON funcs in a single pass — the repo idiom, no
# jq dependency (cf. lib/hooks-json.sh).
UNREAD_JSONL=$(storage_list_unread "$TEAM" "$AGENT")

if [ -z "$UNREAD_JSONL" ]; then
  acknowledge_notice
  if [ "$QUIET" = true ]; then exit 0; fi
  _agmsg_wait_rc=0; _agmsg_wait_for_message || _agmsg_wait_rc=$?
  if [ "$_agmsg_wait_rc" = 0 ]; then AGMSG_INBOX_AFTER_WAIT=1 exec "$0" "$TEAM" "$AGENT"; fi
  if [ "$_agmsg_wait_rc" = 2 ]; then exit 0; fi
  _agmsg_say_none
  exit 0
fi

# JSONL -> JSON array -> "from \x1f body \x1f at \x1f id" rows. The body's line
# breaks become \x1e so each message stays one row here; the display loop below
# turns them back into line breaks (#1780). Carriage returns are dropped.
# The quote is held in a variable, never written as \' in the pattern: bash 3.2
# (macOS /bin/bash) keeps the backslash of a \' REPLACEMENT, so the inline form
# doubles a quote into \'\' there while producing '' on bash 4+. Same shape as
# _sqlite_sync_lit_into in sqlite-sync.sh, which documents the same hazard.
_AGMSG_SQ="'"
_arr="[$(printf '%s' "$UNREAD_JSONL" | LC_ALL=C paste -sd, -)]"
# #777/#1045: an agent's unread backlog grows with every message sent to it, so
# interpolating it into ONE argv element eventually exceeds the OS's
# per-argument ceiling (Linux MAX_ARG_STRLEN=131,072 bytes; smaller still on
# Windows/macOS) and `agmsg_sqlite` fails with "Argument list too long" --
# every single call, since the backlog that triggered it never shrinks on its
# own, and a single long body can carry it past the ceiling on its own too.
# Build the statement into a temp file and pass it on stdin instead, mirroring
# drivers/storage/sqlite-sync.sh:1301 (`_sqlite_data_stdin`, #882) and
# history.sh (#899): printf is a bash builtin, so writing a large value to a
# temp file never execs and can hit neither that ceiling nor argv's at all.
_agmsg_rows_sql=$(mktemp "${TMPDIR:-/tmp}/agmsg-inbox-rows.XXXXXX") || exit 13
trap 'rm -f "$_agmsg_rows_sql"' EXIT HUP INT TERM
{
  printf "%s\n" "SELECT json_extract(value,'\$.from') || char(31) ||"
  printf "%s\n" "       replace(replace(${_AGMSG_SQL_BODY_DISPLAY}, char(13), ''), char(10), char(30)) || char(31) ||"
  printf "%s\n" "       json_extract(value,'\$.at') || char(31) ||"
  printf "%s\n" "       json_extract(value,'\$.id')"
  printf "FROM json_each('"
  printf '%s' "${_arr//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
  printf "');\n"
} > "$_agmsg_rows_sql"
ROWS=$(agmsg_sqlite ':memory:' < "$_agmsg_rows_sql")
rm -f "$_agmsg_rows_sql"
trap - EXIT HUP INT TERM

# AGMSG_INBOX_STATUS_FILE (internal, set by entry.sh): the entry says the note and the read-mark state
# in its own sentence, from the status written below; the lines are not printed twice.
[ -z "$_agmsg_fetch_note" ] || [ -n "${AGMSG_INBOX_STATUS_FILE:-}" ] || echo "agmsg: $_agmsg_fetch_note"
_agmsg_say_storage_full
_agmsg_say_reach
COUNT=$(printf '%s\n' "$ROWS" | wc -l | tr -d ' ')
echo "$COUNT new message(s):"
echo ""
IDS=()
while IFS=$'\x1f' read -r from body ts id; do
  [ -n "$id" ] || continue
  # A body's line breaks arrive as \x1e (one row per message); show them as
  # line breaks, indented under the header (#1780).
  echo "  [$ts] $from: ${body//$'\x1e'/$'\n'      }"
  IDS+=("$id")
done <<< "$ROWS"
echo ""

# Test seam: a two-file barrier that lets the race regression test land a
# message deterministically between display and mark. No-op unless set.
if [ -n "${AGMSG_TEST_MARK_BARRIER:-}" ]; then
  : > "$AGMSG_TEST_MARK_BARRIER.reached"
  _agmsg_barrier_waited=0
  while [ ! -e "$AGMSG_TEST_MARK_BARRIER.release" ]; do
    sleep 0.05
    _agmsg_barrier_waited=$((_agmsg_barrier_waited + 1))
    [ "$_agmsg_barrier_waited" -ge 200 ] && break # 10s safety cap
  done
fi

# Mark read via the storage facade (§2.1 storage_mark_read_batch): recipient-
# scoped and idempotent. For a legacy id it records a message_read event
# without mutating the legacy row (§2.4). Only the ids collected from the
# rows actually displayed above — never a blanket match — so a message that
# arrives after the SELECT above can never be marked read unseen. Non-fatal —
# may fail in sandboxed environments or lose to a concurrent writer — but a
# failure is reported on stderr, because the messages above were displayed
# and their read state is now unknown (#1011). "Some or all", not "they":
# only the sqlite driver marks in one transaction; the jsonl driver can have
# recorded part of the batch before the failing step. The exit status stays
# 0: the inbox did deliver.
_agmsg_mark_status=none
if [ "${#IDS[@]}" -gt 0 ]; then
  _agmsg_mark_status=local
  if ! storage_mark_read_batch "$TEAM" "$AGENT" "${IDS[@]}" >/dev/null 2>&1; then
    _agmsg_mark_status=failed
    echo "agmsg: failed to record read state for ${#IDS[@]} displayed message(s); some or all may be shown again (#1011)" >&2
  elif [ "$_agmsg_on_demand" = true ]; then
    # A team that syncs on demand has no engine to carry the read mark to the server
    # later, so the read marks alone (agmsg_read_flush: one request set, no pull or push) are sent before this command returns. A
    # round that did not finish leaves the mark here only, and the sender still
    # sees the message as unread: say so instead of implying it was confirmed.
    # The first round of this call already failed: another bounded wait would only
    # repeat it, so the reason is that round's.
    _agmsg_mark_rc=0
    if [ -n "$_agmsg_fetch_note" ] || [ "${AGMSG_FETCH_MARKS_OWED:-0}" = 1 ]; then
      _agmsg_mark_rc=1 # AGMSG_FETCH_REASON still holds that round's reason (a round that put the marks off says why)
    else
      agmsg_read_flush "$TEAM" "$(agmsg_fetch_bound AGMSG_INBOX_FETCH_SECONDS 5)" || _agmsg_mark_rc=$?
    fi
    if [ "$_agmsg_mark_rc" -ne 0 ]; then
      _agmsg_mark_status=not_confirmed
      [ -n "${AGMSG_INBOX_STATUS_FILE:-}" ] || echo "agmsg: read here, not confirmed to the sender yet (${AGMSG_FETCH_REASON:-the round trip did not finish}); it is sent at the next check"
    else
      _agmsg_mark_status=confirmed
    fi
  fi
fi
# One word for entry.sh: none (nothing displayed), local (marked here; no server round), failed,
# not_confirmed, confirmed. A caller reads this, never the text above.
if [ -n "${AGMSG_INBOX_STATUS_FILE:-}" ] && [ -f "$AGMSG_INBOX_STATUS_FILE" ] && [ ! -L "$AGMSG_INBOX_STATUS_FILE" ]; then printf '%s\n' "$_agmsg_mark_status" > "$AGMSG_INBOX_STATUS_FILE" 2>/dev/null || true; fi

[ "$_agmsg_mark_status" = failed ] || acknowledge_notice
