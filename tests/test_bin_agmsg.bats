#!/usr/bin/env bats

BIN="$BATS_TEST_DIRNAME/../bin/agmsg.js"

@test "bin/agmsg.js: --help lists install and daemon and exits 0" {
  run node "$BIN" --help
  [ "$status" -eq 0 ]
  grep -Fq -- "agmsg install" <<<"$output"
  grep -Fq -- "agmsg daemon" <<<"$output"
}

# `agmsg` with no arguments: installs when this machine has no install at all
# (the README's first command is a bare `npx agmsg`), prints usage otherwise.
# The fake curl writes a setup.sh that reports how it was run, so nothing
# reaches the network. HOME and USERPROFILE both point at the test's own home.
_bare_run() {
  local home="$1"
  local bin="$BATS_TEST_TMPDIR/stub"
  mkdir -p "$bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'out=""; while [ $# -gt 0 ]; do [ "$1" = -o ] && { out="$2"; shift; }; shift; done' \
    "printf '%s\n' '#!/usr/bin/env bash' 'echo \"SETUP_RAN args=[\$*] ref=\$AGMSG_REF\"' 'exit 5' > \"\$out\"" \
    "touch '$bin/.curl-called'" > "$bin/curl"
  chmod +x "$bin/curl"
  run env -u AGMSG_CMD HOME="$home" USERPROFILE="$home" PATH="$bin:$PATH" node "$BIN"
}

@test "bin/agmsg.js: no arguments with an empty HOME runs the install, as install does" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home"
  _bare_run "$home"
  [ "$status" -eq 5 ]
  grep -Fq -- "agmsg: downloading installer for " <<<"$output"
  grep -Fq -- "SETUP_RAN args=[] ref=v" <<<"$output"
}

@test "bin/agmsg.js: no arguments with a default install prints usage, exit 2, no install" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills/agmsg/scripts"
  touch "$home/.agents/skills/agmsg/scripts/agmsg"
  _bare_run "$home"
  [ "$status" -eq 2 ]
  grep -Fq -- "Usage:" <<<"$output"
  grep -Fq -- "npx agmsg install" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/stub/.curl-called" ]
}

@test "bin/agmsg.js: no arguments with only a named install prints usage, exit 2, no install" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills/mine/scripts" "$home/.agents/skills/unrelated-skill"
  touch "$home/.agents/skills/mine/scripts/agmsg"
  _bare_run "$home"
  [ "$status" -eq 2 ]
  grep -Fq -- "Usage:" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/stub/.curl-called" ]
}

@test "bin/agmsg.js: no arguments with a damaged default install is not overwritten" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills/agmsg/db"
  _bare_run "$home"
  [ "$status" -eq 2 ]
  grep -Fq -- "Usage:" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/stub/.curl-called" ]
}

@test "bin/agmsg.js: no arguments with a dangling default link is not overwritten" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills"
  ln -s "$BATS_TEST_TMPDIR/gone" "$home/.agents/skills/agmsg"
  _bare_run "$home"
  [ "$status" -eq 2 ]
  grep -Fq -- "Usage:" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/stub/.curl-called" ]
}

@test "bin/agmsg.js: no arguments with an unreadable skills directory does not install" {
  [ "$(id -u)" != 0 ] || skip "root reads any directory"
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills"
  chmod 000 "$home/.agents/skills"
  _bare_run "$home"
  chmod 755 "$home/.agents/skills"
  [ "$status" -eq 2 ]
  grep -Fq -- "Usage:" <<<"$output"
  [ ! -e "$BATS_TEST_TMPDIR/stub/.curl-called" ]
}

@test "bin/agmsg.js: no arguments with another skill but no agmsg install still installs" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home/.agents/skills/other-skill/scripts"
  touch "$home/.agents/skills/other-skill/scripts/run.sh"
  _bare_run "$home"
  [ "$status" -eq 5 ]
  grep -Fq -- "SETUP_RAN args=[]" <<<"$output"
}

