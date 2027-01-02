#!/usr/bin/env bash
# team-alias.sh -- a second, display name for the default fresh team, set
# when a connected team's name on the server differs from the local
# registry directory (teams/my-team/).
#
# The registry directory never moves for this: rename-team.sh's move+lock
# stays the only thing that renames teams/<name>/ itself. This file only
# lets OTHER commands resolve and show the server's name without touching
# the directory, store, agmsgd registration, hooks, or anything else that
# still says the old name on disk.
#
# Rules, enforced here so every reader agrees, and the one writer
# (scripts/internal/remote-sync.mjs's followRemoteTeamName -- see there,
# this file has no writer of its own: one writer means one file can never
# see two half-written lines race each other):
#
#   1. ONLY "my-team" (agmsg's own default fresh-team name) ever follows.
#      Any other local team name was chosen on purpose -- a rename done
#      here, or a pull that landed as e.g. "agmsg-cloud" because a local
#      "agmsg" already existed -- and keeps it, unconditionally, not even
#      its shown name.
#   2. Only a name with no whitespace, comma, or shell-special character
#      is ever followed (letters and digits of any language, dot, dash,
#      underscore). Any other name is recorded for DISPLAY only (remote
#      status names it); "my-team" is shown as "my-team", unchanged.
#   3. The alias is bound to the team's own immutable id (config.json's
#      "team_id", minted once at creation, never touched by a rename), not
#      just the folder name -- checked against the CURRENT config.json in
#      that folder before ever being used. A folder renamed away and a new
#      team created under the same name cannot inherit a stale alias that
#      was minted for whatever used to live there.
#   4. A real folder always wins. If teams/<shown-name>/ exists, the alias
#      is not read back, even if that folder appears AFTER the alias was
#      written -- a message must never be routed by a stale alias into
#      what is now someone else's team.
#
# One flat index, not one file per team: teams/.aliases, lines of
#   my-team\t<team id>\t<shown name>
#   my-team-unfollowable\t\t<name that failed rule 2, for display only>
# No I/O at all for the fast path (the file does not exist, which is every
# never-connected or not-yet-renamed team): one `[ -f ]`. Not even a
# SUBSHELL in that path -- every function here returns through a global
# variable, never stdout/$(...), so sourcing and using this file costs no
# more forks than the script already pays on the ordinary path; a $(...)
# fork is exactly the cost Windows callers feel most.

[ -n "${_AGMSG_TEAM_ALIAS_SH:-}" ] && return 0
_AGMSG_TEAM_ALIAS_SH=1

# The only local team name this ever touches. Not configurable: a name
# that "follows" by policy elsewhere (join.sh, connect --into) would still
# need to come through here, and this file is the one place the rule is
# enforced, so widening it later is one constant, not a new code path.
_AGMSG_TEAM_ALIAS_SOURCE_TEAM="my-team"
_AGMSG_TEAM_ALIAS_UNFOLLOWABLE_KEY="my-team-unfollowable"

# Sets _AGMSG_TEAM_ALIAS_TEAMS_DIR. Parameter expansion only, no subshell.
_agmsg_team_alias_teams_dir() {
  _AGMSG_TEAM_ALIAS_TEAMS_DIR="${BASH_SOURCE[0]%/*}/../../teams"
}

# Sets _AGMSG_TEAM_ALIAS_CURRENT_ID to the source team's OWN current
# config.json's "team_id", or "" when it cannot be read. `$(<file)` is a
# bash builtin read (no external `cat`); the regex match is `[[ =~ ]]`, a
# builtin too -- still a subshell for the command substitution, so this is
# only ever called once an alias is already on file (the rare path), never
# on the fast "no .aliases" path.
_agmsg_team_alias_current_team_id() {
  _AGMSG_TEAM_ALIAS_CURRENT_ID=""
  local cfg="$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$_AGMSG_TEAM_ALIAS_SOURCE_TEAM/config.json" content
  [ -r "$cfg" ] || return 0
  content="$(<"$cfg")" 2>/dev/null || return 0
  if [[ "$content" =~ \"team_id\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]; then
    _AGMSG_TEAM_ALIAS_CURRENT_ID="${BASH_REMATCH[1]}"
  fi
}

# Sets _AGMSG_TEAM_ALIAS_SHOWN / _AGMSG_TEAM_ALIAS_RECORDED_ID (the alias
# row) and _AGMSG_TEAM_ALIAS_UNFOLLOWABLE_NAME (the other row), each "" when
# its row is absent. The caller has already checked the index file exists.
# Pure builtins: one `while read` over a file that in practice holds at
# most two lines.
_agmsg_team_alias_read_line() {
  _AGMSG_TEAM_ALIAS_SHOWN=""
  _AGMSG_TEAM_ALIAS_RECORDED_ID=""
  _AGMSG_TEAM_ALIAS_UNFOLLOWABLE_NAME=""
  local k id v
  while IFS=$'\t' read -r k id v || [ -n "$k" ]; do
    case "$k" in
      "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM") _AGMSG_TEAM_ALIAS_RECORDED_ID="$id"; _AGMSG_TEAM_ALIAS_SHOWN="$v" ;;
      "$_AGMSG_TEAM_ALIAS_UNFOLLOWABLE_KEY") _AGMSG_TEAM_ALIAS_UNFOLLOWABLE_NAME="$v" ;;
    esac
  done < "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases"
}

