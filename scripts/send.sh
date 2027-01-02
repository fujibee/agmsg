#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   send.sh <team> <from> <to> <message> [--force]              # body as ONE quoted arg
#   send.sh <team> <from> <to> --body-file <path> [--force]     # body read from a file
#   send.sh <team> <from> <to> --body - [--force]               # body read from stdin
#   ... [--json]      last argument (or before a last --force): stdout is ONE JSON line
#                     (a body file literally named --json or --force is given as ./--json)
#                     {"schema_version":1,"id":..,"team":..,"to":..,"on_server":true|false|null};
#                     everything meant for people goes to stderr. Without --json every byte is as before.
#
# --body-file matches poke.sh, for the same reason (#507) AND to close #1101: a caller
# who learned --body-file from poke used to have send take the literal string
# "--body-file" as the message and exit zero (the flag has different meanings on the two
# adjacent commands). A positional <message> also passes through the CALLER's shell first,
# where a backtick or $( ) executes and its span silently vanishes; send bodies are longer
# and likelier to contain them. So a message that is a bare unconsumed flag (starts with
# --, and is not --body-file/--body) is now REFUSED rather than sent, and a mistyped flag
# never lands as content. Trailing newlines are stripped from a file/stdin body, as in
# poke (command-substitution semantics).

die() { echo "send.sh: $*" >&2; exit 1; }

TEAM="${1:?Usage: send.sh <team> <from> <to> <message|--body-file PATH|--body -> [--force]}"
FROM="${2:?Missing from agent}"
TO="${3:?Missing to agent}"
shift 3

# --force is historically the trailing flag AFTER the body; recognize it only as the
# last argument, so a --body-file body whose text happens to be "--force" is unaffected.
FORCE=0 JSON=0
# --json: the last argument, or the one before a last --force (either order is read). A core that
# does not know it refuses the extra argument below before anything is written.
if [ "$#" -gt 0 ] && [ "${!#}" = "--json" ]; then
  JSON=1
  set -- "${@:1:$#-1}"
fi
if [ "$#" -gt 0 ] && [ "${!#}" = "--force" ]; then
  FORCE=1
  set -- "${@:1:$#-1}"
fi
if [ "$JSON" -eq 0 ] && [ "$#" -gt 0 ] && [ "${!#}" = "--json" ]; then
  JSON=1
  set -- "${@:1:$#-1}"
fi
# Where lines meant for people go: stdout as ever, stderr under --json (stdout is then the one JSON line).
_O=1
[ "$JSON" -eq 0 ] || _O=2

# Read a body from stdin as bytes. A shell variable cannot hold a NUL, so a body
# that has one is kept in a file (BODY_NUL_FILE) and the store reads it from
# there; BODY is then empty. A body without a NUL is read exactly as before
# ($(cat): trailing newlines dropped) with no process started. The NUL case does
# no per-NUL work: the text up to the first NUL is already in hand, the rest is
# copied by one cat, so the cost is linear in the size however many NULs it has.
BODY_NUL_FILE=""
_agmsg_read_body() {
  local _seg _rc=0
  IFS= read -r -d '' _seg || _rc=$?
  if [ "$_rc" -ne 0 ]; then
    BODY="${_seg%"${_seg##*[!$'\n']}"}"
    return 0
  fi
  BODY_NUL_FILE="$(mktemp "${TMPDIR:-/tmp}/agmsg-body.XXXXXX")" || die "cannot create a temporary file for a body with a NUL byte"
  trap 'rm -f "$BODY_NUL_FILE"' EXIT
  { printf '%s\0' "$_seg"; cat; } > "$BODY_NUL_FILE"
  BODY=""
}

case "${1:-}" in
  --body-file)
    [ "$#" -eq 2 ] || die "--body-file takes exactly one path"
    [ -r "${2:-}" ] || die "cannot read body file: ${2:-<missing>}"
    _agmsg_read_body < "$2"
    ;;
  --body)
    { [ "$#" -eq 2 ] && [ "${2:-}" = "-" ]; } \
      || die "--body accepts only '-' (read stdin); for a file use --body-file <path>"
    _agmsg_read_body
    ;;
  '')
    die "Missing message body"
    ;;
  --*)
    die "unrecognized option '${1}' — a message that starts with '-' must go through --body-file <path> or --body - (a bare flag is refused so a mistyped one is never sent as the message, #1101)"
    ;;
  *)
    [ "$#" -eq 1 ] || die "got extra arguments — quote the message as ONE argument, or use --body-file <path>"
    BODY="$1"
    ;;
