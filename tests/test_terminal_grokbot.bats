#!/usr/bin/env bats
# The grokbot terminal: the Grok Bot agent in its hosted VM. The whole VM is the terminal
# (a host), detected by GROK_BOT_CLAIM_PRINCIPAL (presence only), with `where` and no pane verbs.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export PROJECT="$TEST_SKILL_DIR/project"
  mkdir -p "$PROJECT" "$TEST_SKILL_DIR/run"
  unset TMUX TMUX_PANE
  export GROK_BOT_CLAIM_PRINCIPAL="principal-secret-value-9f3"
}

teardown() { teardown_test_env; }

@test "grokbot: the marker resolves where.sh to grokbot, with where only and no pane, and never shows the value" {
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -q '^resolved=true' <<<"$output"
  grep -q 'placement=grokbot:' <<<"$output"
  grep -q 'terminal=grokbot' <<<"$output"
  grep -q 'capabilities=where' <<<"$output"
  refute grep -q 'placement=tmux' <<<"$output"
  refute grep -q 'principal-secret-value' <<<"$output"
}

@test "grokbot: no marker means no grokbot (a Mac or a Linux box is never taken for one)" {
  unset GROK_BOT_CLAIM_PRINCIPAL
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  refute grep -q 'terminal=grokbot' <<<"$output"
}

@test "grokbot: an empty marker is not a marker" {
  export GROK_BOT_CLAIM_PRINCIPAL=""
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  refute grep -q 'terminal=grokbot' <<<"$output"
}

@test "grokbot: the manifest is exclusive, record_without_name, host, and carries only off" {
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
  [ "$(agmsg_terminal_get grokbot exclusive)" = "1" ]
  [ "$(agmsg_terminal_get grokbot record_without_name)" = "1" ]
  [ "$(agmsg_terminal_get grokbot host)" = "1" ]
  [ "$(agmsg_terminal_get grokbot delivery_modes)" = "off" ]
  [ "$(agmsg_terminal_get grokbot capabilities)" = "where" ]
}

@test "grokbot: a hook mode is refused with a stated reason" {
  run bash "$SCRIPTS/agmsg" delivery modes --type grok-build --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "modes: off (terminal grokbot, detected)" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" set monitor grok-build "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "'monitor' mode is not available under the grokbot terminal for grok-build" <<<"$output"
}

@test "grokbot: agmsg delivery <mode> answers in one line why, and what wakes the agent" {
  local m
  for m in agmsgd monitor turn; do
    run bash "$SCRIPTS/agmsg" delivery "$m" --type grok-build --project "$PROJECT"
    [ "$status" -eq 1 ]
    [ "$(wc -l <<<"$output" | tr -d ' ')" -eq 1 ]
    grep -Fq "not available under the grokbot terminal" <<<"$output"
    grep -Fq "the 5-minute routine (agmsg daemon start, then inbox.sh) is what wakes this agent" <<<"$output"
  done
}

@test "grokbot: join records the terminal once for the install (host=1) and later calls read the record" {
  run bash "$SCRIPTS/join.sh" myteam grokbot grok-build "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = grokbot ]
  unset GROK_BOT_CLAIM_PRINCIPAL
  run bash "$SCRIPTS/agmsg" delivery modes --type grok-build --project "$PROJECT"
  grep -Fq "(terminal grokbot, recorded)" <<<"$output"
}

@test "grokbot: a host seat with delivery off never prints a destination warning" {
  run bash "$SCRIPTS/join.sh" myteam grokbot grok-build "$PROJECT"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/team.sh" myteam
  [ "$status" -eq 0 ]
  refute grep -qi 'no destination' <<<"$output"
  run bash "$SCRIPTS/doctor.sh"
  refute grep -qi 'no destination' <<<"$output"
  run bash "$SCRIPTS/delivery.sh" status grok-build "$PROJECT"
  refute grep -qi 'no destination' <<<"$output"
}

@test "grokbot: a Codex seat on the grokbot host gets no destination line anywhere" {
  run bash "$SCRIPTS/join.sh" myteam grokbot codex "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = grokbot ]
  # The Codex seat report (agmsg daemon status / doctor) is where "no destination record" comes from.
  run bash -c "export SKILL_DIR='$TEST_SKILL_DIR'; source '$SCRIPTS/lib/storage.sh'; source '$SCRIPTS/lib/daemon-seats.sh'; agmsg_daemon_seat_report status"
  [ "$status" -eq 0 ]
  refute grep -qi 'no destination' <<<"$output"
  grep -Fq "terminal (grokbot) does not use agmsgd delivery" <<<"$output"
  # The same seat on an install with no host terminal still gets its line (the report is not muted everywhere).
  rm -f "$TEST_SKILL_DIR/run/install-terminal"
  unset GROK_BOT_CLAIM_PRINCIPAL
  echo not-a-pid > "$TEST_SKILL_DIR/run/codex-bridge.myteam.grokbot.pid"   # makes the seat listed
  run bash -c "export SKILL_DIR='$TEST_SKILL_DIR' AGMSG_DAEMON_ALL=1; source '$SCRIPTS/lib/storage.sh'; source '$SCRIPTS/lib/daemon-seats.sh'; agmsg_daemon_seat_report status"
  grep -Fq "no destination record" <<<"$output"
  run bash "$SCRIPTS/doctor.sh"
  refute grep -qi 'no destination' <<<"$output"
  run bash "$SCRIPTS/team.sh" myteam
  refute grep -qi 'no destination' <<<"$output"
}

