#!/usr/bin/env bash
set -euo pipefail

# The terminal this install runs under, recorded once in run/install-terminal.
#
#   terminal-record.sh once   detect and record, unless a record exists
#   terminal-record.sh show   print the recorded terminal (exit 1 when none)
#
# install.sh runs `once` at the end of an install; join.sh runs it on the first
# join if install found nothing. See lib/delivery-terminal.sh for what is and is
# not recorded and why.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="${SKILL_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export SKILL_DIR
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/terminal-registry.sh"
# shellcheck disable=SC1091
. "$SCRIPT_DIR/lib/delivery-terminal.sh"

case "${1:-}" in
  once) agmsg_install_terminal_record_once ;;
  show) agmsg_install_terminal_read ;;
  *) echo "usage: terminal-record.sh once|show" >&2; exit 2 ;;
esac