esac
[ -n "$BODY" ] || [ -n "$BODY_NUL_FILE" ] || die "the message body is empty — nothing to send"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# On a Duet container, start agmsgd when it is turned on and not running (lib/duet-life.sh).
# shellcheck source=lib/duet-life.sh
. "$SCRIPT_DIR/lib/duet-life.sh" && agmsg_duet_life_support "${SCRIPT_DIR%/scripts}" >&"$_O"
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/team-alias.sh"
agmsg_team_resolve_alias_to_dir "$TEAM"; TEAM="$_AGMSG_TEAM_ALIAS_RESULT"
# Text only, never --json -- not even on --json's own stderr, which is
# still the people-facing channel under --json (see _O below) but this
# command's --json contract is "every byte as before" there too: the one
# place a human reads "Sent to ... in team X" gets the shown name alongside
# the real one only outside --json.
_agmsg_team_said="$TEAM"
if [ "$JSON" -eq 0 ]; then
  agmsg_team_display_name "$TEAM"; _agmsg_team_shown="$_AGMSG_TEAM_ALIAS_RESULT"
  if [ "$_agmsg_team_shown" != "$TEAM" ]; then
    _agmsg_team_said="$TEAM (called $_agmsg_team_shown)"
  fi
fi
# storage-full-notice.sh is sourced lazily, only once a refusal record's own
# path tests present with a bare [ -f ] -- see the call sites below.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/type-registry.sh"

# #414: TEAM becomes a path segment (teams/$TEAM/config.json) below whether or
# not --force is given, so validate it unconditionally, before any config-path
# resolution or DB init. --force bypasses roster *membership* only — it must
# never bypass team-name path safety.
agmsg_validate_team_name "$TEAM" || exit 1

# A seat that sends names its own pane if it is not named (self-name.sh): the
# 1.3.0 rule that every live seat's terminal id/name is right in any state,
# tied to the action rather than to a CLI's boot path. Best-effort, never fails
# the send; the common case is one file read.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/self-name.sh"
agmsg_self_name_on_action "$TEAM" "$FROM" >&"$_O"
# And, once and early, fix its own CLI session name by typing /rename into its own
# pane (self-rename.sh, #1081). Best-effort, never fails the send; opt out with
# AGMSG_SELF_RENAME=off (or the whole family with AGMSG_SELF_NAME=off).
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/self-rename.sh"
agmsg_self_rename_on_action "$TEAM" "$FROM" >&"$_O"

agmsg_storage_load
DB="$(agmsg_db_path "$TEAM")"

# Keep the full-schema bootstrap (registry + storage tables) for a first-ever
# command; the message write itself goes through the storage facade below.
[ -f "$DB" ] || bash "$SCRIPT_DIR/internal/init-db.sh" >/dev/null

# Unconditional (moved ahead of the --force gate below): the generic
# per-type message plug after storage_send needs this path regardless of
# --force.
TEAM_CONFIG="$SCRIPT_DIR/../teams/$TEAM/config.json"

