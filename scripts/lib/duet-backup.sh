# Automatic backup of this install on a Claude Duet container (terminal
# claude-code-remote). /root is wiped on a rebuild; /mnt/project-files is not.
# Every function here is a no-op on any other terminal: the gate is the
# install-level record run/install-terminal, read with `read` (no process).
#
# Sourced. Needs SKILL_DIR or an explicit <skill_dir> argument.

# This install's backup locator: 16 hex characters, not a secret, kept in
# run/duet-locator. It keys the folder, so two Duet containers of one project
# never share a root even if the mount is shared. A fresh container learns it
# from the start line (install --locator <id>), because nothing else survives a
# rebuild. Prints it; with "create" makes one when there is none.
agmsg_duet_locator() {   # <skill_dir> [create]
  local sd="${1:-${SKILL_DIR:-}}" loc=""
  { IFS= read -r loc < "$sd/run/duet-locator"; } 2>/dev/null || true
  case "$loc" in
    ''|*[!0123456789abcdef]*) loc="" ;;
  esac
  [ "${#loc}" -eq 16 ] || loc=""
  if [ -z "$loc" ] && [ "${2:-}" = create ]; then
    loc="$(od -An -N8 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
    [ "${#loc}" -eq 16 ] || return 1
    mkdir -p "$sd/run" 2>/dev/null && printf '%s\n' "$loc" > "$sd/run/duet-locator" 2>/dev/null || return 1
    printf 'agmsg backup locator: %s (put it in the start line as --locator %s, so a rebuilt container finds this backup)\n' "$loc" "$loc" >&2
  fi
  [ -n "$loc" ] || return 1
  printf '%s\n' "$loc"
}

# The one place that says where the copy lives:
#   /mnt/project-files/.agmsg/<install name>/<locator>
# A per-agent layout, if one is needed, changes only this function. With
# AGMSG_DUET_BACKUP_ROOT set, that is the root as it stands (tests).
agmsg_duet_backup_root() {   # [skill_dir] [create]
  local sd="${1:-${SKILL_DIR:-}}" loc
  if [ -n "${AGMSG_DUET_BACKUP_ROOT:-}" ]; then
    printf '%s\n' "$AGMSG_DUET_BACKUP_ROOT"
    return 0
  fi
  loc="$(agmsg_duet_locator "$sd" "${2:-}")" || { printf '%s/%s/(no locator yet)\n' "${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}" "${sd##*/}"; return 0; }
  printf '%s/%s/%s\n' "${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}" "${sd##*/}" "$loc"
}

# 0 when <a> is a newer agmsg than <b>. Unreadable versions are never newer.
agmsg_version_newer() {   # <a> <b>
  local a="${1#v}" b="${2#v}" ca cb pa pb
  ca="${a%%-*}"; cb="${b%%-*}"
  pa=""; pb=""
  case "$a" in *-*) pa="${a#*-}" ;; esac
  case "$b" in *-*) pb="${b#*-}" ;; esac
  local -a xa xb
  IFS=. read -r -a xa <<<"$ca"
  IFS=. read -r -a xb <<<"$cb"
  local i x y
  for i in 0 1 2; do
    x="${xa[$i]:-}"; y="${xb[$i]:-}"
    case "$x$y" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$x" ] && [ -n "$y" ] || return 1
    [ "$((10#$x))" -gt "$((10#$y))" ] && return 0
    [ "$((10#$x))" -lt "$((10#$y))" ] && return 1
  done
  [ "$pa" = "$pb" ] && return 1
  [ -z "$pa" ] && return 0
  [ -z "$pb" ] && return 1
  [ "$(printf '%s\n%s\n' "$pa" "$pb" | sort -V | tail -n 1)" = "$pa" ]
}

# The setup script that brings this agent back after its environment is rebuilt.
# One file on the mount; the owner may choose it as the environment's Setup script,
# and the agent's per-turn line runs it whenever the install is missing, so a
# rebuild recovers at the next turn even when that field was never filled.
agmsg_duet_setup_path() {
  printf '%s\n' "${AGMSG_DUET_SETUP_PATH:-/mnt/project-files/agmsg-setup.sh}"
}

# The agmsg version a setup script installs (its npx line), or nothing. No process.
agmsg_duet_setup_version() {   # <path>
  local line v
  [ -f "$1" ] || return 0
  while IFS= read -r line; do
    case "$line" in
      'if npx -y agmsg@'*|'npx -y agmsg@'*)
        v="${line#*npx -y agmsg@}"; printf '%s\n' "${v%% *}"; return 0 ;;
    esac
  done < "$1"
}

