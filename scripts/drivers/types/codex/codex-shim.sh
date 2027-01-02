#!/usr/bin/env bash
set -euo pipefail

# Optional Codex entrypoint shim for agmsg monitor mode.
#
# Install this as ~/.agents/bin/codex before the real Codex binary on PATH.
# In projects whose Codex delivery mode is `monitor`, interactive Codex TUI
# launches are routed through codex-monitor.sh. Everything else is passed
# through to the real Codex command unchanged.

# Resolve $0 through symlinks to its real location, POSIX-portably (no
# `readlink -f`: BSD/macOS readlink doesn't support it, only GNU's does).
# Installing this shim as a symlink -- consistent with the header comment
# below -- is a documented install method, but `dirname "$0"` alone resolves
# to the SYMLINK's directory, not the real script's. That pointed
# `$SCRIPT_DIR/../../../delivery.sh` at a nonexistent path, which
# is_monitor_project() then silently treated as "not a monitor project"
# instead of a broken install -- every Codex launch quietly bypassed the
# bridge with no signal at all. See #387.
_agmsg_resolve_self() {
  local src="$1" dir link
  while [ -L "$src" ]; do
    dir="$(cd "$(dirname "$src")" && pwd)"
    link="$(readlink "$src")"
    case "$link" in
      /*) src="$link" ;;
      *) src="$dir/$link" ;;
    esac
  done
  dir="$(cd "$(dirname "$src")" && pwd)"
  printf '%s/%s\n' "$dir" "$(basename "$src")"
}

if [ "${AGMSG_CODEX_SHIM_WRAPPER:-}" = "1" ] && [ -n "${AGMSG_CODEX_SHIM_SCRIPT_DIR:-}" ]; then
  SCRIPT_DIR="$AGMSG_CODEX_SHIM_SCRIPT_DIR"
  SELF_PATH="$AGMSG_CODEX_SHIM_SCRIPT_DIR/codex-shim.sh"
else
  SELF_PATH="$(_agmsg_resolve_self "$0")"
  SCRIPT_DIR="$(dirname "$SELF_PATH")"
fi

is_agmsg_wrapper() {
  [ -f "$1" ] && grep -q "Optional Codex entrypoint shim for agmsg monitor mode" "$1" 2>/dev/null
}

resolve_real_codex() {
  if [ -n "${AGMSG_REAL_CODEX:-}" ]; then
    printf '%s\n' "$AGMSG_REAL_CODEX"
    return 0
  fi

  local self_path shim_target path_dir candidate candidate_dir candidate_path
  self_path="$SELF_PATH"
  shim_target="${AGMSG_CODEX_SHIM_TARGET:-}"

  local old_ifs="$IFS"
  IFS=:
  for path_dir in $PATH; do
    IFS="$old_ifs"
    [ -n "$path_dir" ] || path_dir="."
    candidate="$path_dir/codex"
    if [ -x "$candidate" ]; then
      candidate_dir="$(cd "$(dirname "$candidate")" 2>/dev/null && pwd || true)"
      [ -n "$candidate_dir" ] || continue
      candidate_path="$candidate_dir/$(basename "$candidate")"
      if [ "$candidate_path" != "$self_path" ] \
        && [ "$candidate_path" != "$shim_target" ] \
        && ! is_agmsg_wrapper "$candidate_path"; then
        printf '%s\n' "$candidate_path"
        return 0
      fi
    fi
    IFS=:
  done
  IFS="$old_ifs"

  echo "agmsg codex shim: real codex not found on PATH" >&2
  return 1
}

project_from_args() {
  local project="$PWD"
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cd|--cwd|-C)
        if [ "$#" -gt 1 ]; then
          project="$2"
          shift 2
          continue
        fi
        ;;
      --cd=*|--cwd=*)
        project="${1#*=}"
        shift
        continue
        ;;
    esac
    shift
  done

  if [ -d "$project" ]; then
    (cd "$project" && pwd)
  else
    printf '%s\n' "$PWD"
  fi
}

first_non_option() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --cd|--cwd|-C)
        shift 2 || true
        ;;
      --cd=*|--cwd=*)
        shift
        ;;
      --help|--version|-h|-V)
        printf '%s\n' "$1"
        return 0
        ;;
      --*)
        shift
        ;;
      -*)
        shift
        ;;
      *)
        printf '%s\n' "$1"
        return 0
        ;;
    esac
  done
  return 1
}

is_monitor_project() {
  local project="$1"
  local delivery_script="$SCRIPT_DIR/../../../delivery.sh"
  if [ ! -f "$delivery_script" ]; then
    # A broken install (e.g. SCRIPT_DIR resolved wrong, or the skill was
    # relocated/removed underneath an existing shim) previously looked
    # identical to "this project just isn't in monitor mode" -- the shim
    # failed open with zero signal. Warn loudly instead before doing so.
    # See #387.
    echo "agmsg codex shim: cannot find delivery.sh at $delivery_script (broken install?); falling through to plain codex" >&2
    return 1
  fi
  local status
  status="$("$delivery_script" status codex "$project" 2>/dev/null || true)"
  case $'\n'"$status"$'\n' in *$'\nmode: monitor\n'*) return 0 ;; *) return 1 ;; esac
}

real_codex="$(resolve_real_codex)"

if [ "${AGMSG_CODEX_SHIM_DISABLE:-}" = "1" ] || [ "${AGMSG_CODEX_BRIDGE:-}" = "1" ]; then
  exec "$real_codex" "$@"
fi

project="$(project_from_args "$@")"
command_name="$(first_non_option "$@" || true)"

# Whether this project is in monitor mode is only asked on the paths below that
# launch a session. `delivery status` is the costliest thing this shim does (a
# few dozen processes, which Windows pays dearly for), and the subcommands that
# pass straight through to the real Codex -- `--version` included -- do not
# need its answer.

# Find the first positional argument. Stop at an unknown option: its value
# could look like a prompt and hide a subcommand that follows it.
codex_local_tui_operand() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --) return 0 ;;
      --help|-h|--version|-V) return 1 ;;
      -C|--cd|--cwd|-c|--config|-m|--model|-p|--profile|-s|--sandbox|-a|--ask-for-approval|--enable|--disable|--add-dir|--local-provider)
        [ "$#" -ge 2 ] || return 1
        shift 2 ;;
      --cd=*|--cwd=*|--config=*|--model=*|--profile=*|--sandbox=*|--ask-for-approval=*|--enable=*|--disable=*|--add-dir=*|--local-provider=*|--oss|--strict-config|--search|--no-alt-screen|--yolo|--full-auto|--dangerously-bypass-approvals-and-sandbox)
        shift ;;
      -*) return 1 ;;
      *) printf '%s\n' "$1"; return 0 ;;
    esac
  done
}

# Check the selected binary's help for the option and its subcommands.
# With pipefail, a failed help command leaves the original launch arguments intact.
codex_local_launch_support() {
  local operand="$1"
  "$real_codex" --help 2>/dev/null | AGMSG_CODEX_OPERAND="$operand" LC_ALL=C awk '
    BEGIN { operand = ENVIRON["AGMSG_CODEX_OPERAND"] }
    /^Commands:[[:space:]]*$/ { commands = 1; next }
    /^[^[:space:]]/ { commands = 0 }
    commands && /^  [a-z][a-z0-9-]*[[:space:]]/ {
      listed = 1
      if ($1 == operand) command = 1
      if (match($0, /\[aliases: [^]]+\]/)) {
        n = split(substr($0, RSTART + 10, RLENGTH - 11), aliases, /[,[:space:]]+/)
        for (i = 1; i <= n; i++) if (aliases[i] == operand) command = 1
      }
    }
    /^[[:space:]]+--no-daemon([[:space:]]|$)/ { supported = 1 }
    /^[[:space:]]+--remote([[:space:]]|$)/ { remote = 1 }
    END {
      if (!supported || !(operand == "" || operand == "resume" || (listed && !command))) exit 1
      print (remote ? "shared" : "isolated")
    }
  '
}

codex_in_windows_herdr_pane() (
  [ "${HERDR_ENV:-}" = 1 ] && agmsg_windows_bash || return 1
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/../../terminals/herdr/ops.sh" || return 1
  _herdr_bare_ok "${HERDR_PANE_ID:-}"
)

exec_windows_shared_launch() {
  local name value exclusions="${MSYS2_ARG_CONV_EXCL:-}"
  local overrides=()
  for name in HERDR_PANE_ID HERDR_BIN_PATH HERDR_ENV HERDR_TAB_ID HERDR_SOCKET_PATH HERDR_WORKSPACE_ID; do
    value="${!name:-}"
    [ -n "$value" ] || continue
    case "$value" in
      *"'"*|*'"'*|*[[:cntrl:]]*) return 1 ;;
    esac
    overrides+=("--config=shell_environment_policy.set.$name='$value'")
  done
  command -v jq >/dev/null 2>&1 || return 1
  "$real_codex" app-server daemon version 2>/dev/null |
    jq -es 'length == 1 and (.[0] | type == "object" and .status == "running")' >/dev/null 2>&1 || return 1
  if [ "$exclusions" != '*' ]; then
    exclusions="${exclusions:+$exclusions;}unix://;--config=shell_environment_policy.set.HERDR_"
  fi
  MSYS2_ARG_CONV_EXCL="$exclusions" exec "$real_codex" --remote unix:// "${overrides[@]}" "$@"
}

# Tools inherit the shared server's environment unless the client supplies
# its own pane. A failed probe must not start a shared server from this pane.
exec_plain_launch() {
  local operand support elevation
  if [ -r "$SCRIPT_DIR/../../../lib/windows-elevation.sh" ]; then
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/../../../lib/windows-elevation.sh"
    if agmsg_codex_plain_launch_allows_no_daemon "$@"; then
      if agmsg_windows_shell_elevated; then
        if codex_local_launch_support "" >/dev/null; then exec "$real_codex" --no-daemon "$@"; fi
      else
        elevation=$?
        if codex_in_windows_herdr_pane && operand="$(codex_local_tui_operand "$@")" \
            && support="$(codex_local_launch_support "$operand")"; then
          if [ "$elevation" -eq 1 ] && [ "$support" = shared ]; then
            exec_windows_shared_launch "$@" || :
          fi
          exec "$real_codex" --no-daemon "$@"
        fi
      fi
    fi
  fi
  exec "$real_codex" "$@"
}

# agmsgd owns newly launched seats while intent is on, even when the daemon
# is down. Do not start any app-server, dispatcher or bridge as a fallback.
daemon_state_lib="$SCRIPT_DIR/../../../lib/daemon-state.sh"
if [ -f "$daemon_state_lib" ]; then
  # shellcheck disable=SC1090
  source "$daemon_state_lib"
  agmsg_daemon_read_state
  # A project that chose something other than agmsgd is launched as before.
  agmsg_daemon_apply_project_choice codex "$project"
  if [ "${AGMSGD_DESIRED:-unknown}" = on ]; then
    case "$command_name" in
      app-server|exec|e|login|logout|mcp|plugin|remote-control|completion|update|doctor|cloud|exec-server|features|debug|apply|a|review|sandbox|help|--help|-h|version|--version|-V)
        exec "$real_codex" "$@"
        ;;
      *)
        echo 'agmsgd handles Codex notices; starting plain Codex without a bridge.' >&2
        agmsg_daemon_warn_if_stopped always
        exec_plain_launch "$@"
        ;;
    esac
  fi
fi

monitor_cmd="${AGMSG_CODEX_MONITOR_CMD:-$SCRIPT_DIR/codex-monitor.sh}"

case "$command_name" in
  "")
    is_monitor_project "$project" || exec_plain_launch "$@"
    AGMSG_REAL_CODEX="$real_codex" exec "$monitor_cmd" --project "$project" --codex-command codex -- "$@"
    ;;
  resume)
    is_monitor_project "$project" || exec_plain_launch "$@"
    monitor_args=()
    removed_resume=0
    for arg in "$@"; do
      if [ "$removed_resume" -eq 0 ] && [ "$arg" = "resume" ]; then
        removed_resume=1
        continue
      fi
      monitor_args+=("$arg")
    done
    if [ "${#monitor_args[@]}" -gt 0 ]; then
      AGMSG_REAL_CODEX="$real_codex" exec "$monitor_cmd" --project "$project" --codex-command resume -- "${monitor_args[@]}"
    else
      AGMSG_REAL_CODEX="$real_codex" exec "$monitor_cmd" --project "$project" --codex-command resume --
    fi
    ;;
  # Keep known non-remote subcommands out of the monitor bridge. The catch-all
  # below is intentional: prompt strings and remote-aware session commands
  # (fork/archive/delete/unarchive) must still reach the shared app-server.
  # Add newly introduced non-remote Codex subcommands to this list.
  app-server|exec|e|login|logout|mcp|plugin|remote-control|completion|update|doctor|\
  cloud|exec-server|features|debug|apply|a|review|sandbox|help|--help|-h|version|--version|-V)
    exec "$real_codex" "$@"
    ;;
  *)
    is_monitor_project "$project" || exec_plain_launch "$@"
    AGMSG_REAL_CODEX="$real_codex" exec "$monitor_cmd" --project "$project" --codex-command codex -- "$@"
    ;;
esac
