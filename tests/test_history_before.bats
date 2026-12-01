#!/usr/bin/env bats

# history.sh --before: fetch one older page of a synced team, then list as usual.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-b
  bash "$SCRIPTS/send.sh" testteam alice bob "local-one" >/dev/null
  bash "$SCRIPTS/send.sh" testteam alice bob "local-two" >/dev/null
  CALLS="$BATS_TEST_TMPDIR/remote-sync-calls"
  : > "$CALLS"
}

teardown() { teardown_test_env; }

# Plain commands, so a miss fails the test wherever it sits in the body.
has() { case "$output" in *"$1"*) return 0 ;; esac; echo "output lacks: $1" >&2; return 1; }
lacks() { case "$output" in *"$1"*) echo "output has: $1" >&2; return 1 ;; esac; return 0; }

# Replaces the engine entry point with a stub that records how it was called and
# answers <stdout-line> and <exit status>, writing <stderr text> to stderr.
stub_engine() {
  local out="$1" rc="$2" err="$3"
  printf '%s\n' "$err" > "$BATS_TEST_TMPDIR/stub-err"
  printf '%s\n' "$out" > "$BATS_TEST_TMPDIR/stub-out"
  cat > "$SCRIPTS/remote-sync.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CALLS"
cat "$BATS_TEST_TMPDIR/stub-err" >&2
cat "$BATS_TEST_TMPDIR/stub-out"
exit $rc
EOF
  chmod +x "$SCRIPTS/remote-sync.sh"
}

@test "history --before on a team that is not synced says so and still lists the local history" {
  # the real engine, with no server binding for this team
  run bash "$SCRIPTS/history.sh" testteam --before
  [ "$status" -eq 0 ]
  has "not synced with a server"
  has "local-one"
  has "local-two"
}

@test "history --before asks the engine for one page of this team, nothing else" {
  stub_engine "fetched=0" 0 "agmsg: history --before: fetched 0 older message(s)"
  run bash "$SCRIPTS/history.sh" testteam --before
  [ "$status" -eq 0 ]
  [ "$(wc -l < "$CALLS" | tr -d ' ')" -eq 1 ]
  [ "$(cat "$CALLS")" = "history --team testteam" ]
  has "local-two"
}

@test "the flag may come anywhere, and the agent and limit still apply" {
  stub_engine "fetched=0" 0 "note"
  run bash "$SCRIPTS/history.sh" --before testteam alice 1
  [ "$status" -eq 0 ]
  lacks "local-one"
  has "local-two"
}

@test "the page that was just fetched is listed in full with the usual window, in time order, once each" {
  SERVER_ID=018f3f7e-0000-7000-8000-000000000000
  TEAM_ID=018f3f7e-0000-7000-8000-000000000001
  export AGMSG_STORAGE_DRIVER=sqlite SKILL_DIR="$TEST_SKILL_DIR"
  . "$SCRIPTS/lib/storage.sh"
  agmsg_storage_load
  sync_page() {  # <from> <count> <low or empty>
    jq -nc --argjson from "$1" --argjson count "$2" '
      range($from; $from + $count) as $seq |
      {type:"sync_pull_message",server_seq:($seq|tostring),
       id:("550e8400-e29b-41d4-a716-" + (("000000000000" + ($seq|tostring))[-12:])),
       server_received_at:"2026-07-20T13:00:00.000000Z",
       envelope:{v:1,cipher:"none",key_id:null,blob:("blob-" + ($seq|tostring))},
       status:"importable",policy_revision:"0",local_security_revision:"0",
       projection:{body:("held-" + ($seq|tostring)),from_agent:"alice",to_agent:"bob",
         created_at:("2026-07-" + (($seq + 10)|tostring) + "T13:00:00.000000Z")}}'
    printf '{"type":"sync_pull_cursor","next_after":"15","history_low":"%s"}\n' "${3:-}"
  }
  # five recent messages are held; the window is only the latest ONE
  run storage_sync_apply_pull testteam "$SERVER_ID" "$TEAM_ID" 1 <<<"$(sync_page 11 5 "")"
  [ "$status" -eq 0 ]
  # the engine stand-in applies the older page for real and says where it went
  cat > "$SCRIPTS/remote-sync.sh" <<EOF
#!/usr/bin/env bash
cd "$BATS_TEST_TMPDIR" && cat "$BATS_TEST_TMPDIR/older.jsonl" | bash "$SCRIPTS/internal/storage-sync-driver.sh" apply testteam "$SERVER_ID" "$TEAM_ID" 1 >/dev/null
printf 'fetched=5\nrange=6:10\n'
EOF
  chmod +x "$SCRIPTS/remote-sync.sh"
  sync_page 6 5 6 > "$BATS_TEST_TMPDIR/older.jsonl"
  run bash "$SCRIPTS/history.sh" testteam "" 1 --before
  [ "$status" -eq 0 ]
  # the fetched page (held-6..10) and the window of ONE (the newest, local-two),
  # each once, oldest first; held-11..15 are older than local-two and outside it
  [ "$(printf '%s\n' "$output" | grep -o 'held-[0-9]*\|local-[a-z]*' | paste -sd' ' -)" = "held-6 held-7 held-8 held-9 held-10 local-two" ]
}

@test "a fetched page that cannot be read back is said so, and the status fails" {
  stub_engine "fetched=5
range=6:10" 0 "note"
  # the adapter the listing asks for the page now fails (11: the store is busy)
  local real="$SCRIPTS/internal/storage-sync-driver.sh"
  cp "$real" "$real.real"
  printf '#!/usr/bin/env bash\nif [ "$1" = history-range ]; then echo "store is busy" >&2; exit 11; fi\nexec bash "%s.real" "$@"\n' "$real" > "$real"
  chmod +x "$real"
  run bash "$SCRIPTS/history.sh" testteam --before
  mv -f "$real.real" "$real"
  [ "$status" -eq 11 ]
  has "could not be read back (exit 11)"
  has "6..10"
  has "local-two"
}

@test "without --before the engine is not called" {
  stub_engine "fetched=0" 0 "note"
  run bash "$SCRIPTS/history.sh" testteam
  [ "$status" -eq 0 ]
  [ ! -s "$CALLS" ]
}

@test "a failed fetch is reported, the local history is still listed, and the status says it failed" {
  stub_engine "" 1 "agmsg: server unreachable"
  run bash "$SCRIPTS/history.sh" testteam --before
  [ "$status" -eq 1 ]
  has "server unreachable"
  has "local-two"
}

@test "a busy store is stated and nothing is listed as fetched" {
  stub_engine "fetched=0" 0 "agmsg: history --before: another process holds this team's store right now; nothing was fetched or written, try again shortly"
  run bash "$SCRIPTS/history.sh" testteam --before
  [ "$status" -eq 0 ]
  has "nothing was fetched or written"
  has "local-two"
}
