#!/usr/bin/env bash
# claude-code-remote restore — the other half of backup.sh, for after a
# rebuilt container's fresh `agmsg install`. Restores the SAME member on the
# SAME device: do not `join`/`connect` again on the fresh install first.
#
# Usage: restore.sh <backup-dir>
set -u

SRC="${1:-}"
if [ -z "$SRC" ] || [ ! -d "$SRC" ]; then
  echo "usage: restore.sh <backup-dir>" >&2
  exit 2
fi
SRC="$(cd "$SRC" && pwd)" || { echo "claude-code-remote restore: cannot resolve $SRC" >&2; exit 1; }

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
if ! command -v sqlite3 >/dev/null 2>&1; then
  echo "claude-code-remote restore: sqlite3 is not installed (apt-get install -y sqlite3) — restore refused" >&2
  exit 1
fi

restored=0
if [ -d "$SRC/db" ]; then
  while IFS= read -r -d '' store; do
    rel="${store#"$SRC/db/"}"
    out="$SKILL_DIR/db/$rel"
    mkdir -p "$(dirname "$out")"
    cp -p "$store" "$out" || { echo "claude-code-remote restore: could not restore $rel" >&2; exit 1; }
    restored=$((restored + 1))
  done < <(find "$SRC/db" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)
fi
# run/install.db belongs to the install that wrote it: its meta row must match this install's
# run/install-manifest.json, which the fresh install just wrote. Copying the old file over it
# leaves an install agmsgd refuses to start ("could not read this install's record"). Only the
# owner's choice is carried over: whether agmsgd was turned on.
if [ -f "$SRC/run/install.db" ] && [ -f "$SKILL_DIR/run/install.db" ]; then
  # shellcheck disable=SC1091
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../lib" && pwd)/sqlite-output.sh"
  if desired="$(agmsg_sqlite_capture_ro "$SRC/run/install.db" "SELECT desired FROM daemon_intent;")"; then
    case "$desired" in
      on|off)
        sqlite3 "$SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='$desired';" 2>/dev/null \
          || echo "claude-code-remote restore: could not carry over whether agmsgd was on (it was $desired); run: agmsg daemon start" >&2 ;;
    esac
  else
    echo "claude-code-remote restore: could not read whether agmsgd was turned on in the backup (${AGMSG_SQLITE_RO_ERR:-install.db did not answer}); run: agmsg daemon start if it should be on" >&2
  fi
fi
echo "claude-code-remote restore: restored $restored sqlite store(s)"

# Extract into a STAGING dir, never straight onto $SKILL_DIR: a fresh
# install's db/, teams/ and run/ are themselves symlinks into a separate
# state root (same layout backup.sh dereferences on the way out), and tar
# extraction refuses to create a directory entry where one of those names
# already exists as a symlink ("Cannot extract through symlink" on a
# libarchive/bsdtar build that enforces it). Copying file-by-file from the
# staging tree instead walks through an existing symlink the ordinary way
# every ELSE here already does (mkdir -p / cp -p a few lines up) --
# extraction is the only step that ever had tar's own guard in the way.
#
# The staging directory is never `rm -rf`'d: this is a variable path, and
# review-criteria §7 (and this workspace's own AGENTS.md) bans a recursive
# remove of one, on any outcome. It is left behind under $TMPDIR/$HOME's
# tmp -- isolated scratch, named once below so it can be found and cleared
# by hand if that is ever wanted, never deleted by this script itself.
_merge_tgz_into() {   # <tgz> <dest-root>
  local tgz="$1" dest="$2" stage rel src out
  stage="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-ccr-restore.XXXXXX")" || return 1
  echo "claude-code-remote restore: staged $tgz under $stage (left in place, not removed)" >&2
  tar -xzpf "$tgz" -C "$stage" || return 1
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    src="$stage/$rel"
    out="$dest/$rel"
    if [ -d "$src" ]; then
      mkdir -p "$out" || return 1
    else
      mkdir -p "$(dirname "$out")" && cp -p "$src" "$out" || return 1
    fi
  done < <(cd "$stage" && find . -mindepth 1 -print0)
}

if [ -f "$SRC/db-config.tgz" ]; then
  _merge_tgz_into "$SRC/db-config.tgz" "$SKILL_DIR" || { echo "claude-code-remote restore: could not restore db-config.tgz" >&2; exit 1; }
  echo "claude-code-remote restore: restored $SRC/db-config.tgz (config.yaml, remote-sync/<team>.json, ...)"
fi
if [ -f "$SRC/state.tgz" ]; then
  _merge_tgz_into "$SRC/state.tgz" "$SKILL_DIR" || { echo "claude-code-remote restore: could not restore state.tgz" >&2; exit 1; }
  echo "claude-code-remote restore: restored $SRC/state.tgz"
fi
if [ -f "$SRC/agmsg-cloud.tgz" ]; then
  tar -xzpf "$SRC/agmsg-cloud.tgz" -C "$HOME" || { echo "claude-code-remote restore: tar extract of agmsg-cloud.tgz failed" >&2; exit 1; }
  echo "claude-code-remote restore: extracted $SRC/agmsg-cloud.tgz"
fi

# `chmod -R` does not descend into a symlinked directory at all -- not only
# one it finds while recursing, but even one given as ITS OWN starting
# argument (measured: `chmod -R go-rwx <symlink-to-dir>` touches nothing
# under the target). run/remote-credentials and run/remote-trust can each
# be such a symlink (into the state root), so each is resolved to its real
# path first; chmod -R then runs on that, never on the symlink itself.
_real_dir() {   # <path> -> its physical directory, dereferencing one symlink
  [ -L "$1" ] && [ -d "$1" ] && { ( cd -P "$1" 2>/dev/null && pwd -P ) && return; }
  printf '%s\n' "$1"
}
chmod go-rwx "$SKILL_DIR/run" 2>/dev/null || true
for d in "$SKILL_DIR/run/remote-credentials" "$SKILL_DIR/run/remote-trust" "$SKILL_DIR/run/device" "$SKILL_DIR/db/remote-sync"; do
  [ -d "$d" ] && chmod -R go-rwx "$(_real_dir "$d")" 2>/dev/null || true
done
for f in "$SKILL_DIR/run/device-machine-name" "$SKILL_DIR/run/device-grants" "$SKILL_DIR"/run/remote-sync.*.ca.json; do
  [ -f "$f" ] && chmod go-rwx "$f" 2>/dev/null || true
done
[ -d "$HOME/.agmsg-cloud" ] && chmod -R go-rwx "$HOME/.agmsg-cloud" 2>/dev/null || true

for cfg in "$SKILL_DIR"/teams/*/config.json; do
  [ -f "$cfg" ] || continue
  team="$(basename "$(dirname "$cfg")")"
  echo "claude-code-remote restore: restored team $team"
done

echo "claude-code-remote restore: done — do not join/connect again on this install; it already holds the restored identity above"