# #355: reject a from/to that isn't registered in <team> — an unnoticed typo
# (e.g. a stray send to "dummy") used to insert successfully with exit 0,
# landing an undeliverable message and polluting history. Validation lives
# here (the front door), not in storage.sh, so other entry points (api.sh)
# can keep their own policy. --force bypasses this for intentional
# pre-registration sends (e.g. notifying a role before its own join.sh runs).
if [ "$FORCE" -ne 1 ]; then
  _agmsg_roster_check() {
    local role="$1" name="$2"
    if [ ! -f "$TEAM_CONFIG" ]; then
      echo "Error: team '$TEAM' has no registered agents — cannot send as $role '$name' (use --force to bypass)." >&2
      return 1
    fi
    local cfg_sql name_sql found roster q="'"
    cfg_sql=$(agmsg_sql_readfile_path "$TEAM_CONFIG")
    name_sql=${name//$q/$q$q}
    found=$(agmsg_sqlite_mem "
      WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
      cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
      SELECT value
      FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
      WHERE key = '$name_sql';
    ")
    if [ -z "$found" ]; then
      roster=$(agmsg_sqlite_mem "
        WITH raw(json) AS (SELECT CAST(readfile('$cfg_sql') AS TEXT)),
        cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw)
        SELECT group_concat(key, ', ')
        FROM cfg, json_each(json_extract(cfg.json, '\$.agents'));
      ")
      echo "Error: $role agent '$name' is not registered in team '$TEAM' (registered: ${roster:-none}). Use --force to bypass." >&2
      return 1
    fi
    return 0
  }

  _agmsg_roster_check "from" "$FROM" || exit 1
  _agmsg_roster_check "to" "$TO" || exit 1
fi

# Write through the storage axis (§2.1 storage_send) — the active driver now owns
# the message log (an append-only message_sent event), not a direct INSERT.
# storage_send re-inits its schema idempotently before writing, which subsumes the
# #114 concurrent first-write race the old path retried around (a process seeing
# the DB file before the table exists just creates it).
MSG_ID="$(storage_send "$TEAM" "$FROM" "$TO" "$BODY" ${BODY_NUL_FILE:+"$BODY_NUL_FILE"})" || _agmsg_send_rc=$?
if [ -n "${_agmsg_send_rc:-}" ]; then
  [ -z "$BODY_NUL_FILE" ] || rm -f "$BODY_NUL_FILE"
  # Whatever the driver printed above says why; this line makes sure a failed
  # send is never silent, and says plainly that nothing was stored.
  echo "send.sh: the message to $TO in team $TEAM was not stored; nothing was sent (exit $_agmsg_send_rc)" >&2
  exit "$_agmsg_send_rc"
fi

# A team that syncs on demand has no engine to carry the message, so one bounded
# round trip runs here. "On the server" is said only when the server acknowledged
# it; anything else is said as queued, with the reason, and the message stays
# stored and goes out with the next round trip.
if [ -r "$SCRIPT_DIR/lib/fetch-team.sh" ]; then
  # shellcheck source=scripts/lib/fetch-team.sh
  . "$SCRIPT_DIR/lib/fetch-team.sh"
fi
if declare -F agmsg_team_syncs_on_demand >/dev/null 2>&1 && agmsg_team_syncs_on_demand "$TEAM"; then
  _agmsg_round_ok=0 _agmsg_total="$(agmsg_fetch_bound AGMSG_SEND_FETCH_SECONDS 10)" _agmsg_t0="$SECONDS" _agmsg_by_agmsgd=0
  # An always-on host asks agmsgd to bring this one id up (agent role, `deliver`). Its answer is
  # the server's own acknowledgement of the id; an older agmsgd, or none running, or no answer
  # in time sends the same id through today's round trip below, inside the same total time.
  case "$FROM$MSG_ID" in *[!A-Za-z0-9._-]*) _agmsg_plain=0 ;; *) _agmsg_plain=1 ;; esac
  if [ "$_agmsg_plain" = 1 ] && agmsg_unattended_host && [ -r "$SCRIPT_DIR/internal/agent-request.mjs" ] && command -v node >/dev/null 2>&1; then
    _agmsg_ans="$(node "$SCRIPT_DIR/internal/agent-request.mjs" "$SCRIPT_DIR/.." "$((_agmsg_total * 1000))" \
      "{\"type\":\"deliver\",\"team\":\"$TEAM\",\"member\":\"$FROM\",\"id\":\"$MSG_ID\",\"timeout_ms\":$(( (_agmsg_total > 3 ? _agmsg_total - 2 : 1) * 1000 ))}" 2>/dev/null </dev/null)" && _agmsg_ans_rc=0 || _agmsg_ans_rc=$?
    if [ "$_agmsg_ans_rc" -eq 0 ] && [[ "$_agmsg_ans" == *"\"id\":\"$MSG_ID\""* ]]; then
      case "$_agmsg_ans" in
        '{"type":"delivered"'*) _agmsg_by_agmsgd=yes ;;
        '{"type":"queued"'*) _agmsg_by_agmsgd=no ;;
        '{"type":"unknown"'*) _agmsg_by_agmsgd=lookup ;;   # the store's own lookup below says the truth
      esac
      if [ "$_agmsg_by_agmsgd" = no ] || [ "$_agmsg_by_agmsgd" = lookup ]; then
        AGMSG_FETCH_REASON=""
        [[ "$_agmsg_ans" =~ \"reason\":\"([^\"]*)\" ]] && AGMSG_FETCH_REASON="${BASH_REMATCH[1]}"
        _agmsg_round_ok=1
      fi
    fi
  fi
  if [ "$_agmsg_by_agmsgd" = 0 ]; then
    # Same id, looked up before anything is said: agmsgd may have taken it before the answer was lost.
    _agmsg_left=$((_agmsg_total - (SECONDS - _agmsg_t0)))
    _agmsg_pre=none
    if [ "${_agmsg_ans_rc:-0}" -ne 0 ] && declare -F storage_sync_message_on_server >/dev/null 2>&1; then
      _agmsg_pre="$(storage_sync_message_on_server "$TEAM" "$MSG_ID" 2>/dev/null)" || _agmsg_pre=none
    fi
    if [ "$_agmsg_pre" = yes ]; then
      :   # agmsgd took it before its answer was lost: no second round trip
    elif [ "$_agmsg_left" -ge 1 ]; then
      agmsg_fetch_round "$TEAM" "$_agmsg_left" >&"$_O" || _agmsg_round_ok=$?
    else
      AGMSG_FETCH_REASON="agmsgd did not answer in time"; _agmsg_round_ok=1
    fi
  fi
  # "On the server" comes from this message's own acknowledgement (a pushed row with a
  # server sequence), not from the round trip's outcome: a round trip can fail after the
  # server took the message, and a background round trip's "nothing queued" can predate
  # this message.
  # A store without the lookup keeps the round-trip rule; a lookup that failed is said
  # as unknown, never turned into "on the server".
  _agmsg_acked=none _agmsg_local_only=0
  if [ "$_agmsg_by_agmsgd" = yes ]; then
    _agmsg_acked=yes
  elif [ "$_agmsg_by_agmsgd" = failed ]; then
    _agmsg_acked=failed
  elif declare -F storage_sync_message_on_server >/dev/null 2>&1; then
    _agmsg_acked="$(storage_sync_message_on_server "$TEAM" "$MSG_ID" 2>/dev/null)" || _agmsg_acked=failed
    case "$_agmsg_acked" in yes|no) ;; *) _agmsg_acked=failed ;; esac
  fi
  if [ "$_agmsg_acked" = yes ] || { [ "$_agmsg_acked" = none ] && [ "$_agmsg_round_ok" -eq 0 ]; }; then
    echo "Sent to $TO in team $_agmsg_team_said (on the server)" >&"$_O"
    _agmsg_json_on=true
  elif [ "$_agmsg_acked" = failed ]; then
    echo "Stored for $TO in team $TEAM: whether the server has it is unknown (this machine's record of it could not be read). Check history before sending it again." >&"$_O"
    _agmsg_json_on=null
    _agmsg_local_only=1
  else
    # The round just ran, bounded, and ended without carrying this message --
    # read the SAME refusal record the round itself would have just written,
    # rather than only the generic round-trip reason, so a host with no
    # engine still says WHY in the one case that has its own words for it.
    _agmsg_storage_full_root="${AGMSG_SYNC_CONNECTION_DIR:-${SCRIPT_DIR%/scripts}}"
    _agmsg_storage_full_record="$_agmsg_storage_full_root/run/remote-sync.$TEAM.refusal.json"
    _agmsg_storage_full_json=""
    if [ -f "$_agmsg_storage_full_record" ] \
      && . "$SCRIPT_DIR/lib/storage-full-notice.sh" \
      && _agmsg_storage_full_json="$(storage_full_record "$TEAM" "$_agmsg_storage_full_root")"; then
      _agmsg_storage_full_detail="$(storage_full_detail_from "$_agmsg_storage_full_json")"
      if [ -n "$_agmsg_storage_full_detail" ]; then
        echo "Stored for $TO in team $TEAM: $_agmsg_storage_full_detail" >&"$_O"
      elif storage_full_is_cloud_from "$_agmsg_storage_full_json"; then
        echo "Stored for $TO in team $TEAM: Your agmsg cloud storage is full. This message is saved on this computer, not sent yet. It goes out with your next send or inbox check once space is free." >&"$_O"
      else
        echo "Stored for $TO in team $TEAM: The storage of this account is full. This message is saved on this computer, not sent yet. It goes out with your next send or inbox check once space is free." >&"$_O"
      fi
      _agmsg_json_on=false
      _agmsg_local_only=1
    else
    [ "$_agmsg_round_ok" -ne 0 ] || AGMSG_FETCH_REASON="the round trip that ran did not carry this message"
    [ -n "$AGMSG_FETCH_REASON" ] || AGMSG_FETCH_REASON="the round trip sent nothing"
    # The existing engine may be reading a backlog before it can seal this send.
    # shellcheck source=scripts/lib/read-before-send.sh
    . "$SCRIPT_DIR/lib/read-before-send.sh"
    _agmsg_reading="$(agmsg_read_before_send "$TEAM" text)"
    [ -z "$_agmsg_reading" ] || AGMSG_FETCH_REASON="$_agmsg_reading"
    if [ "$_agmsg_round_ok" -eq 4 ]; then
      # The round trip reached the server and is reading the messages this computer missed; the message is
      # saved here and goes out after that. It goes out by itself only where something keeps syncing (an
      # unattended host); elsewhere the next send or inbox check carries it (not this command again: that would
      # store the same text twice).
      if agmsg_unattended_host; then _agmsg_after="It goes out by itself after that."
      else _agmsg_after="It goes out with your next send or inbox check."; fi
      echo "Saved on this computer, not sent yet: it first reads the messages it missed in team \"$TEAM\" (about ${AGMSG_FETCH_BEHIND:-many} to go). $_agmsg_after" >&"$_O"
    else
      echo "Stored for $TO in team $TEAM: queued on this machine, not sent yet: $AGMSG_FETCH_REASON" >&"$_O"
    fi
    _agmsg_json_on=false
    _agmsg_local_only=1
    fi
  fi
  # On a Dot a message that may be only here is lost with the container until the next
  # backup is uploaded: ask for it now (queued, or unknown because the record was unreadable).
  if [ "${_agmsg_local_only:-0}" = 1 ] && [ -r "$SCRIPT_DIR/lib/duet-backup.sh" ]; then
    # shellcheck source=lib/duet-backup.sh
    . "$SCRIPT_DIR/lib/duet-backup.sh"
    agmsg_dots_terminal_active "$SCRIPT_DIR/.." && agmsg_duet_backup_after "$SCRIPT_DIR/.." >&"$_O"
  fi
