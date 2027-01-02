#!/usr/bin/env bash
set -euo pipefail

# Usage: team.sh <team>
# Shows team members.

USAGE='Usage: team.sh <team> [--json] [--delete] [--force] [--purge-messages] [--yes]'
# Printed, not passed to ${1:?...}: the shell prefixes that form with its own
# "line N: 1:" and mangles it. Kept even now that the message is one line --
# the property being guarded is "no shell-diagnostic corruption", not "multiple
# lines", and the next option this file grows will want the same guarantee.
if [ $# -eq 0 ]; then
  printf '%s\n' "$USAGE" >&2
  exit 2
fi
TEAM="$1"
shift
OUTPUT_MODE=human
# #1152: team.sh no longer repairs another seat. A seat that will not answer is
# reported as such (#1144's read-only census) and is replaced, not typed into --
# koichi's ruling: losing the ability to force-fix an unresponsive seat from the
# outside is the point, not a cost. --fix / --fix-pane-names / --rename-sessions
# and everything they drove (agmsg_team_fix_pane_names_loaded,
# agmsg_team_rename_session_loaded, agmsg_team_verify_placement,
# agmsg_team_create_placement_from_label, all four defined in team-status.sh)
# are gone with them, not replaced by a softer version of the same authority.
DELETE=false
FORCE=false
PURGE_MESSAGES=false
AUTO_YES=false
while [ $# -gt 0 ]; do
  case "$1" in
    --json) OUTPUT_MODE=json ;;
    --delete) DELETE=true ;;
    --force) FORCE=true ;;
    --purge-messages) PURGE_MESSAGES=true ;;
    --yes) AUTO_YES=true ;;
    *) echo "$USAGE" >&2; exit 2 ;;
  esac
  shift
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# On a Duet container, start agmsgd when it is turned on and not running (lib/duet-life.sh).
# shellcheck source=lib/duet-life.sh
. "$SCRIPT_DIR/lib/duet-life.sh" && agmsg_duet_life_support "${SCRIPT_DIR%/scripts}"

# Reject team names that would escape teams/ as a path segment (#140).
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/team-alias.sh"
agmsg_team_resolve_alias_to_dir "$TEAM"; TEAM="$_AGMSG_TEAM_ALIAS_RESULT"
agmsg_validate_team_name "$TEAM" || exit 1

CONFIG="$SCRIPT_DIR/../teams/$TEAM/config.json"

if [ ! -f "$CONFIG" ]; then
  echo "Team not found: $TEAM"
  exit 1
fi

