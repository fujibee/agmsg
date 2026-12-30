#!/usr/bin/env bash
set -euo pipefail

# Usage: sync-reach.sh <team>
# Prints one line when this computer has not reached the agmsg server for a
# while, and nothing otherwise (see lib/sync-reach.sh for when). Read only:
# nothing is marked read, nothing is created, no network. For a host that asks
# for the unread count by itself (the muse hook, the grok routine); the count
# script keeps printing a bare number. Always exits 0 for a valid team name.

TEAM="${1:?Usage: sync-reach.sh <team>}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$SCRIPT_DIR/lib/validate.sh"
agmsg_validate_team_name "$TEAM" || exit 1
source "$SCRIPT_DIR/lib/sync-reach.sh"
agmsg_sync_reach_line "$TEAM" || true
