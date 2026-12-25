#!/usr/bin/env bash
# seat-self-repair.sh — a seat that has proved it is itself makes its own team
# state consistent, unasked, and says in one line what it fixed.
#
#   agmsg_seat_self_repair <team> <agent> <type> <project> <session_id>
#
# The caller has already proved that this session is <agent>@<team>: the
# self-naming action hook (its pane carries the seat's label and the placement
# record points at it), or a hook that resolved the seat from this session's own
# id or own pane. Nothing here writes for another session, takes over a seat
# another live session holds, or creates, removes or renames a member.
#
# In order, each through the one writer that already owns the fact:
#   1. registration  the member exists in the roster but has no registration at
#                    all on this machine: join.sh's existing-member branch
#                    appends {type, project} to the same member_id (no new
#                    member, no member_joined). A roster rebuilt from the server
#                    brings members back with none. A member registered anywhere
#                    on this machine, of any type, is left alone: acting as it
#                    from another project or another CLI proves nothing about
#                    being that seat here. One deliberate exception, on a Claude
#                    Code remote (Duet) container only: actas-claim registers a
#                    restored claude-code member at the new project path
#                    (agmsg_duet_reregister in lib/duet-life.sh), because there
#                    the container is the one agent and only its path changed.
#   2. project hook  this install delivers to the project through agmsgd (no
#                    other mode chosen) and the type's own session hook is
#                    missing: delivery.sh set installs it, the same call
#                    `agmsg delivery agmsgd` makes, without recording a choice.
#   3. the type's own state, from scripts/drivers/types/<type>/_seat-repair.sh
#                    (agmsg_type_seat_repair): Claude Code records this session
#                    as the seat's destination; Grok writes its session witness.
#
# COST is the condition. Once all three were found consistent, a stamp is left
# (run/seat-ok.<team>__<agent>); while the team's config.json and the seat's
# record are not newer than it, the whole check is two builtin -nt tests and the
# type's own cheap check. Anything that changes the roster or the record makes
# the next call look again.
#
# Never fails the caller: every path returns 0, after at most one line per fix
# on stderr.

[ -n "${_AGMSG_SEAT_SELF_REPAIR_SH:-}" ] && return 0
_AGMSG_SEAT_SELF_REPAIR_SH=1

_agmsg_seat_repair_stamp_path() {   # <team> <agent>
  printf '%s/run/seat-ok.%s__%s' "${SKILL_DIR:-}" "${1//[^A-Za-z0-9._-]/_}" "${2//[^A-Za-z0-9._-]/_}"
}

# Does <team>'s roster know <agent> at all? (A name it does not know is never
# created here.)
_agmsg_seat_repair_member_exists() {   # <team> <agent>
  local cfg="${SKILL_DIR:-}/teams/$1/config.json" cfg_sql agent_sql
  [ -f "$cfg" ] || return 1
  cfg_sql="$(agmsg_sql_readfile_path "$cfg")"
  agent_sql="$(printf '%s' "$2" | LC_ALL=C sed "s/'/''/g")"
  [ "$(agmsg_sqlite_mem "SELECT json_type(CAST(readfile('$cfg_sql') AS TEXT), '\$.agents.' || json_quote('$agent_sql'));" 2>/dev/null)" = object ]
}

# Is <agent> registered for <type> in <project> (any spelling of it) in <team>?
_agmsg_seat_repair_registered_here() {   # <team> <agent> <type> <project>
  local t a
  while IFS=$'\t' read -r t a; do
    [ "$t" = "$1" ] && [ "$a" = "$2" ] && return 0
  done < <(bash "${SKILL_DIR:-}/scripts/identities.sh" "$4" "$3" 2>/dev/null || true)
  return 1
}

# How many registrations, of any type, does <agent> have in <team>'s roster on
# this machine? Prints the count, or nothing when the roster cannot be read.
_agmsg_seat_repair_registrations() {   # <team> <agent>
  local cfg="${SKILL_DIR:-}/teams/$1/config.json" cfg_sql agent_sql
  [ -f "$cfg" ] || return 0
  cfg_sql="$(agmsg_sql_readfile_path "$cfg")"
  agent_sql="$(printf '%s' "$2" | LC_ALL=C sed "s/'/''/g")"
  agmsg_sqlite_mem "SELECT count(*) FROM json_each(json_extract(CAST(readfile('$cfg_sql') AS TEXT), '\$.agents.' || json_quote('$agent_sql') || '.registrations'));" 2>/dev/null
}

