#!/usr/bin/env bats

# send.sh and inbox.sh, on an engine team, read the engine's own last
# over_capacity refusal record and say so -- once per call, never waiting on
# the engine itself. See scripts/lib/storage-full-notice.sh.

load test_helper

setup() {
  setup_test_env
  unset AGMSG_SYNC_CONNECTION_DIR
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ" "$TEST_SKILL_DIR/run"
  bash "$SCRIPTS/join.sh" team alice claude-code "$PROJ" >/dev/null
  bash "$SCRIPTS/join.sh" team bob claude-code "$PROJ" >/dev/null
}

teardown() { teardown_test_env; }

# A real end-to-end round trip against a live mock server, proving the
# record is written by `once`/runLoop and read matching the team's actual
# binding, is tests/test_remote.bats's own job (over the real connect/fetch
# path, no stub). These tests are about the WORDING/cloud/staleness logic
# downstream of a record that already matches the current binding -- so the
# team's config carries a real-shaped remote_binding (not from a live
# connect; connecting through a mock server lives in test_remote.bats) and
# the hand-written record names exactly that binding, which is what the
# identity check in storage-full-notice.sh requires before showing anything.
bind_team() {
  local cfg="$TEST_SKILL_DIR/teams/team/config.json" tmp="$cfg.tmp"
  python3 -c '
import json, sys
path = sys.argv[1]
with open(path) as f:
    doc = json.load(f)
doc["remote_binding"] = {"remote_team_id": "rt-1", "server_instance_id": "srv-1", "endpoint": "https://sync.example.test/v1"}
with open(path, "w") as f:
    json.dump(doc, f)
' "$cfg"
}

# The record's endpoint_sha256 is a digest of the SAME endpoint bind_team
# puts in remote_binding -- the binding check compares digests, never the
# endpoint text itself (it can carry a /t/<token> path).
write_storage_full() {
  local digest
  digest="$(printf '%s' "https://sync.example.test/v1" | shasum -a 256 | cut -d' ' -f1)"
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"endpoint_host\":\"sync.example.test\",\"endpoint_sha256\":\"$digest\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"${1-}\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  bind_team
}

# Counting shims: each logs one line and runs the real program by ABSOLUTE
# path (a shim that looks its own name up on PATH starts itself again).
make_sqlite_shim() {
  local dir="$BATS_TEST_TMPDIR/shims" real
  mkdir -p "$dir"
  : > "$BATS_TEST_TMPDIR/starts.log"
  real="$(command -v sqlite3)"
  printf '#!/bin/bash\necho sqlite3 >> "%s"\nexec "%s" "$@"\n' "$BATS_TEST_TMPDIR/starts.log" "$real" > "$dir/sqlite3"
  chmod +x "$dir/sqlite3"
  SHIM_DIR="$dir"
}
count_sqlite3() { grep -c '^sqlite3$' "$BATS_TEST_TMPDIR/starts.log" || true; }

@test "storage-full-notice.sh: a present record costs exactly one sqlite3 -- detail and cloud-wording share one validated read, not two" {
  write_storage_full ""
  make_sqlite_shim
  : > "$BATS_TEST_TMPDIR/starts.log"
  run env PATH="$SHIM_DIR:$PATH" AGMSG_SYNC_CONNECTION_DIR="$TEST_SKILL_DIR" bash -c '
    source "'"$SCRIPTS"'/lib/storage-full-notice.sh"
    json="$(storage_full_record team)" || exit 1
    storage_full_detail_from "$json" >/dev/null
    storage_full_is_cloud_from "$json" >/dev/null
    exit 0
  '
  [ "$status" -eq 0 ]
  [ "$(count_sqlite3)" -eq 1 ] || { cat "$BATS_TEST_TMPDIR/starts.log" >&2; return 1; }
}

@test "send: no refusal record, the usual line, unchanged" {
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: over_capacity with the server's own sentence shows it, once, instead of Sent" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Stored for bob in team team: Free allows 100 messages; delete some or upgrade." ]
}

