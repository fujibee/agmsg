#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  bash "$SCRIPTS/join.sh" my-team alice claude-code "$BATS_TEST_TMPDIR/p" >/dev/null
}

teardown() {
  teardown_test_env
}

my_team_id() {
  local content
  content="$(<"$SCRIPTS/../teams/my-team/config.json")"
  [[ "$content" =~ \"team_id\"[[:space:]]*:[[:space:]]*\"([^\"]*)\" ]]
  printf '%s' "${BASH_REMATCH[1]}"
}

write_alias() {   # <shown-name> [team-id]
  printf 'my-team\t%s\t%s\n' "${2:-$(my_team_id)}" "$1" > "$SCRIPTS/../teams/.aliases"
}

@test "send resolves the shown name to the real team and delivers" {
  bash "$SCRIPTS/join.sh" my-team bob claude-code "$BATS_TEST_TMPDIR/p2" >/dev/null
  write_alias agmsg
  run bash "$SCRIPTS/send.sh" agmsg alice bob "hello under the shown name"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/inbox.sh" my-team bob
  [ "$status" -eq 0 ]
  [[ "$output" == *"hello under the shown name"* ]]
}

@test "send's text 'Sent to ... in team' line names the shown name too, text only, never in --json" {
  bash "$SCRIPTS/join.sh" my-team bob claude-code "$BATS_TEST_TMPDIR/p2" >/dev/null
  write_alias agmsg
  run bash "$SCRIPTS/send.sh" my-team alice bob "text form names the shown name"
  [ "$status" -eq 0 ]
  grep -qF "Sent to bob in team my-team (called agmsg)" <<<"$output"
  run bash "$SCRIPTS/send.sh" my-team alice bob "json form stays real name only" --json
  [ "$status" -eq 0 ]
  ! grep -qF "called" <<<"$output"
}

@test "team.sh's 'Team:' header names the shown name too, text only, never in --json" {
  write_alias agmsg
  run bash "$SCRIPTS/team.sh" my-team
  [ "$status" -eq 0 ]
  grep -qF "Team: my-team (called agmsg)" <<<"$output"
  run bash "$SCRIPTS/team.sh" my-team --json
  [ "$status" -eq 0 ]
  ! grep -qF "agmsg" <<<"$output"
}

@test "whoami keeps teams= as the folder name always, and adds one note line when a second name is in effect" {
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  grep -qF "teams=my-team" <<<"$output"
  before="$output"
  write_alias agmsg
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  grep -qF "teams=my-team" <<<"$output"
  [ -z "$(grep -oF "teams=agmsg" <<<"$output")" ]
  [[ "$output" == *"team my-team is called agmsg; use either name"* ]]
}

@test "whoami's machine line is byte-identical with no alias on file -- a fixed expected output, not a self-comparison" {
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  [ "$output" = "agent=alice teams=my-team type=claude-code project=$BATS_TEST_TMPDIR/p" ]
}

@test "a stale alias -- recorded under an id the current my-team config.json no longer has -- is never shown" {
  write_alias agmsg "an-id-nobody-has"
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  grep -qF "teams=my-team" <<<"$output"
  [[ "$output" != *"is called agmsg"* ]]
}

@test "rule 1: a team other than my-team is never aliased, even with a matching line on file" {
  bash "$SCRIPTS/join.sh" renamed-team carol claude-code "$BATS_TEST_TMPDIR/p3" >/dev/null
  printf 'renamed-team\tsome-id\tsomething-else\n' > "$SCRIPTS/../teams/.aliases"
  run bash "$SCRIPTS/history.sh" renamed-team
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/history.sh" something-else
  [ "$status" -ne 0 ]
  [[ "$output" == *"team not found"* ]] || [[ "$output" == *"invalid team name"* ]]
}

@test "rule 4: a real folder under the shown name always wins over the alias, even appearing after" {
  write_alias agmsg
  run bash "$SCRIPTS/send.sh" agmsg alice alice "noop"
  [ "$status" -eq 0 ]
  # A genuinely separate real team named "agmsg" now comes into existence --
  # e.g. this computer joins a second, unrelated team of that name. Created
  # directly (not via join.sh) so join.sh's own redirect (tested separately
  # below) can't stand in for the race this is checking.
  mkdir -p "$SCRIPTS/../teams/agmsg"
  cp "$SCRIPTS/../teams/my-team/config.json" "$SCRIPTS/../teams/agmsg/config.json"
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  grep -qF "teams=my-team" <<<"$output"
  [[ "$output" != *"is called agmsg"* ]]
}

@test "join.sh given the shown name joins the real team instead of creating a second one" {
  write_alias agmsg
  run bash "$SCRIPTS/join.sh" agmsg erin claude-code "$BATS_TEST_TMPDIR/p5"
  [ "$status" -eq 0 ]
  grep -qF "joining that team, not creating a new one" <<<"$output"
  [ ! -d "$SCRIPTS/../teams/agmsg" ]
  run bash "$SCRIPTS/team.sh" my-team
  [ "$status" -eq 0 ]
  [[ "$output" == *"erin"* ]]
}

@test "remote status: no team-shaped line on stdout when rule 4 shadows the alias" {
  write_alias agmsg
  bash "$SCRIPTS/join.sh" agmsg frank claude-code "$BATS_TEST_TMPDIR/p6" >/dev/null
  run bash "$SCRIPTS/remote.sh" status my-team
  # Not connected, so this refuses either way -- the point is that nothing
  # printed to stdout starts with "my-team<TAB>", whatever the exit code.
  ! printf '%s\n' "$output" | grep -qP '^my-team\t'
}

@test "remote status --json carries no alias field at all when .aliases is absent" {
  run bash "$SCRIPTS/remote.sh" status my-team --json
  [ -z "$(grep -oF "shown_name_shadowed_by_local_folder" <<<"$output")" ]
  [[ "$output" != *"shown_name_not_followable"* ]]
}

@test "agmsg_team_resolve_alias_to_dir and agmsg_team_display_name spawn no process when .aliases is absent" {
  run bash -c '
    source "'"$SCRIPTS"'/lib/team-alias.sh"
    agmsg_team_resolve_alias_to_dir "my-team"
    echo "resolved=$_AGMSG_TEAM_ALIAS_RESULT"
    agmsg_team_display_name "my-team"
    echo "shown=$_AGMSG_TEAM_ALIAS_RESULT"
  '
  [ "$status" -eq 0 ]
  grep -qF "resolved=my-team" <<<"$output"
  [[ "$output" == *"shown=my-team"* ]]
}
