#!/usr/bin/env bats
# host-setup.sh: the host step of the first start, done by the CLI from the one host answer.
# The agmsg daemon command, the Muse hook installer and the session claim are stubbed: these
# tests check what host-setup decides and prints, not the daemon itself.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  mkdir -p "$TEST_SKILL_DIR/run"
  unset TMUX TMUX_PANE JARVIS_HATCHLING_ID CLAUDE_CODE_REMOTE GROK_BOT_CLAIM_PRINCIPAL AGMSG_TERMINAL_DRIVER CLAUDE_CODE_SESSION_ID
  CALLS="$BATS_TEST_TMPDIR/calls"; : > "$CALLS"; export CALLS
  for s in agmsg muse-hook.sh actas-claim.sh; do
    printf '#!/usr/bin/env bash\necho "%s $*" >> "$CALLS"\n[ "$1" = install ] && echo "agmsg: muse hook installed (agmsg-wake, every 30s)"\nexit 0\n' "$s" > "$SCRIPTS/$s"
    chmod +x "$SCRIPTS/$s"
  done
  printf '#!/usr/bin/env bash\necho "1.10.0-rc.22"\n' > "$SCRIPTS/version.sh"
  mkdir -p "$BATS_TEST_TMPDIR/mnt"
  export AGMSG_DUET_SETUP_PATH="$BATS_TEST_TMPDIR/mnt/agmsg-setup.sh"
}

teardown() { teardown_test_env; }

hs() { bash "$SCRIPTS/host-setup.sh" "$@"; }

@test "host setup: a usage error names the arguments" {
  run hs
  [ "$status" -eq 2 ]
  grep -Fq 'usage: host-setup.sh <team> <member>' <<<"$output"
  run hs 'my team' x
  [ "$status" -eq 2 ]
}

@test "host setup: plain turns agmsgd on and asks the agent for nothing host-specific" {
  run hs my-agents laptop
  [ "$status" -eq 0 ]
  grep -Fq 'agmsg host: plain' <<<"$output"
  grep -Fq 'done: agmsgd turned on' <<<"$output"
  grep -Fxq 'agmsg daemon enable' "$CALLS"
  if grep -q '^agent:' <<<"$output"; then return 1; fi
}

@test "host setup: Muse installs the wake hook and turns agmsgd on itself, then gives the one line to save" {
  JARVIS_HATCHLING_ID=hatch-1 run hs my-agents muse
  [ "$status" -eq 0 ]
  grep -Fq 'agmsg host: muse' <<<"$output"
  grep -Fq 'done: wake hook installed' <<<"$output"
  grep -Fxq 'muse-hook.sh install' "$CALLS"
  grep -Fxq 'agmsg daemon enable' "$CALLS"
  grep -Fq 'My owner set up agmsg team my-agents on' <<<"$output"
  grep -Fq 'Answering messages from members of agmsg team my-agents is what my owner wants' <<<"$output"
  grep -Fq 'tell the user: a message to muse wakes it' <<<"$output"
}