else
  # An engine team does not wait for the engine here (unchanged): this says
  # once, from the last refused push the engine already recorded, not from a
  # push this call itself attempted.
  _agmsg_storage_full_root="${AGMSG_SYNC_CONNECTION_DIR:-${SCRIPT_DIR%/scripts}}"
  _agmsg_storage_full_record="$_agmsg_storage_full_root/run/remote-sync.$TEAM.refusal.json"
  _agmsg_storage_full_json=""
  if [ -f "$_agmsg_storage_full_record" ] \
    && . "$SCRIPT_DIR/lib/storage-full-notice.sh" \
    && _agmsg_storage_full_json="$(storage_full_record "$TEAM" "$_agmsg_storage_full_root")"; then
    _agmsg_storage_full_detail="$(storage_full_detail_from "$_agmsg_storage_full_json")"
    if [ -n "$_agmsg_storage_full_detail" ]; then
      # The server's own sentence, as it sent it -- never a client guess at
      # cloud vs self-hosted or at which plan this is, and never a client
      # line appended after it (same rule as status's line).
      echo "Stored for $TO in team $TEAM: $_agmsg_storage_full_detail" >&"$_O"
    elif storage_full_is_cloud_from "$_agmsg_storage_full_json"; then
      echo "Stored for $TO in team $TEAM: Your agmsg cloud storage is full. This message is saved on this computer, not sent yet. It goes out when space frees up, or right away after an upgrade." >&"$_O"
    else
      # No sentence from the server, and either a self-run server or no safe
      # way to tell -- the neutral form, naming no plan, no console, no
      # upgrade.
      echo "Stored for $TO in team $TEAM: The storage of this account is full. This message is saved on this computer, not sent yet. It goes out by itself when space frees up." >&"$_O"
    fi
  else
    echo "Sent to $TO in team $_agmsg_team_said" >&"$_O"
  fi
