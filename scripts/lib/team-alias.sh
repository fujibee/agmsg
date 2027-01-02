#!/usr/bin/env bash
# team-alias.sh -- a second, display name for a local team, set when a
# connected team's name on the server differs from the local registry
# directory (teams/<name>/).
#
# The registry directory never moves for this: rename-team.sh's move+lock
# stays the only thing that renames teams/<name>/ itself. This file only
# lets OTHER commands resolve and show the server's name without touching
# the directory, store, agmsgd registration, hooks, or anything else that
# still says the old name on disk.
#
# One flat index, not one file per team: teams/.aliases, lines of
#   <local team dir>\t<shown name>
# A caller wanting the shown name for a known local team greps its own line
# (no scan of teams/ itself); a caller wanting to resolve an argv name that
# might BE a shown name greps the second column. Both are a single grep over
# one small file -- no sqlite, no new process beyond the grep already paid
# for import of this file's own sourcing.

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

_agmsg_team_alias_teams_dir() {
  printf '%s\n' "${BASH_SOURCE[0]%/*}/../../teams"
}

_agmsg_team_alias_file() {
  printf '%s/.aliases' "$(_agmsg_team_alias_teams_dir)"
}

# agmsg_team_display_name <local-team> -- the shown name for a local team, or
# the team's own name when it has no alias line (the ordinary case: one stat
# if .aliases doesn't exist yet, one grep otherwise).
agmsg_team_display_name() {
  local team="$1" file line
  file="$(_agmsg_team_alias_file)"
  [ -f "$file" ] || { printf '%s\n' "$team"; return 0; }
  line="$(grep -F -m1 "$(printf '%s\t' "$team")" "$file" 2>/dev/null || true)"
  if [ -n "$line" ]; then
    printf '%s\n' "${line#*$'\t'}"
  else
    printf '%s\n' "$team"
  fi
}

# agmsg_team_resolve_alias_to_dir <name> -- given an argv team selector that
# might be a SHOWN name (the cloud's name) rather than the local registry
# directory, return the local directory to actually use. Falls through to
# the name unchanged when it already names a real team dir, or when no
# alias maps to it -- so every existing caller that never gained an alias
# keeps working exactly as before, with one extra file check.
agmsg_team_resolve_alias_to_dir() {
  local name="$1" teams_dir file line
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  # Already a real team directory: nothing to resolve. Checked first so a
  # team that happens to also be some OTHER team's shown name is never
  # redirected away from itself.
  if [ -d "$teams_dir/$name" ]; then
    printf '%s\n' "$name"
    return 0
  fi
  file="$(_agmsg_team_alias_file)"
  [ -f "$file" ] || { printf '%s\n' "$name"; return 0; }
  line="$(grep -F -m1 "$(printf '\t%s' "$name")" "$file" 2>/dev/null || true)"
  if [ -n "$line" ] && [ "${line#*$'\t'}" = "$name" ]; then
    printf '%s\n' "${line%%$'\t'*}"
  else
    printf '%s\n' "$name"
  fi
}

# agmsg_team_alias_set <local-team> <shown-name> -- record or update the
# shown name for a local team. Called by the sync engine when a connected
# team's server-side name differs from both the local directory name and
# whatever alias is already on file; rate-limiting when that runs is the
# engine's own job (this just does one correct write).
#
# Under the same per-team lock rename-team.sh uses, so this and a rename
# can never interleave into a half-written line.
agmsg_team_alias_set() {
  local team="$1" shown="$2" teams_dir file tmp
  agmsg_validate_team_name "$team" || return 1
  agmsg_validate_team_name "$shown" || return 1
  teams_dir="$(_agmsg_team_alias_teams_dir)"
  mkdir -p "$teams_dir"
  file="$(_agmsg_team_alias_file)"
  agmsg_lock_acquire "$teams_dir/$team" || return 1
  tmp="$file.tmp.$$"
  if [ -f "$file" ]; then
    grep -v -F "$(printf '%s\t' "$team")" "$file" > "$tmp" 2>/dev/null || true
  else
    : > "$tmp"
  fi
  printf '%s\t%s\n' "$team" "$shown" >> "$tmp"
  mv "$tmp" "$file"
  agmsg_lock_release
}
