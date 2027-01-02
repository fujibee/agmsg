#!/usr/bin/env bats
# uninstall.sh takes out every project hook and rule file delivery.sh wrote,
# for every agent type and every delivery mode, and nothing a person wrote
# there themselves. Each project's files are compared before `delivery.sh set`
# and after the uninstall.
#
# Every command runs with env -i and HOME, CODEX_HOME and TMPDIR inside the
# test's own temp directory, so no ambient profile or store is reached.

load test_helper

# The fixture lives under bats' own per-test directory and is not deleted here.
setup() {
  export FAKE_HOME="$BATS_TEST_TMPDIR/home"
  export REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export SK="$FAKE_HOME/.agents/skills/agmsg"
  mkdir -p "$FAKE_HOME/.codex" "$FAKE_HOME/tmp"
  agmsg_guard_real_state_begin
}

teardown() {
  agmsg_guard_real_state_end
}

# Passes when the last `run` output contains $1 (fixed string).
_out_has() { printf '%s\n' "$output" | grep -qF -- "$1"; }

# Runs a command with only the fixture's own environment.
_iso() {
  env -i HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" TMPDIR="$FAKE_HOME/tmp" \
    PATH="$PATH" LANG=C "$@"
}

# One line per file under a project: checksum and path, so two snapshots are
# equal only when the same files hold the same bytes.
_snap() {
  (cd "$1" && find . -maxdepth 4 -type f -print | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s %s\n' "$(cksum <"$f")" "$f"
  done)
}

# The same JSON with keys in one order and no whitespace, so a file sqlite
# rewrote compares equal to the one the person wrote when the content is equal.
_json_norm() {
  sqlite3 :memory: "SELECT json(readfile('$1'));"
}

_install() {
  _iso bash "$REPO_ROOT/install.sh" >/dev/null
  [ -x "$SK/uninstall.sh" ]
}

@test "uninstall: every hook and rule file delivery.sh wrote is gone, for every type and mode; nothing else changes" {
  _install
  local type mode modes project n=0
  local -a projects=()
  for type in claude-code codex gemini antigravity cursor opencode copilot grok-build; do
    modes=$(sed -n 's/^delivery_modes=//p' "$REPO_ROOT/scripts/drivers/types/$type/type.conf")
    for mode in $modes; do
      [ "$mode" = off ] && continue
      # agmsgd mode starts the daemon; for Claude Code and Codex it writes the
      # monitor hooks (delivery-cli.sh), which the monitor case covers.
      [ "$mode" = agmsgd ] && continue
      n=$((n + 1))
      project="$FAKE_HOME/p$n-$type-$mode"
      mkdir -p "$project"
      _iso bash "$SK/scripts/join.sh" "team$n" "a$n" "$type" "$project" >/dev/null
      _snap "$project" > "$project.before"
      _iso bash "$SK/scripts/delivery.sh" set "$mode" "$type" "$project" >/dev/null 2>&1 || true
      projects+=("$project")
    done
  done
  # Each type wrote something that names this install, or the test proves nothing.
  local wrote=0
  for project in "${projects[@]}"; do
    if grep -rqF "$SK/" "$project" 2>/dev/null || grep -rq 'agmsg:antigravity:monitor' "$project" 2>/dev/null; then
      wrote=$((wrote + 1))
    else
      echo "nothing written in $project" >&2
    fi
  done
  [ "$wrote" -eq "${#projects[@]}" ]

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]

  for project in "${projects[@]}"; do
    _snap "$project" > "$project.after"
    if ! diff -u "$project.before" "$project.after" >&2; then
      echo "left behind in $project" >&2
      return 1
    fi
  done
}