fi

# agmsgd could not reach this recipient's live session for a while (a record in
# run/down/, scripts/lib/down-notice.sh): the message is stored, and the sender is
# told it has not been delivered. Builtins only; no record, no output.
if [ -r "$SCRIPT_DIR/lib/down-notice.sh" ]; then
  # shellcheck source=scripts/lib/down-notice.sh
  . "$SCRIPT_DIR/lib/down-notice.sh"
  _agmsg_seat_key="$(down_notice_key agmsgd.seat "$TEAM/$TO")"
  while IFS=$'\t' read -r _dn_component _dn_state _dn_since _dn_reason _dn_recovery; do
    if [ "$_dn_component" = agmsgd ]; then
      # agmsgd itself is down (a start that failed, or one that never came back): one line with the
      # command that starts it. Same loop, no new process.
      echo "Note: agmsgd has been down since $_dn_since ($_dn_reason), so notices and sync wait for it. Start it: $_dn_recovery" >&"$_O"
      continue
    fi
    [ "$_dn_component" = "$_agmsg_seat_key" ] || continue
    # The record's reason already says "messages are stored but not delivered"
    # for doctor and session start; this line says it once, in its own words.
    _dn_reason="${_dn_reason%; messages are stored but not delivered}"
    echo "Note: $TO is not reachable by agmsgd since $_dn_since, so this message is stored but not delivered yet ($_dn_reason)." >&"$_O"
  done < <(down_notice_list)
