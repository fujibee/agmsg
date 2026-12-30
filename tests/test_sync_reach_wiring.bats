#!/usr/bin/env bats

# The "not reached since" line (lib/sync-reach.sh) where it is said: inbox.sh, the per-turn hook
# (check-inbox.sh), the host script (sync-reach.sh) and the muse hook, which only passes it on
# when it wakes anyway.

load test_helper

setup() {
  setup_test_env
  unset AGMSG_SYNC_CONNECTION_DIR
  export AGMSG_AGENT_PID=""
  export AGMSG_MUSE_HOOKS_DIR="$TEST_SKILL_DIR/hooks"
  bash "$SCRIPTS/join.sh" testteam alice copilot /tmp/project-c
  bash "$SCRIPTS/join.sh" testteam muse1 muse /tmp/project-m
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
  mkdir -p "$TEST_SKILL_DIR/run/sync-supervisor"
}

teardown() { teardown_test_env; }

# Make testteam look bound to a server whose last good round trip was $1 seconds ago.
reach_old() {
  local cfg="$TEST_SKILL_DIR/teams/testteam/config.json" at
  sed 's/"agents"/"remote_binding":{"server_instance_id":"s","remote_team_id":"t","disconnected_at":null},"agents"/' \
    "$cfg" > "$cfg.new" && mv "$cfg.new" "$cfg"
  at="$(date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -r "$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%S.000Z)"
  printf '{"type":"sync_cycle_stamp","first_success_at":"%s","last_success_at":"%s"}\n' "$at" "$at" \
    > "$TEST_SKILL_DIR/run/remote-sync.testteam.cycles.json"
}

has() { [ "${1#*"$2"}" != "$1" ]; }
lacks() { [ "${1#*"$2"}" = "$1" ]; }

@test "inbox.sh: the line comes with the inbox, with and without new messages" {
  reach_old 7300
  run bash "$SCRIPTS/inbox.sh" testteam alice
  has "$output" "agmsg: This computer has not reached the agmsg server since "
  has "$output" "No new messages."
  bash "$SCRIPTS/send.sh" testteam bob alice "hello"
  run bash "$SCRIPTS/inbox.sh" testteam alice
  has "$output" "(2 hours ago). Newer messages may be waiting there."
  has "$output" "1 new message(s):"
}

@test "inbox.sh: --quiet and a fresh stamp say nothing about it" {
  reach_old 60
  run bash "$SCRIPTS/inbox.sh" testteam alice
  lacks "$output" "not reached"
  reach_old 7300
  run bash "$SCRIPTS/inbox.sh" testteam alice --quiet
  lacks "$output" "not reached"
}

@test "the host script prints the line, and only the line; the count script keeps its bare number" {
  reach_old 7300
  run bash "$SCRIPTS/sync-reach.sh" testteam
  [ "$status" -eq 0 ]
  has "$output" "This computer has not reached the agmsg server since "
  has "$output" "(2 hours ago). Newer messages may be waiting there."
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" = 1 ]
  run bash "$SCRIPTS/unread-count.sh" testteam alice
  [ "$output" = 0 ]
  reach_old 60
  run bash "$SCRIPTS/sync-reach.sh" testteam
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "the host script refuses a team name that is not a name" {
  run bash "$SCRIPTS/sync-reach.sh" "../x"
  [ "$status" -ne 0 ]
}

@test "per-turn hook: with no new messages the status line carries it; with messages it rides along" {
  reach_old 7300
  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' copilot /tmp/project-c"
  [ "$status" -eq 0 ]
  has "$output" "agmsg: no new messages"
  has "$output" "This computer has not reached the agmsg server since "
  rm -f "$TEST_SKILL_DIR/run/.lastcheck-alice"
  bash "$SCRIPTS/send.sh" testteam bob alice "hello"
  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' copilot /tmp/project-c"
  has "$output" "1 new message(s) in testteam"
  has "$output" "This computer has not reached the agmsg server since "
}

@test "per-turn hook: a fresh stamp adds nothing" {
  reach_old 60
  run bash -c "echo '{}' | bash '$SCRIPTS/check-inbox.sh' copilot /tmp/project-c"
  [ "$status" -eq 0 ]
  has "$output" "agmsg: no new messages"
  lacks "$output" "not reached"
}

@test "muse hook: a wake that happens anyway carries the line" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  reach_old 7300
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  has "$output" '"decision":"wake"'
  has "$output" "muse1@testteam"
  has "$output" "This computer has not reached the agmsg server since "
}

@test "muse hook: a stale stamp alone never wakes it, and a silent tick starts no reach process" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  reach_old 7300
  # a marker in place of the script: if the silent tick called it, the marker file would appear
  mv "$SCRIPTS/sync-reach.sh" "$SCRIPTS/sync-reach.sh.off"
  printf '#!/usr/bin/env bash\n: > "%s/reach-called"\n' "$TEST_SKILL_DIR" > "$SCRIPTS/sync-reach.sh"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  mv "$SCRIPTS/sync-reach.sh.off" "$SCRIPTS/sync-reach.sh"
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
  [ ! -e "$TEST_SKILL_DIR/reach-called" ]
}

@test "muse hook: the runtime's wake helper gets the line in its reason too" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  reach_old 7300
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  cat > "$TEST_SKILL_DIR/runtime.sh" <<'EOF'
silent() { printf 'HATCH_HOOK_RESULT:{"decision":"silent"}\n'; }
wake() { printf 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"%s"}\n' "$1"; }
EOF
  HATCH_HOOK_RUNTIME="$TEST_SKILL_DIR/runtime.sh" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  has "$output" "This computer has not reached the agmsg server since "
}
