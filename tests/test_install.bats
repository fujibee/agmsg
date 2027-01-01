#!/usr/bin/env bats

# Install smoke tests. These run the real install.sh against a throwaway HOME so
# the packaged artifact (not a hand-built tree like test_helper builds) is what
# gets validated. Catches packaging drift — e.g. a new scripts/lib/ helper that
# the installer forgets to copy, which would make every command die at `source`.
# Tests that only need an install to start from use a copy of one built for
# real once per file (_restore_install below).

load test_helper  # for setup_live_owner

setup() {
  export FAKE_HOME="$(mktemp -d)"
  export REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export SK="$FAKE_HOME/.agents/skills/agmsg"
  # Each invocation below uses the existing throwaway HOME fixture. Ignore
  # ambient profiles; tests for CODEX_HOME select another fixture explicitly.
  unset CODEX_HOME
  # Same for the storage and config overrides: an ambient one would send the
  # installer's database init to a real store instead of FAKE_HOME.
  unset AGMSG_STORAGE_PATH AGMSG_CONFIG AGMSG_STORAGE_DRIVER AGMSG_APP_BASE AGMSG_SPAWN_OPTIONS_FILE
  # The state of an install lives under $AGMSG_HOME (default $HOME/.agmsg): an ambient
  # AGMSG_HOME would link this fixture to the real state, and AGMSG_INSTALL_HOME moves only
  # the install location. Tests that need either set it for one command.
  unset AGMSG_HOME AGMSG_INSTALL_HOME
  agmsg_guard_real_state_begin
  # Pin bare instance-id keying (#93) so the watcher self-clean smoke test keys
  # its pidfile on the raw session_id it passes — deterministic in CI and when
  # the suite runs under an agent process.
  export AGMSG_AGENT_PID=""
  # Newline-separated "pid<TAB>expected cmdline substring" records. Only the
  # tests below that intentionally leave a background process running past
  # their next assertion populate this; harmless (stays empty) elsewhere.
  WATCHED_PIDS=""
}

# The real directory the state of an install lives in (Codex writable_roots name
# real paths: a sandbox checks where a write resolves to). $1 = optional part,
# $2 = install name.
state_path() {
  local d="$FAKE_HOME/.agmsg/${2:-agmsg}"
  d="$(cd -P "$d" 2>/dev/null && pwd -P)" || d="$FAKE_HOME/.agmsg/${2:-agmsg}"
  printf '%s%s\n' "$d" "${1:+/$1}"
}

# Register <pid> for teardown, together with a substring that MUST appear in
# its cmdline (read fresh from the real ps, below) before teardown may signal
# it. Call this immediately after the pid becomes known -- before any
# assertion that could end the test, not after (#963 review): `run` cannot
# fail a test, but the check that follows it can, and a pid recorded only
# after that point never reaches teardown if the test ends there. Two engines
# leaked exactly that way and were found still running, days later, on a
# shared machine.
_agmsg_watch_pid() {
  local pid="$1" expect="$2"
  [ -n "$pid" ] || return 0
  WATCHED_PIDS="${WATCHED_PIDS}${WATCHED_PIDS:+$'\n'}${pid}"$'\t'"${expect}"
}

# Signal <pid> and CONFIRM it is actually gone before returning, rather than
# firing a signal and moving on. Escalates TERM -> KILL -> loud failure,
# confirming after EACH signal rather than assuming the stronger one landed
# just because it was sent (review finding, #1390: the first version of this
# fired kill -9 as a fallback but never re-checked afterward, reintroducing
# exactly the "signalled, not confirmed" gap this function exists to close
# -- a KILL can still race a not-yet-scheduled process, or, in a sandboxed
# CI runner, be denied outright).
#
# `wait "$pid"` is not proof of anything for a pid like these: each was
# started via nohup from a subshell (`run env ... bash .../remote.sh sync
# start ...`) that has long since exited, so by the time this runs the pid
# has been reparented to init and is not a child of THIS shell -- bash's
# `wait` fails immediately ("not a child of this shell") rather than
# blocking. `wait "$pid" 2>/dev/null || true` swallowed that error silently
# and returned instantly regardless of whether the process had actually
# exited (#1387: this is how a leftover of these tests was found still
# running days later -- not a missed kill, an unconfirmed one).
# wait_for_pid_exit actually polls, up to its own 10s ceiling.
#
# Returns 1 (and prints the pid) if the process is STILL alive after both
# signals and both confirmations -- teardown propagates that as a failed
# test rather than silently leaving an engine behind for a human to find
# days later, which is what happened before this existed.
_agmsg_kill_confirmed() {
  local pid="$1"
  kill "$pid" 2>/dev/null
  wait_for_pid_exit "$pid" && return 0
  kill -9 "$pid" 2>/dev/null
  wait_for_pid_exit "$pid" && return 0
  echo "_agmsg_kill_confirmed: pid $pid still alive after TERM and KILL" >&2
  return 1
}

teardown() {
  # A stub of kill/sleep/wait left in the test shell would also stop bats from ending its
  # BATS_TEST_TIMEOUT watcher (this teardown does not go through teardown_test_env).
  unset -f kill sleep wait 2>/dev/null || true
  local pid expect cmd rc=0
  while IFS=$'\t' read -r pid expect; do
    [ -n "$pid" ] || continue
    # A pid recorded from a pidfile only says where the number came from, not
    # which process holds it now -- the engine may have already exited and
    # the number been reused by an unrelated process. /bin/ps by absolute
    # path, never through $PATH: a test above may have prepended a fixture
    # directory whose fake ps claims every pid matches, and by teardown that
    # override is normally out of scope again (it was only ever exported for
    # one `run env PATH=... ...` child), but naming the real binary directly
    # costs nothing and removes the dependency on that being true.
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    kill -0 "$pid" 2>/dev/null || continue
    cmd="$(/bin/ps -p "$pid" -o args= 2>/dev/null)"
    case "$cmd" in
      *"$expect"*) _agmsg_kill_confirmed "$pid" || rc=1 ;;
    esac
  done <<< "$WATCHED_PIDS"
  rm -rf "$FAKE_HOME"
  agmsg_guard_real_state_end || rc=1
  return "$rc"
}

# Put the result of a real `install.sh [args]` into $FAKE_HOME without running
# the installer again for every test that only needs an install to exist.
#
# 65 tests below start from one of a few installs as arrange-only work, and a
# fresh install costs about 3 s on macOS and 1 s on ubuntu (locally the whole
# file went from 388 s to 300 s once the repeats were gone). The first test that
# asks for a given install builds it for real -- from this tree, with that
# test's environment, into an empty HOME under $BATS_FILE_TMPDIR -- and later
# tests copy that tree, so what they assert on is still the real installer's
# output. Tests about what install.sh prints, and test 1 (the fresh-install
# smoke test), still run it themselves.
#
#   --marker <dir>  create $HOME/<dir> before installing, as the tests for the
#                   per-agent skills do (the marker is part of the copy).
#
# A copy is only equivalent if nothing in it points back at the template. An
# install writes its own HOME path into exactly three text files: the launcher
# (~/.local/bin/<cmd>), the Antigravity shim (~/.agents/bin/agy-tui) and
# run/agmsg-launcher.path. Only those are rewritten. The final check looks for
# the template directory's name anywhere in the copy -- any file, any quoting
# -- so an installer that starts writing its path somewhere else turns the test
# red instead of letting it act on the template (add the new file to the list
# once it is understood). Paths that need shell quoting (the installer writes
# some through printf %q) and Windows (Git Bash writes another path form)
# install for real every time.
_restore_install() {   # [--marker <dir>] [install.sh args...]; default args: --cmd agmsg
  local marker="" cmd=agmsg prev="" a copy=1 key ref tmp src f esc
  if [ "${1:-}" = "--marker" ]; then
    marker="$2"
    shift 2
  fi
  [ "$#" -gt 0 ] || set -- --cmd agmsg
  for a in "$@"; do
    [ "$prev" = "--cmd" ] && cmd="$a"
    prev="$a"
  done
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) copy=0 ;; esac
  [ "$(printf '%q' "$FAKE_HOME")" = "$FAKE_HOME" ] || copy=0
  [ "$(printf '%q' "$BATS_FILE_TMPDIR")" = "$BATS_FILE_TMPDIR" ] || copy=0
  if [ "$copy" -eq 0 ]; then
    if [ -n "$marker" ]; then mkdir -p "$FAKE_HOME/$marker" || return 1; fi
    HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" "$@"
    return
  fi
  key="$(printf '%s_' "$marker" "$@" | tr -c 'A-Za-z0-9_' '_')"
  ref="$BATS_FILE_TMPDIR/install-template-$key"
  if [ ! -s "$ref" ]; then
    src="$(mktemp -d "$BATS_FILE_TMPDIR/install-template.XXXXXX")" || return 1
    if [ -n "$marker" ]; then mkdir -p "$src/$marker" || return 1; fi
    HOME="$src" bash "$REPO_ROOT/install.sh" "$@" || return 1
    # Published by rename, so a test running in parallel (bats --jobs) never
    # reads a half-written path.
    tmp="$(mktemp "$ref.XXXXXX")" || return 1
    printf '%s\n' "$src" > "$tmp" || return 1
    mv -f "$tmp" "$ref" || return 1
  fi
  src="$(cat "$ref")"
  [ -n "$src" ] && [ -d "$src/.agents/skills/$cmd" ] || return 1
  cp -Rp "$src/." "$FAKE_HOME/" || return 1
  esc="$(printf '%s' "$src" | sed 's/[][\.*^$|]/\\&/g')"
  # The state parts are links to <template>/.agmsg/<cmd>/<part>; point them at the copy.
  for f in run db teams ext-tools .trash; do
    [ -L "$FAKE_HOME/.agents/skills/$cmd/$f" ] || continue
    ln -sfn "$FAKE_HOME/.agmsg/$cmd/$f" "$FAKE_HOME/.agents/skills/$cmd/$f" || return 1
  done
  for f in ".local/bin/$cmd" .agents/bin/agy-tui ".agents/skills/$cmd/run/agmsg-launcher.path" \
           ".agents/skills/$cmd/.agmsg" ".agmsg/$cmd/.owner"; do
    [ -f "$FAKE_HOME/$f" ] || continue
    # cat into the existing file keeps its mode (the launcher is 0711).
    sed "s|$esc|$FAKE_HOME|g" "$FAKE_HOME/$f" > "$BATS_TEST_TMPDIR/restore-rewrite" || return 1
    cat "$BATS_TEST_TMPDIR/restore-rewrite" > "$FAKE_HOME/$f" || return 1
  done
  refute grep -rqF -- "${src##*/}" "$FAKE_HOME"
}

@test "install: a fresh install on a Muse VM installs the hook with the main surface and no question" {
  export AGMSG_MUSE_HOOKS_DIR="$FAKE_HOME/muse-hooks"
  run env HOME="$FAKE_HOME" JARVIS_HATCHLING_ID=hatch-0001 bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fq 'muse hook installed' <<<"$output"
  python3 -c "
import json
d = json.load(open('$AGMSG_MUSE_HOOKS_DIR/definitions/agmsg-inbox.json'))
assert d['delivery'] == {'surface': 'main'}, d['delivery']
"
}

@test "install: a Muse hook that cannot be written is stated with the recovery command and the install finishes" {
  : > "$FAKE_HOME/not-a-dir"
  export AGMSG_MUSE_HOOKS_DIR="$FAKE_HOME/not-a-dir/hooks"
  run env HOME="$FAKE_HOME" JARVIS_HATCHLING_ID=hatch-0001 bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fq 'the muse hook was not installed' <<<"$output"
  grep -Fq 'muse-hook.sh install' <<<"$output"
  [ -f "$SK/scripts/lib/storage.sh" ]
}

@test "install: fresh install ships scripts/lib and the commands actually run" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ -f "$SK/scripts/lib/storage.sh" ]

  # End-to-end through the installed scripts — a missing sourced helper would
  # surface here, not just as a stat on a file.
  bash "$SK/scripts/join.sh" demo alice claude-code /tmp/install-projA
  bash "$SK/scripts/join.sh" demo bob   claude-code /tmp/install-projB
  run bash "$SK/scripts/send.sh" demo alice bob "hello from install"
  [ "$status" -eq 0 ]
  run bash "$SK/scripts/inbox.sh" demo bob
  [ "$status" -eq 0 ]
  [[ "$output" =~ "hello from install" ]]
}

# FAKE_HOME is the throwaway mktemp -d from setup(). Refuse to remove anything
# unless it is non-empty, a real directory, and under the temp root, so a
# mis-set variable can never aim the rm below at a real home.
_fake_home_is_scratch() {
  [ -n "${FAKE_HOME:-}" ] && [ -d "$FAKE_HOME" ] || return 1
  case "$FAKE_HOME" in /|"$HOME") return 1 ;; esac
  [ "$(dirname "$FAKE_HOME")" = "$(dirname "$(mktemp -u)")" ] || return 1
  [ -z "${CODEX_HOME:-}${AGMSG_STORAGE_PATH:-}${AGMSG_CONFIG:-}${AGMSG_STORAGE_DRIVER:-}" ] || return 1
  return 0
}

# agmsg no longer places ~/.agents/bin/agy-tui; an update only takes back the one
# an earlier release placed. _plant_own_shim writes what that release wrote.
_with_antigravity() {
  mkdir -p "$FAKE_HOME/.gemini/antigravity-cli"
}

_plant_own_shim() {
  local shim="$FAKE_HOME/.agents/bin/agy-tui"
  mkdir -p "$FAKE_HOME/.agents/bin"
  printf '%s\n' '#!/usr/bin/env bash' 'set -euo pipefail' \
    '# agmsg Antigravity TUI launcher shim' \
    "# agmsg-shim-owner: $SK/scripts/drivers/types/antigravity/agy-tui.sh" \
    "exec bash $SK/scripts/drivers/types/antigravity/agy-tui.sh \"\$@\"" > "$shim"
  chmod +x "$shim"
}

@test "install: a fresh install places no Antigravity TUI shim, with or without Antigravity, and prints nothing about it" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  refute grep -qiE "agy-tui|TUI (launcher )?shim" <(printf '%s' "$output")
  [ ! -e "$FAKE_HOME/.agents/bin/agy-tui" ]

  _with_antigravity
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-second
  [ "$status" -eq 0 ]
  refute grep -qiE "agy-tui|TUI (launcher )?shim" <(printf '%s' "$output")
  [ ! -e "$FAKE_HOME/.agents/bin/agy-tui" ]
}

@test "install --update: places no shim even with Antigravity, and takes back this install's own, silently" {
  _restore_install
  _with_antigravity
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_HOME/.agents/bin/agy-tui" ]

  _plant_own_shim
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  refute grep -qiE "agy-tui|TUI (launcher )?shim" <(printf '%s' "$output")
  [ ! -e "$FAKE_HOME/.agents/bin/agy-tui" ]
}

@test "install --update: a TUI shim that is not this install's own stays" {
  _restore_install
  local shim="$FAKE_HOME/.agents/bin/agy-tui"
  mkdir -p "$FAKE_HOME/.agents/bin"
  printf '%s\n' '#!/usr/bin/env bash' 'echo user-owned' > "$shim"
  local before; before="$(cat "$shim")"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(cat "$shim")" = "$before" ]

  # Another install's shim (its owner line names a different install).
  _fake_home_is_scratch
  rm "$shim"
  _plant_own_shim
  sed_owner="$(printf '%s' "$SK")"
  awk -v o="$sed_owner" '{ if ($0 ~ /^# agmsg-shim-owner: /) print "# agmsg-shim-owner: " o "-other/scripts/drivers/types/antigravity/agy-tui.sh"; else print }' \
    "$shim" > "$shim.portable"
  cat "$shim.portable" > "$shim"
  rm -f "$shim.portable"
  before="$(cat "$shim")"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(cat "$shim")" = "$before" ]

  # A symlink is left alone even when its target is one of our shims.
  _fake_home_is_scratch
  rm "$shim"
  _plant_own_shim
  cp "$shim" "$FAKE_HOME/linked-agy-tui"
  rm "$shim"
  ln -s "$FAKE_HOME/linked-agy-tui" "$shim"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ -L "$shim" ]
}

# A stand-in for a running agmsgd: listens on a socket recorded in install.db,
# and on a stop request (obeying it unless told to hang) notes whether the
# installed scripts were still the old ones, marks the owner "none" and exits.
_fake_agmsgd() {   # <obey|hang>
  local sock="$FAKE_HOME/d.sock" db="$SK/run/install.db"
  rm -f "$sock"
  node -e '
    const net = require("node:net"); const fs = require("node:fs");
    const { DatabaseSync } = require("node:sqlite");
    const [sock, db, mode, marker, log] = process.argv.slice(1);
    net.createServer((c) => { let b = "";
      c.on("data", (d) => { b += d; if (!b.includes("\"stop\"")) return;
        fs.appendFileSync(log, fs.readFileSync(marker, "utf8").includes("OLD-SCRIPT") ? "stop-before-swap\n" : "stop-after-swap\n");
        if (mode === "obey") { const x = new DatabaseSync(db); x.exec("PRAGMA busy_timeout=5000"); x.prepare("UPDATE daemon_owner SET state=?, socket=NULL, executor_pid=NULL").run("none"); x.close(); process.exit(0); }
      });
    }).listen(sock, () => fs.writeFileSync(log + ".up", "1"));
  ' "$sock" "$db" "$1" "$SK/scripts/daemon.sh" "$FAKE_HOME/fake.log" &
  FAKE_PID=$!
  _agmsg_watch_pid "$FAKE_PID" "$sock"
  local i=0
  while [ ! -e "$FAKE_HOME/fake.log.up" ] && [ "$i" -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
  sqlite3 "$db" "UPDATE daemon_intent SET desired='on'; UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_owner SET state='ready', socket='$sock', executor_pid=$FAKE_PID;"
}

@test "install --update: a running agmsgd is stopped, and gone, before any script is replaced" {
  _restore_install
  printf '\n# OLD-SCRIPT\n' >> "$SK/scripts/daemon.sh"
  _fake_agmsgd obey
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd stopped before the update (exit confirmed)" <<<"$output"
  [ "$(cat "$FAKE_HOME/fake.log")" = "stop-before-swap" ]
  refute grep -q "OLD-SCRIPT" "$SK/scripts/daemon.sh"
  [ "$(sqlite3 "$SK/run/install.db" 'SELECT desired FROM daemon_intent;')" = on ]
}

@test "install --update: an agmsgd that does not exit within the bound is reported, and the update still finishes" {
  _restore_install
  _fake_agmsgd hang
  run env HOME="$FAKE_HOME" AGMSG_UPDATE_STOP_WAIT=2 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd has not exited after about 2s; the update goes on" <<<"$output"
  grep -Fq "daemon stop, then daemon start" <<<"$output"
  grep -Fq "Update complete" <<<"$output"
}

@test "install --update: a record that says ready for a process that is gone does not hold the update" {
  _restore_install
  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired='on'; UPDATE daemon_owner SET state='ready', socket='$FAKE_HOME/none.sock', executor_pid=999999;"
  run env HOME="$FAKE_HOME" AGMSG_UPDATE_STOP_WAIT=20 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd stopped before the update (exit confirmed)" <<<"$output"
}

# A process that exists but cannot be signalled must not be taken for one that
# has exited: only "No such process" counts. The shell function stands in for
# the builtin, as the extracted-function harnesses above do.
_pid_gone_harness() {   # <kill message>
  local fn; fn="$(sed -n '/^agmsg_install_pid_gone() {/,/^}/p' "$REPO_ROOT/install.sh")"
  bash -c '
    kill() { echo "$KILL_MSG" >&2; return 1; }
    eval "$1"
    agmsg_install_pid_gone 4242
  ' _ "$fn"
}

@test "install --update: a pid that cannot be signalled (permission denied) is not treated as exited" {
  KILL_MSG="kill: (4242) - Operation not permitted" run _pid_gone_harness
  [ "$status" -eq 1 ]
}

@test "install --update: only 'No such process' means the executor is gone" {
  KILL_MSG="kill: (4242) - No such process" run _pid_gone_harness
  [ "$status" -eq 0 ]
}

@test "install --update: with no agmsgd running nothing about stopping is printed" {
  _restore_install
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  refute grep -Fq "agmsgd stopped before the update" <(printf '%s' "$output")
  refute grep -Fq "agmsgd has not exited" <(printf '%s' "$output")
}

@test "install --update: an owned Codex shim is removed while agmsgd is on, and put back once it is off" {
  _restore_install
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  [ -x "$shim" ]
  [ -f "$SK/run/install.db" ]
  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired='on';"

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ ! -e "$shim" ]

  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired='off';"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ -x "$shim" ]
  grep -q '/scripts/drivers/types/codex/codex-shim.sh' "$shim"
}

@test "install --update: a Codex shim that cannot be put back is reported with the command to repeat, and the update still finishes" {
  _restore_install
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "Codex shim: removed:" <<<"$output"
  [ -f "$SK/run/codex-shim-retired" ]

  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired='off';"
  # A file where the shim directory belongs: restoring cannot create the shim.
  mv "$FAKE_HOME/.agents/bin" "$FAKE_HOME/.agents/bin.moved"
  : > "$FAKE_HOME/.agents/bin"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "could not update the Codex shim" <<<"$output"
  grep -Fq "repeat with: $SK/scripts/drivers/types/codex/codex-shim-install.sh sync" <<<"$output"
  [ -f "$SK/run/codex-shim-retired" ]
}

@test "install --update: with agmsgd off an owned Codex shim is refreshed as before" {
  _restore_install
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  sed 's#/scripts/drivers/types/codex/#/scripts/codex/#g' "$shim" > "$BATS_TEST_TMPDIR/stale"
  cp "$BATS_TEST_TMPDIR/stale" "$shim"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q '/scripts/drivers/types/codex/codex-shim.sh' "$shim"
}

@test "install: a failing Antigravity skill step warns once and the rest of the install is unaffected" {
  mkdir -p "$FAKE_HOME/.gemini/config"
  # A file where the skills directory belongs, so creating the skill folder fails.
  : > "$FAKE_HOME/.gemini/config/skills"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ "$(grep -c 'could not install the Antigravity' <<<"$output")" -eq 1 ]
  grep -qF "could not install the Antigravity skill" <<<"$output"
  refute grep -qF "+ installed /agmsg skill to ~/.gemini/config/skills/" <(printf '%s' "$output")
  [ -f "$SK/SKILL.md" ]
  [ ! -e "$FAKE_HOME/.agents/bin/agy-tui" ]
}

@test "install: Antigravity TUI launcher script resolves its install and forwards actions first" {
  skip_unless_linux
  _restore_install
  local shim="$SK/scripts/drivers/types/antigravity/agy-tui.sh"
  [ -f "$shim" ]

  run env HOME="$FAKE_HOME" PATH=/usr/bin:/bin bash "$shim" status \
    --project /tmp/not-joined --team demo --name agy
  [ "$status" -eq 0 ]
  grep -qF 'runtime: tui-pty not started' <<<"$output"

  run env HOME="$FAKE_HOME" PATH=/usr/bin:/bin bash "$shim" reset-guard \
    --project /tmp/not-joined --team demo --name agy
  [ "$status" -eq 1 ]
  grep -qF 'no state exists for recovery' <<<"$output"

  run env HOME="$FAKE_HOME" PATH=/usr/bin:/bin bash "$shim" ack \
    --project /tmp/not-joined --team demo --name agy --batch batch-1 --confirm-id message-1
  [ "$status" -eq 1 ]
  [[ "$output" == *"no reservation or state exists for recovery"* ]]
}

@test "install: Antigravity TUI launcher resolves one registered identity" {
  skip_unless_linux
  _restore_install
  local project="$FAKE_HOME/project"
  local fake_agy="$FAKE_HOME/bin/agy"
  mkdir -p "$project" "$(dirname "$fake_agy")"
  printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$fake_agy"
  chmod +x "$fake_agy"
  bash "$SK/scripts/join.sh" demo agy antigravity "$project"

  run env HOME="$FAKE_HOME" PATH="$FAKE_HOME/bin:$PATH" \
    bash "$SK/scripts/drivers/types/antigravity/agy-tui.sh" status --project "$project"
  [ "$status" -eq 0 ]
  [[ "$output" == *"runtime: tui-pty not started"* ]]
}

@test "uninstall: removes only the owned Antigravity TUI shim" {
  _restore_install
  _plant_own_shim
  local shim="$FAKE_HOME/.agents/bin/agy-tui"
  [ -f "$shim" ]

  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --yes
  [ ! -e "$shim" ]
}

# Every path under FAKE_HOME with its content checksum (directories and
# symlinks by name), sorted: two equal snapshots mean nothing was changed.
_uninstall_tree_snapshot() {
  (cd "$FAKE_HOME" && find . -print | LC_ALL=C sort | while IFS= read -r p; do
    if [ -f "$p" ] && [ ! -L "$p" ]; then printf '%s %s\n' "$(cksum <"$p")" "$p"
    else printf 'node %s\n' "$p"; fi
  done)
}

# One install with something in every place uninstall removes from: the
# global command, a joined project's hooks, the Codex writable_roots, the
# OpenCode/Hermes/Grok Build skill files and the shim.
_uninstall_prompt_fixture() {
  mkdir -p "$FAKE_HOME/.claude" "$FAKE_HOME/.codex" \
    "$FAKE_HOME/.config/opencode" "$FAKE_HOME/.hermes" "$FAKE_HOME/.grok"
  printf 'model = "gpt-test"\n' > "$FAKE_HOME/.codex/config.toml"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$REPO_ROOT/install.sh" >/dev/null
  PROJECT="$FAKE_HOME/project"
  mkdir -p "$PROJECT"
  bash "$SK/scripts/join.sh" myteam alice claude-code "$PROJECT" >/dev/null
  HOME="$FAKE_HOME" bash "$SK/scripts/delivery.sh" set turn claude-code "$PROJECT" >/dev/null
  _plant_own_shim
  [ -f "$FAKE_HOME/.claude/commands/agmsg.md" ]
  grep -qF "$SK/" "$PROJECT/.claude/settings.local.json"
  grep -qF "/.agmsg/agmsg/" "$FAKE_HOME/.codex/config.toml"
  [ -f "$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md" ]
}

@test "uninstall: with no answer to the question (stdin /dev/null), nothing is changed (#2044)" {
  # The question used to come after the commands, hooks, skill copies and
  # shim were removed, and the Codex writable_roots and the other skill files
  # went after it whatever the answer.
  _uninstall_prompt_fixture
  local before after
  before="$(_uninstall_tree_snapshot)"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$SK/uninstall.sh" </dev/null
  [ "$status" -eq 0 ]
  grep -qF "Aborted. Nothing was changed." <<<"$output"
  after="$(_uninstall_tree_snapshot)"
  [ "$before" = "$after" ]
}

@test "uninstall: answering n to the install question changes nothing, --keep-data included (#2044)" {
  _uninstall_prompt_fixture
  local before after
  before="$(_uninstall_tree_snapshot)"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$SK/uninstall.sh" <<<"n"
  [ "$status" -eq 0 ]
  grep -qF "Aborted. Nothing was changed." <<<"$output"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$SK/uninstall.sh" --keep-data <<<"n"
  [ "$status" -eq 0 ]
  grep -qF "Aborted. Nothing was changed." <<<"$output"
  # --keep-data has no data question to ask.
  refute grep -qF "Also remove its DB" <<<"$output"
  after="$(_uninstall_tree_snapshot)"
  [ "$before" = "$after" ]
}

@test "uninstall: y then n removes the install everywhere and keeps its DB and teams (#2044)" {
  _uninstall_prompt_fixture
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$SK/uninstall.sh" <<<$'y\nn'
  [ "$status" -eq 0 ]
  grep -qF "Also remove its DB (message history) and teams?" <<<"$output"
  [ ! -e "$SK/scripts" ]
  [ ! -f "$FAKE_HOME/.claude/commands/agmsg.md" ]
  refute grep -qF "$SK/" "$PROJECT/.claude/settings.local.json"
  refute grep -qF "/.agmsg/agmsg/" "$FAKE_HOME/.codex/config.toml"
  [ ! -f "$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md" ]
  [ -d "$SK/teams" ] || [ -d "$FAKE_HOME/.agmsg/agmsg/teams" ]
  [ -d "$SK/db" ] || [ -d "$FAKE_HOME/.agmsg/agmsg/db" ]
}

@test "uninstall: y then y removes the install and its DB and teams, asked once each (#2044)" {
  _uninstall_prompt_fixture
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/.codex" bash "$SK/uninstall.sh" <<<$'y\ny'
  [ "$status" -eq 0 ]
  [ "$(grep -o "(y/n)" <<<"$output" | wc -l | tr -d " ")" -eq 2 ]
  refute grep -qF "including DB and teams" <<<"$output"
  [ ! -e "$SK/scripts" ]
  [ ! -e "$SK/teams" ]
  [ ! -e "$FAKE_HOME/.agmsg/agmsg/teams" ]
  [ ! -f "$FAKE_HOME/.claude/commands/agmsg.md" ]
}


@test "uninstall: removes only the targeted install, leaving a second install's command, project hooks/commands, and writable_roots in place (#1400)" {
  # Ran uninstall.sh removed EVERY ~/.agents/skills/*/ install on the machine,
  # not just its own -- a throwaway --cmd install's uninstall wiped every
  # other real one, including machine-wide shared pieces like this shim.
  #
  # "agmsg" and "agmsg-second" (review): a plain substring/prefix match on
  # the shorter name or its bare SKILL_DIR, with no boundary, ALSO matches
  # the longer install's own name/path/hooks/commands -- "agmsg" is a
  # literal substring of "agmsg-second", and "$SK" (no trailing slash) is a
  # literal prefix of "$SK-second". Uninstalling the shorter one must not
  # touch the longer one's own registrations.
  #
  # Both installs select the same throwaway CODEX_HOME profile. The default
  # config is a sentinel that neither installation nor cleanup may edit.
  # Also cover the OpenCode/Hermes/Grok Build dedicated skill files.
  mkdir -p "$FAKE_HOME/.claude" "$FAKE_HOME/.codex" \
    "$FAKE_HOME/.config/opencode" "$FAKE_HOME/.hermes" "$FAKE_HOME/.grok"
  printf 'model = "gpt-test"\n' > "$FAKE_HOME/.codex/config.toml"
  local codex_home2="$FAKE_HOME/.codex-profile2"
  mkdir -p "$codex_home2"
  printf 'model = "gpt-test"\n' > "$codex_home2/config.toml"
  HOME="$FAKE_HOME" CODEX_HOME="$codex_home2" bash "$REPO_ROOT/install.sh" --cmd agmsg
  HOME="$FAKE_HOME" CODEX_HOME="$codex_home2" bash "$REPO_ROOT/install.sh" --cmd agmsg-second
  local sk_second="$FAKE_HOME/.agents/skills/agmsg-second"

  local project="$FAKE_HOME/project"
  mkdir -p "$project"
  bash "$SK/scripts/join.sh" myteam alice claude-code "$project" >/dev/null
  bash "$sk_second/scripts/join.sh" myteam bob claude-code "$project" >/dev/null
  # turn mode is what installs the Stop/PostToolUse hooks uninstall.sh
  # cleans up; monitor mode uses no settings.json hooks at all.
  HOME="$FAKE_HOME" bash "$SK/scripts/delivery.sh" set turn claude-code "$project" >/dev/null
  HOME="$FAKE_HOME" bash "$sk_second/scripts/delivery.sh" set turn claude-code "$project" >/dev/null
  # Nothing currently writes a per-PROJECT command file (only the global
  # ~/.claude/commands/<name>.md below) -- this loop is legacy cleanup with
  # no live writer, but the review finding is about its MATCH condition, so
  # exercise it directly with a hand-built fixture per install.
  mkdir -p "$project/.claude/commands"
  printf 'Run `%s/scripts/whoami.sh`.\n' "$SK" > "$project/.claude/commands/agmsg-project.md"
  printf 'Run `%s/scripts/whoami.sh`.\n' "$sk_second" > "$project/.claude/commands/agmsg-second-project.md"

  # Grok Build's own hooks_file (.grok/rules/agmsg.md) is project-relative
  # and NOT templated on the skill name (scripts/drivers/types/grok-build/
  # type.conf) -- two installs registering it for the SAME project would
  # overwrite each other's rule file, a pre-existing limitation outside this
  # fix's scope. Two separate projects sidesteps it and still proves the
  # per-install boundary.
  local grok_project="$FAKE_HOME/grok-project"
  local grok_project_second="$FAKE_HOME/grok-project-second"
  mkdir -p "$grok_project" "$grok_project_second"
  bash "$SK/scripts/join.sh" grokteam grokalice grok-build "$grok_project" >/dev/null
  bash "$sk_second/scripts/join.sh" grokteam grokbob grok-build "$grok_project_second" >/dev/null
  HOME="$FAKE_HOME" bash "$SK/scripts/delivery.sh" set turn grok-build "$grok_project" >/dev/null
  HOME="$FAKE_HOME" bash "$sk_second/scripts/delivery.sh" set turn grok-build "$grok_project_second" >/dev/null

  local cmd_first="$FAKE_HOME/.claude/commands/agmsg.md"
  local cmd_second="$FAKE_HOME/.claude/commands/agmsg-second.md"
  local proj_cmd_first="$project/.claude/commands/agmsg-project.md"
  local proj_cmd_second="$project/.claude/commands/agmsg-second-project.md"
  local settings="$project/.claude/settings.local.json"
  local shim="$FAKE_HOME/.agents/bin/agy-tui"
  local opencode_first="$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md"
  local opencode_second="$FAKE_HOME/.config/opencode/skills/agmsg-second/SKILL.md"
  local hermes_first="$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
  local hermes_second="$FAKE_HOME/.hermes/skills/agmsg-second/SKILL.md"
  local grok_first="$FAKE_HOME/.grok/skills/agmsg/SKILL.md"
  local grok_second="$FAKE_HOME/.grok/skills/agmsg-second/SKILL.md"
  local grok_rule_first="$grok_project/.grok/rules/agmsg.md"
  local grok_rule_second="$grok_project_second/.grok/rules/agmsg.md"
  [ -f "$cmd_first" ]
  [ -f "$cmd_second" ]
  [ -f "$proj_cmd_first" ]
  [ -f "$proj_cmd_second" ]
  grep -qF "$SK/" "$settings"
  grep -qF "$sk_second/" "$settings"
  refute grep -qF "/.agmsg/agmsg/" "$FAKE_HOME/.codex/config.toml"
  refute grep -qF "/.agmsg/agmsg-second/" "$FAKE_HOME/.codex/config.toml"
  grep -qF "/.agmsg/agmsg/" "$codex_home2/config.toml"
  grep -qF "/.agmsg/agmsg-second/" "$codex_home2/config.toml"
  [ -f "$opencode_first" ]
  [ -f "$opencode_second" ]
  [ -f "$hermes_first" ]
  [ -f "$hermes_second" ]
  [ -f "$grok_first" ]
  [ -f "$grok_second" ]
  grep -qF "$SK/" "$grok_rule_first"
  grep -qF "$sk_second/" "$grok_rule_second"
  _plant_own_shim
  [ -f "$shim" ]

  # Run the COPY inside the "agmsg" install itself (the normal way a real
  # user uninstalls one) -- $0's own directory is what identifies which one
  # install this run is about (#1400).
  HOME="$FAKE_HOME" CODEX_HOME="$codex_home2" bash "$SK/uninstall.sh" --yes

  # $SK itself is no longer fully gone: .install-op/lock.db
  # is kept on purpose, so a residual $SK/run/ survives. Its substantive
  # content is what must be gone -- covered in full by its own test
  # ("uninstall keeps .install-op/lock.db while removing everything else").
  [ ! -e "$SK/scripts" ]
  [ ! -e "$SK/SKILL.md" ]
  [ ! -f "$cmd_first" ]
  [ ! -f "$proj_cmd_first" ]
  refute grep -qF "$SK/" "$settings"
  refute grep -qF "/.agmsg/agmsg/" "$FAKE_HOME/.codex/config.toml"
  refute grep -qF "/.agmsg/agmsg/" "$codex_home2/config.toml"
  [ ! -e "$opencode_first" ]
  [ ! -e "$hermes_first" ]
  [ ! -e "$grok_first" ]
  [ ! -f "$grok_rule_first" ]
  # The untouched install: global command, project hook and command file,
  # writable_roots entry in the selected Codex profile, its dedicated skill
  # files, its Grok rule, and the machine-wide shim it still needs.
  [ -d "$sk_second" ]
  [ -f "$cmd_second" ]
  [ -f "$proj_cmd_second" ]
  grep -qF "$sk_second/" "$settings"
  refute grep -qF "/.agmsg/agmsg-second/" "$FAKE_HOME/.codex/config.toml"
  grep -qF "/.agmsg/agmsg-second/" "$codex_home2/config.toml"
  [ -f "$opencode_second" ]
  [ -f "$hermes_second" ]
  [ -f "$grok_second" ]
  grep -qF "$sk_second/" "$grok_rule_second"
  [ -f "$shim" ]

  # (review, round 2) The target install has NO writable_roots entry of
  # its own -- only a same-prefix sibling's ("third" / "third-second") --
  # so uninstalling it must not touch config.toml at all: not rewrite it
  # to the same content, and critically, not even create a .bak. A loose
  # entry pre-check (even a boundary-correct one) would still enter the
  # block and do both merely because the FILE mentions "third" somewhere,
  # despite nothing in it actually needing to change.
  #
  # The earlier uninstall above already left its own config.toml.bak from
  # its own (real) rewrite -- remove it first so its mere presence here
  # cannot be mistaken for one this second uninstall created.
  rm -f "$FAKE_HOME/.codex/config.toml.bak"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd third
  local sk_third="$FAKE_HOME/.agents/skills/third"
  # ~/.codex/config.toml does not exist until here, so "third" never gets
  # a root of its own -- install.sh only adds one when the file is
  # already there when it runs.
  printf 'model = "gpt-test"\n' > "$FAKE_HOME/.codex/config.toml"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd third-second
  local sk_third_second="$FAKE_HOME/.agents/skills/third-second"
  grep -qF "/.agmsg/$(basename "$sk_third_second")/" "$FAKE_HOME/.codex/config.toml"
  refute grep -qF "/.agmsg/$(basename "$sk_third")/" "$FAKE_HOME/.codex/config.toml"

  # install.sh's own codex-config step makes its own .bak when it added
  # third-second's entry above -- clear it too, so the check below is only
  # about what THIS uninstall did.
  rm -f "$FAKE_HOME/.codex/config.toml.bak"
  local codex_before; codex_before="$(cat "$FAKE_HOME/.codex/config.toml")"
  HOME="$FAKE_HOME" bash "$sk_third/uninstall.sh" --yes
  [ "$(cat "$FAKE_HOME/.codex/config.toml")" = "$codex_before" ]
  [ ! -e "$FAKE_HOME/.codex/config.toml.bak" ]
}