agmsg_seat_self_repair() {
  local team="${1:-}" agent="${2:-}" type="${3:-}" project="${4:-}" sid="${5:-}"
  [ -n "$team" ] && [ -n "$agent" ] && [ -n "$type" ] && [ -n "$project" ] || return 0
  [ -z "${_AGMSG_SEAT_SELF_REPAIRING:-}" ] || return 0
  local _AGMSG_SEAT_SELF_REPAIRING=1
  local stamp cfg rec
  stamp="$(_agmsg_seat_repair_stamp_path "$team" "$agent")"
  cfg="${SKILL_DIR:-}/teams/$team/config.json"
  if declare -F _agmsg_role_session_path_into >/dev/null 2>&1; then
    _agmsg_role_session_path_into "$team" "$agent"
    rec="$_AGMSG_ROLE_SESSION_PATH"
  else
    rec=""
  fi

  # The type's own check runs every time (it is cheap where it is fine: the
  # destination's two field reads, or one file test for a Grok witness); the
  # roster and the project hook are looked at again only after they could have
  # changed.
  local plug hookfile=""
  plug="${SKILL_DIR:-}/scripts/drivers/types/$type/_seat-repair.sh"
  # The stamp holds the project hook file it found in place, if any; that file
  # going away or changing sends this call back to the full check too.
  [ -f "$stamp" ] && IFS= read -r hookfile < "$stamp" 2>/dev/null || true
  if [ -f "$stamp" ] && [ ! "$cfg" -nt "$stamp" ] && { [ -z "$rec" ] || [ ! "$rec" -nt "$stamp" ]; } \
     && { [ -z "$hookfile" ] || { [ -f "$hookfile" ] && [ ! "$hookfile" -nt "$stamp" ]; }; }; then
    if [ -f "$plug" ]; then
      # shellcheck disable=SC1090
      if . "$plug" 2>/dev/null && declare -F agmsg_type_seat_repair >/dev/null 2>&1; then
        # A type state that could not be put right drops the stamp, so the next
        # action looks at everything again. Never a failure of the caller.
        agmsg_type_seat_repair "$team" "$agent" "$project" "$sid" || rm -f "$stamp" 2>/dev/null || true
      fi
    fi
    return 0
  fi

  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/sqlpath.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/sqlite-crlf.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/daemon-state.sh" 2>/dev/null || return 0
  local consistent=1 regs

  # 1. registration
  regs="$(_agmsg_seat_repair_registrations "$team" "$agent")"
  if [ "$regs" = 0 ]; then
    if _agmsg_seat_repair_member_exists "$team" "$agent"; then
      if bash "${SKILL_DIR:-}/scripts/join.sh" "$team" "$agent" "$type" "$project" >/dev/null 2>&1 \
         && [ "$(_agmsg_seat_repair_registrations "$team" "$agent")" != 0 ]; then
        echo "agmsg: $agent@$team had no registration on this machine; registered it as $type for this project" >&2
      else
        echo "agmsg: $agent@$team has no registration on this machine, and registering it failed; run: $(_agmsg_shq_simple "${SKILL_DIR:-}/scripts/join.sh") $team $agent $type $(_agmsg_shq_simple "$project")" >&2
        consistent=0
      fi
    else
      # Not a member of this team at all: nothing here invents one.
      consistent=0
    fi
  elif [ -z "$regs" ]; then
    consistent=0
  fi

  # Steps 2 and 3 are this seat's own state as <type> in <project>: only when it
  # is registered so. A session acting as a seat of another type or project
  # installs nothing and records nothing.
  if [ "$consistent" = 1 ] && ! _agmsg_seat_repair_registered_here "$team" "$agent" "$type" "$project"; then
    return 0
  fi

  # 2. project hook, only for a project this install delivers to through agmsgd
  if [ "$consistent" = 1 ] && agmsg_type_mode_is_agmsgd "$type" "$project" 2>/dev/null; then
    if ! _agmsg_seat_repair_hook_present "$type" "$project"; then
      local mode=monitor
      [ "$type" = grok-build ] && mode=agmsgd
      if bash "${SKILL_DIR:-}/scripts/delivery.sh" set "$mode" "$type" "$project" >/dev/null 2>&1 \
         && _agmsg_seat_repair_hook_present "$type" "$project"; then
        echo "agmsg: this project had no $type session hook for agmsgd; installed it (next session start records this seat by itself)" >&2
      else
        echo "agmsg: this project has no $type session hook for agmsgd, and installing it failed; run: agmsg delivery agmsgd --type $type --project $(_agmsg_shq_simple "$project")" >&2
        consistent=0
      fi
    fi
  fi

  # 3. the type's own state
  if [ "$consistent" = 1 ] && [ -f "$plug" ]; then
    # shellcheck disable=SC1090
    if . "$plug" 2>/dev/null && declare -F agmsg_type_seat_repair >/dev/null 2>&1; then
      agmsg_type_seat_repair "$team" "$agent" "$project" "$sid" || consistent=0
    fi
  fi

  if [ "$consistent" = 1 ]; then
    # The hook file to watch, for a project on agmsgd whose hook was found or
    # installed above (none for other projects or for types without one).
    local watch=""
    if agmsg_type_mode_is_agmsgd "$type" "$project" 2>/dev/null; then
      watch="$(_agmsg_seat_repair_hook_file "$type" "$project")"
    fi
    printf '%s\n' "$watch" > "$stamp" 2>/dev/null || true
  fi
  return 0
}

