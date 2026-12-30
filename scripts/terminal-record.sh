#!/usr/bin/env bash
set -euo pipefail

# The terminal this install runs under, recorded once in run/install-terminal.
#
#   terminal-record.sh once   detect and record, unless a record exists
#   terminal-record.sh show   print the recorded terminal (exit 1 when none)
#   terminal-record.sh set <name>  record a host terminal by name (install --terminal), for an
#                             environment that shows no marker; refused for a driver that is not a host
#   terminal-record.sh identify [--write] [--json]  the one host answer (lib/delivery-terminal.sh
#                             agmsg_host_identify), printed as one "host: ..." line; --write
#                             records a live answer that the record lacks or contradicts
#                             --json prints schema_version, host, and agent_type (null if unknown)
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

# Quote manifest data without requiring another runtime for this local command.
json_string() {
  local value="$1" char code i LC_ALL=C
  printf '"'
  for ((i=0; i<${#value}; i++)); do
    char="${value:i:1}"
    case "$char" in
      '"'|'\') printf '\\%s' "$char" ;;
      *)
        printf -v code '%d' "'$char"
        if [ "$code" -lt 32 ]; then printf '\\u%04x' "$code"; else printf '%s' "$char"; fi ;;
    esac
  done
  printf '"'
}

host_json() {
  local agent_type="" host="${AGMSG_HOST:?identify the host before printing JSON}"
  if [ "$host" = plain ]; then
    # Keep the detector's side channel in this shell: command substitution loses it.
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/lib/type-registry.sh"
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/lib/compat.sh"
    # shellcheck disable=SC1091
    . "$SCRIPT_DIR/lib/detect-cli-type.sh"
    agmsg_detect_cli_type >/dev/null
    [ "$_AGMSG_DETECT_CLI_TYPE_DEFAULTED" = 1 ] || agent_type="$_AGMSG_DETECT_CLI_TYPE_OUT"
  else
    agent_type="$(agmsg_terminal_get "$host" agent_type)"
  fi
  printf '{"schema_version":1,"host":'
  json_string "$host"
  printf ',"agent_type":'
  if [ -n "$agent_type" ]; then json_string "$agent_type"; else printf null; fi
  printf '}\n'
}

case "${1:-}" in
  once) agmsg_install_terminal_record_once ;;
  show) agmsg_install_terminal_read ;;
  set) agmsg_install_terminal_record_set "${2:-}" ;;
  identify)
    shift
    write=""; json=0
    for arg in "$@"; do
      case "$arg" in
        --write) write=write ;;
        --json) json=1 ;;
        *) printf 'terminal-record.sh: unknown identify option: %s\n' "$arg" >&2; exit 2 ;;
      esac
    done
    agmsg_host_identify "$write"
    if [ "$json" = 1 ]; then host_json; else agmsg_host_line; fi ;;
  *) echo "usage: terminal-record.sh once|show|set <name>|identify [--write] [--json]" >&2; exit 2 ;;
esac
