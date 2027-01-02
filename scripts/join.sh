#!/usr/bin/env bash
set -euo pipefail

# Usage: join.sh <team> <agent_id> <type> <project_path> [--force]
#
# Adds an agent to a team. Creates the team if it doesn't exist.

TEAM="${1:?Usage: join.sh <team> <agent_id> <type> <project_path> [--force]}"
AGENT_ID="${2:?Missing agent_id}"
AGENT_TYPE="${3:?Missing type (a registered type under scripts/drivers/types/<name>/)}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/type-registry.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/detect-cli-type.sh"
# #846: see whoami.sh's identical call -- a grok-build session reading the
# shared Codex-flavored skill passes the literal type "codex".
AGENT_TYPE="$(agmsg_resolve_grok_type "$AGENT_TYPE")"

# Reject unknown agent types — the rest of agmsg (delivery.sh,
# session-start.sh, identities.sh lookups) only supports registered types
# (scripts/drivers/types/<name>/type.conf). Allowing arbitrary strings silently mis-registers an
# agent and makes monitor mode fail with a confusing "no joined teams" message.
if ! agmsg_is_known_type "$AGENT_TYPE"; then
  echo "Unknown agent type: '$AGENT_TYPE' (supported: $(agmsg_known_types | sort -u | LC_ALL=C paste -sd, - | sed 's/,/, /g'))" >&2
  exit 1
fi

SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
TEAMS_DIR="$SCRIPT_DIR/../teams"

# Reject team names that would escape teams/ as a path segment (#140).
# Ahead of the per-type join plug below: a type's own parse_args hook (e.g.
# ext-tool's) may turn $TEAM into a path segment of its own before the rest
# of this script runs, so it must be validated before that, not after.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"
agmsg_validate_team_name "$TEAM" || exit 1
agmsg_validate_agent_name "$AGENT_ID" || exit 1

# If the given name is a SHOWN name for the default fresh team (its real
# folder is elsewhere, e.g. "my-team"), join that real team instead of
# silently creating a second, empty one beside it under the shown name --
# a message sent by its real name would otherwise go into the wrong team.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/team-alias.sh"
_AGMSG_JOIN_REQUESTED_TEAM="$TEAM"
agmsg_team_resolve_alias_to_dir "$TEAM"; TEAM="$_AGMSG_TEAM_ALIAS_RESULT"
if [ "$TEAM" != "$_AGMSG_JOIN_REQUESTED_TEAM" ]; then
  echo "agmsg: '$_AGMSG_JOIN_REQUESTED_TEAM' is this computer's name for the team '$TEAM' -- joining that team, not creating a new one." >&2
fi

# Generic per-type join plug (scripts/drivers/types/<type>/_join.sh): lets a
# type parse its own trailing arguments (they need not look like <project_path>
# [--force] at all -- ext-tool's shape is `--tool <tool> [--force]`) and
# control the resolve/pane steps below, all without this script knowing any
# type's name. Neither hook function may call exit -- this script decides
# what a non-zero return means. A type without a _join.sh (or without one of
# the two functions) gets the unchanged generic behavior.
_AGMSG_JOIN_TYPE_DIR="$(agmsg_type_dir "$AGENT_TYPE" 2>/dev/null || true)"
if [ -n "$_AGMSG_JOIN_TYPE_DIR" ] && [ -f "$_AGMSG_JOIN_TYPE_DIR/_join.sh" ]; then
  # shellcheck disable=SC1090
  . "$_AGMSG_JOIN_TYPE_DIR/_join.sh"
fi

if declare -F agmsg_join_type_parse_args >/dev/null 2>&1; then
  agmsg_join_type_parse_args "${@:4}" || exit 1
else
  PROJECT_PATH="${4:?Missing project_path}"
  FORCE=0
  if [ "${5:-}" = "--force" ]; then
    FORCE=1
  fi
fi

