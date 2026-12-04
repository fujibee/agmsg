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