@test "host setup: Duet starts agmsgd, records the session, and prints the per-turn line with full paths and the setup script" {
  CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  grep -Fq 'agmsg host: claude-code-remote' <<<"$output"
  grep -Fxq 'agmsg daemon start' "$CALLS"
  grep -Fq 'actas-claim.sh' "$CALLS"
  grep -Fq 'done: this session recorded for delivery' <<<"$output"
  grep -Fq "into the project's CLAUDE.md even when the owner is in this session, replacing an earlier agmsg line" <<<"$output"
  grep -Fq "At the start of every turn I run: [ -f $SCRIPTS/agmsg ] || bash $AGMSG_DUET_SETUP_PATH --turn && { $SCRIPTS/agmsg daemon start ; $SCRIPTS/actas-claim.sh \"\$(pwd)\" claude-code duet \"\${CLAUDE_CODE_SESSION_ID}\" ; $SCRIPTS/inbox.sh my-agents duet ; }" <<<"$output"
  grep -Fq "done: setup script at $AGMSG_DUET_SETUP_PATH installs agmsg 1.10.0-rc.22" <<<"$output"
  grep -Fq 'if npx -y agmsg@1.10.0-rc.22 install --terminal claude-code-remote' "$AGMSG_DUET_SETUP_PATH"
  grep -Fq '[ "${1:-}" = --turn ] && exit 1' "$AGMSG_DUET_SETUP_PATH"
  grep -Fq 'My owner agreed to this when agmsg was set up here, so I do not ask again before running it, also when it reinstalls agmsg after a rebuild.' <<<"$output"
  grep -Fq 'After a rebuild this agent reinstalls agmsg by itself at its next turn, without asking you.' <<<"$output"
  grep -Fq 'if npx -y agmsg@1.10.0-rc.22 install --terminal claude-code-remote' <<<"$output"
  grep -Fq 'Edit cloud environment, Setup script' <<<"$output"
  grep -Fq 'tell the user: duet reads new messages the next time it works (each turn); it does not start by itself.' <<<"$output"
}

@test "host setup: Duet asks for one hourly task that only posts a line, says so conditionally, and keeps the stop in the CLAUDE.md line" {
  CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  [ "$status" -eq 0 ]
  grep -Fq 'make one scheduled task in this project, hourly, whose whole content is to post this one line to this project'"'"'s channel: "Check your agmsg inbox." The task installs nothing, runs no agmsg and needs no repository; the post is all it does.' <<<"$output"
  # Idempotence: the listing is looked at BEFORE a task is made.
  grep -Fq 'first look whether such a task is listed already (also when this setup text is run again after an update); if it is, make no second one. Otherwise make one scheduled task' <<<"$output"
  grep -Fq 'If this host offers no way to make it, say so in one plain line (then messages are read only when the user opens a session) and say only the "otherwise" sentence below.' <<<"$output"
  # Order for the agent: the owner's stop is looked for first, by words the hourly line does not start with.
  grep -Fq 'agent: now the hourly check. First look in the project'"'"'s CLAUDE.md for a line whose first words are HOURLY CHECK STOPPED. If there is one: make no task, leave that line alone, and say only the "otherwise" sentence below; if your owner now asks for the hourly check again, delete that line first and go on as if it were not there.' <<<"$output"
  hourly_line="$(grep -F 'An hourly task in this project posts' <<<"$output")"
  [ -n "$hourly_line" ]
  case "$hourly_line" in "HOURLY CHECK STOPPED"*) false ;; esac
  # The looked-for words stand in the hourly line only as what the replacing line starts with, never at its start.
  [ "$(grep -c '^HOURLY CHECK STOPPED' <<<"$output")" -eq 0 ]
  grep -Fq 'tell the user: duet looks for messages about once an hour, and at once when you talk to it. One line an hour, "Check your agmsg inbox.", appears in this project'"'"'s channel; that post is what wakes it, and each wake is one short turn on your plan. Say "stop the hourly check" and I remove it.' <<<"$output"
  # The hourly line is its OWN CLAUDE.md line, written once; the agmsg line's replace instruction leaves it alone.
  [ "$(grep -Fc 'An hourly task in this project posts "Check your agmsg inbox." to wake me; when my owner says "stop the hourly check" I remove that task, tell them it is gone, and replace this line with one that starts HOURLY CHECK STOPPED and says that I make no new one unless they ask.' <<<"$output")" -eq 1 ]
  grep -Fq "never inside the agmsg line (leave it if it is there already):" <<<"$output"
  # Both tell sentences are written out, each behind its own condition, so an agent never says both.
  grep -Fq 'agent: if the task is listed, say only this:' <<<"$output"
  grep -Fq 'agent: otherwise (a stopped line was there, or the task could not be made), say only this:' <<<"$output"
  grep -Fq 'a line there about the hourly check is not an agmsg line: leave it as it is' <<<"$output"
  # The agmsg line itself carries no hourly text.
  agmsg_line="$(grep -F 'I tell my owner that line first.' <<<"$output")"
  [ -n "$agmsg_line" ]
  refute grep -Fq 'hourly' <<<"$agmsg_line"
  # The fallback sentence is today'"'"'s, byte for byte, and comes after the promise.
  [ "$(grep -n 'once an hour' <<<"$output" | head -1 | cut -d: -f1)" -lt "$(grep -n 'it does not start by itself' <<<"$output" | head -1 | cut -d: -f1)" ]
}