# --delete / --purge-messages (#1475): a separate, self-contained branch that
# exits before the read-only roster listing below. Kept out of that listing's
# own (best-effort, errexit-lifted) placement sourcing -- these two need
# storage.sh/registry-lock.sh/roster-journal.sh/actas-lock.sh to actually load,
# not to degrade gracefully, since a destructive operation that silently
# skipped part of its own cleanup would be worse than one that fails loudly.
if [ "$DELETE" = true ] || [ "$PURGE_MESSAGES" = true ]; then
  SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
  TEAM_DIR="$SCRIPT_DIR/../teams/$TEAM"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/storage.sh"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/registry-lock.sh"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/roster-journal.sh"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/actas-lock.sh"
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/lib/team-delete.sh"

  DELETE_CONFIG_ESCAPED="$(LC_ALL=C sed "s/'/''/g" "$CONFIG")"

  # Same three-way classification team-list.py's _team_row uses: "none" when
  # there is no connected_at, "disconnected" when disconnected_at is also
  # set, "active" otherwise (#1475). Refusing only on "active" -- a live sync
  # would keep re-materializing what this just deleted; a disconnected
  # binding gets an extra warning line instead of a refusal.
  BINDING_STATE="$(agmsg_sqlite_mem \
    "SELECT CASE
       WHEN COALESCE(json_extract('$DELETE_CONFIG_ESCAPED', '\$.remote_binding.connected_at'), '') = '' THEN 'none'
       WHEN COALESCE(json_extract('$DELETE_CONFIG_ESCAPED', '\$.remote_binding.disconnected_at'), '') != '' THEN 'disconnected'
       ELSE 'active'
     END;")"

  if [ "$BINDING_STATE" = active ]; then
    echo "Team '$TEAM' is actively synced; refusing to delete or purge its data." >&2
    echo "Disconnect the sync binding first." >&2
    exit 1
  fi

  # --force (#1493): a team the desktop app created always has at least one
  # member (its own app-user registration), so a plain --delete could never
  # remove an app-created team. --force does NOT call leave.sh per member --
  # the whole team folder is coming down anyway, and leave.sh's own
  # last-member cleanup can delete config.json (and the team dir, if it ends
  # up empty) for a non-journaled team, which would make the agmsg_lock_acquire
  # below fail to create .config.lock and abort with the team half-deleted
  # (review finding). leave.sh only ever touches config.json/roster.jsonl --
  # it does nothing to actas locks, role-session records, or any other run/
  # state -- so skipping it changes nothing the run/ sweep below wasn't
  # already going to remove on its own. DELETE_FORCE_NAMES here is only for
  # the confirmation text; the delete below still reads the untouched config.
  DELETE_FORCE_NAMES=""
  if [ "$DELETE" = true ]; then
    DELETE_AGENT_COUNT="$(agmsg_sqlite_mem \
      "SELECT count(*) FROM json_each(json_extract('$DELETE_CONFIG_ESCAPED', '\$.agents'));")"
    if [ "${DELETE_AGENT_COUNT:-0}" -ne 0 ]; then
      if [ "$FORCE" != true ]; then
        echo "Team '$TEAM' still has $DELETE_AGENT_COUNT member(s); refusing --delete." >&2
        echo "Run leave.sh for each remaining member first, or pass --force to remove them and delete the team in one step." >&2
        exit 1
      fi
      DELETE_FORCE_NAMES="$(agmsg_sqlite_mem \
        "SELECT key FROM json_each(json_extract('$DELETE_CONFIG_ESCAPED', '\$.agents'));")"
      DELETE_FORCE_LIST="$(agmsg_sqlite_mem \
        "SELECT group_concat(key, ', ') FROM json_each(json_extract('$DELETE_CONFIG_ESCAPED', '\$.agents'));")"
    fi
  fi

  if [ "$PURGE_MESSAGES" = true ] && [ "$(agmsg_storage_driver)" = jsonl ]; then
    echo "Team '$TEAM' uses the jsonl storage driver; --purge-messages is not" >&2
    echo "supported yet for jsonl." >&2
    exit 1
  fi

  echo ""
  echo "  agmsg team $TEAM"
  echo "  ──────────────────"
  echo ""
  if [ "$DELETE" = true ]; then
    if [ -n "$DELETE_FORCE_NAMES" ]; then
      echo "  This removes $DELETE_AGENT_COUNT member(s) ($DELETE_FORCE_LIST), then"
      echo "  permanently deletes team '$TEAM': its configuration, roster, identity"
      echo "  history, and per-agent runtime records. This cannot be undone."
    else
      echo "  This permanently deletes team '$TEAM': its configuration, roster,"
      echo "  identity history, and per-agent runtime records. This cannot be undone."
    fi
  fi
  if [ "$PURGE_MESSAGES" = true ]; then
    echo "  This permanently deletes all message history for team '$TEAM'; it"
    echo "  cannot be restored."
  fi
  if [ "$BINDING_STATE" = disconnected ]; then
    echo "  This team was once synced; reconnecting later may bring it back from"
    echo "  the server."
  fi
  echo ""

  # Same shape as uninstall.sh's confirm(): default-no, one question.
  confirm() {
    if [ "$AUTO_YES" = true ]; then return 0; fi
    printf "  %s (y/n) [n]: " "$1"
    read -r input
    [ "${input:-n}" = "y" ] || [ "${input:-n}" = "Y" ]
  }

  PROMPT="Delete team '$TEAM'?"
  if [ "$DELETE" = true ] && [ "$PURGE_MESSAGES" = true ]; then
    PROMPT="Delete team '$TEAM' and purge its message history?"
  elif [ "$PURGE_MESSAGES" = true ]; then
    PROMPT="Purge message history for team '$TEAM'?"
  fi
  if ! confirm "$PROMPT"; then
    echo "Aborted."
    exit 1
  fi

  agmsg_lock_acquire "$TEAM_DIR" || exit 1

  if [ "$PURGE_MESSAGES" = true ]; then
    agmsg_team_purge_messages "$TEAM"
    echo "Purged message history for team '$TEAM'."
  fi

  if [ "$DELETE" = true ]; then
    agmsg_team_delete_run_records "$TEAM" "$TEAM_DIR" "$CONFIG"
    rm -f "$TEAM_DIR/config.json" "$TEAM_DIR/roster.jsonl" "$TEAM_DIR/roster-sync.json"
    agmsg_lock_release
    rmdir "$TEAM_DIR" 2>/dev/null || true
    echo "Deleted team '$TEAM'."
  else
    agmsg_lock_release
  fi

  exit 0
