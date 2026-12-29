#!/usr/bin/env bats

# fix in a Codex seat: the seat holds no actas lock (its actas records the role
# and the pane but never claims one), so fix proves it the way actas does --
# thread -> the one TUI that holds it -> that TUI's own terminal -- and writes
# nothing when that proof fails. Everything is faked: ps, lsof and herdr read
# fixture files; the thread table is a throwaway state_5.sqlite.

load test_helper

setup() {
  setup_test_env
  export SKILL_DIR="$TEST_SKILL_DIR"
  export AGMSG_PLUGIN_DIRS=""
  unset AGMSG_SELF_NAME TMUX TMUX_PANE HERDR_PANE_ID HERDR_ENV CODEX_THREAD_ID
  export FAKEBIN="$TEST_SKILL_DIR/fakebin"
  export PSDIR="$TEST_SKILL_DIR/psfix"
  export CODEX_HOME="$TEST_SKILL_DIR/codex-home"
  mkdir -p "$FAKEBIN" "$PSDIR"/{chain,env,lstart,cwd} "$CODEX_HOME"
  : > "$PSDIR/calls"
  : > "$PSDIR/list"
  export HERDR_SOCKET_PATH="$TEST_SKILL_DIR/herdr.sock"
  touch "$HERDR_SOCKET_PATH"

  cat > "$FAKEBIN/ps" <<'EOF'
#!/usr/bin/env bash
# Fixture-driven ps: only the four shapes agmsg uses.
echo "ps $*" >> "$PSDIR/calls"
case "$*" in
  "-o ppid=,command= -p "*)
    [ -f "$PSDIR/fail_chain" ] && exit 1
    f="$PSDIR/chain/$4"; [ -f "$f" ] || f="$PSDIR/chain/default"
    [ -f "$f" ] && cat "$f" || exit 1 ;;
  "-axo pid=,ppid=,etime=,command=") echo "LIST" >> "$PSDIR/calls"; cat "$PSDIR/list" ;;
  "eww -p "*) f="$PSDIR/env/$3"; [ -f "$f" ] && cat "$f" || exit 1 ;;
  "-o ppid= -p "*) awk -v want="$4" '$1 == want { print $2 }' "$PSDIR/list" ;;
  "-o lstart= -p "*) f="$PSDIR/lstart/$4"; [ -f "$f" ] && cat "$f" || exit 1 ;;
  *) exit 1 ;;
esac
EOF
  cat > "$FAKEBIN/pgrep" <<'EOF'
#!/usr/bin/env bash
# pgrep -f <pattern>: pids of list lines whose command matches; pgrep -P <ppid>: children
echo "pgrep $*" >> "$PSDIR/calls"
[ -f "$PSDIR/pgrep_fail" ] && exit "$(cat "$PSDIR/pgrep_fail")"
if [ "$1" = -P ]; then awk -v pp="$2" '$2 == pp { print $1 }' "$PSDIR/list"
else awk -v pat="$2" '{ c = $4; for (i = 5; i <= NF; i++) c = c " " $i; if (c ~ pat) print $1 }' "$PSDIR/list"; fi
EOF
  cat > "$FAKEBIN/lsof" <<'EOF'
#!/usr/bin/env bash
# lsof -a -p <pid> -d cwd -Fn
# a one-shot hook, so a test can change state while the proof is running
if [ -f "$PSDIR/on_lsof" ]; then h="$PSDIR/on_lsof.running"; mv "$PSDIR/on_lsof" "$h"; bash "$h"; rm -f "$h"; fi
f="$PSDIR/cwd/$3"; [ -f "$f" ] || exit 1
printf 'p%s\nn%s\n' "$3" "$(cat "$f")"
EOF
  chmod +x "$FAKEBIN/ps" "$FAKEBIN/lsof" "$FAKEBIN/pgrep"
  export PATH="$FAKEBIN:$PATH"

  sqlite3 "$CODEX_HOME/state_5.sqlite" "create table threads(id text primary key, cwd text, created_at integer);"
  # shellcheck disable=SC1090
  source "$SKILL_DIR/scripts/lib/terminal-registry.sh"
}

teardown() { teardown_test_env; }

# --- fixture helpers -------------------------------------------------------
_under_daemon() {   # any process's ancestry: shell -> managed daemon
  echo "5000 bash -c something" > "$PSDIR/chain/default"
  echo "1 /x/codex app-server --listen unix:// --managed-daemon" > "$PSDIR/chain/5000"
}
_not_under_daemon() {
  echo "5000 bash -c something" > "$PSDIR/chain/default"
  echo "1 /sbin/launchd" > "$PSDIR/chain/5000"
}
_thread() {   # <id> <cwd> <age-seconds>
  sqlite3 "$CODEX_HOME/state_5.sqlite" "insert into threads values('$1','$2',$(( $(date +%s) - $3 )));"
}
_tui() {   # <pid> <etime> <cwd> <pane> [argv...]
  local pid="$1" etime="$2" cwd="$3" pane="$4"; shift 4
  printf '%s 1 %s /v/bin/codex%s\n' "$pid" "$etime" "${*:+ $*}" >> "$PSDIR/list"
  printf '%s\n' "$cwd" > "$PSDIR/cwd/$pid"
  printf '/v/bin/codex HERDR_ENV=1 HERDR_SOCKET_PATH=%s HERDR_PANE_ID=%s HOME=/h\n' "$HERDR_SOCKET_PATH" "$pane" > "$PSDIR/env/$pid"
  echo "Sun Nov  1 16:09:47 2026" > "$PSDIR/lstart/$pid"
}
_seat() {   # the tool shell the seat runs: the daemon's env, the starter's pane
  export CODEX_THREAD_ID="$1" HERDR_ENV=1 HERDR_PANE_ID='w1:p17'
}


