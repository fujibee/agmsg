#!/usr/bin/env bats
# The muse terminal: Meta's Muse agent in its hosted VM. The whole VM is the
# terminal (a host), detected by JARVIS_HATCHLING_ID, with `where` and no pane verbs.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export PROJECT="$TEST_SKILL_DIR/project"
  mkdir -p "$PROJECT" "$TEST_SKILL_DIR/run"
  unset TMUX TMUX_PANE
  export JARVIS_HATCHLING_ID="hatch-0001"
}

teardown() { teardown_test_env; }

@test "muse: the hatchling id resolves where.sh to muse, with where only and no pane" {
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -q '^resolved=true' <<<"$output"
  grep -q 'placement=muse:hatch-0001' <<<"$output"
  grep -q 'terminal=muse' <<<"$output"
  grep -q 'capabilities=where' <<<"$output"
  refute grep -q 'placement=tmux' <<<"$output"
}

@test "muse: no marker means no muse (a Mac or a Linux box is never taken for one)" {
  unset JARVIS_HATCHLING_ID
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  refute grep -q 'terminal=muse' <<<"$output"
}

@test "muse: the terminal carries only off, so a hook mode is refused with a stated reason" {
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "modes: off (terminal muse, detected)" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "'monitor' mode is not available under the muse terminal for claude-code" <<<"$output"
}

@test "muse: join records the terminal once for the install (host=1) and later calls read the record" {
  run bash "$SCRIPTS/join.sh" myteam alice muse "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = muse ]
  unset JARVIS_HATCHLING_ID
  run bash "$SCRIPTS/agmsg" delivery modes --type muse --project "$PROJECT"
  grep -Fq "(terminal muse, recorded)" <<<"$output"
}

@test "muse: every pane verb is unsupported, naming the hosted VM" {
  run bash -c "source '$SCRIPTS/lib/terminal-registry.sh'; agmsg_terminal_load muse >/dev/null 2>&1; source '$SCRIPTS/drivers/terminals/muse/ops.sh'; terminal_poke x y"
  [ "$status" -eq 13 ]
  grep -Fq "hosted Muse VM" <<<"$output"
}

@test "muse: terminal-record shows muse once recorded (what install.sh keys the hook on)" {
  cd "$PROJECT"
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/terminal-record.sh" show
  [ "$status" -eq 0 ]
  [ "$output" = muse ]
}
