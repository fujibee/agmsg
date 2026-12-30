#!/usr/bin/env bats

# agmsg_sync_reach_line: one line when a team that syncs with a server has not reached it for a
# while. Reads the engine's own stamp and the supervisor's state; starts no request.

load test_helper

setup() {
  setup_test_env
  unset AGMSG_SYNC_CONNECTION_DIR
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor" "$TEST_SKILL_DIR/teams/team"
  bound_config '"disconnected_at":null'
  # shellcheck disable=SC1091
  . "$TEST_SKILL_DIR/scripts/lib/sync-reach.sh"
}

teardown() { teardown_test_env; }

bound_config() {
  printf '{"name":"team","agents":{},"remote_binding":{"server_instance_id":"s","remote_team_id":"t","endpoint":"https://x.test","connected_at":"2026-01-01T00:00:00.000Z",%s}}\n' "$1" \
    > "$TEST_SKILL_DIR/teams/team/config.json"
}

stamp_at() {   # seconds ago
  local at
  at="$(date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z)"
  printf '{"type":"sync_cycle_stamp","first_success_at":"%s","last_success_at":"%s"}\n' "$at" "$at" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.cycles.json"
}

@test "a good round trip a minute ago: nothing" {
  stamp_at 60
  run agmsg_sync_reach_line team
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a stamp two hours old: the line with the local time and how long" {
  stamp_at 7300
  run agmsg_sync_reach_line team
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^"This computer has not reached the agmsg server since "[0-9]{2}-[0-9]{2}" "[0-9]{2}:[0-9]{2}" (2 hours ago). Newer messages may be waiting there."$ ]]
}

@test "a stamp two days old says days; twenty minutes says minutes" {
  stamp_at 190000
  run agmsg_sync_reach_line team
  [ "${output#*"(2 days ago)"}" != "$output" ]
  stamp_at 1200
  run agmsg_sync_reach_line team
  [ "${output#*"(20 minutes ago)"}" != "$output" ]
}

@test "never reached: the 'yet' line" {
  run agmsg_sync_reach_line team
  [ "$output" = "This computer has not reached the agmsg server yet. Newer messages may be waiting there." ]
}

@test "a stamp in the future (the clock went back): nothing" {
  stamp_at -5000
  run agmsg_sync_reach_line team
  [ -z "$output" ]
}

@test "a team without a server binding, a disconnected one and a stopped one: nothing" {
  stamp_at 7300
  printf '{"name":"team","agents":{}}\n' > "$TEST_SKILL_DIR/teams/team/config.json"
  run agmsg_sync_reach_line team
  [ -z "$output" ]
  bound_config '"disconnected_at":"2026-12-01T00:00:00Z"'
  run agmsg_sync_reach_line team
  [ -z "$output" ]
  bound_config '"disconnected_at":null'
  : > "$TEST_SKILL_DIR/run/sync-supervisor/team.hold"
  run agmsg_sync_reach_line team
  [ -z "$output" ]
}

@test "the supervisor's own reason follows the line when the engine is not running" {
  stamp_at 7300
  printf '{"type":"sync_supervisor_state","team":"team","state":"awaiting_unlock","reason":"the team has no sync configuration yet; run remote.sh unlock for it"}\n' \
    > "$TEST_SKILL_DIR/run/sync-supervisor/team.json"
  run agmsg_sync_reach_line team
  [ "${#lines[@]}" -eq 2 ]
  [ "${lines[1]}" = "the team has no sync configuration yet; run remote.sh unlock for it" ]
}

@test "a running engine adds no second line; the limit can be shortened by the environment" {
  stamp_at 120
  printf '{"state":"running","reason":""}\n' > "$TEST_SKILL_DIR/run/sync-supervisor/team.json"
  SYNC_REACH_LIMIT_SECONDS=60 run agmsg_sync_reach_line team
  [ "${#lines[@]}" -eq 1 ]
  [ "${output#*"(2 minutes ago)"}" != "$output" ]
}

@test "a team name that is not a plain name prints nothing and touches nothing" {
  run agmsg_sync_reach_line '../x'
  [ -z "$output" ]
}

@test "the shell's own time arithmetic agrees with date for the stamps the engine writes" {
  local iso want got
  for iso in 2026-12-30T11:31:34.123Z 2024-02-29T23:59:59Z 2000-03-01T00:00:00Z 1999-12-31T23:59:59Z 2026-08-09T08:09:07Z; do
    want="$(date -u -d "${iso%%.*}" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%S' "${iso%%.*}" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "${iso%%.*}Z" +%s)"
    _agmsg_reach_epoch "$iso"
    got="$_R"
    [ "$got" = "$want" ]
  done
  run _agmsg_reach_epoch "not a time"
  [ "$status" -ne 0 ]
}

@test "the present time can be handed in once for many teams" {
  stamp_at 7300
  run agmsg_sync_reach_line team "$(( $(date +%s) + 200000 ))"
  [ "${output#*"(2 days ago)"}" != "$output" ]
  stamp_at 4000
  run agmsg_sync_reach_line team
  [ "${output#*"(1 hour ago)"}" != "$output" ]
}

@test "a round whose push was refused for full storage still counts as reached: the cycle stamp is fresh, so no line" {
  stamp_at 30
  printf '{"at":"2026-12-30T00:00:00Z","status":413,"code":"storage-full"}\n' > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  run agmsg_sync_reach_line team
  [ -z "$output" ]
}

@test "a binding that is null, empty, or has no endpoint or connect time is not a server to reach" {
  local cfg="$TEST_SKILL_DIR/teams/team/config.json" body
  for body in 'null' '{}' '{"server_instance_id":"s","remote_team_id":"t"}' '{"endpoint":"","connected_at":"2026-01-01T00:00:00.000Z"}' '{"endpoint":"https://x.test","connected_at":null}'; do
    printf '{"name":"team","agents":{},"remote_binding":%s}\n' "$body" > "$cfg"
    run agmsg_sync_reach_line team
    [ -z "$output" ]
  done
  bound_config '"disconnected_at":null'
  run agmsg_sync_reach_line team
  [ "${output#*"not reached the agmsg server yet"}" != "$output" ]
}
