#!/usr/bin/env bats
# `agmsg delivery`: agmsgd (install-wide) and this project's delivery together.
# Isolated scripts and data; nothing is registered with a real service manager,
# and agmsgd is never enabled here.

refute() {
  if "$@"; then return 1; fi
  return 0
}

setup() {
  export TEST_SKILL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/delivery-cli.XXXXXX")"
  TEST_SKILL_DIR="$(cd "$TEST_SKILL_DIR" && pwd -P)"
  cp -R "$BATS_TEST_DIRNAME/../scripts" "$TEST_SKILL_DIR/scripts"
  export SCRIPTS="$TEST_SKILL_DIR/scripts"
  mkdir -p "$TEST_SKILL_DIR/run" "$TEST_SKILL_DIR/db" "$TEST_SKILL_DIR/project"
  export AGMSG_CONFIG="$TEST_SKILL_DIR/config.json"
  export AGMSG_STORAGE_PATH="$TEST_SKILL_DIR/db"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" < "$SCRIPTS/daemon/schema.sql"
  export PROJECT="$TEST_SKILL_DIR/project"
}

_mark_daemon_ready() {
  local boot
  case "$(uname -s)" in
    Darwin) boot="$(sysctl -n kern.bootsessionuuid)" ;;
    Linux) boot="$(tr -d "[:space:]" < /proc/sys/kernel/random/boot_id 2>/dev/null || sed -n "s/^btime //p" /proc/stat)" ;;
    *) skip 'POSIX beta executor evidence' ;;
  esac
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE meta SET node_path='$(command -v node)'; UPDATE daemon_intent SET desired='on';
    UPDATE daemon_owner SET state='ready', executor_pid=$$, executor_boot_id='$boot', executor_started_at=strftime('%Y-%m-%dT%H:%M:%fZ','now');"
}

teardown() { rm -rf "$TEST_SKILL_DIR"; }

@test "delivery: the shell command is public and listed in help" {
  run bash "$SCRIPTS/agmsg" help
  grep -Fq "delivery" <<<"$output"
}

@test "delivery status: agmsgd on shows the install state and no fallback (#1810)" {
  _mark_daemon_ready
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/agmsg" delivery status --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "delivery: agmsgd (on) — notices go directly to each session that has recorded a destination" <<<"$output"
  grep -Fq "this project: agmsgd — no Monitor is armed here" <<<"$output"
  refute grep -Fq "fallback" <<<"$output"
}

@test "delivery status: agmsgd off but available says how to turn it on; no arguments mean status" {
  bash "$SCRIPTS/delivery.sh" set turn claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/agmsg" delivery --type claude-code --project "$PROJECT"
  grep -Fq "delivery: agmsgd (off) — available; turn it on with: agmsg delivery agmsgd" <<<"$output"
  grep -Fq "this project: turn" <<<"$output"
}

@test "delivery agmsgd: where daemon enable would refuse, it says why and changes nothing" {
  printf '{"storage":"jsonl"}\n' > "$AGMSG_CONFIG"
  bash "$SCRIPTS/delivery.sh" set turn claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "agmsgd is not available here" <<<"$output"
  [ "$(sqlite3 "$TEST_SKILL_DIR/run/install.db" 'SELECT desired FROM daemon_intent;')" != on ]
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "mode: turn" <<<"$output"
}

@test "delivery agmsgd: with agmsgd already on it leaves the project on agmsgd (hooks stay installed) and does not enable again" {
  _mark_daemon_ready
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  # No Monitor instruction: the project receives through agmsgd only (#1810).
  grep -Fq "agmsgd delivers to this project. This session moves to it when it restarts or runs actas; no Monitor is armed for it." <<<"$output"
  refute grep -Fq "AGMSG-DIRECTIVE" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "mode: agmsgd" <<<"$output"
  refute grep -Fq "mode: monitor" <<<"$output"
}

@test "delivery <mode>: the other modes are delivery.sh set plus a recorded choice; agmsgd stays on for the install" {
  _mark_daemon_ready
  run bash "$SCRIPTS/agmsg" delivery turn --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  refute grep -Fq "can take over once it confirms" <<<"$output"
  grep -Fq "agmsgd does not deliver to this project now (turn chosen)" <<<"$output"
  grep -Fq "agmsg daemon disable" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "mode: turn" <<<"$output"
  [ "$(cat "$TEST_SKILL_DIR/run/delivery-choice")" = "$(printf 'claude-code\t%s\tturn' "$(cd "$PROJECT" && pwd -P)")" ]
}