@test "bin/agmsg.js: the not-installed line names npx agmsg install" {
  local home="$BATS_TEST_TMPDIR/home"
  mkdir -p "$home"
  run env -u AGMSG_CMD HOME="$home" USERPROFILE="$home" node "$BIN" team
  [ "$status" -eq 2 ]
  grep -Fq -- "  npx agmsg install" <<<"$output"
}

@test "bin/agmsg.js: the runtime is handed the arguments unchanged and its exit status comes back" {
  local rt="$BATS_TEST_TMPDIR/agmsg"
  cat > "$rt" <<'RT'
#!/usr/bin/env bash
printf 'argc=%s\n' "$#"
for a in "$@"; do printf '[%s]\n' "$a"; done
exit 7
RT
  run node -e 'require(process.argv[1]).runRuntime(process.argv[2], ["daemon", "two words", "日本語", "it'"'"'s"])' "$BIN" "$rt"
  [ "$status" -eq 7 ]
  grep -Fq -- "argc=4" <<<"$output"
  grep -Fq -- "[two words]" <<<"$output"
  grep -Fq -- "[日本語]" <<<"$output"
  grep -Fq -- "[it's]" <<<"$output"
}

# Which install the entry hands off to: the default one, or the one AGMSG_CMD
# names -- and a named install that is missing must never fall back.
@test "bin/agmsg.js: install resolution (default, AGMSG_CMD, no fallback, several candidates)" {
  local root="$BATS_TEST_TMPDIR/skills"
  mkdir -p "$root/other/scripts" "$root/third/scripts"
  touch "$root/other/scripts/agmsg" "$root/third/scripts/agmsg"

  # No default install, two others: list them, choose nothing.
  run node -e 'const r=require(process.argv[1]).resolveRuntime({}, process.argv[2]); console.log(JSON.stringify(r))' "$BIN" "$root"
  grep -Fq -- '"error":true' <<<"$output"
  grep -Fq -- "other" <<<"$output"
  grep -Fq -- "third" <<<"$output"

  # Named install: used.
  run node -e 'const r=require(process.argv[1]).resolveRuntime({AGMSG_CMD:"other"}, process.argv[2]); console.log(r.runtime)' "$BIN" "$root"
  [ "$output" = "$root/other/scripts/agmsg" ]

  # Named install that does not exist: an error, even though a default exists.
  mkdir -p "$root/agmsg/scripts"; touch "$root/agmsg/scripts/agmsg"
  run node -e 'const r=require(process.argv[1]).resolveRuntime({AGMSG_CMD:"missing"}, process.argv[2]); console.log(JSON.stringify(r))' "$BIN" "$root"
  grep -Fq -- '"error":true' <<<"$output"

  # Default install present and no AGMSG_CMD: the default.
  run node -e 'const r=require(process.argv[1]).resolveRuntime({}, process.argv[2]); console.log(r.runtime)' "$BIN" "$root"
  [ "$output" = "$root/agmsg/scripts/agmsg" ]

  # A name that is not a plain install name is refused.
  run node -e 'const r=require(process.argv[1]).resolveRuntime({AGMSG_CMD:"../x"}, process.argv[2]); console.log(JSON.stringify(r))' "$BIN" "$root"
  grep -Fq -- '"error":true' <<<"$output"
}

@test "bin/agmsg.js: installer progress is visible before the network fetch" {
  local bin="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$bin"
  cat > "$bin/curl" <<'SH'
#!/usr/bin/env bash
printf 'fetch-started\n'
exit 41
SH
  chmod +x "$bin/curl"
  run bash -c 'PATH="$1:$PATH" node "$2" install --update 2>&1' _ "$bin" "$BIN"
  [ "$status" -eq 41 ]
  grep -q '^agmsg: downloading installer for ' <<< "${lines[0]}"
  [ "${lines[1]}" = 'fetch-started' ]
}
