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

@test "the page that was just fetched is shown on top of the usual window" {
  stub_engine "fetched=1" 0 "note"
  run bash "$SCRIPTS/history.sh" testteam bob 1 --before
  [ "$status" -eq 0 ]
  # limit 1 plus the one fetched message
  has "local-one"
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