# Writes the setup script for <version> (and this install's name and locator).
# Never moves it to an older version: a script that already installs a newer one is
# kept. "latest" (a build that is not a published version) never replaces a script.
# 0 = written or kept; 1 = the mount is missing or the write failed.
agmsg_duet_write_setup() {   # <skill_dir> <version>
  local sd="$1" v="$2" path old loc name cmd_flag="" tmp
  path="$(agmsg_duet_setup_path)"
  [ -d "${path%/*}" ] || return 1
  old="$(agmsg_duet_setup_version "$path")"
  loc="$(agmsg_duet_locator "$sd" 2>/dev/null)" || loc=""
  if [ -n "$old" ]; then
    [ "$v" != latest ] || return 0
    ! agmsg_version_newer "$old" "$v" || return 0
    # The same version is rewritten only when the file is from before the --turn form or
    # lacks this install's locator.
    if [ "$old" = "$v" ] && grep -Fq -- '--turn' "$path" 2>/dev/null \
      && { [ -z "$loc" ] || grep -Fq -- "--locator $loc" "$path" 2>/dev/null; }; then
      return 0
    fi
  fi
  name="${sd%/}"; name="${name##*/}"
  [ "$name" = agmsg ] || cmd_flag=" --cmd $name"
  tmp="$sd/run/agmsg-setup.sh.tmp.$$"
  {
    echo '#!/bin/bash'
    echo '# agmsg: reinstall and restore this agent after its environment is rebuilt.'
    echo '# Runs as the environment Setup script, or from the per-turn line (with --turn) when agmsg is missing.'
    echo 'command -v sqlite3 >/dev/null 2>&1 || { echo "agmsg setup: installing sqlite3"; apt-get update -qq && apt-get install -y -qq sqlite3; }'
    echo "echo \"agmsg setup: installing agmsg $v and restoring this agent from /mnt/project-files\""
    echo "if npx -y agmsg@$v install --terminal claude-code-remote${loc:+ --locator $loc}$cmd_flag; then exit 0; fi"
    echo "echo \"agmsg setup: agmsg could not be installed and restored (the lines above say why). Until it is, this agent does not read its agmsg messages. Run  bash $path --turn  again; the backup on /mnt/project-files is unchanged.\""
    echo '# As the Setup script, a failure must not stop the environment from starting; the next turn tries again.'
    echo '[ "${1:-}" = --turn ] && exit 1'
    echo 'exit 0'
  } > "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }
  # Copied beside the target, then renamed over it: a bash that is running the old script
  # (the setup script's own install rewrites it) keeps reading the old file. A mount that
  # cannot rename falls back to writing in place.
  if cp "$tmp" "$path.tmp.$$" 2>/dev/null && mv -f "$path.tmp.$$" "$path" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  rm -f "$path.tmp.$$" 2>/dev/null
  if cp "$tmp" "$path" 2>/dev/null; then rm -f "$tmp"; return 0; fi
  rm -f "$tmp"
  return 1
}

# The locators that have a backup under the mount for this install name, one per
# line: "<locator> <time of its newest readable generation (epoch) | unknown>". A
# locator is listed when its folder holds any g*.tgz or g*.manifest, whether or not
# a manifest can be read: a damaged backup is still a backup, and the restore that
# follows verifies it or refuses it. Reads the mount only.
agmsg_duet_locators() {   # <skill_dir>
  local sd="${1:-${SKILL_DIR:-}}" base d loc m newest t k v any
  base="${AGMSG_DUET_BACKUP_BASE:-/mnt/project-files/.agmsg}/${sd##*/}"
  for d in "$base"/*/; do
    [ -d "$d" ] || continue
    loc="${d%/}"; loc="${loc##*/}"
    [ "${#loc}" -eq 16 ] && [ -z "${loc//[0123456789abcdef]/}" ] || continue
    any=0; newest=0
    for m in "$d"g*.tgz "$d"g*.manifest; do
      [ -e "$m" ] || continue
      any=1
      case "$m" in *.manifest) ;; *) continue ;; esac
      t=""
      while IFS='=' read -r k v; do [ "$k" = written ] && { t="$v"; break; }; done < "$m" 2>/dev/null
      case "$t" in ''|*[!0-9]*|0|00*) continue ;; esac
      [ "$t" -gt "$newest" ] && newest="$t"
    done
    [ "$any" -eq 1 ] || continue
    if [ "$newest" -gt 0 ]; then printf '%s %s\n' "$loc" "$newest"; else printf '%s unknown\n' "$loc"; fi
  done
  return 0
}

# 0 when <root> holds any generation file, a manifest or an archive: one alone counts.
agmsg_duet_has_generation() {   # <root>
  local f
  for f in "$1"/g*.tgz "$1"/g*.manifest; do
    [ -e "$f" ] && return 0
  done
  return 1
}

