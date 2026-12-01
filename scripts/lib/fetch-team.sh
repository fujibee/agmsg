#!/usr/bin/env bash
# A team that syncs on demand (`remote.sh sync-mode <team> fetch`) has no engine:
# send and inbox run one bounded round trip themselves. This is the shared part.
# Everything here is a shell builtin except the one `remote.sh fetch` call.

_AGMSG_FETCH_TEAM_SRC="${BASH_SOURCE[0]:-$0}"
case "$_AGMSG_FETCH_TEAM_SRC" in */*) _AGMSG_FETCH_TEAM_DIR="${_AGMSG_FETCH_TEAM_SRC%/*}" ;; *) _AGMSG_FETCH_TEAM_DIR=. ;; esac
unset _AGMSG_FETCH_TEAM_SRC

# agmsg_team_syncs_on_demand <team> -> 0 when the team's mode record says fetch.
agmsg_team_syncs_on_demand() {
  local root="${AGMSG_SYNC_CONNECTION_DIR:-$_AGMSG_FETCH_TEAM_DIR/../..}" mode=""
  [ -f "$root/run/remote-sync.$1.mode" ] && { IFS= read -r mode < "$root/run/remote-sync.$1.mode" || true; }
  [ "${mode%$'\r'}" = fetch ]
}

# agmsg_fetch_round <team> <seconds>
# One bounded round trip. Sets AGMSG_FETCH_REASON (one line, no address) and
# returns 0 only when the server acknowledged what was queued and at least one
# message went out; anything else is "not acknowledged", with the reason.
agmsg_fetch_round() {
  local team="$1" seconds="$2" remote="$_AGMSG_FETCH_TEAM_DIR/../remote.sh" out="" err_file rc=0 line=""
  AGMSG_FETCH_REASON=""
  # shellcheck disable=SC2034  # read by send.sh, which sources this file
  AGMSG_FETCH_SENT=0
  [ -f "$remote" ] || { AGMSG_FETCH_REASON="remote.sh is not installed here"; return 1; }
  err_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-round.XXXXXX")" || { AGMSG_FETCH_REASON="no temporary file could be made"; return 1; }
  out="$(bash "$remote" fetch "$team" --bound "$seconds" --no-keys 2>"$err_file")" || rc=$?
  while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || AGMSG_FETCH_REASON="$line"; done < "$err_file"
  rm -f "$err_file"
  AGMSG_FETCH_REASON="${AGMSG_FETCH_REASON#agmsg: }"
  case "$rc" in
    0)
      # shellcheck disable=SC2034  # read by send.sh, which sources this file
      [[ "$out" =~ sent\ ([0-9]+) ]] && AGMSG_FETCH_SENT="${BASH_REMATCH[1]}"
      return 0 ;;
    75) AGMSG_FETCH_REASON="another fetch of this team is running" ;;
    14) AGMSG_FETCH_REASON="the server did not answer within ${seconds}s" ;;
    *) [ -n "$AGMSG_FETCH_REASON" ] || AGMSG_FETCH_REASON="the round trip failed (exit $rc)" ;;
  esac
  return "$rc"
}

# agmsg_fetch_bound <variable name> <default> -> a whole number of seconds, 1..60
agmsg_fetch_bound() {
  local value="${!1:-}"
  case "$value" in ''|*[!0-9]*) value="$2" ;; esac
  { [ "$value" -ge 1 ] && [ "$value" -le 60 ]; } || value="$2"
  printf '%s' "$value"
}
