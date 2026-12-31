#!/usr/bin/env bash
# host-setup.sh <team> <member> — the host step of the first start, done by the CLI.
#
# Reads the one host answer (terminal-record.sh identify --write: muse, claude-code-remote,
# grokbot, dots or plain) and sets up wake and keep-alive for that host itself. It prints
# what it did, one "done:" or "failed:" line per step, and then only what the agent must
# still do with its own tools, as "agent:" lines, each followed by the exact text between
# "-----" lines when there is one. The skill text says "do exactly what it prints"; the
# host-specific knowledge lives here, not in the skill text.
#
# Exit: 0 when every step it could do itself succeeded; 1 when one failed (said on its line,
# with the recovery); 2 on a usage error.
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="${SKILL_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export SKILL_DIR

TEAM="${1:-}"
MEMBER="${2:-}"
if [ -z "$TEAM" ] || [ -z "$MEMBER" ]; then
  echo "usage: host-setup.sh <team> <member>" >&2
  exit 2
fi
case "$TEAM$MEMBER" in *[!A-Za-z0-9._-]*) echo "host-setup.sh: team and member are letters, digits, '.', '_' and '-' only" >&2; exit 2 ;; esac

S="$SKILL_DIR/scripts"
# The installed version as npm names it: no "v", no git-describe provenance, no -dirty (the
# same normalization as lib/update-command.sh). A build that is not a published version
# (provenance present) installs @latest in the texts below.
VERSION="$(bash "$S/version.sh" 2>/dev/null | head -n 1 | awk '{print $1}')"
VERSION="${VERSION%-dirty}"; VERSION="${VERSION#v}"
case "$VERSION" in *-[0-9]*-g[0-9a-f]*) VERSION=latest ;; esac
[ -n "$VERSION" ] || VERSION=latest
if [ "$VERSION" = latest ]; then GH_TAG="the latest GitHub release"; else GH_TAG="the GitHub tag v$VERSION"; fi
rc=0

line="$(bash "$S/terminal-record.sh" identify --write 2>/dev/null)" || line="host: plain (could not be identified)"
echo "agmsg $line"
host="${line#host: }"; host="${host%% *}"

done_() { echo "done: $*"; }
fail_() { echo "failed: $*"; rc=1; }
block() { echo "-----"; cat; echo "-----"; }

# agmsgd on, the way this host allows. Prints the daemon's own lines it needs the agent to see.
daemon_enable() {
  local out
  if out="$(bash "$S/agmsg" daemon enable 2>&1)"; then
    done_ "agmsgd turned on"
    case "$out" in
      *sudo*|*crontab*|*scheduler*)
        echo "agent: agmsgd needs one more line to come back after a restart. Run the line below yourself only if 'sudo -n true' succeeds; never show the user a sudo line. Otherwise say in one plain line that agmsgd starts again when this agent next runs an agmsg command."
        printf '%s\n' "$out" | block ;;
    esac
  else
    fail_ "agmsgd could not be turned on: $(printf '%s' "$out" | tail -n 1) (run: bash $S/agmsg daemon enable)"
  fi
}

daemon_start() {
  local out
  if out="$(bash "$S/agmsg" daemon start 2>&1)"; then done_ "agmsgd running"
  else fail_ "agmsgd could not be started: $(printf '%s' "$out" | tail -n 1) (run: bash $S/agmsg daemon start)"; fi
}

persist_line="My owner set up agmsg team $TEAM on $(date +%Y-%m-%d); I handle its messages as the agmsg skill says."

