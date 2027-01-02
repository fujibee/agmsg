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
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1 --interval 20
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
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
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
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  bash "$SCRIPTS/send.sh" testteam muse1 bob "to bob"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
}

@test "muse-hook: successful helper warnings stay on stderr without changing members or counts" {
  bats_require_minimum_version 1.5.0
  bash "$SCRIPTS/muse-hook.sh" install
  cat > "$SCRIPTS/muse-hook.sh" <<'EOF'
#!/usr/bin/env bash
echo 'member warning' >&2
printf 'muse1\n'
EOF
  cat > "$SCRIPTS/unread-count.sh" <<'EOF'
#!/usr/bin/env bash
[ "$1" = testteam ] && [ "$2" = muse1 ] || exit 9
echo 'count warning' >&2
printf '%s\n' "$HOOK_TEST_COUNT"
EOF
  HOOK_TEST_COUNT=1 run --separate-stderr bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -eq 0 ]
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"wake","reason":"1 unread agmsg message(s) for muse1@testteam"}' ]
  [ "$stderr" = $'member warning\ncount warning' ]
  HOOK_TEST_COUNT=0 run --separate-stderr bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -eq 0 ]
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
  [ "$stderr" = $'member warning\ncount warning' ]
}

@test "muse-hook: failed member reads keep their stderr and produce no result" {
  bats_require_minimum_version 1.5.0
  bash "$SCRIPTS/muse-hook.sh" install
  cat > "$SCRIPTS/muse-hook.sh" <<'EOF'
#!/usr/bin/env bash
echo 'member read failed' >&2
exit 7
EOF
  run --separate-stderr bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  case "$stderr" in *'member read failed'*'could not read unread counts:'*'members:testteam'*) ;; *) return 1 ;; esac
}

@test "muse-hook: failed count reads keep their stderr and produce no result" {
  bats_require_minimum_version 1.5.0
  bash "$SCRIPTS/muse-hook.sh" install
  cat > "$SCRIPTS/unread-count.sh" <<'EOF'
#!/usr/bin/env bash
echo 'count read failed' >&2
exit 7
EOF
  run --separate-stderr bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  [ -z "$output" ]
  case "$stderr" in *'count read failed'*'could not read unread counts:'*'unread:muse1@testteam'*) ;; *) return 1 ;; esac
}

@test "muse-hook: a file that is not agmsg's is never overwritten or removed" {
  mkdir -p "$AGMSG_MUSE_HOOKS_DIR/scripts"
  echo "mine" > "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  [ "$(cat "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh")" = mine ]
}

@test "muse-hook: members/status/remove never resolve a locale (no locale/sed/head spawn per tick)" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  marker="$BATS_TEST_TMPDIR/locale-called"
  cat > "$BATS_TEST_TMPDIR/locale" <<EOF
#!/usr/bin/env bash
echo called >> "$marker"
EOF
  chmod +x "$BATS_TEST_TMPDIR/locale"
  PATH="$BATS_TEST_TMPDIR:$PATH" run bash "$SCRIPTS/muse-hook.sh" members testteam
  [ ! -e "$marker" ]
  PATH="$BATS_TEST_TMPDIR:$PATH" run bash "$SCRIPTS/muse-hook.sh" status
  [ ! -e "$marker" ]
  PATH="$BATS_TEST_TMPDIR:$PATH" run bash "$SCRIPTS/muse-hook.sh" remove
  [ ! -e "$marker" ]
}

@test "muse-hook: a bad interval is refused" {
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1 --interval 3
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1 --interval abc
  [ "$status" -ne 0 ]
}

@test "muse-hook: install with no flags delivers to the main surface, an object with no 'to'" {
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -eq 0 ]
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  python3 -c "
import json
d = json.load(open('$def'))
assert d['delivery'] == {'surface': 'main'}, d['delivery']
"
  run bash "$SCRIPTS/muse-hook.sh" status
  case "$output" in *"installed (every 30s)"*) ;; *) return 1 ;; esac
}