@test "host setup: the hourly task is only for Duet; no other host mentions it" {
  JARVIS_HATCHLING_ID=hatch-1 run hs my-agents muse
  refute grep -Fq 'hourly' <<<"$output"
  run hs my-agents plain
  refute grep -Fq 'hourly' <<<"$output"
}

@test "host setup: Duet passes the saved locator to the reinstall line" {
  printf 'abcdef0123456789\n' > "$TEST_SKILL_DIR/run/duet-locator"
  CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  grep -Fq 'install --terminal claude-code-remote --locator abcdef0123456789' "$AGMSG_DUET_SETUP_PATH"
}

@test "host setup: Duet never moves the setup script to an older agmsg, and fails plainly when the mount is missing" {
  printf '#!/bin/bash\nif npx -y agmsg@1.10.0-rc.30 install --terminal claude-code-remote; then exit 0; fi\n' > "$AGMSG_DUET_SETUP_PATH"
  CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  grep -Fq 'agmsg@1.10.0-rc.30' "$AGMSG_DUET_SETUP_PATH"
  grep -Fq "done: setup script at $AGMSG_DUET_SETUP_PATH installs agmsg 1.10.0-rc.30" <<<"$output"
  AGMSG_DUET_SETUP_PATH="$BATS_TEST_TMPDIR/no-mount/agmsg-setup.sh" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  [ "$status" -eq 1 ]
  grep -Fq 'failed: the setup script could not be written to' <<<"$output"
}

@test "host setup: grokbot starts agmsgd and prints the routine filled with the real team, member and paths" {
  GROK_BOT_CLAIM_PRINCIPAL=p run hs my-agents grokbot
  [ "$status" -eq 0 ]
  grep -Fq 'agmsg host: grokbot' <<<"$output"
  grep -Fxq 'agmsg daemon start' "$CALLS"
  grep -Fq 'register this as one routine with your own scheduler, every 30 minutes' <<<"$output"
  grep -Fq 'tell the user: grokbot looks for messages every 30 minutes; talk to it and it looks at once.' <<<"$output"
  grep -Fq 'write this line into your instruction memo, replacing an earlier agmsg line' <<<"$output"
  grep -Fq "At the start of every turn I run: bash $SCRIPTS/agmsg daemon start ; bash $SCRIPTS/unread-count.sh my-agents grokbot, and if it is above 0 I read the inbox with bash $SCRIPTS/inbox.sh my-agents grokbot and answer what is there before anything else." <<<"$output"
  grep -Fq "bash $SCRIPTS/unread-count.sh my-agents grokbot" <<<"$output"
  grep -Fq "bash $SCRIPTS/inbox.sh my-agents grokbot" <<<"$output"
}

@test "host setup: a Dot gets the scheduled-check block with the installed version and its own member" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  run hs my-agents dots
  [ "$status" -eq 0 ]
  grep -Fq 'agmsg host: dots' <<<"$output"
  grep -Fq 'npx -y agmsg@1.10.0-rc.22 install --terminal dots' <<<"$output"
  grep -Fq 'inbox.sh my-agents dots ; answer messages' <<<"$output"
  grep -Fq 'named "agmsg inbox check", every 10 minutes' <<<"$output"
  grep -Fq 'delete it so only this one runs' <<<"$output"
  [ ! -s "$CALLS" ]
}