@test "grokbot: the placement id is the host name and no process is started to get it" {
  run bash -c "export HOSTNAME='box 1/x'; source '$SCRIPTS/lib/terminal-registry.sh'; agmsg_terminal_load grokbot >/dev/null 2>&1; source '$SCRIPTS/drivers/terminals/grokbot/ops.sh'; PATH=/nonexistent; terminal_detect"
  [ "$status" -eq 0 ]
  [ "$output" = "box_1_x" ]
}

@test "grokbot: every pane verb is unsupported, naming the hosted VM" {
  run bash -c "source '$SCRIPTS/lib/terminal-registry.sh'; agmsg_terminal_load grokbot >/dev/null 2>&1; source '$SCRIPTS/drivers/terminals/grokbot/ops.sh'; terminal_poke x y"
  [ "$status" -eq 13 ]
  grep -Fq "hosted Grok Bot VM" <<<"$output"
}

@test "grokbot: terminal-record shows grokbot once recorded" {
  cd "$PROJECT"
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/terminal-record.sh" show
  [ "$status" -eq 0 ]
  [ "$output" = grokbot ]
}

@test "grokbot: the Grok Build first-start note tells the agent to register and verify the routine, per team" {
  local out="$BATS_TEST_TMPDIR/grok-skill.md"
  run bash -c 'source "$1/scripts/lib/type-registry.sh"; source "$1/scripts/lib/skill-render.sh"; SCRIPT_DIR="$1" agmsg_render_skill grok-build agmsg "$2"' _ "$BATS_TEST_DIRNAME/.." "$out"
  [ "$status" -eq 0 ]
  local s; s="$(cat "$out")"
  grep -Fq 'register yourself with whatever scheduler this host offers, every 5 minutes, one entry per team' <<<"$s"
  grep -Fq 'agmsg daemon start` first' <<<"$s"
  grep -Fq 'inbox.sh <team> <member>' <<<"$s"
  grep -Fq 'check once that it is listed' <<<"$s"
  grep -Fq 'say plainly in one sentence if the host offers no way to register it' <<<"$s"
  grep -Fq 'add its line to the same routine' <<<"$s"
  grep -Fq 'Run the routine with your shell every time; never turn it into a saved script, because a saved script can read a message but cannot answer it.' <<<"$s"
  grep -Fq 'Each run checks first with `unread-count.sh <team> <member>` (it marks nothing read) and runs `inbox.sh` only in a run that will answer in the same run, so a run that cannot reply leaves the message unread for the next one.' <<<"$s"
}

@test "grokbot: the terminal README says the same two things about the routine" {
  local r="$BATS_TEST_DIRNAME/../scripts/drivers/terminals/grokbot/README.md"
  grep -Fq 'Run the routine with your shell every time; never turn it into a saved script, because a saved script can read a message but cannot answer it.' "$r"
  grep -Fq 'Each run checks first with `unread-count.sh <team> <member>` (it marks nothing read) and runs `inbox.sh` only in a run that will answer in the same run, so a run that cannot reply leaves the message unread for the next one.' "$r"
}

# An install from before the host record existed (a seat joined as codex on an older
# release): the record is absent, and the seat report must still know this host.
@test "grokbot: a codex seat on an install with no host record yet gets no destination line, from the live host" {
  run bash "$SCRIPTS/join.sh" myteam grokbot codex "$PROJECT"
  [ "$status" -eq 0 ]
  rm -f "$TEST_SKILL_DIR/run/install-terminal"
  echo not-a-pid > "$TEST_SKILL_DIR/run/codex-bridge.myteam.grokbot.pid"
  for action in status start disable; do
    run bash -c "export SKILL_DIR='$TEST_SKILL_DIR' AGMSG_DAEMON_ALL=1; source '$SCRIPTS/lib/storage.sh'; source '$SCRIPTS/lib/daemon-seats.sh'; agmsg_daemon_seat_report $action"
    [ "$status" -eq 0 ]
    refute grep -qi 'no destination' <<<"$output"
  done
  # reading it wrote nothing
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal" ]
}