# Resolve the session's real project root from the passed pwd (see #92), so an
# agent-driven join from a subdir/worktree registers under the project the
# session lives in instead of minting a phantom record for the subdir.
# Callers passing an explicit, deliberate path (e.g. spawn.sh's --project, which
# may not be registered yet) set AGMSG_RESOLVE_PROJECT=0 to keep their path.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/resolve-project.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/registry-lock.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/roster-journal.sh"
# Scope resolution to the join target team (#357): a poison registration in an
# unrelated team must not steer this join's ancestor/git-common fallback.
# Registering a project AT $HOME or / is deliberately allowed -- both claude and
# codex support sessions whose cwd is $HOME, so starting a project there is a
# legitimate use case. The #357 protection is on the resolution side: the
# ancestor walk never LANDS on $HOME/`/`, so such a registration only ever
# matches its exact path and cannot silently vacuum up sessions beneath it.
#
# A type's _join.sh may say (via agmsg_join_type_skip_resolve) that its
# PROJECT_PATH is not a real filesystem path at all -- ext-tool's is the
# synthetic "(ext-tool:<tool>)" placeholder set above, which resolve/
# normalize's session-marker and ancestor-directory lookups would have
# nothing meaningful to match against. This same flag also governs the pane
# resolution/recording step further down (one shared check for both).
_AGMSG_JOIN_SKIP_RESOLVE=0
if declare -F agmsg_join_type_skip_resolve >/dev/null 2>&1 && agmsg_join_type_skip_resolve; then
  _AGMSG_JOIN_SKIP_RESOLVE=1
fi

if [ "$_AGMSG_JOIN_SKIP_RESOLVE" -eq 0 ]; then
  PROJECT_PATH="$(agmsg_resolve_project "$PROJECT_PATH" "$AGENT_TYPE" "$TEAM")"
  PROJECT_PATH="$(agmsg_normalize_project_path "$PROJECT_PATH")"
fi

TEAM_CONFIG="$TEAMS_DIR/$TEAM/config.json"

# Serialize the create + read-modify-write below so concurrent joins to this team
# can't clobber each other's registration (#141). Create the team dir first so the
# lock dir has a parent, then hold the lock across the whole RMW.
mkdir -p "$TEAMS_DIR/$TEAM"
agmsg_lock_acquire "$TEAMS_DIR/$TEAM" || exit 1