@test "uninstall: a person's own hooks and settings in the same files stay, under every event" {
  _install
  local claude_p="$FAKE_HOME/claude-proj" codex_p="$FAKE_HOME/codex-proj"
  mkdir -p "$claude_p/.claude" "$codex_p/.codex"
  cat > "$claude_p/.claude/settings.local.json" <<'JSON'
{"permissions":{"allow":["Bash(ls:*)"]},"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"/usr/local/bin/my-start"}]}],"Stop":[{"matcher":"","hooks":[{"type":"command","command":"/usr/local/bin/my-agmsg-notes"}]}],"UserPromptSubmit":[{"matcher":"","hooks":[{"type":"command","command":"/usr/local/bin/my-prompt"}]}]}}
JSON
  cat > "$codex_p/.codex/hooks.json" <<'JSON'
{"hooks":{"SessionEnd":[{"hooks":[{"type":"command","command":"/usr/local/bin/my-end"}]}]}}
JSON
  cp "$claude_p/.claude/settings.local.json" "$FAKE_HOME/claude-proj.json"
  cp "$codex_p/.codex/hooks.json" "$FAKE_HOME/codex-proj.json"
  _iso bash "$SK/scripts/join.sh" t1 alice claude-code "$claude_p" >/dev/null
  _iso bash "$SK/scripts/join.sh" t1 bob codex "$codex_p" >/dev/null
  _iso bash "$SK/scripts/delivery.sh" set both claude-code "$claude_p" >/dev/null 2>&1
  _iso bash "$SK/scripts/delivery.sh" set monitor codex "$codex_p" >/dev/null 2>&1 || true
  grep -qF "$SK/" "$claude_p/.claude/settings.local.json"
  grep -qF "$SK/" "$codex_p/.codex/hooks.json"

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  [ "$(_json_norm "$claude_p/.claude/settings.local.json")" = "$(_json_norm "$FAKE_HOME/claude-proj.json")" ]
  [ "$(_json_norm "$codex_p/.codex/hooks.json")" = "$(_json_norm "$FAKE_HOME/codex-proj.json")" ]
  # The message names each file it changed, and only those.
  _out_has "removed agmsg hooks from $claude_p/.claude/settings.local.json"
  _out_has "removed agmsg hooks from $codex_p/.codex/hooks.json"
  refute _out_has "$claude_p/.claude/settings.json"
}

@test "uninstall: a second install's hooks in the same project stay" {
  _install
  _iso bash "$REPO_ROOT/install.sh" --cmd agmsg-second >/dev/null
  local sk2="$FAKE_HOME/.agents/skills/agmsg-second" p="$FAKE_HOME/shared"
  mkdir -p "$p"
  _iso bash "$SK/scripts/join.sh" t1 alice claude-code "$p" >/dev/null
  _iso bash "$sk2/scripts/join.sh" t2 bob claude-code "$p" >/dev/null
  _iso bash "$SK/scripts/delivery.sh" set monitor claude-code "$p" >/dev/null 2>&1
  _iso bash "$sk2/scripts/delivery.sh" set monitor claude-code "$p" >/dev/null 2>&1
  local before2
  before2=$(sqlite3 :memory: "SELECT count(*) FROM json_tree(readfile('$p/.claude/settings.local.json'))
    WHERE key = 'command' AND instr(value, '$sk2/') > 0;")
  [ "$before2" -ge 2 ]

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  refute grep -qF "$SK/" "$p/.claude/settings.local.json"
  [ "$(sqlite3 :memory: "SELECT count(*) FROM json_tree(readfile('$p/.claude/settings.local.json'))
    WHERE key = 'command' AND instr(value, '$sk2/') > 0;")" = "$before2" ]
}

@test "uninstall: a hooks file that is not JSON is left as it is, and the output says so" {
  _install
  local p="$FAKE_HOME/broken"
  mkdir -p "$p"
  _iso bash "$SK/scripts/join.sh" t1 alice claude-code "$p" >/dev/null
  _iso bash "$SK/scripts/delivery.sh" set monitor claude-code "$p" >/dev/null 2>&1
  # Break it after agmsg wrote it: a trailing comma.
  printf '%s,\n' "$(cat "$p/.claude/settings.local.json")" > "$p/.claude/settings.local.json"
  cp "$p/.claude/settings.local.json" "$FAKE_HOME/broken.json"

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  cmp "$p/.claude/settings.local.json" "$FAKE_HOME/broken.json"
  _out_has "could not read $p/.claude/settings.local.json as JSON"
  refute _out_has "removed agmsg hooks from $p/"
}

@test "uninstall: in an entry shared with a person's own command, only agmsg's command goes" {
  _install
  local p="$FAKE_HOME/mixed"
  mkdir -p "$p"
  _iso bash "$SK/scripts/join.sh" t1 alice claude-code "$p" >/dev/null
  _iso bash "$SK/scripts/delivery.sh" set monitor claude-code "$p" >/dev/null 2>&1
  local f="$p/.claude/settings.local.json"
  # Put the person's own command into agmsg's SessionStart entry, next to ours.
  sqlite3 :memory: "SELECT writefile('$f', json_set(readfile('$f'), '\$.hooks.SessionStart[0].hooks[#]',
    json('{\"type\":\"command\",\"command\":\"/usr/local/bin/my-start\"}')));" >/dev/null
  grep -qF "my-start" "$f"
  grep -qF "$SK/" "$f"

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  refute grep -qF "$SK/" "$f"
  [ "$(sqlite3 :memory: "SELECT json(readfile('$f'));")" = \
    '{"hooks":{"SessionStart":[{"matcher":"","hooks":[{"type":"command","command":"/usr/local/bin/my-start"}]}]}}' ]
}