# Sets _AGMSG_TEAM_ALIAS_EFFECTIVE to the shown name currently in effect
# for the source team (rules 3 and 4 both checked), or "" when there is
# none -- no alias row, a stale id, or a real folder hiding it.
_agmsg_team_alias_effective() {
  _AGMSG_TEAM_ALIAS_EFFECTIVE=""
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 0
  _agmsg_team_alias_read_line
  [ -n "$_AGMSG_TEAM_ALIAS_SHOWN" ] || return 0
  _agmsg_team_alias_current_team_id
  [ -n "$_AGMSG_TEAM_ALIAS_CURRENT_ID" ] && [ "$_AGMSG_TEAM_ALIAS_CURRENT_ID" = "$_AGMSG_TEAM_ALIAS_RECORDED_ID" ] || return 0
  [ -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$_AGMSG_TEAM_ALIAS_SHOWN" ] && return 0
  _AGMSG_TEAM_ALIAS_EFFECTIVE="$_AGMSG_TEAM_ALIAS_SHOWN"
}

# agmsg_team_display_name <local-team> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the shown name in effect for a local team, or the team's own name
# otherwise (every team but "my-team"; no alias on file; a stale id; or a
# real folder currently hiding it).
agmsg_team_display_name() {
  local team="$1"
  _AGMSG_TEAM_ALIAS_RESULT="$team"
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 0
  _agmsg_team_alias_teams_dir
  _agmsg_team_alias_effective
  [ -n "$_AGMSG_TEAM_ALIAS_EFFECTIVE" ] && _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_EFFECTIVE"
  return 0
}

# agmsg_team_resolve_alias_to_dir <name> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the local directory to actually use for an argv team selector that might
# be a SHOWN name (the cloud's name) rather than the local registry
# directory. Unchanged (set to <name> itself) when it already names a real
# team dir (rule 4, checked FIRST: a real folder is never shadowed by an
# alias), or when no EFFECTIVE alias maps to it -- so every existing
# caller that never gained an alias keeps working exactly as before, with
# no new process and, in that ordinary case, no file read either.
agmsg_team_resolve_alias_to_dir() {
  local name="$1"
  _AGMSG_TEAM_ALIAS_RESULT="$name"
  _agmsg_team_alias_teams_dir
  [ -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$name" ] && return 0
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 0
  _agmsg_team_alias_effective
  if [ -n "$_AGMSG_TEAM_ALIAS_EFFECTIVE" ] && [ "$_AGMSG_TEAM_ALIAS_EFFECTIVE" = "$name" ]; then
    _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_SOURCE_TEAM"
  fi
}

# agmsg_team_alias_shadowed <local-team> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the recorded shown name and returns 0 only when rule 4 is currently
# hiding an otherwise-valid (current id, right shape) alias behind a real
# folder. Returns 1 otherwise. For status text only.
agmsg_team_alias_shadowed() {
  local team="$1"
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 1
  _agmsg_team_alias_teams_dir
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 1
  _agmsg_team_alias_read_line
  [ -n "$_AGMSG_TEAM_ALIAS_SHOWN" ] || return 1
  _agmsg_team_alias_current_team_id
  [ -n "$_AGMSG_TEAM_ALIAS_CURRENT_ID" ] && [ "$_AGMSG_TEAM_ALIAS_CURRENT_ID" = "$_AGMSG_TEAM_ALIAS_RECORDED_ID" ] || return 1
  [ -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$_AGMSG_TEAM_ALIAS_SHOWN" ] || return 1
  _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_SHOWN"
  return 0
}

# agmsg_team_alias_unfollowable <local-team> -- sets _AGMSG_TEAM_ALIAS_RESULT
# to the server's current name and returns 0 only when that name failed
# rule 2's shape check (so it was never written as a usable alias).
# Returns 1 when there is no such note. For status text only.
agmsg_team_alias_unfollowable() {
  local team="$1"
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 1
  _agmsg_team_alias_teams_dir
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 1
  _agmsg_team_alias_read_line
  [ -n "$_AGMSG_TEAM_ALIAS_UNFOLLOWABLE_NAME" ] || return 1
  _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_UNFOLLOWABLE_NAME"
  return 0
}
