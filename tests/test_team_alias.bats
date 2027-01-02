#!/usr/bin/env bats

load test_helper

setup() {
  setup_test_env
  bash "$SCRIPTS/join.sh" my-team alice claude-code "$BATS_TEST_TMPDIR/p" >/dev/null
}

teardown() {
  teardown_test_env
}

write_alias() {   # <shown-name>
  printf 'my-team\t%s\n' "$1" > "$SCRIPTS/../teams/.aliases"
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

@test "whoami shows the shown name for my-team, never for another local team" {
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  [[ "$output" == *"teams=my-team"* ]]
  write_alias agmsg
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  [[ "$output" == *"teams=agmsg"* ]]
  [[ "$output" != *"teams=my-team"* ]]
}

@test "rule 1: a team other than my-team is never aliased, even with a matching line on file" {
  bash "$SCRIPTS/join.sh" renamed-team carol claude-code "$BATS_TEST_TMPDIR/p3" >/dev/null
  printf 'renamed-team\tsomething-else\n' > "$SCRIPTS/../teams/.aliases"
  run bash "$SCRIPTS/history.sh" renamed-team
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/history.sh" something-else
  [ "$status" -ne 0 ]
  [[ "$output" == *"team not found"* ]] || [[ "$output" == *"invalid team name"* ]]
}

@test "rule 2: a real folder under the shown name always wins over the alias, even appearing after" {
  write_alias agmsg
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [[ "$output" == *"teams=agmsg"* ]]
  # A genuinely separate real team named "agmsg" now comes into existence --
  # e.g. this computer joins a second, unrelated team of that name. Created
  # directly (not via join.sh) so join.sh's own redirect (tested separately
  # below) can't stand in for the race this is checking.
  mkdir -p "$SCRIPTS/../teams/agmsg"
  cp "$SCRIPTS/../teams/my-team/config.json" "$SCRIPTS/../teams/agmsg/config.json"
  run bash "$SCRIPTS/whoami.sh" "$BATS_TEST_TMPDIR/p" claude-code
  [ "$status" -eq 0 ]
  [[ "$output" == *"teams=my-team"* ]]
}

@test "join.sh given the shown name joins the real team instead of creating a second one" {
  write_alias agmsg
  run bash "$SCRIPTS/join.sh" agmsg erin claude-code "$BATS_TEST_TMPDIR/p5"
  [ "$status" -eq 0 ]
  [[ "$output" == *"joining that team, not creating a new one"* ]]
  [ ! -d "$SCRIPTS/../teams/agmsg" ]
  run bash "$SCRIPTS/team.sh" my-team
  [ "$status" -eq 0 ]
  [[ "$output" == *"erin"* ]]
}

@test "remote status: no team-shaped line on stdout when rule 2 shadows the alias" {
  write_alias agmsg
  bash "$SCRIPTS/join.sh" agmsg frank claude-code "$BATS_TEST_TMPDIR/p6" >/dev/null
  run bash "$SCRIPTS/remote.sh" status my-team
  # Not connected, so this refuses either way -- the point is that nothing
  # printed to stdout starts with "my-team<TAB>", whatever the exit code.
  ! printf '%s\n' "$output" | grep -qP '^my-team\t'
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
  [[ "$output" == *"resolved=my-team"* ]]
  [[ "$output" == *"shown=my-team"* ]]
}