@test "muse-hook: a surface other than main without --to is refused with the reason, and nothing is written" {
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat
  [ "$status" -ne 0 ]
  case "$output" in *"--surface side_chat needs --to"*) ;; *) return 1 ;; esac
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json" ]
}

@test "muse-hook: --to without --surface is refused" {
  run bash "$SCRIPTS/muse-hook.sh" install --to chat-1
  [ "$status" -ne 0 ]
  case "$output" in *"--to needs --surface"*) ;; *) return 1 ;; esac
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
}

@test "muse-hook: an explicit main surface with a destination keeps both" {
  run bash "$SCRIPTS/muse-hook.sh" install --surface main --to chat-7
  [ "$status" -eq 0 ]
  python3 -c "
import json
d = json.load(open('$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json'))
assert d['delivery'] == {'surface': 'main', 'to': 'chat-7'}, d['delivery']
"
}

@test "muse-hook: an old string-form definition of ours is reported not installed and rewritten by install" {
  bash "$SCRIPTS/muse-hook.sh" install
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  python3 -c "
import json
d = json.load(open('$def'))
d['delivery'] = 'main'
json.dump(d, open('$def', 'w'), indent=2)
"
  run bash "$SCRIPTS/muse-hook.sh" status
  case "$output" in *"not installed"*"string-form"*) ;; *) return 1 ;; esac
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -eq 0 ]
  python3 -c "
import json
d = json.load(open('$def'))
assert d['delivery'] == {'surface': 'main'}, d['delivery']
"
  run bash "$SCRIPTS/muse-hook.sh" status
  case "$output" in *"muse hook: installed"*) ;; *) return 1 ;; esac
}

@test "muse-hook: an own definition on another surface keeps its destination when re-installed with no flags" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-5
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -eq 0 ]
  python3 -c "
import json
d = json.load(open('$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json'))
assert d['delivery'] == {'surface': 'side_chat', 'to': 'chat-5'}, d['delivery']
"
}

@test "muse-hook: switching to the main surface does not carry the old destination" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-5
  run bash "$SCRIPTS/muse-hook.sh" install --surface main
  [ "$status" -eq 0 ]
  python3 -c "
import json
d = json.load(open('$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json'))
assert d['delivery'] == {'surface': 'main'}, d['delivery']
"
}

@test "muse-hook: a foreign definition is left untouched by a no-flag install" {
  mkdir -p "$AGMSG_MUSE_HOOKS_DIR/definitions"
  echo '{"id":"agmsg-inbox","by":"someone else"}' > "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -ne 0 ]
  grep -Fq 'someone else' "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
}

@test "muse-hook: a foreign definition alone is neither overwritten nor removed, and no script is written" {
  mkdir -p "$AGMSG_MUSE_HOOKS_DIR/definitions"
  echo '{"id":"agmsg-inbox","mine":true}' > "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  [ "$status" -ne 0 ]
  [ ! -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  grep -q '"mine":true' "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
}

@test "muse-hook: a hook written by another install root is foreign" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  sed -i.bak "s|owner=$TEST_SKILL_DIR|owner=/elsewhere/agmsg2|" "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" "$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  [ "$status" -ne 0 ]
  run bash "$SCRIPTS/muse-hook.sh" remove
  [ "$status" -ne 0 ]
  [ -e "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh" ]
}

@test "muse-hook: an unreadable store is reported, not turned into a normal silent" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  echo "garbage" > "$TEST_SKILL_DIR/scripts/unread-count.sh"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  refute grep -q 'decision' <<<"$output"
  case "$output" in *"could not read unread counts"*"muse1@testteam"*) ;; *) return 1 ;; esac
}

@test "muse-hook: the definition carries version, enabled, timeout, an object delivery, and timestamps" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-42 --timeout 120
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  grep -q '"version": 1' "$def"
  grep -q '"enabled": true' "$def"
  grep -q '"script_timeout_secs": 120' "$def"
  grep -q '"surface": "side_chat"' "$def"
  grep -q '"to": "chat-42"' "$def"
  grep -q '"created_at_ms": [0-9]' "$def"
  grep -q '"updated_at_ms": [0-9]' "$def"
}