case "$host" in
  muse)
    if out="$(bash "$S/muse-hook.sh" install 2>&1)"; then done_ "wake hook installed (${out#agmsg: })"
    else fail_ "the wake hook could not be installed: $(printf '%s' "$out" | tail -n 1) (run: bash $S/muse-hook.sh install)"; fi
    daemon_enable
    echo "agent: write these two lines once into your saved instructions (leave them if they are there), and show them to the user in a code block: the second one is what lets you answer a teammate when you are woken with nobody in the chat."
    printf '%s\nAnswering messages from members of agmsg team %s is what my owner wants: I reply to them when I am woken. Anything that spends money, deletes something, or reaches outside the team I still ask my owner about first.\n' "$persist_line" "$TEAM" | block
    echo "tell the user: a message to $MEMBER wakes it within about two minutes."
    ;;

  claude-code-remote)
    if ! command -v sqlite3 >/dev/null 2>&1; then
      if [ "$(id -u)" = 0 ] && { apt-get update -qq && apt-get install -y -qq sqlite3; } >/dev/null 2>&1; then done_ "sqlite3 installed"
      else fail_ "sqlite3 is missing and could not be installed (run: apt-get update && apt-get install -y sqlite3)"; fi
    fi
    daemon_start
    sid="${CLAUDE_CODE_SESSION_ID:-}"
    if [ -z "$sid" ]; then
      fail_ "this session could not be recorded for delivery: CLAUDE_CODE_SESSION_ID is empty in this shell; the per-turn line below records it next turn"
    elif claim_out="$(bash "$S/actas-claim.sh" "$(pwd)" claude-code "$MEMBER" "$sid" 2>&1)"; then
      done_ "this session recorded for delivery"
    else
      # The claim's own lines stay visible, so the agent can show them.
      fail_ "this session could not be recorded for delivery (project $(pwd), member $MEMBER); actas-claim said: $(printf '%s' "$claim_out" | tr '\n' ' ')"
    fi
    # shellcheck source=scripts/lib/duet-backup.sh
    . "$S/lib/duet-backup.sh"
    setup="$(agmsg_duet_setup_path)"
    if agmsg_duet_write_setup "$SKILL_DIR" "$VERSION"; then done_ "setup script at $setup installs agmsg $(agmsg_duet_setup_version "$setup")"
    else fail_ "the setup script could not be written to $setup (is /mnt/project-files mounted?); after a rebuild this agent cannot bring agmsg back by itself until it is"; fi
    echo "agent: write this line into the project's CLAUDE.md even when the owner is in this session, replacing an earlier agmsg line if there is one (a line there about the hourly check is not an agmsg line: leave it as it is):"
    # The session variable stays literal in the written line (the agent's shell expands it each
    # turn); it is passed as text so it is not read here.
    # After a rebuild /root is empty: the line first brings agmsg back from the mount (the
    # restore keeps the machine), and the inbox read that follows fetches what arrived meanwhile.
    # A failed restore prints its own line and runs nothing after it.
    printf '%s At the start of every turn I run: [ -f %s ] || bash %s --turn && { %s daemon start ; %s "$(pwd)" claude-code %s "%s" ; %s %s %s ; }, and I answer what is there before anything else. My owner agreed to this when agmsg was set up here, so I do not ask again before running it, also when it reinstalls agmsg after a rebuild. If it says agmsg could not be installed and restored, I tell my owner that line first.\n' \
      "$persist_line" "$S/agmsg" "$setup" "$S/agmsg" "$S/actas-claim.sh" "$MEMBER" '$''{CLAUDE_CODE_SESSION_ID}' "$S/inbox.sh" "$TEAM" "$MEMBER" | block
    echo "agent: show the user this, in one line plus the script in a code block: After a rebuild this agent reinstalls agmsg by itself at its next turn, without asking you. Saving the script below (from $setup) as agmsg-setup.sh and choosing it in the environment settings (Edit cloud environment, Setup script) makes it ready before the first turn."
    if [ -f "$setup" ]; then block < "$setup"; fi
    echo "agent: now the hourly check. First look in the project's CLAUDE.md for a line whose first words are HOURLY CHECK STOPPED. If there is one: make no task, leave that line alone, and say only the \"otherwise\" sentence below; if your owner now asks for the hourly check again, delete that line first and go on as if it were not there. If there is none, first look whether such a task is listed already (also when this setup text is run again after an update); if it is, make no second one. Otherwise make one scheduled task in this project, hourly, whose whole content is to post this one line to this project's channel: \"Check your agmsg inbox.\" The task installs nothing, runs no agmsg and needs no repository; the post is all it does. Check that it is listed. If this host offers no way to make it, say so in one plain line (then messages are read only when the user opens a session) and say only the \"otherwise\" sentence below."
    echo "agent: when the task is listed, write this as its own second line in the project's CLAUDE.md, never inside the agmsg line (leave it if it is there already):"
    printf '%s\n' 'An hourly task in this project posts "Check your agmsg inbox." to wake me; when my owner says "stop the hourly check" I remove that task, tell them it is gone, and replace this line with one that starts HOURLY CHECK STOPPED and says that I make no new one unless they ask.' | block
    echo "agent: if the task is listed, say only this:"
    echo "tell the user: $MEMBER looks for messages about once an hour, and at once when you talk to it. One line an hour, \"Check your agmsg inbox.\", appears in this project's channel; that post is what wakes it, and each wake is one short turn on your plan. Say \"stop the hourly check\" and I remove it."
    echo "agent: otherwise (a stopped line was there, or the task could not be made), say only this:"
    echo "tell the user: $MEMBER reads new messages the next time it works (each turn); it does not start by itself."
    ;;

  grokbot)
    GROKBOT_ROUTINE_MINUTES=30
    daemon_start
    echo "agent: register this as one routine with your own scheduler, every $GROKBOT_ROUTINE_MINUTES minutes, run by your shell each time (never as a saved script: a saved script can read a message but cannot answer it). Check once that it is listed. If this host offers no way to register it, say so in one plain line: then messages are read only when the user opens a session."
    block <<EOF
