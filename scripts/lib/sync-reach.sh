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
# The present time is read once by the caller and handed in (agmsg_sync_reach_line <team> <now>): the
# per-turn hook calls this for every team and must not start a process per team. Without it the
# function uses bash's own EPOCHSECONDS (bash 5) and only else one `date`.
#
# Cost per team, counted by tracing a hook call (execve = program started, subshell = a
# $(...) that forks bash without starting a program):
#   no binding, held, disconnected or a fresh stamp: 0 programs, 2 to 4 subshells (the root,
#     the JSON string reads and the stamp's seconds are small functions called through $(...));
#   a printed line: still 0 programs on bash 4.2 or newer (the local time comes from printf's
#     own formatter); on bash 3.2 one `date`.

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

# _agmsg_reach_epoch <iso utc time> -> seconds since the epoch, by shell arithmetic (no process).
# Only the shape the engine writes is read: YYYY-MM-DDTHH:MM:SS with an optional fraction and Z.
_agmsg_reach_epoch() {
  local t="${1%%.*}" y m d hh mm ss era yoe doy doe
  t="${t%Z}"
  case "$t" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  y=$((10#${t:0:4})); m=$((10#${t:5:2})); d=$((10#${t:8:2}))
  hh=$((10#${t:11:2})); mm=$((10#${t:14:2})); ss=$((10#${t:17:2}))
  [ "$m" -ge 1 ] && [ "$m" -le 12 ] && [ "$d" -ge 1 ] && [ "$d" -le 31 ] || return 1
  [ "$y" -ge 1970 ] || return 1
  if [ "$m" -le 2 ]; then y=$((y - 1)); fi
  era=$((y / 400))
  yoe=$((y - era * 400))
  if [ "$m" -gt 2 ]; then doy=$(( (153 * (m - 3) + 2) / 5 + d - 1 )); else doy=$(( (153 * (m + 9) + 2) / 5 + d - 1 )); fi
  doe=$((yoe * 365 + yoe / 4 - yoe / 100 + doy))
  printf '%s' $(( (era * 146097 + doe - 719468) * 86400 + hh * 3600 + mm * 60 + ss ))
}

# _agmsg_reach_local_clock <epoch> -> "MM-DD HH:MM" in this computer's time
# _agmsg_reach_has_string <json> <key> -> 0 when "key": "<at least one character>" is in it
_agmsg_reach_has_string() {
  case "$1" in
    *"\"$2\":\""[!\"]*|*"\"$2\": \""[!\"]*) return 0 ;;
  esac
  return 1
}

_agmsg_reach_local_clock() {
  # bash's own formatter first (4.2 and newer: no process); else BSD date -r, else GNU date -d.
  printf '%(%m-%d %H:%M)T\n' "$1" 2>/dev/null && return 0
  date -r "$1" '+%m-%d %H:%M' 2>/dev/null || date -d "@$1" '+%m-%d %H:%M' 2>/dev/null
}

agmsg_sync_reach_line() {
  local team="${1:-}" root run config stamp_iso stamp_epoch now="${2:-}" elapsed limit ago clock reason state
  case "$team" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
  root="$(_agmsg_reach_root)"
  run="$root/run"
  config="$root/teams/$team/config.json"
  [ -f "$config" ] || return 0
  local binding
  binding="$(<"$config")" 2>/dev/null || return 0
  # A team that does not sync with a server here, or one that was disconnected, has nothing to reach.
  # "Bound" means a real binding: an endpoint and a connect time as non-empty strings. An absent key,
  # null, {} or a half-written one has no server to reach.
  case "$binding" in *'"remote_binding"'*) ;; *) return 0 ;; esac
  _agmsg_reach_has_string "$binding" endpoint || return 0
  _agmsg_reach_has_string "$binding" connected_at || return 0
  case "$binding" in *'"disconnected_at": "'*|*'"disconnected_at":"'*) return 0 ;; esac
  [ ! -e "$run/sync-supervisor/$team.hold" ] || return 0

  limit="${SYNC_REACH_LIMIT_SECONDS:-900}"
  case "$limit" in ''|*[!0-9]*) limit=900 ;; esac
  case "$now" in ''|*[!0-9]*) now="${EPOCHSECONDS:-}" ;; esac
  case "$now" in ''|*[!0-9]*) now="$(date +%s)" || return 0 ;; esac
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
    elif [ "$elapsed" -lt 7200 ]; then ago="1 hour"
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
