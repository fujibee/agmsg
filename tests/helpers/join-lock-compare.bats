#!/usr/bin/env bats
# Copy to tests/test_join_lock_compare_probe.bats in each isolated checkout.
# Diagnostic copy of test_team.bats's twelve-join case; no lock code changes.
load test_helper

setup() {
  setup_test_env
  export AGMSG_AGENT_PID=""
  : "${AGMSG_JOIN_LOCK_TRACE_DIR:?a trace directory outside the fixture is required}"
  mkdir -p "$AGMSG_JOIN_LOCK_TRACE_DIR"
}

lock_snapshot() {
  python3 - "$TEST_SKILL_DIR/teams/race" "$AGMSG_JOIN_LOCK_TRACE_DIR/$1.json" <<'PY'
import json, os, pathlib, socket, sys, time
root = pathlib.Path(sys.argv[1])
now = time.time()
result = {"at": now, "host": socket.gethostname(), "team_directory": str(root), "entries": []}
paths = sorted(root.glob(".config.lock*")) if root.exists() else []
for entry in list(paths):
    if entry.is_dir():
        paths.extend(sorted(entry.iterdir()))
for entry in paths:
    row = {"path": str(entry)}
    try:
        stat = entry.lstat()
        row.update(age_seconds=now-stat.st_mtime, mode=oct(stat.st_mode & 0o777), size=stat.st_size)
        if entry.is_file():
            text = entry.read_text(errors="replace")
            row["record"] = text
            for line in text.splitlines():
                if line.startswith("pid "):
                    try:
                        pid = int(line[4:])
                        row["pid"] = pid
                        try:
                            os.kill(pid, 0)
                            row["pid_alive"] = True
                        except ProcessLookupError:
                            row["pid_alive"] = False
                        except PermissionError:
                            row["pid_alive"] = "permission_denied"
                        proc = pathlib.Path(f"/proc/{pid}/stat")
                        if proc.exists():
                            row["proc_stat"] = proc.read_text()
                    except ValueError:
                        row["pid_parse_error"] = line
    except OSError as error:
        row["error"] = str(error)
    result["entries"].append(row)
pathlib.Path(sys.argv[2]).write_text(json.dumps(result, indent=2)+"\n")
PY
}

teardown() {
  lock_snapshot teardown
  teardown_test_env
}

@test "join: concurrent joins to the same team do not lose registrations (#141), diagnostic copy" {
  export AGMSG_LOCK_SECONDS=60
  export AGMSG_LOCK_TRIES=20000
  skip_on_windows "Linux lock comparison only"
  local n=12 i rc failed=0
  if bash "$SCRIPTS/join.sh" race seed claude-code /tmp/seed >"$AGMSG_JOIN_LOCK_TRACE_DIR/seed.stdout" 2>"$AGMSG_JOIN_LOCK_TRACE_DIR/seed.stderr"; then
    :
  else
    rc=$?
    printf '%s\n' "$rc" > "$AGMSG_JOIN_LOCK_TRACE_DIR/seed.status"
    lock_snapshot seed-failure
    return "$rc"
  fi
  local pids=()
  for i in $(seq 1 "$n"); do
    (
      date -u +%s.%N > "$AGMSG_JOIN_LOCK_TRACE_DIR/agent$i.started"
      if bash "$SCRIPTS/join.sh" race "agent$i" claude-code "/tmp/p$i" >"$AGMSG_JOIN_LOCK_TRACE_DIR/agent$i.stdout" 2>"$AGMSG_JOIN_LOCK_TRACE_DIR/agent$i.stderr" 3>&-; then rc=0; else rc=$?; fi
      date -u +%s.%N > "$AGMSG_JOIN_LOCK_TRACE_DIR/agent$i.ended"
      printf '%s\n' "$rc" > "$AGMSG_JOIN_LOCK_TRACE_DIR/agent$i.status"
      if [ "$rc" -ne 0 ]; then lock_snapshot "agent$i-exit-failure"; fi
      exit "$rc"
    ) &
    pids+=($!)
  done
  for i in $(seq 1 "$n"); do
    if wait "${pids[$((i-1))]}"; then :; else
      failed=$((failed+1))
      lock_snapshot "agent$i-failure"
    fi
  done
  lock_snapshot after-joins
  [ "$failed" -eq 0 ]
  local cfg="$TEST_SKILL_DIR/teams/race/config.json"
  run sqlite_mem "SELECT count(*) FROM json_each(json_extract(CAST(readfile('$(rf "$cfg")') AS TEXT), '\$.agents'));"
  printf '%s\n' "$output" > "$AGMSG_JOIN_LOCK_TRACE_DIR/registered-count"
  [ "$status" -eq 0 ]
  [ "$output" -eq $((n + 1)) ]
}