@test "uninstall --all --yes: removes every install and the shared shim (#1400)" {
  mkdir -p "$FAKE_HOME/.claude"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-second

  local cmd_first="$FAKE_HOME/.claude/commands/agmsg.md"
  local cmd_second="$FAKE_HOME/.claude/commands/agmsg-second.md"
  local shim="$FAKE_HOME/.agents/bin/agy-tui"
  [ -f "$cmd_first" ]
  [ -f "$cmd_second" ]
  _plant_own_shim
  [ -f "$shim" ]

  # Run from a kept checkout ($REPO_ROOT/uninstall.sh, not either install's
  # own copy) -- --all must work the same regardless of where it is run
  # from, unlike the no-args form, which without it would refuse here with
  # two installs present and no single one identified.
  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --all --yes

  # Neither install is fully gone: .install-op/lock.db
  # is kept on purpose for each. Substantive content is what must be gone.
  [ ! -e "$FAKE_HOME/.agents/skills/agmsg/scripts" ]
  [ ! -e "$FAKE_HOME/.agents/skills/agmsg-second/scripts" ]
  [ ! -f "$cmd_first" ]
  [ ! -f "$cmd_second" ]
  [ ! -e "$shim" ]
}

@test "install: Codex skill documents safe Git Bash quoting for Windows PowerShell" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --agent-type codex

  grep -Fq "& 'C:\\Program Files\\Git\\bin\\bash.exe' -lc '~/.agents/skills/agmsg/scripts/whoami.sh \"\$(pwd)\" codex'" "$SK/SKILL.md"
  grep -Fq "Do not use POSIX \`'\"'\"'\` quote splicing in PowerShell" "$SK/SKILL.md"
}

@test "install: --update restores scripts/lib even if it went missing" {
  _restore_install
  bash "$SK/scripts/join.sh" demo alice claude-code /tmp/install-update-projA
  bash "$SK/scripts/join.sh" demo bob   claude-code /tmp/install-update-projB
  rm -rf "$SK/scripts/lib"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$SK/scripts/lib/storage.sh" ]
  run bash "$SK/scripts/send.sh" demo alice bob "after update"
  [ "$status" -eq 0 ]
}

@test "install: --update starts an agmsgd that was turned on again, instead of leaving it stopped" {
  _restore_install
  sqlite3 "$SK/run/install.db" "UPDATE meta SET node_path = '$(command -v node)'; UPDATE daemon_intent SET desired = 'on';"
  [ "$(sqlite3 "$SK/run/install.db" "SELECT state FROM daemon_owner;")" = "none" ]
  HOME="$FAKE_HOME" run bash "$REPO_ROOT/install.sh" --update
  local owner_state
  owner_state="$(sqlite3 "$SK/run/install.db" "SELECT state FROM daemon_owner;")"
  bash "$SK/scripts/daemon.sh" stop || true
  [ "$status" -eq 0 ]
  [ "${output#*starting the updated version}" != "$output" ]
  [ "$owner_state" = "ready" ]
}

@test "install: --update clears a down_notice left by an earlier failed restart once the daemon comes back (decision 11-04, S01/S14)" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  sqlite3 "$SK/run/install.db" "UPDATE meta SET node_path = '$(command -v node)'; UPDATE daemon_intent SET desired = 'on';"
  # Simulate a down_notice left behind by an earlier failed restart attempt.
  ( . "$SK/scripts/lib/down-notice.sh" && down_notice_set agmsgd down stale stale )
  [ -f "$SK/run/down/agmsgd.json" ]
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  # Stop before any assertion below can fail, same ordering the existing
  # "starts an agmsgd that was turned on again" test above uses -- a
  # failed assertion must not leave a real background daemon running
  # past this test.
  bash "$SK/scripts/daemon.sh" stop || true
  [ ! -f "$SK/run/down/agmsgd.json" ]
}

@test "install: --update records a down_notice when its one restart attempt fails, instead of only a terminal line (decision 11-04, S01/S14)" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  sqlite3 "$SK/run/install.db" "UPDATE meta SET node_path = '$(command -v node)'; UPDATE daemon_intent SET desired = 'on';"
  # _resolve_node tries the recorded node_path, then AGMSG_NODE, then
  # whatever agmsg_resolve_node() returns as a last resort -- but that last
  # resort itself treats AGMSG_NODE as authoritative and returns it
  # verbatim ahead of a real PATH lookup (lib/node.sh), so setting
  # AGMSG_NODE poisons BOTH of those slots, and setting node_path poisons
  # the first -- all three candidates collapse to the same bad value, so
  # the installer's single restart attempt fails too -- exactly the
  # S01/S14 gap: the daemon stays down and, before this fix, that was
  # reported ONLY as a line in this run's own stderr.
  sqlite3 "$SK/run/install.db" "UPDATE meta SET node_path = '/no/such/node';"
  HOME="$FAKE_HOME" AGMSG_NODE=/no/such/node run bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]
  [ "${output#*did not start after the update}" != "$output" ]
  [ -f "$SK/run/down/agmsgd.json" ]
  grep -q '"component":"agmsgd"' "$SK/run/down/agmsgd.json"
  grep -q '"state":"down"' "$SK/run/down/agmsgd.json"
  # The recovery command is single-quoted (so it survives a space in the
  # install path, review round 3), so the literal substring "agmsg daemon
  # start" never appears -- the quote closes right after "agmsg". Check
  # the pieces that DO always appear instead.
  grep -qF "$SK/scripts/agmsg' daemon start" "$SK/run/down/agmsgd.json"
}

_install_fns() {
  local fns="$BATS_TEST_TMPDIR/install-fns.sh"
  awk '/^# --- Defaults ---/ {exit} {print}' "$REPO_ROOT/install.sh" > "$fns"
  printf '%s' "$fns"
}

# The update's first read of agmsgd's intent waits out a writer that holds the record for a moment,
# and a record it still cannot read is not "off": the update says agmsgd was not checked, gives
# the one command and leaves the record a failed start leaves. The record is held with an
# exclusive transaction (rollback journal), which blocks a reader until it ends; the hold ends on
# a signal from the test, never after a fixed time, so a slow runner cannot outlast it.
_intent_lock_fixture() {   # <fake skill dir>
  local fake="$1"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT, set_by TEXT); INSERT INTO daemon_intent VALUES('on',5,NULL); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$fake/argv-log"
echo "agmsg daemon start: running"
EOF
  chmod +x "$fake/scripts/daemon.sh"
}
_intent_lock_hold() {   # <fake skill dir> -> LOCK_PID; returns once the lock is held, until _intent_lock_release
  local fake="$1" i
  rm -f "$fake/locked" "$fake/release"
  printf 'BEGIN EXCLUSIVE;\n.shell touch "%s/locked"; while [ ! -f "%s/release" ]; do sleep 0.1; done\nCOMMIT;\n' "$fake" "$fake" \
    | sqlite3 "$fake/run/install.db" >/dev/null 2>&1 3>&- &
  LOCK_PID=$!
  for i in $(seq 1 100); do [ -f "$fake/locked" ] && return 0; sleep 0.1; done
  return 1
}
_intent_lock_release() {   # <fake skill dir>
  : > "$1/release"; wait "$LOCK_PID" || true
}
# Ends the hold one second after the update's own read of the record has started (so that read
# really waits), however long the update took to get there.
_intent_lock_release_after_read_starts() {   # <fake skill dir>
  local fake="$1" i
  (
    for i in $(seq 1 600); do
      ps -ax -ww -o command= 2>/dev/null | grep -F -- "$fake/run/install.db" | grep -F -q -- '.timeout' && break
      sleep 0.1
    done
    sleep 1; : > "$fake/release"
  ) 3>&- &
  RELEASER_PID=$!
}

@test "agmsg_install_restart_daemon: a record held by another writer for a moment is waited for, and agmsgd is started" {
  local fns fake="$FAKE_HOME/fake-skill-held"
  _intent_lock_fixture "$fake"
  fns="$(_install_fns)"
  _intent_lock_hold "$fake"
  _intent_lock_release_after_read_starts "$fake"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$RELEASER_PID" || true
  _intent_lock_release "$fake"
  [ "$status" -eq 0 ]
  grep -qF 'agmsgd is turned on; starting the updated version' <<<"$output"
  grep -qx 'start --only-if-op-gen 5' "$fake/argv-log"
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "agmsg_install_restart_daemon: a record held past the wait says agmsgd was not checked, records it, and starts nothing" {
  local fns fake="$FAKE_HOME/fake-skill-held-long"
  _intent_lock_fixture "$fake"
  fns="$(_install_fns)"
  _intent_lock_hold "$fake"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  _intent_lock_release "$fake"
  [ "$status" -eq 0 ]
  grep -qF 'agmsgd was not checked after the update: its record could not be read' <<<"$output"
  grep -qF "$fake/scripts/agmsg daemon start" <<<"$output"
  [ ! -f "$fake/argv-log" ]
  [ -f "$fake/run/down/agmsgd.json" ]
  grep -qF 'agmsgd was not checked after the update' "$fake/run/down/agmsgd.json"
  grep -qF "$fake/scripts/agmsg' daemon start" "$fake/run/down/agmsgd.json"
}

@test "agmsg_install_restart_daemon: an intent that reads off stays silent and stays off" {
  local fns fake="$FAKE_HOME/fake-skill-off"
  _intent_lock_fixture "$fake"
  sqlite3 "$fake/run/install.db" "UPDATE daemon_intent SET desired='off';"
  fns="$(_install_fns)"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -f "$fake/argv-log" ]
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "agmsg_install_restart_daemon: a restart that hits lock contention is retried once; op_gen is reused unchanged (decision 11-04, S01/S14 scope ruling)" {
  local fns fake="$FAKE_HOME/fake-skill"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',7); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
tries_file="$fake/tries"
n=0
[ -f "\$tries_file" ] && n="\$(cat "\$tries_file")"
n=\$((n + 1))
printf '%s\n' "\$n" > "\$tries_file"
printf '%s\n' "\$*" >> "$fake/argv-log"
if [ "\$n" = 1 ]; then
  echo "agmsg daemon: could not acquire the install operation lock (another agmsg install or daemon command holds it). Nothing was changed; try again in a moment." >&2
  exit 1
fi
echo "agmsg daemon start: running"
exit 0
EOF
  chmod +x "$fake/scripts/daemon.sh"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ "$(cat "$fake/tries")" = 2 ]
  grep -qx 'start --only-if-op-gen 7' "$fake/argv-log"
  [ "$(sort -u "$fake/argv-log" | wc -l | tr -d ' ')" = 1 ]
  [ "${output#*trying once more}" != "$output" ]
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "agmsg_install_restart_daemon: an old agmsgd that is still stopping is waited for, so the new start finds the install free" {
  local fns fake="$FAKE_HOME/fake-skill-stopping"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',5); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('stopping');"
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
sqlite3 "$fake/run/install.db" "SELECT state FROM daemon_owner;" > "$fake/seen-state"
echo "agmsg daemon start: running"
EOF
  chmod +x "$fake/scripts/daemon.sh"
  ( sleep 2; sqlite3 "$fake/run/install.db" "UPDATE daemon_owner SET state='none';" ) 3>&- & bgpid=$!
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$bgpid"
  [ "$status" -eq 0 ]
  [ "$(cat "$fake/seen-state")" = none ]
}

# A stand-in for daemon.sh start that moves the intent the way the real one does: a guarded start
# writes op_gen + 1 and its own set_by only while the intent is still "on" at the generation it was
# given, and says it was skipped otherwise. Arguments: the fake skill dir, what the first start does
# and what a later one does ("timeout": applies, then does not become ready; "ok": applies, runs),
# and optional SQL run after a first start that timed out (a stop or another start in between).
_guarded_start_stub() {
  local fake="$1" first="$2" later="$3" between="${4:-}"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
n=0; [ -f "$fake/tries" ] && n="\$(cat "$fake/tries")"
n=\$((n + 1)); printf '%s\n' "\$n" > "$fake/tries"
gen="\${3:-}"
applied="\$(sqlite3 "$fake/run/install.db" "UPDATE daemon_intent SET op_gen = op_gen + 1, set_by = 'start:'||\$n||'.1' WHERE desired = 'on' AND op_gen = \$gen; SELECT changes();")"
if [ "\$applied" != 1 ]; then
  echo "agmsg daemon start: agmsgd was turned off or changed while waiting; left as it is now"
  exit 0
fi
if [ "\$n" = 1 ]; then outcome="$first"; else outcome="$later"; fi
if [ "\$outcome" = timeout ]; then
  echo "agmsg daemon start: did not become ready in time -- check 'agmsg daemon status'" >&2
  [ -z "$between" ] || sqlite3 "$fake/run/install.db" "$between"
  exit 1
fi
echo "agmsg daemon start: running"
EOF
  chmod +x "$fake/scripts/daemon.sh"
}

@test "agmsg_install_restart_daemon: a start that was not ready in time is tried once more at the generation it wrote, and a second success leaves no down record" {
  local fns fake="$FAKE_HOME/fake-skill-slow"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT, set_by TEXT); INSERT INTO daemon_intent VALUES('on',9,'enable'); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  _guarded_start_stub "$fake" timeout ok
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ "$(cat "$fake/tries")" = 2 ]
  [ "${output#*trying once more}" != "$output" ]
  [ "${output#*agmsg daemon start: running}" != "$output" ]
  [ "${output#*did not start after the update}" = "$output" ]
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "agmsg_install_restart_daemon: a start that is never ready is tried twice and then recorded down with the recovery command" {
  local fns fake="$FAKE_HOME/fake-skill-never"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT, set_by TEXT); INSERT INTO daemon_intent VALUES('on',2,'enable'); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  _guarded_start_stub "$fake" timeout timeout
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$(cat "$fake/tries")" = 2 ]
  [ "${output#*agmsgd did not start after the update; run:}" != "$output" ]
}

@test "agmsg_install_restart_daemon: a stop made while the first start waited is not undone, and the failure is still recorded" {
  local fns fake="$FAKE_HOME/fake-skill-stopped-between"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT, set_by TEXT); INSERT INTO daemon_intent VALUES('on',4,'enable'); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  _guarded_start_stub "$fake" timeout ok "UPDATE daemon_intent SET desired='off', op_gen=op_gen+1, set_by='stop';"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$(cat "$fake/tries")" = 1 ]
  [ "$(sqlite3 "$fake/run/install.db" "SELECT desired FROM daemon_intent;")" = off ]
  [ "${output#*not trying again}" != "$output" ]
  [ "${output#*agmsgd did not start after the update; run:}" != "$output" ]
}

@test "agmsg_install_restart_daemon: another start made while the first waited is not repeated over" {
  local fns fake="$FAKE_HOME/fake-skill-started-between"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT, set_by TEXT); INSERT INTO daemon_intent VALUES('on',6,'enable'); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  _guarded_start_stub "$fake" timeout ok "UPDATE daemon_intent SET op_gen=op_gen+1, set_by='start:other.9';"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$(cat "$fake/tries")" = 1 ]
  [ "${output#*not trying again}" != "$output" ]
}

@test "agmsg_install_restart_daemon: a permanent failure (no usable Node) is NOT retried" {
  local fns fake="$FAKE_HOME/fake-skill2"
  mkdir -p "$fake/run" "$fake/scripts"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',3); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
tries_file="$fake/tries"
n=0
[ -f "\$tries_file" ] && n="\$(cat "\$tries_file")"
n=\$((n + 1))
printf '%s\n' "\$n" > "\$tries_file"
echo "agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite), so agmsgd cannot start. Nothing was changed." >&2
exit 1
EOF
  chmod +x "$fake/scripts/daemon.sh"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$(cat "$fake/tries")" = 1 ]
}

@test "agmsg_install_restart_daemon: a guarded skip (desired/op_gen changed while waiting) exits 0 but is NOT treated as confirmed running, so an existing down_notice is left in place" {
  local fns fake="$FAKE_HOME/fake-skill3"
  mkdir -p "$fake/run" "$fake/scripts/lib"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',9); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  cp "$REPO_ROOT/scripts/lib/down-notice.sh" "$fake/scripts/lib/down-notice.sh"
  ( . "$fake/scripts/lib/down-notice.sh" && down_notice_set agmsgd down stale stale )
  [ -f "$fake/run/down/agmsgd.json" ]
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
# cmd_start's own guarded-skip path (scripts/daemon.sh): desired/op_gen
# moved on between this read and the guarded UPDATE, so it exits 0
# having started nothing.
echo "agmsg daemon start: agmsgd was turned off or changed while waiting; left as it is now"
exit 0
EOF
  chmod +x "$fake/scripts/daemon.sh"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ -f "$fake/run/down/agmsgd.json" ]
}

# An agmsgd that ran while the intent was not on (no row, or an empty value) is stopped by the update
# and has to come back with it (the row exists with desired NULL, as the schema makes it); only an explicit off keeps it down. The stub daemon.sh records its argv.
_stopped_by_update_fixture() {   # <dir> <owner state> <intent insert sql, or empty>
  local fake="$1"
  mkdir -p "$fake/run" "$fake/scripts/lib"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); CREATE TABLE daemon_owner(state TEXT, socket TEXT, executor_pid INT); INSERT INTO daemon_owner VALUES('$2','',99999999); ${3:-INSERT INTO daemon_intent VALUES(NULL,0);}"
  cp "$REPO_ROOT/scripts/lib/down-notice.sh" "$fake/scripts/lib/down-notice.sh"
}
_stopped_by_update_daemon_stub() {   # <dir> <exit code>
  {
    echo '#!/usr/bin/env bash'
    echo "printf '%s\\n' \"\$*\" >>\"$1/argv-log\""
    if [ "$2" = 0 ]; then echo 'echo "agmsg daemon start: running"'; else echo 'echo "agmsg daemon start: no usable Node found" >&2'; fi
    echo "exit $2"
  } > "$1/scripts/daemon.sh"
  chmod +x "$1/scripts/daemon.sh"
}

@test "update restart: an agmsgd that was running with an empty intent is stopped by the update and started again, without the op_gen guard" {
  local fns fake="$FAKE_HOME/sbu1"
  _stopped_by_update_fixture "$fake" ready
  _stopped_by_update_daemon_stub "$fake" 0
  fns="$(_install_fns)"
  ( sleep 0.5; sqlite3 "$fake/run/install.db" "UPDATE daemon_owner SET state='none'" ) & bgpid=$!
  run bash -c 'set -u; source "$1"; agmsg_install_stop_daemon "$2" && agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$bgpid"
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd stopped before the update" <<<"$output"
  grep -Fq "agmsgd was running before the update; starting the updated version" <<<"$output"
  [ "$(cat "$fake/argv-log")" = "start --unless-off-at-op-gen 0" ]
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "update restart: a second stop call in the same update (the state move calls it first) does not forget that agmsgd was stopped" {
  local fns fake="$FAKE_HOME/sbu1b"
  _stopped_by_update_fixture "$fake" ready
  _stopped_by_update_daemon_stub "$fake" 0
  fns="$(_install_fns)"
  run bash -c 'set -u; source "$1"; AGMSG_DAEMON_STOPPED_BY_UPDATE=0; agmsg_install_stop_daemon "$2"; sqlite3 "$2/run/install.db" "UPDATE daemon_owner SET state='"'"'none'"'"'"; agmsg_install_stop_daemon "$2"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ "$(cat "$fake/argv-log")" = "start --unless-off-at-op-gen 0" ]
}

@test "update restart: an agmsgd turned off stays off, whether it was running when the update began or not" {
  local fns fake="$FAKE_HOME/sbu2"
  fns="$(_install_fns)"
  # not running, intent off: never stopped, never started
  _stopped_by_update_fixture "$fake" none "INSERT INTO daemon_intent VALUES('off',4);"
  _stopped_by_update_daemon_stub "$fake" 0
  run bash -c 'set -u; source "$1"; agmsg_install_stop_daemon "$2" && agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ ! -f "$fake/argv-log" ]
  # running when the update began, intent already off: stopped by the update, still not started
  fake="$FAKE_HOME/sbu2b"
  _stopped_by_update_fixture "$fake" ready "INSERT INTO daemon_intent VALUES('off',4);"
  _stopped_by_update_daemon_stub "$fake" 0
  ( sleep 0.5; sqlite3 "$fake/run/install.db" "UPDATE daemon_owner SET state='none'" ) & bgpid=$!
  run bash -c 'set -u; source "$1"; agmsg_install_stop_daemon "$2" && agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$bgpid"
  [ "$status" -eq 0 ]
  [ ! -f "$fake/argv-log" ]
}

@test "update restart: the lock-contention retry of that start carries the same condition (a stop between the two attempts is then not undone)" {
  local fns fake="$FAKE_HOME/sbu3"
  _stopped_by_update_fixture "$fake" ready
  cat > "$fake/scripts/daemon.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$fake/argv-log"
if [ "\$(wc -l < "$fake/argv-log" | tr -d ' ')" = 1 ]; then
  echo "agmsg daemon: could not acquire the install operation lock (another agmsg install or daemon command holds it). Nothing was changed; try again in a moment." >&2
  exit 1
fi
echo "agmsg daemon start: agmsgd was turned off or changed while waiting; left as it is now"
exit 0
STUB
  chmod +x "$fake/scripts/daemon.sh"
  fns="$(_install_fns)"
  ( sleep 0.5; sqlite3 "$fake/run/install.db" "UPDATE daemon_owner SET state='none'" ) & bgpid=$!
  run bash -c 'set -u; source "$1"; agmsg_install_stop_daemon "$2" && agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$bgpid"
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$fake/argv-log")" = 2 ]
  [ "$(sort -u "$fake/argv-log")" = "start --unless-off-at-op-gen 0" ]
  # the second attempt was skipped by the daemon: nothing recorded as failed
  [ ! -f "$fake/run/down/agmsgd.json" ]
}

@test "update restart: a failed start of an agmsgd the update stopped prints the one command and records the down notice" {
  local fns fake="$FAKE_HOME/sbu4 with space"
  _stopped_by_update_fixture "$fake" ready
  _stopped_by_update_daemon_stub "$fake" 1
  fns="$(_install_fns)"
  ( sleep 0.5; sqlite3 "$fake/run/install.db" "UPDATE daemon_owner SET state='none'" ) & bgpid=$!
  run bash -c 'set -u; source "$1"; agmsg_install_stop_daemon "$2" && agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  wait "$bgpid"
  [ "$status" -eq 0 ]
  grep -Fq "agmsgd did not start after the update; run: bash " <<<"$output"
  grep -Fq 'sbu4\ with\ space/scripts/agmsg' <<<"$output"
  [ "$(grep -c . "$fake/argv-log")" = 1 ]
  [ -f "$fake/run/down/agmsgd.json" ]
}

@test "agmsg_install_restart_daemon: a recovery command for an install path containing a space tokenizes and resolves correctly (review round 3)" {
  local fns fake="$FAKE_HOME/side install"
  mkdir -p "$fake/run" "$fake/scripts/lib"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',5); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  cp "$REPO_ROOT/scripts/lib/down-notice.sh" "$fake/scripts/lib/down-notice.sh"
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
echo "agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite), so agmsgd cannot start. Nothing was changed." >&2
exit 1
EOF
  chmod +x "$fake/scripts/daemon.sh"
  # An owned mock standing in for the real scripts/agmsg wrapper -- never a
  # real install -- so the persisted recovery command can actually be run
  # and its tokenization checked, not just inspected as text.
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$#:$*" >> "%s/agmsg-argv-log"\n' "$fake" > "$fake/scripts/agmsg"
  chmod +x "$fake/scripts/agmsg"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ -f "$fake/run/down/agmsgd.json" ]
  local recovery
  recovery="$(( . "$fake/scripts/lib/down-notice.sh" && down_notice_list ) | awk -F'\t' '{print $5}')"
  # Quoted (single quotes), not the bare path -- a bare path with a space
  # is not a valid command to eval at all (the point of this test).
  [ "$recovery" = "'$fake/scripts/agmsg' daemon start" ]
  eval "$recovery"
  [ "$(cat "$fake/agmsg-argv-log")" = "2:daemon start" ]
}

@test "agmsg_install_restart_daemon: a recovery command for an install path containing an apostrophe tokenizes and resolves correctly" {
  # Same setup as the space-path case above, but for the install-path
  # character down_notice_set's own sanitizer used to corrupt by destroying
  # the backslash a single-quote escape needs (#1929's regression test
  # through this caller).
  local fns fake="$FAKE_HOME/side's install"
  mkdir -p "$fake/run" "$fake/scripts/lib"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',5); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  cp "$REPO_ROOT/scripts/lib/down-notice.sh" "$fake/scripts/lib/down-notice.sh"
  fns="$(_install_fns)"
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
echo "agmsg daemon start: no usable Node found (need >= 22.13.0 with node:sqlite), so agmsgd cannot start. Nothing was changed." >&2
exit 1
EOF
  chmod +x "$fake/scripts/daemon.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$#:$*" >> "%s/agmsg-argv-log"\n' "$fake" > "$fake/scripts/agmsg"
  chmod +x "$fake/scripts/agmsg"
  run bash -c 'set -u; source "$1"; agmsg_install_restart_daemon "$2"' _ "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ -f "$fake/run/down/agmsgd.json" ]
  local recovery
  recovery="$(( . "$fake/scripts/lib/down-notice.sh" && down_notice_list ) | awk -F'\t' '{print $5}')"
  eval "$recovery"
  [ "$(cat "$fake/agmsg-argv-log")" = "2:daemon start" ]
}

# #1941/#1928 regression: install.sh's own top-level `. "$SCRIPT_DIR/scripts/
# lib/down-notice.sh"` (added by #1928, line ~36, ABOVE the "# --- Defaults
# ---" marker `_install_fns` cuts at) sets down-notice.sh's include guard and
# resolves its root to wherever THIS sourcing happens to run from. The two
# tests above only ever exercise agmsg_install_restart_daemon's FAILURE
# branch (down_notice_set) -- this one targets its SUCCESS branch
# (down_notice_clear) instead, the one the apostrophe/space tests above
# cannot reach because their fake daemon.sh always fails. Caught directly
# (not via real daemon.sh, so a real Node/nvm resolution on the test machine
# can never mask it the way it masked the end-to-end install/update tests
# in a review): a `( . "$fake/..." )` re-source inherits that guard
# like any other variable, so without AGMSG_DOWN_NOTICE_ROOT the clear would
# silently act on the WRONG root (wherever $fns was sourced from, never
# `$fake`) instead of returning an error -- this must be caught by checking
# the RIGHT root was touched, not just that the call did not fail.
@test "agmsg_install_restart_daemon: a successful restart clears THIS install's own down_notice, not the sourcing root's" {
  local fns fake="$FAKE_HOME/fake-skill-clear" wrong_root="$FAKE_HOME/wrong-root"
  mkdir -p "$fake/run" "$fake/scripts/lib"
  sqlite3 "$fake/run/install.db" "CREATE TABLE daemon_intent(desired TEXT, op_gen INT); INSERT INTO daemon_intent VALUES('on',5); CREATE TABLE daemon_owner(state TEXT); INSERT INTO daemon_owner VALUES('none');"
  cp "$REPO_ROOT/scripts/lib/down-notice.sh" "$fake/scripts/lib/down-notice.sh"
  # A pre-existing down_notice, as if an earlier restart attempt had failed.
  ( . "$fake/scripts/lib/down-notice.sh" && down_notice_set agmsgd down stale stale )
  [ -f "$fake/run/down/agmsgd.json" ]
  fns="$(_install_fns)"
  # The wrong root THIS SPECIFIC invocation shape resolves to (measured):
  # `bash -c '...' _ "$fns" "$fake"` makes $0 literally "_", so
  # install.sh's own top-level `$SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"`
  # (dirname of "_" is ".") resolves to the CALLER's CWD -- not $fake, not
  # $REPO_ROOT by necessity, just whatever directory the call happens to run
  # from. Pinned here to a disposable fixture under $FAKE_HOME (own,
  # per-test, torn down by this file's own setup/teardown (FAKE_HOME is a
  # fresh mktemp per test, removed in teardown) whether this
  # test passes or fails) rather than the real checkout (review: an earlier
  # version used $REPO_ROOT itself, outside any fixture, cleaned up only
  # after every assertion -- a real leak on an early failure, and not
  # atomic against a concurrent run). A full copy of scripts/lib, not just
  # down-notice.sh: the extracted function text ALSO top-level-sources every
  # other scripts/lib/*.sh install.sh normally sources first, all resolved
  # against this same wrong root, and a missing one would abort the whole
  # call before ever reaching agmsg_install_restart_daemon.
  mkdir -p "$wrong_root/scripts"
  cp -R "$REPO_ROOT/scripts/lib" "$wrong_root/scripts/lib"
  # A sentinel down_notice, sourced first (review): down_notice_clear cannot
  # CREATE a file, so an absent-elsewhere check alone (the only assertion
  # the first version of this test had) proves nothing about whether the
  # wrong root was written to -- a present sentinel that survives proves it
  # was not.
  ( . "$wrong_root/scripts/lib/down-notice.sh" && down_notice_set agmsgd down unrelated unrelated )
  [ -f "$wrong_root/run/down/agmsgd.json" ]
  # A stub daemon.sh that always reports a successful start, unconditionally
  # -- real Node resolution (nvm, AGMSG_CODEX_NODE, ...) plays no part here,
  # so this result cannot be an accident of what happens to be on this
  # machine's PATH.
  cat > "$fake/scripts/daemon.sh" <<EOF
#!/usr/bin/env bash
echo "agmsg daemon start: running"
exit 0
EOF
  chmod +x "$fake/scripts/daemon.sh"
  run bash -c 'cd "$1" && set -u && source "$2" && agmsg_install_restart_daemon "$3"' _ "$wrong_root" "$fns" "$fake"
  [ "$status" -eq 0 ]
  [ ! -f "$fake/run/down/agmsgd.json" ]
  # The wrong-root sentinel must survive, untouched -- the positive half of
  # the claim an absence-only check could never make.
  [ -f "$wrong_root/run/down/agmsgd.json" ]
  grep -q unrelated "$wrong_root/run/down/agmsgd.json"
}

# Opens a sqlite3 connection on $1 that holds an EXCLUSIVE transaction until
# the caller writes COMMIT to fd 9, and reads its confirmation from fd 8.
# The holder is registered with teardown's owned-pid mechanism before any
# assertion can end the test.
#
# Bash 4+ feeds sqlite3 through a coprocess, like install-op-lock.sh. On
# Windows, sqlite3.exe connected to a Git Bash mkfifo pair behaves as if
# interactive: it prints its version banner first and holds its output back,
# so the "held" line never arrives within the read timeout. Anonymous pipes
# do not have that problem. Bash 3.2 has no coproc and keeps the fifo pair,
# under $2 (inside $FAKE_HOME so teardown removes it). Windows also ends the
# line with CR, which is stripped before the comparison.
_hold_exclusive_sqlite() {
  local db="$1" fifodir="$2" holder_pid read_fd write_fd line
  if [ "${BASH_VERSINFO[0]:-3}" -ge 4 ]; then
    eval 'coproc HELD_SQLITE { exec sqlite3 "$db" 2>&1; }'
    holder_pid="$HELD_SQLITE_PID"
    _agmsg_watch_pid "$holder_pid" "sqlite3 $db"
    read_fd="${HELD_SQLITE[0]}"; write_fd="${HELD_SQLITE[1]}"
    # Plain descriptors, so the releaser subshell in the caller inherits them.
    eval "exec 8<&${read_fd} 9>&${write_fd}"
    # Close the coprocess's own copies so 8/9 are the only ones: closing 9
    # then really ends sqlite3's stdin, as it does for the fifo.
    eval "exec ${read_fd}<&- ${write_fd}>&-"
  else
    mkdir -p "$fifodir"
    mkfifo "$fifodir/in" "$fifodir/out"
    sqlite3 "$db" < "$fifodir/in" > "$fifodir/out" 2>&1 &
    holder_pid=$!
    _agmsg_watch_pid "$holder_pid" "sqlite3 $db"
    exec 9> "$fifodir/in"
    exec 8< "$fifodir/out"
  fi
  printf '.timeout 1000\nBEGIN EXCLUSIVE;\nSELECT '"'"'held'"'"';\n' >&9
  IFS= read -r -t 5 -u 8 line
  line="${line%$'\r'}"
  [ "$line" = held ]
}