# A time for a message: the epoch as UTC text, or "unknown time".
agmsg_duet_when() {   # <epoch|unknown>
  case "$1" in ''|*[!0-9]*) printf 'unknown time\n' ;; *) date -u -d "@$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%dT%H:%MZ' 2>/dev/null || printf '%s\n' "$1" ;; esac
}

# Empties and removes a scratch directory this code made (agmsg-*-stage.XXXXXX under
# TMPDIR), one named file at a time: single-file rm, then rmdir, never a recursive remove
# of a variable path.
agmsg_scrub_dir() {   # <dir>
  local d="$1" f
  case "${d##*/}" in agmsg-*-stage.??*) ;; *) return 1 ;; esac
  [ -d "$d" ] && [ ! -L "$d" ] || return 0
  while IFS= read -r -d '' f; do rm -f -- "$f"; done < <(find "$d" -mindepth 1 ! -type d -print0 2>/dev/null)
  while IFS= read -r -d '' f; do rmdir -- "$f" 2>/dev/null; done < <(find "$d" -mindepth 1 -depth -type d -print0 2>/dev/null)
  rmdir -- "$d" 2>/dev/null
  return 0
}

# 0 when run/install-terminal records claude-code-remote.
agmsg_duet_terminal_active() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" t=""
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = claude-code-remote ]
}

# 0 when run/install-terminal records dots (a Dot on its own cloud computer). There
# the backup is one bundle file the agent uploads to its Library, so a trigger
# asks scripts/dots-wake.sh for the line that says so, instead of copying anywhere.
agmsg_dots_terminal_active() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" t=""
  [ -n "$sd" ] && [ -f "$sd/run/install-terminal" ] || return 1
  { IFS= read -r t < "$sd/run/install-terminal"; } 2>/dev/null || true
  [ "$t" = dots ]
}

# A Dot may not ask a server for an approval before its first backup is uploaded
# and the locator is in its instruction: a reset during the wait would leave an
# approval nothing can resume. 0 = go ahead.
agmsg_dots_gate() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" up="" want=""
  agmsg_dots_terminal_active "$sd" || return 0
  { IFS= read -r up < "$sd/run/dots/uploaded"; } 2>/dev/null || true
  { IFS= read -r want < "$sd/run/dots/instr"; } 2>/dev/null || true
  if [ -z "$up" ] || { [ "$want" != active ] && [ "$want" != ready ]; }; then
    echo "agmsg: this Dot has not uploaded its first backup yet, so it must not ask for an approval: run  bash $sd/scripts/dots-wake.sh  and do what it says first (a reset during the approval wait would otherwise leave a request nothing can resume)." >&2
    return 1
  fi
  return 0
}

# One backup, at the end of a command that changed what identifies this
# machine or its teams. A failure is one line on stderr; the caller's own
# status is never changed.
agmsg_duet_backup_after() {   # [skill_dir]
  local sd="${1:-${SKILL_DIR:-}}" root script err
  if agmsg_dots_terminal_active "$sd"; then
    [ -z "${AGMSG_DUET_IN_ACTION:-}" ] || return 0
    sd="$(cd "$sd" 2>/dev/null && pwd)" || return 0
    [ -f "$sd/scripts/dots-wake.sh" ] || return 0
    SKILL_DIR="$sd" bash "$sd/scripts/dots-wake.sh" --after-change 2>&1
    return 0
  fi
  agmsg_duet_terminal_active "$sd" || return 0
  # One backup per top-level action: a command run by another one does not back up again.
  [ -z "${AGMSG_DUET_IN_ACTION:-}" ] || return 0
  sd="$(cd "$sd" 2>/dev/null && pwd)" || return 0   # a path with .. in it names no install
  script="$sd/scripts/drivers/terminals/claude-code-remote/autobackup.sh"
  [ -f "$script" ] || return 0
  if err="$(SKILL_DIR="$sd" bash "$script" backup 2>&1 >/dev/null)"; then
    [ -z "$err" ] || printf '%s\n' "$err" >&2
  else
    root="$(agmsg_duet_backup_root "$sd")"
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
  if { ! agmsg_duet_terminal_active "$sd" && ! agmsg_dots_terminal_active "$sd"; } || [ -n "${AGMSG_DUET_IN_ACTION:-}" ]; then
    "$@"
    return $?
  fi
  case $- in *e*) e=1 ;; esac
  set +e
  ( export AGMSG_DUET_IN_ACTION=1; [ "$e" = 1 ] && set -e; "$@" )
  rc=$?
  [ "$e" = 1 ] && set -e
  [ "$rc" -eq 0 ] && agmsg_duet_backup_after "$sd"
  return "$rc"
}