@test "delivery monitor: choosing monitor (legacy) is a real opt-out that status shows and a later agmsgd choice undoes" {
  _mark_daemon_ready
  run bash "$SCRIPTS/agmsg" delivery monitor --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  run bash "$SCRIPTS/agmsg" delivery status --type claude-code --project "$PROJECT"
  grep -Fq "this project: monitor (legacy) chosen — agmsgd does not deliver here" <<<"$output"
  refute grep -Fq "fallback" <<<"$output"
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$TEST_SKILL_DIR/run/delivery-choice")" -eq 1 ]
  run bash "$SCRIPTS/agmsg" delivery status --type claude-code --project "$PROJECT"
  grep -Fq "this project: agmsgd — no Monitor is armed here" <<<"$output"
  refute grep -Fq "fallback" <<<"$output"
}

@test "delivery choice: a project that never chose is untouched; agmsgd and other choices apply to their own project only" {
  other="$TEST_SKILL_DIR/other"
  mkdir -p "$other"
  _mark_daemon_ready
  bash "$SCRIPTS/agmsg" delivery monitor --type claude-code --project "$PROJECT" >/dev/null
  run bash -c '
    export SKILL_DIR="$1"; . "$1/scripts/lib/daemon-state.sh"
    for p in "$2" "$3"; do
      AGMSGD_DESIRED=on; AGMSGD_HEALTH=ready; agmsg_daemon_apply_project_choice claude-code "$p"
      echo "$p $AGMSGD_DESIRED $AGMSGD_HEALTH"
    done
    AGMSGD_DESIRED=on; AGMSGD_HEALTH=ready; agmsg_daemon_apply_project_choice codex "$2"
    echo "codex $AGMSGD_DESIRED"' _ "$TEST_SKILL_DIR" "$PROJECT" "$other"
  grep -Fq "$PROJECT off stopped" <<<"$output"
  grep -Fq "$other on ready" <<<"$output"
  grep -Fq "codex on" <<<"$output"
}

@test "delivery: an unknown value is refused" {
  run bash "$SCRIPTS/agmsg" delivery sometimes --type claude-code --project "$PROJECT"
  [ "$status" -eq 2 ]
}

@test "delivery status: turned on but not running never claims direct delivery, and says how to start it" {
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/agmsg" delivery status --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  refute grep -Fq "notices are delivered directly" <<<"$output"
  grep -Fq "agmsgd (on, but not running" <<<"$output"
  grep -Fq "start it with: agmsg delivery agmsgd" <<<"$output"
  grep -Fq "this project: agmsgd" <<<"$output"
}

@test "delivery agmsgd: turned on but not running starts it instead of only setting monitor; a failed start changes nothing" {
  # daemon.sh is replaced by a stand-in so no real service or process is started.
  cat > "$SCRIPTS/daemon.sh" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  offer) echo "agmsgd=not-running reason=executor unavailable" ;;
  start) echo start >> "$STUB_LOG"; [ -z "${STUB_START_FAILS:-}" ] ;;
esac
STUB
  export STUB_LOG="$TEST_SKILL_DIR/stub.log"
  bash "$SCRIPTS/delivery.sh" set turn claude-code "$PROJECT" >/dev/null
  STUB_START_FAILS=1 run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 1 ]
  grep -Fq "could not be started" <<<"$output"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "mode: turn" <<<"$output"
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(grep -c start "$STUB_LOG")" -eq 2 ]
  # The stand-in start leaves the intent as a real start would.
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  grep -Fq "mode: agmsgd" <<<"$output"
  refute grep -Fq "mode: monitor" <<<"$output"
}

@test "delivery.sh status: leftover Monitor hooks on a project with no choice, agmsgd on, read as agmsgd (#1819)" {
  _mark_daemon_ready
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | sed -n 1p | cut -c1-13)" = "mode: agmsgd " ]
  refute grep -Fq "mode: monitor" <<<"$output"
  grep -Fq "no Monitor is started" <<<"$output"
}

@test "delivery.sh status: a recorded agmsgd choice reads as agmsgd even while agmsgd is stopped, and says so" {
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  printf 'claude-code\t%s\tagmsgd\n' "$(cd "$PROJECT" && pwd -P)" > "$TEST_SKILL_DIR/run/delivery-choice"
  sqlite3 "$TEST_SKILL_DIR/run/install.db" "UPDATE daemon_intent SET desired='on';"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  [ "$(printf '%s\n' "$output" | sed -n 1p | cut -c1-13)" = "mode: agmsgd " ]
  grep -Fq "not confirmed running" <<<"$output"
}

