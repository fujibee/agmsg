#!/usr/bin/env bash
# sync-reach.sh -- one line for a team that has not reached its server for a while.
#
#   agmsg_sync_reach_line <team>
#
# Prints nothing, or one line (two when the engine's own last error names the
# cause) saying that this computer has not reached the agmsg server since a time,
# and that newer messages may be waiting there. It reads two small files the sync
# engine already writes and starts no network request:
#
#   run/remote-sync.<team>.cycles.json   "last_success_at": the last round trip
#                                        that reached the server and finished
#   run/sync-supervisor/<team>.json      the supervisor's own state and reason
#
# Nothing is printed when
#   - the team does not sync with a server here, or the person has disconnected it
#     or stopped its sync (a hold file): there is nothing to reach;
#   - the last good round trip is less than 15 minutes old (SYNC_REACH_LIMIT_SECONDS
#     in the environment shortens it for a test);
#   - the stamp lies in the future (the clock went back): nobody can say.
#
# A read after a sleep shows the line for as long as the engine has not finished its
# first round: it is true, and the next look has no line. No second signal is kept.
#
# Process launches: one `date` for the present time, one for the stamp, one for its
# local clock form -- only when a stamp exists and is old. Otherwise none.

_agmsg_reach_root() {
  if [ -n "${AGMSG_SYNC_CONNECTION_DIR:-}" ]; then printf '%s' "$AGMSG_SYNC_CONNECTION_DIR"
  elif [ -n "${SKILL_DIR:-}" ]; then printf '%s' "$SKILL_DIR"
  else (cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd); fi
}

# _agmsg_reach_json_string <file> <key> -> the first string value of "key" in a one-line JSON file
_agmsg_reach_json_string() {
  local file="$1" key="$2" text
  [ -f "$file" ] || return 1
  text="$(<"$file")" 2>/dev/null || return 1
  case "$text" in *"\"$key\":\""*) ;; *) return 1 ;; esac
  text="${text#*\"$key\":\"}"
  printf '%s' "${text%%\"*}"
}

# _agmsg_reach_epoch <iso utc time> -> seconds since the epoch
_agmsg_reach_epoch() {
  local t="${1%%.*}"
  t="${t%Z}"
  date -u -d "${t}Z" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%S' "$t" +%s 2>/dev/null
}

# _agmsg_reach_local_clock <epoch> -> "MM-DD HH:MM" in this computer's time
_agmsg_reach_local_clock() {
  date -d "@$1" '+%m-%d %H:%M' 2>/dev/null || date -r "$1" '+%m-%d %H:%M' 2>/dev/null
}

agmsg_sync_reach_line() {
  local team="${1:-}" root run config stamp_iso stamp_epoch now elapsed limit ago clock reason state
  case "$team" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  root="$(_agmsg_reach_root)"
  run="$root/run"
  config="$root/teams/$team/config.json"
  [ -f "$config" ] || return 0
  local binding
  binding="$(<"$config")" 2>/dev/null || return 0
  # A team that does not sync with a server here, or one that was disconnected, has nothing to reach.
  case "$binding" in *'"remote_binding"'*) ;; *) return 0 ;; esac
  case "$binding" in *'"disconnected_at": "'*|*'"disconnected_at":"'*) return 0 ;; esac
  [ ! -e "$run/sync-supervisor/$team.hold" ] || return 0

  limit="${SYNC_REACH_LIMIT_SECONDS:-900}"
  case "$limit" in ''|*[!0-9]*) limit=900 ;; esac
  now="$(date +%s)" || return 0
  stamp_iso="$(_agmsg_reach_json_string "$run/remote-sync.$team.cycles.json" last_success_at)" || stamp_iso=""
  if [ -z "$stamp_iso" ]; then
    printf '%s\n' "This computer has not reached the agmsg server yet. Newer messages may be waiting there."
  else
    stamp_epoch="$(_agmsg_reach_epoch "$stamp_iso")" || return 0
    case "$stamp_epoch" in ''|*[!0-9]*) return 0 ;; esac
    elapsed=$((now - stamp_epoch))
    [ "$elapsed" -ge 0 ] || return 0
    [ "$elapsed" -ge "$limit" ] || return 0
    if [ "$elapsed" -lt 3600 ]; then ago="$((elapsed / 60)) minutes"
    elif [ "$elapsed" -lt 172800 ]; then ago="$((elapsed / 3600)) hours"
    else ago="$((elapsed / 86400)) days"; fi
    clock="$(_agmsg_reach_local_clock "$stamp_epoch")" || clock="$stamp_iso"
    printf '%s\n' "This computer has not reached the agmsg server since $clock ($ago ago). Newer messages may be waiting there."
  fi
  # The supervisor's own last words, when it has some that name a cause: shown as it said them.
  state="$(_agmsg_reach_json_string "$run/sync-supervisor/$team.json" state)" || state=""
  reason="$(_agmsg_reach_json_string "$run/sync-supervisor/$team.json" reason)" || reason=""
  case "$state" in ''|running|starting) ;; *)
    if [ -n "$reason" ]; then
      case "$reason" in *[![:print:]]*|*'\'*) ;; *) printf '%s\n' "$reason" ;; esac
    fi ;;
  esac
  return 0
}