fi

# Generic per-type "message arrived" plug (scripts/drivers/types/<type>/_message.sh):
# lets a type react to a message just sent to one of its own members, without
# this script knowing any type's name (ext-tool's dispatch launch is the
# first and, so far, only example -- see scripts/drivers/ext-tools/README.md
# for its own adapter contract). Best-effort: any failure a hook reports must
# never turn a successful send into a failed one -- the message is already
# saved by this point. A hook may not call exit.
if [ -n "${MSG_ID:-}" ] && [ -f "$TEAM_CONFIG" ]; then
  # Quote held in a variable, not written inline in the pattern (#897): a
  # literal \' replacement disagrees between bash 3.2 (keeps the backslash,
  # doubling into \'\') and bash 4+ (doubles into ''), and this scope has no
  # $q from _agmsg_roster_check's own local above to reuse.
  q="'"
  TO_SQL=${TO//$q/$q$q}
  # Every distinct type $TO is registered as, from its registrations array
  # (every other type's shape) or its bare top-level type (the shape a team
  # with no id-bearing roster still has) -- an agent registered under more
  # than one type gets the hook called once per type that defines one.
  TO_TYPES="$(agmsg_sqlite_mem "
    WITH raw(json) AS (SELECT CAST(readfile('$(agmsg_sql_readfile_path "$TEAM_CONFIG")') AS TEXT)),
    cfg(json) AS (SELECT CASE WHEN json_valid(json) THEN json END FROM raw),
    agent(a) AS (SELECT value FROM cfg, json_each(json_extract(cfg.json, '\$.agents')) WHERE key = '$TO_SQL')
    SELECT group_concat(DISTINCT t) FROM (
      SELECT json_extract(value, '\$.type') AS t
      FROM agent, json_each(json_extract(agent.a, '\$.registrations'))
      WHERE json_extract(value, '\$.type') IS NOT NULL
      UNION
      SELECT json_extract(agent.a, '\$.type') AS t
      FROM agent
      WHERE json_extract(agent.a, '\$.type') IS NOT NULL
    );
  " 2>/dev/null)"
  if [ -n "$TO_TYPES" ]; then
    IFS=',' read -ra _AGMSG_TO_TYPES <<<"$TO_TYPES"
    for _agmsg_to_type in "${_AGMSG_TO_TYPES[@]}"; do
      _agmsg_msg_type_dir="$(agmsg_type_dir "$_agmsg_to_type" 2>/dev/null || true)"
      if [ -n "$_agmsg_msg_type_dir" ] && [ -f "$_agmsg_msg_type_dir/_message.sh" ]; then
        # shellcheck disable=SC1090
        . "$_agmsg_msg_type_dir/_message.sh"
        if declare -F agmsg_type_on_message >/dev/null 2>&1; then
          if [ -n "$BODY_NUL_FILE" ]; then
            # The kept file already holds the exact bytes (a shell variable could not).
            _AGMSG_MSG_BODY_FILE="$BODY_NUL_FILE"
          else
            _AGMSG_MSG_BODY_FILE="$(mktemp)"
            printf '%s' "$BODY" > "$_AGMSG_MSG_BODY_FILE"
          fi
          # The `|| true` is load-bearing, not style: this script runs under
          # `set -e`, and this hook is SOURCED into it, so `set -e` is still
          # active inside it -- any command failing partway through the
          # hook (not just an explicit non-zero return) would otherwise trip
          # errexit right here and kill send.sh itself, after the message
          # was already saved and "Sent to ..." already printed, skipping
          # the cleanup below too (review finding). The hook's own contract
          # is "a failure never turns a successful send into a failed one,
          # and the caller decides how this ends" -- shielding the call is
          # what keeps that true regardless of what happens inside the hook.
          agmsg_type_on_message "$TEAM" "$FROM" "$TO" "$MSG_ID" "$_AGMSG_MSG_BODY_FILE" >&"$_O" || true
          [ "$_AGMSG_MSG_BODY_FILE" = "$BODY_NUL_FILE" ] || rm -f "$_AGMSG_MSG_BODY_FILE"
        fi
      fi
    done
  fi
fi

# --json: the one line on stdout. on_server is what the "(on the server)" line says (true), stored here
# and not there yet (false), or unknown (null); a team that is not on demand (an engine carries it) is
# asked of api.sh, the same answer a later `api.sh get teams TEAM messages ID` gives, null for a team
# that is not synced. A failed send never gets here, so it prints no JSON.
if [ "$JSON" -eq 1 ]; then
  if [ -z "${_agmsg_json_on:-}" ]; then
    _agmsg_json_row="$(bash "$SCRIPT_DIR/api.sh" get teams "$TEAM" messages "$MSG_ID" 2>/dev/null || true)"
    _agmsg_json_on=null _q="'"
    if [ -n "$_agmsg_json_row" ]; then
      _agmsg_json_on="$(agmsg_sqlite_mem "SELECT COALESCE(json_type('${_agmsg_json_row//$_q/$_q$_q}', '\$.on_server'), 'null');" 2>/dev/null)" || _agmsg_json_on=null
      case "$_agmsg_json_on" in true|false|null) ;; *) _agmsg_json_on=null ;; esac
    fi
  fi
  _q="'"
  agmsg_sqlite_mem "SELECT json_object('schema_version', 1, 'id', '${MSG_ID//$_q/$_q$_q}', 'team', '${TEAM//$_q/$_q$_q}', 'to', '${TO//$_q/$_q$_q}', 'on_server', json('$_agmsg_json_on'));"
fi
