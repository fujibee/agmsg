#!/usr/bin/env bash
set -uo pipefail

# Usage: entry.sh [--many] <team> <agent> [--notice-nonce <nonce>]
#
# What /agmsg runs first. It looks once, then says ONE sentence about this team, then prints the
# mail text (inbox.sh) when there is any. It repairs only what the look shows broken, and only
# AFTER the answer is printed, so nobody waits on a repair for the answer:
#   - agmsgd is turned on but not running      -> `agmsg daemon start`
#   - the Muse inbox hook is missing (Muse)    -> `muse-hook.sh install`
#   - on Duet, agmsgd life support runs last   (lib/duet-life.sh)
# It never updates agmsg, signs a machine in, or joins a team: those need the user, and the
# sentence names the one command. A check that did not finish says "I could not check".
#
# --many: this agent is in several teams; the sentence starts with the team's name.
# --notice-nonce: forward the daemon notice nonce to inbox.sh so it is acknowledged.
# Exit status is 0 unless the call itself is wrong (2); a failed check is a sentence.
#
# The look is agmsg_entry_lookup (lib/entry-lookup.sh): one bounded round trip, 5 s by default and
# 60 at most (AGMSG_ENTRY_FETCH_SECONDS), never the 120 s a hook run may use.
# Process starts, healthy typed entry, one team: the same one `remote.sh fetch` an inbox does today
# (its own process tree) plus one inbox.sh (local read only, AGMSG_INBOX_SKIP_FETCH=1); the
# sentence and the host line are builtins.

MANY=false
NOTICE_NONCE=""
if [ "${1:-}" = "--many" ]; then MANY=true; shift; fi
TEAM="${1:-}"
AGENT="${2:-}"
if [ -z "$TEAM" ] || [ -z "$AGENT" ]; then
  echo "Usage: entry.sh [--many] <team> <agent> [--notice-nonce <nonce>]" >&2
  exit 2
fi
shift 2
while [ "$#" -gt 0 ]; do
  case "$1" in
    --notice-nonce)
      if [[ ! "${2:-}" =~ ^[A-Za-z0-9-]{1,80}$ ]]; then
        echo "agmsg: --notice-nonce requires a notice nonce" >&2
        exit 2
      fi
      NOTICE_NONCE="$2"
      shift 2
      ;;
    *)
      echo "agmsg: unknown entry option: $1" >&2
      exit 2
      ;;
  esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="${SCRIPT_DIR%/scripts}"
# shellcheck source=lib/entry-lookup.sh
. "$SCRIPT_DIR/lib/entry-lookup.sh"
# shellcheck source=lib/shquote.sh
. "$SCRIPT_DIR/lib/shquote.sh"
# shellcheck source=lib/update-command.sh
. "$SCRIPT_DIR/lib/update-command.sh"
# shellcheck source=lib/duet-life.sh
. "$SCRIPT_DIR/lib/duet-life.sh"
# shellcheck source=lib/sqlite-output.sh
. "$SCRIPT_DIR/lib/sqlite-output.sh"

# Nothing run for the look may start agmsgd itself before the answer is out; Duet's life support
# runs once, below, after it.
export AGMSG_DUET_LIFE_INNER=1

terminal=""
{ IFS= read -r terminal < "$SKILL_DIR/run/install-terminal"; } 2>/dev/null || true
terminal="${terminal%$'\r'}"

agmsg_entry_lookup "$TEAM"

# The local read: what this machine holds, not read from the server again. The read-mark state
# comes back in a status file (one word), never from the text.
# Allocated exclusively (mktemp), removed by the trap; if none can be made the read-mark state is
# "unknown" and the sentence says so instead of guessing.
status_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-entry.XXXXXX" 2>/dev/null)" || status_file=""
[ -z "$status_file" ] || trap 'rm -f "$status_file"' EXIT
inbox_rc=0
inbox_args=("$TEAM" "$AGENT")
[ -z "$NOTICE_NONCE" ] || inbox_args+=(--notice-nonce "$NOTICE_NONCE")
inbox_text="$(AGMSG_INBOX_STATUS_FILE="$status_file" AGMSG_INBOX_SKIP_FETCH=1 AGMSG_INBOX_SKIP_FETCH_NOTE="$([ "${ENTRY_STATE:-}" = ok ] || [ "${ENTRY_STATE:-}" = local ] || printf '%s' "${ENTRY_REASON:-no answer}")" bash "$SCRIPT_DIR/inbox.sh" "${inbox_args[@]}" 2>&1)" || inbox_rc=$?
mark_status=none
if [ -z "$status_file" ]; then mark_status=unknown
elif [ -s "$status_file" ]; then { IFS= read -r mark_status < "$status_file"; } 2>/dev/null || true; fi
unread=0
while IFS= read -r l || [ -n "$l" ]; do
  case "$l" in [0-9]*" new message(s):"*) unread="${l%% *}"; break ;; esac
