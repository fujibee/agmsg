#!/usr/bin/env bats
# agmsgd life support on a Claude Duet container (scripts/lib/duet-life.sh): the
# per-turn commands start agmsgd when it is turned on and not running, at most once
# a minute, and never off Duet, while it runs, or after a deliberate stop.

load test_helper
bats_require_minimum_version 1.5.0

setup() {
  setup_test_env
  export AGMSG_PLUGIN_DIRS=""
  export AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/mnt/.agmsg/agmsg"
  SD="$TEST_SKILL_DIR"
  mkdir -p "$SD/run"
  # A stand-in for the daemon CLI: records each call; fails when told to.
  CALLS="$BATS_TEST_TMPDIR/daemon-calls"
  cat > "$SD/scripts/agmsg" <<EOF
#!/usr/bin/env bash
printf '%s inner=%s\n' "\$*" "\${AGMSG_DUET_LIFE_INNER:-}" >> "$CALLS"
[ -z "\${STUB_FAIL:-}" ] || { echo "agmsgd: no usable Node" >&2; exit 1; }
echo "agmsgd: already running"
EOF
  chmod +x "$SD/scripts/agmsg"
  sqlite3 "$SD/run/install.db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('on');"
}

teardown() { teardown_test_env; }

_on_duet() { printf 'claude-code-remote\n' > "$SD/run/install-terminal"; }
_life() { bash -c '. "$1/scripts/lib/duet-life.sh" && agmsg_duet_life_support "$1"' _ "$SD"; }
_calls() { [ -f "$CALLS" ] && grep -c . "$CALLS" || echo 0; }

@test "off Duet: nothing runs and nothing is written" {
  printf 'dots\n' > "$SD/run/install-terminal"
  run _life
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(_calls)" -eq 0 ]
  [ ! -e "$SD/run/duet-life-support" ]
}

@test "Duet, turned on, no heartbeat: starts agmsgd once, marked as an inner run" {
  _on_duet
  run _life
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(_calls)" -eq 1 ]
  grep -qx 'daemon start inner=1' "$CALLS"
  [ -s "$SD/run/duet-life-support" ]
}

@test "Duet: a second command within a minute does not start it again" {
  _on_duet
  _life
  _life
  [ "$(_calls)" -eq 1 ]
}

@test "Duet: a minute later with no heartbeat since, it starts again" {
  _on_duet
  printf '%s\n' "$(( $(date +%s) - 120 ))" > "$SD/run/duet-life-support"
  touch -t 202001010000 "$SD/run/duet-life-support"
  _life
  [ "$(_calls)" -eq 1 ]
}

@test "Duet: a fresh heartbeat means it is running; nothing starts" {
  _on_duet
  printf '{}\n' > "$SD/run/agmsgd-heartbeat.json"
  _life
  [ "$(_calls)" -eq 0 ]
  [ -s "$SD/run/duet-life-support" ]
}

@test "Duet: a heartbeat written after the last check that has since gone stale starts it" {
  _on_duet
  printf '%s\n' "$(( $(date +%s) - 300 ))" > "$SD/run/duet-life-support"
  touch -t 202001010000 "$SD/run/duet-life-support"
  printf '{}\n' > "$SD/run/agmsgd-heartbeat.json"
  touch -t 202001010001 "$SD/run/agmsgd-heartbeat.json"
  _life
  [ "$(_calls)" -eq 1 ]
}

@test "Duet: a deliberate stop (turned off) is left alone" {
  _on_duet
  sqlite3 "$SD/run/install.db" "UPDATE daemon_intent SET desired = 'off';"
  _life
  [ "$(_calls)" -eq 0 ]
}

@test "Duet: a command run by agmsgd or by the start itself does not start it" {
  _on_duet
  AGMSG_DUET_LIFE_INNER=1 _life
  [ "$(_calls)" -eq 0 ]
}

@test "Duet: a failed start is one stderr line with the command to run; status stays 0" {
  _on_duet
  STUB_FAIL=1 run --separate-stderr _life
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"agmsgd is turned on but not running here, and starting it failed: agmsgd: no usable Node; run: bash $SD/scripts/agmsg daemon start"* ]]
}

@test "the per-turn commands each call it" {
  for f in inbox send actas-claim whoami team; do
    grep -q '^\. "\$SCRIPT_DIR/lib/duet-life.sh" && agmsg_duet_life_support "\${SCRIPT_DIR%/scripts}"\( >&"\$_O"\)\{0,1\}$' "$SCRIPTS/$f.sh"
  done
}

@test "send.sh keeps the life support's own output off stdout, so --json stays one line" {
  grep -q 'agmsg_duet_life_support "\${SCRIPT_DIR%/scripts}" >&"\$_O"$' "$SCRIPTS/send.sh"
}