fi

# Placement starts from the recorded terminal and pane that peek/poke resolve.
# The team status layer then asks that terminal for its current location,
# activity, and independently observable identity fields. Recorded and observed
# facts stay separate so a missing pane or disabled visible naming cannot be
# presented as a match inferred from configuration.
#
# The source carries the errexit lift: a failure inside a sourced file fires this
# script's `set -e` on bash 3.2, and a roster must still list its members on a
# machine where the terminal layer is unavailable.
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
_agmsg_pl_rc=0; _agmsg_pl_e=0
case $- in *e*) _agmsg_pl_e=1 ;; esac
set +e
# shellcheck disable=SC1091
[ -r "$SCRIPT_DIR/lib/actas-lock.sh" ] && . "$SCRIPT_DIR/lib/actas-lock.sh" \
  && [ -r "$SCRIPT_DIR/lib/terminal-registry.sh" ] && . "$SCRIPT_DIR/lib/terminal-registry.sh"
_agmsg_pl_rc=$?
[ "$_agmsg_pl_e" = 1 ] && set -e
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/type-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/team-status.sh"

# Delivery belongs to a registration (type + project), not merely a member.
_member_delivery() {
  local type="$1" project="$2" out first rc=0
  out="$(bash "$SCRIPT_DIR/delivery.sh" status "$type" "$project" 2>/dev/null)" || rc=$?
  first="${out%%$'\n'*}"
  if [ "$rc" -ne 0 ] || [ -z "$first" ]; then
    printf 'unknown:delivery_status_rc_%s' "$rc"
    return 0
  fi
  case "$first" in mode:\ *) printf '%s' "${first#mode: }" ;; *) printf 'unknown:delivery_status_malformed' ;; esac
}

JSON_FIRST=1
# A trailing, optional 21st argument: a type's own extra tool-like label
# (see scripts/drivers/types/ext-tool/_row.sh's _ext_tool_name for the one
# current producer), empty for any type that has none. team.sh --json's
# shape does not change for any existing field -- this is carried through as
# ONE new field ("tool") added to the JSON object, and used only for the
# human table's type column.
_emit_row() {
  local member="$1" type="$2" project="$3" terminal="$4" pane="$5"
  local container="$6" activity="$7" delivery="$8"
  shift 8
  local label_cell="$1" label_expected="$2" label_actual="$3"
  local key_cell="$4" key_expected="$5" key_actual="$6"
  local session_cell="$7" session_expected="$8" session_actual="$9"
  shift 9
  local consistency="$1" reach_status="$2" reach_detail="$3" tool="${4:-}"
  if [ "$OUTPUT_MODE" = json ]; then
    [ "$JSON_FIRST" -eq 1 ] || printf ',\n'
    JSON_FIRST=0
    agmsg_team_render_json_row "$member" "$type" "$project" "$terminal" "$pane" \
      "$container" "$activity" "$delivery" \
      "$label_cell" "$label_expected" "$label_actual" \
      "$key_cell" "$key_expected" "$key_actual" \
      "$session_cell" "$session_expected" "$session_actual" "$consistency" \
      "$reach_status" "$reach_detail" "$tool"
  else
    agmsg_team_render_human_row "$member" "$type" "$project" "$terminal" "$pane" \
      "$container" "$activity" "$delivery" \
      "$label_cell" "$key_cell" "$session_cell" "$consistency" \
      "$reach_status" "$reach_detail" "$tool"
  fi
}