_fix_setup() {
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db/messages.db"
  mkdir -p "$BATS_TEST_TMPDIR/proj"
  bash "$SKILL_DIR/scripts/join.sh" seatteam alice codex "$BATS_TEST_TMPDIR/proj" >/dev/null 2>&1 || true
  bash "$SKILL_DIR/scripts/join.sh" seatteam bob codex "$BATS_TEST_TMPDIR/proj" >/dev/null 2>&1 || true
  source "$SKILL_DIR/scripts/lib/actas-lock.sh"
  cat > "$FAKEBIN/herdr" <<'EOT'
#!/usr/bin/env bash
if [ "$1" = agent ] && [ "$2" = get ]; then printf '{"result":{"agent":{"pane_id":"%s","name":""}}}\n' "${3##*:w}"
elif [ "$1" = pane ] && [ "$2" = get ]; then echo '{"result":{"pane":{"terminal_id":"term_fix"}}}'
elif [ "$1" = pane ] && [ "$2" = read ]; then printf 'herdr visible text\n'
fi
exit 0
EOT
  chmod +x "$FAKEBIN/herdr"
  _under_daemon
}
_actas_of() {   # <agent> <thread>: that seat's own actas record step
  export CODEX_THREAD_ID="$2" HERDR_ENV=1 HERDR_PANE_ID='w1:p17'
  run bash -c 'cd "$1" && bash "$2" seatteam "$3" "$1" 2>&1' _ "$BATS_TEST_TMPDIR/proj" \
    "$SKILL_DIR/scripts/drivers/types/codex/codex-record-session.sh" "$1"
}
_fix_in() {   # <thread>: run fix from a Codex session on that thread
  export HERDR_ENV=1 HERDR_PANE_ID='w1:p17'
  run bash -c 'cd "$1" && CODEX_THREAD_ID="$2" AGMSG_SESSION_ID= bash "$3" 2>&1' _ "$BATS_TEST_TMPDIR/proj" "$1" "$SKILL_DIR/scripts/fix.sh"
}
_rec() { cat "$(agmsg_spawn_path seatteam "$1" 2>/dev/null)" 2>/dev/null; }

@test "fix: after actas in the same pane, a Codex seat with no lock is proved and its record is written" {
  _fix_setup
  _thread t-alice /work/a 90000
  _tui 93001 03:00 /work/a w1:p2 resume t-alice
  _actas_of alice t-alice
  case "$(_rec alice)" in *"w1:p2"*) ;; *) echo "actas: $output"; return 1 ;; esac
  # nothing holds an actas lock for it
  [ -z "$(ls "$(_actas_lock_dir)"/actas.*.session 2>/dev/null)" ]
  _fix_in t-alice
  echo "$output"
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" | grep -q '^fix seat=seatteam/alice state=proved .*via=own_pane'
  case "$(_rec alice)" in *"w1:p2"*) ;; *) return 1 ;; esac
}

@test "fix: a Codex session whose thread no seat recorded writes nothing, even in a recorded seat's pane" {
  _fix_setup
  _thread t-alice /work/a 90000
  _thread t-other /work/a 80000
  _tui 93001 03:00 /work/a w1:p2 resume t-alice
  _actas_of alice t-alice
  before="$(_rec alice)"
  # another session (not a seat) now sits in alice's pane
  : > "$PSDIR/list"
  _tui 93002 03:00 /work/a w1:p2 resume t-other
  _fix_in t-other
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'fix none:no_seat_for_this_session'
  [ "$(_rec alice)" = "$before" ]
  refute test -e "$(agmsg_spawn_path seatteam bob)"
}

@test "fix: a Codex seat whose pane cannot be proved (two TUIs fit its thread) writes nothing" {
  _fix_setup
  _thread t-alice /work/a 600
  _tui 93001 10:00 /work/a w1:p2
  _tui 93002 10:00 /work/a w1:p3
  # alice is recorded on this thread, but nothing ties it to one TUI
  _actas_of alice t-alice
  refute test -e "$(agmsg_spawn_path seatteam alice)"
  _fix_in t-alice
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'fix none:no_seat_for_this_session reason=.*several_codex_tuis'
  refute test -e "$(agmsg_spawn_path seatteam alice)"
}

@test "fix: outside the shared daemon the raw environment is not a thread proof; a seat recorded elsewhere is not moved" {
  _fix_setup
  _thread t-alice /work/a 90000
  _tui 93001 03:00 /work/a w1:p2 resume t-alice
  _actas_of alice t-alice
  before="$(_rec alice)"
  case "$before" in *"w1:p2"*) ;; *) return 1 ;; esac
  # no shared app-server any more: the shell's own environment names another pane
  _not_under_daemon
  export AGMSG_CODEX_PANE_TTL=0
  _fix_in t-alice
  [ "$status" -ne 0 ]
  printf '%s\n' "$output" | grep -q 'fix none:no_seat_for_this_session'
  [ "$(_rec alice)" = "$before" ]
}
