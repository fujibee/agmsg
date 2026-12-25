#!/usr/bin/env bats
# entry.sh: the one sentence /agmsg prints first, per state, with a stubbed server round trip.

load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  bash "$SCRIPTS/join.sh" testteam alice claude-code /tmp/project-a
  bash "$SCRIPTS/join.sh" testteam bob claude-code /tmp/project-a
  CALLS="$TEST_SKILL_DIR/stub-remote-calls"
  : > "$CALLS"
  # A stand-in remote.sh: records each call, answers what the test set.
  cat > "$SCRIPTS/remote.sh" <<STUB
#!/usr/bin/env bash
printf '%s\\n' "\$*" >> "$CALLS"
if [ "\${1:-}" = reapprove ]; then
  [ -z "\${STUB_LINK_OUT:-}" ] || printf '%s\\n' "\$STUB_LINK_OUT" >&2
  [ -z "\${STUB_LINK_ERR:-}" ] || printf '%s\\n' "\$STUB_LINK_ERR" >&2
  exit "\${STUB_LINK_RC:-0}"
fi
[ -z "\${STUB_ERR:-}" ] || printf '%s\\n' "\$STUB_ERR" >&2
[ -z "\${STUB_OUT:-}" ] || printf '%s\\n' "\$STUB_OUT"
exit "\${STUB_RC:-0}"
STUB
  # The read mark goes out through remote-sync.sh read-flush (the read-state step alone), not
  # through a second remote.sh round trip: stand it in and record its calls apart.
  FLUSHES="$TEST_SKILL_DIR/stub-flush-calls"
  : > "$FLUSHES"
  cat > "$SCRIPTS/remote-sync.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$FLUSHES"
[ -z "\${STUB_FLUSH_ERR:-}" ] || printf '%s\n' "\$STUB_FLUSH_ERR" >&2
exit "\${STUB_FLUSH_RC:-0}"
STUB
  mkdir -p "$TEST_SKILL_DIR/run"
}

teardown() { teardown_test_env; }

fetch_mode() { printf 'fetch\nfrom-now\n' > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"; }
terminal() { printf '%s\n' "$1" > "$TEST_SKILL_DIR/run/install-terminal"; }
entry() { run bash "$SCRIPTS/entry.sh" "$@"; }
like() { case "$1" in $2) return 0 ;; esac; return 1; }
unlike() { case "$1" in $2) return 1 ;; esac; return 0; }
calls() { grep -c . "$CALLS" || true; }
flushes() { grep -c . "$FLUSHES" || true; }

@test "a local team: one sentence, no round trip" {
  entry testteam alice
  [ "$status" -eq 0 ]
  [ "$output" = "agmsg is working: nothing waiting." ]
  [ "$(calls)" -eq 0 ]
}

@test "a fetch team, healthy: signed in, checked just now; exactly one round trip" {
  fetch_mode
  STUB_OUT="Fetched team 'testteam': sent 0, received 0 message(s), queued here: 0." entry testteam alice
  [ "$output" = "agmsg is working: signed in, checked just now, nothing waiting." ]
  [ "$(calls)" -eq 1 ]
}

@test "mail waiting: the sentence comes first, then the inbox text, one round trip to look, one read-state upload for the read mark" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  fetch_mode
  STUB_OUT="queued here: 0." entry testteam alice
  [ "${lines[0]}" = "1 message waiting. The sender sees them as read." ]
  like "${lines[1]}" "1 new message(s):"
  like "$output" "*hello there*"
  [ "$(calls)" -eq 1 ]
  [ "$(flushes)" -eq 1 ]
}

@test "several teams: --many starts the sentence with the team" {
  entry --many testteam alice
  [ "$output" = "testteam: agmsg is working: nothing waiting." ]
}

@test "each refusal is its own sentence and names the one command" {
  fetch_mode
  STUB_RC=1 STUB_ERR="agmsg: this machine was removed from the account; it will not sync again until it is approved again." entry testteam alice
  like "${lines[0]}" "This machine was removed from your agmsg cloud*Open the approval link below, then run: *reapprove 'testteam'*"
  STUB_RC=1 STUB_ERR="agmsg: this machine's approval expired from disuse; approve it again with: remote.sh reapprove <team>" entry testteam alice
  like "${lines[0]}" "This machine was not used for 90 days*Open the approval link below*reapprove 'testteam'*"
  STUB_RC=1 STUB_ERR="agmsg: this machine was signed in again elsewhere or reinstalled; this copy no longer syncs." entry testteam alice
  like "${lines[0]}" "This machine was signed in again elsewhere*Open the approval link below*reapprove 'testteam'*"
  STUB_RC=1 STUB_ERR="agmsg: this machine must be approved again on that server: remote.sh reapprove testteam" entry testteam alice
  like "${lines[0]}" "This machine is not signed in yet. Open the approval link below*reapprove 'testteam'*"
  STUB_RC=1 STUB_ERR="agmsg: this machine is not approved for this team; run: remote.sh grant-add <team>" entry testteam alice
  like "${lines[0]}" "This machine is not allowed to use this team*grant-add 'testteam'"
}

