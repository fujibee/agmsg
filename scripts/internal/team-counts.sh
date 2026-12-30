#!/usr/bin/env bash
# Opt-in, read-only bulk storage counts for team-list. JSON requests on stdin.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
source "$SCRIPT_DIR/lib/storage.sh"
driver="$(agmsg_storage_driver)"
case "$driver" in
  sqlite|jsonl) source "$SCRIPT_DIR/drivers/storage/$driver.sh" ;;
  *) exit 14 ;; # Do not execute an external driver's startup code for a list.
esac
declare -F storage_team_counts >/dev/null || exit 14
storage_team_counts
