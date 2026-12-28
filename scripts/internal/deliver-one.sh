#!/usr/bin/env bash
# deliver-one.sh <team> <local message id> <seconds>
# What agmsgd runs for a `deliver` request: bring one stored message up to the server and
# say, on one JSON line, what the server acknowledged. "delivered" is printed only when
# the sync row of THIS id carries the server's sequence number (storage_sync_message_server_seq);
# a round trip that went well, or an empty queue, is never taken for it.
#   {"type":"delivered","id":"..","server_seq":N}
#   {"type":"queued","id":"..","reason":".."}
#   {"type":"unknown","id":"..","reason":".."}
# The same id is looked up first, so a retry after a lost answer finds what the server
# already took and speaks without a second round trip.
set -u
TEAM="${1:-}" ID="${2:-}" SECONDS_BOUND="${3:-10}"
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

json_str() {   # one line of printable ASCII, quote and backslash escaped
  local s="${1//$'\r'/ }"
  s="${s//$'\n'/ }"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  printf '%s' "$s" | LC_ALL=C tr -c '[:print:]' '?'
}
say() {   # <type> <reason>
  printf '{"type":"%s","id":"%s","reason":"%s"}\n' "$1" "$ID" "$(json_str "$2")"
}
case "$ID" in ''|*[!0-9A-Fa-f-]*) say unknown "the message id is not valid"; exit 0 ;; esac
case "$SECONDS_BOUND" in ''|*[!0-9]*) SECONDS_BOUND=10 ;; esac
[ "$SECONDS_BOUND" -ge 1 ] || SECONDS_BOUND=1

# shellcheck source=../lib/validate.sh
source "$SCRIPT_DIR/lib/validate.sh"
agmsg_validate_team_name "$TEAM" >/dev/null 2>&1 || { say unknown "the team name is not valid"; exit 0; }
# shellcheck source=../lib/storage.sh
source "$SCRIPT_DIR/lib/storage.sh"
agmsg_storage_load >/dev/null 2>&1 || { say unknown "this machine's store could not be opened"; exit 0; }
declare -F storage_sync_message_server_seq >/dev/null 2>&1 \
  || { say queued "this store keeps no server record"; exit 0; }

seq_of() {   # prints a number, "none", or fails
  local out
  out="$(storage_sync_message_server_seq "$TEAM" "$ID" 2>/dev/null)" || return 1
  case "$out" in none|[0-9]*) printf '%s' "$out" ;; *) return 1 ;; esac
}
answer() {   # looks up once and speaks; returns 0 when it spoke
  local seq
  seq="$(seq_of)" || { say unknown "this machine's record of the message could not be read"; return 0; }
  case "$seq" in none) return 1 ;; esac
  printf '{"type":"delivered","id":"%s","server_seq":%s}\n' "$ID" "$seq"
}

answer && exit 0

# shellcheck source=../lib/fetch-team.sh
. "$SCRIPT_DIR/lib/fetch-team.sh"
reason=""
if agmsg_team_syncs_on_demand "$TEAM"; then
  agmsg_fetch_round "$TEAM" "$SECONDS_BOUND" || true
  reason="${AGMSG_FETCH_REASON:-the round trip sent nothing}"
  answer && exit 0
  [ "${AGMSG_FETCH_REASON:-}" ] || reason="the round trip did not carry this message"
else
  # A team with its own sync engine: nothing here to push with; give the engine the
  # bound to take the message, looking again each second.
  reason="the sync engine has not sent it yet"
  started="$SECONDS"
  while [ $((SECONDS - started)) -lt "$SECONDS_BOUND" ]; do
    sleep 1
    answer && exit 0
  done
fi
case "$reason" in *agsy_*) reason="${reason%%agsy_*}(address withheld)" ;; esac
say queued "$reason"