# A stand-in update-command.sh: answers what the test set for --newer-only.
stub_update_command() {
  cat > "$SCRIPTS/update-command.sh" <<STUB
#!/usr/bin/env bash
[ "\${1:-}" = --newer-only ] || exit 2
[ -z "\${STUB_UPD:-}" ] || printf '%s\n' "\$STUB_UPD"
exit "\${STUB_UPD_RC:-0}"
STUB
}

@test "stage 2 only (nothing prints this refusal today): a too-old refusal says to update" {
  fetch_mode
  stub_update_command
  STUB_UPD="npx -y agmsg@1.11.0-rc.2 install --update" STUB_RC=1 STUB_ERR="agmsg: the server says this client is too old" entry testteam alice
  [ "${lines[0]}" = "agmsg here is too old for this server. Update with: npx -y agmsg@1.11.0-rc.2 install --update" ]
}

@test "too old with no newer agmsg published names no command, so nothing reinstalls the same version" {
  fetch_mode
  stub_update_command
  STUB_UPD_RC=3 STUB_RC=1 STUB_ERR="agmsg: the server says this client is too old" entry testteam alice
  like "${lines[0]}" "agmsg here is too old for this server, and no newer release is published yet*"
  unlike "$output" "*Update with*"
  unlike "$output" "*install --update*"
}

@test "a round trip that hit its bound says it could not check, never nothing waiting" {
  fetch_mode
  STUB_RC=14 STUB_ERR="timed out" entry testteam alice
  like "${lines[0]}" "I could not check: the round trip did not finish within 5 s, and mail may still be on the server.*"
  unlike "$output" "*nothing waiting*"
}

@test "an unreachable server says I could not check with the reason" {
  fetch_mode
  STUB_RC=7 STUB_ERR="agmsg: could not connect" entry testteam alice
  like "${lines[0]}" "I could not check: could not connect. This machine had 0 messages waiting."
}

@test "the bound is 5 s by default and 60 at most, on a hook host too" {
  fetch_mode
  terminal muse
  STUB_OUT="queued here: 0." entry testteam alice
  grep -q -- "--bound 5 " "$CALLS"
  AGMSG_ENTRY_FETCH_SECONDS=999 STUB_OUT="queued here: 0." entry testteam alice
  [ "$(grep -c -- '--bound 5 ' "$CALLS")" -eq 2 ]
  AGMSG_ENTRY_FETCH_SECONDS=60 STUB_OUT="queued here: 0." entry testteam alice
  grep -q -- "--bound 60 " "$CALLS"
}

@test "per-host words on a healthy answer" {
  terminal dots
  entry testteam alice
  like "$output" "*at the next scheduled check, or ask me.*"
  terminal grokbot
  entry testteam alice
  like "$output" "*at the next scheduled check, or ask me.*"
  terminal claude-code-remote
  entry testteam alice
  like "$output" "*I check each time you write to me.*"
  terminal tmux
  entry testteam alice
  [ "$output" = "agmsg is working: nothing waiting." ]
}

@test "Muse: its words, and a missing hook is put back after the answer" {
  terminal muse
  export AGMSG_MUSE_HOOKS_DIR="$TEST_SKILL_DIR/hooks"
  entry testteam alice
  [ "${lines[0]}" = "agmsg is working: nothing waiting. New mail that arrives while we talk shows up within about 30 s." ]
  [ "${lines[1]}" = "The Muse inbox hook was missing; I put it back." ]
  run bash "$SCRIPTS/muse-hook.sh" status
  like "$output" "muse hook: installed*"
}

@test "agmsgd turned on but not running: the answer first, then one start and one line" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "CREATE TABLE daemon_intent(desired TEXT); INSERT INTO daemon_intent VALUES('on');"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/agmsg-calls"\n' "$TEST_SKILL_DIR" > "$SCRIPTS/agmsg"
  entry testteam alice
  [ "${lines[0]}" = "agmsg is working: nothing waiting." ]
  [ "${lines[1]}" = "agmsgd was stopped; I started it." ]
  [ "$(cat "$TEST_SKILL_DIR/agmsg-calls")" = "daemon start" ]
}

