#!/usr/bin/env bash
# claude-code-remote backup — for a container whose /root is wiped on rebuild
# (see README.md "Persistence"). Copies everything a restore on a fresh
# `agmsg install` needs: every sqlite store under db/ and run/install.db (via
# `sqlite3 .backup`, never `cp`, since a live WAL file copied with cp can be
# torn mid-write), plus teams/, run/remote-credentials/ and run/remote-trust/
# (tar -p, so modes — 0700 on the credential/trust dirs — are kept exactly).
#
# Usage: backup.sh <dest-dir>   (e.g. a directory under /mnt/project-files)
set -u

DEST="${1:-}"
if [ -z "$DEST" ]; then
  echo "usage: backup.sh <dest-dir>" >&2
  exit 2
fi

SKILL_DIR="${SKILL_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)}"
if ! command -v sqlite3 >/dev/null 2>&1; then
  echo "claude-code-remote backup: sqlite3 is not installed (apt-get install -y sqlite3) — nothing backed up" >&2
  exit 1
fi
if [ ! -d "$SKILL_DIR/db" ] && [ ! -d "$SKILL_DIR/teams" ]; then
  echo "claude-code-remote backup: no agmsg state found under $SKILL_DIR — nothing to back up" >&2
  exit 1
fi

mkdir -p "$DEST/db" "$DEST/run" || { echo "claude-code-remote backup: cannot create $DEST" >&2; exit 1; }
chmod 700 "$DEST" "$DEST/run" 2>/dev/null || true

backed_up=0
if [ -d "$SKILL_DIR/db" ]; then
  while IFS= read -r -d '' store; do
    rel="${store#"$SKILL_DIR/db/"}"
    out="$DEST/db/$rel"
    mkdir -p "$(dirname "$out")"
    sqlite3 "$store" ".backup '$out'" || { echo "claude-code-remote backup: sqlite3 .backup failed on $store" >&2; exit 1; }
    backed_up=$((backed_up + 1))
  done < <(find "$SKILL_DIR/db" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)
fi
if [ -f "$SKILL_DIR/run/install.db" ]; then
  sqlite3 "$SKILL_DIR/run/install.db" ".backup '$DEST/run/install.db'" || { echo "claude-code-remote backup: sqlite3 .backup failed on run/install.db" >&2; exit 1; }
  backed_up=$((backed_up + 1))
fi
echo "claude-code-remote backup: backed up $backed_up sqlite store(s)"

tar_args=()
for d in teams run/remote-credentials run/remote-trust run/install-terminal; do
  [ -e "$SKILL_DIR/$d" ] && tar_args+=("$d")
done
if [ "${#tar_args[@]}" -gt 0 ]; then
  ( cd "$SKILL_DIR" && tar -czpf "$DEST/state.tgz" "${tar_args[@]}" ) \
    || { echo "claude-code-remote backup: tar failed" >&2; exit 1; }
  echo "claude-code-remote backup: wrote $DEST/state.tgz (${tar_args[*]})"
fi

if [ -d "$HOME/.agmsg-cloud" ]; then
  ( cd "$HOME" && tar -czpf "$DEST/agmsg-cloud.tgz" .agmsg-cloud ) \
    || { echo "claude-code-remote backup: tar of ~/.agmsg-cloud failed" >&2; exit 1; }
  echo "claude-code-remote backup: wrote $DEST/agmsg-cloud.tgz"
fi

chmod -R go-rwx "$DEST" 2>/dev/null || true
echo "claude-code-remote backup: done, into $DEST"