_emit_unknown_row() {
  local member="$1" type="$2" project="$3" terminal="$4" pane="$5"
  local container="$6" activity="$7" delivery="$8" reason="$9" reach_status="${10}"
  local cell="unknown:$reason"
  _emit_row "$member" "$type" "$project" "$terminal" "$pane" "$container" \
    "$activity" "$delivery" \
    "$cell" "$cell" "$cell" "$cell" "$cell" "$cell" "$cell" "$cell" "$cell" unverified \
    "$reach_status" "$reason"
}

_member_status() {
  local team="$1" agent="$2" type="$3" project="$4" registered="$5"
  local rec ref terminal pane location container delivery identity
  local activity pane_label agent_key cli_session consistency reason
  local _actual_label _expected_label _actual_key _expected_key _actual_session _expected_session
  local reach
  if [ "$registered" -eq 0 ]; then
    _emit_row "$agent" remote n/a:remote_registration \
      n/a:remote n/a:no_local_registration n/a:no_local_registration \
      n/a:no_local_registration n/a:no_local_registration \
      n/a:no_local_registration n/a:no_local_registration n/a:no_local_registration \
      n/a:no_local_registration n/a:no_local_registration n/a:no_local_registration \
      n/a:no_local_registration n/a:no_local_registration n/a:no_local_registration n/a \
      cannot remote_registration
    return 0
  fi
  # Generic per-type row plug (scripts/drivers/types/<type>/_row.sh): lets a
  # type fully replace the placement-based row below with its own (ext-tool
  # is the first and, so far, only example -- a program has no terminal,
  # pane, or screen to resolve a placement record for, so the generic flow's
  # "unknown:no_placement_record"-shaped cells would read as broken for a
  # member that was never going to have one). Returns 0 having emitted the
  # row itself; returns 1 with NO output at all when it declines, so the
  # generic flow below can pick the row up cleanly. This hook may not call
  # exit.
  local _agmsg_row_type_dir
  _agmsg_row_type_dir="$(agmsg_type_dir "$type" 2>/dev/null || true)"
  if [ -n "$_agmsg_row_type_dir" ] && [ -f "$_agmsg_row_type_dir/_row.sh" ]; then
    # shellcheck disable=SC1090
    . "$_agmsg_row_type_dir/_row.sh"
    if declare -F agmsg_team_row_override >/dev/null 2>&1 \
      && agmsg_team_row_override "$team" "$agent" "$type" "$project"; then
      return 0
    fi
  fi
  delivery="$(_member_delivery "$type" "$project")"
  # On agmsgd, a Claude Code member's own record decides whether agmsgd can reach
  # it (#2095), not the project's mode: the project-level note is replaced by
  # what that record says.
  if [ "$type" = claude-code ]; then
    case "$delivery" in
      agmsgd\ \(*|agmsgd)
        # shellcheck disable=SC1091
        if . "$SCRIPT_DIR/lib/seat-destination.sh" 2>/dev/null; then
          delivery="agmsgd ($(agmsg_seat_destination_describe "$(agmsg_seat_destination_state "$team" "$agent")" "$agent"))"
        fi
        ;;
    esac
  fi
  if [ "$_agmsg_pl_rc" -ne 0 ] || ! declare -F agmsg_spawn_path >/dev/null 2>&1; then
    reason=terminal_support_not_loaded
    _emit_unknown_row "$agent" "$type" "$project" unknown "unknown:$reason" \
      "unknown:$reason" "unknown:$reason" "$delivery" "$reason" unknown
    return 0
  fi
  rec="$(agmsg_spawn_path "$team" "$agent" 2>/dev/null)" || rec=""
  if [ -z "$rec" ] || [ ! -f "$rec" ]; then
    # #1140/#1152: a seat that never named itself has no record, and status
    # reports that -- it does not create one from the label. Only the seat
    # itself writes its own placement (self-write.sh); a read from the outside
    # never does.
    reason=no_placement_record
    _emit_unknown_row "$agent" "$type" "$project" unknown "unknown:$reason" \
      "unknown:$reason" "unknown:$reason" "$delivery" "$reason" cannot
    return 0
  fi
  # The record also carries project/type, unused now that nothing here rewrites
  # it -- read and discarded, so a line with fewer fields does not shift `ref`.
  IFS="$(printf '\t')" read -r ref _ _ < "$rec" || true
  if [ -z "$ref" ]; then
    reason=empty_placement_record
    _emit_unknown_row "$agent" "$type" "$project" unknown "unknown:$reason" \
      "unknown:$reason" "unknown:$reason" "$delivery" "$reason" cannot
    return 0
  fi
  terminal="$(agmsg_terminal_ref_terminal "$ref" 2>/dev/null)" || terminal=""
  pane="$(agmsg_terminal_ref_id "$ref" 2>/dev/null)" || pane=""
  if [ -z "$terminal" ] || [ -z "$pane" ]; then
    reason=invalid_placement_record
    _emit_unknown_row "$agent" "$type" "$project" unknown "unknown:$reason" \
      "unknown:$reason" "unknown:$reason" "$delivery" "$reason" cannot
    return 0
  fi
  location="$(agmsg_team_location "$terminal" "$pane")"
  IFS="$(printf '\t')" read -r terminal pane container <<EOF
$location
EOF
  if agmsg_terminal_load "$terminal" >/dev/null 2>&1; then
    identity="$(agmsg_team_identity_loaded "$team" "$agent" "$type" "$terminal" "$pane")"
    IFS="$(printf '\t')" read -r activity _actual_label _expected_label _actual_key _expected_key _actual_session _expected_session pane_label agent_key cli_session consistency <<EOF
$identity
EOF
    # A wrong session name the seat itself skipped renaming (its own pane could
    # not be proved when it tried) says so, and what repairs it, in the human
    # table only; the JSON cell stays the observation (#2050).
    case "$OUTPUT_MODE:$cli_session" in
      json:*) ;;
      *:mismatch\(*)
        if declare -F agmsg_role_session_get >/dev/null 2>&1 \
           || { [ -r "$SKILL_DIR/scripts/lib/role-session.sh" ] && . "$SKILL_DIR/scripts/lib/role-session.sh" 2>/dev/null; }; then
          local _rename_result
          _rename_result="$(agmsg_role_session_get "$team" "$agent" rename_result 2>/dev/null)" || _rename_result=""
          case "$_rename_result" in
            skipped:*) cli_session="$cli_session; the seat skipped renaming its session ($_rename_result); running fix in that seat renames it" ;;
          esac
        fi ;;
    esac
    # The location probe already ran, above, as a genuine per-target reachability
    # check (each driver's terminal_where targets THIS pane's own recorded
    # socket, not the caller's -- see agmsg_team_reach's own header for why that
    # matters). Reuse its outcome rather than probing again.
    local _location_ok=1 _location_reason=""
    case "$container" in
      unknown:*) _location_ok=0; _location_reason="${container#unknown:}" ;;
    esac
    reach="$(agmsg_team_reach "$terminal" "$pane" "$_location_ok" "$_location_reason")"
  else
    reason=terminal_driver_load_failed
    activity="unknown:$reason"; pane_label="unknown:$reason"
    agent_key="unknown:$reason"; cli_session="unknown:$reason"
    _actual_label="$pane_label"; _expected_label="$team:$agent"
    _actual_key="$agent_key"; _expected_key="$agent_key"
    _actual_session="$cli_session"; _expected_session="$team-$agent"
    consistency=unverified
    reach="unknown $reason"
  fi
  _emit_row "$agent" "$type" "$project" "$terminal" "$pane" "$container" \
    "$activity" "$delivery" \
    "$pane_label" "$_expected_label" "$_actual_label" \
    "$agent_key" "$_expected_key" "$_actual_key" \
    "$cli_session" "$_expected_session" "$_actual_session" "$consistency" \
    "${reach%% *}" "${reach#* }"
}