@test "uninstall: Antigravity's monitor file stays while another install uses Antigravity in the project" {
  _install
  _iso bash "$REPO_ROOT/install.sh" --cmd agmsg-second >/dev/null
  local sk2="$FAKE_HOME/.agents/skills/agmsg-second" p="$FAKE_HOME/ag"
  mkdir -p "$p/.agent/rules"
  _iso bash "$SK/scripts/join.sh" t1 alice antigravity "$p" >/dev/null
  _iso bash "$sk2/scripts/join.sh" t2 bob antigravity "$p" >/dev/null
  printf '%s\n' '<!-- agmsg:antigravity:monitor -->' '# agmsg Integration Rule' > "$p/.agent/rules/agmsg.md"

  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  [ -f "$p/.agent/rules/agmsg.md" ]
  _out_has "kept $p/.agent/rules/agmsg.md: the install at $sk2 also uses Antigravity"

  run _iso bash "$sk2/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  [ ! -e "$p/.agent/rules/agmsg.md" ]
}

_state() {
  run node -e '
    const m = require(process.argv[1]);
    process.stdout.write(m.installState({}, process.argv[2]));
  ' "$REPO_ROOT/bin/agmsg.js" "$FAKE_HOME/.agents/skills"
  [ "$status" -eq 0 ]
}

@test "uninstall then a bare npx agmsg: what uninstall leaves is not an install, so it installs again" {
  _install
  run _iso bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  [ -f "$SK/.install-op/lock.db" ]
  _state
  [ "$output" = none ]
  # Anything else counts as an install: a file at the top, ...
  touch "$SK/SKILL.md"
  _state
  [ "$output" = present ]
  mv "$SK/SKILL.md" "$FAKE_HOME/SKILL.md.aside"
  # ... another file inside .install-op, ...
  touch "$SK/.install-op/note.txt"
  _state
  [ "$output" = present ]
  mv "$SK/.install-op/note.txt" "$FAKE_HOME/note.aside"
  # ... a file whose name only starts like the lock's, ...
  touch "$SK/.install-op/lock.db-backup"
  _state
  [ "$output" = present ]
  mv "$SK/.install-op/lock.db-backup" "$FAKE_HOME/backup.aside"
  # ... while the database's own companion files do not count.
  touch "$SK/.install-op/lock.db-wal" "$SK/.install-op/lock.db-shm"
  _state
  [ "$output" = none ]
  # ... or a link in place of the lock database.
  mv "$SK/.install-op/lock.db" "$FAKE_HOME/lock.db"
  ln -s "$FAKE_HOME/lock.db" "$SK/.install-op/lock.db"
  _state
  [ "$output" = present ]
}