# A CI-only (never reproduced locally) failure measured this week (bats #24,
# 11-21 macOS run 44850365985, 11-23 ubuntu job 137494736304): "install.db:
# reading the install id failed (sqlite3 rc=5)" right as install --update
# started, immediately behind that same test's own prior sqlite3 write to
# install.db. agmsg_install_db_ensure_meta's CREATE TABLE/SELECT/INSERT ran
# with the default busy_timeout=0 -- the same race
# agmsg_install_db_apply_schema below already guards against (see its own
# comment), just missed here. Proven directly here, the same way: a
# background writer holds an EXCLUSIVE transaction on the (not yet
# bootstrapped) db file for longer than sqlite3's default busy_timeout but
# well inside the 5000ms this function now asks for, and the call still
# succeeds once that writer lets go. Remove the `.timeout 5000` from
# agmsg_install_db_ensure_meta's CREATE TABLE call and this goes red with
# exactly the measured "reading the install id failed (sqlite3 rc=5)" line.
@test "agmsg_install_db_ensure_meta: tolerates a brief exclusive hold instead of failing immediately (flaky bats #24)" {
  local lib="$REPO_ROOT/scripts/lib" db="$FAKE_HOME/install-meta.db"
  # A real held EXCLUSIVE lock on the db file BEFORE it has ever been
  # bootstrapped by ensure_meta itself -- this races ensure_meta's own
  # first statement (CREATE TABLE IF NOT EXISTS), not a later read against
  # an already-populated db.
  _hold_exclusive_sqlite "$db" "$FAKE_HOME/meta-lock-fifos"
  ( sleep 0.5; printf 'COMMIT;\n' >&9 2>/dev/null || true ) &
  local releaser_pid=$!
  run bash -c 'source "$1/sqlite-output.sh"; source "$1/install-db.sh"; agmsg_install_db_ensure_meta "$2"' _ "$lib" "$db"
  wait "$releaser_pid" 2>/dev/null || true
  exec 9>&- 8<&-
  [ "$status" -eq 0 ]
  [ -n "$output" ]
  [ "$(sqlite3 "$db" "SELECT count(*) FROM meta;")" = 1 ]
  [ "$(sqlite3 "$db" "SELECT install_id FROM meta;")" = "$output" ]
}

# A CI-only (never reproduced locally) failure measured on #1904: a schema
# apply right after a prior test's real agmsgd stop occasionally failed with
# "could not apply the daemon schema to install.db" -- `cmd_stop` confirms
# install.db's own row says the daemon is gone before returning, not that
# the OS process has actually released its own sqlite3 connection, so a
# caller right behind it can still race that close. Every other sqlite3 call
# against install.db in this codebase already carries a `.timeout`
# (daemon-state.sh, daemon-seats.sh, install.sh's own reads, ...); this
# function was the one write path that did not. Proven directly here, not by
# trying to reproduce the exact agmsgd-shutdown race: a background writer
# holds an EXCLUSIVE transaction on the schema's own db file for longer than
# sqlite3's default busy_timeout (0, i.e. fail immediately) but well inside
# the 5000ms this function now asks for, and the call still succeeds once
# that writer lets go.
@test "agmsg_install_db_apply_schema: tolerates a brief exclusive hold instead of failing immediately" {
  local lib="$REPO_ROOT/scripts/lib" db="$FAKE_HOME/install.db" schema="$REPO_ROOT/scripts/daemon/schema.sql"
  # The real bootstrap, not a hand-rolled meta table: schema.sql expects
  # columns (schema_version among them) a minimal stand-in would not have,
  # which fails for an unrelated reason (a genuine schema mismatch) that
  # looks identical to this test's own subject from the outside -- confirmed
  # by reproducing it directly while developing this case.
  bash -c 'source "$1/sqlite-output.sh"; source "$1/install-db.sh"; agmsg_install_db_ensure_meta "$2"' _ "$lib" "$db" >/dev/null
  # A real held EXCLUSIVE lock, not a fake one -- a plain heredoc/pipe into
  # sqlite3 hits EOF and ends the transaction as soon as it is written, so
  # this needs a held-open connection, the pattern install-op-lock.sh uses
  # for the same reason (sqlite3 only holds the lock for as long as its stdin
  # stays open). See _hold_exclusive_sqlite.
  _hold_exclusive_sqlite "$db" "$FAKE_HOME/lock-fifos"
  # Released well inside this function's own 5000ms timeout, from a second
  # process so the release genuinely overlaps the foreground call below
  # rather than happening before it starts. Bounded and self-terminating
  # either way (one sleep, one write, exit) even if an assertion below ends
  # the test before the `wait` for it is reached -- nothing here needs
  # teardown's help to not linger.
  ( sleep 0.5; printf 'COMMIT;\n' >&9 2>/dev/null || true ) &
  local releaser_pid=$!
  run bash -c 'source "$1/sqlite-output.sh"; source "$1/install-db.sh"; agmsg_install_db_apply_schema "$2" "$3"' _ "$lib" "$db" "$schema"
  wait "$releaser_pid" 2>/dev/null || true
  exec 9>&- 8<&-
  [ "$status" -eq 0 ]
  # The schema genuinely applied, not just "did not error": daemon_intent's
  # own always-exactly-one-row seed (schema.sql) is present.
  [ "$(sqlite3 "$db" "SELECT count(*) FROM daemon_intent;")" = 1 ]
}

@test "install: ships an executable uninstall.sh so npx/curl installs have one to run later" {
  # setup.sh's temp checkout is deleted right after install, so a copy inside
  # the skill dir is the only uninstaller npx/curl-installed users ever have.
  _restore_install
  [ -x "$SK/uninstall.sh" ]
  diff "$REPO_ROOT/uninstall.sh" "$SK/uninstall.sh"
}

@test "install: --update refreshes uninstall.sh even if it went missing" {
  _restore_install
  rm -f "$SK/uninstall.sh"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -x "$SK/uninstall.sh" ]
}

# #1249: scripts/drivers/terminals/{herdr,plain,tmux}/SKILL.md were renamed to
# README.md so a directory-scanning skill loader (e.g. codex's) stops
# mistaking each for its own standalone skill missing YAML frontmatter. `cp
# -R` never deletes a file absent from the source tree, so an install made
# before this rename would keep the stale SKILL.md forever without an
# explicit cleanup on --update.
@test "install --update: removes a pre-rename drivers/terminals/{herdr,plain,tmux}/SKILL.md, leaving only README.md" {
  _restore_install
  for d in herdr plain tmux; do
    cp "$SK/scripts/drivers/terminals/$d/README.md" "$SK/scripts/drivers/terminals/$d/SKILL.md"
  done
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  for d in herdr plain tmux; do
    [ ! -f "$SK/scripts/drivers/terminals/$d/SKILL.md" ]
    [ -s "$SK/scripts/drivers/terminals/$d/README.md" ]
  done
}

# Review (#1249): the cleanup must name the three built-in dirs individually,
# not glob scripts/drivers/terminals/*/SKILL.md -- nothing about that path is
# exclusive to agmsg's own drivers, so a user can drop a custom driver
# directory straight under scripts/drivers/terminals/ (not only through the
# sanctioned AGMSG_PLUGIN_DIRS mechanism), and a glob-based cleanup would
# delete a SKILL.md this install does not own.
@test "install --update: does NOT touch a user-added driver's own SKILL.md under drivers/terminals/" {
  _restore_install
  mkdir -p "$SK/scripts/drivers/terminals/mycustom"
  echo "user's own driver doc" > "$SK/scripts/drivers/terminals/mycustom/SKILL.md"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$SK/scripts/drivers/terminals/mycustom/SKILL.md" ]
  [ "$(cat "$SK/scripts/drivers/terminals/mycustom/SKILL.md")" = "user's own driver doc" ]
}

@test "install: --update --cmd updates the named skill even when a backup skill exists" {
  _restore_install
  local backup="$FAKE_HOME/.agents/skills/agmsg.backup-keep"
  mkdir -p "$backup/scripts" "$backup/templates" "$backup/db" "$backup/agents"
  touch "$backup/.agmsg"
  echo "backup sentinel" > "$backup/SKILL.md"

  run env HOME="$FAKE_HOME" AGMSG_FORCE_WINDOWS=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -Fq "Updating agmsg..."
  refute grep -Fq "Updating agmsg.backup-keep" <<<"$output"
  [ ! -f "$FAKE_HOME/.agents/agmsg.ps1" ]
  [ ! -f "$FAKE_HOME/.agents/agmsg.backup-keep.ps1" ]
  grep -q "backup sentinel" "$backup/SKILL.md"
}

@test "install: --update with no --cmd refuses to guess between two real installs (#599)" {
  _restore_install
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-second
  # Distinct per-install sentinels, not just each install's VERSION (which is
  # the same source-derived string for both and would not distinguish "one of
  # them got silently updated" from "neither did" -- review of #659).
  echo "agmsg sentinel" > "$FAKE_HOME/.agents/skills/agmsg/SKILL.md"
  echo "agmsg-second sentinel" > "$FAKE_HOME/.agents/skills/agmsg-second/SKILL.md"

  run env HOME="$FAKE_HOME" AGMSG_FORCE_WINDOWS=1 bash "$REPO_ROOT/install.sh" --update
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -Fq "Several agmsg installs found"
  printf '%s\n' "$output" | grep -Fq "agmsg"
  printf '%s\n' "$output" | grep -Fq "agmsg-second"
  # Neither install was touched -- this is a refusal, not a guess.
  grep -q "agmsg sentinel" "$FAKE_HOME/.agents/skills/agmsg/SKILL.md"
  grep -q "agmsg-second sentinel" "$FAKE_HOME/.agents/skills/agmsg-second/SKILL.md"
}

@test "install: --update with no --cmd treats a leftover backup-shaped directory as another candidate, not a silent exclusion (#599)" {
  # No code in this repo creates a ".bak-"-named directory -- that name is a
  # human backup convention, not something install.sh generates. A pattern
  # narrow enough to exclude it is therefore also narrow enough to still
  # exclude nothing on a real machine, while remaining broad enough to
  # collide with a legitimately chosen --cmd name (--cmd has no reserved-name
  # validation: "agmsg.bak-tool" installs today with no error). Two rounds of
  # narrowing hit that same collision from the #659 review; the fix is to
  # not special-case names at all. A directory that still carries the .agmsg
  # marker is just another candidate, and more than one candidate is exactly
  # the ambiguity this fix already refuses to guess through.
  _restore_install
  local leftover="$FAKE_HOME/.agents/skills/agmsg.bak-20260731"
  mkdir -p "$leftover/scripts" "$leftover/templates" "$leftover/db" "$leftover/agents"
  touch "$leftover/.agmsg"
  echo "leftover sentinel" > "$leftover/SKILL.md"
  echo "agmsg sentinel" > "$FAKE_HOME/.agents/skills/agmsg/SKILL.md"

  run env HOME="$FAKE_HOME" AGMSG_FORCE_WINDOWS=1 bash "$REPO_ROOT/install.sh" --update
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -Fq "Several agmsg installs found"
  printf '%s\n' "$output" | grep -Fq "agmsg"
  printf '%s\n' "$output" | grep -Fq "agmsg.bak-20260731"
  grep -q "agmsg sentinel" "$FAKE_HOME/.agents/skills/agmsg/SKILL.md"
  grep -q "leftover sentinel" "$leftover/SKILL.md"
}

@test "install: Claude Code command file gates actas/drop's fresh Monitor on delivery mode (#280)" {
  # actas/drop used to invoke a fresh Monitor unconditionally, ignoring
  # mode=off/turn (#280) — this is prompt-instruction text, not executable
  # code, so a content assertion is the regression coverage available: both
  # sections must carry the same delivery-mode gate the normal entry flow
  # already has (line ~90 in the template). The Claude Code command file is
  # only installed when ~/.claude exists (install.sh), separate from the
  # shared codex-typed $SK/SKILL.md.
  #
  # The substring shape checked here changed under #687 (review round 3):
  # the old prose "Only if the project's delivery mode is monitor or both"
  # became a per-mode bullet list (mode: monitor/both starts Monitor; every
  # other mode -- turn, off (no hooks), off (unrecognized) -- leaves it
  # stopped, some of them now with a required user-facing message). The
  # #280 regression this guards -- Monitor invoked unconditionally -- is
  # still what's being checked; only the literal wording moved.
  mkdir -p "$FAKE_HOME/.claude"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  local cmd_file="$FAKE_HOME/.claude/commands/agmsg.md"
  [ -f "$cmd_file" ]
  local actas_block drop_block
  actas_block="$(sed -n '/If argument starts with "actas"/,/If argument starts with "drop"/p' "$cmd_file")"
  drop_block="$(sed -n '/If argument starts with "drop"/,/If argument starts with "spawn"/p' "$cmd_file")"
  [[ "$actas_block" == *"mode: monitor"*"mode: both"* ]]
  [[ "$actas_block" == *"delivery.sh status"* ]]
  [[ "$drop_block" == *"mode: monitor"*"mode: both"* ]]
  [[ "$drop_block" == *"delivery.sh status"* ]]
}

@test "install: --update warns to re-register delivery hooks (#133)" {
  _restore_install
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  # Surface the silent-delivery-loss footgun: an upgrade can drop a project's
  # SessionStart/Stop hook, so the user is told to re-run delivery.sh set.
  [[ "$output" =~ "delivery.sh set" ]]
  [[ "$output" =~ "#133" ]]
}

# #963: a running sync engine either keeps executing the code it already
# loaded (the write below never touches an in-memory process) or crashes
# reading a half-written driver file mid-write -- either way it does not come
# back on its own. Drives this through the real installer, not a unit-level
# call, since the bug is specifically about what --update does around the
# write. AGMSG_NODE + the ps fixture below stand in for a real Node/server so
# the engine reaches readiness deterministically and in-process, the same
# technique test_remote_status_liveness.bats uses; entirely within
# FAKE_HOME, so this never touches a real installed engine.
@test "install --update: replaces a running sync engine with one on the new code (#963)" {
  _restore_install
  # A new install runs the sync engines under agmsgd; this is the standalone path,
  # chosen on purpose so the update does not start agmsgd for a hand-over.
  printf 'standalone\n' > "$SK/run/sync-mode"
  : > "$SK/run/sync-mode-chosen"
  bash "$SK/scripts/join.sh" testteam alice claude-code /tmp/install-963-proj

  local cfg="$SK/teams/testteam/config.json" escaped updated
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'https://remote.example',
      'server_instance_id', '018f0000-0000-7000-8000-000000000001',
      'remote_team_id', '018f0000-0000-7000-8000-000000000002',
      'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('none')),
      'connected_at', '2026-07-30T00:00:00Z',
      'disconnected_at', null
    ));")"
  printf '%s\n' "$updated" > "$cfg"
  mkdir -p "$SK/run"

  local fake_node="$SK/fake-node" fake_bin="$SK/fake-node-bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi' \
    'case "${1:-}" in *remote-sync.mjs) ;; *) exit 1 ;; esac' \
    'echo "{\"event\":\"capabilities\",\"startup_nonce\":\"${AGMSG_SYNC_START_NONCE:-}\"}"' \
    'trap "exit 0" TERM INT' \
    'while :; do sleep 1; done' > "$fake_node"
  chmod +x "$fake_node"
  mkdir -p "$fake_bin"
  # Answers only "-p <any pid> -o args=" -- with a fixed, matching cmdline for
  # any pid asked about, since the engine's real pid is not known until after
  # each start. Anything else goes to the real ps.
  printf '%s\n' '#!/usr/bin/env bash' \
    'args=0' \
    'case " $* " in *" -o args= "*) args=1 ;; esac' \
    '[ "$args" = 1 ] || exec /bin/ps "$@"' \
    "printf '%s\\n' 'bash $SK/scripts/internal/remote-sync.mjs run --team testteam'" > "$fake_bin/ps"
  chmod +x "$fake_bin/ps"

  local engine_signature="$SK/scripts/internal/remote-sync.mjs run --team testteam"

  run env PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" bash "$SK/scripts/remote.sh" sync start testteam
  # Captured and registered with teardown BEFORE the assertion below, not
  # after: `run` itself cannot fail the test, but the `[ ]` that reads its
  # status can end it right here, and a pid read only after that point is
  # never watched -- an engine this call actually started then outlives the
  # test with nothing left to stop it (leaked on this machine, found and
  # killed by hand; #963 review).
  local old_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && old_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$old_pid" "$engine_signature"
  [ "$status" -eq 0 ]
  kill -0 "$old_pid"

  run env HOME="$FAKE_HOME" PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  # Same reason as above: whatever the pidfile names now -- the restarted
  # engine on success, or the old one still if the restart step never ran --
  # is registered before the status assertion that follows can end the test.
  local new_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && new_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$new_pid" "$engine_signature"
  [ "$status" -eq 0 ]

  # No engine from before the update remains.
  sleep 1
  run kill -0 "$old_pid"
  [ "$status" -ne 0 ]

  # The engine process now running executes the new install's code: a fresh
  # pid, alive, and reported running by the (also just-updated) status command.
  [ "$new_pid" != "$old_pid" ]
  kill -0 "$new_pid"
  run env PATH="$fake_bin:$PATH" bash "$SK/scripts/remote.sh" status testteam
  [ "$status" -eq 0 ]
  [[ "$output" == *"connected (engine running, pid $new_pid)"* ]]
}

# --- an update hands a standalone install over to agmsgd by itself ---------------------------
#
# The hand-over is the one `remote.sh sync mode agmsgd` does. An update runs it once agmsgd has
# been restarted, says so on one line, and never fails the update when it cannot finish.
# AGMSG_TEST_DAEMON_HEALTH stands in for a live agmsgd (the same override the hand-over's own
# tests use), so no daemon is started here.

_connect_team_for_handover() {   # <team> <agent> <project> <remote-team-id>
  local team="$1" cfg escaped updated
  bash "$SK/scripts/join.sh" "$team" "$2" claude-code "$3"
  cfg="$SK/teams/$team/config.json"
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'https://remote.example',
      'server_instance_id', '018f0000-0000-7000-8000-000000000001',
      'remote_team_id', '$4',
      'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('none')),
      'connected_at', '2026-07-30T00:00:00Z',
      'disconnected_at', null
    ));")"
  printf '%s\n' "$updated" > "$cfg"
}

_connect_testteam_for_handover() {
  _restore_install
  _connect_team_for_handover testteam alice /tmp/install-handover-proj 018f0000-0000-7000-8000-000000000002
}

@test "install --update: an install in standalone mode is handed over to agmsgd, with one line saying so" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
  [ "$(printf '%s\n' "$output" | grep -c 'sync mode: agmsgd\.')" -eq 1 ]
  grep -Fq 'Going back:' <<<"$output"
  grep -Fq 'sync mode standalone' <<<"$output"
  [ -f "$SK/run/sync-handover/testteam.json" ]
}

@test "install --update: when agmsgd is not running the update still completes and says what is left" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=stopped bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
  grep -Fq 'Update complete' <<<"$output"
  grep -Fq 'sync mode stays standalone for now' <<<"$output"
  grep -Fq 'What is left:' <<<"$output"
  grep -Fq 'sync mode agmsgd' <<<"$output"
}

@test "install --update: a systemd unit the user wrote is not disabled or stopped, and the update names that team" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  printf '%s\n' '#!/bin/sh' \
    "echo \"\$@\" >> \"$SK/systemctl.log\"" \
    'case "$*" in' \
    "  *show*) printf 'LoadState=loaded\\nActiveState=inactive\\nSubState=dead\\nMainPID=0\\n' ;;" \
    '  *is-enabled*|*is-active*) exit 0 ;;' \
    'esac' > "$SK/fake-systemctl"
  chmod +x "$SK/fake-systemctl"
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  # The unit was not running: it is not started or changed, and the line says agmsgd runs the team.
  grep -Fq 'testteam: your own systemd unit agmsg-remote-sync-testteam.service is not running and is left as it is; agmsgd runs this team now' <<<"$output"
  refute grep -Fq 'stays under your own systemd unit' <<<"$output"
  refute grep -Eq 'disable|stop|restart|start|enable' "$SK/systemctl.log"
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
}

# A fake systemctl for a user unit of testteam. $1: the engine script the unit runs, or with $3 the
# whole argv; $2: what `restart` does (ok, or fail). Active before the update and after a restart;
# every call is logged.
_fake_active_unit() {
  local exec_path="$1" restart="${2:-ok}" argv="${3:-/usr/bin/node $1 run --team testteam}"
  printf '%s\n' '#!/bin/sh' \
    "echo \"\$@\" >> \"$SK/systemctl.log\"" \
    'case "$*" in' \
    "  *list-units*) printf 'agmsg-remote-sync-testteam.service loaded active running agmsg sync\\n' ;;" \
    "  *ExecStart*) printf 'ExecStart={ path=/usr/bin/node ; argv[]=$argv ; }\\n' ;;" \
    "  *ActiveState*) printf 'ActiveState=active\\n' ;;" \
    "  *show*) printf 'LoadState=loaded\\nActiveState=active\\nSubState=running\\nMainPID=0\\n' ;;" \
    "  *restart*) [ '$restart' = ok ] || exit 1 ;;" \
    'esac' > "$SK/fake-systemctl"
  chmod +x "$SK/fake-systemctl"
}

@test "install --update: a user unit that was running before the update is started again, unchanged, before the hand-over" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  _fake_active_unit "$SK/scripts/internal/remote-sync.mjs"
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fxq -- '--user restart agmsg-remote-sync-testteam.service' "$SK/systemctl.log"
  refute grep -Eq -- '(^| )(disable|enable|stop|start|edit)( |$)' "$SK/systemctl.log"
  grep -Fq 'testteam: your systemd unit agmsg-remote-sync-testteam.service runs its sync engine again on the updated code (started again, not changed)' <<<"$output"
  grep -Fq 'testteam: stays under your own systemd unit agmsg-remote-sync-testteam.service (not touched)' <<<"$output"
  # The restart comes before the hand-over reads the unit's state.
  restart_line="$(grep -n -- '--user restart' "$SK/systemctl.log" | head -n 1 | cut -d: -f1)"
  last_show="$(grep -n -- 'show agmsg-remote-sync-testteam.service -p LoadState' "$SK/systemctl.log" | tail -n 1 | cut -d: -f1)"
  [ "$restart_line" -lt "$last_show" ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
}

@test "install --update: a unit of another install's team of the same name is not restarted" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  _fake_active_unit "/elsewhere/agmsg-other/scripts/internal/remote-sync.mjs"
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  refute grep -Fq 'restart' "$SK/systemctl.log"
  refute grep -Fq 'runs its sync engine again' <<<"$output"
}

@test "install --update: a unit that only mentions this install's path or passes it as data, runs another team or a nested install, is not restarted; remote-sync.sh with --team= is" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  for argv in "/usr/bin/logger $SK/scripts/internal/remote-sync.mjs run --team testteam-old" \
              "/usr/bin/node $SK/scripts/internal/remote-sync.mjs run --team testteam2" \
              "/usr/bin/env SKILL_DIR=$SK/scripts/ /usr/bin/true" \
              "/usr/bin/node /x$SK/scripts/internal/remote-sync.mjs run --team testteam" \
              "/usr/bin/printf %s $SK/scripts/remote-sync.sh run --team testteam" \
              "/bin/bash $SK/scripts/remote-sync.sh status run --team testteam"; do
    : > "$SK/systemctl.log"
    _fake_active_unit "" ok "$argv"
    run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
    [ "$status" -eq 0 ]
    refute grep -Fq 'restart' "$SK/systemctl.log"
  done
  : > "$SK/systemctl.log"
  _fake_active_unit "" ok "/bin/bash $SK/scripts/remote-sync.sh run --team=testteam --interval 5"
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fxq -- '--user restart agmsg-remote-sync-testteam.service' "$SK/systemctl.log"
}

@test "install --update: a systemctl that cannot reach a user bus (a container, an SSH session) does not stop the update" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  printf '%s\n' '#!/bin/sh' "echo \"\$@\" >> \"$SK/systemctl.log\"" \
    'echo "Failed to connect to bus: No medium found" >&2' 'exit 1' > "$SK/fake-systemctl"
  chmod +x "$SK/fake-systemctl"
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq 'Update complete' <<<"$output"
  grep -Fq -- '--user list-units' "$SK/systemctl.log"
  refute grep -Fq 'restart' "$SK/systemctl.log"
  refute grep -Fq 'could not be reached' <<<"$output"
  refute grep -Fq 'not touched' <<<"$output"
}

@test "install --update: with this install's unit file and no answer from systemctl --user, the update completes and says it could not reach the unit" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  printf '%s\n' '#!/bin/sh' "echo \"\$@\" >> \"$SK/systemctl.log\"" \
    'echo "Failed to connect to bus: No medium found" >&2' 'exit 1' > "$SK/fake-systemctl"
  chmod +x "$SK/fake-systemctl"
  mkdir -p "$FAKE_HOME/.config/systemd/user"
  printf '[Service]\nExecStart=/usr/bin/node %%h/%s/scripts/internal/remote-sync.mjs run --team testteam\n' "${SK#"$FAKE_HOME"/}" \
    > "$FAKE_HOME/.config/systemd/user/agmsg-remote-sync-testteam.service"
  # a unit of another team, or one that does not run this install's engine, is not named
  printf '[Service]\nExecStart=/usr/bin/node /elsewhere/scripts/internal/remote-sync.mjs run --team other\n' \
    > "$FAKE_HOME/.config/systemd/user/agmsg-remote-sync-other.service"
  # CI runners export XDG_CONFIG_HOME, which systemd and the installer read first
  run env HOME="$FAKE_HOME" XDG_CONFIG_HOME="$FAKE_HOME/.config" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq 'Update complete' <<<"$output"
  [ "$(printf '%s\n' "$output" | grep -c 'could not be reached from this shell')" -eq 1 ]
  grep -Fq 'testteam: your systemd unit agmsg-remote-sync-testteam.service could not be reached from this shell (systemctl --user did not answer), so it was not started again; agmsgd takes this team (after up to a minute if the unit is enabled).' <<<"$output"
  grep -Fq 'sync mode standalone && systemctl --user restart agmsg-remote-sync-testteam.service' <<<"$output"
  refute grep -Fq 'not touched' <<<"$output"
  refute grep -Fq 'restart agmsg' "$SK/systemctl.log"
}

@test "install --update: a running user unit that cannot be started again is said, and the update completes" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  _fake_active_unit "$SK/scripts/internal/remote-sync.mjs" fail
  run env HOME="$FAKE_HOME" AGMSG_SYSTEMCTL="$SK/fake-systemctl" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq 'testteam: your systemd unit agmsg-remote-sync-testteam.service was running before the update and could not be started again' <<<"$output"
  grep -Fq 'Update complete' <<<"$output"
}

@test "install --update: an agmsgd that was never turned on is started for the hand-over, which then finishes" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  printf '#!/usr/bin/env bash\n: > "%s/started"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/start.sh"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready AGMSG_TEST_DAEMON_START="$BATS_TEST_TMPDIR/start.sh" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/started" ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
  [ "$(printf '%s\n' "$output" | grep -c 'sync mode: agmsgd\.')" -eq 1 ]
  # The mode the update ends with is the only mode line: no "standalone" just before "agmsgd".
  refute grep -Fq 'sync mode: standalone' <<<"$output"
}

@test "install --update: when the hand-over started an agmsgd that was never on, the line says so" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  # The stand-in start turns the intent on, as a real start does.
  printf '#!/usr/bin/env bash\nsqlite3 "%s/run/install.db" "UPDATE daemon_intent SET desired = '"'"'on'"'"';"\n' "$SK" > "$BATS_TEST_TMPDIR/start.sh"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready AGMSG_TEST_DAEMON_START="$BATS_TEST_TMPDIR/start.sh" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq 'agmsgd was not running, so the update started it (not registered to start at login; opening a session starts it again)' <<<"$output"
  # The pointer to turn agmsgd on is for an agmsgd that is off: not printed once the update started it.
  refute grep -Fq 'Turn it on with:' <<<"$output"
}

@test "install --update: an agmsgd turned off on purpose is not started, and the install stays standalone with one line" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  sqlite3 "$SK/run/install.db" "UPDATE daemon_intent SET desired = 'off';"
  printf '#!/usr/bin/env bash\n: > "%s/started"\n' "$BATS_TEST_TMPDIR" > "$BATS_TEST_TMPDIR/start.sh"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready AGMSG_TEST_DAEMON_START="$BATS_TEST_TMPDIR/start.sh" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ ! -f "$BATS_TEST_TMPDIR/started" ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
  [ "$(printf '%s\n' "$output" | grep -c 'turned off on purpose')" -eq 1 ]
}

@test "install --update: a standalone chosen on purpose stays, and the line says how to change it" {
  _connect_testteam_for_handover
  run env HOME="$FAKE_HOME" bash "$SK/scripts/remote.sh" sync mode standalone
  [ "$status" -eq 0 ]
  [ -f "$SK/run/sync-mode-chosen" ]
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
  grep -Fq 'kept: you chose it' <<<"$output"
  grep -Fq 'sync mode agmsgd' <<<"$output"
  refute grep -Fq 'Going back:' <<<"$output"
}

@test "remote.sh sync mode agmsgd ends an earlier explicit standalone, so the next update does not keep it" {
  _connect_testteam_for_handover
  run env HOME="$FAKE_HOME" bash "$SK/scripts/remote.sh" sync mode standalone
  [ -f "$SK/run/sync-mode-chosen" ]
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$SK/scripts/remote.sh" sync mode agmsgd
  [ "$status" -eq 0 ]
  [ ! -f "$SK/run/sync-mode-chosen" ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
}

@test "install --update: a hand-over that fails part way leaves every team synced and says the state of each" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  # a second connected team (it sorts last) whose hand-over record cannot be written: it fails after
  # the first team has already been stopped and recorded
  _connect_team_for_handover zteam bob /tmp/install-handover-proj2 018f0000-0000-7000-8000-000000000003

  local fake_node="$SK/fake-node" fake_bin="$SK/fake-node-bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi' \
    'case "${1:-}" in *remote-sync.mjs) ;; *) exit 1 ;; esac' \
    'echo "{\"event\":\"capabilities\",\"startup_nonce\":\"${AGMSG_SYNC_START_NONCE:-}\"}"' \
    'trap "exit 0" TERM INT' \
    'while :; do sleep 1; done' > "$fake_node"
  chmod +x "$fake_node"
  mkdir -p "$fake_bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'args=0' \
    'case " $* " in *" -o args= "*) args=1 ;; esac' \
    '[ "$args" = 1 ] || exec /bin/ps "$@"' \
    "printf '%s\\n' 'bash $SK/scripts/internal/remote-sync.mjs run --team testteam'" > "$fake_bin/ps"
  chmod +x "$fake_bin/ps"
  # a mv that refuses to write one team's hand-over record and is the real mv for everything else
  printf '%s\n' '#!/usr/bin/env bash' \
    'for last; do :; done' \
    'case "$last" in */sync-handover/zteam.json) exit 1 ;; esac' \
    "exec $(command -v mv) \"\$@\"" > "$fake_bin/mv"
  chmod +x "$fake_bin/mv"
  local engine_signature="$SK/scripts/internal/remote-sync.mjs run --team testteam"

  run env PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" bash "$SK/scripts/remote.sh" sync start testteam
  local old_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && old_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$old_pid" "$engine_signature"
  [ "$status" -eq 0 ]

  run env HOME="$FAKE_HOME" PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" AGMSG_TEST_DAEMON_HEALTH=ready \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  local new_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && new_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$new_pid" "$engine_signature"
  [ "$status" -eq 0 ]
  # the hand-over did stop testteam's engine (it was recorded) and failed on otherteam ...
  [ -f "$SK/run/sync-handover/testteam.json" ]
  # ... and testteam, standalone again, is no longer recorded as handed over
  grep -Fq '"state":"reverted"' "$SK/run/sync-handover/testteam.json"
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
  grep -Fq 'the hand-over to agmsgd did not finish' <<<"$output"
  # ... so the update started testteam's engine again and said so, rather than leaving it without sync
  grep -Fq 'testteam: its sync engine is running (standalone)' <<<"$output"
  [ -f "$SK/run/remote-sync.testteam.pid" ]
  kill -0 "$(cat "$SK/run/remote-sync.testteam.pid")"
  refute grep -Fq 'keep running until then' <<<"$output"
}

@test "remote.sh sync mode agmsgd by hand: a team that fails leaves every team synced, as an update does" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  _connect_team_for_handover zteam bob /tmp/install-handover-proj2 018f0000-0000-7000-8000-000000000003
  local fake_node="$SK/fake-node" fake_bin="$SK/fake-node-bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi' \
    'case "${1:-}" in *remote-sync.mjs) ;; *) exit 1 ;; esac' \
    'echo "{\"event\":\"capabilities\",\"startup_nonce\":\"${AGMSG_SYNC_START_NONCE:-}\"}"' \
    'trap "exit 0" TERM INT' \
    'while :; do sleep 1; done' > "$fake_node"
  chmod +x "$fake_node"
  mkdir -p "$fake_bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'args=0' \
    'case " $* " in *" -o args= "*) args=1 ;; esac' \
    '[ "$args" = 1 ] || exec /bin/ps "$@"' \
    "printf '%s\\n' 'bash $SK/scripts/internal/remote-sync.mjs run --team testteam'" > "$fake_bin/ps"
  chmod +x "$fake_bin/ps"
  # a mv that refuses to write one team's hand-over record and is the real mv for everything else
  printf '%s\n' '#!/usr/bin/env bash' \
    'for last; do :; done' \
    'case "$last" in */sync-handover/zteam.json) exit 1 ;; esac' \
    "exec $(command -v mv) \"\$@\"" > "$fake_bin/mv"
  chmod +x "$fake_bin/mv"
  local engine_signature="$SK/scripts/internal/remote-sync.mjs run --team testteam"

  run env PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" bash "$SK/scripts/remote.sh" sync start testteam
  local old_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && old_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$old_pid" "$engine_signature"
  [ "$status" -eq 0 ]

  run env PATH="$fake_bin:$PATH" AGMSG_NODE="$fake_node" AGMSG_TEST_DAEMON_HEALTH=ready bash "$SK/scripts/remote.sh" sync mode agmsgd
  local new_pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && new_pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$new_pid" "$engine_signature"
  [ "$status" -ne 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
  grep -Fq 'testteam: its sync engine is running (standalone)' <<<"$output"
  kill -0 "$(cat "$SK/run/remote-sync.testteam.pid")"
}

@test "remote.sh sync mode standalone says so when the choice could not be recorded, and does not promise it is kept" {
  _connect_testteam_for_handover
  # a directory where the marker file would go, so the write fails
  mkdir "$SK/run/sync-mode-chosen"
  run env HOME="$FAKE_HOME" bash "$SK/scripts/remote.sh" sync mode standalone
  [ "$status" -ne 0 ]
  grep -Fq 'the choice could not be recorded' <<<"$output"
  grep -Fq 'would hand this install over to agmsgd again' <<<"$output"
  [ "$(head -n 1 "$SK/run/sync-mode")" = standalone ]
}

@test "remote.sh sync mode agmsgd says so when the earlier explicit-standalone record cannot be removed" {
  _connect_testteam_for_handover
  # a non-empty directory where the marker is expected: rm -f cannot remove it
  mkdir -p "$SK/run/sync-mode-chosen/inside"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$SK/scripts/remote.sh" sync mode agmsgd
  [ "$status" -ne 0 ]
  grep -Fq 'could not be removed' <<<"$output"
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
}

@test "install --update: a hand-over that finished but could not remove the old explicit-standalone record reports agmsgd, and puts nothing back" {
  _connect_testteam_for_handover
  printf 'standalone\n' > "$SK/run/sync-mode"
  # not a file, so the update does not read it as a choice to keep, and rm -f cannot remove it
  mkdir -p "$SK/run/sync-mode-chosen/inside"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
  grep -Fq 'The hand-over finished' <<<"$output"
  grep -Fq 'could not be removed' <<<"$output"
  refute grep -Fq 'stays standalone' <<<"$output"
  refute grep -Fq 'its sync engine is running (standalone)' <<<"$output"
}

@test "install --update: an install already on agmsgd is left alone, with no hand-over line" {
  _connect_testteam_for_handover
  printf 'agmsgd\n' > "$SK/run/sync-mode"
  run env HOME="$FAKE_HOME" AGMSG_TEST_DAEMON_HEALTH=ready bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/sync-mode")" = agmsgd ]
  refute grep -Fq 'Going back:' <<<"$output"
  refute grep -Fq 'stays standalone for now' <<<"$output"
}

# 1.9.3 refused every age-v1 team on an internet http:// address and its engine
# stopped for good. An update to a version that accepts that address again
# starts such an engine by itself; nobody who was syncing has to type anything.
# Same fake node and ps as the #963 test above; entirely within FAKE_HOME.
_resume_fixture() {  # $1 = last fatal message
  _restore_install
  # The standalone path, as in the #963 test: a new install runs the sync
  # engines under agmsgd, and this is about the engine the update starts itself.
  printf 'standalone\n' > "$SK/run/sync-mode"
  : > "$SK/run/sync-mode-chosen"
  bash "$SK/scripts/join.sh" testteam alice claude-code /tmp/install-resume-proj
  local cfg="$SK/teams/testteam/config.json" escaped updated
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'http://agmsg.example:8787',
      'cipher_profile', 'age-v1',
      'server_instance_id', '018f0000-0000-7000-8000-000000000001',
      'remote_team_id', '018f0000-0000-7000-8000-000000000002',
      'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('age-v1')),
      'connected_at', '2026-07-30T00:00:00Z',
      'disconnected_at', null
    ));")"
  printf '%s\n' "$updated" > "$cfg"
  mkdir -p "$SK/run"
  # The engine this update resumes is one the install runs itself (standalone, chosen): under
  # sync mode agmsgd the resume is agmsgd's, which these tests do not start.
  printf 'standalone\n' > "$SK/run/sync-mode"; : > "$SK/run/sync-mode-chosen"
  printf '%s\n' '{"at":"2026-11-30T08:00:00.000Z","event":"engine.start"}' \
    "{\"at\":\"2026-11-30T08:00:01.000Z\",\"event\":\"fatal\",\"message\":\"$1\"}" \
    > "$SK/run/remote-sync.testteam.log"

  RESUME_NODE="$SK/fake-node"; RESUME_BIN="$SK/fake-node-bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "${1:-}" = "--version" ]; then echo v23.0.0; exit 0; fi' \
    'case "${1:-}" in *remote-sync.mjs) ;; *) exit 1 ;; esac' \
    'echo "{\"event\":\"capabilities\",\"startup_nonce\":\"${AGMSG_SYNC_START_NONCE:-}\"}"' \
    'trap "exit 0" TERM INT' \
    'while :; do sleep 1; done' > "$RESUME_NODE"
  chmod +x "$RESUME_NODE"
  mkdir -p "$RESUME_BIN"
  printf '%s\n' '#!/usr/bin/env bash' \
    'args=0' \
    'case " $* " in *" -o args= "*) args=1 ;; esac' \
    '[ "$args" = 1 ] || exec /bin/ps "$@"' \
    "printf '%s\\n' 'bash $SK/scripts/internal/remote-sync.mjs run --team testteam'" > "$RESUME_BIN/ps"
  chmod +x "$RESUME_BIN/ps"
}