@test "send: over_capacity with no server sentence falls back to the approved client wording, never inventing one" {
  write_storage_full ""
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Stored for bob in team team: The storage of this account is full. This message is saved on this computer, not sent yet. It goes out by itself when space frees up." ]
}

@test "send: the client never says agmsg cloud, a plan name, or billing/support on its own" {
  write_storage_full ""
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  refute grep -qi 'agmsg cloud\|billing\|support@jugemu' <<<"$output"
}

@test "send: a record naming no current binding (rebind, team moved, or just never connected) is not shown; the usual line runs" {
  # No bind_team call: the team stays local-only/unconnected, and the record
  # names a binding (rt-1/srv-1) that matches nothing current -- the same
  # "whose is it" gap a stray leftover record on an unconnected team has.
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"endpoint_host\":\"sync.example.test\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"Free allows 100 messages; delete some or upgrade.\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: a disconnected team's old record is not shown, even with matching ids and endpoint" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  local cfg="$TEST_SKILL_DIR/teams/team/config.json"
  python3 -c '
import json, sys
path = sys.argv[1]
with open(path) as f:
    doc = json.load(f)
doc["remote_binding"]["disconnected_at"] = "'"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)"'"
with open(path, "w") as f:
    json.dump(doc, f)
' "$cfg"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: the same remote/server ids at a different endpoint origin hides the previous refusal -- the ids alone are not enough" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  local cfg="$TEST_SKILL_DIR/teams/team/config.json"
  python3 -c '
import json, sys
path = sys.argv[1]
with open(path) as f:
    doc = json.load(f)
doc["remote_binding"]["endpoint"] = "https://new.example.test/v1"
with open(path, "w") as f:
    json.dump(doc, f)
' "$cfg"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: a record 6 minutes old (older than the 5-minute freshness window) is not shown -- the stopped-engine case send/inbox cannot check a live process for" {
  local six_min_ago
  six_min_ago="$(date -u -v-6M +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d '6 minutes ago' +%Y-%m-%dT%H:%M:%S.000Z)"
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$six_min_ago\",\"endpoint_host\":\"sync.example.test\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"Free allows 100 messages; delete some or upgrade.\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  bind_team
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: a record 4 minutes old (inside the 5-minute freshness window) is still shown" {
  local four_min_ago digest
  four_min_ago="$(date -u -v-4M +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d '4 minutes ago' +%Y-%m-%dT%H:%M:%S.000Z)"
  digest="$(printf '%s' "https://sync.example.test/v1" | shasum -a 256 | cut -d' ' -f1)"
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$four_min_ago\",\"endpoint_host\":\"sync.example.test\",\"endpoint_sha256\":\"$digest\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"Free allows 100 messages; delete some or upgrade.\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  bind_team
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Stored for bob in team team: Free allows 100 messages; delete some or upgrade." ]
}

@test "send: a record with a future timestamp (clock skew) is not shown -- age must be non-negative, not merely within 300s" {
  local in_future digest
  in_future="$(date -u -v+1H +%Y-%m-%dT%H:%M:%S.000Z 2>/dev/null || date -u -d '1 hour' +%Y-%m-%dT%H:%M:%S.000Z)"
  digest="$(printf '%s' "https://sync.example.test/v1" | shasum -a 256 | cut -d' ' -f1)"
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$in_future\",\"endpoint_host\":\"sync.example.test\",\"endpoint_sha256\":\"$digest\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"Free allows 100 messages; delete some or upgrade.\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  bind_team
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "send: a stale over_capacity record (older than the last successful cycle) is not shown; the usual line runs" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  printf '%s\n' '{"last_success_at":"2099-01-01T00:00:00.000Z"}' > "$TEST_SKILL_DIR/run/remote-sync.team.cycles.json"
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [ "$output" = "Sent to bob in team team" ]
}

