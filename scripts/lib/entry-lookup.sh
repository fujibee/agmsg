#!/usr/bin/env bash
# entry-lookup.sh -- the one place the entry command (entry.sh) asks "what state is this team in".
#
#   agmsg_entry_lookup <team>
#
# Sets, for the caller to read:
#   ENTRY_STATE   local       the team does not sync on demand; nothing was asked of a server
#                 ok          the server answered and nothing is left unsent
#                 old         the server refused this agmsg as too old
#                 revoked | expired | replaced | unapproved | not_allowed
#                             the server refused this machine's sign-in (told apart)
#                 unfinished  the round trip ended at its bound; mail may still be on the server
#                 unreachable the round trip failed for another reason
#   ENTRY_REASON  one line, no address; set when the state is not local or ok
#   ENTRY_BOUND   the bound in seconds that was used
#
# Stage 1 body: one bounded round trip (agmsg_fetch_round) and the reason it leaves. A later stage
# (a "who am I" answer from the server) replaces ONLY this function's body; entry.sh and its words
# stay. A typed entry never takes the 120 s bound of a hook run: 5 s by default, 60 at most
# (AGMSG_ENTRY_FETCH_SECONDS).
#
# Starts nothing itself beyond what agmsg_fetch_round starts (one `remote.sh fetch`).

_AGMSG_ENTRY_LOOKUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=fetch-team.sh
. "$_AGMSG_ENTRY_LOOKUP_DIR/fetch-team.sh"

# _agmsg_entry_classify <reason> -> prints a state word for a refusal line, or nothing.
_agmsg_entry_classify() {
  local r="$1"
  case "$r" in
    *"removed from the account"*|*"removed from the team"*|*device_revoked*) echo revoked ;;
    *"approval expired"*|*"approval ran out"*|*device_expired*) echo expired ;;
    *"signed in again elsewhere"*|*device_replaced*) echo replaced ;;
    *"not approved for this team"*|*"not allowed to use team"*|*grant_missing*) echo not_allowed ;;
    *"approved again"*|*"did not accept this machine"*|*"not signed in"*|*device_unapproved*|*unauthenticated*) echo unapproved ;;
    # Stage 2 only: nothing prints this refusal today; the version compare comes with the state answer.
    *"too old"*|*"client_too_old"*|*upgrade_required*|*"HTTP 426"*) echo old ;;
  esac
}

agmsg_entry_lookup() {
  local team="$1" rc=0 st="" value="${AGMSG_ENTRY_FETCH_SECONDS:-5}"
  ENTRY_STATE="" ENTRY_REASON=""
  case "$value" in ''|*[!0-9]*) value=5 ;; esac
  { [ "$value" -ge 1 ] && [ "$value" -le 60 ]; } || value=5
  ENTRY_BOUND="$value"
  if ! agmsg_team_syncs_on_demand "$team"; then ENTRY_STATE=local; return 0; fi
  agmsg_fetch_round "$team" "$ENTRY_BOUND" || rc=$?
  ENTRY_REASON="${AGMSG_FETCH_REASON:-}"
  # 3: the round trip finished and received; only an unsent message is left, which is the sender's
  # concern, not a reason to say the check failed (same reading as inbox.sh).
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]; then ENTRY_STATE=ok; ENTRY_REASON=""; return 0; fi
  st="$(_agmsg_entry_classify "$ENTRY_REASON")"
  if [ -n "$st" ]; then ENTRY_STATE="$st"; return 0; fi
  # 14: past --bound. 13: the round trip itself succeeded but a roster/read-position gap owed
  # since unlock is still not closed (scripts/remote.sh cmd_fetch) -- same "mail may still be
  # outstanding, do not claim nothing new" reading as 14, different cause.
  if [ "$rc" -eq 14 ] || [ "$rc" -eq 13 ] || [ "$rc" -eq 4 ]; then ENTRY_STATE=unfinished; else ENTRY_STATE=unreachable; fi
  return 0
}
