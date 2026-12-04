# Automatic backup of this install on a Claude Duet container (terminal
# claude-code-remote). /root is wiped on a rebuild; /mnt/project-files is not.
# Every function here is a no-op on any other terminal: the gate is the
# install-level record run/install-terminal, read with `read` (no process).
#
# Sourced. Needs SKILL_DIR or an explicit <skill_dir> argument.

# The one place that says where the copy lives. A per-agent layout, if one is
# needed, changes only this function.
agmsg_duet_backup_root() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}"
  if [ -n "${AGMSG_DUET_BACKUP_ROOT:-}" ]; then
    printf '%s\n' "$AGMSG_DUET_BACKUP_ROOT"
    return 0
  fi
  printf '/mnt/project-files/.agmsg/%s\n' "${sd##*/}"
}

# 0 when run/install-terminal records claude-code-remote.
agmsg_duet_terminal_active() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" t=""
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ]
}

# One backup, at the end of a command that changed what identifies this
# machine or its teams. A failure is one line on stderr; the caller's own
# status is never changed.
agmsg_duet_backup_after() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" root script err
  agmsg_duet_terminal_active "$sd" || return 0
  sd="$(cd "$sd" 2>/dev/null && pwd)" || return 0   # a path with .. in it names no install
  script="$sd/scripts/drivers/terminals/claude-code-remote/autobackup.sh"
  [ -f "$script" ] || return 0
  root="$(agmsg_duet_backup_root "$sd")"
  if ! err="$(SKILL_DIR="$sd" bash "$script" backup "$root" 2>&1 >/dev/null)"; then
    printf 'agmsg: could not back up this install to %s: %s; a rebuild now would lose what changed since the last backup\n' \
      "$root" "$(printf '%s' "$err" | tail -n 1)" >&2
  fi
  return 0
}

# Run a command, then back up when it succeeded. Off Duet the command runs
# as it is, with no subshell. On Duet it runs in a subshell, so its own
# `exit` and traps stay its own and the status is passed through.
agmsg_duet_run_then_backup() {   # <skill_dir> <command...>
  local sd="$1" rc e=0
  shift
  if ! agmsg_duet_terminal_active "$sd"; then
    "$@"
    return $?
  fi
  case $- in *e*) e=1 ;; esac
  set +e
  ( [ "$e" = 1 ] && set -e; "$@" )
  rc=$?
  [ "$e" = 1 ] && set -e
  [ "$rc" -eq 0 ] && agmsg_duet_backup_after "$sd"
  return "$rc"
}