@test "inbox: over_capacity shows the server's sentence once, with no new new-messages wording lost" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run bash "$SCRIPTS/inbox.sh" team bob
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: Free allows 100 messages; delete some or upgrade.' <<<"$output"
  [ "$(grep -c 'Free allows 100 messages' <<<"$output")" -eq 1 ]
}

@test "inbox: no refusal record says nothing about storage" {
  run bash "$SCRIPTS/inbox.sh" team bob
  [ "$status" -eq 0 ]
  refute grep -qi 'storage is full\|storage of this account' <<<"$output"
}

@test "inbox --quiet says nothing about storage either way (a hook's own silent mode, like the existing fetch note)" {
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run bash "$SCRIPTS/inbox.sh" team bob --quiet
  [ "$status" -eq 0 ]
  refute grep -qi 'storage is full\|Free allows 100' <<<"$output"
}

# A fetch-mode team (a host with no resident engine) still runs a bounded round
# on every send and inbox call -- that round itself is what would have written
# this refusal record a moment earlier. The round's own failure/reason text must
# not paper over a storage-full answer with a generic "sent nothing".
setup_fetch_team() {
  printf 'fetch\n' > "$TEST_SKILL_DIR/run/remote-sync.team.mode"
  printf '%s\n' 'agmsg_fetch_round() { AGMSG_FETCH_REASON="the round trip sent nothing"; return 1; }' \
    >> "$SCRIPTS/lib/fetch-team.sh"
}

@test "send on a fetch team: over_capacity after the bounded round shows the server's sentence, not the generic round-trip reason" {
  setup_fetch_team
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  grep -qF 'Free allows 100 messages; delete some or upgrade.' <<<"$output"
  refute grep -qF 'the round trip sent nothing' <<<"$output"
}

@test "send on a fetch team: over_capacity with no server sentence uses the fetch-team ending, not the engine-team one" {
  setup_fetch_team
  write_storage_full ""
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  [[ "$output" == *"It goes out with your next send or inbox check once space is free."* ]]
}

@test "send --json on a fetch team: over_capacity reports on_server false, same as any other unacked send" {
  setup_fetch_team
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run bash "$SCRIPTS/send.sh" team alice bob "hi" --json
  [ "$status" -eq 0 ]
  [[ "$output" == *'"on_server":false'* ]]
}

@test "inbox on a fetch team: over_capacity after the bounded round shows the server's sentence" {
  setup_fetch_team
  write_storage_full "Free allows 100 messages; delete some or upgrade."
  run env AGMSG_INBOX_SKIP_FETCH=1 bash "$SCRIPTS/inbox.sh" team bob
  [ "$status" -eq 0 ]
  grep -qF 'agmsg: Free allows 100 messages; delete some or upgrade.' <<<"$output"
}

@test "over_capacity on a cloud server (endpoint_host under agmsg.cloud) names agmsg cloud and an upgrade; a self-run server does not" {
  local digest
  digest="$(printf '%s' "https://sync.example.test/v1" | shasum -a 256 | cut -d' ' -f1)"
  printf '%s\n' "{\"type\":\"sync_refusal\",\"status\":413,\"code\":\"over_capacity\",\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%S.000Z)\",\"endpoint_host\":\"sync.agmsg.cloud\",\"endpoint_sha256\":\"$digest\",\"team_id\":\"team\",\"remote_team_id\":\"rt-1\",\"server_instance_id\":\"srv-1\",\"detail\":\"\"}" \
    > "$TEST_SKILL_DIR/run/remote-sync.team.refusal.json"
  bind_team
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  grep -qF 'Your agmsg cloud storage is full' <<<"$output"
  grep -qi 'upgrade' <<<"$output"

  write_storage_full ""
  run bash "$SCRIPTS/send.sh" team alice bob "hi"
  [ "$status" -eq 0 ]
  refute grep -qi 'agmsg cloud\|upgrade' <<<"$output"
}
