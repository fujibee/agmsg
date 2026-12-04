#!/usr/bin/env bash
# claude-code-remote automatic backup and restore of this install.
#
#   autobackup.sh backup  [<root>]   write a new generation under <root>
#   autobackup.sh restore [<root>]   restore the newest complete generation
#
# <root> defaults to the one function that names it (scripts/lib/duet-backup.sh).
# Two generations live under it: current/ and previous/. A backup writes next/
# (backup.sh does the copying), writes `manifest` last, then rotates
#   previous -> spare, current -> previous, next -> current, spare -> next
# so an interrupted run leaves the older generation whole, and a generation
# without a manifest is never restored. Nothing here removes a directory.
#
# restore exit codes: 0 restored, 10 nothing to restore, 11 the backup was
# written by a newer agmsg, 12 it could not be restored.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="${SKILL_DIR:-$(cd "$HERE/../../../.." && pwd)}"
export SKILL_DIR
# shellcheck source=../../../lib/duet-backup.sh
source "$SKILL_DIR/scripts/lib/duet-backup.sh"

_installed_version() {
  local v=""
  { IFS= read -r v < "$SKILL_DIR/VERSION"; } 2>/dev/null || true
  printf '%s\n' "${v:-unknown}"
}

# 0 when <a> is a newer agmsg than <b>. Unreadable versions are never newer.
_version_newer() {   # <a> <b>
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

_manifest_get() {   # <dir> <key>
  local k v
  while IFS='=' read -r k v; do
    [ "$k" = "$2" ] && { printf '%s\n' "$v"; return 0; }
  done < "$1/manifest" 2>/dev/null
  return 1
}

cmd_backup() {
  local root="${1:-$(agmsg_duet_backup_root "$SKILL_DIR")}" next stamp tmp
  next="$root/next"
  mkdir -p "$root" 2>/dev/null || { echo "cannot create $root" >&2; return 1; }
  chmod 700 "$root" 2>/dev/null || true
  # A run that stopped between the last two renames leaves its spare behind.
  if [ -d "$root/spare" ] && [ ! -d "$next" ]; then
    mv "$root/spare" "$next" || { echo "cannot reuse $root/spare" >&2; return 1; }
  fi
  mkdir -p "$next" 2>/dev/null || { echo "cannot create $next" >&2; return 1; }
  # The manifest is what says a generation is whole: take it away first, put it back last.
  rm -f "$next/manifest" 2>/dev/null
  if [ -e "$next/manifest" ]; then echo "cannot clear the old manifest in $next" >&2; return 1; fi
  local out
  if ! out="$(bash "$HERE/backup.sh" "$next" 2>&1 >/dev/null)"; then
    echo "$(printf '%s' "$out" | tail -n 1)" >&2
    return 1
  fi
  stamp="$(date +%s)"
  tmp="$next/manifest.part"
  if ! printf 'format=1\nagmsg_version=%s\nwritten=%s\n' "$(_installed_version)" "$stamp" > "$tmp" 2>/dev/null \
     || ! mv -f "$tmp" "$next/manifest" 2>/dev/null; then
    echo "cannot write the manifest in $next" >&2
    return 1
  fi
  if [ -d "$root/spare" ]; then
    echo "a leftover $root/spare is in the way; move it aside" >&2
    return 1
  fi
  if [ -d "$root/previous" ]; then mv "$root/previous" "$root/spare" || { echo "cannot rotate $root/previous" >&2; return 1; }; fi
  if [ -d "$root/current" ]; then mv "$root/current" "$root/previous" || { echo "cannot rotate $root/current" >&2; return 1; }; fi
  mv "$next" "$root/current" || { echo "cannot publish $next" >&2; return 1; }
  if [ -d "$root/spare" ]; then mv "$root/spare" "$next" 2>/dev/null || true; fi
  # The time of the last good backup, for `remote.sh status`.
  { printf '%s\n' "$stamp" > "$SKILL_DIR/run/duet-backup-last"; } 2>/dev/null || true
  return 0
}

cmd_restore() {
  local root="${1:-$(agmsg_duet_backup_root "$SKILL_DIR")}" gen="" g bv out
  for g in current previous; do
    if [ -f "$root/$g/manifest" ]; then gen="$root/$g"; break; fi
  done
  if [ -z "$gen" ]; then return 10; fi
  bv="$(_manifest_get "$gen" agmsg_version || true)"
  if [ -n "$bv" ] && _version_newer "$bv" "$(_installed_version)"; then
    echo "this backup was written by agmsg $bv; install that version or newer" >&2
    return 11
  fi
  if ! out="$(bash "$HERE/restore.sh" "$gen" 2>&1 >/dev/null)"; then
    echo "$(printf '%s' "$out" | tail -n 1)" >&2
    return 12
  fi
  return 0
}

case "${1:-}" in
  backup) shift; cmd_backup "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  *) echo "usage: autobackup.sh <backup|restore> [<root>]" >&2; exit 2 ;;
esac
