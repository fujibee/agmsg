#!/usr/bin/env bats
# A terminal lists the delivery modes it can carry (terminal.conf delivery_modes=);
# what can be chosen is the intersection with the type's own list. The terminal
# comes from the install-level record (run/install-terminal), written once at
# install or at the first join, and is only detected (and said so) when there is
# none. A disagreement between the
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

_host() {   # make claude-desktop a HOST terminal, for the fixture
  printf 'host=1\n' >> "$SCRIPTS/drivers/terminals/claude-desktop/terminal.conf"
}
_narrow() {   # make claude-desktop carry only <modes>
  printf 'delivery_modes=%s\n' "$1" >> "$SCRIPTS/drivers/terminals/claude-desktop/terminal.conf"
}
_under_desktop() { export CLAUDE_CODE_ENTRYPOINT=claude-desktop CLAUDE_CODE_SESSION_ID="$SID"; }
_record() {       # this install recorded <terminal> (run/install-terminal)
  printf '%s\n' "$1" > "$TEST_SKILL_DIR/run/install-terminal"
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
  _record claude-desktop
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
  _record claude-desktop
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
  _record claude-desktop
  run bash "$SCRIPTS/where.sh"
  grep -Fq "record=claude-desktop" <<<"$output"
  if grep -Fq "mismatch=" <<<"$output"; then return 1; fi
}

@test "record once: only a terminal that declares itself a host is recorded (0600); pane and app terminals are not" {
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal" ]
  # Found by its marker but not a host: nothing recorded.
  _under_desktop
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal" ]
  _host
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = claude-desktop ]
  [ "$(stat -c %a "$TEST_SKILL_DIR/run/install-terminal" 2>/dev/null || stat -f %Lp "$TEST_SKILL_DIR/run/install-terminal")" = 600 ]
}

@test "record once: an existing record is never overwritten, whatever the live environment says" {
  _host
  _record tmux
  _under_desktop
  run bash "$SCRIPTS/terminal-record.sh" once
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = tmux ]
  run bash "$SCRIPTS/terminal-record.sh" show
  [ "$output" = tmux ]
}

@test "join: records a host terminal when install found nothing, and leaves an existing record alone" {
  _host
  _under_desktop
  run bash "$SCRIPTS/join.sh" myteam alice claude-code "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = claude-desktop ]
  printf 'tmux\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/join.sh" myteam bob claude-code "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_SKILL_DIR/run/install-terminal")" = tmux ]
}

@test "join: under a pane or app terminal (not a host) nothing is recorded and delivery asks the live environment" {
  _under_desktop
  run bash "$SCRIPTS/join.sh" myteam alice claude-code "$PROJECT"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_SKILL_DIR/run/install-terminal" ]
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  grep -Fq "terminal claude-desktop, detected" <<<"$output"
}

@test "invalid record: a record naming a missing driver is reported everywhere, the type's own modes are offered, and the live terminal is never substituted" {
  _narrow "turn"
  _under_desktop
  printf 'missing-driver\n' > "$TEST_SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "modes: agmsgd monitor turn both off (recorded terminal missing-driver is not available: no terminal driver named 'missing-driver' is installed and trusted; the type's own modes, no terminal narrowing)" <<<"$output"
  if grep -Fq "detected" <<<"$output"; then return 1; fi
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "modes here: monitor turn both off (recorded terminal missing-driver is not available" <<<"$output"
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  [ "$status" -eq 0 ]
  grep -Fq "record=missing-driver invalid=no terminal driver named 'missing-driver' is installed and trusted" <<<"$output"
  # set: the problem is said, and only the type's own list is checked.
  run bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "recorded terminal missing-driver is not available" <<<"$output"
}

@test "invalid record: an empty record is invalid too, not 'no record'" {
  _under_desktop
  : > "$TEST_SKILL_DIR/run/install-terminal"
  run bash "$SCRIPTS/agmsg" delivery modes --type claude-code --project "$PROJECT"
  grep -Fq "recorded terminal (none named) is not available: the record in run/install-terminal is empty" <<<"$output"
  cd "$PROJECT"
  run bash "$SCRIPTS/where.sh"
  grep -Fq "record=none invalid=the record in run/install-terminal is empty" <<<"$output"
}
