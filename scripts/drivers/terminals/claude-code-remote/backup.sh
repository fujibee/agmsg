#!/usr/bin/env bash
# claude-code-remote backup — for a container whose /root is wiped on rebuild
# (see README.md "Persistence"). Copies everything a restore on a fresh
# `agmsg install` needs:
#
#   - every sqlite store under db/ and run/install.db, via `sqlite3 .backup`,
#     never `cp` (a live WAL file copied with cp can be torn mid-write);
#   - everything ELSE under db/ (config.yaml, db/remote-sync/<team>.json --
#     the authenticated connection config remote-sync.mjs's configPath()
#     requires -- and anything else living there), via tar, excluding the
#     sqlite files already captured above;
#   - teams/, run/remote-credentials/, run/remote-trust/, the device keys
#     (run/device/) and the other durable run/ records listed below, via tar.
#
# A real install's db/, teams/ and run/ are themselves SYMLINKS into the
# state root (e.g. ~/.agmsg/agmsg/db -> ~/.agmsg/agmsg/db, under a side
# install's own root) -- `find -L` and `tar -h` both dereference those, so
# their contents are backed up, not the three bare symlinks.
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

# Resolve DEST to an absolute path FIRST: every step below runs in a `cd`
# subshell (to make tar's own archived paths relative, e.g. "db/..." rather
# than "/abs/path/to/db/..."), and a relative DEST read inside one of those
# subshells would resolve against the wrong directory.
mkdir -p "$DEST" || { echo "claude-code-remote backup: cannot create $DEST" >&2; exit 1; }
DEST="$(cd "$DEST" && pwd)" || { echo "claude-code-remote backup: cannot resolve $DEST" >&2; exit 1; }
mkdir -p "$DEST/db" "$DEST/run"
chmod 700 "$DEST" "$DEST/run" 2>/dev/null || true

_sqlite_name_args=(-name '*.db' -o -name '*.db-wal' -o -name '*.db-shm' -o -name '*.sqlite' -o -name '*.sqlite3')

backed_up=0
if [ -d "$SKILL_DIR/db" ]; then
  while IFS= read -r -d '' store; do
    case "$store" in *-wal|*-shm) continue ;; esac   # the live db file's .backup covers these
    rel="${store#"$SKILL_DIR/db/"}"
    out="$DEST/db/$rel"
    mkdir -p "$(dirname "$out")"
    sqlite3 "$store" ".backup '$out'" || { echo "claude-code-remote backup: sqlite3 .backup failed on $store" >&2; exit 1; }
    backed_up=$((backed_up + 1))
  done < <(find -L "$SKILL_DIR/db" -type f \( "${_sqlite_name_args[@]}" \) -print0)
fi
if [ -f "$SKILL_DIR/run/install.db" ]; then
  sqlite3 "$SKILL_DIR/run/install.db" ".backup '$DEST/run/install.db'" || { echo "claude-code-remote backup: sqlite3 .backup failed on run/install.db" >&2; exit 1; }
  backed_up=$((backed_up + 1))
fi
echo "claude-code-remote backup: backed up $backed_up sqlite store(s)"

# Everything else under db/ (config.yaml, remote-sync/<team>.json, ...),
# dereferencing db/ itself (tar -h) so a symlinked db/ is archived by
# content, excluding the sqlite files already captured via .backup above.
if [ -d "$SKILL_DIR/db" ]; then
  ( cd "$SKILL_DIR" && tar -czphf "$DEST/db-config.tgz" \
      --exclude='*.db' --exclude='*.db-wal' --exclude='*.db-shm' \
      --exclude='*.sqlite' --exclude='*.sqlite3' \
      db ) \
    || { echo "claude-code-remote backup: tar of db/ (non-sqlite) failed" >&2; exit 1; }
  echo "claude-code-remote backup: wrote $DEST/db-config.tgz"
fi

# What identifies this machine to a server and binds it to its teams. The
# device keys under run/device/ are the key set a server's device approval
# binds: without them a restored install is a NEW key set (a new approval,
# and the old machine keeps its slot until it idles out). Only durable state
# is listed: run/ also holds per-process records (locks, pids, sockets,
# session and pane records) that must not come back on another container.
tar_args=()
for d in teams run/remote-credentials run/remote-trust run/install-terminal run/install-terminal-origin \
         run/device run/device-machine-name run/device-grants \
         run/sync-mode run/sync-mode-chosen run/delivery-choice; do
  [ -e "$SKILL_DIR/$d" ] && tar_args+=("$d")
done
# Per-team connection mode and pinned server CA.
for f in "$SKILL_DIR"/run/remote-sync.*.mode "$SKILL_DIR"/run/remote-sync.*.ca.json; do
  [ -f "$f" ] && tar_args+=("run/${f##*/}")
done
if [ "${#tar_args[@]}" -gt 0 ]; then
  ( cd "$SKILL_DIR" && tar -czphf "$DEST/state.tgz" "${tar_args[@]}" ) \
    || { echo "claude-code-remote backup: tar failed" >&2; exit 1; }
  echo "claude-code-remote backup: wrote $DEST/state.tgz (${tar_args[*]})"
fi

if [ -d "$HOME/.agmsg-cloud" ]; then
  ( cd "$HOME" && tar -czphf "$DEST/agmsg-cloud.tgz" .agmsg-cloud ) \
    || { echo "claude-code-remote backup: tar of ~/.agmsg-cloud failed" >&2; exit 1; }
  echo "claude-code-remote backup: wrote $DEST/agmsg-cloud.tgz"
fi

chmod -R go-rwx "$DEST" 2>/dev/null || true
echo "claude-code-remote backup: done, into $DEST"