# The project file that carries <type>'s agmsgd session hook, when it is one
# file in the project; empty otherwise.
_agmsg_seat_repair_hook_file() {   # <type> <project>
  local rel=""
  case "$1" in
    # agmsgd mode's own hooks file, not the rule file the manifest names.
    grok-build) printf '%s' "$2/.grok/hooks/agmsg.json"; return 0 ;;
    claude-code|codex)
      # shellcheck disable=SC1091
      declare -F agmsg_type_get >/dev/null 2>&1 || . "${SKILL_DIR:-}/scripts/lib/type-registry.sh" 2>/dev/null || return 0
      rel="$(agmsg_type_get "$1" hooks_file 2>/dev/null || true)"
      case "$rel" in ''|/*|*..*) return 0 ;; esac
      printf '%s' "$2/$rel"
      ;;
  esac
}

# Is the type's own agmsgd session hook installed for <project>? Read from the
# same status the delivery plug reports: Claude Code's and Codex's JSON hooks
# carry a SessionStart entry of this install; Grok's agmsgd mode has its own
# .grok/hooks file. A type with no hook of its own (rule-file types) has nothing
# to install and counts as present.
_agmsg_seat_repair_hook_present() {   # <type> <project>
  local type="$1" project="$2" first
  case "$type" in
    claude-code|codex) ;;
    grok-build)
      grep -qF "${SKILL_DIR:-}/scripts/internal/grok-session-start.sh" "$project/.grok/hooks/agmsg.json" 2>/dev/null
      return $?
      ;;
    *) return 0 ;;
  esac
  first="$(bash "${SKILL_DIR:-}/scripts/delivery.sh" status "$type" "$project" 2>/dev/null | head -2)"
  case "$first" in
    *"no SessionStart hook"*|"mode: off"*) return 1 ;;
  esac
  return 0
}

_agmsg_shq_simple() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# The seat whose record names this session's own pane, for a hook that could
# not resolve the seat from the registrations (a member pulled back with none).
# Prints "<team>\t<agent>" only when exactly one record of <type> for <project>
# names this pane and the pane carries that seat's label; otherwise nothing.
agmsg_seat_from_own_pane() {   # <type> <project>
  local type="$1" project="$2" here terminal id ref f t a match="" n=0 canon
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/terminal-registry.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/role-session.sh" 2>/dev/null || return 0
  # shellcheck disable=SC1091
  . "${SKILL_DIR:-}/scripts/lib/resolve-project.sh" 2>/dev/null || return 0
  here="$(agmsg_terminal_self_env 2>/dev/null || true)"
  case "$here" in ''|unknown:*) return 0 ;; esac
  terminal="${here%%	*}"; here="${here#*	}"; id="${here%%	*}"
  ref="$(agmsg_terminal_ref "$terminal" "$id" 2>/dev/null || true)"
  [ -n "$ref" ] || return 0
  canon="$(agmsg_canonical_path "$project" 2>/dev/null || printf '%s' "$project")"
  for f in "${SKILL_DIR:-}"/run/role-session.*; do
    [ -f "$f" ] || continue
    [ "$(_agmsg_role_session_field "$f" type)" = "$type" ] || continue
    [ "$(_agmsg_role_session_field "$f" named_ref)" = "$ref" ] || continue
    [ "$(agmsg_canonical_path "$(_agmsg_role_session_field "$f" project)" 2>/dev/null)" = "$canon" ] || continue
    t="$(_agmsg_role_session_field "$f" team)"; a="$(_agmsg_role_session_field "$f" agent)"
    [ -n "$t" ] && [ -n "$a" ] || continue
    n=$((n + 1)); match="$t	$a"
  done
  [ "$n" -eq 1 ] || return 0
  t="${match%%	*}"; a="${match#*	}"
  agmsg_terminal_load "$terminal" >/dev/null 2>&1 || return 0
  declare -F terminal_label_of >/dev/null 2>&1 || return 0
  [ "$(terminal_label_of "$id" 2>/dev/null)" = "$t:$a" ] || return 0
  printf '%s\n' "$match"
}

# The type of the CLI this session runs in, from the session's own environment;
# empty when it is not one of the CLIs that repair themselves here.
agmsg_seat_repair_session_type() {
  if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then echo claude-code
  elif [ -n "${GROK_SESSION_ID:-}" ]; then echo grok-build
  elif [ -n "${CODEX_THREAD_ID:-}" ]; then echo codex
  fi
}