if [ "$OUTPUT_MODE" = json ]; then
  printf '[\n'
else
  # Text only, never --json: the shown name alongside the real one when
  # they differ, same rule as send.sh's "Sent to" line.
  agmsg_team_display_name "$TEAM"; _agmsg_team_shown="$_AGMSG_TEAM_ALIAS_RESULT"
  if [ "$_agmsg_team_shown" != "$TEAM" ]; then
    echo "Team: $TEAM (called $_agmsg_team_shown)"
  else
    echo "Team: $TEAM"
  fi
  echo ""
fi

COUNT=0
LAST_NAME=""
# CONFIG_ESCAPED is spliced as a genuine SQL string literal below, NOT bound
# via `.param set`: the sqlite3 shell's dot-command tokenizer does not
# honour SQL '' escaping (unlike a real SQL statement's string literals), so
# `.param set :json '...'` silently mis-parses as soon as the config
# contains any single quote — e.g. an agent name like "al'ice" — and prints
# `.parameter`'s own usage help as if it were query output, with exit 0
# (#87 cluster; see resolve-project.sh's `resolve_team` for the same
# caveat).
CONFIG_ESCAPED=$(LC_ALL=C sed "s/'/''/g" "$CONFIG")
while IFS='	' read -r name type project registered; do
  if [ "$name" != "$LAST_NAME" ]; then
    COUNT=$((COUNT + 1))
    LAST_NAME="$name"
  fi
  if [ "${registered:-0}" -eq 0 ]; then
    # A member this machine has never registered locally: pulled with the team,
    # real, and correctly without registrations. Saying so beats printing an
    # empty type and a "?" project, which reads as damage.
    _member_status "$TEAM" "$name" "" "" 0
  else
    _member_status "$TEAM" "$name" "$type" "$project" 1
  fi
