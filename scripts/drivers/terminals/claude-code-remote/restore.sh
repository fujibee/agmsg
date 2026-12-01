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
if [ -f "$SRC/run/install.db" ]; then
  mkdir -p "$SKILL_DIR/run"
  cp -p "$SRC/run/install.db" "$SKILL_DIR/run/install.db" || { echo "claude-code-remote restore: could not restore run/install.db" >&2; exit 1; }
  restored=$((restored + 1))
fi
echo "claude-code-remote restore: restored $restored sqlite store(s)"

if [ -f "$SRC/db-config.tgz" ]; then
  tar -xzpf "$SRC/db-config.tgz" -C "$SKILL_DIR" || { echo "claude-code-remote restore: tar extract of db-config.tgz failed" >&2; exit 1; }
  echo "claude-code-remote restore: extracted $SRC/db-config.tgz (config.yaml, remote-sync/<team>.json, ...)"
fi
if [ -f "$SRC/state.tgz" ]; then
  tar -xzpf "$SRC/state.tgz" -C "$SKILL_DIR" || { echo "claude-code-remote restore: tar extract failed" >&2; exit 1; }
  echo "claude-code-remote restore: extracted $SRC/state.tgz"
fi
if [ -f "$SRC/agmsg-cloud.tgz" ]; then
  tar -xzpf "$SRC/agmsg-cloud.tgz" -C "$HOME" || { echo "claude-code-remote restore: tar extract of agmsg-cloud.tgz failed" >&2; exit 1; }
  echo "claude-code-remote restore: extracted $SRC/agmsg-cloud.tgz"
fi

chmod -R go-rwx "$SKILL_DIR/run" 2>/dev/null || true
[ -d "$SKILL_DIR/db/remote-sync" ] && chmod -R go-rwx "$SKILL_DIR/db/remote-sync" 2>/dev/null || true
[ -d "$HOME/.agmsg-cloud" ] && chmod -R go-rwx "$HOME/.agmsg-cloud" 2>/dev/null || true

for cfg in "$SKILL_DIR"/teams/*/config.json; do
  [ -f "$cfg" ] || continue
  team="$(basename "$(dirname "$cfg")")"
  echo "claude-code-remote restore: restored team $team"
done

echo "claude-code-remote restore: done — do not join/connect again on this install; it already holds the restored identity above"