@test "install --update: an age-v1 team that the previous version stopped for its http:// address is started again" {
  _resume_fixture 'connected team endpoint is refused: it must be https://, or http:// to a private IP address. Move the team with `remote.sh set-endpoint --endpoint <url> <team>`.'
  run env PATH="$RESUME_BIN:$PATH" bash "$SK/scripts/remote.sh" status testteam
  grep -qF 'last fatal: connected team endpoint is refused' <<<"$output"

  run env HOME="$FAKE_HOME" PATH="$RESUME_BIN:$PATH" AGMSG_NODE="$RESUME_NODE" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  local pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$pid" "$SK/scripts/internal/remote-sync.mjs run --team testteam"
  [ "$status" -eq 0 ]
  grep -qF "resuming the sync engine for 'testteam'" <<<"$output"
  [ -n "$pid" ]
  kill -0 "$pid"
  run env PATH="$RESUME_BIN:$PATH" bash "$SK/scripts/remote.sh" status testteam
  grep -qF "connected (engine running, pid $pid)" <<<"$output"
}

@test "install --update: the resume finds the team even when status keeps writing after the refusal line" {
  # The match must not depend on the reader closing early: `status | grep -q`
  # under pipefail let the writer die of SIGPIPE after the match and dropped
  # the team (review). The status of the install being updated is made to
  # write 128 KiB after the refusal line -- more than a pipe holds -- so a
  # reader that stops at the match would always lose it.
  _resume_fixture 'connected team endpoint is refused: it must be https://, or http:// to a private IP address. Move the team with `remote.sh set-endpoint --endpoint <url> <team>`.'
  mv "$SK/scripts/remote.sh" "$SK/scripts/remote-real.sh"
  printf '%s\n' '#!/usr/bin/env bash' \
    'set -e  # as remote.sh: a failed write ends it, whether by SIGPIPE or EPIPE' \
    'real="$(dirname "$0")/remote-real.sh"' \
    'if [ "${1:-}" = status ] && [ "${2:-}" = testteam ]; then' \
    '  echo called >> "$(dirname "$0")/../stub-called"' \
    '  bash "$real" "$@" || exit $?' \
    '  i=0; while [ "$i" -lt 2048 ]; do printf "%064d\n" "$i"; i=$((i + 1)); done' \
    '  exit 0' \
    'fi' \
    'exec bash "$real" "$@"' > "$SK/scripts/remote.sh"
  chmod +x "$SK/scripts/remote.sh"
  run env PATH="$RESUME_BIN:$PATH" bash "$SK/scripts/remote.sh" status testteam
  grep -qF 'last fatal: connected team endpoint is refused' <<<"$output"
  [ "$(printf '%s\n' "$output" | wc -l)" -gt 2048 ]

  run env HOME="$FAKE_HOME" PATH="$RESUME_BIN:$PATH" AGMSG_NODE="$RESUME_NODE" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  local pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$pid" "$SK/scripts/internal/remote-sync.mjs run --team testteam"
  [ "$status" -eq 0 ]
  # The long status was the one the installer read (once by this test above,
  # at least once by the installer).
  [ "$(grep -c called "$SK/stub-called")" -ge 2 ]
  grep -qF "resuming the sync engine for 'testteam'" <<<"$output"
  [ -n "$pid" ]
  kill -0 "$pid"
}

@test "install --update: an engine stopped for any other reason is left stopped" {
  _resume_fixture 'sync configuration does not match the connected team binding'
  run env HOME="$FAKE_HOME" PATH="$RESUME_BIN:$PATH" AGMSG_NODE="$RESUME_NODE" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  local pid=""
  [ -f "$SK/run/remote-sync.testteam.pid" ] && pid="$(cat "$SK/run/remote-sync.testteam.pid")"
  _agmsg_watch_pid "$pid" "$SK/scripts/internal/remote-sync.mjs run --team testteam"
  [ "$status" -eq 0 ]
  refute grep -qF 'resuming the sync engine' <<<"$output"
  if [ -n "$pid" ]; then
    run kill -0 "$pid"
    [ "$status" -ne 0 ]
  fi
}

# --- an update hands a standalone install over to agmsgd by itself ---------------------------
#
# The hand-over is the one `remote.sh sync mode agmsgd` does. An update runs it once agmsgd has
# been restarted, says so on one line, and never fails the update when it cannot finish.
# AGMSG_TEST_DAEMON_HEALTH stands in for a live agmsgd (the same override the hand-over's own
# tests use), so no daemon is started here.

_connect_team_for_handover() {   # <team> <agent> <project> <remote-team-id>
  local team="$1" cfg escaped updated
  bash "$SK/scripts/join.sh" "$team" "$2" claude-code "$3"
  cfg="$SK/teams/$team/config.json"
  escaped="$(sed "s/'/''/g" "$cfg")"
  updated="$(sqlite_mem "
    SELECT json_set('$escaped', '\$.remote_binding', json_object(
      'endpoint', 'https://remote.example',
      'server_instance_id', '018f0000-0000-7000-8000-000000000001',
      'remote_team_id', '$4',
      'protocol_version', 1,
      'capabilities', json_object('write_allowed_ciphers', json_array('none')),
      'connected_at', '2026-07-30T00:00:00Z',
      'disconnected_at', null
    ));")"
  printf '%s\n' "$updated" > "$cfg"
}

_connect_testteam_for_handover() {
  _restore_install
  _connect_team_for_handover testteam alice /tmp/install-handover-proj 018f0000-0000-7000-8000-000000000002
}

# A fresh install on a Claude Duet container restores the copy kept under
# /mnt/project-files (AGMSG_DUET_BACKUP_ROOT stands in for that mount here).
_duet_install_env() {   # <home>  (prints nothing; runs the fresh install)
  run env HOME="$1" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/mnt" AGMSG_DUET_SETUP_PATH="$BATS_TEST_TMPDIR/mnt/agmsg-setup.sh" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg
}

# A stand-in for npx: "npx -y agmsg@<v> install <args>" runs this checkout's install.sh <args>.
_duet_fake_npx() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat > "$BATS_TEST_TMPDIR/bin/npx" <<EOF
#!/usr/bin/env bash
echo "npx \$*" >> "$BATS_TEST_TMPDIR/npx-calls"
[ "\$1" = -y ] && shift
shift   # agmsg@<version>
[ "\$1" = install ] && shift
exec bash "$REPO_ROOT/install.sh" "\$@"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/npx"
}

_duet_assert_refresh_notice_count() {   # <expected count>
  local notice="  agent: run  bash $SK/scripts/host-setup.sh <team> <member>  once, with the team and member from the agmsg line in this project's CLAUDE.md, and do what it prints: it refreshes that line."
  [ "$(grep -Fxc "$notice" <<<"$output" || true)" -eq "$1" ]
}

@test "install on a Duet container: the setup script follows the installed version and is never moved to an older one" {
  mkdir -p "$BATS_TEST_TMPDIR/mnt"
  _duet_install_env "$FAKE_HOME"
  [ "$status" -eq 0 ]
  _duet_assert_refresh_notice_count 0
  local setup="$BATS_TEST_TMPDIR/mnt/agmsg-setup.sh" v
  v="$(cat "$REPO_ROOT/VERSION")"
  grep -Fq "if npx -y agmsg@$v install --terminal claude-code-remote" "$setup"
  grep -Fq "setup script at $setup installs agmsg $v" <<<"$output"
  # A script that already installs a newer agmsg is kept by an update.
  sed -i.bak "s/agmsg@$v /agmsg@99.0.0 /" "$setup"
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/mnt" \
    AGMSG_DUET_SETUP_PATH="$setup" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq 'if npx -y agmsg@99.0.0 install' "$setup"
  grep -Fq "setup script at $setup installs agmsg 99.0.0" <<<"$output"
  _duet_assert_refresh_notice_count 1
  # One from an older agmsg is raised to this one.
  sed -i.bak "s/agmsg@99.0.0 /agmsg@1.0.0 /" "$setup"
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/mnt" \
    AGMSG_DUET_SETUP_PATH="$setup" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -Fq "if npx -y agmsg@$v install" "$setup"
  _duet_assert_refresh_notice_count 1
}

@test "install on a Duet container: after a rebuild the per-turn line brings agmsg back from the mount and reads; a failed restore says so and runs nothing else" {
  local oldhome="$BATS_TEST_TMPDIR/old" setup="$BATS_TEST_TMPDIR/mnt/agmsg-setup.sh"
  mkdir -p "$oldhome" "$BATS_TEST_TMPDIR/mnt"
  _duet_install_env "$oldhome"
  [ "$status" -eq 0 ]
  local old="$oldhome/.agents/skills/agmsg"
  mkdir -p "$old/run/device"
  printf 'the-device-key\n' > "$old/run/device/age.key"
  run env HOME="$oldhome" SKILL_DIR="$old" bash "$old/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup "$BATS_TEST_TMPDIR/mnt"
  [ "$status" -eq 0 ]
  [ -f "$setup" ]
  # The rebuilt container: an empty HOME. The per-turn line's first part, as host-setup writes it.
  _duet_fake_npx
  local S="$SK/scripts"
  run env HOME="$FAKE_HOME" PATH="$BATS_TEST_TMPDIR/bin:$PATH" CLAUDE_CODE_REMOTE=1 \
    AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/mnt" AGMSG_DUET_SETUP_PATH="$setup" \
    bash -c "[ -f $S/agmsg ] || bash $setup --turn && { echo READ-RAN ; }"
  [ "$status" -eq 0 ]
  grep -Fq 'agmsg setup: installing agmsg' <<<"$output"
  grep -q 'restored this machine from the backup' <<<"$output"
  grep -Fq 'READ-RAN' <<<"$output"
  [ "$(cat "$SK/run/device/age.key")" = the-device-key ]
  # A restore that fails: the setup script says so, exits 1 with --turn, and the read does not run.
  rm -rf "$SK"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/npx"
  run env HOME="$FAKE_HOME" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
    bash -c "[ -f $S/agmsg ] || bash $setup --turn && { echo READ-RAN ; }"
  [ "$status" -eq 1 ]
  grep -Fq 'agmsg could not be installed and restored' <<<"$output"
  refute grep -Fq 'READ-RAN' <<<"$output"
  # As the environment's Setup script (no --turn) the same failure does not fail the environment.
  run env HOME="$FAKE_HOME" PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash "$setup"
  [ "$status" -eq 0 ]
}

@test "install on a Duet container: a fresh install with a backup under the mount restores it before anything else, keys included" {
  local oldhome="$BATS_TEST_TMPDIR/old"
  mkdir -p "$oldhome"
  _duet_install_env "$oldhome"
  [ "$status" -eq 0 ]
  local old="$oldhome/.agents/skills/agmsg"
  [ "$(head -n 1 "$old/run/install-terminal")" = claude-code-remote ]
  mkdir -p "$old/run/device"
  printf 'the-device-key\n' > "$old/run/device/age.key"
  run env HOME="$oldhome" SKILL_DIR="$old" bash "$old/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup "$BATS_TEST_TMPDIR/mnt"
  [ "$status" -eq 0 ]
  _duet_install_env "$FAKE_HOME"
  [ "$status" -eq 0 ]
  grep -q 'restored this machine from the backup' <<<"$output"
  [ "$(cat "$SK/run/device/age.key")" = the-device-key ]
  _duet_assert_refresh_notice_count 1
}

@test "install on a Duet container: a backup from a newer agmsg stops the install after it is whole, saying so; nothing is restored" {
  # The installed version must be a release number to be compared with the backup's. In a checkout
  # whose commit has no release tag reachable (a CI clone), git describe gives only a commit id, so
  # install from the VERSION file as a packaged install does.
  export GIT_DIR="$BATS_TEST_TMPDIR/no-git"
  local oldhome="$BATS_TEST_TMPDIR/old"
  mkdir -p "$oldhome"
  _duet_install_env "$oldhome"
  [ "$status" -eq 0 ]
  local old="$oldhome/.agents/skills/agmsg"
  mkdir -p "$old/run/device"
  printf 'the-device-key\n' > "$old/run/device/age.key"
  run env HOME="$oldhome" SKILL_DIR="$old" bash "$old/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup "$BATS_TEST_TMPDIR/mnt"
  [ "$status" -eq 0 ]
  sed 's/^agmsg_version=.*/agmsg_version=99.0.0/' "$BATS_TEST_TMPDIR/mnt/g1.manifest" > "$BATS_TEST_TMPDIR/mnt/g1.new"
  mv "$BATS_TEST_TMPDIR/mnt/g1.new" "$BATS_TEST_TMPDIR/mnt/g1.manifest"
  _duet_install_env "$FAKE_HOME"
  [ "$status" -eq 1 ]
  grep -q 'written by agmsg 99.0.0; install that version or newer' <<<"$output"
  _duet_assert_refresh_notice_count 0
  grep -q 'move that folder aside' <<<"$output"
  [ ! -e "$SK/run/device/age.key" ]
  [ -f "$SK/SKILL.md" ]
}

# The same, finding the backup by the locator folders under the mount (no --locator given).
_duet_backup_under_base() {   # <home-name> <key text>
  local h="$BATS_TEST_TMPDIR/$1"
  mkdir -p "$h"
  run env HOME="$h" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_ROOT="$BATS_TEST_TMPDIR/none" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  local sk="$h/.agents/skills/agmsg"
  mkdir -p "$sk/run/device"
  printf '%s\n' "$2" > "$sk/run/device/age.key"
  run env HOME="$h" SKILL_DIR="$sk" AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$sk/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup
  [ "$status" -eq 0 ]
}

@test "install on a Duet container: with no locator given, the one backup under the mount is restored; several are listed and none is restored, no new machine" {
  _duet_backup_under_base old1 key-of-one
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -q 'restored this machine from the backup' <<<"$output"
  [ "$(cat "$SK/run/device/age.key")" = key-of-one ]
  _duet_backup_under_base old2 key-of-two
  local second="$BATS_TEST_TMPDIR/second"
  mkdir -p "$second"
  run env HOME="$second" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 1 ]
  grep -q '2 backups of this install exist' <<<"$output"
  grep -q 'nothing was installed' <<<"$output"
  grep -q 'install --cmd agmsg --locator <id>' <<<"$output"
  grep -q 'newest generation: 20' <<<"$output"
  [ ! -e "$second/.agents/skills/agmsg" ]
}

@test "install on a Duet container: with no locator, a damaged backup is not mistaken for none: it is restored or refused, never a new machine" {
  _duet_backup_under_base old1 key-of-one
  local loc; loc="$(ls "$BATS_TEST_TMPDIR/base/agmsg")"
  printf 'garbage\n' > "$BATS_TEST_TMPDIR/base/agmsg/$loc/g1.manifest"
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 1 ]
  grep -q 'could not be restored' <<<"$output"
  _duet_assert_refresh_notice_count 0
  [ ! -e "$SK/run/device/age.key" ]
}

@test "install on a Duet container: with one backup that is only an archive, or only a manifest, the install stops saying it could not be restored" {
  local shape
  for shape in tgz-only manifest-only; do
    _duet_backup_under_base "old-$shape" key-of-one
    local base="$BATS_TEST_TMPDIR/base-$shape"
    local newest; newest="$(ls -t "$BATS_TEST_TMPDIR/base/agmsg" | head -n 1)"
    mkdir -p "$base/agmsg"
    cp -R "$BATS_TEST_TMPDIR/base/agmsg/$newest" "$base/agmsg/$newest"
    local loc="$newest"
    local dir="$base/agmsg/$loc"
    if [ "$shape" = tgz-only ]; then command rm -f "$dir/g1.manifest"; else command rm -f "$dir/g1.tgz"; fi
    local home="$BATS_TEST_TMPDIR/new-$shape"
    mkdir -p "$home"
    run env HOME="$home" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
      AGMSG_DUET_BACKUP_BASE="$base" bash "$REPO_ROOT/install.sh" --cmd agmsg
    [ "$status" -eq 1 ]
    grep -q 'could not be restored' <<<"$output"
    [ ! -e "$home/.agents/skills/agmsg/run/device/age.key" ]
  done
}

@test "install on a Duet container: a locator that matches no backup is refused with nothing installed; with no backup at all it is a normal first install" {
  _duet_backup_under_base old1 key-of-one
  local second="$BATS_TEST_TMPDIR/second"
  mkdir -p "$second"
  run env HOME="$second" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$REPO_ROOT/install.sh" --cmd agmsg --locator 0123456789abcdef
  [ "$status" -eq 1 ]
  grep -q 'no backup for locator 0123456789abcdef was found' <<<"$output"
  [ ! -e "$second/.agents/skills/agmsg" ]
  run env HOME="$second" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/base" bash "$REPO_ROOT/install.sh" --cmd agmsg --locator nothex
  [ "$status" -eq 1 ]
  grep -q 'must be the 16 hex characters' <<<"$output"
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 CLAUDE_CODE_SESSION_ID=01234567-89ab-4def-8123-456789abcdef \
    AGMSG_DUET_BACKUP_BASE="$BATS_TEST_TMPDIR/empty" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/device/age.key" ]
}

@test "install on a Duet container: a restore that could not finish leaves a marker, and the next run retries it" {
  local oldhome="$BATS_TEST_TMPDIR/old"
  mkdir -p "$oldhome"
  _duet_install_env "$oldhome"
  local old="$oldhome/.agents/skills/agmsg"
  mkdir -p "$old/run/device"
  printf 'the-device-key\n' > "$old/run/device/age.key"
  run env HOME="$oldhome" SKILL_DIR="$old" bash "$old/scripts/drivers/terminals/claude-code-remote/autobackup.sh" backup "$BATS_TEST_TMPDIR/mnt"
  [ "$status" -eq 0 ]
  cp "$BATS_TEST_TMPDIR/mnt/g1.tgz" "$BATS_TEST_TMPDIR/g1.good"
  head -c 60 "$BATS_TEST_TMPDIR/g1.good" > "$BATS_TEST_TMPDIR/mnt/g1.tgz"
  _duet_install_env "$FAKE_HOME"
  [ "$status" -eq 1 ]
  [ -e "$SK/run/duet-restore-incomplete" ]
  [ ! -e "$SK/run/device/age.key" ]
  cp "$BATS_TEST_TMPDIR/g1.good" "$BATS_TEST_TMPDIR/mnt/g1.tgz"
  _duet_install_env "$FAKE_HOME"
  [ "$status" -eq 0 ]
  [ "$(cat "$SK/run/device/age.key")" = the-device-key ]
  [ ! -e "$SK/run/duet-restore-incomplete" ]
}

# The dots marker: recorded at install from the start text (--terminal dots), read from
# run/install-terminal by both readers of drivers/env-markers.conf.
_markers_of() {   # <skill dir> -> "<bash reader>|<node reader>"
  local sk="$1" b n
  b="$(bash -c ". '$sk/scripts/lib/env-markers.sh'; agmsg_env_markers" | tr '\n' ',')"
  n="$(node -e "import('$sk/scripts/internal/device-token.mjs').then(m => console.log(m.envMarkers().join(',') + (m.envMarkers().length ? ',' : '')))")"
  printf '%s|%s\n' "$b" "$n"
}

@test "install --terminal dots: the terminal is recorded and both marker readers say dots; without the flag neither does" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
  [ "$(_markers_of "$SK")" = "dots,|dots," ]
  # a start text without the line: no record, no marker
  local plain="$BATS_TEST_TMPDIR/plain"
  mkdir -p "$plain"
  run env HOME="$plain" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ ! -e "$plain/.agents/skills/agmsg/run/install-terminal" ]
  [ "$(_markers_of "$plain/.agents/skills/agmsg")" = "|" ]
}

# The muse marker is named by two lines of drivers/env-markers.conf: the directory
# /opt/muse/skills, and the install's own record of the terminal. Either alone is
# enough, both name it once, and another host's record does not name it. The
# directory is pointed at a temporary path in the installed copy of the file, so
# a computer that really has /opt/muse does not change the outcome.
_muse_dir_is() {   # <skill dir> <path the muse dir line looks at>
  local conf="$1/scripts/drivers/env-markers.conf" line
  while IFS= read -r line; do
    case "$line" in "muse dir "*) printf 'muse dir %s\n' "$2" ;; *) printf '%s\n' "$line" ;; esac
  done < "$conf" > "$conf.tmp"
  mv "$conf.tmp" "$conf"
  grep -qxF "muse dir $2" "$conf"
}

@test "muse marker: the real file has both lines" {
  grep -qxF "muse dir /opt/muse/skills" "$REPO_ROOT/scripts/drivers/env-markers.conf"
  grep -qxF "muse record muse" "$REPO_ROOT/scripts/drivers/env-markers.conf"
}

@test "muse marker, both readers: directory only, record only, both (named once), neither, another host's record" {
  local here="$BATS_TEST_TMPDIR/musedir" gone="$BATS_TEST_TMPDIR/no-such-muse-dir"
  mkdir -p "$here"
  # directory only: an install with no record
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/install-terminal" ]
  _muse_dir_is "$SK" "$here"
  [ "$(_markers_of "$SK")" = "muse,|muse," ]
  # neither
  _muse_dir_is "$SK" "$gone"
  [ "$(_markers_of "$SK")" = "|" ]
  # record only: the update records the terminal, the directory is still absent
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update --terminal muse
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = muse ]
  [ "$(_markers_of "$SK")" = "muse,|muse," ]
  # both: the id is named once
  _muse_dir_is "$SK" "$here"
  [ "$(_markers_of "$SK")" = "muse,|muse," ]
  # another host's record: an install that says dots, the directory absent: muse is not named
  local other="$BATS_TEST_TMPDIR/otherhome"
  mkdir -p "$other"
  run env HOME="$other" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  _muse_dir_is "$other/.agents/skills/agmsg" "$gone"
  [ "$(_markers_of "$other/.agents/skills/agmsg")" = "dots,|dots," ]
}

# The record line for muse must not turn muse into a record-only host: its live signal still
# detects it on a fresh install, and a record of muse that was DETECTED (not named) is corrected
# when another host is live, as for any host with a live signal.
@test "muse: a fresh install with its live signal detects and records it (the record line does not skip the live check)" {
  run env HOME="$FAKE_HOME" JARVIS_HATCHLING_ID=1 bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -q "host: muse (detected, recorded now)" <<<"$output"
  [ "$(head -n 1 "$SK/run/install-terminal")" = muse ]
}

@test "muse: a detected record of muse is corrected when another host is live; one named with --terminal is kept" {
  run env HOME="$FAKE_HOME" JARVIS_HATCHLING_ID=1 bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = muse ]
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q "host: claude-code-remote (detected; was recorded as muse, record updated)" <<<"$output"
  [ "$(head -n 1 "$SK/run/install-terminal")" = claude-code-remote ]
  local named="$BATS_TEST_TMPDIR/namedhome"
  mkdir -p "$named"
  run env HOME="$named" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal muse
  [ "$status" -eq 0 ]
  run env HOME="$named" CLAUDE_CODE_REMOTE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q "host: muse (named with --terminal, kept), also matched: claude-code-remote" <<<"$output"
  [ "$(head -n 1 "$named/.agents/skills/agmsg/run/install-terminal")" = muse ]
}

@test "install --terminal dots: an update keeps the record; uninstall and a plain reinstall drop it; a reinstall with the flag records it again; a second install is its own" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
  [ "$(_markers_of "$SK")" = "dots,|dots," ]
  # two copies on one computer: the second one carries no record unless it was installed with the flag
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd side
  [ "$status" -eq 0 ]
  [ ! -e "$FAKE_HOME/.agents/skills/side/run/install-terminal" ]
  [ "$(_markers_of "$FAKE_HOME/.agents/skills/side")" = "|" ]
  run env HOME="$FAKE_HOME" bash "$SK/uninstall.sh" --yes
  [ "$status" -eq 0 ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/install-terminal" ]
  [ "$(_markers_of "$SK")" = "|" ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  [ "$(_markers_of "$SK")" = "dots,|dots," ]
}

@test "install --terminal dots: another host's live signal in the same run does not replace the named record" {
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  grep -q "host: dots (named with --terminal, kept), also matched: claude-code-remote" <<<"$output"
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
  run env HOME="$FAKE_HOME" CLAUDE_CODE_REMOTE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
}

@test "install --update --terminal dots: an install with no record gets it from the update, and both marker readers say dots" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/install-terminal" ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update --terminal dots
  [ "$status" -eq 0 ]
  grep -q "recorded 'dots' as this install's terminal" <<<"$output"
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
  [ "$(_markers_of "$SK")" = "dots,|dots," ]
}

@test "install --update --terminal: a name that is not a host terminal driver is said, and the record is unchanged" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal dots
  [ "$status" -eq 0 ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update --terminal tmux
  [ "$status" -eq 0 ]
  grep -q "could not record 'tmux'" <<<"$output"
  [ "$(head -n 1 "$SK/run/install-terminal")" = dots ]
}

@test "install --terminal: a name that is not a host terminal driver is said and not recorded" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal nonesuch
  [ "$status" -eq 0 ]
  grep -q "could not record 'nonesuch'" <<<"$output"
  [ ! -e "$SK/run/install-terminal" ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --terminal tmux
  grep -q "could not record 'tmux'" <<<"$output"
}

# #1387: reproduces the exact shape that leaked a real fake-node engine for
# days on a shared machine -- a pid reparented to init (nohup'd from a
# subshell that has already exited), so `wait "$pid"` cannot block on it and
# silently lies about the process being gone. This is the fixed mechanism
# itself, isolated from the rest of the #963 test above: a background process
# whose TERM trap deliberately takes a moment to run (0.3s) before exiting,
# so a caller that does not actually wait for it would still see it alive
# immediately afterward.
@test "_agmsg_kill_confirmed waits out a reparented process's TERM trap instead of trusting wait (#1387)" {
  local marker="$BATS_TEST_TMPDIR/reparented.pid"
  ( nohup bash -c '
      trap "sleep 0.3; exit 0" TERM INT
      echo "$$" > "'"$marker"'"
      while :; do sleep 1; done
    ' >/dev/null 2>&1 & )
  wait_for_file "$marker"
  local pid
  pid="$(cat "$marker")"
  kill -0 "$pid"   # sanity: it really is running before the call under test

  _agmsg_kill_confirmed "$pid"

  # No sleep, no retry here -- if _agmsg_kill_confirmed returned, the process
  # must already be gone. A version that only fires `kill` and trusts `wait`
  # would still see this process alive at this exact line (mutation-checked).
  run kill -0 "$pid"
  [ "$status" -ne 0 ]
}

@test "install: AGMSG_STORAGE_PATH override works against the installed skill" {
  _restore_install
  bash "$SK/scripts/join.sh" demo alice claude-code /tmp/install-override-projA
  bash "$SK/scripts/join.sh" demo bob   claude-code /tmp/install-override-projB
  local store="$FAKE_HOME/override-store"
  AGMSG_STORAGE_PATH="$store" bash "$SK/scripts/send.sh" demo alice bob "via override"
  [ -f "$store/messages.db" ]
  run bash -c "AGMSG_STORAGE_PATH='$store' bash '$SK/scripts/inbox.sh' demo bob"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "via override" ]]
}

# Regression: actas-claim.sh used to source lib/actas-lock.sh without first
# setting SKILL_DIR, which made `: "${SKILL_DIR:?...}"` fire and the script
# die in any fresh-shell invocation. bats tests passed because test_helper
# pre-exports SKILL_DIR. This guards against that whole class of bug for
# any directly-invoked script — invoke via `env -i` so nothing from the
# bats environment leaks into the child shell.
@test "install: actas-claim runs in a fresh shell with no inherited env" {
  _restore_install
  bash "$SK/scripts/join.sh" demo alice claude-code /tmp/install-projA

  run env -i PATH=/usr/bin:/bin:/usr/local/bin HOME="$FAKE_HOME" \
    bash "$SK/scripts/actas-claim.sh" /tmp/install-projA claude-code alice fresh-sid-1
  [ "$status" -eq 0 ]
  [[ "$output" =~ "status=ok" ]]
  [[ "$output" =~ "team=demo" ]]
}

# Regression: re-invoking Monitor for the same session_id used to leave the
# previous watch.sh running but invisible to every cleanup pathway (pidfile
# got overwritten). watch.sh now self-cleans the previous holder of its
# pidfile at startup. See #66.
wait_for_pidfile_pid() {
  local file="$1" expected="$2"
  local i actual
  for i in $(seq 1 30); do
    if [ -f "$file" ]; then
      actual="$(cat "$file")"
      [ "$actual" = "$expected" ] && return 0
    fi
    sleep 0.1
  done
  return 1
}

@test "install: drops a Copilot SKILL.md when ~/.copilot exists" {
  _restore_install --marker .copilot
  local copilot_skill="$FAKE_HOME/.copilot/skills/agmsg/SKILL.md"
  [ -f "$copilot_skill" ]
  # The Copilot SKILL.md must drive whoami with type=copilot, not codex,
  # otherwise Copilot sessions get mis-identified.
  grep -q "whoami.sh \"\$(pwd)\" copilot" "$copilot_skill"
  refute grep -q "whoami.sh \"\$(pwd)\" codex" "$copilot_skill"
  # Frontmatter has the substituted skill name.
  grep -q "^name: agmsg" "$copilot_skill"
}

@test "install: skips Copilot skill when ~/.copilot is absent" {
  _restore_install
  [ ! -d "$FAKE_HOME/.copilot" ]
}

@test "install --update: refreshes the Copilot skill if it was previously installed" {
  _restore_install --marker .copilot
  local copilot_skill="$FAKE_HOME/.copilot/skills/agmsg/SKILL.md"
  [ -f "$copilot_skill" ]
  # Mutate the file so we can verify --update overwrites.
  echo "tampered" > "$copilot_skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  refute grep -q "^tampered$" "$copilot_skill"
  grep -q "whoami.sh \"\$(pwd)\" copilot" "$copilot_skill"
}

# Regression for a Copilot review finding: --update used to gate the Copilot
# skill refresh on the SKILL.md already existing, which meant users who had
# installed agmsg before the Copilot integration landed could never gain the
# skill via the documented upgrade path. --update must install it for them.
@test "install --update: installs Copilot skill for upgraders without prior skill" {
  # First install without ~/.copilot, simulating a Copilot-less environment
  # at the time the user originally installed agmsg.
  _restore_install
  [ ! -d "$FAKE_HOME/.copilot/skills/agmsg" ]
  # User then installs Copilot CLI and runs --update.
  mkdir -p "$FAKE_HOME/.copilot"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$FAKE_HOME/.copilot/skills/agmsg/SKILL.md" ]
  grep -q "whoami.sh \"\$(pwd)\" copilot" "$FAKE_HOME/.copilot/skills/agmsg/SKILL.md"
}

@test "install: drops an OpenCode SKILL.md when ~/.config/opencode exists" {
  _restore_install --marker .config/opencode
  local opencode_skill="$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md"
  [ -f "$opencode_skill" ]
  # The OpenCode SKILL.md must drive whoami with type=opencode, not codex,
  # otherwise OpenCode sessions get mis-identified.
  grep -q "whoami.sh \"\$(pwd)\" opencode" "$opencode_skill"
  refute grep -q "whoami.sh \"\$(pwd)\" codex" "$opencode_skill"
  grep -q "^name: agmsg" "$opencode_skill"
}

@test "install: skips OpenCode skill when ~/.config/opencode is absent" {
  _restore_install
  [ ! -d "$FAKE_HOME/.config/opencode/skills/agmsg" ]
}

@test "install --update: refreshes the OpenCode skill if it was previously installed" {
  _restore_install --marker .config/opencode
  local opencode_skill="$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md"
  [ -f "$opencode_skill" ]
  echo "tampered" > "$opencode_skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  refute grep -q "^tampered$" "$opencode_skill"
  grep -q "whoami.sh \"\$(pwd)\" opencode" "$opencode_skill"
}

@test "install --update: installs OpenCode skill for upgraders without prior skill" {
  _restore_install
  [ ! -d "$FAKE_HOME/.config/opencode/skills/agmsg" ]
  mkdir -p "$FAKE_HOME/.config/opencode"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md" ]
  grep -q "whoami.sh \"\$(pwd)\" opencode" "$FAKE_HOME/.config/opencode/skills/agmsg/SKILL.md"
}