done <<< "$inbox_text"
case "$unread" in ''|*[!0-9]*) unread=0 ;; esac

lead=""
$MANY && lead="$TEAM: "
reapprove="bash $(agmsg_shq "$SCRIPT_DIR/remote.sh") reapprove $(agmsg_shq "$TEAM")"

waiting() {   # <n> -> "3 messages waiting" / "1 message waiting"
  if [ "$1" -eq 1 ]; then printf '1 message waiting'; else printf '%s messages waiting' "$1"; fi
}

host_tail() {
  case "$terminal" in
    muse) printf ' New mail that arrives while we talk shows up within about 30 s.' ;;
    grokbot|dots) printf ' New mail shows up at the next scheduled check, or ask me.' ;;
    claude-code-remote) printf ' I check each time you write to me.' ;;
  esac
}

# An approval the user needs is always shown. Each team that needs one gets its link from its own
# `reapprove --link-only` run; the saved request is reused, so a repeated entry shows the link again
# and opens no new request. Nothing is remembered between runs and no link is merged with another
# team's: which organisation an approval covers is not known here.
approve_tail() {   # <lead-in> -> what to do next, in one clause
  printf '%s Open the approval link below, then run: %s (it finishes the same approval).' "$1" "$reapprove"
}

sentence=""
case "${ENTRY_STATE:-}" in
  ok|local)
    if [ "$unread" -gt 0 ]; then
      sentence="$(waiting "$unread")."
      # What happened to the read mark, from inbox.sh's status word.
      case "$mark_status" in
        confirmed) sentence="$sentence The sender sees them as read." ;;
        not_confirmed) sentence="$sentence Read here, not confirmed to the sender yet; it is sent at the next check." ;;
        failed) sentence="$sentence I could not record them as read here, so they may show again." ;;
        unknown) sentence="$sentence I could not tell whether the read mark was sent." ;;
      esac
    elif [ "${ENTRY_STATE:-}" = ok ]; then
      sentence="agmsg is working: signed in, checked just now, nothing waiting."
    else
      sentence="agmsg is working: nothing waiting."
    fi
    sentence="$sentence$(host_tail)" ;;
  old)
    # Name a command only when npm has a newer version: reinstalling the version this machine
    # already has would change nothing and stop a live agmsgd for the length of the install.
    if _agmsg_upd="$(bash "$SCRIPT_DIR/update-command.sh" --newer-only 2>/dev/null)" && [ -n "$_agmsg_upd" ]; then
      sentence="agmsg here is too old for this server. Update with: $_agmsg_upd"
    else
      sentence="agmsg here is too old for this server, and no newer release is published yet (or npm could not be read). Ask again later."
    fi ;;
  revoked)
    sentence="$(approve_tail "This machine was removed from your agmsg cloud, so it cannot read mail.")" ;;
  expired)
    sentence="$(approve_tail "This machine was not used for 90 days and its approval ran out.")" ;;
  replaced)
    sentence="$(approve_tail "This machine was signed in again elsewhere; this copy no longer reads mail. If this copy should be the machine:")" ;;
  unapproved)
    sentence="$(approve_tail "This machine is not signed in yet.")" ;;
  not_allowed)
    sentence="This machine is not allowed to use this team on that server; ask the team owner, then run: bash $(agmsg_shq "$SCRIPT_DIR/remote.sh") grant-add $(agmsg_shq "$TEAM")" ;;
  unfinished)
    sentence="I could not check: the round trip did not finish within ${ENTRY_BOUND:-5} s, and mail may still be on the server. This machine had $(waiting "$unread")." ;;
  *)
    sentence="I could not check: ${ENTRY_REASON:-the server did not answer}. This machine had $(waiting "$unread")." ;;
