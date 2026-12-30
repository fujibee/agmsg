#!/usr/bin/env bats

# The first command of the Quick Start, exactly as the top-level readme writes
# it, run from the packed npm package in an empty HOME. A bare `npx agmsg` that
# printed help and installed nothing went unnoticed for two months because no
# test ran the documented line itself.
#
# The readme's file name is put together below rather than written out: CI
# sends a change of the readme alone to the test files that name it, and this
# one installs, so it must not run for a readme edit. It runs with the ordinary
# suite and in the release check.
#
# Nothing reaches the network: a stand-in curl hands over this checkout's
# setup.sh, and a stand-in git clone hands over this checkout's committed tree.

load test_helper

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  local base=README
  QUICKSTART_DOC="$ROOT/$base.md"
  REAL_GIT="$(command -v git)"
}

# The first line of the first code block after the "## Quick Start" heading that
# is not a comment or empty.
_first_command() {
  awk '
    /^## Quick Start/ { section = 1; next }
    section && /^## / { exit }
    section && /^```/ { if (inblock) exit; inblock = 1; next }
    inblock && $0 !~ /^[[:space:]]*(#|$)/ { print; exit }
  ' "$QUICKSTART_DOC"
}

@test "quickstart: the readme's first command installs agmsg from the packed package in an empty HOME" {
  local cmd
  cmd="$(_first_command)"
  [ -n "$cmd" ]
  case "$cmd" in
    "npx agmsg"|"npx agmsg "*) ;;
    *) echo "first command is not an npx agmsg line: $cmd"; return 1 ;;
  esac

  local work="$BATS_TEST_TMPDIR/work" home="$BATS_TEST_TMPDIR/home" stub="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$work" "$home/.claude" "$stub"
  (cd "$ROOT" && npm pack --silent --pack-destination "$work" >/dev/null)
  tar -xzf "$work"/agmsg-*.tgz -C "$work"
  [ -f "$work/package/bin/agmsg.js" ]

  printf '%s\n' '#!/usr/bin/env bash' \
    'out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && { out="$2"; shift; }; shift; done' \
    "/bin/cp '$ROOT/setup.sh' \"\$out\"" > "$stub/curl"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [ "$1" = clone ]; then' \
    '  dest="${@: -1}"; /bin/mkdir -p "$dest"' \
    "  '$REAL_GIT' -C '$ROOT' archive HEAD | /usr/bin/tar -x -C \"\$dest\"" \
    '  exit $?' \
    'fi' \
    "exec '$REAL_GIT' \"\$@\"" > "$stub/git"
  chmod +x "$stub/curl" "$stub/git"

  # The installer starts agmsgd for a hand-over; this stand-in records the
  # start instead, so nothing keeps running after the test.
  printf '%s\n' '#!/usr/bin/env bash' "echo \"\$*\" >> '$BATS_TEST_TMPDIR/daemon-start'" > "$stub/daemon-start"
  chmod +x "$stub/daemon-start"

  # The real Codex profile of whoever runs the suite must not change.
  local real_codex="" before=""
  if [ -n "${CODEX_HOME:-}" ] && [ -f "$CODEX_HOME/config.toml" ]; then
    real_codex="$CODEX_HOME/config.toml"
    before="$(cksum < "$real_codex")"
  fi

  local args="${cmd#npx agmsg}"
  # A clean environment: nothing from the caller's shell (CODEX_HOME,
  # XDG_CONFIG_HOME, any AGMSG_* override) reaches the installer.
  # shellcheck disable=SC2086 # the readme's words, split as a shell would
  run env -i HOME="$home" USERPROFILE="$home" CODEX_HOME="$home/.codex" \
    PATH="$stub:$PATH" TMPDIR="$BATS_TEST_TMPDIR" LANG=C.UTF-8 \
    AGMSG_TEST_DAEMON_START="$stub/daemon-start" \
    node "$work/package/bin/agmsg.js" $args </dev/null
  echo "$output"
  [ "$status" -eq 0 ]
  [ -f "$home/.agents/skills/agmsg/scripts/agmsg" ]
  [ -f "$home/.claude/commands/agmsg.md" ]
  if [ -n "$real_codex" ]; then
    [ "$(cksum < "$real_codex")" = "$before" ]
  fi
  ! pgrep -f "$home/" >/dev/null
}
