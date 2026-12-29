#!/usr/bin/env bats

# send.sh tells the sender when agmsgd has a down record for the recipient's
# seat (#1910): the message is stored, but not delivered yet.

load test_helper

setup() {
  setup_test_env
  unset AGMSG_SYNC_CONNECTION_DIR
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ" "$TEST_SKILL_DIR/run"
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
  # shellcheck disable=SC1091
  . "$TEST_SKILL_DIR/scripts/lib/down-notice.sh"
}

teardown() { teardown_test_env; }

@test "no record: send prints only the usual line" {
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "a down record for the recipient adds a stored-but-not-delivered note; other seats are not mentioned" {
  down_notice_set "$(down_notice_key agmsgd.seat team/bob)" down "socket gone" "run /agmsg actas bob in that session"
  run bash "$SCRIPTS/send.sh" team bob alice "hi"
  [ "$output" = "Sent to alice in team team" ]
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "Sent to bob in team team"
  printf '%s\n' "$output" | grep -qF "bob is not reachable by agmsgd since"
  printf '%s\n' "$output" | grep -qF "stored but not delivered"
  down_notice_clear "$(down_notice_key agmsgd.seat team/bob)"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$output" = "Sent to bob in team team" ]
}

@test "the daemon's own reason text is not repeated in the note" {
  down_notice_set "$(down_notice_key agmsgd.seat team/bob)" down "agmsgd cannot reach bob@team (sessions_file_socket_missing); messages are stored but not delivered" "run /agmsg actas bob in that session"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "stored but not delivered yet (agmsgd cannot reach bob@team (sessions_file_socket_missing))."
  [ "$(printf '%s\n' "$output" | grep -o 'stored but not delivered' | wc -l | tr -d ' ')" = 1 ]
  # The record itself keeps the full text for doctor and session start.
  down_notice_list | grep -qF "; messages are stored but not delivered"
}

@test "a down record for agmsgd itself adds one line with the command that starts it; no record, no line" {
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$output" = "Sent to bob in team team" ]
  down_notice_set agmsgd down "agmsgd could not be started at session start" "'/x/scripts/agmsg' daemon start"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qF "Note: agmsgd has been down since"
  printf '%s\n' "$output" | grep -qF "Start it: '/x/scripts/agmsg' daemon start"
  down_notice_clear agmsgd
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$output" = "Sent to bob in team team" ]
}

# A record the OS zero-filled keeps only its file name. The sender is told no more than that.
@test "damaged records: the sender is told agmsgd may be down and may not deliver, with no time and no start command" {
  mkdir -p "$TEST_SKILL_DIR/run/down"
  local key; key="$(down_notice_key agmsgd.seat team/bob)"
  printf '\0\0\0\0\0\0\0\0' > "$TEST_SKILL_DIR/run/down/$key.json"
  printf '\0\0\0\0\0\0\0\0' > "$TEST_SKILL_DIR/run/down/agmsgd.json"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -qxF "Note: agmsgd may be down: its record is damaged and cannot be read."
  printf '%s\n' "$output" | grep -qxF "Note: agmsgd may not be delivering to bob: its record is damaged and cannot be read."
  refute grep -qE "since|Start it" <<<"$output"
}