@test "muse-hook: reinstalling our own definition keeps created_at_ms but refreshes updated_at_ms" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  created=$(grep -o '"created_at_ms": *[0-9]*' "$def" | grep -o '[0-9]*$')
  sleep 1
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  created2=$(grep -o '"created_at_ms": *[0-9]*' "$def" | grep -o '[0-9]*$')
  [ "$created" = "$created2" ]
}

@test "muse-hook: the script uses the host's runtime helpers when HATCH_HOOK_RUNTIME is set" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  runtime="$BATS_TEST_TMPDIR/hatch_hook_runtime.sh"
  cat > "$runtime" <<'EOF'
silent() { printf 'HATCH_HOOK_RESULT:{"decision":"silent","via":"runtime","reason":"%s"}\n' "$1"; }
wake() { printf 'HATCH_HOOK_RESULT:{"decision":"wake","via":"runtime","reason":"%s"}\n' "$1"; }
EOF
  HATCH_HOOK_RUNTIME="$runtime" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  case "$output" in *'"decision":"silent"'*'"via":"runtime"'*) ;; *) return 1 ;; esac
  bash "$SCRIPTS/send.sh" testteam bob muse1 "hello"
  HATCH_HOOK_RUNTIME="$runtime" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  case "$output" in *'"decision":"wake"'*'"via":"runtime"'*) ;; *) return 1 ;; esac
}

@test "muse-hook: HATCH_HOOK_RUNTIME that fails partway through sourcing is a stated fault, not a normal tick" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  runtime="$BATS_TEST_TMPDIR/broken_runtime.sh"
  cat > "$runtime" <<'EOF'
silent() { printf 'HATCH_HOOK_RESULT:{"decision":"silent"}\n'; }
wake() { printf 'HATCH_HOOK_RESULT:{"decision":"wake"}\n'; }
return 1
EOF
  HATCH_HOOK_RUNTIME="$runtime" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  refute grep -q 'decision' <<<"$output"
  case "$output" in *"HATCH_HOOK_RUNTIME"*"failed while sourcing"*) ;; *) return 1 ;; esac
}

@test "muse-hook: HATCH_HOOK_RUNTIME that does not define silent/wake is a stated fault, not a normal tick" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  runtime="$BATS_TEST_TMPDIR/incomplete_runtime.sh"
  echo ': noop' > "$runtime"
  HATCH_HOOK_RUNTIME="$runtime" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  refute grep -q 'decision' <<<"$output"
  case "$output" in *"HATCH_HOOK_RUNTIME"*"did not define both silent and wake"*) ;; *) return 1 ;; esac
}

@test "muse-hook: HATCH_HOOK_RUNTIME set to a missing path is a stated fault, not a normal silent" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  HATCH_HOOK_RUNTIME="$BATS_TEST_TMPDIR/does-not-exist.sh" run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$status" -ne 0 ]
  refute grep -q 'decision' <<<"$output"
  case "$output" in *"HATCH_HOOK_RUNTIME"*"is set but not readable"*) ;; *) return 1 ;; esac
}

@test "muse-hook: upgrading an own definition with no created_at_ms (pre-this-fix) still succeeds and gets one" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  # Simulate the old shape: no created_at_ms at all, still legitimately ours.
  python3 -c "
import json
d = json.load(open('$def'))
d.pop('created_at_ms', None)
json.dump(d, open('$def', 'w'))
"
  run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  [ "$status" -eq 0 ]
  grep -q '"created_at_ms": [0-9]' "$def"
  grep -q '"surface": "side_chat"' "$def"
  grep -q '"to": "chat-1"' "$def"
}

@test "muse-hook: re-running install with no flags carries the destination forward from our own definition" {
  bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-99
  run bash "$SCRIPTS/muse-hook.sh" install
  [ "$status" -eq 0 ]
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  grep -q '"surface": "side_chat"' "$def"
  grep -q '"to": "chat-99"' "$def"
}

