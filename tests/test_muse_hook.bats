#!/usr/bin/env bats
# muse-hook.sh: the agmsg-inbox hook of Muse's runtime.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_MUSE_HOOKS_DIR="$TEST_SKILL_DIR/hooks"
  bash "$SCRIPTS/join.sh" testteam muse1 muse /tmp/project-m
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
}

teardown() { teardown_test_env; }

@test "muse-hook: install writes the definition and an executable script, remove deletes both" {
  run bash "$SCRIPTS/muse-hook.sh" install --interval 20
  [ "$status" -eq 0 ]
  [ -x "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
  grep -q '"poll_interval_secs": 20' "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" status
  case "$output" in *"installed (every 20s)"*) ;; *) return 1 ;; esac
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -eq 0 ]
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json" ]
  run bash "$SCRIPTS/muse-hook.sh" status
  case "$output" in *"not installed"*) ;; *) return 1 ;; esac
}

@test "muse-hook: the script is silent with no mail and wakes with a count when a muse member has unread" {
  bash "$SCRIPTS/muse-hook.sh" install
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  case "$output" in *'"decision":"wake"'*"1 unread"*"muse1@testteam"*) ;; *) return 1 ;; esac
  # waking does not read the mail
  run bash "$SCRIPTS/unread-count.sh" testteam muse1
  [ "$output" = 1 ]
}

@test "muse-hook: mail for a non-muse member does not wake" {
  bash "$SCRIPTS/muse-hook.sh" install
  bash "$SCRIPTS/send.sh" testteam muse1 bob "to bob"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
}

@test "muse-hook: a file that is not agmsg's is never overwritten or removed" {
  mkdir -p "$AGMSG_MUSE_HOOKS_DIR/scripts"
  echo "mine" > "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  [ "$(cat "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh")" = mine ]
}

@test "muse-hook: a bad interval is refused" {
  run bash "$SCRIPTS/muse-hook.sh" install --interval 3
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" install --interval abc
  [ "$status" -ne 0 ]
}

@test "muse-hook: a foreign definition alone is neither overwritten nor removed, and no script is written" {
  mkdir -p "$AGMSG_MUSE_HOOKS_DIR/definitions"
  echo '{"id":"agmsg-inbox","mine":true}' > "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -ne 0 ]
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  grep -q '"mine":true' "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
}

@test "muse-hook: a hook written by another install root is foreign" {
  bash "$SCRIPTS/muse-hook.sh" install
  sed -i.bak "s|owner=$TEST_SKILL_DIR|owner=/elsewhere/agmsg2|" "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  [ -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
}

@test "muse-hook: an unreadable store is reported, not turned into a normal silent" {
  bash "$SCRIPTS/muse-hook.sh" install
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  echo "garbage" > "$TEST_SKILL_DIR/scripts/unread-count.sh"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  refute grep -q 'decision' <<<"$output"
  case "$output" in *"could not read unread counts"*"muse1@testteam"*) ;; *) return 1 ;; esac
}
