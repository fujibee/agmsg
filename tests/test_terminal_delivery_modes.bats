#!/usr/bin/env bats
# A terminal lists the delivery modes it can carry (terminal.conf delivery_modes=);
# what can be chosen is the intersection with the type's own list. The terminal
# comes from the placement record of a seat of that (type, project), and is only
# detected (once, and said so) when no record exists. A disagreement between the
# record and the live environment is reported, never switched.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_PLUGIN_DIRS=""
  export SKILL_DIR="$TEST_SKILL_DIR"
  export PROJECT="$TEST_SKILL_DIR/project"
  mkdir -p "$PROJECT" "$TEST_SKILL_DIR/run"
  export SID="01234567-89ab-4def-8123-456789abcdef"
}

teardown() { teardown_test_env; }

_narrow() {   # make claude-desktop carry only <modes>
  printf 'delivery_modes=%s\n' "$1" >> "$SCRIPTS/drivers/terminals/claude-desktop/terminal.conf"
}
_under_desktop() { export CLAUDE_CODE_ENTRYPOINT=claude-desktop CLAUDE_CODE_SESSION_ID="$SID"; }
_record() {       # a seat of claude-code in $PROJECT recorded under <terminal>:<id>
  printf '%s\t%s\t%s' "$1" "$PROJECT" claude-code > "$TEST_SKILL_DIR/run/spawn.seat1"
}

@test "modes: a terminal that declares nothing carries every mode the type supports" {
  _under_desktop
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "monitor turn both off" <<<"$output"
}

@test "modes: the terminal's list narrows the type's list (intersection), off is always kept" {
  _narrow "turn"
  _under_desktop
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "modes: turn off (terminal claude-desktop, detected)" <<<"$output"
}

@test "set: a mode outside the intersection is refused with the terminal, the mode and what is allowed" {
  _narrow "turn"
  _under_desktop
  run bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "'monitor' mode is not available under the claude-desktop terminal for claude-code" <<<"$output"
  grep -Fq "claude-desktop here: turn off" <<<"$output"
  # Nothing was written for the refused mode.
  if [ -e "$PROJECT/.claude/settings.local.json" ] && grep -q "agmsg" "$PROJECT/.claude/settings.local.json"; then return 1; fi
  run bash "$SCRIPTS/delivery.sh" set turn claude-code "$PROJECT"
  [ "$status" -eq 0 ]
}

@test "delivery CLI: the refusal comes before anything else is touched, and agmsgd is held to the terminal's list" {
  _narrow "turn"
  _under_desktop
  run bash "$SCRIPTS/agmsg" delivery monitor --type claude-code --project "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "not available under the claude-desktop terminal" <<<"$output"
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "'agmsgd' mode is not available under the claude-desktop terminal (it carries: turn)" <<<"$output"
  [ ! -e "$TEST_SKILL_DIR/run/delivery-choice" ]
}

@test "record: the recorded terminal decides, with no live detection behind it" {
  _narrow "turn"
  _record "claude-desktop:$SID"
  # The live environment names no terminal at all: the answer still comes from the record.
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "modes: turn off (terminal claude-desktop, recorded)" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" set both claude-code "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "not available under the claude-desktop terminal" <<<"$output"
}

@test "record: where.sh and status report a mismatch with the live environment and switch nothing" {
  _narrow "turn"
  _record "claude-desktop:$SID"
  # Live: plain (no marker). Recorded: claude-desktop.
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -Fq "record=claude-desktop mismatch=recorded:claude-desktop,live:plain" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "modes here: turn off (terminal claude-desktop, recorded)" <<<"$output"
  grep -Fq "not under the recorded terminal" <<<"$output"
  # Still the recorded terminal's list that applies.
  run bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT"
  [ "$status" -eq 1 ]
}

@test "record: where.sh prints nothing extra when there is no record, or when it agrees" {
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  if grep -Fq "record=" <<<"$output"; then return 1; fi
  _under_desktop
  _record "claude-desktop:$SID"
  run bash "$SCRIPTS/where.sh"
  grep -Fq "record=claude-desktop" <<<"$output"
  if grep -Fq "mismatch=" <<<"$output"; then return 1; fi
}