@test "inbox.sh on Duet starts agmsgd before reading" {
  _on_duet
  bash "$SCRIPTS/join.sh" t1 alice claude-code "$BATS_TEST_TMPDIR/p" >/dev/null 2>&1
  rm -f "$CALLS" "$SD/run/duet-life-support"
  run bash "$SCRIPTS/inbox.sh" t1 alice
  [ "$status" -eq 0 ]
  # The per-turn life support starts it once, marked as an inner run. The stand-in writes no
  # heartbeat, so the inbox's own readiness check may try one more start; that one is not inner.
  [ "$(grep -c 'daemon start inner=1' "$CALLS")" -eq 1 ]
}

@test "actas-claim on Duet: a member registered at the old container's path is registered here too and claimed" {
  _on_duet
  mkdir -p "$BATS_TEST_TMPDIR/root" "$BATS_TEST_TMPDIR/home-user"
  bash "$SCRIPTS/join.sh" my-agents duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  run --separate-stderr bash "$SCRIPTS/actas-claim.sh" "$BATS_TEST_TMPDIR/home-user" claude-code duet sid-1
  [ "$status" -eq 0 ]
  grep -q '^status=ok team=my-agents' <<<"$output"
  grep -qF "registered it at $BATS_TEST_TMPDIR/home-user too, in team my-agents" <<<"$stderr"
  bash "$SCRIPTS/identities.sh" "$BATS_TEST_TMPDIR/home-user" claude-code | grep -q 'duet'
  bash "$SCRIPTS/identities.sh" "$BATS_TEST_TMPDIR/root" claude-code | grep -q 'duet'
}

@test "actas-claim off Duet: a member registered elsewhere stays not_registered" {
  mkdir -p "$BATS_TEST_TMPDIR/root" "$BATS_TEST_TMPDIR/home-user"
  bash "$SCRIPTS/join.sh" my-agents duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  run bash "$SCRIPTS/actas-claim.sh" "$BATS_TEST_TMPDIR/home-user" claude-code duet sid-1
  [ "$status" -eq 2 ]
  grep -qx 'status=not_registered' <<<"$output"
  refute bash -c "bash '$SCRIPTS/identities.sh' '$BATS_TEST_TMPDIR/home-user' claude-code | grep -q duet"
}

@test "actas-claim on Duet: a name in two teams is registered here in both and claimed in both" {
  _on_duet
  mkdir -p "$BATS_TEST_TMPDIR/root" "$BATS_TEST_TMPDIR/home-user"
  bash "$SCRIPTS/join.sh" team-a duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  bash "$SCRIPTS/join.sh" team-b duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  run bash "$SCRIPTS/actas-claim.sh" "$BATS_TEST_TMPDIR/home-user" claude-code duet sid-1
  [ "$status" -eq 0 ]
  grep -q '^status=ok' <<<"$output"
  grep -q 'team=team-a' <<<"$output"
  grep -q 'team=team-b' <<<"$output"
}

@test "actas-claim on Duet: a name never joined is not registered anywhere new" {
  _on_duet
  mkdir -p "$BATS_TEST_TMPDIR/root" "$BATS_TEST_TMPDIR/home-user"
  bash "$SCRIPTS/join.sh" team-a duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  run bash "$SCRIPTS/actas-claim.sh" "$BATS_TEST_TMPDIR/home-user" claude-code nobody sid-1
  [ "$status" -eq 2 ]
  grep -qx 'status=not_registered' <<<"$output"
  refute bash -c "bash '$SCRIPTS/identities.sh' '$BATS_TEST_TMPDIR/home-user' claude-code | grep -q ."
}

@test "actas-claim on Duet: a team where registering fails says so with the command, and the other team is still claimed" {
  _on_duet
  mkdir -p "$BATS_TEST_TMPDIR/root" "$BATS_TEST_TMPDIR/home-user"
  bash "$SCRIPTS/join.sh" team-a duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  bash "$SCRIPTS/join.sh" team-b duet claude-code "$BATS_TEST_TMPDIR/root" >/dev/null 2>&1
  # join.sh fails for team-b only.
  mv "$SCRIPTS/join.sh" "$SCRIPTS/join.real.sh"
  printf '#!/usr/bin/env bash\n[ "$1" = team-b ] && exit 1\nexec bash "%s/join.real.sh" "$@"\n' "$SCRIPTS" > "$SCRIPTS/join.sh"
  run --separate-stderr bash "$SCRIPTS/actas-claim.sh" "$BATS_TEST_TMPDIR/home-user" claude-code duet sid-1
  [ "$status" -eq 0 ]
  grep -q 'team=team-a' <<<"$output"
  grep -qF "registering duet at $BATS_TEST_TMPDIR/home-user in team team-b failed; run: bash" <<<"$stderr"
}
