#!/usr/bin/env bash
set -euo pipefail

# Usage: unread-count.sh <team> <agent_id>
# Prints how many unread messages <agent_id> has in <team>, and nothing else.
# Unlike inbox.sh it reads only: nothing is marked read, no member is self-named
# or renamed, no store is created. A team with no store yet has 0 unread.
# For a host that wakes its agent when mail is waiting (the muse hook).

TEAM="${1:?Usage: unread-count.sh <team> <agent_id>}"
AGENT="${2:?Missing agent_id}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/validate.sh"
agmsg_validate_team_name "$TEAM" || exit 1
if [ ! -f "$SCRIPT_DIR/../teams/$TEAM/config.json" ]; then
  echo "agmsg: team not found: $TEAM" >&2
  exit 1
fi
source "$SCRIPT_DIR/lib/storage.sh"
agmsg_storage_load

if ! storage_store_exists "$TEAM"; then
  echo 0
  exit 0
fi

UNREAD_JSONL=$(storage_list_unread "$TEAM" "$AGENT")
if [ -z "$UNREAD_JSONL" ]; then
  echo 0
else
  printf '%s\n' "$UNREAD_JSONL" | grep -c . || true
fi
