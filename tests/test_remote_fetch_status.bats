#!/usr/bin/env bats

# `remote.sh status` (text and --json) and `remote.sh sync status` for a team that
# syncs on demand: how it syncs, how it started, the last successful round trip and
# how many local messages the server does not have yet. An engine team's output is
# not changed.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  export AGMSG_STORAGE_PATH="$BATS_TEST_TMPDIR/store"
  bash "$SCRIPTS/join.sh" odteam alice claude-code /tmp/project-a >/dev/null
  bash "$SCRIPTS/join.sh" odteam bob claude-code /tmp/project-b >/dev/null
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  CFG="$TEST_SKILL_DIR/teams/odteam/config.json"
  # A team bound to a server, as connect leaves it. Nothing here talks to one.
  jq --arg s "$SERVER_ID" --arg t "$TEAM_ID" '.remote_binding = {
      endpoint: "https://sync.example.test", server_instance_id: $s, remote_team_id: $t,
      protocol_version: 1, connected_at: "2026-12-01T09:00:00Z", disconnected_at: null,
      capabilities: {write_allowed_ciphers: ["none"]}}' "$CFG" > "$CFG.new"
  mv "$CFG.new" "$CFG"
  mkdir -p "$TEST_SKILL_DIR/run"
}

teardown() { teardown_test_env; }

set_mode() { printf 'fetch\n%s\n' "$1" > "$TEST_SKILL_DIR/run/remote-sync.odteam.mode"; }
stamp() { printf '{"type":"sync_cycle_stamp","first_success_at":"%s","last_success_at":"%s"}\n' "$1" "$1" > "$TEST_SKILL_DIR/run/remote-sync.odteam.cycles.json"; }

# Plain commands, so a miss fails the test wherever it sits in the body.
has() { case "$output" in *"$1"*) return 0 ;; esac; echo "output lacks: $1" >&2; return 1; }
lacks() { case "$output" in *"$1"*) echo "output has: $1" >&2; return 1 ;; esac; return 0; }

bind_store() {
  # The binding row a first sync creates, with the push cursor at the start.
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" start-after odteam "$SERVER_ID" "$TEAM_ID" 1 0
  [ "$status" -eq 0 ]
}

@test "a fetch team says it syncs on demand, and shows no engine fault" {
  set_mode from-now
  run bash "$SCRIPTS/remote.sh" status odteam
  [ "$status" -eq 0 ]
  has "odteam	connected (syncs on demand; no engine runs) since 2026-12-01T09:00:00Z"
  has "mode: fetch (syncs on demand; no engine runs in the background)"
  lacks "engine stopped"
  lacks "sync start"
  lacks "last fatal"
}

@test "the last successful round trip is shown, or said to be absent" {
  set_mode from-now
  run bash "$SCRIPTS/remote.sh" status odteam
  has "last successful round trip: none recorded yet"
  stamp 2026-12-01T10:15:00.000Z
  run bash "$SCRIPTS/remote.sh" status odteam
  has "last successful round trip: 2026-12-01T10:15:00.000Z"
}

@test "a pull that fell back to a full pull says so; one that started from now says nothing about it" {
  set_mode "full: the server holds no roster snapshot yet"
  run bash "$SCRIPTS/remote.sh" status odteam
  has "started: with a full pull, not from now (the server holds no roster snapshot yet)"
  set_mode from-now
  run bash "$SCRIPTS/remote.sh" status odteam
  lacks "started:"
}

@test "the unsent count is not known before anything has synced" {
  set_mode from-now
  run bash "$SCRIPTS/remote.sh" status odteam
  has "queued here: not known yet (nothing has synced)"
}

