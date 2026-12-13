#!/usr/bin/env bash
set -euo pipefail

# The terminal this install runs under, recorded once in run/install-terminal.
#
#   terminal-record.sh once   detect and record, unless a record exists
#   terminal-record.sh show   print the recorded terminal (exit 1 when none)
#   terminal-record.sh set <name>  record a host terminal by name (install --terminal), for an
#                             environment that shows no marker; refused for a driver that is not a host
#   terminal-record.sh identify [--write]  the one host answer (lib/delivery-terminal.sh
#                             agmsg_host_identify), printed as one "host: ..." line; --write
#                             records a live answer that the record lacks or contradicts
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
  set) agmsg_install_terminal_record_set "${2:-}" ;;
  identify)
    if [ "${2:-}" = --write ]; then agmsg_host_identify write; else agmsg_host_identify; fi
    agmsg_host_line ;;
  *) echo "usage: terminal-record.sh once|show|set <name>|identify [--write]" >&2; exit 2 ;;
esac