@test "agmsgd left alone: intent off, or a fresh heartbeat" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "CREATE TABLE daemon_intent(desired TEXT); INSERT INTO daemon_intent VALUES('off');"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/agmsg-calls"\n' "$TEST_SKILL_DIR" > "$SCRIPTS/agmsg"
  entry testteam alice
  [ ! -e "$TEST_SKILL_DIR/agmsg-calls" ]
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  : > "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json"
  entry testteam alice
  [ ! -e "$TEST_SKILL_DIR/agmsg-calls" ]
}

@test "agmsgd intent unreadable (install.db unreadable): never read as off, said plainly" {
  command -v sqlite3 >/dev/null || skip "no sqlite3"
  # A corrupted install.db (a real file, so -f sees it, but not a database
  # sqlite3 can open): every read of it fails the same way -- standing in
  # for a killed-writer file without depending on the exact WAL-recovery
  # race (not forced on demand in CI; see the PR body). What this pins is
  # caller behavior on ANY read failure, which is the same regardless of
  # the mechanism.
  printf 'not a database' > "$TEST_SKILL_DIR/run/install.db"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/agmsg-calls"\n' "$TEST_SKILL_DIR" > "$SCRIPTS/agmsg"
  entry testteam alice
  [ "${lines[0]}" = "agmsg is working: nothing waiting." ]
  like "${lines[1]}" "I could not tell whether agmsgd is turned on:*"
  # Never silently taken as off: no daemon start was skipped on a guess, and
  # none was wrongly attempted either -- the read failed, full stop, and
  # that is what gets said.
  [ ! -s "$TEST_SKILL_DIR/agmsg-calls" ]
}

@test "a call without a team and an agent is refused" {
  entry
  [ "$status" -eq 2 ]
}

@test "the skill's default action runs the entry, not the inbox, and keeps 'could not check' as it is" {
  local f="$BATS_TEST_DIRNAME/../SKILL.md"
  grep -q 'scripts/entry.sh \$TEAM \$AGENT' "$f"
  grep -q 'Never turn "I could not check" into "nothing waiting"' "$f"
  if grep -q 'run inbox check for each TEAM' "$f"; then return 1; fi
}

@test "the entry's files are ASCII and carry no internal names" {
  local names="ag""dev-|k""oit|ad""visor-|c""dev-|t""l-cloud"
  local f
  for f in scripts/entry.sh scripts/lib/entry-lookup.sh; do
    if LC_ALL=C grep -n '[^ -~	]' "$BATS_TEST_DIRNAME/../$f"; then return 1; fi
    if grep -nE "$names" "$BATS_TEST_DIRNAME/../$f"; then return 1; fi
  done
}

@test "mail read while the upload of the read mark does not finish says so once, in the sentence" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  fetch_mode
  # the look answers; the read-state upload times out
  STUB_OUT="queued here: 0." STUB_FLUSH_RC=14 STUB_FLUSH_ERR="timed out" entry testteam alice
  like "${lines[0]}" "1 message waiting. Read here, not confirmed to the sender yet; it is sent at the next check."
  like "$output" "*hello there*"
  [ "$(printf '%s\n' "$output" | grep -c 'not confirmed')" -eq 1 ]
  [ "$(calls)" -eq 1 ]
  [ "$(flushes)" -eq 1 ]
}

@test "mail read after a lookup that failed does not repeat the failing round" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  fetch_mode
  STUB_RC=7 STUB_ERR="agmsg: could not connect" entry testteam alice
  like "${lines[0]}" "I could not check: could not connect. This machine had 1 message waiting."
  [ "$(calls)" -eq 1 ]
  # The look already failed: the read mark does not try the server again either.
  [ "$(flushes)" -eq 0 ]
}

@test "a local mark failure is said, not 'the sender sees them as read'" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  fetch_mode
  printf '\nstorage_mark_read_batch() { return 1; }\n' >> "$SCRIPTS/lib/storage.sh"
  printf '\nagmsg_storage_load() { storage_mark_read_batch() { return 1; }; }\n' >> "$SCRIPTS/lib/storage.sh"
  STUB_OUT="queued here: 0." entry testteam alice
  unlike "$output" "*The sender sees them as read*"
}

@test "an inbox that fails is said as could not check, never as healthy" {
  fetch_mode
  printf '#!/usr/bin/env bash\necho "store is locked" >&2\nexit 1\n' > "$SCRIPTS/inbox.sh"
  STUB_OUT="queued here: 0." entry testteam alice
  like "${lines[0]}" "I could not check: reading this machine's mail failed (store is locked)."
  unlike "$output" "*working*"
}