@test "the unsent count follows what the server has acknowledged" {
  set_mode from-now
  bind_store
  bash "$SCRIPTS/send.sh" odteam alice bob "one" >/dev/null
  bash "$SCRIPTS/send.sh" odteam alice bob "two" >/dev/null
  bash "$SCRIPTS/send.sh" odteam alice bob "three" >/dev/null
  run bash "$SCRIPTS/remote.sh" status odteam
  has "queued here: 3 message(s) waiting to be sent"
  # The push cursor moves past the first two, as it does when they are sent.
  second="$(agmsg_sqlite "$(agmsg_db_path odteam)" "SELECT seq FROM events WHERE type='message_sent' AND body='two';" | tr -d '\r')"
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" start-after odteam "$SERVER_ID" "$TEAM_ID" 1 "$second"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/remote.sh" status odteam
  has "queued here: 1 message(s) waiting to be sent"
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" start-after odteam "$SERVER_ID" "$TEAM_ID" 1 999999
  run bash "$SCRIPTS/remote.sh" status odteam
  has "queued here: nothing waiting to be sent"
  lacks "the server has"
}

@test "status --json carries sync_mode and fetch for a fetch team only" {
  set_mode from-now
  stamp 2026-12-01T10:15:00.000Z
  run bash "$SCRIPTS/remote.sh" status odteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.sync_mode')" = fetch ]
  [ "$(printf '%s' "$output" | jq -r '.fetch.last_success_at')" = "2026-12-01T10:15:00.000Z" ]
  [ "$(printf '%s' "$output" | jq -r '.fetch.queued')" = null ]
  [ "$(printf '%s' "$output" | jq -r '.fetch.full_pull_reason')" = null ]
  [ "$(printf '%s' "$output" | jq -r '.fetch.started')" = from-now ]
  [ "$(printf '%s' "$output" | jq -r '.fetch | has("mode")')" = false ]
  rm "$TEST_SKILL_DIR/run/remote-sync.odteam.mode"
  run bash "$SCRIPTS/remote.sh" status odteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r 'has("sync_mode") or has("fetch")')" = false ]
}

@test "an engine team's status is the engine's, with no fetch rows" {
  run bash "$SCRIPTS/remote.sh" status odteam
  [ "$status" -eq 0 ]
  has "odteam	connected (engine stopped"
  lacks "syncs on demand"
  lacks "queued here"
  lacks "last successful round trip"
}

@test "sync status on a fetch team says how it syncs, in standalone and agmsgd modes" {
  set_mode from-now
  stamp 2026-12-01T10:15:00.000Z
  run bash "$SCRIPTS/remote.sh" sync status odteam
  [ "$status" -eq 0 ]
  has "Team 'odteam' syncs on demand; nothing runs in the background."
  has "last successful round trip: 2026-12-01T10:15:00.000Z"
  printf 'agmsgd\n' > "$TEST_SKILL_DIR/run/sync-mode"
  run bash "$SCRIPTS/remote.sh" sync status odteam
  [ "$status" -eq 0 ]
  has "Team 'odteam' syncs on demand; nothing runs in the background."
  has "queued here:"
  lacks "agmsgd is not running"
}

@test "queued-count answers null for a store that does not exist, and writes nothing" {
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  run bash "$SCRIPTS/internal/storage-sync-driver.sh" queued-count nosuchteam "$SERVER_ID" "$TEAM_ID" 1
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.queued')" = null ]
  [ ! -e "$(agmsg_db_path nosuchteam)" ]
}

@test "a status reader that fails is said so, in text and in JSON, never an empty success" {
  set_mode from-now
  printf 'throw new Error("reader broke");\n' > "$SCRIPTS/internal/fetch-status.mjs"
  run bash "$SCRIPTS/remote.sh" status odteam
  [ "$status" -eq 0 ]
  has "fetch status could not be read:"
  has "reader broke"
  run bash "$SCRIPTS/remote.sh" status odteam --json
  [ "$status" -eq 0 ]
  [ "$(printf '%s' "$output" | jq -r '.sync_mode')" = fetch ]
  [ "$(printf '%s' "$output" | jq -r '.fetch')" = null ]
  [ "$(printf '%s' "$output" | jq -r '.fetch_error')" != null ]
  [[ "$(printf '%s' "$output" | jq -r '.fetch_error')" == *"reader broke"* ]]
}