@test "delivery.sh status: agmsgd chosen but turned off still reads mode: agmsgd, with a note saying it is off (#1820, 2026-11-20 unification)" {
  # 2026-11-20 decision: the choice alone decides the mode, same as
  # watch.sh's own agmsg_type_mode_is_agmsgd check -- a status that fell
  # back to the hooks' mode merely because agmsgd was off disagreed with
  # watch.sh, which stops itself on this same explicit choice regardless
  # of daemon health.
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  printf 'claude-code\t%s\tagmsgd\n' "$(cd "$PROJECT" && pwd -P)" > "$TEST_SKILL_DIR/run/delivery-choice"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  [ "$(printf '%s\n' "$output" | sed -n 1p)" = "mode: agmsgd (agmsgd is turned off; turn it on with: agmsg delivery agmsgd)" ]
}

@test "delivery.sh status: monitor, turn, both and off choices keep their own mode while agmsgd is on" {
  _mark_daemon_ready
  local m
  for m in monitor turn both; do
    bash "$SCRIPTS/delivery.sh" set "$m" claude-code "$PROJECT" >/dev/null
    printf 'claude-code\t%s\t%s\n' "$(cd "$PROJECT" && pwd -P)" "$m" > "$TEST_SKILL_DIR/run/delivery-choice"
    run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
    [ "$(printf '%s\n' "$output" | sed -n 1p)" = "mode: $m" ]
  done
  bash "$SCRIPTS/delivery.sh" set off claude-code "$PROJECT" >/dev/null
  printf 'claude-code\t%s\toff\n' "$(cd "$PROJECT" && pwd -P)" > "$TEST_SKILL_DIR/run/delivery-choice"
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  [ "$(printf '%s\n' "$output" | sed -n 1p | cut -c1-9)" = "mode: off" ]
}

@test "delivery.sh status: agmsgd off and no choice keeps the hooks file's mode" {
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  run bash "$SCRIPTS/delivery.sh" status claude-code "$PROJECT"
  [ "$(printf '%s\n' "$output" | sed -n 1p)" = "mode: monitor" ]
}

@test "claude-code SKILL: the default action names the deciding command and never starts a Monitor on agmsgd or native delivery (#1819)" {
  local f
  for f in "$BATS_TEST_DIRNAME/../SKILL.md"; do
    line="$(grep -F 'Ensure monitor is running first.' "$f")"
    grep -Fq 'agmsg delivery status' <<<"$line"
    grep -Fq 'this project:' <<<"$line"
    grep -Fq 'Start no Monitor when it says `agmsgd`' <<<"$line"
    grep -Fq 'native delivery' <<<"$line"
  done
  # actas step 5d and the drop variant both handle `mode: agmsgd`.
  [ "$(grep -c '\*\*`mode: agmsgd ...`\*\*' "$BATS_TEST_DIRNAME/../SKILL.md")" -eq 2 ]
}

@test "delivery status (CLI): agmsgd chosen but turned off still reports agmsgd, with a note that it is off (#1820, 2026-11-20 unification)" {
  bash "$SCRIPTS/delivery.sh" set monitor claude-code "$PROJECT" >/dev/null
  printf 'claude-code\t%s\tagmsgd\n' "$(cd "$PROJECT" && pwd -P)" > "$TEST_SKILL_DIR/run/delivery-choice"
  run bash "$SCRIPTS/agmsg" delivery status --type claude-code --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "this project: agmsgd" <<<"$output"
  refute grep -Fq "this project: monitor (legacy)" <<<"$output"
  grep -Fq "mode: agmsgd (agmsgd is turned off; turn it on with: agmsg delivery agmsgd)" <<<"$output"
}

@test "delivery agmsgd: a Codex project gets agmsgd's own result, not monitor-mode setup text or a shim instruction" {
  _mark_daemon_ready
  run bash "$SCRIPTS/agmsg" delivery agmsgd --type codex --project "$PROJECT"
  [ "$status" -eq 0 ]
  grep -Fq "This session keeps its current delivery" <<<"$output"
  refute grep -Fq "Codex monitor is enabled" <<<"$output"
  refute grep -Fq "shell function" <<<"$output"
  refute grep -Fq "codex-shim" <<<"$output"
  refute grep -Fq "codex-monitor-beta" <<<"$output"
  refute grep -Fq "Delivery mode set to" <<<"$output"
  run bash "$SCRIPTS/agmsg" delivery status --type codex --project "$PROJECT"
  grep -Fq "this project: agmsgd" <<<"$output"
}

@test "delivery monitor: a Codex project still gets the monitor setup text" {
  _mark_daemon_ready
  run bash "$SCRIPTS/agmsg" delivery monitor --type codex --project "$PROJECT"
  grep -Fq "Codex monitor is enabled" <<<"$output"
}
