#!/usr/bin/env bats

# The pointer that sends an agent to an ext-tool's usage notes before its first
# send: one line in the send step of every rendered SKILL text, and one line
# under an ext-tool member's row in team.sh. Text only; no refusal, no new
# key in tool.conf, no extra output from send.sh.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  FT="$SCRIPTS/drivers/ext-tools/faketool"
  mkdir -p "$FT"
  printf 'name=faketool\ntimeout=4\n' > "$FT/tool.conf"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'set -euo pipefail'
    printf '%s\n' 'case "${1:-}" in'
    printf '%s\n' '  save) printf "tool=faketool\n" > "${2:?}"; chmod 600 "${2:?}" ;;'
    printf '%s\n' '  *) exit 0 ;;'
    printf '%s\n' 'esac'
  } > "$FT/setup"
  chmod +x "$FT/setup"
  bash "$SCRIPTS/join.sh" myteam alice claude-code /tmp/proj-a
  bash "$SCRIPTS/join.sh" myteam bob codex /tmp/proj-b
  bash "$SCRIPTS/ext-tool.sh" setup myteam carol faketool save
  bash "$SCRIPTS/join.sh" myteam carol ext-tool --tool faketool
}

teardown() {
  teardown_test_env
}

@test "team: an ext-tool member's row is followed by the exact usage command" {
  run bash "$SCRIPTS/team.sh" myteam
  [ "$status" -eq 0 ]
  local line
  line="$(grep -A1 -F 'carol (ext-tool (faketool))' <<<"$output" | tail -1)"
  [ "$line" = "    before your first send: bash $SCRIPTS/ext-tool.sh usage myteam carol" ]
}

@test "team: the pointer is shell-quoted for a path with a space and a name with shell characters" {
  # Run the row renderer directly with awkward values and execute the line it prints.
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/team-status.sh"
  SCRIPT_DIR="$BATS_TEST_TMPDIR/dir with space"
  mkdir -p "$SCRIPT_DIR"
  printf '#!/usr/bin/env bash\nprintf "%%s|" "$@"\n' > "$SCRIPT_DIR/ext-tool.sh"
  TEAM="my team"
  run agmsg_team_render_human_row 'two words;$(x)' ext-tool "(ext-tool:faketool)" - - - - - - - - ok can x faketool
  [ "$status" -eq 0 ]
  local line
  line="$(grep -F 'before your first send' <<<"$output")"
  line="${line#*before your first send: }"
  run bash -c "$line"
  [ "$status" -eq 0 ]
  [ "$output" = 'usage|my team|two words;$(x)|' ]
}

@test "team: rows of members that are not ext-tool carry no pointer" {
  run bash "$SCRIPTS/team.sh" myteam
  [ "$status" -eq 0 ]
  [ "$(grep -c 'before your first send' <<<"$output")" -eq 1 ]
  # the line right after alice's and bob's rows is not a pointer
  local after
  after="$(grep -A1 -E '^  (alice|bob) ' <<<"$output")"
  refute grep -q 'before your first send' <<<"$after"
}

@test "team: output without any ext-tool member is unchanged (no pointer text)" {
  bash "$SCRIPTS/leave.sh" myteam carol >/dev/null 2>&1 || skip "no leave.sh in this tree"
  run bash "$SCRIPTS/team.sh" myteam
  [ "$status" -eq 0 ]
  refute grep -q 'before your first send' <<<"$output"
}

@test "team --json is the same shape: no pointer text anywhere" {
  run bash "$SCRIPTS/team.sh" myteam --json
  [ "$status" -eq 0 ]
  refute grep -q 'before your first send' <<<"$output"
  refute grep -q 'ext-tool.sh usage' <<<"$output"
}

@test "the pointer's command answers plainly when the tool has no USAGE.md" {
  # Unchanged behaviour of `usage`: one plain line on stderr and exit 1.
  run bash "$SCRIPTS/ext-tool.sh" usage myteam carol
  [ "$status" -eq 1 ]
  grep -qF "'faketool' has no USAGE.md yet." <<<"$output"
}

@test "the pointer's command prints the notes when the tool has a USAGE.md" {
  printf 'Ask faketool for a thing.\nAsk the user first for anything destructive.\n' > "$FT/USAGE.md"
  run bash "$SCRIPTS/ext-tool.sh" usage myteam carol
  [ "$status" -eq 0 ]
  grep -qF 'Ask the user first for anything destructive.' <<<"$output"
}

@test "the pointer starts no process of its own: one more printf, same spawn count" {
  # team-status.sh's human row is the only place the line is written, and it
  # uses printf and variables already in scope.
  run sed -n '/^agmsg_team_render_human_row()/,/^}/p' "$SCRIPTS/lib/team-status.sh"
  [ "$status" -eq 0 ]
  grep -qF 'before your first send' <<<"$output"
  local src_line
  src_line="$(grep -F 'before your first send' <<<"$output")"
  refute grep -E '\$\(|`' <<<"$src_line"
}

@test "send step: every agent type's rendered SKILL text carries the line" {
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/type-registry.sh"
  # shellcheck disable=SC1091
  source "$SCRIPTS/lib/skill-render.sh"
  local t out n=0
  for t in $(ls "$SCRIPTS/drivers/types"); do
    [ -f "$SCRIPTS/drivers/types/$t/template.md" ] || continue
    out="$BATS_TEST_TMPDIR/SKILL-$t.md"
    SCRIPT_DIR="$(dirname "$SCRIPTS")" agmsg_render_skill "$t" agmsg "$out" || { echo "render failed: $t" >&2; return 1; }
    grep -qF 'ext-tool.sh usage $TEAM <to_agent>' "$out" || { echo "missing in render for $t" >&2; return 1; }
    n=$((n + 1))
  done
  [ "$n" -ge 10 ]
}