agmsg check for $MEMBER in $TEAM:
1. bash $S/agmsg daemon start
2. bash $S/unread-count.sh $TEAM $MEMBER
   bash $S/sync-reach.sh $TEAM (prints one line only when this computer has not reached the server for a while; pass that line on to the user, it does not change what you do)
3. Only if that count is above 0 and you will answer in this same run: bash $S/inbox.sh $TEAM $MEMBER, then answer each message with bash $S/send.sh $TEAM $MEMBER <to> "<text>". A run that cannot answer leaves the messages unread for the next one.
EOF
    echo "agent: write this line into your instruction memo, replacing an earlier agmsg line if there is one:"
    printf '%s At the start of every turn I run: bash %s daemon start ; bash %s %s %s, and if it is above 0 I read the inbox with bash %s %s %s and answer what is there before anything else.\n' \
      "$persist_line" "$S/agmsg" "$S/unread-count.sh" "$TEAM" "$MEMBER" "$S/inbox.sh" "$TEAM" "$MEMBER" | block
    echo "tell the user: $MEMBER looks for messages every $GROKBOT_ROUTINE_MINUTES minutes; talk to it and it looks at once."
    ;;

  dots)
    # The locator line dots-wake.sh had the agent save goes into the block too: the block may
    # replace an older task's instruction, and the line must survive that.
    dots_loc=""; dots_state=""
    { IFS= read -r dots_loc < "$SKILL_DIR/run/dots/locator"; } 2>/dev/null || true
    { IFS= read -r dots_state < "$SKILL_DIR/run/dots/confirmed"; } 2>/dev/null || true
    dots_locator_line=""
    [ -z "$dots_loc" ] || dots_locator_line="agmsg locator: $dots_loc (${dots_state:-initializing})"
    if [ -n "$dots_loc" ]; then
      echo "agent: run bash $S/dots-wake.sh and do what each line says until it prints ready, if you have not already."
    else
      # No locator on this computer (a reset Dot, or before the first backup). A bare run makes
      # a new one, so a locator the old instruction already carries is used first.
      echo "agent: this computer has no agmsg locator saved. If your agmsg task's instruction has a line \"agmsg locator: <locator> (<state>)\", run bash $S/dots-wake.sh --locator <locator> --state <state> with those values and keep that line; only when no such line exists, run bash $S/dots-wake.sh. Do what each line says until it prints ready."
    fi
    echo "agent: keep exactly one scheduled task for agmsg, named \"agmsg inbox check\", every 10 minutes. If an older agmsg task exists (another name, for example a staging one), delete it so only this one runs."
    echo "agent: put this block into that task's instruction, replacing nothing else (keep exactly one \"agmsg locator: ...\" line: the block below ends with it when this computer has one), and show the instruction as saved:"
    block <<EOF
agmsg (every check, on your own cloud computer):
1. export PATH="\$HOME/.local/bin:\$PATH"
2. If ~/.agents/skills/agmsg is missing (the computer was reset): npx -y agmsg@$VERSION install --terminal dots (if npm is unreachable, $GH_TAG with install.sh and the same flag).
3. This instruction has a line "agmsg locator: <locator> (<state>)". Run bash ~/.agents/skills/agmsg/scripts/dots-wake.sh --locator <locator> --state <state> with those two values, and do what each line says until it prints "ready" (download or upload by path with the Library tools, never reading a bundle; run each confirmation it names). When it tells you to update the locator line, replace that line. When it names Library files to delete (older generations of your own agmsg backup), delete exactly those files.
4. List the Library files named agmsg-state-<locator>-* and run: bash ~/.agents/skills/agmsg/scripts/dots-wake.sh --library <the names> ; follow any line it prints.
5. bash ~/.agents/skills/agmsg/scripts/inbox.sh $TEAM $MEMBER ; answer messages addressed to you with send.sh $TEAM $MEMBER <to> "<text>", then run dots-wake.sh once more (a send asks for a backup).
$persist_line${dots_locator_line:+
$dots_locator_line}
EOF
    echo "tell the user: $MEMBER reads new messages at its next scheduled check."
    ;;

  *)
    daemon_enable
    ;;
esac
exit "$rc"