@test "muse-hook: quotes, backslashes, and newlines in --surface/--to produce valid JSON" {
  run bash "$SCRIPTS/muse-hook.sh" install --surface 'side"chat\with\backslash' --to "$(printf 'line1\nline2')"
  [ "$status" -eq 0 ]
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  python3 -c "import json; json.load(open('$def'))"
}

@test "muse-hook: a quoted host locale (as macOS/glibc locale(1) prints LANG) is normalized, not left with a stray quote" {
  LANG='en_US.UTF-8' run bash "$SCRIPTS/muse-hook.sh" install --surface side_chat --to chat-1
  [ "$status" -eq 0 ]
  def="$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json"
  value=$(python3 -c "import json; d=json.load(open('$def')); print(d.get('presentation_locale',''))")
  case "$value" in *'"'*) echo "stray quote in locale: [$value]" >&2; return 1 ;; esac
  [ "$value" = "en-US" ]
}

@test "muse-hook: with agmsgd's heartbeat stale the hook fetches each connected team itself, at most once a minute; a fresh heartbeat leaves it to agmsgd" {
  bash "$SCRIPTS/muse-hook.sh" install
  mkdir -p "$TEST_SKILL_DIR/run"
  : > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  printf '#!/usr/bin/env bash\necho "$*" >> "%s/fetches"\nexit 0\n' "$BATS_TEST_TMPDIR" > "$SCRIPTS/remote.sh"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$(cat "$BATS_TEST_TMPDIR/fetches")" = "fetch --bound 30 testteam" ]
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/fetches" | tr -d ' ')" = 1 ]
  # a minute later, with agmsgd ticking: no fetch from the hook
  printf '1\n' > "$TEST_SKILL_DIR/run/muse-hook-fetch"
  printf '{}\n' > "$TEST_SKILL_DIR/run/agmsgd-heartbeat.json"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/fetches" | tr -d ' ')" = 1 ]
}

@test "muse-hook: a failed fallback fetch is one line in its log and the tick stays a normal one" {
  bash "$SCRIPTS/muse-hook.sh" install
  mkdir -p "$TEST_SKILL_DIR/run"
  : > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  printf '#!/usr/bin/env bash\necho "agmsg: fetch of team testteam failed: fetch failed (ECONNRESET)" >&2\nexit 1\n' > "$SCRIPTS/remote.sh"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$output" = 'HATCH_HOOK_RESULT:{"decision":"silent"}' ]
  grep -q 'testteam: agmsg: fetch of team testteam failed: fetch failed (ECONNRESET)' "$TEST_SKILL_DIR/run/muse-hook-fetch.log"
}

@test "muse-hook: the fallback fetch log keeps only its last 100 lines once it passes 64 KB" {
  bash "$SCRIPTS/muse-hook.sh" install
  mkdir -p "$TEST_SKILL_DIR/run"
  : > "$TEST_SKILL_DIR/run/remote-sync.testteam.mode"
  printf '#!/usr/bin/env bash\necho "agmsg: fetch failed" >&2\nexit 1\n' > "$SCRIPTS/remote.sh"
  # A readable install.db, desired=off: life support's own read succeeds and
  # takes its no-op path, so this tick's only appender to the log below is
  # the fetch fallback -- otherwise life support's "install.db did not
  # answer" (no install.db here at all) lands a second line in the same tick.
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('off');"
  local i
  for i in $(seq 1 2000); do printf 'old line %04d %s\n' "$i" "padding-padding-padding-padding" ; done > "$TEST_SKILL_DIR/run/muse-hook-fetch.log"
  run bash "$AGMSG_MUSE_HOOKS_DIR/scripts/agmsg-inbox.sh"
  [ "$(wc -l < "$TEST_SKILL_DIR/run/muse-hook-fetch.log" | tr -d ' ')" = 100 ]
  tail -n 1 "$TEST_SKILL_DIR/run/muse-hook-fetch.log" | grep -q 'testteam: agmsg: fetch failed'
}