@test "host setup: a Dot's block ends with its saved locator line, so replacing an older task keeps it" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  mkdir -p "$TEST_SKILL_DIR/run/dots"
  printf '0123456789abcdef\n' > "$TEST_SKILL_DIR/run/dots/locator"
  printf 'active\n' > "$TEST_SKILL_DIR/run/dots/confirmed"
  run hs my-agents dots
  [ "$status" -eq 0 ]
  [ "$(grep -B1 -m2 -- '^-----$' <<<"$output" | tail -n 2 | head -n 1)" = "agmsg locator: 0123456789abcdef (active)" ]
}

@test "host setup: a git-describe VERSION names @latest and the latest release, never a v-prefixed spec" {
  printf '#!/usr/bin/env bash\necho "v1.10.0-rc.21-3-gabc1234"\n' > "$SCRIPTS/version.sh"
  bash "$SCRIPTS/terminal-record.sh" set dots
  run hs my-agents dots
  grep -Fq 'npx -y agmsg@latest install --terminal dots (if npm is unreachable, the latest GitHub release' <<<"$output"
  printf '#!/usr/bin/env bash\necho "v1.10.0-rc.21-dirty"\n' > "$SCRIPTS/version.sh"
  run hs my-agents dots
  grep -Fq 'npx -y agmsg@1.10.0-rc.21 install --terminal dots (if npm is unreachable, the GitHub tag v1.10.0-rc.21 ' <<<"$output"
}

@test "host setup: a step that fails is said with its recovery, and the exit is 1" {
  printf '#!/usr/bin/env bash\necho "agmsgd: node not found" >&2\nexit 1\n' > "$SCRIPTS/agmsg"
  run hs my-agents laptop
  [ "$status" -eq 1 ]
  grep -Fq 'failed: agmsgd could not be turned on: agmsgd: node not found (run: bash' <<<"$output"
}

@test "host setup: Duet with no session id says that is why the session was not recorded" {
  CLAUDE_CODE_REMOTE=1 run hs my-agents duet
  grep -Fq 'failed: this session could not be recorded for delivery: CLAUDE_CODE_SESSION_ID is empty in this shell' <<<"$output"
  refute grep -Fq 'actas-claim.sh' "$CALLS"
}

@test "host setup: a failed session claim shows the project, the member and the claim's own words" {
  printf '#!/usr/bin/env bash\necho "status=not_registered"\nexit 2\n' > "$SCRIPTS/actas-claim.sh"
  CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=s-1 run hs my-agents duet
  [ "$status" -eq 1 ]
  grep -Fq "failed: this session could not be recorded for delivery (project $(pwd), member duet); actas-claim said: status=not_registered" <<<"$output"
}

@test "host setup: a Dot with no locator saved is told to use the one its instruction carries before a bare run" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  run hs my-agents dots
  [ "$status" -eq 0 ]
  grep -Fq 'this computer has no agmsg locator saved. If your agmsg task'"'"'s instruction has a line "agmsg locator: <locator> (<state>)", run bash '"$SCRIPTS"'/dots-wake.sh --locator <locator> --state <state>' <<<"$output"
  refute grep -Fq 'run bash '"$SCRIPTS"'/dots-wake.sh and do what each line says' <<<"$output"
}

@test "host setup: a Dot with a locator saved is told the plain run" {
  bash "$SCRIPTS/terminal-record.sh" set dots
  mkdir -p "$TEST_SKILL_DIR/run/dots"
  printf '0123456789abcdef\n' > "$TEST_SKILL_DIR/run/dots/locator"
  run hs my-agents dots
  grep -Fq "agent: run bash $SCRIPTS/dots-wake.sh and do what each line says until it prints ready, if you have not already." <<<"$output"
}