# LC_ALL=C tr -d '\r': sqlite3.exe on Windows emits CRLF rows; the trailing CR would make
# the `registrations` field "N\r" and trip the integer test in the loop (#130).
done < <(agmsg_sqlite_mem -separator '	' \
  "WITH agents AS (
     SELECT
       key AS name,
       CASE
         WHEN json_type(json_extract(value, '\$.registrations')) = 'array' THEN json_extract(value, '\$.registrations')
         ELSE json_array(json_object('type', json_extract(value, '\$.type'), 'project', json_extract(value, '\$.project')))
       END AS registrations
     FROM json_each(json_extract('$CONFIG_ESCAPED', '\$.agents'))
   )
   SELECT
     name,
     COALESCE(json_extract(r.value, '\$.type'), ''),
     COALESCE(json_extract(r.value, '\$.project'), '?'),
     CASE WHEN r.value IS NULL THEN 0 ELSE 1 END
   -- LEFT JOIN, not a comma join: a member whose registrations array is empty
   -- produces no rows from json_each, so an inner join dropped them from the
   -- listing entirely and from the count with it. That is the normal state on
   -- a machine that pulled the team rather than joining it.
   FROM agents LEFT JOIN json_each(agents.registrations) AS r
   ORDER BY name, CAST(r.key AS INTEGER);")

if [ "$OUTPUT_MODE" = json ]; then
  printf '\n]\n'
else
  echo ""
  echo "$COUNT member(s)"
fi