@test "install: no PowerShell launcher is shipped (dispatcher only)" {
  AGMSG_FORCE_WINDOWS=1 HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd msg

  [ ! -f "$FAKE_HOME/.agents/msg.ps1" ]
  [ ! -f "$FAKE_HOME/.agents/msg-run.sh" ]
  [ ! -f "$FAKE_HOME/.agents/bin/sqlite3" ]
  # The PowerShell port was removed; only the Bash dispatcher ships.
  [ ! -f "$FAKE_HOME/.agents/skills/msg/scripts/windows/agmsg.ps1" ]
  [ ! -f "$FAKE_HOME/.agents/skills/msg/scripts/windows/install-agmsg.ps1" ]
  [ -f "$FAKE_HOME/.agents/skills/msg/scripts/windows/dispatch.sh" ]
}

@test "install --update: removes legacy Windows runner and sqlite shim" {
  AGMSG_FORCE_WINDOWS=1 HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  echo "legacy runner" > "$FAKE_HOME/.agents/agmsg-run.sh"
  mkdir -p "$FAKE_HOME/.agents/bin"
  mkdir -p "$FAKE_HOME/.agents/run"
  cat > "$FAKE_HOME/.agents/bin/sqlite3" <<'SHIM'
#!/usr/bin/env bash
# sqlite3 compatibility shim for agmsg on native Windows / Git Bash.
exit 1
SHIM
  chmod +x "$FAKE_HOME/.agents/bin/sqlite3"
  echo "/usr/bin/sqlite3" > "$FAKE_HOME/.agents/run/sqlite3-shim.cache"
  cat > "$FAKE_HOME/.agents/agmsg.ps1" <<'PS1'
# PowerShell shortcut for agmsg on native Windows.
function agmsg {
    & 'C:\Users\example\.agents\skills\agmsg\scripts\windows\agmsg.ps1' @args
}
PS1

  AGMSG_FORCE_WINDOWS=1 HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update

  [ ! -f "$FAKE_HOME/.agents/agmsg.ps1" ]
  [ ! -f "$FAKE_HOME/.agents/agmsg-run.sh" ]
  [ ! -f "$FAKE_HOME/.agents/bin/sqlite3" ]
  [ ! -f "$FAKE_HOME/.agents/run/sqlite3-shim.cache" ]
}

@test "install: Windows dispatcher is shipped with the skill scripts" {
  AGMSG_FORCE_WINDOWS=1 HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  [ ! -f "$SK/scripts/windows/agmsg.ps1" ]
  [ ! -f "$SK/scripts/windows/install-agmsg.ps1" ]
  [ -f "$SK/scripts/windows/dispatch.sh" ]
  [ ! -f "$SK/scripts/windows/agmsg-run.sh" ]
  [ ! -f "$SK/scripts/windows/sqlite3-shim.sh" ]
}

@test "install reports the lock handshake stage and a bounded SQLite response" {
  local fake_bin="$FAKE_HOME/bin" banner expected
  mkdir -p "$fake_bin"
  banner="SQLite version $(printf '%100s' '' | tr ' ' X)"
  cat > "$fake_bin/sqlite3" <<'SH'
#!/usr/bin/env bash
if [ "${SQLITE_MODE:-}" = crlf-canary ]; then
  while IFS= read -r statement; do
    if [ "$statement" = "SELECT 'agmsg-lock-ok';" ]; then
      printf 'agmsg-lock-ok\r\n'
    fi
  done
  exit 0
fi
printf '%s\n' "${SQLITE_BANNER:-unexpected sqlite output}"
SH
  chmod +x "$fake_bin/sqlite3"

  run env HOME="$FAKE_HOME" PATH="$fake_bin:$PATH" SQLITE_BANNER="$banner" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -ne 0 ]
  printf -v expected '%q' "$banner"
  expected="${expected:0:80}"
  grep -Fq -- "could not take the install operation lock: unexpected lock confirmation from sqlite3: $expected" <<<"$output"
  [ "${#expected}" -eq 80 ]
  refute grep -Fq -- "another install/uninstall in progress?" <<<"$output"

  run env HOME="$FAKE_HOME" PATH="$fake_bin:$PATH" SQLITE_MODE=crlf-canary \
    bash -c 'source "$1"; agmsg_install_op_lock "$2" 1000 || exit 1; agmsg_install_op_confirm || exit 2; printf "lock acquired\\n"; agmsg_install_op_unlock' \
    _ "$REPO_ROOT/scripts/lib/install-op-lock.sh" "$FAKE_HOME/.install-op/lock.db"
  [ "$status" -eq 0 ]
  grep -Fq -- "lock acquired" <<<"$output"
}

@test "install SQLite readers batch pending fields, convert paths, and normalize CRLF" {
  local fake_bin="$FAKE_HOME/bin" record="$FAKE_HOME/record.json" manifest="$FAKE_HOME/manifest.json" calls="$FAKE_HOME/sqlite-calls"
  mkdir -p "$fake_bin"
  printf '{}\n' > "$record"
  printf '{"gen":1}\n' > "$manifest"
  cat > "$fake_bin/cygpath" <<'SH'
#!/usr/bin/env bash
printf 'C:/converted\n'
SH
  cat > "$fake_bin/sqlite3" <<'SH'
#!/usr/bin/env bash
query=
for arg do query="$arg"; done
printf 'call\n' >> "$SQLITE_CALLS"
case "$query" in
  *"readfile('/"*) printf 'SQLite received an unconverted path\n' >&2; exit 20 ;;
  *"readfile('C:/converted')"*'$.operation_id'*)
    printf '%s\r\n' \
      '3031323334353637383961626364656630313233343536373839616263646566:696e7374616c6c::433a2f636f6e766572746564:3132333435:78:696e5f70726f6772657373'
    ;;
  *"readfile('C:/converted')"*'$.gen'*) printf '7\r\n' ;;
  *"SELECT install_id FROM meta LIMIT 1;"*) printf 'install-id\r\n' ;;
  *"CREATE TABLE IF NOT EXISTS meta"*) exit 0 ;;
  *) printf 'unexpected SQL: %s\n' "$query" >&2; exit 21 ;;
esac
SH
  chmod +x "$fake_bin/cygpath" "$fake_bin/sqlite3"

  run env HOME="$FAKE_HOME" PATH="$fake_bin:$PATH" \
    SQLITE_CALLS="$calls" bash -c '
      lib="$1"
      . "$lib/install-op-lock.sh"
      . "$lib/install-db.sh"
      . "$lib/install-manifest.sh"
      agmsg_install_op_pending_validate "$2" || exit 10
      [ "$AGMSG_INSTALL_OP_PENDING_ID" = "0123456789abcdef0123456789abcdef" ] || exit 13
      [ "$AGMSG_INSTALL_OP_PENDING_KIND" = "install" ] || exit 14
      [ "$AGMSG_INSTALL_OP_PENDING_MODE" = "legacy" ] || exit 15
      [ "$AGMSG_INSTALL_OP_PENDING_PATH" = "C:/converted" ] || exit 16
      [ "$AGMSG_INSTALL_OP_PENDING_PID" = "12345" ] || exit 17
      [ "$AGMSG_INSTALL_OP_PENDING_STARTED" = "x" ] || exit 18
      [ "$AGMSG_INSTALL_OP_PENDING_STATE" = "in_progress" ] || exit 19
      [ "$(wc -l < "$SQLITE_CALLS" | tr -d " ")" = 1 ] || exit 20
      op_id="$AGMSG_INSTALL_OP_PENDING_ID"
      gen="$(_agmsg_install_manifest_read_gen "$3")" || exit 11
      install_id="$(agmsg_install_db_ensure_meta "$4")" || exit 12
      printf "%s|%s|%s\n" "$op_id" "$gen" "$install_id"
    ' _ "$REPO_ROOT/scripts/lib" "$record" "$manifest" "$FAKE_HOME/install.db"
  [ "$status" -eq 0 ]
  [ "$output" = '0123456789abcdef0123456789abcdef|7|install-id' ]
}

@test "plugin SKILL.md bootstrap: a fresh plugin install path can bootstrap ~/.agents/skills/agmsg" {
  # Simulate the post-plugin-install state: no ~/.agents/skills/agmsg yet, but
  # the plugin marketplace flow has populated the cache dir with a copy of the
  # repo. Then run the Step 0 bootstrap snippet FROM the repo-root SKILL.md and
  # assert the canonical install location exists.
  # Two cached versions, as after an upgrade: the real repo copy is the NEWER
  # one (1.10.0 -- a plain string sort would rank 1.9.0 above it), and the older
  # one holds an installer that must never run. The older folder is touched last,
  # so picking by modification time would choose it too.
  local cache="$FAKE_HOME/.claude/plugins/cache/fujibee-agmsg/agmsg"
  local plugin_dir="$cache/1.10.0"
  mkdir -p "$plugin_dir" "$cache/1.9.0"
  cp -R "$REPO_ROOT/." "$plugin_dir/"
  printf '#!/usr/bin/env bash\ntouch "%s/older-installer-ran"\nexit 1\n' "$FAKE_HOME" > "$cache/1.9.0/install.sh"
  touch "$cache/1.9.0/install.sh"
  [ ! -d "$SK" ]  # canonical agmsg location absent

  # The snippet is read out of the shipped file, not retyped here: a copy kept
  # in the test stayed green after the real step was deleted from SKILL.md
  # (#1286), which is what let a plugin install ship without any bootstrap.
  local snippet
  snippet="$(awk '/^## Step 0/ { in_step = 1; next }
                  in_step && /^## / { exit }
                  in_step && /^```bash$/ { in_fence = 1; next }
                  in_fence && /^```$/ { exit }
                  in_fence { print }' "$REPO_ROOT/SKILL.md")"
  [ -n "$snippet" ]

  HOME="$FAKE_HOME" bash -c "$snippet"

  [ ! -e "$FAKE_HOME/older-installer-ran" ]
  [ -d "$SK" ]
  [ -f "$SK/db/messages.db" ]
  [ -f "$SK/scripts/whoami.sh" ]
  # The substituted SKILL.md the installer drops should not still carry the
  # __SKILL_NAME__ placeholder (Codex / Gemini / Antigravity all read it).
  ! grep -q "__SKILL_NAME__" "$SK/SKILL.md"
}

# The template is scripts/skill-base.md, so placeholders are expected there. The
# renderer is the boundary that must remove them from every generated artifact
# -- and the repo-root SKILL.md is one of those artifacts: the plugin marketplace
# copies the repo tree verbatim and never runs the renderer (#1286), so the file
# has to be committed already rendered. Testing the renderer's temp output alone
# is what let an unrendered root file ship in 1.3.0.
@test "plugin SKILL.md: the repo-root file is rendered and matches a fresh render" {
  # No template placeholder or slot marker may survive in the shipped file...
  run grep -nE '__SKILL_NAME__|__AGENT_TYPE__|__CMD_PREFIX__|<!-- /?agmsg:slot' "$REPO_ROOT/SKILL.md"
  [ "$status" -eq 1 ]

  # ...and it must be exactly what the generator produces from the current
  # base + claude-code overlay, so editing either without regenerating fails.
  local fresh="$FAKE_HOME/plugin-SKILL.md"
  run bash "$REPO_ROOT/scripts/release/render-plugin-skill.sh" "$fresh"
  [ "$status" -eq 0 ]
  if ! diff -u "$REPO_ROOT/SKILL.md" "$fresh" >&2; then
    echo "The repo-root SKILL.md is stale (the Claude Code plugin ships it as-is)." >&2
    echo "Regenerate and commit it:  bash scripts/release/render-plugin-skill.sh" >&2
    return 1
  fi
}

@test "skill renderer substitutes every install-time placeholder" {
  local rendered="$FAKE_HOME/rendered-codex.md"
  run bash -c 'source "$1/scripts/lib/type-registry.sh"; source "$1/scripts/lib/skill-render.sh"; SCRIPT_DIR="$1" agmsg_render_skill codex agmsg "$2"' _ "$REPO_ROOT" "$rendered"
  [ "$status" -eq 0 ]
  ! grep -q "__SKILL_NAME__\|__AGENT_TYPE__\|__CMD_PREFIX__" "$rendered"
}

@test "skill renderer keeps terminal-driver guidance in every rendered artifact" {
  local type rendered required
  while IFS= read -r type; do
    rendered="$FAKE_HOME/$type-terminal-driver.md"
    run bash -c 'source "$1/scripts/lib/type-registry.sh"; source "$1/scripts/lib/skill-render.sh"; SCRIPT_DIR="$1" agmsg_render_skill "$2" agmsg "$3"' _ "$REPO_ROOT" "$type" "$rendered"
    [ "$status" -eq 0 ]
    for required in \
      'If argument is "version":' \
      'version.sh' \
      'If argument starts with "spawn"' \
      'spawn.sh <type> <name>' \
      '--ready-timeout' \
      'status=ready' \
      '--no-wait' \
      'already held' \
      'target CLI is missing' \
      'If argument starts with "despawn"' \
      'despawn.sh <team> $AGENT <name>' \
      'ctrl:despawn' \
      'no watcher' \
      '--force' \
      '--timeout'; do
      grep -Fq -- "$required" "$rendered" || {
        echo "rendered $type is missing terminal-driver fact: $required" >&2
        return 1
      }
    done
  done < <(agmsg_renderable_types "$REPO_ROOT")
}

@test "install: watch.sh self-cleans a prior watcher on re-invocation for the same sid" {
  _restore_install
  bash "$SK/scripts/join.sh" demo alice claude-code /tmp/install-projA
  local sid="resue-sid-$$"

  local watch_signature="$SK/scripts/watch.sh $sid"

  bash "$SK/scripts/watch.sh" "$sid" /tmp/install-projA claude-code 3>&- &
  local first=$!
  # Registered right after the pid is known, before wait_for_pidfile_pid --
  # which can time out and end the test -- gets a chance to (#963 review,
  # same shape as the sync-engine leak above: a pid recorded only after an
  # assertion that can end the test is never watched by teardown).
  _agmsg_watch_pid "$first" "$watch_signature"
  wait_for_pidfile_pid "$SK/run/watch.$sid.pid" "$first"

  bash "$SK/scripts/watch.sh" "$sid" /tmp/install-projA claude-code 3>&- &
  local second=$!
  _agmsg_watch_pid "$second" "$watch_signature"
  wait_for_pidfile_pid "$SK/run/watch.$sid.pid" "$second"
  # The pidfile can flip to $second a beat before $first's TERM trap has
  # actually run — poll for its exit rather than checking the instant the
  # pidfile changes (a single check raced this and flaked, see #124; same
  # fix already applied to the equivalent check in test_watch.bats).
  local i
  for i in $(seq 1 30); do kill -0 "$first" 2>/dev/null || break; sleep 0.1; done
  run kill -0 "$first"
  [ "$status" -ne 0 ]

  _agmsg_kill_confirmed "$second"
}

# --- Pipe-stdin guard: simulate a curl|bash entry path (#98) ---
#
# The npm bootstrapper executes the wrapper as `curl ... | bash`, so install.sh
# runs with its stdin wired to the wrapper script stream rather than a tty.
# Before #98 this caused the interactive command-name prompt to consume the
# next line of the wrapper as CMD_NAME — installing the skill under e.g.
# "rm -rf $TMP/" instead of "agmsg". The guard added in install.sh forces
# INTERACTIVE=false whenever stdin is not a tty. These tests pipe a payload
# that would have been swallowed by `read -r` pre-fix, then verify the
# install landed under the default name and the payload bytes were left
# untouched on stdin.

@test "install: non-tty stdin falls back to the 'agmsg' default (#98)" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" </dev/null

  [ -d "$FAKE_HOME/.agents/skills/agmsg" ]
  [ -f "$SK/.agmsg" ]
  [ -f "$SK/scripts/whoami.sh" ]

  # No bogus skill directories created from a leaked stdin line.
  local bogus
  bogus=$(find "$FAKE_HOME/.agents/skills" -maxdepth 1 -mindepth 1 -type d ! -name agmsg | wc -l | tr -d ' ')
  [ "$bogus" = "0" ]
}

@test "install: payload on non-tty stdin is NOT consumed by the prompt (#98)" {
  # The real failure mode: install.sh's `read -r` would pull the next
  # line off stdin. Build a stdin that has a sentinel line after what
  # the install would have prompted for, then assert the sentinel
  # survived on stdin after install.sh returned.
  local stdin_capture stdout_capture
  stdin_capture=$(mktemp)
  stdout_capture=$(mktemp)
  {
    printf 'rm -rf "$TMP"\n'
    printf 'SENTINEL_SURVIVED\n'
  } | {
    HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" > "$stdout_capture" 2>&1
    cat > "$stdin_capture"
  }

  [ -d "$FAKE_HOME/.agents/skills/agmsg" ]
  grep -q '^rm -rf "\$TMP"$' "$stdin_capture"
  grep -q '^SENTINEL_SURVIVED$' "$stdin_capture"
  refute grep -q 'rm -rf' "$stdout_capture"
  rm -f "$stdin_capture" "$stdout_capture"
}

@test "install: records a git-describe provenance VERSION and /version prints it" {
  _restore_install
  # install.sh runs from a git checkout here, so the recorded version is a
  # `git describe` string: a tag (v1.2.3-N-gSHA) when tags are present, or — in
  # a tag-less checkout like CI's shallow clone — the bare abbreviated commit
  # from `--always` (any hex, e.g. a828563). Accept both; just not "unknown".
  [ -f "$SK/VERSION" ]
  run cat "$SK/VERSION"
  [ -n "$output" ]
  [[ "$output" =~ ^(v[0-9]|[0-9]+\.[0-9]+|[0-9a-f]{7}) ]]
  [[ "$output" != unknown* ]]
  # /version (version.sh) prints the same recorded value.
  run bash "$SK/scripts/version.sh"
  [ "$status" -eq 0 ]
  [ "$output" = "$(cat "$SK/VERSION")" ]
}

@test "install: recorded VERSION uses the core tag lineage, not a co-located app-v* tag" {
  # agmsg-core and the desktop app share one repo/tag namespace (v1.2.3 core
  # releases alongside app-v0.2.0 app releases). Unrestricted `git describe
  # --tags` matches whichever lineage is closer in history -- when an app-v*
  # tag landed after the last core v* tag, installs recorded provenance like
  # "app-v0.2.0-26-gHASH" instead of "v1.1.8-27-gHASH", which the desktop
  # app's own version comparison can't parse as semver and treats as
  # unconditionally outdated. Observed on a real install, not hypothetical.
  # Resolve to the PHYSICAL path: on macOS $BATS_TEST_TMPDIR lands under
  # /var/folders/... which is itself a symlink to /private/var/folders/....
  # install.sh's SCRIPT_DIR uses plain `pwd` (logical, follows the symlink
  # form actually cd'd into), while `git rev-parse --show-toplevel` always
  # returns the physical path -- agmsg_source_version()'s toplevel-equality
  # check would then never match on a logical-path synth dir, skipping
  # `git describe` entirely regardless of tags. Unrelated pre-existing
  # quirk, not something this fix touches -- work around it in the fixture.
  local synth
  mkdir -p "$BATS_TEST_TMPDIR/synth-agmsg"
  synth="$(cd "$BATS_TEST_TMPDIR/synth-agmsg" && pwd -P)"
  cp -R "$REPO_ROOT/." "$synth/"
  rm -rf "$synth/.git"
  git -C "$synth" init -q
  git -C "$synth" -c user.email=t@e -c user.name=t add -A
  git -C "$synth" -c user.email=t@e -c user.name=t commit -q -m "core release"
  git -C "$synth" tag v1.0.0
  git -C "$synth" -c user.email=t@e -c user.name=t commit -q --allow-empty -m "app release"
  git -C "$synth" tag app-v9.9.9
  git -C "$synth" -c user.email=t@e -c user.name=t commit -q --allow-empty -m "one more commit"

  HOME="$FAKE_HOME" bash "$synth/install.sh" --cmd agmsg
  run cat "$SK/VERSION"
  [[ "$output" =~ ^v1\.0\.0- ]]
  [[ "$output" != app-v9.9.9* ]]
}

@test "install: --update refreshes the recorded VERSION" {
  _restore_install
  echo "stale-marker" > "$SK/VERSION"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  run cat "$SK/VERSION"
  [ "$output" != "stale-marker" ]
}

@test "version.sh falls back gracefully when no VERSION was recorded" {
  _restore_install
  rm -f "$SK/VERSION"
  run bash "$SK/scripts/version.sh"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "unknown" ]]
}

@test "install: a non-git copy nested in a foreign git repo records canonical VERSION, not the parent's describe" {
  # `git describe` searches ancestors for a .git. A non-git agmsg copy unpacked
  # under some OTHER git repo must still record agmsg's canonical VERSION, not
  # the parent repo's describe. See #117 review.
  local parent="$BATS_TEST_TMPDIR/foreign"
  mkdir -p "$parent"
  git -C "$parent" init -q
  git -C "$parent" -c user.email=t@e -c user.name=t commit -q --allow-empty -m init
  git -C "$parent" tag v9.9.9
  mkdir -p "$parent/agmsg-src"
  cp -R "$REPO_ROOT/." "$parent/agmsg-src/"
  rm -rf "$parent/agmsg-src/.git"   # non-git copy, nested under the foreign repo
  local canonical; canonical="$(tr -d '[:space:]' < "$parent/agmsg-src/VERSION")"

  HOME="$FAKE_HOME" bash "$parent/agmsg-src/install.sh" --cmd agmsg
  run cat "$SK/VERSION"
  [ "$output" = "$canonical" ]
  [[ "$output" != v9.9.9* ]]
}

# --- Codex sandbox writable_roots (#41) ---
@test "install: configures Codex writable_roots for db teams run and ext-tools" {
  mkdir -p "$FAKE_HOME/.codex"
  cat > "$FAKE_HOME/.codex/config.toml" <<'EOF'
model = "gpt-test"
EOF

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  grep -q "$(state_path db)" "$FAKE_HOME/.codex/config.toml"
  grep -q "$(state_path teams)" "$FAKE_HOME/.codex/config.toml"
  grep -q "$(state_path run)" "$FAKE_HOME/.codex/config.toml"
  # A sandboxed Codex seat runs an ext-tool member's `setup` (secret and
  # save) too, which writes under ext-tools/ the same way the bridge writes
  # under db/teams/run — measured directly against a real seat
  # (`codex exec -s workspace-write`) before this entry existed:
  # `mkdir: .../ext-tools/<team>: Operation not permitted`.
  grep -q "$(state_path ext-tools)" "$FAKE_HOME/.codex/config.toml"
}

@test "install/update/uninstall: CODEX_HOME isolates the default Codex config (#1718)" {
  source "$REPO_ROOT/scripts/lib/codex-config.sh"
  local native_root
  native_root="$(agmsg_codex_native_path "$(state_path)")"
  local profile_home="$FAKE_HOME/.codex_profiles/work"
  mkdir -p "$FAKE_HOME/.codex" "$profile_home"
  printf 'model = "default-sentinel"\n' > "$FAKE_HOME/.codex/config.toml"
  cp "$FAKE_HOME/.codex/config.toml" "$FAKE_HOME/default-before"
  printf 'model = "profile-test"\n' > "$profile_home/config.toml"

  CODEX_HOME="$profile_home" HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  grep -qF "$native_root/ext-tools" "$profile_home/config.toml"
  cmp "$FAKE_HOME/default-before" "$FAKE_HOME/.codex/config.toml"
  [ ! -e "$FAKE_HOME/.codex/config.toml.bak" ]

  # Simulate an older profile without run/ext-tools, then exercise --update.
  printf '[sandbox_workspace_write]\nwritable_roots = ["%s/db", "%s/teams"]\n' "$native_root" "$native_root" > "$profile_home/config.toml"
  CODEX_HOME="$profile_home" HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  grep -qF "$native_root/run" "$profile_home/config.toml"
  grep -qF "$native_root/ext-tools" "$profile_home/config.toml"
  cmp "$FAKE_HOME/default-before" "$FAKE_HOME/.codex/config.toml"
  [ ! -e "$FAKE_HOME/.codex/config.toml.bak" ]

  CODEX_HOME="$profile_home" HOME="$FAKE_HOME" bash "$SK/uninstall.sh" --yes
  refute grep -qF "$native_root/" "$profile_home/config.toml"
  cmp "$FAKE_HOME/default-before" "$FAKE_HOME/.codex/config.toml"
  [ ! -e "$FAKE_HOME/.codex/config.toml.bak" ]
}

@test "uninstall: matches native Windows roots while preserving sibling installs (#1718)" {
  local profile_home="$FAKE_HOME/profile" bin="$FAKE_HOME/bin"
  mkdir -p "$profile_home" "$bin"
  export CODEX_HOME="$profile_home"
  cat > "$bin/cygpath" <<'SH'
#!/usr/bin/env bash
[ "$1" = -m ] || exit 1
printf 'C:/%s\n' "${2#/c/}"
SH
  chmod +x "$bin/cygpath"
  export PATH="$bin:$PATH"
  source "$REPO_ROOT/scripts/lib/codex-config.sh"
  # Exercise the real cleanup without running unrelated uninstall phases.
  sed -n '/^_uninstall_clean_codex_config() {/,/^}/p' "$REPO_ROOT/uninstall.sh" > "$FAKE_HOME/cleanup.sh"
  source "$FAKE_HOME/cleanup.sh"
  _uninstall_operation_require() { return 0; }
  local cfg="$profile_home/config.toml"
  printf '[sandbox_workspace_write]\nwritable_roots = ["C:/Users/Test/skills/agmsg/db", "C:/Users/Test/skills/agmsg/teams", "C:/Users/Test/skills/agmsg/run", "C:/Users/Test/skills/agmsg/ext-tools", "C:/Users/Test/skills/agmsg-second/db"]\n' > "$cfg"
  _uninstall_clean_codex_config "$cfg" /c/Users/Test/skills/agmsg
  refute grep -qF '"C:/Users/Test/skills/agmsg/' "$cfg"
  grep -qF '"C:/Users/Test/skills/agmsg-second/db"' "$cfg"
}

@test "install --update: adds missing Codex run writable_root for existing installs" {
  mkdir -p "$FAKE_HOME/.codex"
  cat > "$FAKE_HOME/.codex/config.toml" <<'EOF'
[sandbox_workspace_write]
writable_roots = []
EOF

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  # Simulate an older install that had db/ and teams/ but not run/.
  cat > "$FAKE_HOME/.codex/config.toml" <<EOF
[sandbox_workspace_write]
writable_roots = ["$SK/db", "$SK/teams"]
EOF

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update

  grep -q "$(state_path run)" "$FAKE_HOME/.codex/config.toml"
}

@test "install: fills an existing EMPTY Codex writable_roots without corrupting TOML" {
  mkdir -p "$FAKE_HOME/.codex"
  cat > "$FAKE_HOME/.codex/config.toml" <<'EOF'
[sandbox_workspace_write]
writable_roots = []
EOF

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  # The empty-array path used to emit `[, "..."]` — a leading comma, which is
  # invalid TOML and broke the user's Codex config.
  refute grep -Eq '\[[[:space:]]*,' "$FAKE_HOME/.codex/config.toml"
  grep -q "$(state_path db)" "$FAKE_HOME/.codex/config.toml"
  grep -q "$(state_path teams)" "$FAKE_HOME/.codex/config.toml"
  grep -q "$(state_path run)" "$FAKE_HOME/.codex/config.toml"

  # Parse end-to-end when a TOML reader is available, to prove validity.
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$FAKE_HOME/.codex/config.toml" <<'PY'
import sys
try:
    import tomllib
except ImportError:
    sys.exit(0)
with open(sys.argv[1], "rb") as f:
    tomllib.load(f)
PY
  fi
}

@test "install: a symlinked Codex config.toml keeps its link and the edit lands on the target (#747, writable_roots exists)" {
  mkdir -p "$FAKE_HOME/.codex" "$FAKE_HOME/dotfiles"
  # The reporter's exact shape: writable_roots already present with an entry, and
  # config.toml is a symlink into a dotfiles repo (stow/chezmoi/manual).
  cat > "$FAKE_HOME/dotfiles/config.toml" <<'EOF'
[sandbox_workspace_write]
writable_roots = ["/some/existing/path"]
EOF
  ln -s "$FAKE_HOME/dotfiles/config.toml" "$FAKE_HOME/.codex/config.toml"
  [ -L "$FAKE_HOME/.codex/config.toml" ] || skip "filesystem did not create a real symlink here"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  # The link survives: `mv` would have replaced it with a plain file (#747).
  [ -L "$FAKE_HOME/.codex/config.toml" ]
  # The edit reached the link's target, not a detached copy at the link path.
  grep -q "$(state_path db)" "$FAKE_HOME/dotfiles/config.toml"
  grep -q "$(state_path teams)" "$FAKE_HOME/dotfiles/config.toml"
  grep -q "$(state_path run)" "$FAKE_HOME/dotfiles/config.toml"
  # The pre-existing entry is kept.
  grep -q "/some/existing/path" "$FAKE_HOME/dotfiles/config.toml"
}

@test "install: a symlinked Codex config.toml keeps its link when only the section exists (#747, second branch)" {
  mkdir -p "$FAKE_HOME/.codex" "$FAKE_HOME/dotfiles"
  # Section present, no writable_roots — the other mv-based branch.
  cat > "$FAKE_HOME/dotfiles/config.toml" <<'EOF'
[sandbox_workspace_write]
EOF
  ln -s "$FAKE_HOME/dotfiles/config.toml" "$FAKE_HOME/.codex/config.toml"
  [ -L "$FAKE_HOME/.codex/config.toml" ] || skip "filesystem did not create a real symlink here"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  [ -L "$FAKE_HOME/.codex/config.toml" ]
  grep -q "$(state_path db)" "$FAKE_HOME/dotfiles/config.toml"
  grep -q "$(state_path run)" "$FAKE_HOME/dotfiles/config.toml"
}

@test "install: an ordinary Codex config.toml is replaced atomically, not truncated in place (#747 control)" {
  mkdir -p "$FAKE_HOME/.codex"
  cat > "$FAKE_HOME/.codex/config.toml" <<'EOF'
[sandbox_workspace_write]
writable_roots = ["/some/existing/path"]
EOF
  # The reverse of the symlink tests, guarding the ordinary-file arm so the atomic
  # mv cannot be dropped again unseen (#747). An atomic `mv` gives the destination
  # a NEW inode (the temp file's); a truncate-then-write (`cat >`, the symlink arm)
  # keeps the old inode. So an unchanged inode here would mean the ordinary path
  # silently became non-atomic.
  local ino_before; ino_before="$(ls -i "$FAKE_HOME/.codex/config.toml" | awk '{print $1}')"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg

  [ ! -L "$FAKE_HOME/.codex/config.toml" ]
  grep -q "$(state_path db)" "$FAKE_HOME/.codex/config.toml"
  grep -q "/some/existing/path" "$FAKE_HOME/.codex/config.toml"
  local ino_after; ino_after="$(ls -i "$FAKE_HOME/.codex/config.toml" | awk '{print $1}')"
  [ "$ino_after" != "$ino_before" ]
}


# --- hermes Agent skill (~/.hermes/skills/<name>/SKILL.md) ---

@test "install: drops a Hermes skill when ~/.hermes exists" {
  _restore_install --marker .hermes
  local hermes_skill="$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
  [ -f "$hermes_skill" ]
  grep -q "whoami.sh \"\$(pwd)\" hermes" "$hermes_skill"
  grep -q "^name: agmsg" "$hermes_skill"
  grep -q "~/.agents/skills/agmsg/scripts" "$hermes_skill"
}

@test "install: Hermes skill no longer advertises 'spawn hermes' as a valid example (#279)" {
  _restore_install --marker .hermes
  local hermes_skill="$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
  [ -f "$hermes_skill" ]
  refute grep -q "spawn hermes reviewer" "$hermes_skill"
  refute grep -q 'must be `claude-code`, `codex`, or `hermes`' "$hermes_skill"
  grep -q "hermes.*is not spawnable\|hermes.*not spawnable" "$hermes_skill"
}

@test "install: custom command name is substituted in Hermes skill" {
  mkdir -p "$FAKE_HOME/.hermes"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd msg
  local hermes_skill="$FAKE_HOME/.hermes/skills/msg/SKILL.md"
  [ -f "$hermes_skill" ]
  grep -q "^name: msg" "$hermes_skill"
  grep -q "~/.agents/skills/msg/scripts" "$hermes_skill"
  grep -q "You can now use \`/msg\`" "$hermes_skill"
  ! grep -q "__SKILL_NAME__" "$hermes_skill"
}

@test "install: --agent-type hermes gets its own dedicated file, shared SKILL.md stays codex (#1449)" {
  mkdir -p "$FAKE_HOME/.hermes"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --agent-type hermes
  # Hermes has its own dedicated file (HERMES_SKILL_DIR) -- that one gets
  # the hermes overlay regardless of --agent-type, same as always.
  local hermes_skill="$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
  [ -f "$hermes_skill" ]
  grep -q "whoami.sh \"\$(pwd)\" hermes" "$hermes_skill"
  # The SHARED SKILL.md -- the file Codex itself reads, with no dedicated
  # file of its own -- must NOT be retyped away from codex just because
  # --agent-type asked for a type that already gets its own file elsewhere.
  # Before #1449's fix, this call retyped the shared file to hermes too,
  # which would have broken a Codex session reading the same shared file
  # under this install.
  grep -q "whoami.sh \"\$(pwd)\" codex" "$SK/SKILL.md"
  refute grep -q "whoami.sh \"\$(pwd)\" hermes" "$SK/SKILL.md"

  # A type with no dedicated file of its own (e.g. gemini) still retypes the
  # shared SKILL.md as before -- unaffected by the rule above, since the
  # shared file IS that type's only instructions.
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd geminicmd --agent-type gemini
  grep -q "whoami.sh \"\$(pwd)\" gemini" "$FAKE_HOME/.agents/skills/geminicmd/SKILL.md"
}

@test "install: --agent-type cursor makes shared SKILL.md Cursor-typed (#131)" {
  # Regression guard: the TPL_TYPE case must list cursor, or --agent-type cursor
  # silently falls through to the codex template and the install ships a
  # codex-typed SKILL.md (delivery/join then run as codex, not cursor).
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --agent-type cursor
  grep -q "whoami.sh \"\$(pwd)\" cursor" "$SK/SKILL.md"
  ! grep -q "whoami.sh \"\$(pwd)\" codex" "$SK/SKILL.md"
}

@test "install --update: refreshes the Hermes skill if it was previously installed" {
  _restore_install --marker .hermes
  local hermes_skill="$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
  [ -f "$hermes_skill" ]
  echo "tampered" > "$hermes_skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  refute grep -q "^tampered$" "$hermes_skill"
  grep -q "whoami.sh \"\$(pwd)\" hermes" "$hermes_skill"
}

@test "install --update: installs Hermes skill for upgraders without prior skill" {
  _restore_install
  [ ! -d "$FAKE_HOME/.hermes/skills/agmsg" ]
  mkdir -p "$FAKE_HOME/.hermes"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$FAKE_HOME/.hermes/skills/agmsg/SKILL.md" ]
  grep -q "whoami.sh \"\$(pwd)\" hermes" "$FAKE_HOME/.hermes/skills/agmsg/SKILL.md"
}

@test "install: --update re-points an existing Codex monitor shim to the new path" {
  _restore_install
  # Install the shim the way enabling Codex monitor mode would.
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  [ -f "$shim" ]
  grep -q '/scripts/drivers/types/codex/codex-shim.sh' "$shim"

  # Simulate a shim baked by a pre-1.1.0 layout (stale exec path), keeping the
  # agmsg marker so it is still recognized as ours.
  local tmp; tmp="$(mktemp)"
  sed 's#/scripts/drivers/types/codex/#/scripts/codex/#g' "$shim" > "$tmp"
  mv "$tmp" "$shim"
  grep -q '/scripts/codex/codex-shim.sh' "$shim"
  refute grep -q '/scripts/drivers/types/codex/codex-shim.sh' "$shim"

  # --update must regenerate it back to the post-move path.
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  grep -q '/scripts/drivers/types/codex/codex-shim.sh' "$shim"
  ! grep -q '/scripts/codex/codex-shim.sh' "$shim"
}

