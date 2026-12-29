# shellcheck shell=bash
# Helpers for the skydive ext-tool. Bash 3.2 compatible.

# The one CLI version this adapter is written against. The request text the
# CLI builds (and so the hash used to find a ticket after a crash) is this
# version's; setup refuses any other.
SKYDIVE_PINNED_VERSION="0.3.1"

_sd_conf_get() {   # <config_path> <key>
  local config_path="$1" key="$2" line
  [ -f "$config_path" ] || return 0
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$config_path" 2>/dev/null | head -1)" || true
  printf '%s' "${line#*=}"
}

# A line with every control character turned into a space.
_sd_one_line() {
  printf '%s' "$1" | tr '\000-\037\177' ' '
}

# Write <file> durably: temp file in the same directory, then rename.
_sd_write_atomic() {   # <file> <content>
  local file="$1" tmp
  tmp="${file}.tmp.$$"
  printf '%s\n' "$2" > "$tmp" && mv -f "$tmp" "$file"
}

# One ledger row = key=value lines. Loaded with builtins only (no process
# start) into r_state r_ticket r_url r_reason r_from r_answered r_task.
_sd_row_load() {   # <file>
  local line
  r_state=""; r_ticket=""; r_url=0; r_reason=""; r_from=""; r_answered=0; r_task=""
  [ -f "$1" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      state=*) r_state="${line#*=}" ;;
      ticket=*) r_ticket="${line#*=}" ;;
      url=*) r_url="${line#*=}" ;;
      reason=*) r_reason="${line#*=}" ;;
      from=*) r_from="${line#*=}" ;;
      answered=*) r_answered="${line#*=}" ;;
      task=*) r_task="${line#*=}" ;;
    esac
  done < "$1"
  return 0
}

# Run a command with a time limit, output in <out_file>. Returns the
# command's exit code, or 124 when the limit ran out (the command, which is
# this function's own child, is then stopped by PID; a CLI that starts the real
# program as a second process is why SETUP.md names the archive install). One watchdog sleep per
# call, not a polling loop: the number of process starts does not grow with
# the wait.
_sd_run_limited() {   # <seconds> <out_file> <cmd> [args...]
  local limit="$1" out="$2" pid wd rc
  shift 2
  "$@" > "$out" 2>/dev/null </dev/null &
  pid=$!
  (
    trap 'kill "$sp" 2>/dev/null; exit 0' TERM
    sleep "$limit" &
    sp=$!
    wait "$sp"
    kill "$pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  wd=$!
  wait "$pid"
  rc=$?
  kill "$wd" 2>/dev/null
  wait "$wd" 2>/dev/null
  [ "$rc" = 143 ] && rc=124
  return "$rc"
}

# base64(sha256(<text>)), what the CLI stores as requestHash.
_sd_hash() {
  printf '%s' "$1" | openssl dgst -sha256 -binary | openssl base64
}

# The exact request text CLI 0.3.1 types for <task> and ticket tag <tag>.
_sd_request_text() {   # <task> <tag> <url:0|1>
  local value="<answer>"
  [ "$3" = 1 ] && value="<original URL>"
  printf '%s' "$1 Finish by setting the task title to exactly 'OK $value $2'. Replace the angle-bracket placeholder with the exact single-line answer. On failure set title 'NO <reason> $2'. Use the task title only. Do not draw, speak, type or paste the reply into any app."
}