# --- Ensure team config exists ---
if [ ! -f "$TEAM_CONFIG" ]; then
  INITIAL_CONFIG=$(printf '{\n  "name": "%s",\n  "team_id": "%s",\n  "agents": {},\n  "created_at": "%s"\n}' \
    "$TEAM" "$(compat_uuid7)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
  agmsg_write_atomic "$TEAM_CONFIG" "$INITIAL_CONFIG"
  echo "Created team: $TEAM"
fi

# Identity state is journal-owned for id-bearing teams. Bootstrap teams created
# in the short pre-journal window, then refresh the config's derived agents
# cache before making any membership decision under this same registry lock.
agmsg_roster_ensure "$TEAMS_DIR/$TEAM" "$TEAM_CONFIG"
agmsg_roster_project_config "$TEAMS_DIR/$TEAM" "$TEAM_CONFIG"

# --- Refuse silently reviving a name that rename.sh just renamed away (#360) ---
# A CLI's slash-command history can resubmit `/agmsg actas <old_name>` well
# after a rename — actas falls through to this join.sh, which used to
# materialize <old_name> again with no warning, silently rolling the rename
# back. rename.sh appends a {from,to,at} tombstone to the $.renamed array;
# --force bypasses this for a deliberate, unrelated reuse of the name. The
# agent id is compared as an ordinary SQL value (json_each + WHERE), not
# spliced into a JSON path, so a name containing a single quote can't break
# the query.
AGENT_ID_SQL=$(printf '%s' "$AGENT_ID" | LC_ALL=C sed "s/'/''/g")
if [ "$FORCE" -ne 1 ] && [ -f "$TEAM_CONFIG" ]; then
  TOMBSTONE_SQL=$(agmsg_sql_readfile_path "$TEAM_CONFIG")
  TOMBSTONE=$(agmsg_sqlite_mem "
    WITH cfg AS (SELECT CAST(readfile('$TOMBSTONE_SQL') AS TEXT) AS json)
    SELECT value
    FROM cfg, json_each(json_extract(cfg.json, '\$.renamed'))
    WHERE json_extract(value, '\$.from') = '$AGENT_ID_SQL'
    ORDER BY key DESC
    LIMIT 1;
  ")
  if [ -n "$TOMBSTONE" ] && [ "$TOMBSTONE" != "null" ]; then
    TOMBSTONE_ESCAPED=$(printf '%s' "$TOMBSTONE" | LC_ALL=C sed "s/'/''/g")
    RENAMED_TO=$(agmsg_sqlite_mem "SELECT json_extract('$TOMBSTONE_ESCAPED', '\$.to');")
    RENAMED_AT=$(agmsg_sqlite_mem "SELECT json_extract('$TOMBSTONE_ESCAPED', '\$.at');")
    echo "Error: '$AGENT_ID' was renamed to '$RENAMED_TO' in team '$TEAM' at $RENAMED_AT. Did you mean to join/actas as '$RENAMED_TO'? Use --force to create '$AGENT_ID' as a new, separate identity anyway." >&2
    exit 1
  fi
fi

# --- Add or extend agent registrations ---
CONFIG_SQL=$(agmsg_sql_readfile_path "$TEAM_CONFIG")
AGENT_TYPE_SQL=$(printf '%s' "$AGENT_TYPE" | LC_ALL=C sed "s/'/''/g")
PROJECT_SQL=$(printf '%s' "$PROJECT_PATH" | LC_ALL=C sed "s/'/''/g")
PROJECT_SQL_IN=$(agmsg_project_sql_in_list "$PROJECT_PATH")
REGISTRATION=$(sqlite3 :memory: "SELECT json_object('type', '$AGENT_TYPE_SQL', 'project', '$PROJECT_SQL');")
REGISTRATION_ESCAPED=$(printf '%s' "$REGISTRATION" | LC_ALL=C sed "s/'/''/g")

EXISTING=$(agmsg_sqlite_mem "
  WITH cfg AS (SELECT CAST(readfile('$CONFIG_SQL') AS TEXT) AS json)
  SELECT value
  FROM cfg, json_each(json_extract(cfg.json, '\$.agents'))
  WHERE key = '$AGENT_ID_SQL';
")

if [ -z "$EXISTING" ] || [ "$EXISTING" = "null" ]; then
  TEAM_HAS_IDS=$(agmsg_sqlite_mem "
    SELECT json_type(CAST(readfile('$(agmsg_sql_readfile_path "$TEAM_CONFIG")') AS TEXT), '\$.team_id');
  ")
  if [ "$TEAM_HAS_IDS" = "text" ]; then
    NAME_OWNER=$(agmsg_roster_name_owner "$TEAMS_DIR/$TEAM" "$AGENT_ID")
    if [ -n "$NAME_OWNER" ]; then
      RETIRED_ID=$(agmsg_sqlite_mem "
        SELECT COALESCE(json_extract(
          CAST(readfile('$(agmsg_sql_readfile_path "$TEAM_CONFIG")') AS TEXT),
          '\$.retired_members.' || '$AGENT_ID_SQL' || '.member_id'),'');")
      if [ "$RETIRED_ID" != "$NAME_OWNER" ]; then
        echo "Error: '$AGENT_ID' is permanently bound to another active identity in team '$TEAM'." >&2
        exit 1
      fi
      MEMBER_ID="$NAME_OWNER"
    else
      MEMBER_ID="$(compat_uuid7)"
    fi
    JOINED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    agmsg_roster_append_joined "$TEAMS_DIR/$TEAM" "$MEMBER_ID" "$AGENT_ID" "$JOINED_AT"
    AGENT_OBJ=$(sqlite3 :memory: "SELECT json_object(
      'member_id', '$MEMBER_ID',
      'registrations', json_array(json('$REGISTRATION_ESCAPED'))
    );")
  else
    AGENT_OBJ=$(sqlite3 :memory: \
      "SELECT json_object('registrations', json_array(json('$REGISTRATION_ESCAPED')));")
  fi
else
  EXISTING_ESCAPED=$(printf '%s' "$EXISTING" | LC_ALL=C sed "s/'/''/g")
  NORMALIZED=$(agmsg_sqlite_mem "
    WITH agent(a) AS (SELECT '$EXISTING_ESCAPED')
    SELECT CASE
      WHEN json_type(json_extract(a, '\$.registrations')) = 'array' THEN a
      ELSE json_set(
        a,
        '\$.registrations',
        json_array(json_object(
          'type', json_extract(a, '\$.type'),
          'project', json_extract(a, '\$.project')
        ))
      )
    END
    FROM agent;
  ")
  NORMALIZED_ESCAPED=$(printf '%s' "$NORMALIZED" | LC_ALL=C sed "s/'/''/g")

  HAS_REGISTRATION=$(agmsg_sqlite_mem "
    SELECT EXISTS(
      SELECT 1
      FROM json_each(json_extract('$NORMALIZED_ESCAPED', '\$.registrations'))
      WHERE json_extract(value, '\$.type') = '$AGENT_TYPE_SQL'
        AND json_extract(value, '\$.project') IN ($PROJECT_SQL_IN)
    );
  ")

  if [ "$HAS_REGISTRATION" = "1" ]; then
    AGENT_OBJ="$NORMALIZED"
  else
    AGENT_OBJ=$(agmsg_sqlite_mem "
      SELECT json_set(
        '$NORMALIZED_ESCAPED',
        '\$.registrations[' || json_array_length(json_extract('$NORMALIZED_ESCAPED', '\$.registrations')) || ']',
        json('$REGISTRATION_ESCAPED')
      );
    ")
  fi
fi

AGENT_OBJ_ESCAPED=$(printf '%s' "$AGENT_OBJ" | LC_ALL=C sed "s/'/''/g")
# Clearing a matching tombstone (#360 review) is folded into this SAME
# read-modify-write, not a separate one: a name is only ever "actually
# (re)joined" once this single write lands, so if anything fails before it,
# the tombstone (and thus the guard above) stays intact instead of being
# dropped without a completed join.
UPDATED=$(agmsg_sqlite_mem \
  "WITH cfg AS (SELECT CAST(readfile('$CONFIG_SQL') AS TEXT) AS json)
  SELECT json_set(
    json_set(
      cfg.json,
      '\$.agents',
      json_patch(
        CASE
          WHEN json_type(json_extract(cfg.json, '\$.agents')) = 'object' THEN json_extract(cfg.json, '\$.agents')
          ELSE json('{}')
        END,
        json_object('$AGENT_ID_SQL', json('$AGENT_OBJ_ESCAPED'))
      )
    ),
    '\$.renamed',
    json(COALESCE(
      (SELECT json_group_array(value)
       FROM json_each(json_extract(cfg.json, '\$.renamed'))
       WHERE json_extract(value, '\$.from') != '$AGENT_ID_SQL'),
      '[]'
    ))
  )
  FROM cfg;")
agmsg_write_atomic "$TEAM_CONFIG" "$UPDATED"
if agmsg_roster_has_journal "$TEAMS_DIR/$TEAM"; then
  agmsg_roster_project_config "$TEAMS_DIR/$TEAM" "$TEAM_CONFIG"
fi
agmsg_lock_release

# Registration may be performed on another member's behalf. Neither a session
# id nor the caller's terminal environment proves that the caller is the member
# being registered, so join must not name or key its pane. The member's actas
# flow and action hook perform self-naming after adopting the identity.

# The terminal belongs to the install, not to the member being registered, so
# this is safe on another member's behalf: record it now only if install found
# nothing (run/install-terminal absent). Best effort.
[ -f "$SKILL_DIR/run/install-terminal" ] || bash "$SCRIPT_DIR/terminal-record.sh" once >/dev/null 2>&1 || true

# shellcheck source=lib/duet-backup.sh
source "$SCRIPT_DIR/lib/duet-backup.sh"
echo "Joined team $TEAM as $AGENT_ID"
agmsg_duet_backup_after "$SKILL_DIR"
