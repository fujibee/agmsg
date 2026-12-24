#!/usr/bin/env bash
# Finds sqlite3 and node for a command that was started with a minimal PATH (cron's
# PATH=/usr/bin:/bin, a resident manager, a bare `env -i`), where the user's own
# ~/.local/bin and version-manager directories are not on it.
#
# agmsg_daemon_extend_path <install-root> appends, never prepends (the system's own
# directories keep precedence for what they already provide):
#   1. the directories `agmsg daemon start` recorded in run/agmsgd-tool-path, which
#      include the directories of the sqlite3 and node it ran with;
#   2. for sqlite3 still missing, the usual user and package-manager directories;
#   3. for node still missing, the directory of the node_path install recorded in
#      install.db, then the usual directories and the newest nvm version.
# Cost: when sqlite3 and node are already on PATH nothing is started. Otherwise the searches
# use shell builtins and a few subshells (forks, not new programs), plus, only when node is
# still missing after the record and the usual directories: one readonly sqlite3 read piped
# through tr and head (three short programs), and for the newest nvm version ls, sort and tail
# (three more). Measured on the fallback path: about 7 ms over a bare shell start.

_agmsg_tools_path_has() {
  case ":$PATH:" in *":$1:"*) return 0 ;; *) return 1 ;; esac
}

_agmsg_tools_path_add() {
  local dir="$1"
  case "$dir" in /*) ;; *) return 0 ;; esac
  [ -d "$dir" ] || return 0
  _agmsg_tools_path_has "$dir" && return 0
  PATH="${PATH:+$PATH:}$dir"
}

# The directories a user's own tools usually live in, one per line.
_agmsg_tools_usual_dirs() {
  [ -z "${HOME:-}" ] || printf '%s\n' "$HOME/.local/bin" "$HOME/bin" "$HOME/.nix-profile/bin" "$HOME/.volta/bin"
  printf '%s\n' /opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin /snap/bin
}

_agmsg_tools_find_in_usual_dirs() {   # <tool> -> prints the first directory holding it
  local tool="$1" dir
  while IFS= read -r dir; do
    [ -n "$dir" ] && [ -x "$dir/$tool" ] && [ ! -d "$dir/$tool" ] && { printf '%s' "$dir"; return 0; }
  done < <(_agmsg_tools_usual_dirs)
  return 1
}

agmsg_daemon_extend_path() {   # <install-root>
  local root="$1" record line dir recorded found newest
  record="$root/run/agmsgd-tool-path"
  if [ -f "$record" ] && [ -r "$record" ]; then
    IFS= read -r line < "$record" || true
    while [ -n "$line" ]; do
      dir="${line%%:*}"
      case "$line" in *:*) line="${line#*:}" ;; *) line="" ;; esac
      _agmsg_tools_path_add "$dir"
    done
  fi
  if ! command -v sqlite3 >/dev/null 2>&1; then
    found="$(_agmsg_tools_find_in_usual_dirs sqlite3)" && _agmsg_tools_path_add "$found"
  fi
  if ! command -v node >/dev/null 2>&1; then
    if command -v sqlite3 >/dev/null 2>&1 && [ -f "$root/run/install.db" ]; then
      if ! declare -F agmsg_sqlite_capture_ro >/dev/null 2>&1; then
        # shellcheck disable=SC1091
        . "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)/sqlite-output.sh"
      fi
      recorded="$(agmsg_sqlite_capture_ro "$root/run/install.db" -cmd '.timeout 100' 'SELECT node_path FROM meta;' | LC_ALL=C tr -d '\r' | head -n 1)" || recorded=""
      case "$recorded" in /*) [ -x "$recorded" ] && _agmsg_tools_path_add "${recorded%/*}" ;; esac
    fi
    if ! command -v node >/dev/null 2>&1; then
      found="$(_agmsg_tools_find_in_usual_dirs node)" && _agmsg_tools_path_add "$found"
    fi
    if ! command -v node >/dev/null 2>&1 && [ -n "${HOME:-}" ] && [ -d "$HOME/.nvm/versions/node" ]; then
      newest="$(ls -1 "$HOME/.nvm/versions/node" 2>/dev/null | LC_ALL=C sort -V | tail -n 1)"
      [ -z "$newest" ] || _agmsg_tools_path_add "$HOME/.nvm/versions/node/$newest/bin"
    fi
  fi
  return 0
}

# What was searched, for the stated line when a tool is still missing.
agmsg_daemon_tools_searched() {
  printf '%s' "${PATH:-<empty>}"
}
