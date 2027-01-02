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
# Two rules, enforced here so every reader agrees, and the one writer
# (scripts/internal/remote-sync.mjs's followRemoteTeamName -- see there,
# this file has no writer of its own: one writer means one file can never
# see two half-written lines race each other):
#
#   1. ONLY "my-team" (agmsg's own default fresh-team name) ever follows.
#      Any other local team name was chosen on purpose -- a rename done
#      here, or a pull that landed as e.g. "agmsg-cloud" because a local
#      "agmsg" already existed -- and keeps it, unconditionally, not even
#      its shown name changes.
#   2. A real folder always wins. If teams/<shown-name>/ exists, the alias
#      is not read back, even if that folder appears AFTER the alias was
#      written -- a message must never be routed by a stale alias into
#      what is now someone else's team.
#
# One flat index, not one file per team: teams/.aliases, lines of
#   my-team\t<shown name>
# No I/O at all for the fast path (the file does not exist, which is every
# never-connected or not-yet-renamed team): one `[ -f ]`. Not even a
# SUBSHELL in any path -- every function here returns through a global
# variable, never stdout/$(...), so sourcing and using this file costs no
# more forks than the script already pays; a $(...) fork is exactly the
# cost Windows callers feel most, and a reader calling this once per
# message would otherwise pay it every time.

[ -n "${_AGMSG_TEAM_ALIAS_SH:-}" ] && return 0
_AGMSG_TEAM_ALIAS_SH=1

# The only local team name this ever touches. Not configurable: a name
# that "follows" by policy elsewhere (join.sh, connect --into) would still
# need to come through here, and this file is the one place the rule is
# enforced, so widening it later is one constant, not a new code path.
_AGMSG_TEAM_ALIAS_SOURCE_TEAM="my-team"

# Sets _AGMSG_TEAM_ALIAS_TEAMS_DIR. Parameter expansion only, no subshell.
_agmsg_team_alias_teams_dir() {
  _AGMSG_TEAM_ALIAS_TEAMS_DIR="${BASH_SOURCE[0]%/*}/../../teams"
}

# Sets _AGMSG_TEAM_ALIAS_SHOWN to the recorded shown name for the source
# team, or "" when there is none -- the caller has already checked the
# index file exists, so this is always at least one real read, never a
# wasted one. Pure builtins: one `while read` over a file that in practice
# holds at most one line.
_agmsg_team_alias_read_line() {
  _AGMSG_TEAM_ALIAS_SHOWN=""
  local k v
  while IFS=$'\t' read -r k v || [ -n "$k" ]; do
    if [ "$k" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ]; then
      _AGMSG_TEAM_ALIAS_SHOWN="$v"
      return 0
    fi
  done < "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases"
}

# agmsg_team_display_name <local-team> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the shown name for a local team, or the team's own name for every team
# but "my-team", or when no alias is on file, or when a real folder under
# the recorded shown name now exists (rule 2: that folder wins, and
# showing the stale alias would mislead about which team messages go to).
agmsg_team_display_name() {
  local team="$1"
  _AGMSG_TEAM_ALIAS_RESULT="$team"
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 0
  _agmsg_team_alias_teams_dir
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 0
  _agmsg_team_alias_read_line
  if [ -n "$_AGMSG_TEAM_ALIAS_SHOWN" ] && [ ! -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$_AGMSG_TEAM_ALIAS_SHOWN" ]; then
    _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_SHOWN"
  fi
}

# agmsg_team_resolve_alias_to_dir <name> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the local directory to actually use for an argv team selector that might
# be a SHOWN name (the cloud's name) rather than the local registry
# directory. Unchanged (set to <name> itself) when it already names a real
# team dir (rule 2, checked FIRST: a real folder is never shadowed by an
# alias), or when no alias maps to it, or when .aliases does not exist at
# all -- so every existing caller that never gained an alias keeps working
# exactly as before, with no new process and, in that ordinary case, no
# file read either.
agmsg_team_resolve_alias_to_dir() {
  local name="$1"
  _AGMSG_TEAM_ALIAS_RESULT="$name"
  _agmsg_team_alias_teams_dir
  [ -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$name" ] && return 0
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 0
  _agmsg_team_alias_read_line
  if [ -n "$_AGMSG_TEAM_ALIAS_SHOWN" ] && [ "$_AGMSG_TEAM_ALIAS_SHOWN" = "$name" ]; then
    _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_SOURCE_TEAM"
  fi
}

# agmsg_team_alias_shadowed <local-team> -- sets _AGMSG_TEAM_ALIAS_RESULT to
# the recorded shown name and returns 0 only when rule 2 is currently
# hiding it (a real folder under that name exists, so the alias is on file
# but not used). Returns 1 otherwise -- no alias recorded, or the alias is
# in effect. For status text only; nothing else needs to tell these two
# cases apart.
agmsg_team_alias_shadowed() {
  local team="$1"
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 1
  _agmsg_team_alias_teams_dir
  [ -f "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/.aliases" ] || return 1
  _agmsg_team_alias_read_line
  [ -n "$_AGMSG_TEAM_ALIAS_SHOWN" ] || return 1
  [ -d "$_AGMSG_TEAM_ALIAS_TEAMS_DIR/$_AGMSG_TEAM_ALIAS_SHOWN" ] || return 1
  _AGMSG_TEAM_ALIAS_RESULT="$_AGMSG_TEAM_ALIAS_SHOWN"
  return 0
}