@test "macOS bash 3.2 runs the entry with a heartbeat present" {
  [ -x /bin/bash ] || skip "no /bin/bash"
  : > "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json"
  run /bin/bash "$SCRIPTS/entry.sh" testteam alice
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "agmsg is working: nothing waiting." ]
}

@test "a team that does not exist is could not check, never working" {
  entry nosuchteam alice
  like "${lines[0]}" "I could not check: reading this machine's mail failed (agmsg: team not found: nosuchteam)."
  unlike "$output" "*working*"
}

@test "the server not accepting this machine's credential reads as not signed in" {
  fetch_mode
  STUB_RC=1 STUB_ERR="agmsg: the server did not accept this machine's credential" entry testteam alice
  like "${lines[0]}" "This machine is not signed in yet.*"
}

@test "the status file is made exclusively and removed; a symlink named as status is never written through" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  victim="$TEST_SKILL_DIR/victim"; echo keep > "$victim"
  link="$TEST_SKILL_DIR/status-link"; ln -s "$victim" "$link"
  AGMSG_INBOX_STATUS_FILE="$link" run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$(cat "$victim")" = keep ]
  mkdir "$TEST_SKILL_DIR/tmp"
  TMPDIR="$TEST_SKILL_DIR/tmp" run bash "$SCRIPTS/entry.sh" testteam alice
  [ -z "$(ls -A "$TEST_SKILL_DIR/tmp")" ]
}

@test "no temporary file can be made: the read mark is said as unknown, not guessed" {
  bash "$SCRIPTS/send.sh" testteam bob alice "hello there" >/dev/null
  # a mktemp that refuses only the entry's own status file
  mkdir "$TEST_SKILL_DIR/shim"
  real="$(command -v mktemp)"
  printf '#!/bin/sh\ncase "$*" in *agmsg-entry.*) exit 1 ;; esac\nexec "%s" "$@"\n' "$real" > "$TEST_SKILL_DIR/shim/mktemp"
  chmod +x "$TEST_SKILL_DIR/shim/mktemp"
  PATH="$TEST_SKILL_DIR/shim:$PATH" run bash "$SCRIPTS/entry.sh" testteam alice
  like "${lines[0]}" "1 message waiting.*"
  like "${lines[0]}" "*I could not tell whether the read mark was sent."
}

@test "a state that needs an approval prints the sentence, then the link from one link-only run" {
  fetch_mode
  STUB_RC=1 STUB_ERR="agmsg: this machine was removed from the account; it will not sync again until it is approved again." \
    STUB_LINK_OUT="  http://approve.example/device" entry testteam alice
  like "${lines[0]}" "This machine was removed*"
  like "${lines[1]}" "  http://approve.example/device"
  [ "$(grep -c '^reapprove --link-only' "$CALLS")" -eq 1 ]
}

@test "no link run for not-allowed, too-old, unreachable or healthy" {
  fetch_mode
  STUB_RC=1 STUB_ERR="agmsg: this machine is not approved for this team; run: remote.sh grant-add <team>" entry testteam alice
  STUB_RC=1 STUB_ERR="agmsg: the server says this client is too old" entry testteam alice
  STUB_RC=7 STUB_ERR="agmsg: could not connect" entry testteam alice
  STUB_OUT="queued here: 0." entry testteam alice
  [ "$(grep -c '^reapprove' "$CALLS")" -eq 0 ]
}

@test "a link-only run that fails says so in one line and the command stays named" {
  fetch_mode
  STUB_RC=1 STUB_ERR="agmsg: this machine's approval expired from disuse" STUB_LINK_RC=1 \
    STUB_LINK_ERR="agmsg: the server did not open an approval (HTTP 503); nothing was changed" entry testteam alice
  like "${lines[0]}" "*reapprove 'testteam'*"
  like "$output" "*I could not open an approval: the server did not open an approval (HTTP 503); nothing was changed*"
}

@test "every team that needs an approval gets its own link; nothing is remembered between runs" {
  fetch_mode
  printf 'fetch\nfrom-now\n' > "$TEST_SKILL_DIR/run/remote-sync.otherteam.mode"
  bash "$SCRIPTS/join.sh" otherteam alice claude-code /tmp/project-a >/dev/null
  export STUB_RC=1 STUB_ERR="agmsg: this machine was signed in again elsewhere or reinstalled" STUB_LINK_OUT="  http://approve.example/device"
  entry testteam alice
  entry otherteam alice
  like "${lines[0]}" "*Open the approval link below*"
  like "${lines[1]}" "  http://approve.example/device"
  entry testteam alice
  [ "$(grep -c '^reapprove --link-only' "$CALLS")" -eq 3 ]
  [ ! -e "$TEST_SKILL_DIR/run/entry-approval-link" ]
}