@test "install: --update does NOT create a Codex shim when none was installed" {
  _restore_install
  [ ! -e "$FAKE_HOME/.agents/bin/codex" ]
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  # The refresh is gated on an existing agmsg shim — it must not opt the user in.
  [ ! -e "$FAKE_HOME/.agents/bin/codex" ]
}

# #553: a second install under a different --cmd name used to silently
# rewrite ~/.agents/bin/codex to point at itself, so every Codex launch on the
# machine (through the shim) started dispatching into the second install's
# drivers/storage instead of the production one -- with no warning, printed
# as if it were a routine "refreshed" no-op.

@test "install: a second, differently-named install does NOT clobber the first's Codex shim (#553)" {
  _restore_install --cmd agmsg --agent-type codex
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  [ -f "$shim" ]
  # Positive control: pin exactly which install owns it before touching
  # anything else, byte for byte -- if this does not already say "agmsg",
  # the rest of the test proves nothing.
  local before; before="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  printf '%s' "$before" | grep -qF "/skills/agmsg/"

  local sk2="$FAKE_HOME/.agents/skills/agmsg-dfr"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex
  [ "$status" -eq 0 ]
  printf '%s' "$output" | grep -qF "owned by a different install"

  # The shim's bytes must be completely unchanged, not just "still valid" --
  # comparing the whole recorded line rather than only the owning dir catches
  # a partial/malformed rewrite too.
  local after; after="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  [ "$before" = "$after" ]
  [ -d "$sk2" ]  # the second install itself still succeeded
}

@test "install: --update --cmd does NOT steal a Codex shim owned by another LIVE install (#1788)" {
  # Before #1788's fix, naming --cmd explicitly during --update unconditionally
  # forced the shim reclaim (the documented #553 recovery path), so updating a
  # second, differently-named install this way silently stole the shim from a
  # first install that was still perfectly alive and working -- the opposite
  # of what --cmd being explicit actually proves.
  _restore_install --cmd agmsg --agent-type codex
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  local before; before="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  printf '%s' "$before" | grep -qF "/skills/agmsg/"

  local sk2="$FAKE_HOME/.agents/skills/agmsg-dfr"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex >/dev/null
  grep -q "/skills/agmsg/" "$shim"  # still the first install's, per the test above

  # The second install is still alive and complete (its own codex-shim.sh
  # exists), so --update --cmd for it must leave the shim alone -- same
  # declination as the fresh-install case -- while the update itself succeeds.
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --update
  [ "$status" -eq 0 ]
  refute grep -qF "refreshed Codex monitor shim" <(printf '%s' "$output")
  local after; after="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  [ "$before" = "$after" ]
  [ -d "$sk2" ]  # the update itself still succeeded
}

@test "install: --update --cmd DOES reclaim a Codex shim whose owner install is gone (#1788)" {
  # The #553 recovery case survives #1788's fix: when the install that
  # actually owns the shim no longer exists at all, there is nothing left to
  # steal it from, so --update --cmd may still take it over without --force.
  _restore_install --cmd agmsg --agent-type codex
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"

  local sk2="$FAKE_HOME/.agents/skills/agmsg-dfr"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex >/dev/null
  grep -q "/skills/agmsg/" "$shim"
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  grep -q "/skills/agmsg/" "$shim"

  # Reclaim the shim for the second install first (so it genuinely owns it),
  # then remove that second install entirely -- the state #1788 is about.
  run env HOME="$FAKE_HOME" AGMSG_CODEX_SHIM_FORCE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --update
  [ "$status" -eq 0 ]
  grep -q "/skills/agmsg-dfr/" "$shim"
  rm -rf "$sk2"

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  refute grep -qF "refreshed Codex monitor shim" <(printf '%s' "$output")
  grep -q "/skills/agmsg/" "$shim"
}

@test "install: AGMSG_CODEX_SHIM_FORCE=1 --update --cmd reclaims a Codex shim owned by another LIVE install (#1788)" {
  _restore_install --cmd agmsg --agent-type codex
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"

  local sk2="$FAKE_HOME/.agents/skills/agmsg-dfr"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex >/dev/null
  grep -q "/skills/agmsg/" "$shim"  # still the first install's, both alive

  run env HOME="$FAKE_HOME" AGMSG_CODEX_SHIM_FORCE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --update
  [ "$status" -eq 0 ]
  refute grep -qF "refreshed Codex monitor shim" <(printf '%s' "$output")
  grep -q "/skills/agmsg-dfr/" "$shim"
}

@test "install: bare --update (no --cmd) does NOT force-steal a Codex shim owned by a different install (#553)" {
  # Unlike --update --cmd <name>, a bare --update resolves its target by
  # scanning for an existing install rather than the caller naming one.
  # Forcing the shim reclaim unconditionally for bare --update would let
  # whichever install the scan landed on steal the shim from another one the
  # caller never named at all (review finding). This pins that a shim already
  # owned by a DIFFERENT install survives a bare --update.
  #
  # Since #599 (PR #659) the scan fails closed when more than one install is
  # present, so with two installs a bare --update now refuses before it
  # touches anything -- which is the strongest form of "does not steal": the
  # refusal is asserted, and the shim's owner line is asserted unchanged
  # across it. The single-install case, where a bare --update does proceed,
  # is the next test.
  _restore_install --cmd agmsg --agent-type codex
  HOME="$FAKE_HOME" bash "$SK/scripts/drivers/types/codex/codex-shim-install.sh" install >/dev/null
  local shim="$FAKE_HOME/.agents/bin/codex"
  local before; before="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  printf '%s' "$before" | grep -qF "/skills/agmsg/"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex >/dev/null
  grep -q "/skills/agmsg/" "$shim"  # still the first install's, per the earlier tests

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -Fq "Several agmsg installs found"
  local after; after="$(grep AGMSG_CODEX_SHIM_SCRIPT_DIR "$shim")"
  [ "$before" = "$after" ]
}

@test "install: bare --update migrates this machine's own pre-#553 (owner-unknown) Codex shim (#553)" {
  # The two fixes above -- fail closed on an owner-unknown shim, and bare
  # --update no longer forcing -- are each correct alone but combined to
  # block the single-install upgrade they were never meant to touch: nearly
  # every real machine's shim predates ownership tracking, has no owner
  # comment, and a routine `install.sh --update` with no --cmd (the normal
  # way a single-install user upgrades) must still be able to refresh it
  # (review finding). Provably only one agmsg install existing at all is what
  # makes that safe without needing --cmd or --force: there is no other
  # install the shim could actually belong to.
  _restore_install --cmd agmsg --agent-type codex
  local shim="$FAKE_HOME/.agents/bin/codex"
  mkdir -p "$FAKE_HOME/.agents/bin"
  # A legacy shim: real marker, but written before this PR added the owner
  # comment -- exactly what every pre-existing production shim looks like.
  cat > "$shim" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Optional Codex entrypoint shim for agmsg monitor mode.
# Generated by agmsg. Dispatches to the installed skill script.
export AGMSG_CODEX_SHIM_WRAPPER=1
export AGMSG_CODEX_SHIM_SCRIPT_DIR=/some/stale/pre-move/path
exec /some/stale/pre-move/path/codex-shim.sh "$@"
EOF
  chmod +x "$shim"
  refute grep -q "agmsg-shim-owner" "$shim"

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]
  refute grep -qF "refreshed Codex monitor shim" <(printf '%s' "$output")
  grep -q "agmsg-shim-owner" "$shim"
  grep -q "/skills/agmsg/scripts/drivers/types/codex" "$shim"
  refute grep -q "/some/stale/pre-move/path" "$shim"
}

@test "install: a second, differently-named FRESH install does NOT silently claim a pre-existing legacy shim (#553 review)" {
  # Review finding: install.sh checks/refreshes the Codex shim (~line 436)
  # BEFORE it touches this install's own .agmsg marker (~line 452). So when a
  # second, differently-named install's fresh `install.sh --cmd` run reaches
  # the shim step, agmsg_only_one_install sees only the FIRST install's
  # marker on disk -- its own marker does not exist yet -- and (wrongly)
  # concludes only one install exists anywhere, which is exactly the
  # condition meant to let ONLY a genuinely sole install claim an
  # owner-unknown legacy shim without --force. This pins that a second,
  # differently-named install must not benefit from that allowance just
  # because its own marker hasn't been written yet.
  _restore_install --cmd agmsg --agent-type codex
  local shim="$FAKE_HOME/.agents/bin/codex"
  mkdir -p "$FAKE_HOME/.agents/bin"
  # A legacy shim: real marker, but no owner comment -- same shape as any
  # shim written before this PR, and the same fixture the bare-`--update`
  # migration test above uses.
  cat > "$shim" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
# Optional Codex entrypoint shim for agmsg monitor mode.
# Generated by agmsg. Dispatches to the installed skill script.
export AGMSG_CODEX_SHIM_WRAPPER=1
export AGMSG_CODEX_SHIM_SCRIPT_DIR=/some/stale/pre-move/path
exec /some/stale/pre-move/path/codex-shim.sh "$@"
EOF
  chmod +x "$shim"
  local before; before="$(cat "$shim")"

  # A second, DIFFERENT, freshly-created install -- not --update, so this
  # install's own .agmsg marker genuinely does not exist until after the
  # shim step runs.
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-dfr --agent-type codex
  [ "$status" -eq 0 ]

  [ "$(cat "$shim")" = "$before" ]  # byte-for-byte unchanged, not silently claimed
}

# --- grok-build skill (~/.grok/skills/<name>/SKILL.md) ---

@test "install: drops a Grok Build SKILL.md when ~/.grok exists" {
  mkdir -p "$FAKE_HOME/.grok"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  local grok_skill="$FAKE_HOME/.grok/skills/agmsg/SKILL.md"
  [ -f "$grok_skill" ]
  grep -q "whoami.sh \"\$(pwd)\" grok-build" "$grok_skill"
  refute grep -q "whoami.sh \"\$(pwd)\" codex" "$grok_skill"
  grep -q "^name: agmsg" "$grok_skill"
}

@test "install: skips Grok Build skill when ~/.grok is absent" {
  _restore_install
  [ ! -d "$FAKE_HOME/.grok" ]
}

@test "install --update: installs Grok Build skill for upgraders without prior skill" {
  _restore_install
  [ ! -d "$FAKE_HOME/.grok/skills/agmsg" ]
  mkdir -p "$FAKE_HOME/.grok"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$FAKE_HOME/.grok/skills/agmsg/SKILL.md" ]
  grep -q "whoami.sh \"\$(pwd)\" grok-build" "$FAKE_HOME/.grok/skills/agmsg/SKILL.md"
}

# --- Antigravity skill (~/.gemini/config/skills/<name>/SKILL.md) ---

@test "install: drops an Antigravity SKILL.md when ~/.gemini/config exists" {
  _restore_install --marker .gemini/config
  local antigravity_skill="$FAKE_HOME/.gemini/config/skills/agmsg/SKILL.md"
  [ -f "$antigravity_skill" ]
  grep -q "whoami.sh \"\$(pwd)\" antigravity" "$antigravity_skill"
  grep -q "^name: agmsg" "$antigravity_skill"
}

@test "install: Antigravity skill uses the CLI marker when config is absent" {
  mkdir -p "$FAKE_HOME/.gemini/antigravity-cli"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ -f "$FAKE_HOME/.gemini/config/skills/agmsg/SKILL.md" ]
}

@test "install: skips Antigravity skill when its markers are absent" {
  _restore_install
  [ ! -d "$FAKE_HOME/.gemini/config/skills/agmsg" ]
}

@test "install --update: installs Antigravity skill for upgraders without prior skill" {
  _restore_install
  [ ! -d "$FAKE_HOME/.gemini/config/skills/agmsg" ]
  mkdir -p "$FAKE_HOME/.gemini/config"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$FAKE_HOME/.gemini/config/skills/agmsg/SKILL.md" ]
  grep -q "whoami.sh \"\$(pwd)\" antigravity" "$FAKE_HOME/.gemini/config/skills/agmsg/SKILL.md"
}

@test "install --update: refreshes the Antigravity skill" {
  _restore_install --marker .gemini/config
  local antigravity_skill="$FAKE_HOME/.gemini/config/skills/agmsg/SKILL.md"
  printf '%s\n' tampered > "$antigravity_skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  refute grep -q '^tampered$' "$antigravity_skill"
  grep -q "whoami.sh \"\$(pwd)\" antigravity" "$antigravity_skill"
}

@test "install --update: removes the legacy top-level Antigravity resume helper" {
  _restore_install
  local old="$SK/scripts/antigravity-resume.sh"
  local current="$SK/scripts/drivers/types/antigravity/antigravity-resume.sh"
  [ ! -e "$old" ]
  [ -f "$current" ]
  printf '%s\n' legacy > "$old"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ ! -e "$old" ]
  [ -f "$current" ]
}

# install.sh's `cp -R` never removed a file dropped by an earlier release
# and never backed up one it was about to overwrite, so a retired tool
# (most recently rearm.sh, run by hand after it had already been deleted
# from the shipped release) stayed live in the install and behaved like
# the thing it used to be, and a local edit under scripts/ could vanish
# mid-upgrade with nobody reading the output. The maintainer's call after
# review: stop trying to judge "safe to delete" perfectly and make the
# outcome recoverable instead -- move rather than delete, keep exactly one
# generation, say what moved.
#
# One test, everything in the same run per the maintainer's list: a stale
# file with no current successor is moved (not deleted) into .trash/; a
# stale file that collides by exact relative path with a file this release
# DOES ship (init-db.sh's pre-1.3.0 top-level location vs. its current
# scripts/internal/ home -- the real shape of the original bug) moves
# without taking the current file down with it; a file the release still
# ships, but whose installed copy a user (or their agent) had edited, is
# backed up with THAT edited content before being overwritten; user data
# (ext-tools config + secret, db/, teams/) survives byte-for-byte; the
# newline-in-filename escape onto a real ext-tools secret (a review of
# the first version of this prune) stays closed; and a second --update
# clears the first generation's .trash/ before writing its own.
@test "install --update: moves removed/overwritten scripts/ files to .trash/ (one generation), never touches user data, and closes the newline escape" {
  _restore_install
  local trash="$SK/.trash"

  local pure_leftover="$SK/scripts/hook.sh"
  local colliding_old="$SK/scripts/init-db.sh"
  local colliding_current="$SK/scripts/internal/init-db.sh"
  [ ! -e "$pure_leftover" ]
  [ ! -e "$colliding_old" ]
  [ -f "$colliding_current" ]
  printf '%s\n' 'pre-1.4.0 leftover, no successor anywhere' > "$pure_leftover"
  printf '%s\n' 'pre-1.3.0 top-level init-db.sh' > "$colliding_old"
  local shipped_contents
  shipped_contents="$(cat "$colliding_current")"

  local edited="$SK/scripts/send.sh"
  printf '\n# local edit, about to be overwritten\n' >> "$edited"
  local edited_contents
  edited_contents="$(cat "$edited")"

  mkdir -p "$SK/ext-tools/myteam"
  printf '%s\n' 'tool config' > "$SK/ext-tools/myteam/mytool.conf"
  printf '%s\n' 'tool secret' > "$SK/ext-tools/myteam/mytool.secret"
  mkdir -p "$SK/teams/myteam"
  printf '%s\n' 'team config' > "$SK/teams/myteam/config.json"
  printf '%s\n' 'sqlite bytes, not really' > "$SK/db/agmsg.sqlite3"

  # A review finding on the first version: `find | while read` split on
  # newline lets an embedded newline forge a fake second "line". A real
  # entry at scripts/<LF>../ext-tools/myteam/mytool.secret (one directory
  # named the four bytes x, LF, ., .) prints as one find record but reads
  # back, newline-split, as two: `x` and the real relative path
  # `../ext-tools/myteam/mytool.secret` -- landing on the real secret
  # below. This constructs that escape for real, not just against a
  # survives-or-not assertion.
  local evil_name
  evil_name=$'x\n..'
  mkdir -p "$SK/scripts/$evil_name/ext-tools/myteam"
  printf '%s\n' 'decoy -- reading this back would mean the escape worked' \
    > "$SK/scripts/$evil_name/ext-tools/myteam/mytool.secret"

  HOME="$FAKE_HOME" run bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  # moved, not deleted; the shipped collision is untouched
  [ ! -e "$pure_leftover" ]
  [ ! -e "$colliding_old" ]
  [ -f "$colliding_current" ]
  [ "$(cat "$colliding_current")" = "$shipped_contents" ]
  [ "$(cat "$trash/hook.sh")" = "pre-1.4.0 leftover, no successor anywhere" ]
  [ "$(cat "$trash/init-db.sh")" = "pre-1.3.0 top-level init-db.sh" ]

  # the overwritten local edit is backed up with what was really there
  [ "$(cat "$trash/send.sh")" = "$edited_contents" ]
  run grep -q "local edit, about to be overwritten" "$edited"
  [ "$status" -ne 0 ]

  # user data untouched, byte-for-byte
  [ "$(cat "$SK/ext-tools/myteam/mytool.conf")" = "tool config" ]
  [ "$(cat "$SK/ext-tools/myteam/mytool.secret")" = "tool secret" ]
  [ "$(cat "$SK/teams/myteam/config.json")" = "team config" ]
  [ "$(cat "$SK/db/agmsg.sqlite3")" = "sqlite bytes, not really" ]

  # the newline escape never reached the real secret, even as a mv
  [ -f "$SK/ext-tools/myteam/mytool.secret" ]
  [ "$(cat "$SK/ext-tools/myteam/mytool.secret")" = "tool secret" ]

  # a second --update starts its own generation: gen 1 is gone, gen 2's own
  # leftover is there in its place
  local gen2_leftover="$SK/scripts/hook-on.sh"
  [ ! -e "$gen2_leftover" ]
  printf '%s\n' 'gen-2 leftover' > "$gen2_leftover"

  HOME="$FAKE_HOME" run bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  [ ! -e "$trash/hook.sh" ]
  [ ! -e "$trash/init-db.sh" ]
  [ ! -e "$trash/send.sh" ]
  [ "$(cat "$trash/hook-on.sh")" = "gen-2 leftover" ]
}

# The backup of changed scripts/ files takes two cksum lists and one tar pipe, not a
# cmp for every shipped file and a mkdir and cp for each changed one: on Windows
# those ~500 process starts paused agmsg for about ten minutes per update.
# <mode>: "" = cksum works; "no-cksum" = cksum fails; "bad-cksum" = cksum prints a
# format this does not know. In the last two the file-by-file way runs.
_backup_shims() {   # <bin> <log> <mode>
  local bin="$1" log="$2" mode="$3" t real
  mkdir -p "$bin"; : > "$log"
  for t in cmp cksum tar; do
    real="$(command -v "$t")"
    if [ "$t" = cksum ] && [ "$mode" = no-cksum ]; then
      printf '#!/bin/sh\necho %s >> "%s"\nexit 1\n' "$t" "$log" > "$bin/$t"
    elif [ "$t" = cksum ] && [ "$mode" = bad-cksum ]; then
      printf '#!/bin/sh\necho %s >> "%s"\nfor f in "$@"; do [ "$f" = -- ] || echo "SUM $f"; done\n' "$t" "$log" > "$bin/$t"
    else
      printf '#!/bin/sh\necho %s >> "%s"\nexec "%s" "$@"\n' "$t" "$log" "$real" > "$bin/$t"
    fi
    chmod +x "$bin/$t"
  done
}

_backup_starts_case() {
  local mode="$1" bin="$BATS_TEST_TMPDIR/count-bin" log="$BATS_TEST_TMPDIR/starts.log"
  _restore_install
  _backup_shims "$bin" "$log" "$mode"
  printf '\n# local edit one\n' >> "$SK/scripts/send.sh"
  printf '\n# local edit two\n' >> "$SK/scripts/lib/storage.sh"
  cp "$SK/scripts/send.sh" "$BATS_TEST_TMPDIR/send.before"
  cp "$SK/scripts/lib/storage.sh" "$BATS_TEST_TMPDIR/storage.before"
  HOME="$FAKE_HOME" PATH="$bin:$PATH" run bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]
  # both edits are backed up with what was really there, at their own paths, and nothing else is
  cmp -s "$SK/.trash/send.sh" "$BATS_TEST_TMPDIR/send.before"
  cmp -s "$SK/.trash/lib/storage.sh" "$BATS_TEST_TMPDIR/storage.before"
  [ "$(cd "$SK/.trash" && find . -type f | LC_ALL=C sort | tr '\n' ' ')" = "./lib/storage.sh ./send.sh " ]
  printf '%s\n' "$output" | grep -q '2 file(s) backed up to .trash/'
}

# The backup function alone, taken out of install.sh, for runs against trees made here.
_backup_fns() {
  local fns="$BATS_TEST_TMPDIR/fns.sh"
  awk '/^agmsg_scripts_rel_is_safe\(\)/,/^}/' "$REPO_ROOT/install.sh" > "$fns"
  awk '/^agmsg_stage_overwrite_backups\(\)/,/^}/' "$REPO_ROOT/install.sh" >> "$fns"
  printf '%s' "$fns"
}

@test "install --update: changed scripts/ files are found with two cksum lists, not a cmp per shipped file" {
  _backup_starts_case ""
  [ "$(grep -c '^cmp$' "$BATS_TEST_TMPDIR/starts.log")" -eq 0 ]
  [ "$(grep -c '^cksum$' "$BATS_TEST_TMPDIR/starts.log")" -eq 2 ]
}

@test "install --update: when cksum fails, the changed files are still backed up one by one, as before" {
  _backup_starts_case no-cksum
  [ "$(grep -c '^cmp$' "$BATS_TEST_TMPDIR/starts.log")" -gt 50 ]
}

@test "install --update: when cksum prints a format this does not know, the changed files are still backed up one by one" {
  _backup_starts_case bad-cksum
  [ "$(grep -c '^cmp$' "$BATS_TEST_TMPDIR/starts.log")" -gt 50 ]
}

# Install paths with a space, a backslash and a non-ASCII user name: the fast way
# backs up the same files with the same contents as the file-by-file way, over the
# whole shipped scripts tree with 58 local edits. (GNU diff 3.10 quotes such a path,
# which is what made an earlier diff-based version of this miss every file.)
@test "agmsg_stage_overwrite_backups: a path with a space, a backslash and a non-ASCII name backs up what the file-by-file way does" {
  local fns base n=0 f mode
  fns="$(_backup_fns)"
  base="$BATS_TEST_TMPDIR/Taro Yamada/ユーザー/back\\slash"
  for mode in fast slow; do
    mkdir -p "$base/$mode"
    cp -R "$REPO_ROOT/scripts" "$base/$mode/installed"
    n=0
    while IFS= read -r f; do
      printf '\n# local edit\n' >> "$f"; n=$((n + 1)); [ "$n" -ge 58 ] && break
    done < <(find "$base/$mode/installed" -type f -name '*.sh' | LC_ALL=C sort)
  done
  _backup_shims "$BATS_TEST_TMPDIR/bin-fast" "$BATS_TEST_TMPDIR/log-fast" ""
  _backup_shims "$BATS_TEST_TMPDIR/bin-slow" "$BATS_TEST_TMPDIR/log-slow" no-cksum
  for mode in fast slow; do
    run env PATH="$BATS_TEST_TMPDIR/bin-$mode:$PATH" bash -c 'set -euo pipefail; agmsg_install_op_require() { return 0; }; . "$1"
      AGMSG_TRASH_COUNT=0; agmsg_stage_overwrite_backups "$2" "$3/installed" "$3/trash"; echo "count=$AGMSG_TRASH_COUNT"' \
      _ "$fns" "$REPO_ROOT/scripts" "$base/$mode"
    [ "$status" -eq 0 ]
    [ "$output" = "count=58" ]
  done
  [ "$(grep -c '^cmp$' "$BATS_TEST_TMPDIR/log-fast")" -eq 0 ]
  [ "$(grep -c '^cmp$' "$BATS_TEST_TMPDIR/log-slow")" -gt 50 ]
  [ "$(cd "$base/fast/trash" && find . -type f | wc -l | tr -d ' ')" -eq 58 ]
  diff -r "$base/fast/trash" "$base/slow/trash"
}

@test "install --update: an installed file that is a symlink is backed up as the content it pointed at, readable on its own" {
  _restore_install
  local own="$BATS_TEST_TMPDIR/my-send.sh"
  printf '%s\n' 'my own copy of send.sh, kept outside the install' > "$own"
  rm -f "$SK/scripts/send.sh"
  ln -s "$own" "$SK/scripts/send.sh"
  # The update's copy then writes through the link and stops there (as before this change, so
  # its exit status is not what this test is about); the backup is made before that copy.
  HOME="$FAKE_HOME" run bash "$REPO_ROOT/install.sh" --update
  [ -f "$SK/.trash/send.sh" ]
  [ ! -L "$SK/.trash/send.sh" ]
  [ "$(cat "$SK/.trash/send.sh")" = "my own copy of send.sh, kept outside the install" ]
}

@test "agmsg_stage_overwrite_backups: called directly under set -e, it backs up a changed file and skips an identical one" {
  local fns t="$BATS_TEST_TMPDIR/trees"
  fns="$(_backup_fns)"
  mkdir -p "$t/src/lib" "$t/dest/lib" "$t/trash"
  printf 'new\n' > "$t/src/lib/a.sh"; printf 'old\n' > "$t/dest/lib/a.sh"
  printf 'same\n' > "$t/src/b.sh"; printf 'same\n' > "$t/dest/b.sh"
  run bash -c 'set -euo pipefail; agmsg_install_op_require() { return 0; }; . "$1"
    AGMSG_TRASH_COUNT=0; agmsg_stage_overwrite_backups "$2/src" "$2/dest" "$2/trash"; echo "count=$AGMSG_TRASH_COUNT"' _ "$fns" "$t"
  [ "$status" -eq 0 ]
  [ "$output" = "count=1" ]
  [ "$(cat "$t/trash/lib/a.sh")" = old ]
  [ ! -e "$t/trash/b.sh" ]
}

# Root without the right to change owners (a container such as Muse's): an extract that
# keeps the archive's owners fails for every file. This tar stands in for that: an extract
# without o (take the runner's own owner) prints the error and fails, as the real one does.
@test "agmsg_stage_overwrite_backups: extracts without restoring owners, so root without chown backs up quietly" {
  local fns t="$BATS_TEST_TMPDIR/trees" bin="$BATS_TEST_TMPDIR/owner-bin" real
  fns="$(_backup_fns)"
  real="$(command -v tar)"
  mkdir -p "$t/src/lib" "$t/dest/lib" "$t/trash" "$bin"
  printf 'new a\n' > "$t/src/lib/a.sh"; printf 'old a\n' > "$t/dest/lib/a.sh"
  printf 'new c\n' > "$t/src/c.sh"; printf 'old c\n' > "$t/dest/c.sh"
  printf 'same\n' > "$t/src/b.sh"; printf 'same\n' > "$t/dest/b.sh"
  printf '#!/bin/sh\ncase "$1" in\n  *x*o*|*o*x*) ;;\n  *x*) cat >/dev/null; echo "tar: lib/a.sh: Cannot change ownership to uid 501, gid 20: Operation not permitted" >&2; exit 2 ;;\nesac\nexec "%s" "$@"\n' "$real" > "$bin/tar"
  chmod +x "$bin/tar"
  run env PATH="$bin:$PATH" bash -c 'set -euo pipefail; agmsg_install_op_require() { return 0; }; . "$1"
    AGMSG_TRASH_COUNT=0; agmsg_stage_overwrite_backups "$2/src" "$2/dest" "$2/trash" 2>"$2/stderr"; echo "count=$AGMSG_TRASH_COUNT"' _ "$fns" "$t"
  [ "$status" -eq 0 ]
  [ "$output" = "count=2" ]
  [ ! -s "$t/stderr" ]
  [ "$(cat "$t/trash/lib/a.sh")" = "old a" ]
  [ "$(cat "$t/trash/c.sh")" = "old c" ]
  [ ! -e "$t/trash/b.sh" ]
}

@test "uninstall: removes the Antigravity skill" {
  _restore_install --marker .gemini/config
  [ -d "$FAKE_HOME/.gemini/config/skills/agmsg" ]
  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --yes
  [ ! -e "$FAKE_HOME/.gemini/config/skills/agmsg" ]
}

@test "install: --agent-type grok-build gets its own dedicated file, shared SKILL.md stays codex (#1449)" {
  mkdir -p "$FAKE_HOME/.grok"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --agent-type grok-build
  # grok-build has its own dedicated file (GROK_SKILL_DIR) -- that one gets
  # the grok-build overlay regardless of --agent-type, same as always.
  local grok_skill="$FAKE_HOME/.grok/skills/agmsg/SKILL.md"
  [ -f "$grok_skill" ]
  grep -q "whoami.sh \"\$(pwd)\" grok-build" "$grok_skill"
  # The shared SKILL.md must not be retyped away from codex for a type that
  # already gets its own file elsewhere (#1449).
  grep -q "whoami.sh \"\$(pwd)\" codex" "$SK/SKILL.md"
  ! grep -q "whoami.sh \"\$(pwd)\" grok-build" "$SK/SKILL.md"
}

# Positive control for #846 (A), covering every type the installer can render a
# shared SKILL.md for: install fresh with that type, then run bare --update
# (no --agent-type, forcing the on-disk re-detection path) and confirm the
# type survives. Before the fix, only antigravity/gemini/grok-build were
# grepped for at re-detection time -- opencode/hermes/cursor silently fell
# through to the codex default and got their SKILL.md overwritten with the
# codex template, i.e. the installer clobbering what it had itself just
# written. codex itself is included as the baseline case (it was never
# grepped for and was never broken -- it IS the fallback).
#
# #1449 split what "the type" means here for this file specifically: a type
# with its OWN dedicated file (claude-code, copilot, opencode, hermes,
# grok-build, antigravity -- AGMSG_TYPES_WITH_OWN_SKILL_FILE in install.sh,
# kept in sync with the list below) never retypes the SHARED SKILL.md away
# from codex in the first place, so the expectation for those is codex, not
# $t. Staying codex across the bare --update is still exactly what #846
# guards for them too: the shared file must not drift to something else on a
# later run either.
@test "install: bare --update preserves every renderable type's SKILL.md flavor (#846, #1449)" {
  local t dedicated expect
  dedicated=" claude-code copilot opencode hermes muse grok-build antigravity "
  while IFS= read -r t; do
    local cmd="agmsg-$t"
    expect="$t"
    case "$dedicated" in *" $t "*) expect="codex" ;; esac

    HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd "$cmd" --agent-type "$t"
    local skill_md="$FAKE_HOME/.agents/skills/$cmd/SKILL.md"
    grep -q "whoami.sh \"\$(pwd)\" $expect" "$skill_md"

    HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update --cmd "$cmd"
    grep -q "whoami.sh \"\$(pwd)\" $expect" "$skill_md"
  done < <(agmsg_renderable_types "$REPO_ROOT")
}

# The Windows leg of the bats matrix selects by test NAME (filter "[Ww]indows"),
# and until this test existed it ran only the two install-helper checks above --
# so join.sh, which is the first thing any Windows user runs, executed in no
# Windows job at all. #669 is exactly what that hole let through: on Git Bash
# join.sh printed "Created team: <team>" and then exited 1 in silence, because
# the roster journal handed sqlite an MSYS path readfile() could not open.
#
# Asserting the exit status alone would not have caught the earlier shape of
# this bug, where the team directory appears and the membership does not. So
# this asserts the membership is actually there afterwards.
@test "install: on Windows too, join.sh writes the membership it just announced" {
  _restore_install

  run bash "$SK/scripts/join.sh" wteam alice claude-code /tmp/install-wteam
  [ "$status" -eq 0 ]

  run bash "$SK/scripts/team.sh" wteam
  [ "$status" -eq 0 ]
  [[ "$output" == *alice* ]]
}

# --- provenance across path spaces (#830) --------------------------------
#     The test above passes on any POSIX host because `$SCRIPT_DIR` and
#     `git rev-parse --show-toplevel` agree there. On Windows they do not:
#     bash hands out `/tmp/tmp.XXXX/agmsg` and git answers
#     `C:/Users/.../tmp.XXXX/agmsg`, so the equality guarding the describe
#     branch was always false and every Git Bash install silently recorded the
#     fallback instead. This reproduces that mismatch on this host.

@test "install: records provenance even when git reports the toplevel in another path space (#830)" {
  # A git that answers `rev-parse --show-toplevel` in native Windows form and
  # passes everything else — including `describe` — through to the real one.
  # Rewriting only that one answer is what makes this a model of the platform
  # rather than a broken git.
  local shim_dir="$FAKE_HOME/shim-git"
  mkdir -p "$shim_dir"
  cat >"$shim_dir/git" <<'SHIM'
#!/usr/bin/env bash
real="$(PATH="${PATH#*:}" command -v git)"
for a in "$@"; do
  if [ "$a" = "--show-toplevel" ]; then
    top="$("$real" "$@")" || exit $?
    # `/tmp/x` -> `C:/tmp/x`: a different space, same directory.
    printf 'C:%s\n' "$top"
    exit 0
  fi
done
exec "$real" "$@"
SHIM
  chmod +x "$shim_dir/git"

  # BOTH HALVES OF THE PLATFORM, or the model is one-sided. Windows does not
  # merely disagree about the path — it also ships `cygpath`, which is how the
  # two forms are reconciled. Stubbing only the disagreement made the first
  # version of this test unable to exercise the fix at all: it fell back, and
  # the fix looked broken when it was the model that was incomplete.
  # THE FLAG IS THE CLAIM, so this stub refuses to answer anything else. Real
  # cygpath picks the output path space from the option: `-m` is the mixed form
  # git reports, while the default and `-u` are the Unix form the comparison
  # already holds — calling either of those would leave #830 exactly where it
  # was. An earlier version printed `C:<last arg>` whatever it was handed, so
  # dropping the flag or passing `-u` in production kept this test green
  # (raised in review). Refusing is what makes the flag observable.
  cat >"$shim_dir/cygpath" <<'CYG'
#!/usr/bin/env bash
[ "$#" -eq 2 ] || { echo "cygpath stub: want 2 args, got $#: $*" >&2; exit 64; }
[ "$1" = "-m" ] || { echo "cygpath stub: want -m, got '$1'" >&2; exit 64; }
[ -f "$2/install.sh" ] || { echo "cygpath stub: not the source dir: '$2'" >&2; exit 64; }
printf 'C:%s\n' "$2"
CYG
  chmod +x "$shim_dir/cygpath"

  # The premise, checked rather than assumed: the shim really does answer in
  # the other form, so a green result below cannot come from the shim being
  # bypassed.
  #
  # `[ "${output#C:}" != "$output" ]` rather than a `[[ ]]` prefix match: a
  # non-last `[[ ]]` cannot fail the test on macOS bash 3.2 (#670), and this
  # line exists to keep an unnoticed pass from happening. It would have been a
  # blind check guarding against blind checks — which is the whole subject of
  # this test.
  run env PATH="$shim_dir:$PATH" git -C "$REPO_ROOT" rev-parse --show-toplevel
  [ "$status" -eq 0 ]
  [ "${output#C:}" != "$output" ]

  # What the describe branch WOULD record, taken from the real git.
  local expected
  expected="$(git -C "$REPO_ROOT" describe --tags --always --dirty --abbrev=7 --match 'v[0-9]*')"
  [ -n "$expected" ]
  # And what the fallback would record, so the assertion below is known to
  # tell them apart. Without this the test passes on the fallback: the VERSION
  # file holds a plausible version string too, which is how the first version
  # of this test stayed green with the fix reverted.
  local fallback=""
  [ -f "$REPO_ROOT/VERSION" ] && fallback="$(tr -d '[:space:]' < "$REPO_ROOT/VERSION")"
  [ "$expected" != "$fallback" ]

  run env PATH="$shim_dir:$PATH" env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ -f "$SK/VERSION" ]
  run cat "$SK/VERSION"
  [ "$output" = "$expected" ]
}

