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
# Two rules, enforced here so every writer and every reader agrees:
#
#   1. ONLY "my-team" (agmsg's own default fresh-team name) ever follows.
#      Any other local team name was chosen on purpose -- a rename done
#      here, or a pull that landed as e.g. "agmsg-cloud" because a local
#      "agmsg" already existed -- and keeps it, unconditionally, not even
#      its shown name changes.
#   2. A real folder always wins. If teams/<shown-name>/ exists, the alias
#      is neither written nor read back, even if that folder appears AFTER
#      the alias was -- a message must never be routed by a stale alias
#      into what is now someone else's team.
#
# One flat index, not one file per team: teams/.aliases, lines of
#   my-team\t<shown name>
# Read and written with plain bash builtins only (a `while read` loop, no
# grep/awk/sed) so resolving or showing the alias spawns ZERO processes
# beyond what the caller already pays for sourcing this file.

[ -n "${_AGMSG_TEAM_ALIAS_SH:-}" ] && return 0
_AGMSG_TEAM_ALIAS_SH=1

if ! declare -F agmsg_validate_team_name >/dev/null 2>&1; then
  # shellcheck disable=SC1091
  source "${BASH_SOURCE[0]%/*}/validate.sh"
fi
if ! declare -F agmsg_lock_acquire >/dev/null 2>&1; then
  # shellcheck disable=SC1091
  source "${BASH_SOURCE[0]%/*}/registry-lock.sh"
fi

# The only local team name this ever touches. Not configurable: a name
# that "follows" by policy elsewhere (join.sh, connect --into) would still
# need to come through here, and this file is the one place both rules are
# enforced, so widening it later is one constant, not a new code path.
_AGMSG_TEAM_ALIAS_SOURCE_TEAM="my-team"

_agmsg_team_alias_teams_dir() {
  printf '%s\n' "${BASH_SOURCE[0]%/*}/../../teams"
}

_agmsg_team_alias_file() {
  printf '%s/.aliases' "$(_agmsg_team_alias_teams_dir)"
}

# _agmsg_team_alias_read_line -- prints the current shown name for the
# source team, or nothing when there is none. Pure builtin: one `while
# read` over a file that in practice holds at most one line. Bash 3.2
# compatible on purpose (no `local -n`/nameref): the caller captures the
# one line with $(...), the same pattern every other helper in this file
# already uses.
_agmsg_team_alias_read_line() {
  local file k v
  file="$(_agmsg_team_alias_file)"
  [ -f "$file" ] || return 0
  while IFS=$'\t' read -r k v || [ -n "$k" ]; do
    if [ "$k" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ]; then
      printf '%s\n' "$v"
      return 0
    fi
  done < "$file"
}

# agmsg_team_display_name <local-team> -- the shown name for a local team, or
# the team's own name for every team but "my-team", or when a real folder
# under the recorded shown name now exists (rule 2: that folder wins, and
# showing the stale alias would mislead about which team messages go to).
agmsg_team_display_name() {
  local team="$1" shown teams_dir
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || { printf '%s\n' "$team"; return 0; }
  shown="$(_agmsg_team_alias_read_line)"
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  if [ -n "$shown" ] && [ ! -d "$teams_dir/$shown" ]; then
    printf '%s\n' "$shown"
  else
    printf '%s\n' "$team"
  fi
}

# agmsg_team_resolve_alias_to_dir <name> -- given an argv team selector that
# might be a SHOWN name (the cloud's name) rather than the local registry
# directory, return the local directory to actually use. Falls through to
# the name unchanged when it already names a real team dir (rule 2, checked
# FIRST: a real folder is never shadowed by an alias), or when no alias
# maps to it -- so every existing caller that never gained an alias keeps
# working exactly as before, with no new process.
agmsg_team_resolve_alias_to_dir() {
  local name="$1" teams_dir shown
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  if [ -d "$teams_dir/$name" ]; then
    printf '%s\n' "$name"
    return 0
  fi
  shown="$(_agmsg_team_alias_read_line)"
  if [ -n "$shown" ] && [ "$shown" = "$name" ]; then
    printf '%s\n' "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM"
  else
    printf '%s\n' "$name"
  fi
}

# agmsg_team_alias_shadowed <local-team> -- prints the recorded shown name
# and returns 0 only when rule 2 is currently hiding it (a real folder under
# that name exists, so the alias is on file but not used). Empty stdout and
# return 1 otherwise -- no alias recorded, or the alias is in effect. For
# status text only; nothing else needs to tell these two apart.
agmsg_team_alias_shadowed() {
  local team="$1" shown teams_dir
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 1
  shown="$(_agmsg_team_alias_read_line)"
  [ -n "$shown" ] || return 1
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  [ -d "$teams_dir/$shown" ] || return 1
  printf '%s\n' "$shown"
  return 0
}

# agmsg_team_alias_set <local-team> <shown-name> -- record or update the
# shown name for the default fresh team. Called by the sync engine when a
# connected team's server-side name differs from what's already on file;
# rate-limiting (how often this runs) is the engine's own job, this just
# does one correct, rule-checked write. A no-op, not an error, when:
#   - <local-team> is anything but "my-team" (rule 1);
#   - teams/<shown-name>/ already exists as a real folder (rule 2).
agmsg_team_alias_set() {
  local team="$1" shown="$2" teams_dir file tmp
  agmsg_validate_team_name "$team" || return 1
  agmsg_validate_team_name "$shown" || return 1
  [ "$team" = "$_AGMSG_TEAM_ALIAS_SOURCE_TEAM" ] || return 0
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  [ -d "$teams_dir/$shown" ] && return 0
  mkdir -p "$teams_dir"
  file="$(_agmsg_team_alias_file)"
  agmsg_lock_acquire "$teams_dir/$team" || return 1
  tmp="$file.tmp.$$"
  : > "$tmp"
  if [ -f "$file" ]; then
    local k v
    while IFS=$'\t' read -r k v || [ -n "$k" ]; do
      [ "$k" = "$team" ] && continue
      printf '%s\t%s\n' "$k" "$v" >> "$tmp"
    done < "$file"
  fi
  printf '%s\t%s\n' "$team" "$shown" >> "$tmp"
  mv "$tmp" "$file"
  agmsg_lock_release
}