_setup_entry_notice_probe() {
  TEST_NOTICE_ARGS="$BATS_TEST_TMPDIR/entry-notice.args"
  TEST_NOTICE_NODE="$BATS_TEST_TMPDIR/entry-notice-node"
  cat > "$TEST_NOTICE_NODE" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" >> "$TEST_NOTICE_ARGS"
SH
  chmod +x "$TEST_NOTICE_NODE"
  mkdir -p "$TEST_SKILL_DIR/run"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "CREATE TABLE IF NOT EXISTS meta (node_path TEXT); DELETE FROM meta; INSERT INTO meta VALUES ('$TEST_NOTICE_NODE');"
  export TEST_NOTICE_ARGS
}

@test "entry forwards --notice-nonce to inbox for unread and empty inboxes, and skips ack on mark-read failure" {
  _setup_entry_notice_probe
  bash "$SCRIPTS/send.sh" testteam bob alice "notice mail" >/dev/null
  entry testteam alice --notice-nonce entry-unread-1
  [ "$status" -eq 0 ]
  like "$output" "*notice mail*"
  [ "$(grep -cxF -- '--notice-ack' "$TEST_NOTICE_ARGS")" -eq 1 ]
  [ "$(tail -1 "$TEST_NOTICE_ARGS")" = "entry-unread-1" ]

  rm -f "$TEST_NOTICE_ARGS"
  entry testteam alice --notice-nonce entry-empty-1
  [ "$status" -eq 0 ]
  [ "$(grep -cxF -- '--notice-ack' "$TEST_NOTICE_ARGS")" -eq 1 ]
  [ "$(tail -1 "$TEST_NOTICE_ARGS")" = "entry-empty-1" ]

  rm -f "$TEST_NOTICE_ARGS"
  bash "$SCRIPTS/send.sh" testteam bob alice "fail mail" >/dev/null
  printf '\n%s\n' 'storage_mark_read_batch() { return 1; }' >> "$SCRIPTS/drivers/storage/sqlite.sh"
  entry testteam alice --notice-nonce entry-fail-1
  [ "$status" -eq 0 ]
  like "$output" "*I could not record them as read here*"
  [ ! -e "$TEST_NOTICE_ARGS" ]
}

@test "entry rejects missing/invalid --notice-nonce and unknown options with exit 2 without reading the inbox" {
  _setup_entry_notice_probe
  bash "$SCRIPTS/send.sh" testteam bob alice "do not read" >/dev/null

  run bash "$SCRIPTS/entry.sh" testteam alice --notice-nonce
  [ "$status" -eq 2 ]; unlike "$output" "*do not read*"; [ ! -e "$TEST_NOTICE_ARGS" ]

  run bash "$SCRIPTS/entry.sh" testteam alice --notice-nonce 'bad;nonce'
  [ "$status" -eq 2 ]; unlike "$output" "*do not read*"; [ ! -e "$TEST_NOTICE_ARGS" ]

  run bash "$SCRIPTS/entry.sh" testteam alice --notice-nonce 'two words'
  [ "$status" -eq 2 ]; unlike "$output" "*do not read*"; [ ! -e "$TEST_NOTICE_ARGS" ]

  run bash "$SCRIPTS/entry.sh" testteam alice --unknown-flag
  [ "$status" -eq 2 ]; unlike "$output" "*do not read*"; [ ! -e "$TEST_NOTICE_ARGS" ]

  # Message stays unread.
  run bash "$SCRIPTS/inbox.sh" testteam alice
  [ "$status" -eq 0 ]
  like "$output" "*do not read*"
}

@test "claude-code and codex notice-ack templates and SKILL.md point at entry.sh --notice-nonce" {
  grep -qF "scripts/entry.sh \$TEAM \$AGENT --notice-nonce '<nonce>'" "$BATS_TEST_DIRNAME/../scripts/drivers/types/claude-code/template.md"
  grep -qF "scripts/entry.sh \$TEAM \$AGENT --notice-nonce '<nonce>'" "$BATS_TEST_DIRNAME/../scripts/drivers/types/codex/template.md"
  grep -qF "scripts/entry.sh \$TEAM \$AGENT --notice-nonce '<nonce>'" "$BATS_TEST_DIRNAME/../SKILL.md"
}