# #804, the upgrade half. test_binding_mode.bats covers the write side: join.sh
# now writes 0600, so bindings created from here on are fine. These cover the
# bindings that already exist. A machine that joined on v1.2.0-rc.5 has a 0664
# binding on disk, and --update does not rewrite a file that is already there,
# so without the store walk the upgrade we tell people to run leaves them exactly
# as stuck as before -- having done what we asked.
@test "install --update: clears group-write on a binding an older release left 0664 (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" upg alice claude-code /tmp/install-804-a

  local cfg before after
  cfg="$SK/teams/upg/config.json"
  [ -f "$cfg" ]

  # Put the file into the state the older release left, and prove it took --
  # otherwise a chmod that silently did nothing would make the assertion below
  # pass on a file that was never wrong.
  chmod 0664 "$cfg"
  before="$(file_mode "$cfg")"
  [ "$before" = "664" ]

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  after="$(file_mode "$cfg")"
  # It changed at all...
  [ "$after" != "$before" ]
  # ...and it changed into a mode the readers accept, stated the way they state
  # it. Both halves: "something happened" is not "the right thing happened".
  [ "$(( 8#$after & 8#0022 ))" -eq 0 ]

  # And it said so. A permission change nobody can see is indistinguishable from
  # one that did not happen, and this one runs without being asked for.
  # `grep`, not `[[ ]]`: a non-last `[[ ]]` cannot fail under errexit on bash
  # 3.2, so this one works only for as long as it stays the last line.
  grep -Fq "$cfg" <<<"$output"
}

@test "install --update: leaves a binding the readers already accept alone (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" keep alice claude-code /tmp/install-804-b

  local cfg before after
  cfg="$SK/teams/keep/config.json"
  [ -f "$cfg" ]

  # 0600 is what join.sh writes. The point is not that 0600 survives but that
  # the walk is a correction and not a normalisation: a blanket `chmod 0644`
  # would pass the test above and quietly widen every binding on the machine.
  chmod 0600 "$cfg"
  before="$(file_mode "$cfg")"
  [ "$before" = "600" ]

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  after="$(file_mode "$cfg")"
  [ "$after" = "600" ]
  # Nothing was announced about it either.
  refute grep -Fq "$cfg" <<<"$output"
}

# The condition is two tests, not one: `find -perm -MODE` means ALL of the named
# bits, so a single `-go+w` would skip a file writable by only one of them. Each
# half needs its own row, or deleting either one stays green. 0664 is the
# reported shape; this is the other.
@test "install --update: clears other-write on a binding left 0646 (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" oth alice claude-code /tmp/install-804-c

  local cfg before after
  cfg="$SK/teams/oth/config.json"
  [ -f "$cfg" ]

  chmod 0646 "$cfg"
  before="$(file_mode "$cfg")"
  [ "$before" = "646" ]

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  after="$(file_mode "$cfg")"
  [ "$after" != "$before" ]
  [ "$(( 8#$after & 8#0022 ))" -eq 0 ]
  grep -Fq "$cfg" <<<"$output"
}

# The engine refuses a symlink BEFORE it looks at the mode ("must not be a
# symbolic link"), so a symlinked binding is not in the set this walk is for.
# `[ -f ]` follows symlinks and so does `chmod`: the old shape would have
# changed a file OUTSIDE the store and announced a repair that repaired nothing,
# because the binding stays refused either way.
@test "install --update: does not follow a symlinked binding to something outside the store (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" lnk alice claude-code /tmp/install-804-d

  local cfg outside before after
  cfg="$SK/teams/lnk/config.json"
  outside="$FAKE_HOME/outside.json"

  cp "$cfg" "$outside"
  chmod 0664 "$outside"
  rm -f "$cfg"
  ln -s "$outside" "$cfg"

  # A symlink's OWN mode decides whether a walk missing `-type f` would even
  # select it, and that mode is not the same everywhere: Linux creates them
  # 0777, macOS 0755. Without this the test passes on macOS for a reason that
  # has nothing to do with the code -- the link is simply never selected -- and
  # the platform where it does not hold is the platform CI mostly runs on.
  # `chmod -h` sets the link itself on BSD; GNU chmod has no such flag and does
  # not need one.
  chmod -h go+w "$cfg" 2>/dev/null || true
  local linkmode
  linkmode="$(file_mode "$cfg")"
  if [ "$(( 8#$linkmode & 8#0022 ))" -eq 0 ]; then
    skip "symlinks here are $linkmode; a walk without -type f could not select one anyway"
  fi

  before="$(file_mode "$outside")"
  [ "$before" = "664" ]

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  after="$(file_mode "$outside")"
  # The file the symlink pointed at is untouched...
  [ "$after" = "664" ]
  # ...and nothing was claimed about it.
  refute grep -Fq "$cfg" <<<"$output"
  refute grep -Fq "$outside" <<<"$output"
}

# lib/validate.sh rejects `.` and `..` and allows `.anything`, so a team whose
# name starts with a dot is a legal team with a real binding. A `teams/*/` glob
# does not match it -- silently, which is the whole failure mode of this issue
# repeated one level up.
@test "install --update: corrects a binding under a dot-leading team name (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" .dotteam alice claude-code /tmp/install-804-e

  local cfg before after
  cfg="$SK/teams/.dotteam/config.json"
  [ -f "$cfg" ]

  chmod 0664 "$cfg"
  before="$(file_mode "$cfg")"
  [ "$before" = "664" ]

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  after="$(file_mode "$cfg")"
  [ "$after" != "$before" ]
  [ "$(( 8#$after & 8#0022 ))" -eq 0 ]
}

# The engine guards its mode check with `process.platform !== "win32"` and it is
# the LAST thing it consults, so on Windows no binding is ever refused for its
# mode. MSYS also reports modes the filesystem does not carry. Correcting there
# would announce that the sync engine refuses a file the sync engine is happy
# with -- on every update, on the one platform where that sentence cannot be
# true.
@test "install --update: does not touch or announce bindings on Windows (#804)" {
  _restore_install
  bash "$SK/scripts/join.sh" win alice claude-code /tmp/install-804-f

  local cfg before after
  cfg="$SK/teams/win/config.json"
  chmod 0664 "$cfg" 2>/dev/null || true
  before="$(file_mode "$cfg")"

  run env HOME="$FAKE_HOME" AGMSG_FORCE_WINDOWS=1 bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]

  # Nothing announced, and nothing changed. Both hold on every platform.
  refute grep -Fq "tightened" <<<"$output"
  after="$(file_mode "$cfg")"
  [ "$after" = "$before" ]

  # The rest only says something if the file was group- or other-writable to
  # begin with, and on MSYS it cannot be: modes there are synthetic and
  # `chmod 0664` does not take, which is how this row first went red on the
  # Windows leg. Say where the boundary is instead of asserting through it --
  # the guard itself is measured on POSIX, where AGMSG_FORCE_WINDOWS drives
  # exactly the same branch with a mode that is real.
  if [ "$(( 8#$before & 8#0022 ))" -eq 0 ]; then
    # `return 0`, not `skip`. A skip after passing assertions still reports the
    # row as skipped, so the two checks above -- which DID run and DID have to
    # pass to get here -- are counted as unmeasured by every reader and tally.
    # This ends the test normally and records the boundary in the output.
    echo "boundary: modes are synthetic here (chmod 0664 left it $before);" \
      "the 0664 premise is fixed on POSIX, where AGMSG_FORCE_WINDOWS drives" \
      "the same branch with a real mode"
    return 0
  fi
  [ "$before" = "664" ]
}

@test "policy paragraphs in SKILL.md reach every installed skill, not just the repo's own" {
  local type rendered
  while IFS= read -r type; do
    rendered="$FAKE_HOME/$type-policy.md"
    run bash -c 'source "$1/scripts/lib/type-registry.sh"; source "$1/scripts/lib/skill-render.sh"; SCRIPT_DIR="$1" agmsg_render_skill "$2" agmsg "$3"' _ "$BATS_TEST_DIRNAME/.." "$type" "$rendered"
    [ "$status" -eq 0 ]
    grep -Fq "There is NO register.sh" "$rendered"
  done < <(agmsg_renderable_types "$BATS_TEST_DIRNAME/..")
}

@test "install writes a completion manifest, --update carries install_id and bumps gen" {
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --cmd agmsg
  local manifest="$SK/run/install-manifest.json"
  [ -f "$manifest" ]
  # The operation lock DB must exist, never be empty-deleted by install
  # itself, and never appear in the manifest's own file listing (it lives
  # under run/, not scripts/).
  [ -f "$SK/.install-op/lock.db" ]

  local id1 gen1
  id1="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.install_id');")"
  gen1="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.gen');")"
  [ -n "$id1" ]
  [ "$gen1" = "1" ]
  local manifest_version
  manifest_version="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.version');")"
  [ "$manifest_version" = "$(cat "$SK/VERSION")" ]

  # bootstrap_version: a fixed constant embedded in
  # both agmsgd and agmsgd-launch.sh, distinct from the overall install
  # version/gen, and copied into the manifest for the real entrypoint (a
  # later PR) to check against under the operation lock.
  local bv
  bv="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.bootstrap_version');")"
  [ "$bv" = "3" ]

  # install_id's one source of truth is install.db's meta row; the manifest
  # only carries a copy of it.
  local db_id
  db_id="$(sqlite3 "$SK/run/install.db" "SELECT install_id FROM meta LIMIT 1;")"
  [ "$db_id" = "$id1" ]

  # The lock DB holds no tables of its own -- it exists only to be BEGIN
  # EXCLUSIVE'd.
  local lock_tables
  lock_tables="$(sqlite3 "$SK/.install-op/lock.db" "SELECT count(*) FROM sqlite_master WHERE type='table';")"
  [ "$lock_tables" = "0" ]

  # The two daemon bootstrap files were placed (not left out by the bulk
  # copy's own exclusion) and are executable, and their digests are in the
  # manifest under their scripts/-relative path.
  [ -x "$SK/scripts/daemon/agmsgd" ]
  [ -x "$SK/scripts/daemon/agmsgd-launch.sh" ]
  local listed
  listed="$(sqlite3 :memory: "SELECT count(*) FROM json_each(json_extract(readfile('$(rf "$manifest")'), '\$.files')) WHERE json_extract(value,'\$.path') IN ('scripts/daemon/agmsgd','scripts/daemon/agmsgd-launch.sh');")"
  [ "$listed" = "2" ]

  # A real file's manifest digest matches an independent sha256 of it right
  # now -- not just "a digest is present for it".
  local recorded_digest actual_digest
  recorded_digest="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.files[0].digest');")"
  local first_path
  first_path="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.files[0].path');")"
  actual_digest="$(bash -c 'source "$1/scripts/lib/hash.sh"; agmsg_sha256 < "$2"' _ "$REPO_ROOT" "$SK/$first_path")"
  [ -n "$actual_digest" ]
  [ "$recorded_digest" = "$actual_digest" ]

  mkdir -p "$SK/scripts/drivers/terminals/herdr"
  printf 'stale\n' > "$SK/scripts/drivers/terminals/herdr/SKILL.md"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --update
  [ -f "$manifest" ]
  [ -f "$manifest.prev" ]
  [ ! -e "$SK/scripts/drivers/terminals/herdr/SKILL.md" ]
  local id2 gen2
  id2="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.install_id');")"
  gen2="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.gen');")"
  [ "$id2" = "$id1" ]
  [ "$gen2" = "2" ]
  manifest_version="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.version');")"
  [ "$manifest_version" = "$(cat "$SK/VERSION")" ]
  local stale_listed
  stale_listed="$(sqlite3 :memory: "SELECT count(*) FROM json_each(json_extract(readfile('$(rf "$manifest")'), '\$.files')) WHERE json_extract(value,'\$.path')='scripts/drivers/terminals/herdr/SKILL.md';")"
  [ "$stale_listed" = "0" ]
  db_id="$(sqlite3 "$SK/run/install.db" "SELECT install_id FROM meta LIMIT 1;")"
  [ "$db_id" = "$id1" ]

  # A readable previous generation can recover a damaged current manifest.
  printf 'not json\n' > "$manifest"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --update
  gen2="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$manifest")'), '\$.gen');")"
  [ "$gen2" = "2" ]

  # With neither record readable, update must stop before touching VERSION or
  # the installed scripts instead of silently reusing generation 1.
  printf 'not json\n' > "$manifest"
  printf 'not json\n' > "$manifest.prev"
  local unchanged_digest before_version
  before_version="$(cat "$SK/VERSION")"
  unchanged_digest="$(shasum -a 256 "$SK/scripts/team.sh" | awk '{print $1}')"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -ne 0 ]
  grep -qF -- "manifest and its previous copy are unreadable" <<<"$output"
  [ "$(cat "$SK/VERSION")" = "$before_version" ]
  [ "$(shasum -a 256 "$SK/scripts/team.sh" | awk '{print $1}')" = "$unchanged_digest" ]
}

@test "install manifest records files as a JSON array, whatever SQLite does with a subquery's subtype (#1933)" {
  local scripts="$FAKE_HOME/manifest-scripts" manifest="$FAKE_HOME/manifest.json"
  mkdir -p "$scripts"
  printf 'one\n' > "$scripts/one.sh"
  run bash -c '. "$1/scripts/lib/install-manifest.sh"; agmsg_install_manifest_write "$2" "$3" 1.5.1 test-install 1 1' \
    _ "$REPO_ROOT" "$scripts" "$manifest"
  [ "$status" -eq 0 ]
  # SQLite 3.54 turns an unwrapped scalar subquery's JSON into a string; json_type tells the two apart.
  [ "$(sqlite3 :memory: "SELECT json_type(readfile('$(rf "$manifest")'), '\$.files');")" = array ]
  # An older SQLite keeps the subtype by itself, so the wrapper that makes it version-independent is checked
  # in the source too: every json_group_array subquery that goes into json_object is inside json(...).
  local bad
  bad="$(grep -nE "\(SELECT json_group_array" "$REPO_ROOT/scripts/lib/install-manifest.sh" | grep -v "json((SELECT json_group_array" || true)"
  [ -z "$bad" ] || { echo "unwrapped json_group_array subquery: $bad" >&2; return 1; }
}

@test "install manifest batches safe names and checks its probe before publishing" {
  local scripts="$FAKE_HOME/manifest-scripts" safe_scripts="$FAKE_HOME/safe-manifest-scripts"
  local manifest="$FAKE_HOME/manifest.json"
  local bad_manifest="$FAKE_HOME/bad-manifest.json" fake_bin="$FAKE_HOME/fake-bin"
  mkdir -p "$scripts" "$fake_bin"
  printf 'safe file\n' > "$scripts/safe.sh"
  printf 'space file\n' > "$scripts/with space.sh"

  run bash -c '. "$1/scripts/lib/install-manifest.sh"; agmsg_install_manifest_write "$2" "$3" 1.5.1 test-install 1 1' \
    _ "$REPO_ROOT" "$scripts" "$manifest"
  [ "$status" -eq 0 ]
  local recorded_digest actual_digest
  recorded_digest="$(sqlite3 :memory: "SELECT json_extract(value, '\$.digest') FROM json_each(json_extract(readfile('$(rf "$manifest")'), '\$.files')) WHERE json_extract(value, '\$.path')='scripts/with space.sh';")"
  actual_digest="$(bash -c 'source "$1/scripts/lib/hash.sh"; agmsg_sha256 < "$2"' _ "$REPO_ROOT" "$scripts/with space.sh")"
  [ "$recorded_digest" = "$actual_digest" ]

  mkdir -p "$safe_scripts"
  printf 'safe file\n' > "$safe_scripts/safe.sh"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'if [ "${1:-}" = "-a" ]; then shift 2; fi' \
    'for path do printf "%064d  %s\\n" 0 "$path"; done' > "$fake_bin/shasum"
  chmod +x "$fake_bin/shasum"
  run env PATH="$fake_bin:$PATH" bash -c '. "$1/scripts/lib/install-manifest.sh"; agmsg_install_manifest_write "$2" "$3" 1.5.1 test-install 1 1' \
    _ "$REPO_ROOT" "$safe_scripts" "$bad_manifest"
  [ "$status" -ne 0 ]
  grep -qF -- 'returned the wrong digest for the install-manifest probe' <<<"$output"
  [ ! -e "$bad_manifest" ]
}

@test "install manifest batch-hashes under a Windows-shaped TMPDIR (drive letter, colon) (#1670)" {
  # Bare `mktemp` on macOS prefers _CS_DARWIN_USER_TEMP_DIR over $TMPDIR, so
  # setting TMPDIR alone can't reproduce this here -- stub mktemp itself to
  # force the probe into a directory named like a Windows drive-letter path
  # (e.g. a Claude-Code-launched Git Bash's real $TMPDIR, "C:/Users/.../Temp").
  local scripts="$FAKE_HOME/win-tmpdir-scripts" manifest="$FAKE_HOME/win-tmpdir-manifest.json"
  local fake_bin="$FAKE_HOME/fake-bin" winlike="$FAKE_HOME/C:/Users/win/AppData/Local/Temp"
  mkdir -p "$scripts" "$fake_bin" "$winlike"
  printf 'safe file\n' > "$scripts/safe.sh"
  local real_mktemp
  real_mktemp="$(command -v mktemp)"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    "if [ \"\$#\" -eq 0 ]; then exec \"$real_mktemp\" -p \"$winlike\"; fi" \
    "exec \"$real_mktemp\" \"\$@\"" > "$fake_bin/mktemp"
  chmod +x "$fake_bin/mktemp"

  run env PATH="$fake_bin:$PATH" bash -c '. "$1/scripts/lib/install-manifest.sh"; agmsg_install_manifest_write "$2" "$3" 1.5.1 test-install 1 1' \
    _ "$REPO_ROOT" "$scripts" "$manifest"
  [ "$status" -eq 0 ]
  local recorded_digest actual_digest
  recorded_digest="$(sqlite3 :memory: "SELECT json_extract(value, '\$.digest') FROM json_each(json_extract(readfile('$(rf "$manifest")'), '\$.files')) WHERE json_extract(value, '\$.path')='scripts/safe.sh';")"
  actual_digest="$(bash -c 'source "$1/scripts/lib/hash.sh"; agmsg_sha256 < "$2"' _ "$REPO_ROOT" "$scripts/safe.sh")"
  [ "$recorded_digest" = "$actual_digest" ]
}

@test "install holds the operation lock while rendering the shared skill" {
  local bin="$FAKE_HOME/bin" entered="$FAKE_HOME/render-entered" release="$FAKE_HOME/render-release"
  local awk_real install_pid install_rc blocked=0 i
  awk_real="$(command -v awk)"
  mkdir -p "$bin"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'for arg do case "$arg" in fragment=*) touch "$AGMSG_TEST_RENDER_ENTERED"; while [ ! -e "$AGMSG_TEST_RENDER_RELEASE" ]; do sleep 0.02; done ;; esac; done' \
    'exec "$AGMSG_TEST_REAL_AWK" "$@"' > "$bin/awk"
  chmod +x "$bin/awk"

  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_RENDER_ENTERED="$entered" AGMSG_TEST_RENDER_RELEASE="$release" \
    AGMSG_TEST_REAL_AWK="$awk_real" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg > "$FAKE_HOME/install.out" 2>&1 &
  install_pid=$!
  _agmsg_watch_pid "$install_pid" "$REPO_ROOT/install.sh --cmd agmsg"

  for ((i = 0; i < 250; i++)); do
    [ -e "$entered" ] && break
    kill -0 "$install_pid" 2>/dev/null || break
    sleep 0.02
  done
  if [ -e "$entered" ]; then
    if bash -c 'source "$1"; if agmsg_install_op_lock "$2" 300; then agmsg_install_op_unlock; exit 3; else exit 0; fi' \
        _ "$REPO_ROOT/scripts/lib/install-op-lock.sh" "$SK/.install-op/lock.db"; then
      blocked=1
    fi
  fi
  touch "$release"
  if wait "$install_pid"; then install_rc=0; else install_rc=$?; fi

  [ -e "$entered" ]
  [ "$blocked" -eq 1 ]
  [ "$install_rc" -eq 0 ]
  [ -f "$SK/run/install-manifest.json" ]
}

@test "install stops before pruning when the lock child dies during scripts copy" {
  local bin="$FAKE_HOME/bin" inject_dir="$FAKE_HOME/lock-loss"
  local sqlite_real cp_real sqlite_q cp_q lock_pid lock_cmd install_pid install_rc=0
  local before_version manifest="$SK/run/install-manifest.json" op_id i
  sqlite_real="$(command -v sqlite3)"
  cp_real="$(command -v cp)"
  sqlite_q="$(printf '%q' "$sqlite_real")"
  cp_q="$(printf '%q' "$cp_real")"
  mkdir -p "$bin" "$inject_dir"

  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --cmd agmsg
  printf 'retired test file\n' > "$SK/scripts/retired-test-file"
  before_version="$(cat "$SK/VERSION")"
  [ -s "$manifest" ]

  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/lock-loss}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'if [ "${1:-}" = "$lock_db" ]; then printf "%s\\n" "$$" > "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid"; fi' \
    "exec $sqlite_q \"\$@\"" > "$bin/sqlite3"
  chmod +x "$bin/sqlite3"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/lock-loss}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'target="$test_home/.agents/skills/agmsg/scripts/"' \
    'dest=""; for arg do dest="$arg"; done' \
    'if [ "$dest" = "$target" ] && [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/fired" ]; then' \
    '  lock_pid="$(cat "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid" 2>/dev/null)"' \
    '  case "$lock_pid" in ""|*[!0-9]*) lock_pid="" ;; esac' \
    '  if [ -n "$lock_pid" ]; then' \
    '    lock_cmd="$(/bin/ps -p "$lock_pid" -o args= 2>/dev/null)"' \
    '    case "$lock_cmd" in *"$lock_db"*) kill -9 "$lock_pid" 2>/dev/null && touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/fired" ;; esac' \
    '  fi' \
    '  touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/copy-entered"' \
    '  while [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/copy-release" ]; do sleep 0.02; done' \
    'fi' \
    "exec $cp_q \"\$@\"" > "$bin/cp"
  chmod +x "$bin/cp"

  env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$REPO_ROOT/install.sh" --update > "$inject_dir/install.out" 2>&1 &
  install_pid=$!
  _agmsg_watch_pid "$install_pid" "$REPO_ROOT/install.sh --update"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/copy-entered" ] && break
    kill -0 "$install_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/copy-entered" ]
  [ -e "$inject_dir/fired" ]
  [ -e "$SK/run/install-op-incomplete.json" ]
  op_id="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$SK/run/install-op-incomplete.json")'), '\$.operation_id');")"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/uninstall.sh" --cmd agmsg --keep-data --yes
  [ "$status" -ne 0 ]
  grep -qF -- "earlier install operation (update) is incomplete; uninstall (keep-data) will not start" <<<"$output"
  grep -qF -- "--recover $op_id" <<<"$output"
  touch "$inject_dir/copy-release"
  if wait "$install_pid"; then install_rc=0; else install_rc=$?; fi
  [ "$install_rc" -ne 0 ]
  grep -qF "install lock was lost partway through" "$inject_dir/install.out"
  [ -f "$SK/scripts/retired-test-file" ]
  [ "$(cat "$SK/VERSION")" = "$before_version" ]
  [ ! -e "$manifest" ]
  [ -s "$manifest.prev" ]

  run bash -c 'exec "$@" 2>&1' _ env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/uninstall.sh" --cmd agmsg --keep-data --yes --recover "$op_id"
  [ "$status" -eq 0 ]
  grep -qF -- "Recorded operation: install (update)" <<<"$output"
  grep -qF -- "Continuing requested operation: uninstall (keep-data)" <<<"$output"
  [ ! -e "$SK/run/install-op-incomplete.json" ]
  [ ! -e "$SK/scripts" ]
  [ ! -e "$SK/SKILL.md" ]
  [ ! -e "$SK/run/install-op-recovery.sh" ]
}

@test "install cancellation waits for the active writer before clearing its operation record" {
  local bin="$FAKE_HOME/bin" inject_dir="$FAKE_HOME/cancel-writer"
  local cp_real cp_q sqlite_real sqlite_q install_pid writer_pid lock_pid install_rc=0 i op_id stage_source stage_dir tmp_root
  cp_real="$(command -v cp)"
  cp_q="$(printf '%q' "$cp_real")"
  sqlite_real="$(command -v sqlite3)"
  sqlite_q="$(printf '%q' "$sqlite_real")"
  mkdir -p "$bin" "$inject_dir"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --cmd agmsg

  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/cancel-writer}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'if [ "${1:-}" = "$lock_db" ]; then printf "%s\\n" "$$" > "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid"; fi' \
    "exec $sqlite_q \"\$@\"" > "$bin/sqlite3"
  chmod +x "$bin/sqlite3"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/cancel-writer}"' \
    'target="$test_home/.agents/skills/agmsg/scripts/"' \
    'dest=""; for arg do dest="$arg"; done' \
    'if [ "$dest" = "$target" ]; then exec 8>&- 9>&- 3>&- 4>&- </dev/null >/dev/null 2>&1; printf "%s\\n" "$$" > "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/writer.pid"; touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/writer-entered"; if [ -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/hard-kill-mode" ]; then printf "%s\\n" "$2" > "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/stage-source"; while [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/hard-release" ]; do sleep 0.02; done; exit 0; fi; while :; do sleep 1; done; fi' \
    "exec $cp_q \"\$@\"" > "$bin/cp"
  chmod +x "$bin/cp"

  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$REPO_ROOT/install.sh" --update </dev/null > "$inject_dir/install.out" 2>&1 3>&- 4>&- &
  install_pid=$!
  _agmsg_watch_pid "$install_pid" "$REPO_ROOT/install.sh --update"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/writer-entered" ] && break
    kill -0 "$install_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/writer-entered" ]
  writer_pid="$(cat "$inject_dir/writer.pid")"
  lock_pid="$(cat "$inject_dir/lock.pid")"
  _agmsg_watch_pid "$writer_pid" "$bin/cp"
  _agmsg_watch_pid "$lock_pid" "$SK/.install-op/lock.db"
  [ -e "$SK/run/install-op-incomplete.json" ]

  kill -TERM "$install_pid"
  if wait "$install_pid"; then install_rc=0; else install_rc=$?; fi
  [ "$install_rc" -eq 143 ]
  refute kill -0 "$writer_pid" 2>/dev/null
  [ ! -e "$SK/run/install-op-incomplete.json" ]
  [ -f "$SK/run/install-manifest.json.prev" ]

  touch "$inject_dir/hard-kill-mode"
  rm -f "$inject_dir/writer-entered" "$inject_dir/hard-release"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$REPO_ROOT/install.sh" --update </dev/null > "$inject_dir/hard-kill-install.out" 2>&1 3>&- 4>&- &
  install_pid=$!
  _agmsg_watch_pid "$install_pid" "$REPO_ROOT/install.sh --update"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/writer-entered" ] && break
    kill -0 "$install_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/writer-entered" ]
  writer_pid="$(cat "$inject_dir/writer.pid")"
  lock_pid="$(cat "$inject_dir/lock.pid")"
  _agmsg_watch_pid "$writer_pid" "$bin/cp"
  _agmsg_watch_pid "$lock_pid" "$SK/.install-op/lock.db"
  op_id="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$SK/run/install-op-incomplete.json")'), '\$.operation_id');")"
  kill -KILL "$install_pid"
  if wait "$install_pid"; then install_rc=0; else install_rc=$?; fi
  [ "$install_rc" -eq 137 ]
  kill -0 "$writer_pid" 2>/dev/null
  wait_for_pid_exit "$lock_pid"
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/uninstall.sh" --cmd agmsg --keep-data --yes
  [ "$status" -ne 0 ]
  grep -qF -- "earlier install operation (update) is incomplete" <<<"$output"
  kill -0 "$writer_pid" 2>/dev/null
  stage_source="$(cat "$inject_dir/stage-source")"
  case "$stage_source" in */.) stage_dir="${stage_source%/.}" ;; *) return 1 ;; esac
  touch "$inject_dir/hard-release"
  wait_for_pid_exit "$writer_pid"
  tmp_root="${TMPDIR:-/tmp}"
  tmp_root="${tmp_root%/}"
  case "$stage_dir" in "$tmp_root"/tmp.*) rm -rf "$stage_dir" ;; *) return 1 ;; esac
  [ -e "$SK/run/install-op-incomplete.json" ]
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update --recover "$op_id"
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/install-op-incomplete.json" ]
}

@test "install cancellation before writer pid publication keeps the incomplete-operation record" {
  local bin="$FAKE_HOME/bin" inject_dir="$FAKE_HOME/pid-publication"
  local cp_real cp_q install_pid writer_pid install_rc=0 i op_id
  cp_real="$(command -v cp)"
  cp_q="$(printf '%q' "$cp_real")"
  mkdir -p "$bin" "$inject_dir"
  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --cmd agmsg

  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'dest=""; for arg do dest="$arg"; done' \
    'if [ "$dest" = "'"$SK"'/scripts/" ]; then printf "%s\\n" "$$" > "$AGMSG_TEST_INSTALL_WRITER_GATE_DIR/writer.pid"; touch "$AGMSG_TEST_INSTALL_WRITER_GATE_DIR/writer-entered"; while [ ! -e "$AGMSG_TEST_INSTALL_WRITER_GATE_DIR/writer-release" ]; do sleep 0.02; done; fi' \
    "exec $cp_q \"\$@\"" > "$bin/cp"
  chmod +x "$bin/cp"

  env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_WRITER_GATE_DIR="$inject_dir" \
    AGMSG_TEST_INSTALL_OP_WRITER_PID_PUBLISH_GATE="$inject_dir/publish" \
    bash "$REPO_ROOT/install.sh" --update > "$inject_dir/install.out" 2>&1 &
  install_pid=$!
  _agmsg_watch_pid "$install_pid" "$REPO_ROOT/install.sh --update"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/publish.pid" ] && [ -e "$inject_dir/writer-entered" ] && break
    kill -0 "$install_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/publish.pid" ]
  [ -e "$inject_dir/writer-entered" ]
  writer_pid="$(cat "$inject_dir/writer.pid")"
  _agmsg_watch_pid "$writer_pid" "$bin/cp"
  [ -e "$SK/run/install-op-incomplete.json" ]
  op_id="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$SK/run/install-op-incomplete.json")'), '\$.operation_id');")"

  kill -TERM "$install_pid"
  if wait "$install_pid"; then install_rc=0; else install_rc=$?; fi
  [ "$install_rc" -eq 143 ]
  kill -0 "$writer_pid" 2>/dev/null
  [ -e "$SK/run/install-op-incomplete.json" ]
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -ne 0 ]
  grep -qF -- "earlier install operation (update) is incomplete" <<<"$output"
  grep -qF -- "--recover $op_id" <<<"$output"

  touch "$inject_dir/writer-release"
  wait_for_pid_exit "$writer_pid"
  [ -e "$SK/run/install-op-incomplete.json" ]
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update --recover "$op_id"
  [ "$status" -eq 0 ]
  [ ! -e "$SK/run/install-op-incomplete.json" ]
}

@test "uninstall removes everything but .install-op/lock.db once it has let go of the lock" {
  _restore_install
  [ -f "$SK/.install-op/lock.db" ]
  [ -f "$SK/run/install.db" ]
  [ -f "$SK/scripts/team.sh" ]

  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --yes

  [ -f "$SK/.install-op/lock.db" ]
  [ ! -e "$SK/run/install.db" ]
  [ ! -e "$SK/run/install-manifest.json" ]
  [ ! -e "$SK/scripts" ]
  [ ! -e "$SK/SKILL.md" ]
  # no link (dangling or not) is left behind; the lock directory is all that stays
  [ ! -L "$SK/run" ]
  [ "$(ls -A "$SK")" = .install-op ]
}