esac
if [ "$inbox_rc" -ne 0 ]; then
  first=""; while IFS= read -r first || [ -n "$first" ]; do [ -z "$first" ] || break; done <<< "$inbox_text"
  sentence="I could not check: reading this machine's mail failed (${first:-exit $inbox_rc})."
fi
printf '%s%s\n' "$lead" "$sentence"
if [ "$inbox_rc" -eq 0 ] && [ "$unread" -gt 0 ] && [ -n "$inbox_text" ]; then printf '%s\n' "$inbox_text"; fi

# ---- the approval link, right after the answer (one request, one poll, then it returns) ----
case "${ENTRY_STATE:-}" in
  revoked|expired|replaced|unapproved)
    if link_err="$(bash "$SCRIPT_DIR/remote.sh" reapprove --link-only "$TEAM" 2>&1 </dev/null)"; then
      printf '%s\n' "$link_err"
    else
      last=""; while IFS= read -r l || [ -n "$l" ]; do [ -z "$l" ] || last="$l"; done <<< "$link_err"
      printf 'I could not open an approval: %s\n' "${last#agmsg: }"
    fi ;;
esac

# ---- repairs, after the answer ----
repaired=""
# agmsgd: turned on (install.db intent) but its heartbeat is missing or old.
hb="$SKILL_DIR/run/agmsgd-heartbeat.json"
daemon_down=true
if [ -f "$hb" ]; then
  hb_at="$(stat -c %Y "$hb" 2>/dev/null || stat -f %m "$hb" 2>/dev/null)" || hb_at=0
  case "$hb_at" in ''|*[!0-9]*) hb_at=0 ;; esac
  now="$(date +%s)"
  [ $((now - hb_at)) -ge 60 ] || daemon_down=false
fi
if $daemon_down && [ -f "$SKILL_DIR/run/install.db" ] && command -v sqlite3 >/dev/null 2>&1 \
   && [ "$terminal" != claude-code-remote ]; then
  intent="" intent_err=""
  if intent="$(agmsg_sqlite_capture_ro "$SKILL_DIR/run/install.db" -cmd '.timeout 100' 'SELECT desired FROM daemon_intent;')"; then
    :
  else
    intent_err="$intent"
    intent=""
  fi
  if [ "$intent" = on ]; then
    if err="$(bash "$SKILL_DIR/scripts/agmsg" daemon start 2>&1 >/dev/null </dev/null)"; then
      repaired="agmsgd was stopped; I started it."
    else
      repaired="agmsgd is turned on but not running, and starting it failed ($(printf '%s' "$err" | tail -n 1)). Run: bash $(agmsg_shq "$SKILL_DIR/scripts/agmsg") daemon start"
    fi
  elif [ -n "$intent_err" ]; then
    repaired="I could not tell whether agmsgd is turned on: $intent_err"
  fi
fi
# Muse: the inbox hook is what wakes it; put it back when it is missing.
if [ "$terminal" = muse ] && [ -f "$SCRIPT_DIR/muse-hook.sh" ]; then
  case "$(bash "$SCRIPT_DIR/muse-hook.sh" status 2>/dev/null)" in
    "muse hook: installed"*) ;;
    *)
      if bash "$SCRIPT_DIR/muse-hook.sh" install >/dev/null 2>&1; then
        repaired="${repaired:+$repaired }The Muse inbox hook was missing; I put it back."
      else
        repaired="${repaired:+$repaired }The Muse inbox hook is missing and putting it back failed. Run: bash $(agmsg_shq "$SCRIPT_DIR/muse-hook.sh") install"
      fi ;;
  esac
fi
[ -z "$repaired" ] || printf '%s\n' "$repaired"

# Duet: agmsgd life support, last. (A start is idempotent and rate limited to once a minute.)
unset AGMSG_DUET_LIFE_INNER
agmsg_duet_life_support "$SKILL_DIR"
exit 0