@test "uninstall preserves recovery through removal and cannot delete a later install entrypoint" {
  local bin="$FAKE_HOME/bin" inject_dir="$FAKE_HOME/lock-loss"
  local sqlite_real rm_real mv_real sqlite_q rm_q mv_q uninstall_pid uninstall_rc=0 lock_pid lock_cmd op_id moved_op_id i retired_entrypoint candidate
  sqlite_real="$(command -v sqlite3)"
  rm_real="$(command -v rm)"
  mv_real="$(command -v mv)"
  sqlite_q="$(printf '%q' "$sqlite_real")"
  rm_q="$(printf '%q' "$rm_real")"
  mv_q="$(printf '%q' "$mv_real")"
  mkdir -p "$bin" "$inject_dir"

  HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ -f "$SK/SKILL.md" ]
  [ -d "$SK/scripts" ]

  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/lock-loss}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'if [ "${1:-}" = "$lock_db" ]; then printf "%s\\n" "$$" > "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid"; fi' \
    "exec $sqlite_q \"\$@\"" > "$bin/sqlite3"
  chmod +x "$bin/sqlite3"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/lock-loss}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'target="$test_home/.agents/skills/agmsg/scripts"' \
    'final_root="$test_home/.agents/skills/agmsg/uninstall.sh"' \
    'final_retired="$test_home/.agents/skills/agmsg/.install-op-uninstaller-retired."' \
    'has_target=false; has_final=false; for arg do [ "$arg" = "$target" ] && has_target=true; case "$arg" in "$final_root"|"$final_retired"*) has_final=true ;; esac; done' \
    'if [ "$has_target" = true ] && [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/fired" ]; then' \
    '  lock_pid="$(cat "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid" 2>/dev/null)"' \
    '  case "$lock_pid" in ""|*[!0-9]*) lock_pid="" ;; esac' \
    '  if [ -n "$lock_pid" ]; then' \
    '    lock_cmd="$(/bin/ps -p "$lock_pid" -o args= 2>/dev/null)"' \
    '    case "$lock_cmd" in *"$lock_db"*) kill -9 "$lock_pid" 2>/dev/null && touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/fired" ;; esac' \
    '  fi' \
    '  touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/rm-entered"' \
    '  while [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/rm-release" ]; do sleep 0.02; done' \
    'fi' \
    'if [ "$has_final" = true ] && [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/final-fired" ]; then' \
    '  lock_pid="$(cat "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid" 2>/dev/null)"' \
    '  case "$lock_pid" in ""|*[!0-9]*) lock_pid="" ;; esac' \
    '  if [ -n "$lock_pid" ]; then' \
    '    lock_cmd="$(/bin/ps -p "$lock_pid" -o args= 2>/dev/null)"' \
    '    case "$lock_cmd" in *"$lock_db"*) kill -9 "$lock_pid" 2>/dev/null && touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/final-fired" ;; esac' \
    '  fi' \
    '  touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/final-rm-entered"' \
    '  while [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/final-rm-release" ]; do sleep 0.02; done' \
    'fi' \
    "exec $rm_q \"\$@\"" > "$bin/rm"
  chmod +x "$bin/rm"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    'test_home="${AGMSG_TEST_INSTALL_LOCK_LOSS_DIR%/lock-loss}"' \
    'lock_db="$test_home/.agents/skills/agmsg/.install-op/lock.db"' \
    'source_path="$1"; dest_path="$2"' \
    'case "$source_path:$dest_path" in "$test_home/.agents/skills/agmsg/uninstall.sh:$test_home/.agents/skills/agmsg/.install-op-uninstaller-retired."*)' \
    '  if [ ! -e "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/move-fired" ]; then' \
    '    lock_pid="$(cat "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/lock.pid" 2>/dev/null)"' \
    '    case "$lock_pid" in ""|*[!0-9]*) lock_pid="" ;; esac' \
    '    if [ -n "$lock_pid" ]; then' \
    '      lock_cmd="$(/bin/ps -p "$lock_pid" -o args= 2>/dev/null)"' \
    '      case "$lock_cmd" in *"$lock_db"*) kill -9 "$lock_pid" 2>/dev/null && touch "$AGMSG_TEST_INSTALL_LOCK_LOSS_DIR/move-fired" ;; esac' \
    '    fi' \
    '  fi ;;' \
    'esac' \
    "exec $mv_q \"\$@\"" > "$bin/mv"
  chmod +x "$bin/mv"

  env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$SK/uninstall.sh" --yes > "$inject_dir/uninstall.out" 2>&1 &
  uninstall_pid=$!
  _agmsg_watch_pid "$uninstall_pid" "$SK/uninstall.sh --yes"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/rm-entered" ] && break
    kill -0 "$uninstall_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/rm-entered" ]
  [ -e "$inject_dir/fired" ]
  [ -e "$SK/run/install-op-incomplete.json" ]
  op_id="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$SK/run/install-op-incomplete.json")'), '\$.operation_id');")"
  [ -x "$SK/uninstall.sh" ]
  [ -r "$SK/run/install-op-recovery.sh" ]
  run bash -c 'exec "$@" 2>&1' _ env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -ne 0 ]
  grep -qF -- "earlier uninstall operation (remove-data) is incomplete; install (update) will not start" <<<"$output"
  grep -qF -- "--recover $op_id" <<<"$output"
  touch "$inject_dir/rm-release"
  if wait "$uninstall_pid"; then uninstall_rc=0; else uninstall_rc=$?; fi
  [ "$uninstall_rc" -ne 0 ]
  grep -qF "install lock was lost partway through" "$inject_dir/uninstall.out"
  # The full uninstall walks top-level entries in locale-dependent glob
  # order. This injection stops immediately after removing scripts, so other
  # entries may legitimately remain if they sort after scripts.
  [ ! -e "$SK/scripts" ]
  [ -f "$SK/.install-op/lock.db" ]
  [ -x "$SK/uninstall.sh" ]
  [ -r "$SK/run/install-op-recovery.sh" ]

  env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$SK/uninstall.sh" --cmd agmsg --yes --recover "$op_id" > "$inject_dir/recovery.out" 2>&1 &
  uninstall_pid=$!
  _agmsg_watch_pid "$uninstall_pid" "$SK/uninstall.sh --cmd agmsg --yes --recover $op_id"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/move-fired" ] && break
    kill -0 "$uninstall_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/move-fired" ]
  if wait "$uninstall_pid"; then uninstall_rc=0; else uninstall_rc=$?; fi
  [ "$uninstall_rc" -ne 0 ]
  grep -qF "install lock was lost partway through" "$inject_dir/recovery.out"
  [ -e "$SK/run/install-op-incomplete.json" ]
  moved_op_id="$(sqlite3 :memory: "SELECT json_extract(readfile('$(rf "$SK/run/install-op-incomplete.json")'), '\$.operation_id');")"
  retired_entrypoint=""
  for candidate in "$SK"/.install-op-uninstaller-retired.*; do
    [ -e "$candidate" ] || continue
    retired_entrypoint="$candidate"
    break
  done
  [ -f "$retired_entrypoint" ]
  [ ! -e "$SK/uninstall.sh" ]
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/uninstall.sh" --cmd agmsg --yes
  [ "$status" -ne 0 ]
  grep -qF -- "operation: uninstall" <<<"$output"
  grep -qF -- "mode: remove-data" <<<"$output"
  grep -qF -- "Recovery command: bash $retired_entrypoint --cmd agmsg --yes --recover $moved_op_id" <<<"$output"
  env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" PATH="$bin:$PATH" \
    AGMSG_TEST_INSTALL_LOCK_LOSS_DIR="$inject_dir" \
    bash "$retired_entrypoint" --cmd agmsg --yes --recover "$moved_op_id" > "$inject_dir/final-recovery.out" 2>&1 &
  uninstall_pid=$!
  _agmsg_watch_pid "$uninstall_pid" "$retired_entrypoint --cmd agmsg --yes --recover $moved_op_id"
  for ((i = 0; i < 250; i++)); do
    [ -e "$inject_dir/final-rm-entered" ] && break
    kill -0 "$uninstall_pid" 2>/dev/null || break
    sleep 0.02
  done
  [ -e "$inject_dir/final-rm-entered" ]
  [ -e "$inject_dir/final-fired" ]
  [ ! -e "$SK/run/install-op-incomplete.json" ]
  run env HOME="$FAKE_HOME" CODEX_HOME="$FAKE_HOME/codex" \
    bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ -x "$SK/uninstall.sh" ]
  [ -f "$SK/run/install-op-recovery.sh" ]
  touch "$inject_dir/final-rm-release"
  wait_for_pid_exit "$uninstall_pid"
  diff "$REPO_ROOT/uninstall.sh" "$SK/uninstall.sh"
  [ -f "$SK/run/install-op-recovery.sh" ]
}

@test "no rendered skill of any type still carries the unwired 'supplied by the type overlay' comment" {
  # The shared root SKILL.md used to carry two lines that read like slot
  # markers right after the spawn slot -- "shared actas/drop guidance is
  # supplied by the type overlay" and "drop guidance is supplied by the type
  # overlay" -- but neither matched the renderer's <!-- agmsg:slot NAME -->
  # pattern, so they were never replaced and leaked into every type's
  # installed SKILL.md verbatim instead of the type's real actas/drop text.
  local type rendered
  while IFS= read -r type; do
    rendered="$FAKE_HOME/$type-overlay-comment.md"
    run bash -c 'source "$1/scripts/lib/type-registry.sh"; source "$1/scripts/lib/skill-render.sh"; SCRIPT_DIR="$1" agmsg_render_skill "$2" agmsg "$3"' _ "$BATS_TEST_DIRNAME/.." "$type" "$rendered"
    [ "$status" -eq 0 ]
    run grep -Fq "supplied by the type overlay" "$rendered"
    [ "$status" -ne 0 ] || { echo "rendered $type still carries the unwired overlay comment" >&2; return 1; }
  done < <(agmsg_renderable_types "$BATS_TEST_DIRNAME/..")
}

@test "install --update: a 1.5.1 install receives the changelog and reading instruction (#1741)" {
  if ! git -C "$REPO_ROOT" rev-parse --verify refs/tags/v1.5.1 >/dev/null 2>&1; then
    skip 'v1.5.1 source tag is not available in this checkout'
  fi
  local old_source="$FAKE_HOME/source-1.5.1" profile="$FAKE_HOME/codex-profile"
  mkdir -p "$old_source" "$profile" "$FAKE_HOME/.codex"
  git -C "$REPO_ROOT" archive v1.5.1 | tar -xf - -C "$old_source"
  printf 'model = "fixture-default"\n' > "$FAKE_HOME/.codex/config.toml"
  printf 'model = "fixture-profile"\n' > "$profile/config.toml"
  HOME="$FAKE_HOME" CODEX_HOME="$profile" bash "$old_source/install.sh" --cmd agmsg
  grep -q '1.5.1' "$SK/VERSION"
  [ ! -e "$SK/CHANGELOG.md" ]

  local project="$FAKE_HOME/project"
  mkdir -p "$project"
  HOME="$FAKE_HOME" bash "$SK/scripts/join.sh" update-team alice claude-code "$project" >/dev/null
  HOME="$FAKE_HOME" bash "$SK/scripts/join.sh" update-team bob claude-code "$project" >/dev/null
  HOME="$FAKE_HOME" bash "$SK/scripts/send.sh" update-team bob alice 'message survives update' >/dev/null

  HOME="$FAKE_HOME" CODEX_HOME="$profile" run bash "$REPO_ROOT/install.sh" --update --cmd agmsg
  [ "$status" -eq 0 ]
  local version
  version="$(cat "$REPO_ROOT/VERSION")"
  # A prerelease has no CHANGELOG.md section, so its line names the GitHub release instead.
  case "$version" in
    *-*)
      grep -Fq "agmsg was updated to $version, a prerelease. This session still has the old skill loaded." <<< "$output"
      grep -Fq "https://github.com/fujibee/agmsg/releases/tag/v$version" <<< "$output"
      ;;
    *)
      grep -Fq "agmsg was updated to $version. This session still has the old skill loaded." <<< "$output"
      grep -Fq "read the $version section of \"$SK/CHANGELOG.md\"" <<< "$output"
      ;;
  esac
  grep -Fq "$SK/SKILL.md" <<< "$output"
  cmp "$REPO_ROOT/CHANGELOG.md" "$SK/CHANGELOG.md"
  HOME="$FAKE_HOME" CODEX_HOME="$profile" run bash "$SK/scripts/inbox.sh" update-team alice
  [ "$status" -eq 0 ]
  grep -Fq 'message survives update' <<< "$output"

  HOME="$FAKE_HOME" CODEX_HOME="$profile" bash "$SK/uninstall.sh" --yes
  [ ! -e "$SK/CHANGELOG.md" ]
}

@test "install/update/uninstall: CHANGELOG is copied, refreshed, and removed with --keep-data" {
  local profile="$FAKE_HOME/codex-profile"
  HOME="$FAKE_HOME" CODEX_HOME="$profile" bash "$REPO_ROOT/install.sh" --cmd agmsg
  cmp "$REPO_ROOT/CHANGELOG.md" "$SK/CHANGELOG.md"
  printf 'old changelog\n' > "$SK/CHANGELOG.md"
  HOME="$FAKE_HOME" CODEX_HOME="$profile" run bash "$REPO_ROOT/install.sh" --update --cmd agmsg
  [ "$status" -eq 0 ]
  cmp "$REPO_ROOT/CHANGELOG.md" "$SK/CHANGELOG.md"
  mkdir -p "$SK/teams/fixture-team"
  printf 'preserved team data\n' > "$SK/teams/fixture-team/kept"
  HOME="$FAKE_HOME" CODEX_HOME="$profile" bash "$SK/uninstall.sh" --yes --keep-data
  [ ! -e "$SK/CHANGELOG.md" ]
  [ -d "$SK/db" ]
  grep -Fq 'preserved team data' "$SK/teams/fixture-team/kept"
}

@test "install.sh: AGMSG_INSTALL_HOME redirects every per-agent command/skill write" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home"
  # The existence check that gates each per-agent write (install.sh's own
  # "only write the Copilot/OpenCode/... skill if that ecosystem's dir is
  # already there") moves with the destination too -- these markers go under
  # $dest, not $real.
  mkdir -p "$dest/.claude" "$dest/.copilot" "$dest/.config/opencode" "$dest/.hermes" "$dest/.grok" "$dest/.gemini/config"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --cmd agmsg

  # None of the command/skill destinations this change moves landed under the
  # real HOME.
  [ ! -e "$real/.agents" ]
  [ ! -e "$real/.claude/commands/agmsg.md" ]
  [ ! -e "$real/.copilot/skills/agmsg" ]
  [ ! -e "$real/.config/opencode/skills/agmsg" ]
  [ ! -e "$real/.hermes/skills/agmsg" ]
  [ ! -e "$real/.grok/skills/agmsg" ]
  [ ! -e "$real/.gemini/config/skills/agmsg" ]

  # Everything landed under the override instead.
  [ -f "$dest/.agents/skills/agmsg/SKILL.md" ]
  [ -f "$dest/.claude/commands/agmsg.md" ]
  [ -f "$dest/.copilot/skills/agmsg/SKILL.md" ]
  [ -f "$dest/.config/opencode/skills/agmsg/SKILL.md" ]
  [ -f "$dest/.hermes/skills/agmsg/SKILL.md" ]
  [ -f "$dest/.grok/skills/agmsg/SKILL.md" ]
  [ -f "$dest/.gemini/config/skills/agmsg/SKILL.md" ]

  # AGMSG_INSTALL_HOME does NOT move the install's runtime state root
  # (state-root.sh's agmsg_state_base, $AGMSG_HOME or ~/.agmsg by default) --
  # that stays under the real HOME here, same as before this change. Not a
  # regression to fix in this PR; documented so the test above cannot be
  # misread as proving full HOME isolation.
  [ -d "$real/.agmsg/agmsg" ]
}

@test "uninstall.sh: AGMSG_INSTALL_HOME removes the command/skill destinations from the override location (#1950)" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home"
  mkdir -p "$dest/.claude" "$dest/.copilot" "$dest/.config/opencode" "$dest/.hermes" "$dest/.grok" "$dest/.gemini/config"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ -f "$dest/.agents/skills/agmsg/SKILL.md" ]

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$dest/.agents/skills/agmsg/uninstall.sh" --yes

  [ ! -e "$dest/.claude/commands/agmsg.md" ]
  [ ! -e "$dest/.copilot/skills/agmsg" ]
  [ ! -e "$dest/.config/opencode/skills/agmsg" ]
  [ ! -e "$dest/.hermes/skills/agmsg" ]
  [ ! -e "$dest/.grok/skills/agmsg" ]
  [ ! -e "$dest/.gemini/config/skills/agmsg" ]
  # Neither the install nor the uninstall wrote any of these command/skill
  # destinations under the real HOME.
  [ ! -e "$real/.agents" ]
  [ ! -e "$real/.claude/commands/agmsg.md" ]
}

@test "install.sh / uninstall.sh: AGMSG_INSTALL_HOME without CODEX_HOME edits the relocated Codex config, never the real one (#2059)" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home"
  mkdir -p "$real/.codex" "$dest/.codex"
  printf 'model = "real"\n' > "$real/.codex/config.toml"
  printf 'model = "dest"\n' > "$dest/.codex/config.toml"
  local before; before="$(cksum < "$real/.codex/config.toml")"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$(cksum < "$real/.codex/config.toml")" = "$before" ]
  [ ! -e "$real/.codex/config.toml.bak" ]
  grep -qF "$dest/.agents/skills/agmsg/.install-op" "$dest/.codex/config.toml"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$dest/.agents/skills/agmsg/uninstall.sh" --yes
  [ "$(cksum < "$real/.codex/config.toml")" = "$before" ]
  refute grep -qF "$dest/.agents/skills/agmsg" "$dest/.codex/config.toml"
}

@test "install.sh: AGMSG_INSTALL_HOME with no relocated Codex config leaves the real one alone (#2059)" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home"
  mkdir -p "$real/.codex" "$dest"
  printf 'model = "real"\n' > "$real/.codex/config.toml"
  local before; before="$(cksum < "$real/.codex/config.toml")"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$(cksum < "$real/.codex/config.toml")" = "$before" ]
  [ ! -e "$real/.codex/config.toml.bak" ]
  [ ! -e "$dest/.codex" ]
}

@test "install.sh: an explicit CODEX_HOME still wins over AGMSG_INSTALL_HOME (#2059)" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home" profile="$FAKE_HOME/profile"
  mkdir -p "$real/.codex" "$dest/.codex" "$profile"
  printf 'model = "real"\n' > "$real/.codex/config.toml"
  printf 'model = "dest"\n' > "$dest/.codex/config.toml"
  printf 'model = "profile"\n' > "$profile/config.toml"
  local real_before dest_before
  real_before="$(cksum < "$real/.codex/config.toml")"
  dest_before="$(cksum < "$dest/.codex/config.toml")"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" CODEX_HOME="$profile" bash "$REPO_ROOT/install.sh" --cmd agmsg
  grep -qF "$dest/.agents/skills/agmsg/.install-op" "$profile/config.toml"
  [ "$(cksum < "$real/.codex/config.toml")" = "$real_before" ]
  [ "$(cksum < "$dest/.codex/config.toml")" = "$dest_before" ]
}

@test "install.sh / uninstall.sh: AGMSG_INSTALL_HOME unset behaves exactly like before (writes to HOME)" {
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ -f "$SK/SKILL.md" ]
  [ -f "$FAKE_HOME/.agents/skills/agmsg/SKILL.md" ]
  HOME="$FAKE_HOME" bash "$SK/uninstall.sh" --yes
  [ ! -e "$FAKE_HOME/.agents/skills/agmsg/SKILL.md" ]
}

@test "install.sh / uninstall.sh: no bare \$HOME write remains outside the AGMSG_INSTALL_HOME override (#1950)" {
  # Every non-comment line that still names $HOME directly would bypass the
  # override silently -- this is the regression check for that, not a style
  # rule. The only live (non-comment) $HOME reference either script may have
  # left is the INSTALL_HOME assignment itself.
  run bash -c "grep -vE '^[[:space:]]*#' '$REPO_ROOT/install.sh' | grep -n '\\\$HOME' | grep -v 'INSTALL_HOME=\"\\\${AGMSG_INSTALL_HOME:-\\\$HOME}\"'"
  [ "$status" -eq 1 ]
  run bash -c "grep -vE '^[[:space:]]*#' '$REPO_ROOT/uninstall.sh' | grep -n '\\\$HOME' | grep -v 'INSTALL_HOME=\"\\\${AGMSG_INSTALL_HOME:-\\\$HOME}\"'"
  [ "$status" -eq 1 ]
}

@test "install.sh / uninstall.sh: with AGMSG_INSTALL_HOME the output names the real location, not ~ (#1951)" {
  local real="$FAKE_HOME/real-home" dest="$FAKE_HOME/install-home" out="$BATS_TEST_TMPDIR/out"
  mkdir -p "$dest/.claude" "$dest/.copilot" "$dest/.config/opencode" "$dest/.hermes" "$dest/.grok" "$dest/.gemini/config"

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --cmd agmsg > "$out" 2>&1
  grep -Fq "Installing to $dest/.agents/skills/agmsg/ ..." "$out"
  grep -Fq "+ installed /agmsg command to $dest/.claude/commands/" "$out"
  grep -Fq "+ installed /agmsg skill to $dest/.copilot/skills/" "$out"
  grep -Fq "+ installed \$agmsg skill to $dest/.config/opencode/skills/" "$out"
  grep -Fq "+ installed /agmsg skill to $dest/.hermes/skills/" "$out"
  grep -Fq "+ installed /agmsg skill to $dest/.grok/skills/" "$out"
  grep -Fq "+ installed /agmsg skill to $dest/.gemini/config/skills/" "$out"
  grep -Fq "Installed to $dest/.agents/skills/agmsg/ (version" "$out"
  run grep -F -e '~/.agents' -e '~/.claude' -e '~/.copilot' -e '~/.config' -e '~/.hermes' -e '~/.grok' -e '~/.gemini' "$out"
  [ "$status" -eq 1 ]

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$dest/.agents/skills/agmsg/uninstall.sh" --yes > "$out" 2>&1
  grep -Fq -e "- removed /agmsg from $dest/.claude/commands/" "$out"
  grep -Fq -e "- removed /agmsg skill from $dest/.copilot/skills/" "$out"
  grep -Fq -e "- removed /agmsg skill from $dest/.gemini/config/skills/" "$out"
  run grep -F '~/.' "$out"
  [ "$status" -eq 1 ]

  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/install.sh" --help > "$out" 2>&1
  grep -Fq "  $dest/.agents/skills/<cmd>/scripts/join.sh" "$out"
  HOME="$real" AGMSG_INSTALL_HOME="$dest" bash "$REPO_ROOT/uninstall.sh" --help > "$out" 2>&1
  grep -Fq "under $dest/.agents/skills" "$out"
}

@test "install.sh / uninstall.sh: AGMSG_INSTALL_HOME unset keeps the ~ wording byte for byte (#1951)" {
  local out="$BATS_TEST_TMPDIR/out"
  mkdir -p "$FAKE_HOME/.claude" "$FAKE_HOME/.copilot" "$FAKE_HOME/.config/opencode" "$FAKE_HOME/.hermes" "$FAKE_HOME/.grok" "$FAKE_HOME/.gemini/config"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg > "$out" 2>&1
  grep -Fxq "  Installing to ~/.agents/skills/agmsg/ ..." "$out"
  grep -Fxq "  + installed /agmsg command to ~/.claude/commands/" "$out"
  grep -Fxq "  + installed /agmsg skill to ~/.copilot/skills/" "$out"
  grep -Fxq "  + installed \$agmsg skill to ~/.config/opencode/skills/" "$out"
  grep -Fxq "  + installed /agmsg skill to ~/.hermes/skills/" "$out"
  grep -Fxq "  + installed /agmsg skill to ~/.grok/skills/" "$out"
  grep -Fxq "  + installed /agmsg skill to ~/.gemini/config/skills/" "$out"
  grep -Fq "  ✓ Installed to ~/.agents/skills/agmsg/ (version" "$out"

  HOME="$FAKE_HOME" bash "$SK/uninstall.sh" --yes > "$out" 2>&1
  grep -Fxq "  - removed /agmsg from ~/.claude/commands/" "$out"
  grep -Fxq "  - removed /agmsg skill from ~/.copilot/skills/" "$out"
  grep -Fxq "  - removed /agmsg skill from ~/.gemini/config/skills/" "$out"

  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --help > "$out" 2>&1
  grep -Fxq "  ~/.agents/skills/<cmd>/scripts/join.sh <team> <name> <type> <project>" "$out"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --help > "$out" 2>&1
  grep -Fxq "  --cmd <name>    Select one installation under ~/.agents/skills" "$out"
}

# --- Muse skill (~/workspace/custom-skills/<name>/SKILL.md on a Muse VM) ---

@test "install: no Muse skill on a machine without Muse's home markers, or when AGMSG_MUSE_SKILLS_DIR is missing" {
  _restore_install
  mkdir -p "$FAKE_HOME/workspace/custom-skills"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ ! -e "$FAKE_HOME/workspace/custom-skills/agmsg" ]
  AGMSG_MUSE_SKILLS_DIR="$FAKE_HOME/missing" HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ ! -e "$FAKE_HOME/missing" ]
  [ ! -e "$FAKE_HOME/workspace/custom-skills/agmsg" ]
}

@test "install: on a Muse VM the skill goes to ~/workspace/custom-skills, is refreshed, and uninstall removes it" {
  _restore_install
  local skill="$FAKE_HOME/workspace/custom-skills/agmsg/SKILL.md"
  mkdir -p "$FAKE_HOME/side-chats"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$skill" ]
  grep -q "whoami.sh \"\$(pwd)\" muse" "$skill"
  grep -q "^name: agmsg" "$skill"
  echo "tampered" > "$skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  refute grep -q "^tampered$" "$skill"
  HOME="$FAKE_HOME" bash "$REPO_ROOT/uninstall.sh" --yes
  [ ! -e "$skill" ]
  [ -d "$FAKE_HOME/workspace/custom-skills" ]
}

@test "install: AGMSG_MUSE_SKILLS_DIR names the Muse skill directory when it exists" {
  _restore_install
  local dir="$FAKE_HOME/elsewhere"
  mkdir -p "$dir"
  AGMSG_MUSE_SKILLS_DIR="$dir" HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ -f "$dir/agmsg/SKILL.md" ]
}

@test "install --update on a host install from before the record existed writes it, and the update prints no destination warning" {
  run env HOME="$FAKE_HOME" GROK_BOT_CLAIM_PRINCIPAL=principal-value bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  run env HOME="$FAKE_HOME" GROK_BOT_CLAIM_PRINCIPAL=principal-value bash "$SK/scripts/join.sh" walk grokbot codex "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  rm -f "$SK/run/install-terminal"
  run env HOME="$FAKE_HOME" GROK_BOT_CLAIM_PRINCIPAL=principal-value bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$SK/run/install-terminal")" = grokbot ]
  if grep -qi 'no destination' <<< "$output"; then return 1; fi
}

# Run a command with its stdout on a pty, the way a person at a terminal runs the installer.
# No agent session marker reaches it (the suite itself may run under an agent).
_in_pty() {
  local clean=(env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID -u CODEX_SANDBOX -u GEMINI_CLI -u GROK_SESSION_ID)
  # BSD script (macOS) takes the command as arguments; util-linux script takes it via -c.
  if [ "$(uname -s)" != Linux ]; then
    script -q /dev/null "${clean[@]}" "$@" </dev/null
  else
    script -qc "$(printf '%q ' "${clean[@]}" "$@")" /dev/null </dev/null
  fi
}

# Like _in_pty, with <answer> typed at the terminal (the command-name prompt reads it).
# The input stays open a few seconds: script passes an early end of input on to the
# terminal, where it would reach the prompt before the answer does.
_in_pty_typing() {
  local answer="$1"; shift
  local clean=(env -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CODEX_THREAD_ID -u CODEX_SANDBOX -u GEMINI_CLI -u GROK_SESSION_ID)
  if [ "$(uname -s)" != Linux ]; then
    { printf '%s\n' "$answer"; sleep 5; } | script -q /dev/null "${clean[@]}" "$@"
  else
    { printf '%s\n' "$answer"; sleep 5; } | script -qc "$(printf '%q ' "${clean[@]}" "$@")" /dev/null
  fi
}

@test "install: at a terminal a first install asks no command name, installs as agmsg and says how to add a second one" {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "no pty on this platform" ;; esac
  run _in_pty env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c "Command name" <<<"$output")" -eq 0 ]
  [ -f "$SK/.agmsg" ]
  [ "$(grep -c "Installed as agmsg. For a second install next to it, run again with --cmd <name>." <<<"$output")" -eq 1 ]
}

@test "install: at a terminal the command-name question stays when an install is already here" {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "no pty on this platform" ;; esac
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  run _in_pty_typing agmsgtwo env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c "Command name \[agmsg\]:" <<<"$output")" -eq 1 ]
  [ -f "$FAKE_HOME/.agents/skills/agmsgtwo/.agmsg" ]
  [ "$(grep -c "For a second install next to it" <<<"$output")" -eq 0 ]
}

@test "install: the GitHub star line is never printed when stdout is not a terminal (an agent's shell), fresh or update" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  refute grep -qi "star on github" <<<"$output"
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  refute grep -qi "star on github" <<<"$output"
  [ ! -e "$SK/run/star-ask-shown" ]
}

@test "install: at a terminal a fresh install ends with the star line, and a later update does not repeat it" {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "no pty on this platform" ;; esac
  run _in_pty env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  [ "$(grep -c "Enjoying agmsg? A star on GitHub helps: https://github.com/fujibee/agmsg" <<<"$output")" -eq 1 ]
  [ -e "$SK/run/star-ask-shown" ]
  run _in_pty env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q "Update complete" <<<"$output"
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 0 ]
}

@test "install --update: at a terminal the star line is shown once per install, then never again" {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "no pty on this platform" ;; esac
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  run _in_pty env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 1 ]
  run _in_pty env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q "Update complete" <<<"$output"
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 0 ]
}

@test "install: on a pty inside an agent's session (its marker set) the star line is not printed and nothing is recorded" {
  case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) skip "no pty on this platform" ;; esac
  run _in_pty env HOME="$FAKE_HOME" CODEX_THREAD_ID=t-1 bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -q "Docs: https://agmsg.cc/" <<<"$output"
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 0 ]
  [ ! -e "$SK/run/star-ask-shown" ]
  run _in_pty env HOME="$FAKE_HOME" CLAUDECODE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  grep -q "Update complete" <<<"$output"
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 0 ]
  [ ! -e "$SK/run/star-ask-shown" ]
  run _in_pty env HOME="$FAKE_HOME" GEMINI_CLI=1 bash "$REPO_ROOT/install.sh" --cmd agmsg --update
  [ "$status" -eq 0 ]
  [ "$(grep -c "Enjoying agmsg" <<<"$output")" -eq 0 ]
  [ ! -e "$SK/run/star-ask-shown" ]
}

@test "install --update with nothing installed installs instead of refusing" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --update
  [ "$status" -eq 0 ]
  grep -qF "Nothing installed yet: installing instead of updating." <<<"$output"
  [ -f "$SK/.agmsg" ]
  [ -x "$SK/scripts/send.sh" ]
}

@test "install --cmd <name> --update with nothing installed installs under that name" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg-x --update
  [ "$status" -eq 0 ]
  grep -qF "Nothing installed yet: installing instead of updating." <<<"$output"
  [ -f "$FAKE_HOME/.agents/skills/agmsg-x/.agmsg" ]
}

@test "install --cmd <typo> --update while another install exists refuses and names the install there is" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmgs --update
  [ "$status" -eq 1 ]
  grep -qF "Not installed: ~/.agents/skills/agmgs" <<<"$output"
  grep -qF "installed here: agmsg (update it with --cmd agmsg --update)" <<<"$output"
  [ ! -e "$FAKE_HOME/.agents/skills/agmgs" ]
}

# A PATH with no sqlite3, a root `id`, and an apt-get that "installs" sqlite3 (links the real one).
_path_without_sqlite3() {
  local dir="$BATS_TEST_TMPDIR/nosqlite" tool real
  real="$(command -v sqlite3)"
  mkdir -p "$dir"
  # Every command on the real PATH except sqlite3 (and id/apt-get, stubbed below).
  local d f
  local IFS=:
  for d in $PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      tool="${f##*/}"
      case "$tool" in sqlite3|id|apt-get) continue ;; esac
      [ -x "$f" ] && [ ! -e "$dir/$tool" ] && ln -s "$f" "$dir/$tool" 2>/dev/null
    done
  done
  unset IFS
  printf '#!/bin/sh\n[ "$1" = -u ] && echo 0 && exit 0\nexec /usr/bin/id "$@"\n' > "$dir/id"
  printf '#!/bin/sh\necho "apt-get $*" >> "%s/apt.log"\n[ "$1" = install ] && ln -sf "%s" "%s/sqlite3"\nexit 0\n' "$BATS_TEST_TMPDIR" "$real" "$dir" > "$dir/apt-get"
  chmod +x "$dir/id" "$dir/apt-get"
  printf '%s' "$dir"
}

@test "install on a Claude Code remote container with no sqlite3 installs it with apt-get instead of stopping" {
  local p; p="$(_path_without_sqlite3)"
  run env -i HOME="$FAKE_HOME" PATH="$p" CLAUDE_CODE_REMOTE=1 bash "$REPO_ROOT/install.sh" --cmd agmsg
  grep -qF "sqlite3 is missing on this container: installing it with apt-get" <<<"$output"
  refute grep -qF "sqlite3 is required but not found" <<<"$output"
  grep -qF "apt-get install -y -qq sqlite3" "$BATS_TEST_TMPDIR/apt.log"
}

@test "install elsewhere with no sqlite3 still stops and names it, without apt-get" {
  local p; p="$(_path_without_sqlite3)"
  run env -i HOME="$FAKE_HOME" PATH="$p" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 1 ]
  grep -qF "sqlite3 is required but not found" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/apt.log" ]
}

# --- the update's restart of the engines it found running (quiet when agmsgd runs them) ---

_restart_engines_fixture() {   # <sync-mode> <shape>
  local fns="$BATS_TEST_TMPDIR/fns.sh" skill="$BATS_TEST_TMPDIR/skill" tab=$'\t'
  mkdir -p "$skill/scripts" "$skill/run"
  printf '%s\n' "$1" > "$skill/run/sync-mode"
  # The shapes `remote.sh status` really prints (no team given: every connected team).
  case "$2" in
    standalone-running) printf '%s\n' "encA${tab}connected (engine running, pid 7) since x" ;;
    standalone-down) printf '%s\n' "encA${tab}connected (engine stopped — run: bash r sync start encA) since x" ;;
    agmsgd-running) printf '%s\n' "encA${tab}connected (sync mode agmsgd: agmsgd runs the engine) since x" "${tab}${tab}Sync for 'encA' is run by agmsgd: state running; pid 7; last completed cycle y" ;;
    agmsgd-held) printf '%s\n' "encA${tab}connected (sync mode agmsgd: agmsgd runs the engine) since x" "${tab}${tab}Sync for 'encA' is run by agmsgd: state held_elsewhere; pid 7" ;;
    agmsgd-down) printf '%s\n' "encA${tab}connected (sync mode agmsgd: agmsgd runs the engine) since x" "${tab}${tab}Sync for 'encA' is run by agmsgd: state refused; a reason" ;;
    two-teams) printf '%s\n' "encA${tab}connected (engine running, pid 7) since x" "encB${tab}connected (engine stopped — run: bash r sync start encB) since x" ;;
  esac > "$BATS_TEST_TMPDIR/status.out"
  cat > "$skill/scripts/remote.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$BATS_TEST_TMPDIR/calls"
case "\$1" in status) cat "$BATS_TEST_TMPDIR/status.out" ;; esac
exit 0
EOF
  sed -n '/^agmsg_install_teams_up() {/,/^# An install that syncs its teams/p' "$REPO_ROOT/install.sh" | sed '$d' > "$fns"
  : > "$BATS_TEST_TMPDIR/calls"
  FNS="$fns"; SKILL="$skill"
}

@test "update restart: under agmsgd a team the supervisor runs prints nothing and is not restarted by hand" {
  _restart_engines_fixture agmsgd agmsgd-running
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "encA" 2>&1' _ "$FNS" "$SKILL"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  ! grep -q 'sync restart' "$BATS_TEST_TMPDIR/calls"
}

@test "update restart: under agmsgd a team held by an engine the user started is running, so it prints nothing" {
  _restart_engines_fixture agmsgd agmsgd-held
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "encA" 2>&1' _ "$FNS" "$SKILL"
  [ -z "$output" ]
}

@test "update restart: under agmsgd a team that is down at the end gets exactly one line, and no sync restart" {
  _restart_engines_fixture agmsgd agmsgd-down
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "encA" 2>&1' _ "$FNS" "$SKILL"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  grep -Fq "the sync engine for 'encA' is not running yet; agmsgd starts it" <<<"$output"
  ! grep -q 'sync restart' "$BATS_TEST_TMPDIR/calls"
}

@test "update restart: a standalone install still restarts the engine, and says nothing when it runs (a user unit running reads the same)" {
  _restart_engines_fixture standalone standalone-running
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "encA" 2>&1' _ "$FNS" "$SKILL"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  grep -q 'sync restart encA' "$BATS_TEST_TMPDIR/calls"
}

@test "update restart: a standalone team still down after the restart gets exactly one line with the command" {
  _restart_engines_fixture standalone standalone-down
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "encA" 2>&1' _ "$FNS" "$SKILL"
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  grep -Fq "run: bash $SKILL/scripts/remote.sh sync restart encA" <<<"$output"
}

@test "update restart: several teams are checked together; only the one that is down is named, and the wait is one bound for the update" {
  _restart_engines_fixture standalone two-teams
  run bash -c 'sleep() { :; }; source "$1"; agmsg_install_restart_running_engines "$2" "$(printf "encA\nencB")" 2>&1' _ "$FNS" "$SKILL"
  [ "$(printf '%s\n' "$output" | wc -l | tr -d ' ')" -eq 1 ]
  grep -Fq "'encB'" <<<"$output"
  # the status was asked for every team at once: at most 6 rounds for the whole update, not 6 per team
  [ "$(grep -c '^status' "$BATS_TEST_TMPDIR/calls")" -le 6 ]
}

@test "update restart: with no engine running before the update it says so and restarts nothing" {
  _restart_engines_fixture standalone standalone-running
  run bash -c 'source "$1"; agmsg_install_restart_running_engines "$2" ""' _ "$FNS" "$SKILL"
  grep -Fq "no sync engine was running before this update" <<<"$output"
  [ ! -s "$BATS_TEST_TMPDIR/calls" ]
}

# A fresh install has no agent running on an old skill, so the advice to close
# and reopen agents and refresh their destination with actas is only for an
# install over an existing one.
@test "install: the restart advice is printed over an existing install, not on a fresh one" {
  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fq "Next steps:" <<<"$output"
  refute grep -Fq "close and reopen each running agent" <<<"$output"
  refute grep -Fq "actas <existing-agent-name>" <<<"$output"

  run env HOME="$FAKE_HOME" bash "$REPO_ROOT/install.sh" --cmd agmsg
  [ "$status" -eq 0 ]
  grep -Fq "close and reopen each running agent" <<<"$output"
}
