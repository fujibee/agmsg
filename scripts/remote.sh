#!/usr/bin/env bash
set -euo pipefail

# Usage:
#   remote.sh connect --endpoint <url> [--e2ee|--plain] [--encrypted-only] <team>
#   remote.sh pull --endpoint <url> [--e2ee] [--team-id <uuid>] <team>
#   remote.sh unlock <team> --bundle <file> --confirm-digest <sha256>
#   remote.sh unlock <team> --snapshot <file> (--identity <file>|--identity-stdin)
#     [--confirm-digest <sha256>]
#   remote.sh unlock <team> --authenticated-bundle-stdin
#     Read the exact bundle bytes from stdin after the invoking program has
#     authenticated them end to end. remote.sh does not authenticate this input.
#     Use only with an authenticator that verifies integrity and binds the
#     expected team/context. This mode replaces, and must not be combined with,
#     --bundle or --confirm-digest.
#
#     This is not a bypass of the digest check: it switches the authentication
#     authority from a live human digest comparison to an upstream AEAD verifier.
#     remote.sh cannot prove that verifier ran, and does not pretend to — that
#     limit is the caller's contract, not a hidden assumption. Reserved for the
#     disaster-recovery route (see docs/remote-disaster-recovery.md); ordinary
#     onboarding and the courier `fetch` path use --bundle/--confirm-digest.
#   remote.sh status [<team>] [--json]
#   remote.sh sync start <team>
#   remote.sh sync restart <team>
#   remote.sh sync stop <team>
#   remote.sh reprocess <team>
#   remote.sh disconnect <team>
#   remote.sh forget [--yes] <team>
#
# Team-scoped cloud/self-hosted sync connection. The OSS CLI never assumes or
# defaults to a server, so <endpoint> is always required. `connect` registers a
# local team directly; reaching the server is the permission. `pull` clones a
# remote team into an empty local team. An encrypted pull remains locked until
# `unlock` confirms the handed authority and starts the background sync engine.

# `${BASH_SOURCE[0]}` rather than `$0`, so this resolves the same whether the
# file is executed or sourced. Sourcing is what lets a test call the internal
# functions directly; with `$0` it resolved to the sourcing shell and every
# `source "$SCRIPT_DIR/lib/..."` below failed (#762).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
CONNECTION_ROOT="${AGMSG_SYNC_CONNECTION_DIR:-$SKILL_DIR}"

# Set by _remote_agmsgd_ensure_running when agmsgd could not be started; read by
# connect and pull for their summary line. Assigned here so the environment
# cannot supply it.
_REMOTE_AGMSGD_NOT_STARTED=""

# Whether the caller of _remote_sync_engine_start already holds this team's lock.
#
# Assigned unconditionally, NOT `${VAR:-0}`: the point of the flag is that it
# cannot be supplied from outside. An exported variable of this name from a
# parent process would otherwise make the engine start skip its own locking and
# run the check-then-act unserialised -- the failure this flag exists to prevent,
# handed to anything upstream that sets a name (#762).
_REMOTE_ENGINE_CALLER_HOLDS_LOCK=0
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/registry-lock.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/validate.sh"
# shellcheck source=lib/operator-guidance.sh
source "$SCRIPT_DIR/lib/operator-guidance.sh"
# shellcheck source=lib/shquote.sh
source "$SCRIPT_DIR/lib/shquote.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/require-python3.sh"
# shellcheck source=lib/require-jq.sh
source "$SCRIPT_DIR/lib/require-jq.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/node.sh"
source "$SCRIPT_DIR/lib/age.sh"
# For _agmsg_pid_alive_local — the one piece of watch.sh's daemon plumbing that
# is already a shared, reusable helper. The LOCAL probe, because every pid this
# file checks is one it minted itself (#652); see the lifecycle note below. The rest of the sync engine's lifecycle
# (below) is written here rather than shared, because watch.sh's is inline and
# keyed on watcher-only concepts (session/actas) this engine does not have.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/instance-id.sh"
# agmsg_sha256 -- the age-v1 checkpoint below is a SHA-256 of the snapshot, and
# `shasum` is absent in Git for Windows' Git Bash.
# shellcheck source=lib/hash.sh
source "$SCRIPT_DIR/lib/hash.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/env-markers.sh"
# The durable "down or degraded" record shown by doctor and at session start.
# shellcheck source=lib/down-notice.sh
source "$SCRIPT_DIR/lib/down-notice.sh"
# storage-full-notice.sh is sourced lazily, only inside status's own
# over_capacity branch below.

TEAMS_DIR="$CONNECTION_ROOT/teams"
CRED_ROOT="$CONNECTION_ROOT/run/remote-credentials"
# Only `reapprove --link-only` sets this, for its own flow; a value from the caller's environment is never honoured.
REMOTE_DEVICE_LINK_ONLY=0
# 1 when `connect --e2ee` was given: the device code request then names its team in "e2ee_team_ids" (an ordinary connect sends an empty list).
REMOTE_DEVICE_E2EE=0
# Set by a command that asks for a new approval for a team that is already bound (reapprove): the kind that
# binding records, own, default, or unrecorded (an older connect). The request then says what the binding
# says: an own team's id is also listed as its own, a default team sends the empty list, and an unrecorded
# team sends no field at all (nothing is written for it). Empty outside such a command.
REMOTE_DEVICE_TEAM_KIND=""
# Set only while cmd_connect runs, to own/default/empty: the Agmsg-Team-Mode value for every
# request this connect sends that also carries Agmsg-Team-ID, INCLUDING the ones sent before
# the binding exists -- those are the requests that can claim the team (the first request
# naming a new team id is the claim), so they cannot wait for a stored field that is not
# written yet. A request outside a connect that has no stored team_mode to read sends none,
# which is correct: either the team was never bound against a server naming this feature, or
# (a pull's bootstrap read) the team is already claimed and nothing here needs to claim it
# again. Read by _remote_team_header_lines below; nothing else should read or set it.
_REMOTE_CONNECT_TEAM_MODE=""

_agmsg_sqlesc() { printf %s "$1" | LC_ALL=C sed "s/'/''/g"; }

# How many members this machine can actually name.
#
# The same `$.agents` map `team.sh` prints from, counted rather than listed. A
# roster materialises from `member_joined` events in the message stream, so on a
# machine that pulled before any connected engine pushed them this is 0 while
# the server's membership is not (#743).
_remote_local_roster_count() {
  local cfg="$1" escaped
  [ -f "$cfg" ] || { echo 0; return; }
  escaped=$(LC_ALL=C sed "s/'/''/g" "$cfg")
  _remote_sql "SELECT COALESCE((SELECT count(*) FROM
    json_each(json_extract('$escaped', '\$.agents'))), 0);"
}

_remote_team_config() { printf '%s' "$TEAMS_DIR/$1/config.json"; }
_remote_sync_config_file() {
  local encoded
  # A name made only of A-Z a-z 0-9 . _ - encodes to itself: no process for it. Any other
  # name goes the long way below.
  case "$1" in
    ''|*[!A-Za-z0-9._-]*) ;;
    *) printf '%s/remote-sync/%s.json' "$(agmsg_storage_dir)" "$1"; return 0 ;;
  esac
  encoded="$(python3 -c \
    "import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=\"-_.!~*'()\"))" \
    "$1")"
  printf '%s/remote-sync/%s.json' "$(agmsg_storage_dir)" "$encoded"
}

# _remote_sql <statement>: one in-memory sqlite statement, given on standard
# input so that nothing it contains (a document that names a secret) is ever an
# argument of the sqlite3 process.
_remote_sql() { agmsg_sqlite_mem_stdin <<< "$1"; }

# A document is spliced into the statement as a genuine SQL string literal,
# NOT bound via `.param set`: the sqlite3 shell's dot-command tokenizer does not
# honour SQL '' escaping (unlike a real SQL statement's string literals), so
# `.param set :json '...'` silently mis-parses as soon as the config
# contains any single quote (#87 cluster; see resolve-project.sh's
# `resolve_team` for the same caveat, and PR #482 for the sibling-script fix
# this mirrors -- e.g. a remote_team_name containing an apostrophe, which
# _remote_commit below stores as ordinary, unremarkable JSON text). The
# statement then goes to sqlite on standard input, never as an argument, and the
# helpers that pick one field out of a document hand sqlite the document as a
# private file (a document that names a secret is written to disk for the
# length of one call, 0600, then removed) rather than as text in the statement.
_remote_read_config_field() {
  local cfg="$1" path="$2"
  [ -f "$cfg" ] || { echo "null"; return; }
  # sqlite reads the team config from the file; the server address in it is
  # never put in an argument.
  _remote_sql "SELECT json_extract(CAST(readfile('$(agmsg_sql_readfile_path "$cfg")') AS TEXT), '$path');"
}

# Bootstrap a brand-new local team dir/config, mirroring join.sh's own
# initial-config shape exactly (no agents registered yet — connect only
# establishes the sync binding, not an agent identity in the team).
_remote_ensure_team() {
  local team="$1" cfg initial
  cfg="$(_remote_team_config "$team")"
  mkdir -p "$TEAMS_DIR/$team"
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  if [ ! -f "$cfg" ]; then
    initial=$(printf '{\n  "name": "%s",\n  "team_id": "%s",\n  "agents": {},\n  "created_at": "%s"\n}' \
      "$team" "$(compat_uuid7)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)")
    agmsg_write_atomic "$cfg" "$initial"
  fi
  agmsg_lock_release
}

# Decide whether an endpoint may be spoken to over plaintext http. Delegates to
# a real URL parser — a shell glob/prefix check here was bypassable by
# http://127.0.0.1.evil.com, http://localhost.evil.com, and the userinfo trick
# http://localhost@evil.com, all of which matched a naive
# `http://127.0.0.1*`/`http://localhost*` case pattern while actually pointing
# at a different host (remote-connect review findings B6/R2).
#
# The rule is "IP literal in a private range", not "loopback" (#717). The
# bypasses above are all NAMES that read like a safe host; a literal is the
# address itself, so a LAN address over http is allowed and does not need a
# tunnel to a loopback port. This adapter calls the same implementation that
# continued sync uses; keeping a second parser here caused the two paths to
# disagree on five URL forms (#722).
#
# What plaintext costs, stated where it is decided: the client sends no
# credential (there is no Authorization header), so what crosses in the clear
# is the message bodies of a team synced with cipher `none`. Under --e2ee the
# contents are sealed before they leave the machine.
# _remote_validate_endpoint <endpoint> [sealed]: with "sealed" (an age-v1
# team: --e2ee, or a binding connected with age-v1) any http:// address is
# accepted; malformed endpoints are refused either way. Decided before any
# request, from what this machine already knows.
_remote_validate_endpoint() {
  local node
  node="$(agmsg_resolve_node)"
  # The address goes in on stdin, never in argv: a process list is readable by
  # every user on the machine.
  if [ "${2:-}" = sealed ]; then
    printf '%s' "$1" | "$node" "$SCRIPT_DIR/internal/validate-endpoint.mjs" --sealed --stdin
  else
    printf '%s' "$1" | "$node" "$SCRIPT_DIR/internal/validate-endpoint.mjs" --stdin
  fi
}

# An endpoint, safe to print. Keeps the scheme, host and port; DROPS everything
# else, and the list of what it drops is the point of this function:
#
#   path      — the host and port name the destination; a path is not needed
#               for that and can carry more than a pasted log should.
#   userinfo  — `scheme://user:pass@host` puts a credential before the host, so
#               a "host and port only" rule that forgets it prints the password.
#   query, fragment — no current endpoint carries either, and that is exactly
#               why they would be missed when one does.
#
# The caller keeps the team name in the message. That is what makes host-only
# enough to identify the destination: a team has one endpoint, so `team 'X' to
# host:port` names it exactly without naming the secret.
_remote_endpoint_display() {
  local url="$1" scheme rest
  case "$url" in
    *://*) scheme="${url%%://*}://"; rest="${url#*://}" ;;
    *) scheme=""; rest="$url" ;;
  esac
  # Cut the path/query/fragment FIRST. Doing userinfo first would let an `@`
  # inside a path decide where the host ends.
  rest="${rest%%/*}"; rest="${rest%%\?*}"; rest="${rest%%#*}"
  rest="${rest##*@}"
  printf '%s%s' "$scheme" "$rest"
}

# Read an interactive value without coupling it to the token transport.
# `connect --token-stdin` intentionally consumes fd 0 through EOF before the
# E2EE bootstrap starts. In a real terminal the choice/identity must therefore
# come from the controlling TTY; otherwise the secure token path can only see
# EOF and silently takes the abort branch. Non-interactive callers retain the
# historical fd-0 fallback.
_remote_prompt_read() {
  local output_var="$1" prompt="$2" silent="${3:-0}" value="" \
    echo_newline=0 read_flags=(-r)
  [ "$silent" -eq 1 ] && read_flags+=(-s)
  if [ -r /dev/tty ] && [ -w /dev/tty ] && ( : </dev/tty ) 2>/dev/null; then
    echo_newline=1
    printf '%s' "$prompt" >/dev/tty
    IFS= read "${read_flags[@]}" value </dev/tty || {
      [ "$silent" -eq 1 ] && printf '\n' >/dev/tty
      printf -v "$output_var" '%s' ""
      return 1
    }
  else
    [ -t 0 ] && echo_newline=1
    IFS= read "${read_flags[@]}" -p "$prompt" value || {
      [ "$silent" -eq 1 ] && [ "$echo_newline" -eq 1 ] && printf '\n' >&2
      printf -v "$output_var" '%s' ""
      return 1
    }
  fi
  if [ "$silent" -eq 1 ] && [ "$echo_newline" -eq 1 ]; then
    if [ -r /dev/tty ] && [ -w /dev/tty ]; then
      printf '\n' >/dev/tty
    else
      printf '\n' >&2
    fi
  fi
  printf -v "$output_var" '%s' "$value"
}

# --- doctor ------------------------------------------------------------

# Standalone, read-only, always-safe-to-run preflight: no
# token, no state change, safe whether or not the team is already connected.
# Currently just the age-binary-presence check (§8) — the natural home for
# any future preflight check added later.
# WHICH DIRECTORY TO REMOVE — the thing that was missing (#865).
#
# A registry lock left behind by a killed process is never broken by anything:
# nothing expires, nothing sweeps, and acquire waits out its budget and fails
# with `timed out acquiring registry lock`, which describes contention. The
# operator's next move is to look for the process holding it; there is no
# process, and no message anywhere names the directory to remove. A machine in
# that state cannot get itself out.
#
# This REPORTS and removes nothing. The report alone ends "cannot recover":
# it says which team, what the lock records, whether that process is running,
# and prints the removal as a line to paste. Sweeping automatically is a
# separate decision with a worse failure mode — a wrong verdict takes a lock
# away from a process that is using it — and it is not made here.
#
# Not a check, so no `[x]`/`[ ]` and no effect on the exit code: a lock that
# exists is not a failed prerequisite, and a doctor that exits non-zero because
# a team is busy would be wrong every time somebody is joining.
# One lock, reported. Split out so the two ways of finding them — a named team,
# or a sweep — share this body and neither has to feed a loop from a string.
# Joining the paths into one variable and reading it back would mean either an
# unquoted heredoc, which runs command substitution on a team name, or unquoted
# word splitting, which globs one.
_remote_doctor_one_lock() {
  local lock="$1" team holder pid state q
  [ -d "$lock" ] || return 0
  team="${lock%/.config.lock}"
  team="${team##*/}"
  if [ "$shown" -eq 0 ]; then
    echo "Registry locks:"
    shown=1
  fi
  holder="$lock.holder"
  pid=""
  [ -f "$holder" ] && pid="$(sed -n 's/^pid //p' "$holder" 2>/dev/null | head -1)"
  # THREE ANSWERS, NOT TWO. "held" and "the holder is gone" are what the
  # operator acts on; "cannot tell" is neither — a lock this could not ask
  # about, and saying it is gone would be a guess. The guess that costs is the
  # one that calls a live lock dead and then prints the command to remove it.
  #
  # WHICH IS WHY THE NUMBER IS VALIDATED BEFORE IT IS ASKED ABOUT.
  # `_agmsg_pid_alive_local` returns false for a value it never put to the
  # process table at all — non-numeric, leading zero, past the POSIX ceiling —
  # and folding that into "not running" turned `pid not-a-pid` into a stale
  # verdict with a removal beside it (raised in review). The same ceiling the
  # helper uses, for the same reason it uses it.
  if [ -z "$pid" ]; then
    state="cannot tell — no holder recorded"
  elif ! _agmsg_pid_valid "$pid" 2147483647; then
    state="cannot tell — the holder record's pid is not a usable number"
  elif _agmsg_pid_alive_local "$pid"; then
    state="held — pid $pid is running"
  else
    state="stale — pid $pid is not running"
  fi
  echo "  $team: $state"
  if [ -f "$holder" ]; then
    echo "    records: $(tr '\n' ' ' < "$holder" 2>/dev/null)"
  fi
  echo "    created: $(ls -ld "$lock" 2>/dev/null || printf '%s (cannot stat)' "$lock")"
  # QUOTED, because this is meant to be pasted. The store root and the team
  # name can both contain a space, and an unquoted path becomes several
  # arguments to `rm -r`. Same scheme as lib/shquote.sh.
  q="$(printf "'%s'" "$(printf '%s' "$lock" | sed "s/'/'\\\\''/g")")"
  if [ "$state" = "held — pid $pid is running" ]; then
    echo "    a command is using this team. Nothing to do."
  else
    echo "    if no agmsg command is running for this team, remove it:"
    echo "      rm -r $q"
    [ -f "$holder" ] && echo "      rm -f $q.holder"
    echo "    nothing but the lock lives in there — it holds no team data."
  fi
}

_remote_doctor_locks() {
  local only_team="${1:-}" lock shown=0
  # A NAMED TEAM IS LOOKED AT DIRECTLY, and the sweep does not stop at `*`.
  #
  # Team names may begin with a dot — the validator rejects empty, `.`, `..`, a
  # leading `-`, `/`, `\` and control characters, and nothing else — and `*`
  # does not match a leading dot, so `.foo` was invisible to the sweep (raised
  # in review). The two extra patterns cover `.foo` and `..foo`; `.` and `..`
  # themselves cannot be team names.
  #
  # Globs rather than `find`, which is not on every PATH this tree is required
  # to run under. Quoted, so a team name containing a space stays one path.
  if [ -n "$only_team" ]; then
    # VALIDATED BEFORE IT BECOMES A PATH. `cmd_doctor` takes its argument and,
    # until this line, only ever put it in a header sentence — so nothing had
    # ever checked it. Building `$TEAMS_DIR/$only_team/.config.lock` from it
    # turned `doctor ../outside` into a read of a directory outside the store,
    # reported with its records and a `rm -r` to paste (raised in review). The
    # sweep it replaced never reached one only because no team was named that.
    #
    # The same validator every other team-taking path uses: it rejects empty,
    # `.`, `..`, `/`, `\`, a leading `-` and control characters, and allows a
    # leading dot and a space, which this reports on and must keep.
    agmsg_validate_team_name "$only_team" || return 1
    _remote_doctor_one_lock "$TEAMS_DIR/$only_team/.config.lock"
  else
    for lock in "$TEAMS_DIR"/*/.config.lock "$TEAMS_DIR"/.[!.]*/.config.lock "$TEAMS_DIR"/..?*/.config.lock; do
      _remote_doctor_one_lock "$lock"
    done
  fi
  [ "$shown" -eq 0 ] || echo
}

cmd_doctor() {
  local team="${1:-}"
  echo "Checking prerequisites${team:+ for team '$team'}..."
  echo
  # Its own family: the all-components view is `agmsg doctor` (scripts/doctor.sh).
  AGMSG_DOWN_NOTICE_ROOT="$CONNECTION_ROOT" down_notice_print sync.
  local failed=0
  # age is optional, and the wording has to say so. Remote sync defaults to
  # cipher "none"; end-to-end encryption is a capability, not a prerequisite.
  # Reporting its absence as a failure told every new user they were unfit for
  # a feature they had not asked for -- and, because it set failed=1, doctor
  # exited non-zero on a machine where everything actually required was present.
  #
  # python3 and node below stay required: without them the remote control plane
  # and data plane do not run at all. The three are not interchangeable and are
  # deliberately not reported the same way.
  if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
    echo "  [x] age / age-keygen on PATH  (optional; the bundled age is used when they are not)"
  elif agmsg_resolve_node >/dev/null 2>&1; then
    echo "  [x] encryption: the bundled age  (age / age-keygen are not on PATH and are not needed)"
  else
    echo "  [ ] encryption: needs node (or age and age-keygen); neither was found"
  fi
  echo
  # Reported with age, and optional for the same reason: only end-to-end
  # encryption needs it. Not failed=1 -- a machine syncing with cipher "none"
  # is fully functional without it. Listed at all because when it IS missing
  # the symptom lands after the team is registered, which reads like a server
  # problem rather than a missing tool.
  # "usable", not "on PATH": presence and usability are different questions and
  # this line answers the second one -- a tool that is installed and fails, or
  # that returns the wrong digest for a known input, reports unusable here.
  if agmsg_sha256_usable; then
    echo "  [x] usable SHA-256 tool  (optional)"
  else
    echo "  [ ] usable SHA-256 tool  (optional)"
    echo
    echo "Encryption needs one of 'shasum', 'sha256sum' or 'openssl' for key"
    echo "fingerprints and the age-v1 checkpoint. Plain (unencrypted) remote sync does not use it:"
    echo "  macOS (Homebrew):      brew install openssl"
    echo "  Debian/Ubuntu:         sudo apt install coreutils"
    echo "  Windows (Git Bash):    ships with Git for Windows; reinstall it if 'sha256sum' is missing"
  fi
  echo
  if agmsg_python3_usable; then
    echo "  [x] python3 on PATH"
  else
    echo "  [ ] python3 on PATH"
    echo
    echo "'python3' is required for the remote control plane (connect/pull/status/disconnect/forget) and was not found on this device. Install it, then retry:"
    echo "  macOS (Homebrew):      brew install python3"
    echo "  macOS (Xcode tools):   xcode-select --install"
    echo "  Debian/Ubuntu:         sudo apt install python3"
    echo "  Windows (winget):      winget install Python.Python.3"
    failed=1
  fi
  echo
  if agmsg_node_usable; then
    echo "  [x] node on PATH"
  else
    echo "  [ ] node on PATH"
    echo
    echo "'node' is required for the remote sync data plane (remote-sync.sh) and was not found on this device. Install it, then retry:"
    echo "  macOS (Homebrew):      brew install node"
    echo "  Debian/Ubuntu:         sudo apt install nodejs"
    echo "  Windows (winget):      winget install OpenJS.NodeJS"
    echo "See https://nodejs.org for other install methods."
    failed=1
  fi
  echo
  # A REJECTED TEAM NAME ENDS THE COMMAND. The validator prints why; carrying on
  # to "All prerequisite checks passed." after refusing to look at what was
  # asked about would report success for a question nobody answered.
  _remote_doctor_locks "$team" || exit 1
  if [ "$failed" -eq 0 ]; then
    # NARROWED, because a lock report can sit above this line. "All checks
    # passed." after "stale — pid 4711 is not running" and a `rm -r` reads as
    # cancelling it, and the exit code deliberately does not move: a locked team
    # is not a failed prerequisite (raised in review).
    echo "All prerequisite checks passed."
  else
    echo "Some checks failed. See above."
    exit 1
  fi
}

# --- shared HTTP helpers (B1: never put secrets in curl's own argv/ps) ---

# Same rule remote-sync.mjs's clientVersion() applies, so the two report the
# same value from the same install: line 1 of SKILL_DIR/VERSION, printable
# ASCII only, capped at 64 characters, "unknown" when it cannot be produced.
# Computed once per process and cached -- pull calls through here twice in one
# run (capabilities, then members). tr under LC_ALL=C strips on raw byte
# value, not a locale-dependent character class, for the same reason
# cmd_sync_start's digit-by-digit check avoids a bracket expression elsewhere
# in this file.
_REMOTE_CLIENT_VERSION=""
_remote_client_version() {
  if [ -n "$_REMOTE_CLIENT_VERSION" ]; then
    printf '%s' "$_REMOTE_CLIENT_VERSION"
    return
  fi
  local line="" sanitized=""
  if [ -f "$SKILL_DIR/VERSION" ]; then
    # read's own exit status is not the signal here: it returns 1 whenever the
    # line it read had no trailing newline (a file written without one is
    # still one readable line), and by then it has already set $line -- so
    # `|| line=""` would discard a good read on exactly that shape. `|| true`
    # only stops that nonzero status from tripping this file's `set -e`; it
    # does not touch $line. Only the variable's own default ("", from the
    # local above) speaks for a read that genuinely produced nothing, e.g.
    # the file could not be opened.
    IFS= read -r line < "$SKILL_DIR/VERSION" 2>/dev/null || true
  fi
  # sed, not tr: this function's dependency footprint is curated (see this
  # file's own test sandboxes), and sed is already a dependency of the curl
  # helpers below (_remote_curl_quote) -- no reason to add a second tool for
  # the same class of job. LC_ALL=C is set on BOTH commands, not just the
  # first: an env-var prefix binds to the one command it precedes, so
  # `LC_ALL=C printf ... | sed ...` left sed running in the caller's own
  # locale. Under a UTF-8 locale, an invalid byte in VERSION (this line is
  # read from a file this process does not control) can then make a
  # multibyte-aware sed treat the bracket expression as a character class
  # instead of a byte range and fail outright ("illegal byte sequence") with
  # output on stderr, rather than simply not matching that byte -- the
  # opposite of "drop what does not belong in a header value". Under
  # LC_ALL=C on both, matching is byte-oriented and that failure mode does
  # not arise; stderr is also discarded regardless, so a version string
  # stays silent on this path the same way the JS side's try/catch is.
  # `|| sanitized=""`, not left unguarded: the substitution runs inside a
  # command substitution, which does not inherit this file's errexit on its
  # own, so a nonzero sed here would otherwise leave whatever partial output
  # it printed before failing sitting in $sanitized -- truncated to 64
  # characters and sent as though it were a complete, validated value. Any
  # failure of the pipeline now discards that partial output outright and
  # falls through to the "unknown" fallback below instead.
  sanitized="$(LC_ALL=C printf '%s' "$line" | LC_ALL=C sed 's/[^ -~]//g' 2>/dev/null)" || sanitized=""
  sanitized="${sanitized:0:64}"
  sanitized="${sanitized#"${sanitized%%[![:space:]]*}"}"
  sanitized="${sanitized%"${sanitized##*[![:space:]]}"}"
  _REMOTE_CLIENT_VERSION="${sanitized:-unknown}"
  printf '%s' "$_REMOTE_CLIENT_VERSION"
}

# Escapes \ and " for embedding inside a curl -K config's double-quoted
# value. "printable ASCII" above still admits both characters, and curl's
# config parser treats a backslash as an escape there (see _remote_curl_path
# below) -- so an unescaped " in a value that ultimately comes from a file
# outside this script's control (VERSION) could close the quoted value early
# and let the rest of the line be read as a further config directive.
_remote_curl_quote() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

# _remote_team_header_lines <team_id> [team_mode] -> the Agmsg-Team-ID line, plus an
# Agmsg-Team-Mode line right after it when a mode is known. One place for every request
# builder that sends Agmsg-Team-ID, so they all resolve Agmsg-Team-Mode the same way:
# the explicit <team_mode> argument when the caller already has one (read from a bound
# team's own config), else this process's connect-scoped value when a connect is running
# (_REMOTE_CONNECT_TEAM_MODE, set once in cmd_connect -- see its own comment), else none.
_remote_team_header_lines() {
  local team_id="$1" team_mode="${2:-}"
  [ -n "$team_id" ] || return 0
  printf 'header = "Agmsg-Team-ID: %s"\n' "$(_remote_curl_quote "$team_id")"
  [ -n "$team_mode" ] || team_mode="$_REMOTE_CONNECT_TEAM_MODE"
  [ -n "$team_mode" ] && printf 'header = "Agmsg-Team-Mode: %s"\n' "$(_remote_curl_quote "$team_mode")"
  return 0
}

# _remote_team_mode_of <cfg-file> -> the team_mode already stored on THIS binding (own/default),
# or empty when it has none (a connect made before this header existed, a server with no opinion
# on it, or no binding at all). This is what every caller outside cmd_connect must use: the
# connect-scoped _REMOTE_CONNECT_TEAM_MODE above is empty once connect has returned, so a shell
# command that reuses an existing binding (reapprove, set-endpoint, escrow-sync, epoch publish)
# has to read the value back from where connect wrote it, not from that now-empty global.
_remote_team_mode_of() {
  local mode
  mode="$(_remote_read_config_field "$1" '$.remote_binding.team_mode' 2>/dev/null)" || mode=""
  case "$mode" in own|default) printf '%s' "$mode" ;; esac
}

# _remote_curl_path <path> — render <path> for embedding INSIDE a curl -K config
# file. On Windows/Git Bash, MSYS translates POSIX paths to Windows form only for
# a native binary's argv, NOT for paths read from a config file's contents, so an
# embedded /tmp or /c/.. path is unopenable by native curl (→ curl fails → the
# caller's HTTP 000). cygpath -m yields a Windows drive path with FORWARD slashes;
# -w is wrong here because curl's config parser treats backslashes as escapes.
# Capability-gated on cygpath so macOS/Linux (no cygpath) are unchanged.
_remote_curl_path() {
  if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi
}

# _remote_http_post_json <url> <body_file> <out_body_file> <out_header_file> -> prints http_code
# Posts <body_file> as the request body via a curl -K config file, so the
# body (which holds the token) never appears in curl's own argv/ps. The
# config file is 0600 and removed immediately after the call.
_remote_http_post_json_retrying() {
  local code
  code="$(_remote_http_post_json "$@")" || return $?
  if [ "$code" = "401" ]; then
    # One retry with a fresh token, never a loop.
    code="$(_REMOTE_AUTH_FORCE=1 _remote_http_post_json "$@")" || return $?
  fi
  printf '%s' "$code"
}

_remote_http_post_json() {
  local url="$1" body_file="$2" out_file="$3" header_file="$4" team_header="${5:-}" team_mode="${6:-}" cfg http_code \
    work_dir header_fifo copier_pid curl_output curl_status=0 curl_err
  # ONE ALLOCATION BEFORE THE TRAP, AND EVERYTHING ELSE INSIDE IT.
  #
  # Two things go wrong with the ordering this replaces, and this shape is the
  # smallest one that closes both.
  #
  # A trap cannot expand what it cannot see. An EXIT trap set inside a function
  # runs after that function's frame is gone, so a single-quoted body expands
  # `$cfg` in the CALLER's scope, where no local of that name exists. It removes
  # "" and returns 0, so the cleanup reads as working. Measured on bash 3.2.57
  # and 5.3.15: a local is EMPTY inside an EXIT trap fired by errexit from
  # within the function. `printf %q` fixes the value at set time and survives a
  # TMPDIR containing spaces.
  #
  # And anything created BEFORE the trap is armed is unprotected. Making the
  # config, then a directory, then arming the trap leaves a window where the
  # second allocation fails and the first is stranded -- including a 0600 config
  # naming the request body. Reordering cannot close it, because there is always
  # a first allocation. So there is exactly one, and everything else is made
  # inside a directory that is already condemned.
  #
  # It also removes a hazard rather than guarding it: the caller's header file
  # lives OUTSIDE this directory, so `rm -rf` cannot reach it even on the marker
  # path below, where `header_fifo` IS `header_file`.
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-curl.XXXXXX")"
  trap "rm -rf $(printf '%q' "$work_dir")" EXIT INT TERM
  cfg="$work_dir/config"
  curl_err="$work_dir/stderr"
  : > "$cfg"
  chmod 600 "$cfg"
  # The headers go through a fifo so a hostile or broken server cannot make us
  # buffer an unbounded response — bounded-copy.py enforces the ceiling while
  # the transfer is still running. That mechanism needs a real named pipe.
  #
  # On Windows/Git Bash there is no real named pipe to have: MSYS emulates
  # mkfifo with a .lnk file that only MSYS-aware programs understand, and curl
  # there is a NATIVE binary. It cannot open what mkfifo made, so it fails and
  # the caller sees the "000" it reports for every failure alike.
  #
  # Where cygpath exists, dump straight to the destination file and skip both
  # the fifo and the copier. That gives up streaming enforcement of the size
  # ceiling on that platform — curl's own `max-filesize` still applies to the
  # BODY, and the header dump is what becomes unbounded. Stated rather than
  # hidden, because it is a real difference between the platforms and not a
  # detail of how the file is named.
  #
  # Gated on `command -v cygpath`, not on an OS name. Say what that probe
  # actually asks, because it is narrower than the thing we care about: it is a
  # CAPABILITY MARKER for an environment where MSYS fifos and a native curl
  # coexist -- it does not test whether a real fifo can be made, and nothing
  # here does. An earlier version of this comment claimed it did, which would
  # have told the next reader that a machine passing the probe had been checked
  # for the property that matters.
  if command -v cygpath >/dev/null 2>&1; then
    header_fifo="$header_file"
    : > "$header_fifo"
    copier_pid=""
  else
    header_fifo="$work_dir/header"
    mkfifo "$header_fifo"
    # Reaped on both normal paths below (waited on success, killed and waited on
    # failure), so this is short-lived by construction -- but the EXIT trap only
    # removes files, it does not kill the copier. A signal arriving before curl
    # opens the fifo therefore leaves it blocked on open() with no writer ever
    # coming, and an inherited fd 3 would then hold a bats test file open to the
    # timeout. Closing the fds costs nothing and removes that one path.
    python3 "$SCRIPT_DIR/internal/bounded-copy.py" 65536 < "$header_fifo" > "$header_file" 3>&- 4>&- &
    copier_pid=$!
  fi
  {
    printf 'url = "%s"\n' "$url"
    printf 'request = "POST"\n'
    printf 'header = "Content-Type: application/json"\n'
    printf 'header = "Agmsg-Protocol-Version: 1"\n'
    printf 'header = "Agmsg-Client-Version: %s"\n' "$(_remote_curl_quote "$(_remote_client_version)")"
    # A device whose grants were widened is scoped by this header, as on every team route.
    _remote_team_header_lines "$team_header" "$team_mode"
    printf 'dump-header = "%s"\n' "$(_remote_curl_path "$header_fifo")"
    printf 'connect-timeout = "10"\n'
    printf 'max-time = "15"\n'
    printf 'max-filesize = "2097152"\n'
    printf 'data = "@%s"\n' "$(_remote_curl_path "$body_file")"
  } > "$cfg"
  # The device's access token, when this install holds an approved device at that server.
  _remote_auth_append "$url" "$cfg" "${_REMOTE_AUTH_FORCE:-}" || { rm -rf "$work_dir"; trap - EXIT INT TERM; printf '%s' "$_REMOTE_AUTH_STOP_CODE"; return 0; }
  # Do not discard curl's stderr. On failure it is the only record of WHY, and
  # the caller only ever sees the HTTP code -- which this function reports as
  # "000" for every kind of failure alike. A Windows run spent a long time on a
  # bare 000 whose cause (curl could not open a path embedded in the config)
  # was sitting in the stderr this line was throwing away.
  #
  # Captured rather than passed through, and shown only when curl actually
  # failed: on the success path curl -sS is already silent, and a stray write
  # to stderr here would land in the middle of a caller's output.
  if curl_output=$(curl -sS -o "$out_file" -w '%{http_code}' -K "$cfg" 2>"$curl_err"); then
    :
  else
    curl_status=$?
  fi
  # THE DIAGNOSIS COMES AFTER THE OUTCOME IS SETTLED, AND CANNOT CHANGE IT.
  #
  # This used to be one `&& && cat` line placed before the branch below. Under
  # `set -e` a failing `cat` -- a closed stderr, a reader that went away, a full
  # disk -- ends the function on the spot: the copier is never reaped, the
  # work_dir is never removed, and the caller gets no code at all instead of the
  # "000" this helper promises for every failure. Being unable to explain a
  # failure must not turn it into a different failure.
  #
  # So: reap and decide first, then write the diagnosis best-effort.
  if [ "$curl_status" -ne 0 ]; then
    [ -n "$copier_pid" ] && { kill "$copier_pid" 2>/dev/null || true; wait "$copier_pid" 2>/dev/null || true; }
    http_code="000"
  elif [ -z "$copier_pid" ] || wait "$copier_pid"; then
    http_code="$curl_output"
  else
    http_code="000"
  fi
  if [ "$curl_status" -ne 0 ] && [ -s "$curl_err" ]; then
    cat "$curl_err" >&2 || true
  fi
  # One directory holds the config, the error file and the fifo, so the normal
  # path removes exactly what the trap would have. The caller's header file is
  # not in it and was never at risk from this line -- which is the point of the
  # layout rather than a condition to remember.
  rm -rf "$work_dir"
  trap - EXIT INT TERM
  printf '%s' "$http_code"
}

# --- access token (accounts profile) -----------------------------------------
#
# A server that issues credentials approves this machine's device keys once, then
# trades a signed single-use nonce for a short-lived access token. The token is
# written by scripts/internal/device-token.mjs into a 0600 curl config line and
# appended to the request's own 0600 config: it is never in argv, in a shell
# variable, or on a terminal. A server with no device for it (the open profile)
# gets no credential at all.
_remote_device_token_module() {
  printf '%s' "${AGMSG_DEVICE_TOKEN_MODULE:-$SCRIPT_DIR/internal/device-token.mjs}"
}

# _remote_endpoint_origin <endpoint> -> scheme://host[:port], whatever path it carried
_remote_endpoint_origin() {
  local url="$1" scheme rest
  scheme="${url%%://*}"; rest="${url#*://}"
  rest="${rest%%[/?#]*}"; rest="${rest##*@}"
  printf '%s://%s' "$scheme" "$rest"
}

# _remote_valid_data_plane_url <url> -> 0 when <url> is exactly an address --endpoint
# itself would accept (https, or http to a private IP/.ts.net name -- the same
# validator, reused rather than re-implementing its private-address allowance here)
# with no userinfo, path, query or fragment. Anything else is refused outright
# (never partially trusted, never fallen back to piecemeal) -- a server that sends
# one is pointing this machine's data calls somewhere else, so the whole value has
# to be exactly what it claims to be or it is not used at all.
_remote_valid_data_plane_url() {
  local url="${1%/}"
  case "$url" in *@*) return 1 ;; esac
  local rest="${url#*://}"
  case "$rest" in */*|*\?*|*\#*) return 1 ;; esac
  [ -n "$rest" ] && [ "$rest" != "$url" ] || return 1
  _remote_validate_endpoint "$url" >/dev/null 2>&1
}

# _remote_device_meta_present -> 0 when anything exists at the device metadata path (a file, a
# directory, a link, even a dangling one). Only an absent path means this install was never
# approved anywhere; everything else goes to the module, which reads it or stops with a fault.
_remote_device_meta_present() {
  [ -e "$CONNECTION_ROOT/run/device/device.json" ] || [ -L "$CONNECTION_ROOT/run/device/device.json" ]
}

# _remote_has_device <endpoint> -> 0 when this install holds an approved device for that server and
# the server has not refused it since (a removed or expired device is approved again)
_remote_has_device() {
  local node doc id state dp
  _remote_device_meta_present || return 1
  node="$(agmsg_resolve_node)" || return 1
  doc="$(AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$node" "$(_remote_device_token_module)" info "$(_remote_endpoint_origin "$1")" 2>/dev/null)" || return 1
  id="$(_remote_device_field "$doc" '$.device_id')"
  state="$(_remote_device_field "$doc" '$.state')"
  REMOTE_DEVICE_ID_NOW=""
  REMOTE_DEVICE_DATA_PLANE_NOW=""
  [ -n "$id" ] && { [ -z "$state" ] || [ "$state" = ok ]; } || return 1
  REMOTE_DEVICE_ID_NOW="$id"
  # The data-plane origin recorded for this approval (agmsg cloud's api/sync host
  # split), from the SAME info call rather than a second node spawn.
  dp="$(_remote_device_field "$doc" '$.data_plane_url')"
  [ -n "$dp" ] && _remote_valid_data_plane_url "$dp" && REMOTE_DEVICE_DATA_PLANE_NOW="$dp"
  return 0
}

# _remote_device_known_at <origin> -> 0 when this install's device.json already names a
# device id for that origin, in ANY state (ok, revoked, expired, replaced...). Unlike
# _remote_has_device, a refused id still counts: that is a reapprove case, not a resume one
# (resume is only for an origin this install's own records show no device id for at all).
_remote_device_known_at() {
  local origin="$1" node doc id
  _remote_device_meta_present || return 1
  node="$(agmsg_resolve_node)" || return 1
  doc="$(AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$node" "$(_remote_device_token_module)" info "$(_remote_endpoint_origin "$origin")" 2>/dev/null)" || return 1
  id="$(_remote_device_field "$doc" '$.device_id')"
  [ -n "$id" ] && [ "$id" != null ]
}

# _remote_auth_append <url> <curl-config> [force] -> 0 sent or not needed, 1 a stated stop
#
# On a stop, _REMOTE_AUTH_STOP_CODE is the HTTP code the caller reports in place of 000: 429 when the
# token exchange was answered with a rate limit (a wait, and said so), 000 for every other stop.
_REMOTE_AUTH_STOP_CODE="000"
_remote_auth_append() {
  local url="$1" cfg="$2" force="${3:-}" origin path node auth rc=0 out
  _REMOTE_AUTH_STOP_CODE="000"
  case "$url" in *://*) ;; *) return 0 ;; esac
  path="${url#*://}"; case "$path" in */*) path="/${path#*/}" ;; *) path="/" ;; esac
  case "$path" in /v1/health*|/v1/device/*|/v1/token*) return 0 ;; esac
  # An install that has never been approved anywhere has no device file: nothing to send, and no
  # process is started to find that out.
  # Anything at that path (a file, a directory, a link, even a dangling one) is handed to the
  # module, which reads it or stops with a stated fault; only an absent path is "never approved".
  _remote_device_meta_present || return 0
  origin="$(_remote_endpoint_origin "$url")"
  node="$(agmsg_resolve_node)" || { echo "agmsg: node is required to get an access token and was not found; nothing was sent." >&2; return 1; }
  # Inside the caller's own private work directory, so its trap removes this file
  # on a signal as well as on a normal return.
  auth="${cfg%/*}/auth"
  out="$(AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$node" "$(_remote_device_token_module)" curl-config "$origin" "$auth" ${force:+--force} 2>/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    cat "$auth" >> "$cfg"
  else
    # A caller that must tell this exchange's own refusal from a failure to ask (reapprove --all)
    # names a file here: it receives the refusal word the token module returned just now, if any.
    if [ -n "${_REMOTE_AUTH_REFUSAL_FILE:-}" ]; then
      case "$out" in
        *device_revoked*) printf 'device_revoked\n' ;;
        *device_expired*) printf 'device_expired\n' ;;
        *device_replaced*) printf 'device_replaced\n' ;;
        *grant_missing*) printf 'grant_missing\n' ;;
        *audience_mismatch*) printf 'audience_mismatch\n' ;;
        *'"unauthenticated"'*) printf 'unauthenticated\n' ;;
        *) : ;;
      esac > "$_REMOTE_AUTH_REFUSAL_FILE" 2>/dev/null || true
    fi
    case "$out" in
      *device_unapproved*) rc=0 ;;
      *device_revoked*) echo "agmsg: this machine was removed from the account; it will not sync again until it is approved again." >&2 ;;
      *device_expired*) echo "agmsg: this machine's approval expired from disuse; approve it again with: remote.sh reapprove <team>" >&2 ;;
      *device_replaced*) echo "agmsg: this machine was signed in again elsewhere or reinstalled; this copy no longer syncs. If this copy should be the machine, run: remote.sh reapprove <team>" >&2 ;;
      *grant_missing*) echo "agmsg: this machine is not approved for this team; run: remote.sh grant-add <team>" >&2 ;;
      *audience_mismatch*) echo "agmsg: the server answers to a different origin than the one this machine signed for." >&2 ;;
      *rate_limited*)
        _REMOTE_AUTH_STOP_CODE="429"
        echo "agmsg: the server asked this machine to slow down; nothing was sent, and the engine tries again on its own." >&2 ;;
      *) echo "agmsg: could not get an access token from the server." >&2 ;;
    esac
  fi
  rm -f "$auth"
  return "$rc"
}

# _remote_http_get_json <url> <team_id> <out_body_file> -> prints http_code
# The team-scoped read routes take their team from the Agmsg-Team-ID header.
# Nothing else is sent, because there is nothing else to send: this protocol
# carries no credential at all (see cmd_connect).
_remote_http_get_json_retrying() {
  local code
  code="$(_remote_http_get_json "$@")" || return $?
  if [ "$code" = "401" ]; then
    # One retry with a fresh token, never a loop.
    code="$(_REMOTE_AUTH_FORCE=1 _remote_http_get_json "$@")" || return $?
  fi
  printf '%s' "$code"
}

_remote_http_get_json() {
  local url="$1" team_id="$2" out_file="$3" team_mode="${4:-}" cfg curl_output curl_status=0 \
    curl_err work_dir
  # One allocation, then the trap, then everything else inside it -- the same
  # shape as the POST helper and for the same two reasons. A trap set inside a
  # function cannot expand that function's locals when it fires, so the path is
  # baked in with printf %q; and anything created before the trap is armed is
  # unprotected, so only one thing is.
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-curl.XXXXXX")"
  trap "rm -rf $(printf '%q' "$work_dir")" EXIT INT TERM
  cfg="$work_dir/config"
  curl_err="$work_dir/stderr"
  : > "$cfg"
  chmod 600 "$cfg"
  {
    printf 'url = "%s"\n' "$url"
    printf 'request = "GET"\n'
    printf 'header = "Agmsg-Protocol-Version: 1"\n'
    printf 'header = "Agmsg-Client-Version: %s"\n' "$(_remote_curl_quote "$(_remote_client_version)")"
    _remote_team_header_lines "$team_id" "$team_mode"
    printf 'connect-timeout = "10"\n'
    printf 'max-time = "15"\n'
    printf 'max-filesize = "2097152"\n'
    printf 'dump-header = "%s"\n' "$(_remote_curl_path "$work_dir/headers")"
  } > "$cfg"
  _remote_auth_append "$url" "$cfg" "${_REMOTE_AUTH_FORCE:-}" || { rm -rf "$work_dir"; trap - EXIT INT TERM; printf '%s' "$_REMOTE_AUTH_STOP_CODE"; return 0; }
  # Same reason as the POST helper: discarding stderr leaves "000" as the only
  # thing anyone sees, and "000" is what this reports for every failure alike.
  # `pull` goes through here, so a failure on this path was as undiagnosable as
  # the connect one that cost a Windows run its afternoon.
  if curl_output=$(curl -sS -o "$out_file" -w '%{http_code}' -K "$cfg" 2>"$curl_err"); then
    :
  else
    curl_status=$?
  fi
  # The outcome is settled BEFORE the diagnosis is written, and the write is
  # best-effort. As one fatal `&&` chain this line ended the function whenever
  # `cat` failed -- a closed stderr, a reader that went away -- so being unable
  # to explain a failure returned no code at all instead of the "000" this
  # helper promises. Reviewed and reversed on the POST side; the same shape
  # would have been wrong here.
  [ "$curl_status" -eq 0 ] || curl_output="000"
  if [ "$curl_status" -ne 0 ] && [ -s "$curl_err" ]; then
    cat "$curl_err" >&2 || true
  fi
  _remote_note_retry_after "$curl_output" "$work_dir/headers" "$out_file"
  rm -rf "$work_dir"
  trap - EXIT INT TERM
  printf '%s' "$curl_output"
}

# --- device approval ---------------------------------------------------------
#
# Some servers let a machine join by approval instead of by a hand-carried
# address: the user opens a URL, types a short code, and the server hands the
# machine a data address. A server says it does this in the `features` array of
# its unauthenticated GET /v1/health. Nothing else decides it: not the host
# name, not the path, not a setting here. A health answer that is not 200, is
# not JSON, has no `features`, or does not list "device-approval" leaves every
# command exactly as it was.
#
# The device keys and the access-token cache are written only as 0600 files under
# the install's run directory. No key or token is printed or put on a command line.

_REMOTE_DEVICE_CLIENT_ID="agmsg-cli"
# Set only by --machine-name; never read from the caller's environment.
REMOTE_DEVICE_MACHINE_NAME=""
# Set only by --agent-name: the agent this approval is for (the member name the first start
# picked), shown on the approval screen next to the computer's name. Sent only to a server that
# lists "agent-name"; never read from the caller's environment.
REMOTE_DEVICE_AGENT_NAME=""
REMOTE_DEVICE_ORG=""
REMOTE_DEVICE_AGENT_NAME_SET=0

# _remote_http_json_call <method> <url> <body_file|-> <out_body_file> [<bearer>] -> prints http_code
# One request, no team header (the device routes have no team yet). The bearer,
# when given, goes in the 0600 curl config file, never in argv.
_remote_http_json_call_retrying() {
  local code
  code="$(_remote_http_json_call "$@")" || return $?
  if [ "$code" = "401" ]; then
    code="$(_REMOTE_AUTH_FORCE=1 _remote_http_json_call "$@")" || return $?
  fi
  printf '%s' "$code"
}

_remote_http_json_call() {
  local method="$1" url="$2" body_file="$3" out_file="$4" team_header="${5:-}" team_mode="${6:-}" \
    cfg curl_output curl_status=0 curl_err work_dir
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-curl.XXXXXX")"
  trap "rm -rf $(printf '%q' "$work_dir")" EXIT INT TERM
  cfg="$work_dir/config"
  curl_err="$work_dir/stderr"
  : > "$cfg"
  chmod 600 "$cfg"
  {
    printf 'url = "%s"\n' "$url"
    printf 'request = "%s"\n' "$method"
    printf 'header = "Agmsg-Protocol-Version: 1"\n'
    printf 'header = "Agmsg-Client-Version: %s"\n' "$(_remote_curl_quote "$(_remote_client_version)")"
    if [ "$body_file" != "-" ]; then
      printf 'header = "Content-Type: application/json"\n'
      printf 'data = "@%s"\n' "$(_remote_curl_path "$body_file")"
    fi
    _remote_team_header_lines "$team_header" "$team_mode"
    printf 'connect-timeout = "10"\n'
    printf 'max-time = "15"\n'
    printf 'max-filesize = "2097152"\n'
    # The final response's headers, for Retry-After on a 429 (see below). curl's own header limit bounds it.
    printf 'dump-header = "%s"\n' "$(_remote_curl_path "$work_dir/headers")"
  } > "$cfg"
  _remote_auth_append "$url" "$cfg" "${_REMOTE_AUTH_FORCE:-}" || { rm -rf "$work_dir"; trap - EXIT INT TERM; printf '%s' "$_REMOTE_AUTH_STOP_CODE"; return 0; }
  if curl_output=$(curl -sS -o "$out_file" -w '%{http_code}' -K "$cfg" 2>"$curl_err"); then
    :
  else
    curl_status=$?
  fi
  [ "$curl_status" -eq 0 ] || curl_output="000"
  # A 429's wait is the Retry-After HEADER (delta-seconds or an HTTP date); a server may send nothing
  # else (an edge never has the agmsg body). It is put where every caller already reads the wait, the
  # body's retry_after_s, and wins over the body's own number.
  _remote_note_retry_after "$curl_output" "$work_dir/headers" "$out_file"
  if [ "$curl_status" -ne 0 ] && [ -s "$curl_err" ]; then
    cat "$curl_err" >&2 || true
  fi
  rm -rf "$work_dir"
  trap - EXIT INT TERM
  printf '%s' "$curl_output"
}

# _remote_retry_after_header <header-file> -> prints the whole seconds of the LAST Retry-After header
# (the final response's, after any redirect), 1 to 3600, or nothing. An HTTP date is turned into
# seconds by the token module (one process, only for that rare form).
_remote_retry_after_header() {
  local line value found="" seconds
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in
      [Rr][Ee][Tt][Rr][Yy]-[Aa][Ff][Tt][Ee][Rr]:*) found="${line#*:}" ;;
      HTTP/*) found="" ;;
    esac
  done < "$1"
  value="${found#"${found%%[![:space:]]*}"}"; value="${value%"${value##*[![:space:]]}"}"
  [ -n "$value" ] || return 0
  case "$value" in
    *[!0-9]*) seconds="$(_remote_device_module retry-after "$value" 2>/dev/null)" || seconds="" ;;
    *) seconds="$value" ;;
  esac
  case "$seconds" in ''|*[!0-9]*) return 0 ;; esac
  [ "${#seconds}" -le 4 ] || seconds=3600
  [ "$seconds" -ge 1 ] || seconds=1
  [ "$seconds" -le 3600 ] || seconds=3600
  printf '%s' "$seconds"
}

# _remote_note_retry_after <http-code> <header-file> <body-file>: on a 429 whose headers name a wait,
# puts it where every caller reads the wait, the body's retry_after_s (the header wins).
_remote_note_retry_after() {
  local ra_seconds
  [ "$1" = "429" ] && [ -f "$2" ] || return 0
  ra_seconds="$(_remote_retry_after_header "$2")"
  [ -z "$ra_seconds" ] || printf '{"error":"rate_limited","retry_after_s":%s}' "$ra_seconds" > "$3" 2>/dev/null || true
}

# A 429 is asked about again a few times with a growing wait, and then stated, never read as
# "nothing there". _REMOTE_RATE_LIMIT_TRIES counts the asks, the first one included.
_REMOTE_RATE_LIMIT_TRIES=4

# _remote_rate_limit_wait <body-file> <attempt> -> prints the seconds to wait before asking again:
# the server's retry_after_s when its body names one (the server's own number, 1 to 3600), else 5 s
# doubling to 60 s. The Retry-After header is not read here; the agmsg body carries the same number,
# and an edge's own 429 has neither, which gives the default.
_remote_rate_limit_wait() {
  local body="$1" attempt="$2" asked wait
  asked=""
  [ -f "$body" ] && asked="$(_remote_device_field "$(<"$body")" '$.retry_after_s')"
  case "$asked" in ''|*[!0-9]*) asked=0 ;; esac
  [ "${#asked}" -le 4 ] || asked=3600
  if [ "$asked" -gt 0 ]; then
    wait="$asked"
  else
    wait=$(( 5 * (1 << (attempt > 4 ? 3 : attempt - 1)) ))
  fi
  [ "$wait" -le 3600 ] || wait=3600
  printf '%s' "$wait"
}

# _remote_server_lists_feature <origin> <feature> -> 0 when GET <origin>/v1/health lists it
#
# The server is asked ONCE per origin in a process, and every later question is
# answered from that one response. Two probes could disagree (the second one
# failing would read as "not offered" for something the first one saw), which
# would turn a listed feature into a silent plain fallback. A probe that failed
# stays failed for the rest of the run, for the same reason.
_REMOTE_HEALTH_ORIGIN=""
_REMOTE_HEALTH_FEATURES=""
_REMOTE_HEALTH_OK=0
_remote_server_lists_feature() {
  local origin="${1%/}" feature="$2" out code doc names
  if [ "$_REMOTE_HEALTH_ORIGIN" != "$origin" ]; then
    _REMOTE_HEALTH_ORIGIN="$origin"
    _REMOTE_HEALTH_FEATURES=""
    _REMOTE_HEALTH_OK=0
    out="$(mktemp "${TMPDIR:-/tmp}/agmsg-health.XXXXXX")"
    local rl_try=0 rl_wait
    while :; do
      code="$(_remote_http_json_call GET "$origin/v1/health" - "$out" 2>/dev/null)" || code="000"
      [ "$code" = "429" ] || break
      # A 429 here is NOT "this server lists nothing": that reading drops the markers and the anchor
      # from the approval request, which a cloud then refuses as a client too old, and it can send a
      # connect down the wrong path. It is asked again after the server's wait; when that does not
      # open, the command stops with a statement and nothing has changed.
      rl_try=$((rl_try + 1))
      rl_wait="$(_remote_rate_limit_wait "$out" "$rl_try")"
      if [ "$rl_try" -ge "$_REMOTE_RATE_LIMIT_TRIES" ] || [ "$rl_wait" -gt 60 ]; then
        rm -f "$out"
        _REMOTE_HEALTH_ORIGIN=""
        echo "agmsg: rate limited by the server, retry after ${rl_wait} seconds: its feature list could not be read, and nothing was changed." >&2
        exit 1
      fi
      echo "agmsg: the server asked this machine to slow down; asking again in ${rl_wait} seconds." >&2
      sleep "$rl_wait"
    done
    if [ "$code" = "200" ]; then
      doc="$(LC_ALL=C sed "s/'/''/g" "$out")"
      names="$(_remote_sql "SELECT CASE WHEN json_valid('$doc') AND json_type('$doc','\$.features')='array'
          THEN (SELECT coalesce(group_concat(value, ' '), '') FROM json_each('$doc','\$.features')
                 WHERE typeof(value)='text' AND value NOT GLOB '*[^a-z0-9-]*' AND value <> '')
          ELSE '' END;" 2>/dev/null)" && _REMOTE_HEALTH_OK=1
      _REMOTE_HEALTH_FEATURES=" $names "
    fi
    rm -f "$out"
  fi
  [ "$_REMOTE_HEALTH_OK" -eq 1 ] || return 1
  case "$_REMOTE_HEALTH_FEATURES" in *" $feature "*) return 0 ;; esac
  return 1
}

# _remote_binding_lists_feature <cfg> <feature> -> 0 when the team's STORED
# binding (remote_binding.capabilities.features, written by the connect
# response itself) lists it. Team-level, not origin-level: unlike
# _remote_server_lists_feature above, this needs no network round trip,
# since the connect response is already on disk by the time any caller here
# would ask.
_remote_binding_lists_feature() {
  local cfg="$1" feature="$2" cfg_escaped found
  cfg_escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  found="$(_remote_sql "SELECT CASE
      WHEN json_type('$cfg_escaped','\$.remote_binding.capabilities.features')='array'
      THEN (SELECT count(*) FROM json_each('$cfg_escaped','\$.remote_binding.capabilities.features')
        WHERE value='$(_agmsg_sqlesc "$feature")')
      ELSE 0 END;" 2>/dev/null)" || return 1
  [ "$found" = "1" ]
}

# _remote_device_pending_file <origin> <team> -> path of the saved approval for that
# server and team. Keyed by both: an address approved by one server must never
# be offered to another, and the data host need not be the host that approved.
_remote_device_pending_file() {
  local key
  key="$(printf '%s' "${1%/}" | agmsg_sha1)"
  printf '%s' "$CRED_ROOT/device-address.$2.${key:0:16}"
}

# _remote_escrow_pending_file <team> -> the record of a connect that chose key escrow
# and has not yet sent the team's key to the server. Written right after the
# approval, before the steps that can stop (key mint, registration, configure, key
# upload); removed once the key is on the server. While it is there, the same
# connect line finishes those steps instead of treating the team as one with its
# own manual key. Four lines:
#   escrow-pending-v1
#   <data endpoint>      where the registration and the key go
#   <control origin>     where this machine was approved
#   all | from:<pos>     the push start the first run took
_remote_escrow_pending_file() {
  printf '%s' "$CRED_ROOT/escrow-pending.$1"
}

# _remote_escrow_pending_write <file> <data endpoint> <control origin> <history pos>
# A record that cannot be written is said and the connect goes on: the only loss is
# that a later stop cannot be finished by running the line again.
_remote_escrow_pending_write() {
  local file="$1" tmp history
  if [ -n "$4" ]; then history="from:$4"; else history="all"; fi
  tmp="$file.tmp.$$"
  if mkdir -p "$CRED_ROOT" 2>/dev/null \
     && ( umask 077; printf 'escrow-pending-v1\n%s\n%s\n%s\n' "${2%/}" "${3%/}" "$history" > "$tmp" ) 2>/dev/null \
     && mv -f "$tmp" "$file" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  echo "agmsg: note: could not record this connect's progress ($file); if it stops before the team key reaches the server, running it again will not finish it." >&2
  return 0
}

# _remote_escrow_pending_read <file> -> sets REMOTE_ESCROW_PENDING_DATA,
# REMOTE_ESCROW_PENDING_CONTROL and REMOTE_ESCROW_PENDING_HISTORY ("all" or the
# position). Returns 1 when the record is missing, unreadable or not exactly the
# shape _remote_escrow_pending_write makes; nothing is guessed from a partial one.
_remote_escrow_pending_read() {
  local file="$1" magic data control history extra
  REMOTE_ESCROW_PENDING_DATA="" REMOTE_ESCROW_PENDING_CONTROL="" REMOTE_ESCROW_PENDING_HISTORY=""
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  {
    IFS= read -r magic && IFS= read -r data && IFS= read -r control && IFS= read -r history || return 1
    ! IFS= read -r extra || return 1
  } < "$file" || return 1
  [ "$magic" = "escrow-pending-v1" ] || return 1
  case "$data" in http://?*|https://?*) ;; *) return 1 ;; esac
  case "$control" in http://?*|https://?*) ;; *) return 1 ;; esac
  case "$history" in
    all) REMOTE_ESCROW_PENDING_HISTORY="all" ;;
    from:?*) REMOTE_ESCROW_PENDING_HISTORY="${history#from:}" ;;
    *) return 1 ;;
  esac
  REMOTE_ESCROW_PENDING_DATA="$data"
  REMOTE_ESCROW_PENDING_CONTROL="$control"
  return 0
}

# _remote_device_pending_write <file> <address> <position> <activated>
# Three lines: the address, the position the push starts after (empty when the
# caller did not ask for "from now"), and 1 once the server has activated the
# address. Written whole to a 0600 file and moved into place.
_remote_device_pending_write() {
  local file="$1" tmp
  mkdir -p "$CRED_ROOT" || return 1
  tmp="$file.tmp.$$"
  ( umask 077; printf '%s\n%s\n%s\n%s\n' "$2" "$3" "$4" "${5:-}" > "$tmp" ) || return 1
  chmod 600 "$tmp" 2>/dev/null || true
  mv -f "$tmp" "$file"
}

# _remote_device_field <doc> <json path> -> value or empty
_remote_device_field() { _remote_json_field "$1" "$2" 2>/dev/null || true; }

# A credential check's explicit non-writing refusal keeps its recovery message
# through every shell caller, rather than becoming a generic "retry shortly".
_remote_device_unchanged_refusal() {
  local doc="$1" message
  case "$doc" in \{*) ;; *) return 1 ;; esac
  [ "$(_remote_device_field "$doc" '$.unchanged')" = 1 ] || return 1
  message="$(_remote_device_field "$doc" '$.message')"
  [ -n "$message" ] || message="Could not check this approval just now. Nothing was changed. Run the same command again."
  printf 'agmsg: %s\n' "$message" >&2
  return 0
}

# --- key escrow ----------------------------------------------------------------
#
# A server that lists `key-escrow` keeps a wrapped copy of a team's key so a
# second machine can join without a hand-carried key. This machine proves who it
# is to that server by an age device key of its own (made once, kept 0600), and
# the key bundle comes back sealed to it. The team key and the device key are
# secrets: they never appear on a command line, and the address never does
# either.

_remote_device_identity_file() {
  printf '%s' "$CONNECTION_ROOT/run/device/age.key"
}

# Makes this install's device keys when it has none (the same keys the approval
# binds), so the age identity the bundle is sealed to exists on disk.
_remote_escrow_ensure_device_key() {
  local node
  node="$(agmsg_resolve_node)" || return 1
  AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$node" "$(_remote_device_token_module)" keys >/dev/null 2>&1 || {
    echo "agmsg: could not make this machine's device key" >&2; return 1; }
}

# _remote_escrow_need_age <endpoint> <team> <with-history> <- 0 when end-to-end keys can be made
# here: with the age and age-keygen programs when they are on PATH, otherwise with the vendored age
# (scripts/internal/age-lib.mjs), which needs only node. It stops BEFORE anything is asked of the
# server or created here only when neither is possible, on fixed-prefix lines.
_remote_escrow_need_age() {
  if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then return 0; fi
  agmsg_resolve_node >/dev/null 2>&1 && return 0
  echo "agmsg: this server keeps a wrapped copy of the team key, which needs node (or the age and age-keygen programs) here, and neither was found." >&2
  echo "agmsg: nothing was sent to the server and nothing was created here." >&2
  return 1
}

# _remote_credential_info <team> -> one JSON object on stdout, or nothing when this install holds
# no device credential (a self-hosted open server, or a binding made before devices).
# The object is the shared token module's own `info` answer for the server this team is bound to:
# {"device_id", "token_valid_until", "state", "origin"}. It never carries the token. A device
# approved at another server is not shown for this team.
_remote_credential_info() {
  local team="$1" mod="${AGMSG_DEVICE_TOKEN_MODULE:-$SCRIPT_DIR/internal/device-token.mjs}" endpoint out
  [ -f "$mod" ] || return 0
  _remote_device_meta_present || return 0
  endpoint="$(_remote_read_config_field "$(_remote_team_config "$team")" '$.remote_binding.endpoint')"
  { [ -n "$endpoint" ] && [ "$endpoint" != "null" ]; } || return 0
  out="$(AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$(agmsg_resolve_node)" "$mod" info "$(_remote_endpoint_display "$endpoint")" 2>/dev/null)" || return 0
  printf '%s' "$out"
}

# _remote_credential_say <state> <team> [<origin>] -> the stated line for a refusal code of the
# token exchange. One sentence, what happened and the one step to take, with no retry advice
# where a retry cannot help. Used by status, sync status and the commands that need a token.
_remote_credential_say() {
  local state="$1" team="$2" origin="${3:-}"
  case "$state" in
    device_revoked)
      echo "this machine was removed from the team on the server; sync stays stopped for good. Messages and keys already here are kept." ;;
    device_expired)
      echo "this machine was not used for 90 days and its approval ran out; sync is stopped until it is approved again: remote.sh reapprove $team" ;;
    device_replaced)
      echo "this machine was signed in again elsewhere or reinstalled; this copy no longer syncs. If this copy should be the machine, run: remote.sh reapprove $team" ;;
    grant_missing)
      echo "this machine is not allowed to use team '$team' on that server; ask the team owner, then run: remote.sh grant-add $team" ;;
    audience_mismatch)
      echo "the server answers to ${origin:-a different address} and not to the address this team uses; run: remote.sh set-endpoint --endpoint <address> $team" ;;
    rate_limited)
      echo "the server asked this machine to slow down; it will try again on its own." ;;
    *) return 1 ;;
  esac
}

# _remote_default_sync_kind -> fetch on an always-on host (the terminal recorded for this install is
# a host terminal, host=1 in its manifest), engine everywhere else. --sync overrides it.
_remote_default_sync_kind() {
  local t="" conf line
  { IFS= read -r t < "$SKILL_DIR/run/install-terminal"; } 2>/dev/null || true
  case "$t" in ''|*[!a-z0-9-]*) echo engine; return 0 ;; esac
  conf="$SCRIPT_DIR/drivers/terminals/$t/terminal.conf"
  if [ -f "$conf" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ "$line" = "host=1" ] && { echo fetch; return 0; }
    done < "$conf"
  fi
  echo engine
}

# _remote_old_binding <team> succeeds when the team is bound by an address that still carries a
# path (the form of an earlier credential scheme) and holds no approved device at that server:
# the server answers such a binding with 404 until this machine is approved again.
_remote_old_binding() {
  local team="$1" endpoint
  endpoint="$(_remote_read_config_field "$(_remote_team_config "$team")" '$.remote_binding.endpoint')"
  { [ -n "$endpoint" ] && [ "$endpoint" != "null" ]; } || return 1
  [ "$(_remote_endpoint_display "$endpoint")" != "${endpoint%/}" ] || return 1
  # A device recorded for another server does not count: only one approved at this server does.
  if _remote_has_device "$endpoint"; then return 1; fi
  return 0
}

# _remote_start_hint <team> [sep] [credential doc] -> the "run: sync start" advice for a stopped or stale engine, or
# the advice that fits when starting cannot help: a removed machine gets none (its stated credential
# line says it), an expired one is pointed at reapprove. The doc is the `credential info` answer the
# caller already holds (status reads it once and hands it to both this and the credential rows).
_remote_start_hint() {
  local team="$1" sep="${2:-; }" doc="${3-}" state=""
  [ -z "$doc" ] || state="$(_remote_device_field "$doc" '$.state')"
  case "$state" in
    device_revoked) return 0 ;;
    device_expired|device_replaced) printf '%srun: bash %s reapprove %s' "$sep" "$(agmsg_shq "$SKILL_DIR/scripts/remote.sh")" "$(agmsg_shq "$team")" ;;
    *) printf '%srun: bash %s sync start %s' "$sep" "$(agmsg_shq "$SKILL_DIR/scripts/remote.sh")" "$(agmsg_shq "$team")" ;;
  esac
}

_remote_reapprove_needed_line() {
  echo "this machine must be approved again on that server: remote.sh reapprove $1"
}

# _remote_credential_rows <team> -> status rows (no leading indent) about the credential, or none.
_remote_credential_rows() {
  local team="$1" doc="${2-}" id valid state origin line
  [ -n "$doc" ] || return 0
  id="$(_remote_device_field "$doc" '$.device_id')"
  valid="$(_remote_device_field "$doc" '$.token_valid_until')"
  state="$(_remote_device_field "$doc" '$.state')"
  origin="$(_remote_device_field "$doc" '$.origin')"
  [ -n "$id" ] || return 0
  if line="$(_remote_credential_say "$state" "$team" "$origin")"; then
    echo "credential: device $id; $line"
  elif [ -n "$valid" ]; then
    echo "credential: device $id, token valid until $(_remote_local_hhmm "$valid")"
  else
    echo "credential: device $id, no token fetched yet"
  fi
}

# _remote_local_hhmm <iso time> -> HH:MM in local time; the input unchanged if it cannot be read.
_remote_local_hhmm() {
  local t="$1" out
  out="$(date -d "$t" +%H:%M 2>/dev/null)" || out="$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "${t%%.*}Z" +%H:%M 2>/dev/null)" || out=""
  [ -n "$out" ] && printf '%s' "$out" || printf '%s' "$t"
}

# _remote_say_server_message <body-json> [max-chars]
# A limit the server states (the limit, the count, the step to take) is shown
# exactly as it came, on its own line before the code line, never paraphrased.
# Only what makes it safe to print is changed: control characters are dropped,
# any address-shaped path segment is redacted, and it is cut at max-chars
# (1000 by default), never mid-word.
_remote_say_server_message() {
  local doc="${1:-}" max="${2:-1000}" msg
  [ -n "$doc" ] || return 0
  msg="$(_remote_device_field "$doc" '$.error.message')"
  [ -n "$msg" ] || msg="$(_remote_device_field "$doc" '$.error_description')"
  [ -n "$msg" ] || msg="$(_remote_device_field "$doc" '$.message')"
  [ -n "$msg" ] || return 0
  # One rule for the control/escape-character strip and the truncation --
  # refusalDetail/truncateAtWord in remote-sync.mjs, the same rule the engine
  # itself uses for the refusal record -- not a second, looser bash copy. A
  # bash-side tr stripped only C0/DEL (missing C1, U+2028/U+2029, ANSI CSI/OSC
  # escapes), and a byte-wise ${msg:0:$max} under LC_ALL=C can split a
  # multi-byte character; node's [...text] truncation is code-point-safe.
  # One process on this one display path.
  msg="$(printf '%s' "$msg" | node "$SCRIPT_DIR/internal/remote-sync.mjs" sanitize-message --max "$max")"
  msg="$(printf '%s' "$msg" | sed -E 's#/t/[^/[:space:]"]+#/t/<redacted>#g')"
  [ -n "$msg" ] || return 0
  echo "agmsg: $msg" >&2
}

# _remote_escrow_error <status> <body-file> <what> prints the server's stated
# message (if it sent one) and then one stated line. Only a code shaped like the
# protocol's own is echoed on the stated line.
_remote_escrow_error() {
  local status="$1" body="$2" what="$3" doc code
  doc="$(cat "$body" 2>/dev/null || true)"
  _remote_say_server_message "$doc"
  code="$(_remote_device_field "$doc" '$.error.code')"
  [ -n "$code" ] || code="$(_remote_device_field "$doc" '$.error')"
  case "$code" in
    *[!a-z0-9_-]*|'') code="" ;;
  esac
  echo "agmsg: $what (HTTP $status${code:+, $code})." >&2
  # Background result contains only a validated status/code, never a body or URL.
  if [ "${_REMOTE_ESCROW_REPORT_RESULT:-0}" = 1 ]; then
    case "$status" in [1-5][0-9][0-9]) printf 'escrow-result %s %s\n' "$status" "${code:--}" ;; esac
  fi
}

# The held epoch comes from the confirmed chain, or from the team's key list
# and identity files while an authenticated import is writing its sync config.
# This is a refresh counter only: body builders still require a confirmed chain.
_remote_escrow_local_state() {
  local doc
  doc="$(bash "$SCRIPT_DIR/remote-sync.sh" held-age-state --team "$1")" || return 1
  _REMOTE_ESCROW_LOCAL_EPOCH="$(_remote_device_field "$doc" '$.epoch')"
  _REMOTE_ESCROW_LOCAL_SHA="$(_remote_device_field "$doc" '$.snapshot_sha256')"
  case "$_REMOTE_ESCROW_LOCAL_EPOCH" in ''|*[!0-9]*) return 1 ;; esac
}

_remote_escrow_local_epoch() {
  _remote_escrow_local_state "$1" || return 1
  printf '%s\n' "$_REMOTE_ESCROW_LOCAL_EPOCH"
}

# Compare a locally held confirmed key with the server before calling it current.
# 0: held current/newer history or no server copy; 1: server is newer; 2: could not check.
# Own-key teams never ask the server for a copy.
_remote_escrow_key_current() { # <team> <cfg> <endpoint> <team-id>
  local team="$1" cfg="$2" endpoint="$3" team_id="$4" epoch digest
  [ "$(_remote_team_mode_of "$cfg")" != own ] || return 0
  _remote_escrow_local_state "$team" || return 3
  epoch="$_REMOTE_ESCROW_LOCAL_EPOCH"
  digest="$_REMOTE_ESCROW_LOCAL_SHA"
  _remote_escrow_query_epoch "$endpoint" "$team_id" "$(_remote_team_mode_of "$cfg")" || {
    return 2
  }
  [ "$_REMOTE_ESCROW_EPOCH" -gt 0 ] || return 0
  # A malformed count is an unchecked answer, never a reason to stop a working engine.
  [[ "$_REMOTE_ESCROW_EPOCH" =~ ^[1-9][0-9]{0,2}$|^1000$ ]] || return 2
  [ "$epoch" -ge "$_REMOTE_ESCROW_EPOCH" ] || return 1
  # A computer already ahead must never replace its retained chain with an older copy.
  [ "$epoch" -le "$_REMOTE_ESCROW_EPOCH" ] || return 0
  # A valid multi-key import can be between its key write and sync setup.
  # It already holds this epoch; no newer-key or network notice is warranted.
  [ -n "$digest" ] && [ "$digest" != null ] || return 0
  case "$_REMOTE_ESCROW_SNAPSHOT_SHA" in ''|*[!0-9a-f]*) return 2 ;; esac
  [ "${#_REMOTE_ESCROW_SNAPSHOT_SHA}" -eq 64 ] || return 2
  [ "$digest" = "$_REMOTE_ESCROW_SNAPSHOT_SHA" ] || return 2
}


# Public pending-key state, shared with the engine's existing refusal record.
_remote_key_wait_record() { # <team> <approval|checking|own> [notice-said]
  local team="$1" route="$2" said="${3:-0}" code=key-import-required doc old held_epoch state
  [ "$route" != approval ] || code=key-approval-required
  old="$(_remote_sync_engine_refusal_current "$team")"
  held_epoch="$(_remote_device_field "$old" '$.held_epoch')"
  case "$held_epoch" in ''|null|*[!0-9]*)
    held_epoch=null
    if state="$(bash "$SCRIPT_DIR/remote-sync.sh" held-age-state --team "$team" --for-key-wait 1 2>/dev/null)"; then
      held_epoch="$(_remote_device_field "$state" '$.epoch')"
      case "$held_epoch" in ''|*[!0-9]*) held_epoch=null ;; esac
    fi ;;
  esac
  if [ "$(_remote_device_field "$old" '$.key_route')" = "$route" ] &&
      [ "$(_remote_device_field "$old" '$.notice_said')" = 1 ]; then said=1; fi
  [ "$said" != 1 ] || said=true
  [ "$said" = true ] || said=false
  doc="$(_remote_sql "SELECT json_object('type','sync_refusal','status',null,'code','$code','key_route','$route','held_epoch',$held_epoch,'notice_said',json('$said'),'at','$(date -u +%Y-%m-%dT%H:%M:%SZ)');")" || return 1
  agmsg_write_atomic "$(_remote_sync_engine_refusal "$team")" "$doc"
}

# One line for a newer-key wait proved by a fetch round. Formatting only: the
# reason/route is used by send and inbox; no durable wait state is added.
_remote_key_wait_fetch_line() { # <team> <config> <own|approval>
  local team="$1" cfg="$2" route="$3" reason endpoint
  if [ "$route" = approval ]; then
    printf '%s\n' "This team's key was changed on another computer. This computer has to be approved once more to get the new one. Run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")"
    return 0
  fi
  if [ "$(_remote_team_mode_of "$cfg")" = own ]; then
    reason="This team's key was changed on another computer, and this team keeps its own key. To get the new one,"
  else
    reason="This computer needs a newer key for this team. If the team keeps its own key,"
  fi
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  if _remote_is_agmsg_cloud "$endpoint"; then
    printf '%s\n' "$reason run here: agmsg-cloud sync $(agmsg_shq "$team") (then, on a computer that has it: agmsg-cloud approve $(agmsg_shq "$team"))."
  else
    printf '%s\n' "$reason on a computer that has it, run: bash <that-install>/scripts/key.sh handoff $(agmsg_shq "$team") --out <file>; copy the file here, then run here: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") unlock $(agmsg_shq "$team") --bundle <file> --confirm-digest <sha256>"
  fi
}

# Only the key step after a stated fetch exit 18 requests this guidance. An
# ordinary fetch preflight can return 11 for a healthy own-key team too.
_remote_key_wait_fetch_missing() { # <team> <config> <own|approval>
  [ "${AGMSG_FETCH_KEY_WAIT:-}" = 1 ] || return 0
  printf 'agmsg: '
  _remote_key_wait_fetch_line "$1" "$2" "$3"
} >&2

# A typed fetch states the one approval command once; background retries only
# record the state. The durable marker also prevents another engine start log.
_remote_key_wait_fetch_denied() {
  local team="$1" line old
  line="agmsg: this computer needs the newer key of team '$team' and has to be approved once more to get it. Messages sent since the key was changed cannot be read here until then; messages you send are kept and go out after that. Run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")"
  old="$(_remote_sync_engine_refusal_current "$team")"
  if [ "$(_remote_device_field "$old" '$.key_route')" != approval ] ||
      [ "$(_remote_device_field "$old" '$.notice_said')" != 1 ]; then
    printf '%s\n' "$line" >> "$(_remote_sync_engine_log "$team")" || true
  fi
  _remote_key_wait_record "$team" approval 1 || true
  printf '%s\n' "$line" >&2
}

_remote_key_wait_say_status() { # <team> <config> <route> <engine-state>
  local team="$1" cfg="$2" key_wait_route="$3" engine_state="$4"
  if [ "$key_wait_route" = approval ]; then
    printf '\t\t%s\n' "key: this computer needs the newer key of this team and has to be approved once more to get it. Messages sent since the key was changed cannot be read here until then; messages you send are kept and go out after that."
    printf '\t\t%s\n' "run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")"
  elif [ "$key_wait_route" = checking ]; then
    local endpoint
    endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
    if ! _remote_is_agmsg_cloud "$endpoint" && ! _remote_has_device "$endpoint"; then
      printf '\t\t%s\n' "key: If this team keeps its own key (it was connected with --e2ee), the new one comes by hand."
      _remote_own_key_route "$team" "$endpoint" handoff-only
      return 0
    fi
    local checking_retry="run the same command again later"
    if [ "$engine_state" = running ] || { [ "$engine_state" = agmsgd ] &&
        [ "$(_remote_json_field "$(_remote_agmsgd_view "$team" json)" '$.engine_state')" = running ]; }; then
      checking_retry="it will be tried again"
    fi
    printf '\t\t%s\n' "key: could not check with the server for a newer key; $checking_retry. Messages you send are kept and go out later."
  elif [ "$key_wait_route" = own ]; then
    if [ "$(_remote_team_mode_of "$cfg")" = own ]; then
      printf '\t\t%s\n' "key: this team keeps its own key, so the newer key has to come from a computer that has it."
    else
      printf '\t\t%s\n' "key: If this team keeps its own key (it was connected with --e2ee), the new one comes by hand."
    fi
    _remote_own_key_route "$team" "$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  fi
}

_remote_key_wait_route() {
  local raw code route
  raw="$(_remote_sync_engine_refusal_current "$1")"
  code="$(_remote_device_field "$raw" '$.code')"
  case "$code" in key-import-required|key-approval-required) ;; *) return 0 ;; esac
  route="$(_remote_device_field "$raw" '$.key_route')"
  case "$route" in approval|checking|own) printf '%s' "$route" ;; esac
}

# _remote_escrow_publish_epoch <team> <cfg> <origin> <address> <remote-team-id>
# Sends the team's epochs the server does not hold
# yet, oldest first, each with its own key and snapshot from this machine's key
# chain. A run that stopped part way is finished by running it again, and with
# nothing missing it sends the newest epoch once more as a repeat check: the
# same key already held there is fine; another key is a stop.
_REMOTE_ONE_KIND_FROM_FIRST_EPOCH=0
_REMOTE_ONE_KIND_LISTED=0
# One private, run-scoped copy of the server's public answer. Every body still
# checks local own-key intent; legacy permission checks reuse this answer.
# A killed run may leave this private file: it contains public metadata and
# sealed copies only, never a readable identity.
_remote_escrow_with_query_cache() {
  local AGMSG_ESCROW_SERVER_RESPONSE _REMOTE_ESCROW_QUERY_CACHE_KEY="" _REMOTE_ESCROW_QUERY_CACHE_OWNED=1 rc=0
  AGMSG_ESCROW_SERVER_RESPONSE="$(mktemp "${TMPDIR:-/tmp}/agmsg-escrow-query.XXXXXX")" || return 1
  export AGMSG_ESCROW_SERVER_RESPONSE
  "$@" || rc=$?
  rm -f "$AGMSG_ESCROW_SERVER_RESPONSE"
  return "$rc"
}

_remote_escrow_publish_epoch() {
  if [ "${_REMOTE_ESCROW_QUERY_CACHE_OWNED:-0}" = 1 ]; then
    _remote_escrow_publish_epoch_run "$@"
  else
    _remote_escrow_with_query_cache _remote_escrow_publish_epoch_run "$@"
  fi
}

_remote_escrow_publish_epoch_run() {
  local team="$1" cfg="$2" origin="${3%/}" address="${4%/}" remote_team_id="$5" \
    local_epoch server_epoch next team_mode
  bash "$SCRIPT_DIR/remote-sync.sh" escrow-publish-check --team "$team" --own-only 1 || return 1
  team_mode="$(_remote_team_mode_of "$cfg")"
  local_epoch="$(_remote_escrow_local_epoch "$team")" || return 1
  _remote_escrow_query_epoch "$address" "$remote_team_id" "$team_mode" || {
    echo "agmsg: Could not ask the server about the team key, so nothing was sent; it will be tried again." >&2; return 1; }
  server_epoch="$_REMOTE_ESCROW_EPOCH"
  # Another computer is ahead. Nothing this computer holds needs publishing;
  # the engine's ordinary missing-key path fetches the newer bundle.
  [ "$server_epoch" -le "$local_epoch" ] || return 0
  local policy_status=0 policy_out
  policy_out="$(bash "$SCRIPT_DIR/remote-sync.sh" escrow-publish-check --team "$team" 2>&1)" || policy_status=$?
  # A legacy repeat with an unmatched snapshot is not permission to send a
  # key, and it is not evidence that this computer has a key waiting to upload.
  if [ "$policy_status" -ne 0 ]; then
    if [ "$server_epoch" -eq "$local_epoch" ] && [ "${_REMOTE_ESCROW_BACKGROUND:-0}" = 1 ]; then
      echo "agmsg: the server's copy of the key of team $team differs from this computer's; nothing was sent." >&2
      return 0
    fi
    [ -z "$policy_out" ] || printf '%s\n' "$policy_out" >&2
    return "$policy_status"
  fi
  next=$((server_epoch + 1))
  if [ "$next" -gt "$local_epoch" ]; then next="$local_epoch"; fi
  # A team whose own key history moves to a one-kind server: every epoch from 1, each one, in order. An epoch
  # the server already holds answers with its key id and public half, which _remote_escrow_send_epoch compares.
  if [ "$_REMOTE_ONE_KIND_FROM_FIRST_EPOCH" -eq 1 ]; then next=1; fi
  # A rotation seals every epoch 1..N. Once per run, before any sealing, an account-key team fetches
  # this machine's own bundle and imports it (it may hold epochs this machine lacks); the body is then
  # refused only if an epoch is still missing, which is stated with its number. The probe must answer
  # exactly v1 or v2: a failed or odd answer is stated and nothing is sent.
  if [ "$local_epoch" -gt 1 ]; then
    local body_kind bundle_err
    body_kind="$(bash "$SCRIPT_DIR/remote-sync.sh" escrow-epoch-body --team "$team" --epoch "$local_epoch" --team-id "$remote_team_id" --probe-v2 1 2>/dev/null)" || body_kind=""
    case "$body_kind" in
      v1) ;;
      v2)
        # Best effort: a bundle that holds no more than this machine already has is refused by the
        # import as a truncation, which is the normal case on the machine that rotated, and is not
        # said. Any other failure (network, unreadable bundle) is said in one line and the run goes on:
        # what keeps the registration safe is the body build, which refuses unless epochs 1..N-1 are
        # all here, naming the missing one.
        bundle_err="$(_remote_escrow_install_bundle "$team" "$address" "$address" "$remote_team_id" 2>&1 >/dev/null)" || {
          case "$bundle_err" in
            *"cannot replace or truncate a confirmed age snapshot chain"*) ;;
            *) echo "agmsg: this computer's own copy of the team key history could not be refreshed before rotating${bundle_err:+ (${bundle_err##*$'\n'})}; going on with the history it already holds." >&2 ;;
          esac; } ;;
      *)
        echo "agmsg: could not tell which form of the team key the server takes; the key was not sent. It stays queued here and is tried again later." >&2
        return 1 ;;
    esac
  fi
  while [ "$next" -le "$local_epoch" ]; do
    _remote_escrow_send_epoch "$team" "$address" "$remote_team_id" "$next" || return 1
    next=$((next + 1))
  done
}

# _remote_escrow_refusal <response-file>: the server's reason code of a refusal, flat or nested.
_remote_escrow_refusal() {
  local doc code
  doc="$(cat "$1" 2>/dev/null || true)"
  code="$(_remote_device_field "$doc" '$.error.code')"
  [ -n "$code" ] || code="$(_remote_device_field "$doc" '$.error')"
  printf '%s' "$code"
}

# _remote_escrow_send_epoch <team> <address> <remote-team-id> <epoch>
# Sends one epoch from this machine's chain; 0 when the server took it or already
# held the same key.
_remote_escrow_send_epoch() {
  local team="$1" address="${2%/}" remote_team_id="$3" epoch="$4" body out code doc got_key got_recipient key_id recipient meta team_mode
  team_mode="$(_remote_team_mode_of "$(_remote_team_config "$team")")"
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-escrow-body.XXXXXX")"
  out="$(mktemp "${TMPDIR:-/tmp}/agmsg-escrow-out.XXXXXX")"
  chmod 600 "$body"
  ( umask 077; bash "$SCRIPT_DIR/remote-sync.sh" escrow-epoch-body --team "$team" --epoch "$epoch" --team-id "$remote_team_id" > "$body" ) || {
    rm -f "$body" "$out"; echo "agmsg: could not prepare the team key for the server; nothing was sent." >&2; return 1; }
  # The body holds the private key, so it is only ever read by the file the
  # request sends; what is compared with the server's answer comes from a
  # separate call that returns the public half alone.
  meta="$(bash "$SCRIPT_DIR/remote-sync.sh" escrow-epoch-body --team "$team" --epoch "$epoch" --meta 1)" || {
    rm -f "$body" "$out"; echo "agmsg: could not read the team key's public half; nothing was sent." >&2; return 1; }
  key_id="$(_remote_device_field "$meta" '$.key_id')"
  recipient="$(_remote_device_field "$meta" '$.recipient')"
  code="$(_remote_http_json_call_retrying POST "$address/v1/keys/epochs" "$body" "$out" "$remote_team_id" "$team_mode")" || code="000"
  # A v2 registration the server refuses for a reason that one more look can settle is sent once more
  # per reason, with nothing shown: the team's device list moved (seal to the list as it is now), or
  # the server holds more epochs than this machine's copy (fetch this machine's own bundle, import
  # it, seal again). A second refusal for the same reason is stated; the epoch stays on this machine.
  local refused retried_devices=0 retried_copy=0
  while [ "$code" = "409" ]; do
    refused="$(_remote_escrow_refusal "$out")"
    if [ "$refused" = "devices_changed" ] && [ "$retried_devices" -eq 0 ]; then
      retried_devices=1
    elif [ "$refused" = "copy_covers_less" ] && [ "$retried_copy" -eq 0 ]; then
      retried_copy=1
      # The server explicitly says the answer changed during this run. Only
      # this conflict invalidates the stable-run cache before fetching again.
      _REMOTE_ESCROW_QUERY_CACHE_KEY=""
      _remote_escrow_query_epoch "$address" "$remote_team_id" "$team_mode" || {
        rm -f "$body" "$out"
        echo "agmsg: could not ask the server about its newer team key history; nothing more was sent." >&2
        return 1; }
      _remote_escrow_install_bundle "$team" "$address" "$address" "$remote_team_id" >/dev/null 2>&1 || {
        rm -f "$body" "$out"
        echo "agmsg: the server holds more of this team's key history than this computer, and this computer could not fetch it; the key was not sent. It stays queued here; another computer of the team can rotate." >&2
        return 1; }
    else
      break
    fi
    ( umask 077; bash "$SCRIPT_DIR/remote-sync.sh" escrow-epoch-body --team "$team" --epoch "$epoch" --team-id "$remote_team_id" > "$body" ) || {
      rm -f "$body" "$out"; echo "agmsg: could not prepare the team key for the server; nothing was sent." >&2; return 1; }
    code="$(_remote_http_json_call_retrying POST "$address/v1/keys/epochs" "$body" "$out" "$remote_team_id" "$team_mode")" || code="000"
  done
  if [ "$code" = "409" ]; then
    case "$(_remote_escrow_refusal "$out")" in
      devices_changed)
        rm -f "$body" "$out"
        echo "agmsg: the team's list of computers changed twice while the team key was being sent, so it was not sent; it stays queued on this machine and is tried again later." >&2
        return 1 ;;
      copy_covers_less)
        rm -f "$body" "$out"
        echo "agmsg: the server still holds more of this team's key history than the copy this computer sent, so the key was not sent; it stays queued here. Another computer of the team that holds every epoch can rotate." >&2
        return 1 ;;
    esac
  fi
  rm -f "$body"
  case "$code" in
    201)
      doc="$(cat "$out" 2>/dev/null || true)"; rm -f "$out"
      if [ "$(_remote_device_field "$doc" '$.status')" = "registered" ] && [ "$(_remote_device_field "$doc" '$.epoch')" = "$epoch" ]; then
        return 0
      fi
      echo "agmsg: the server's answer to the team key was not the expected one; no sync engine was started." >&2
      return 1 ;;
    200)
      doc="$(cat "$out" 2>/dev/null || true)"; rm -f "$out"
      got_key="$(_remote_device_field "$doc" '$.key_id')"
      got_recipient="$(_remote_device_field "$doc" '$.recipient')"
      if [ "$(_remote_device_field "$doc" '$.status')" != "exists" ] || [ "$(_remote_device_field "$doc" '$.epoch')" != "$epoch" ] \
         || [ -z "$got_key" ] || [ -z "$got_recipient" ]; then
        echo "agmsg: the server's answer to the team key was not the expected one; no sync engine was started." >&2
        return 1
      fi
      # The same key is the same key id AND the same public half.
      if [ "$got_key" = "$key_id" ] && [ "$got_recipient" = "$recipient" ]; then return 0; fi
      if [ "$epoch" -eq 1 ]; then
        echo "agmsg: the server already holds a different key for this team's first epoch; nothing was changed there." >&2
        echo "agmsg: pull that team from the server instead of connecting a second copy of it." >&2
      else
        echo "agmsg: the server already holds a different key for epoch $epoch of this team; nothing was changed there." >&2
        echo "agmsg: fetch it with: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")" >&2
      fi
      return 1 ;;
    *)
      _remote_escrow_note_wait "$code" "$out"
      _remote_escrow_error "$code" "$out" "the server did not accept the team key"; rm -f "$out"; return 1 ;;
  esac
}

# The server's wait after a 429, carried to the caller that schedules the next try (escrow-sync prints
# it for the engine). Set to nothing at the start of every escrow-sync.
_REMOTE_ESCROW_RETRY_AFTER=""
# One line on stdout, read by the engine that runs escrow-sync: the wait the server asked for.
_remote_escrow_say_wait() {
  [ -z "$_REMOTE_ESCROW_RETRY_AFTER" ] || printf 'retry-after %s\n' "$_REMOTE_ESCROW_RETRY_AFTER"
}
_remote_escrow_note_wait() {
  local wait
  # Query failures already know their HTTP status. Carry it with builtins;
  # do not add a parser process merely to describe a failed background check.
  if [ "${_REMOTE_ESCROW_REPORT_RESULT:-0}" = 1 ]; then
    case "$1" in [1-5][0-9][0-9]) printf 'escrow-result %s -\n' "$1" ;; esac
  fi
  [ "$1" = "429" ] || return 0
  wait="$(_remote_device_field "$(cat "$2" 2>/dev/null || true)" '$.retry_after_s')"
  case "$wait" in ''|*[!0-9]*) return 0 ;; esac
  _REMOTE_ESCROW_RETRY_AFTER="$wait"
}

# The same question with its answer in _REMOTE_ESCROW_EPOCH instead of on stdout, so a caller that
# must keep what the query learned (the server's wait after a 429) can run it in its own shell.
_REMOTE_ESCROW_EPOCH=""
_REMOTE_ESCROW_SNAPSHOT_SHA=""
_remote_escrow_query_epoch() {
  local resp code last team_mode="${3:-}" cache_key="${1%/} $2 ${3:-}"
  _REMOTE_ESCROW_EPOCH=""
  _REMOTE_ESCROW_SNAPSHOT_SHA=""
  _REMOTE_ESCROW_NOT_FOUND=0
  if [ "${_REMOTE_ESCROW_QUERY_CACHE_KEY:-}" = "$cache_key" ] && [ -s "${AGMSG_ESCROW_SERVER_RESPONSE:-}" ]; then
    if grep -q 'no_team_key' "$AGMSG_ESCROW_SERVER_RESPONSE"; then _REMOTE_ESCROW_EPOCH=0; return 0; fi
    last="$(_remote_device_field "$(cat "$AGMSG_ESCROW_SERVER_RESPONSE")" '$.epochs[#-1]')"
    case "$last" in ''|*[!0-9]*) return 1 ;; esac
    _REMOTE_ESCROW_EPOCH="$last"
    _REMOTE_ESCROW_SNAPSHOT_SHA="$(_remote_device_field "$(cat "$AGMSG_ESCROW_SERVER_RESPONSE")" '$.snapshot_sha256')"
    return 0
  fi
  resp="$(mktemp "${TMPDIR:-/tmp}/agmsg-escrow-resp.XXXXXX")"
  code="$(_remote_http_get_json_retrying "${1%/}/v1/keys/bundle" "$2" "$resp" "$team_mode")" || code="000"
  if [ "$code" = "409" ] && grep -q 'no_team_key' "$resp" 2>/dev/null; then
    _REMOTE_ESCROW_EPOCH=0
  elif [ "$code" = "200" ]; then
    last="$(_remote_device_field "$(cat "$resp")" '$.epochs[#-1]')"
    case "$last" in ''|*[!0-9]*) rm -f "$resp"; return 1 ;; esac
    _REMOTE_ESCROW_EPOCH="$last"
    _REMOTE_ESCROW_SNAPSHOT_SHA="$(_remote_device_field "$(cat "$resp")" '$.snapshot_sha256')"
  else
    if [ "$code" = 404 ] && [ "$(_remote_escrow_error_code "$resp")" = not_found ]; then
      _REMOTE_ESCROW_NOT_FOUND=1
    fi
    _remote_escrow_note_wait "$code" "$resp"; rm -f "$resp"; return 1
  fi
  if [ "${_REMOTE_ESCROW_QUERY_CACHE_OWNED:-0}" = 1 ]; then
    if ! cat "$resp" > "$AGMSG_ESCROW_SERVER_RESPONSE"; then rm -f "$resp"; return 1; fi
    _REMOTE_ESCROW_QUERY_CACHE_KEY="$cache_key"
  fi
  rm -f "$resp"
}

# _remote_escrow_open_bundle <team> <origin> <address> <remote-team-id> <out-file>
# Fetches the key bundle sealed to this machine's device key and opens it into
# <out-file> (new, mode 600). Nothing is installed: both the install below and the
# pull's key-first step start here, and every check the open makes applies to both.
# Set by _remote_escrow_open_bundle when the server answered that it holds no key for
# the team: either the team keeps its own key (connected with --e2ee) or the computer
# that created it has not sent the key yet.
_remote_escrow_error_code() {   # <response-file> -> the answer's error code, exactly (error.code, or error when it is a string)
  local doc code
  doc="$(cat "$1" 2>/dev/null || true)"
  code="$(_remote_device_field "$doc" '$.error.code')"
  [ -n "$code" ] || code="$(_remote_device_field "$doc" '$.error')"
  printf '%s' "$code"
}
_REMOTE_ESCROW_NO_KEY=0
# Set to 1 when the server answered 404 not_found for the key: with an account key that is how it
# says this device's approval did not name the team (see _remote_device_approve_team). A caller that
# means to act on it sets _REMOTE_ESCROW_NOT_FOUND_QUIET=1 so the answer is not also printed as an error.
_REMOTE_ESCROW_NOT_FOUND=0
_remote_escrow_open_bundle() {
  local team="$1" origin="${2%/}" address="${3%/}" remote_team_id="$4" out_file="$5" \
    identity_file resp code rc=0 team_mode
  _REMOTE_ESCROW_NO_KEY=0
  _REMOTE_ESCROW_NOT_FOUND=0
  _remote_escrow_ensure_device_key || return 1
  identity_file="$(_remote_device_identity_file "$origin" "$team")"
  team_mode="$(_remote_team_mode_of "$(_remote_team_config "$team")")"
  resp="$(mktemp "${TMPDIR:-/tmp}/agmsg-escrow-resp.XXXXXX")"
  if [ "${_REMOTE_ESCROW_QUERY_CACHE_OWNED:-0}" = 1 ] &&
      [ "${_REMOTE_ESCROW_QUERY_CACHE_KEY:-}" = "$address $remote_team_id $team_mode" ] &&
      ! grep -q 'no_team_key' "$AGMSG_ESCROW_SERVER_RESPONSE"; then
    cat "$AGMSG_ESCROW_SERVER_RESPONSE" > "$resp" || { rm -f "$resp"; return 1; }
    code=200
  else
    code="$(_remote_http_get_json_retrying "$address/v1/keys/bundle" "$remote_team_id" "$resp" "$team_mode")" || code="000"
  fi
  if [ "$code" != "200" ]; then
    if [ "$code" = "409" ] && grep -q 'no_team_key' "$resp" 2>/dev/null; then
      # pull says this in its own words, as the next step rather than an error
      [ "${_REMOTE_ESCROW_NO_KEY_QUIET:-0}" = 1 ] \
        || echo "agmsg: the server holds no key for this team yet; nothing was installed." >&2
      _REMOTE_ESCROW_NO_KEY=1
    elif [ "$code" = "404" ] && [ "$(_remote_escrow_error_code "$resp")" = "not_found" ]; then
      _REMOTE_ESCROW_NOT_FOUND=1
      [ "${_REMOTE_ESCROW_NOT_FOUND_QUIET:-0}" = 1 ] \
        || _remote_escrow_error "$code" "$resp" "the server did not send the team's key bundle"
    else
      _remote_escrow_error "$code" "$resp" "the server did not send the team's key bundle"
    fi
    rm -f "$resp"; return 1
  fi
  # Under a key file the device key is read from it through a private copy. The copy is made only
  # now, and only inside this subshell, whose own traps remove it on any exit or signal (the
  # caller's traps are not touched); it exists only while the bundle is opened, under this install's
  # private run/ directory.
  ( umask 077
    kf_dir=""
    if [ -n "${AGMSG_KEY_FILE:-}" ]; then
      mkdir -p "$CONNECTION_ROOT/run" || exit 1
      # A copy a killed run left behind (kill -9, power loss) is removed here once it is older than
      # ten minutes. That is an age policy, not proof that nothing uses it: an open lasts seconds,
      # and a process suspended for longer than that would find its copy gone and fail to open the
      # bundle, which the next run repeats. Paths are read whole (NUL-delimited), so a space or a
      # newline in the install path never splits one.
      find "$CONNECTION_ROOT/run" -maxdepth 1 -type d -name 'escrow-key.*' -mmin +10 -print0 2>/dev/null |
        while IFS= read -r -d '' stale_dir; do
          rm -f "$stale_dir/identity"; rmdir "$stale_dir" 2>/dev/null
        done
      kf_dir="$(mktemp -d "$CONNECTION_ROOT/run/escrow-key.XXXXXX")" || exit 1
      trap 'rm -f "$kf_dir/identity"; rmdir "$kf_dir" 2>/dev/null' EXIT
      trap 'exit 1' INT TERM HUP
      identity_file="$kf_dir/identity"
      "$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/key-file-cli.mjs" write-device-identity "$AGMSG_KEY_FILE" \
        --out "$identity_file" >/dev/null || {
        echo "agmsg: this machine's device key could not be read from the key file" >&2; exit 1; }
    fi
    bash "$SCRIPT_DIR/remote-sync.sh" escrow-open-bundle \
      --response "$resp" --identity "$identity_file" --out "$out_file" ) || rc=$?
  rm -f "$resp"
  return "$rc"
}

# _remote_is_agmsg_cloud <endpoint>: true when the team's server is agmsg cloud, by its
# own host names (agmsg.cloud and its subdomains) or because agmsg cloud's CLI on this
# computer holds a credential for that server.
_remote_is_agmsg_cloud() {
  local origin host cred
  origin="$(_remote_endpoint_origin "$1")"
  host="${origin#*://}"; host="${host%%:*}"
  case "$host" in agmsg.cloud|*.agmsg.cloud) return 0 ;; esac
  cred="${AGMSG_CLOUD_HOME:-$HOME/.agmsg-cloud}/credentials.json"
  [ -n "$origin" ] && [ -f "$cred" ] && grep -qF -e "\"$origin\"" -e "\"$origin/" "$cred" 2>/dev/null
}

# _remote_own_key_route <team> <endpoint> [handoff-only]: what to run when the server keeps no copy of
# the team key. A team connected with --e2ee holds its own key, so it reaches another
# computer only from one that has it: on agmsg cloud through its CLI (sync here,
# approve on the key holder after the eight digits match), elsewhere by a handoff file.
_remote_own_key_route() {
  local team="$1" endpoint="$2"
  if _remote_is_agmsg_cloud "$endpoint"; then
    echo "agmsg: if this team keeps its own key (it was connected with --e2ee), the server has no copy to send; the key comes from a computer that has it, through the agmsg-cloud command." >&2
    echo "agmsg: run here: agmsg-cloud login, then agmsg-cloud sync $(agmsg_shq "$team")  (it asks to be added, waits, and installs the key once approved)" >&2
    echo "agmsg: on a computer that has the key, run: agmsg-cloud approve $(agmsg_shq "$team"), and compare the eight digits on both screens" >&2
  else
    echo "agmsg: if this team keeps its own key (it was connected with --e2ee), bring the key from a computer that has it. There, run:" >&2
    echo "agmsg:   bash $(agmsg_shq "$SKILL_DIR/scripts/key.sh") handoff $(agmsg_shq "$team") --out <file>" >&2
    echo "agmsg: then copy the file here over a channel you trust, and run, with the Snapshot SHA-256 it printed there:" >&2
    echo "agmsg:   bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") unlock $(agmsg_shq "$team") --bundle <file> --confirm-digest <sha256>" >&2
  fi
  if [ "${3:-}" != handoff-only ]; then
    echo "agmsg: if the team was just created on another computer, its key may not have reached the server yet; try again in a minute: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")" >&2
  fi
}

# _remote_escrow_install_bundle <team> <origin> <address> <remote-team-id>
# Fetches the key bundle sealed to this machine's device key, opens it, and
# hands it to the existing import (unlock --authenticated-bundle-stdin). Nothing
# is installed unless every check passes.
_remote_escrow_install_bundle() {
  local team="$1" opened_dir rc=0
  # The opened bundle is written into a private directory this call made, at a
  # fixed name, and only that directory is removed afterwards.
  opened_dir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-escrow-bundle.XXXXXX")" || return 1
  chmod 700 "$opened_dir" 2>/dev/null || true
  if ! _remote_escrow_open_bundle "$1" "$2" "$3" "$4" "$opened_dir/bundle"; then
    rm -rf "$opened_dir"; return 1
  fi
  AGMSG_UNLOCK_KEY_KIND=service-key AGMSG_UNLOCK_BACKGROUND_CONFIRMATION="${_REMOTE_ESCROW_CONFIRMATION:-0}" \
    bash "$SCRIPT_DIR/remote.sh" unlock "$team" --authenticated-bundle-stdin < "$opened_dir/bundle" || rc=$?
  rm -rf "$opened_dir"
  return "$rc"
}

# The words of the key repair, all in one place (a later change that makes one approval cover every
# team takes this out). <kind>: pulled (a first pull by name ended without the key), asking (about to
# ask for one more approval), failed (the key could not be installed), background (a run that never
# opens an approval page), still (asked, and the server still does not give the key).
_remote_key_repair_say() {   # <kind> <team>
  local kind="$1" team="$2" cmd
  cmd="bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")"
  case "$kind" in
    pulled)
      echo "agmsg: team '$team' was pulled, but this computer may not read it yet. To finish, run this and approve once more in the browser:" >&2
      echo "agmsg:   $cmd" >&2 ;;
    asking)
      echo "agmsg: this computer may not read team '$team' yet. Asking for one more approval, for this team." >&2 ;;
    failed)
      echo "agmsg: team '$team' was pulled, but its key could not be installed, so its messages cannot be read here yet." >&2
      echo "agmsg: to try again: $cmd" >&2 ;;
    background)
      echo "agmsg: the approval of this computer does not name team '$team'; run: $cmd" >&2 ;;
    still)
      echo "agmsg: the server still does not give the key of team '$team' to this computer after that approval." >&2 ;;
  esac
}

# _remote_escrow_install_asking <team> <origin> <address> <remote-team-id> <device-origin> <may-ask> -> 0 when
# the key was installed. The server answers 404 not_found for the key of a team that this computer's
# approval did not name (agmsg cloud hands a key to a device only for the teams its approval named).
# When <may-ask> is 1 that answer is acted on once: an approval that names the team id is asked for
# (the page opens), then the key is fetched again. When it is 0 the answer is left for the caller to
# state (a first approval opened in this run, a background run, an own-key team: none opens a page here).
# One approval at most; a refused or closed page ends it, and the same command can be run again.
# _REMOTE_ESCROW_NOT_FOUND tells the caller afterwards whether the key was refused that way.
# This is the only caller of _remote_device_approve_team.
_remote_escrow_install_asking() {
  local team="$1" origin="$2" address="$3" team_id="$4" device_origin="$5" may_ask="$6"
  if _REMOTE_ESCROW_NOT_FOUND_QUIET=1 _remote_escrow_install_bundle "$team" "$origin" "$address" "$team_id"; then
    return 0
  fi
  [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ] && [ "$may_ask" = 1 ] || return 1
  # A team that keeps its own key never takes one from the server: no approval is asked for it.
  [ "$(_remote_team_mode_of "$(_remote_team_config "$team")")" != own ] || return 1
  _remote_key_repair_say asking "$team"
  _remote_device_approve_team "$device_origin" "$team" "$team_id" || return 1
  _remote_escrow_install_bundle "$team" "$origin" "$address" "$team_id" && return 0
  [ "$_REMOTE_ESCROW_NOT_FOUND" -ne 1 ] || _remote_key_repair_say still "$team"
  return 1
}

# _remote_pull_team_cipher <address> <team-id> prints the cipher profile the
# server declares for the team (age-v1, none, or empty when it says nothing or
# cannot be read). A public read, the same one the pull's bootstrap makes.
_remote_pull_team_cipher() {
  local out code cipher doc
  out="$(mktemp "${TMPDIR:-/tmp}/agmsg-team-snapshot.XXXXXX")" || return 0
  code="$(_remote_http_get_json_retrying "${1%/}/v1/teams/$2" "$2" "$out" 2>/dev/null)" || code="000"
  if [ "$code" = "200" ]; then
    doc="$(LC_ALL=C sed "s/'/''/g" "$out")"
    cipher="$(_remote_sql "SELECT CASE WHEN json_valid('$doc') THEN coalesce(json_extract('$doc','\$.cipher_profile'),'') ELSE '' END;" 2>/dev/null)" || cipher=""
    printf '%s' "$cipher"
  fi
  rm -f "$out"
  return 0
}

# _remote_device_machine_label -> prints this machine's label on the server (--machine-name as
# given, else the host name reduced to a safe alphabet); returns 1 with a stated line when the
# given label is not one the server accepts.
_remote_device_machine_label() {
  local machine
  if [ -n "$REMOTE_DEVICE_MACHINE_NAME" ]; then
    machine="$REMOTE_DEVICE_MACHINE_NAME"
    case "$machine" in
      *[[:cntrl:]]*) echo "agmsg: --machine-name must not contain control characters; nothing was changed" >&2; return 1 ;;
    esac
    if [ "${#machine}" -gt 128 ] || [ "$machine" != "${machine#"${machine%%[![:space:]]*}"}" ] \
       || [ "$machine" != "${machine%"${machine##*[![:space:]]}"}" ]; then
      echo "agmsg: --machine-name must be 1 to 128 characters with no space at either end; nothing was changed" >&2
      return 1
    fi
  else
    # The name this install used when it was last approved; a second install on the same host
    # keeps its own name that way instead of colliding with the first one's host name.
    machine=""
    local kept="$CONNECTION_ROOT/run/device-machine-name"
    if [ -e "$kept" ] || [ -L "$kept" ]; then
      # A record that is there but cannot be used is said, not skipped: the host name would be
      # taken instead, and that is the collision the record exists to avoid.
      if [ -f "$kept" ] && [ -r "$kept" ] && IFS= read -r machine < "$kept" 2>/dev/null \
         && [ -n "$machine" ] && [ "${#machine}" -le 128 ]; then
        case "$machine" in
          *[[:cntrl:]]*) machine="" ;;
          *) [ "$machine" = "${machine#"${machine%%[![:space:]]*}"}" ] && [ "$machine" = "${machine%"${machine##*[![:space:]]}"}" ] || machine="" ;;
        esac
      else
        machine=""
      fi
      if [ -z "$machine" ]; then
        echo "agmsg: the saved machine name ($kept) cannot be used; the host name is taken instead. Pass --machine-name <name> to choose, or remove that file." >&2
      fi
    fi
    if [ -z "$machine" ]; then
      machine="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo machine)"
      machine="$(printf '%s' "$machine" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-40)"
      [ -n "$machine" ] || machine="machine"
      # A hosted agent's computer has a generated host name (a container id) that means
      # nothing to its owner: the host it runs on is named, followed by the first characters of
      # that host name, which keep two such computers (or a rebuilt one next to its old row)
      # apart on a server that refuses a second live device under one name.
      local host_rec=""
      { IFS= read -r host_rec < "$CONNECTION_ROOT/run/install-terminal"; } 2>/dev/null || true
      case "$host_rec" in
        dots) machine="Dot cloud computer ${machine:0:6}" ;;
        claude-code-remote) machine="Duet container ${machine:0:6}" ;;
        grokbot) machine="Grok Bot computer ${machine:0:6}" ;;
        muse) machine="Muse VM ${machine:0:6}" ;;
      esac
      # A side install (a non-default install name) is its own device: the install name keeps its
      # label apart from the default install's on the same host.
      local install_name="${SKILL_DIR##*/}"
      if [ -n "$install_name" ] && [ "$install_name" != agmsg ]; then
        install_name="$(printf '%s' "$install_name" | LC_ALL=C tr -cd 'A-Za-z0-9._-' | cut -c1-23)"
        [ -z "$install_name" ] || machine="$machine-$install_name"
      fi
    fi
  fi
  printf '%s' "$machine"
}

# _remote_device_machine_remember <name> -> keeps the name an approval was made under.
# The approval has already succeeded when this runs, so a failure to save is stated and does not
# fail the command: the next approval would take the host name unless --machine-name is passed.
_remote_device_machine_remember() {
  local name="$1" file="$CONNECTION_ROOT/run/device-machine-name"
  if [ -d "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; } \
     || ! { [ -d "$CONNECTION_ROOT/run" ] || mkdir -p "$CONNECTION_ROOT/run" 2>/dev/null; } \
     || ! printf '%s\n' "$name" > "$file.tmp.$$" 2>/dev/null \
     || ! mv -f "$file.tmp.$$" "$file" 2>/dev/null; then
    rm -f "$file.tmp.$$" 2>/dev/null || true
    echo "agmsg: this machine is approved, but its name could not be saved ($file); the next approval will use the host name unless you pass --machine-name '$name'." >&2
  fi
  return 0
}

# _remote_device_approve <origin> <team> <position> [<team-id>] -> sets REMOTE_DEVICE_ADDRESS
# (the server's own address) and REMOTE_DEVICE_POSITION (no subshell: the callers need both)
#
# Makes sure this install holds an approved device at that server. A machine that already holds
# one (an earlier team, or an earlier attempt that failed after the approval) is not asked to
# approve again. Otherwise the approval runs with this install's device keys and the device the
# server answers with is adopted. The start position is saved BEFORE the approval opens, and kept
# until the binding holds it, so a message written during a failed first attempt is still sent by
# the re-run.
# _remote_device_grants_file -> the teams this install asked a grant for, one "origin device-id team-id"
# line each, so a connect that is run again does not ask the owner again for a team already allowed
# to THAT device. The device id is part of the line: a machine approved again is a new device, and
# a grant recorded for the old one says nothing about it.
_remote_device_grants_file() { printf '%s' "$CONNECTION_ROOT/run/device-grants"; }
# Succeeds when the grant is recorded for this device. A record that cannot be read is said, and
# counts as not recorded (the owner may be asked again).
_remote_device_grant_recorded() {   # <origin> <device-id> <team-id>
  local file line; file="$(_remote_device_grants_file)"
  [ -e "$file" ] || [ -L "$file" ] || return 1
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    echo "agmsg: the record of allowed teams ($file) cannot be read; the owner may be asked again. Remove it if it is not a file." >&2
    return 1
  fi
  while IFS= read -r line || [ -n "$line" ]; do [ "$line" = "$1 $2 $3" ] && return 0; done < "$file"
  return 1
}
_remote_device_grant_record() {   # <origin> <device-id> <team-id>
  local file; file="$(_remote_device_grants_file)"
  if [ -d "$file" ] || { [ -e "$file" ] && [ ! -f "$file" ]; } \
     || ! { [ -d "$CONNECTION_ROOT/run" ] || mkdir -p "$CONNECTION_ROOT/run" 2>/dev/null; } \
     || ! printf '%s %s %s\n' "$1" "$2" "$3" >> "$file" 2>/dev/null; then
    echo "agmsg: team $3 is allowed for this machine, but that could not be recorded ($file); connecting it again may ask the owner again. Make the run directory writable, or remove that path if it is not a file." >&2
  fi
  return 0
}

_remote_device_approve() {
  local origin="${1%/}" team="$2" position="${3:-}" team_id_arg="${4:-}" new_team="${5:-}" pending machine body saved_pos="" ignored
  REMOTE_DEVICE_ADDRESS="$origin"
  REMOTE_DEVICE_TEAM_ID=""
  REMOTE_DEVICE_POSITION="$position"
  # The team name becomes part of a file name below.
  agmsg_validate_team_name "$team" || return 1
  pending="$(_remote_device_pending_file "$origin" "$team")"
  if [ -s "$pending" ]; then
    { IFS= read -r ignored; IFS= read -r saved_pos; } < "$pending" || true
    # The first attempt's position wins: a message written after it, even in an earlier failed
    # run, is newer than the command and must be sent.
    [ -z "$saved_pos" ] || [ -z "$position" ] || REMOTE_DEVICE_POSITION="$saved_pos"
  else
    _remote_device_pending_write "$pending" "$origin" "$position" 1 "" || {
      echo "agmsg: could not save the start position; nothing was changed" >&2; return 1; }
  fi
  # Device resume (rc.11: an approved key set never needs a second approval), tried before
  # asking for a new code at all: a restored backup that kept the sign and age keys but lost
  # run/device/device.json (never approved here before, as far as this install's own records
  # show) still holds a key the owner may have already approved. A device id already on file,
  # in ANY state (ok, revoked, expired...), is a reapprove case, not this one, and is left to
  # the branch below.
  if _remote_has_device "$origin"; then
    echo "  this machine is already approved at that server; using that approval for team '$team'" >&2
    # Agmsg cloud's api/sync host split, recorded at the approval that is being reused: data
    # calls move to that origin without a new device/token poll (there is none here).
    [ -z "$REMOTE_DEVICE_DATA_PLANE_NOW" ] || REMOTE_DEVICE_ADDRESS="$REMOTE_DEVICE_DATA_PLANE_NOW"
    # A team this machine is registering for the first time is not in the grants of the approval it
    # already holds: ask for it before the registration (the owner approves, as for any grant).
    if [ -n "$new_team" ] && [ -n "$team_id_arg" ]; then
      # The id was read by the check above. An id that is not known is never used as a record key:
      # the grant is asked for and not recorded, and the line says so.
      local device_now="$REMOTE_DEVICE_ID_NOW"
      if [ -z "$device_now" ] || [ "$device_now" = null ] || ! _remote_device_grant_recorded "$origin" "$device_now" "$team_id_arg"; then
        echo "  asking for team '$team' to be allowed for this machine" >&2
        bash "$SCRIPT_DIR/remote.sh" grant-add --endpoint "$origin" --team-id "$team_id_arg" "$team" >/dev/null || return 1
        if [ -n "$device_now" ] && [ "$device_now" != null ]; then
          _remote_device_grant_record "$origin" "$device_now" "$team_id_arg"
        else
          echo "agmsg: this machine's device could not be identified, so the allowed team was not recorded; connecting it again may ask the owner again." >&2
        fi
      fi
    fi
    return 0
  fi
  machine="$(_remote_device_machine_label)" || return 1
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-body.XXXXXX")"
  _remote_host_line
  _remote_device_new_body "$origin" "$team_id_arg" "$machine" "$body" || {
    [ "$?" -eq 3 ] || echo "agmsg: could not prepare the device keys; nothing was changed" >&2
    rm -f "$body"; return 1; }
  REMOTE_DEVICE_APPROVAL_OPENED_NOW=1
  if ! _remote_device_flow "$origin" "connect team '$team'" "$body" "$team_id_arg" "$machine"; then
    # Nothing was approved: the saved position has nothing to wait for.
    rm -f "$body" "$pending"
    return 1
  fi
  rm -f "$body"
  _remote_device_adopt "$origin" "$team" || return 1
  # Agmsg cloud's api/sync host split: device code/token/approval stay on the
  # endpoint given; data calls move to the origin the poll named, once a token is
  # bought there too (the sync host does not know this device until it is asked).
  if [ -n "$REMOTE_DEVICE_DATA_PLANE_URL" ]; then
    local data_origin
    data_origin="$(_remote_endpoint_origin "$REMOTE_DEVICE_DATA_PLANE_URL")"
    if [ "$data_origin" != "$origin" ]; then
      _remote_device_data_plane_adopt "$origin" "$data_origin" "$team" approved || return 1
      REMOTE_DEVICE_ADDRESS="$data_origin"
    fi
  fi
  _remote_device_machine_remember "$machine"
  if [ -n "$new_team" ] && [ -n "$team_id_arg" ]; then
    if [ -n "${REMOTE_DEVICE_ID:-}" ]; then
      _remote_device_grant_record "$origin" "$REMOTE_DEVICE_ID" "$team_id_arg"
    else
      echo "agmsg: this machine's device could not be identified, so the allowed team was not recorded; connecting it again may ask the owner again." >&2
    fi
  fi
}

# 1 when this run opened a device approval itself (not when it found one already held). A pull by
# name opens its approval before the team's id is known, so that approval names no team.
REMOTE_DEVICE_APPROVAL_OPENED_NOW=0

# _remote_device_approve_team <device-origin> <team> <team-id>
# An approved computer that asks for a team's key and is answered 404 not_found holds an approval
# that did not name that team (agmsg cloud hands a key to a device only for the teams its approval
# named). This asks for an approval that names the team id, the same page and the same machine
# label as reapprove, and stores the device it returns. Nothing local is deleted: the team, its
# messages and the keys stay. Called from one place, the pull that needs the key.
_remote_device_approve_team() {
  local origin="${1%/}" team="$2" team_id="$3" machine body flow_rc=0
  [ -n "$team_id" ] || return 1
  machine="$(_remote_device_machine_label)" || return 1
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-body.XXXXXX")" || return 1
  _remote_host_line
  # The request names what this team's binding says it is (as reapprove does), so the approval does not
  # turn a team that keeps its own key, or one with no recorded kind, into an ordinary one. It is cleared
  # as soon as the approval has run, so nothing after it in the same command is sent with it.
  REMOTE_DEVICE_TEAM_KIND="$(_remote_team_mode_of "$(_remote_team_config "$team")")"
  [ -n "$REMOTE_DEVICE_TEAM_KIND" ] || REMOTE_DEVICE_TEAM_KIND=unrecorded
  _remote_device_new_body "$origin" "$team_id" "$machine" "$body" || {
    [ "$?" -eq 3 ] || echo "agmsg: could not prepare the device keys; nothing was changed" >&2
    REMOTE_DEVICE_TEAM_KIND=""
    rm -f "$body"; return 1; }
  _remote_device_flow "$origin" "approve this machine for team '$team'" "$body" "$team_id" "$machine" || flow_rc=$?
  REMOTE_DEVICE_TEAM_KIND=""
  rm -f "$body"
  [ "$flow_rc" -eq 0 ] || return 1
  _remote_device_adopt "$origin" "$team" || return 1
  _remote_device_machine_remember "$machine"
  if [ -n "$REMOTE_DEVICE_DATA_PLANE_URL" ]; then
    local data_origin
    data_origin="$(_remote_endpoint_origin "$REMOTE_DEVICE_DATA_PLANE_URL")"
    if [ "$data_origin" != "$origin" ]; then
      _remote_device_data_plane_adopt "$origin" "$data_origin" "$team" "approved again" || return 1
    fi
  fi
  return 0
}

# _remote_device_data_plane_adopt <device-origin> <data-origin> <team> <what>
# Agmsg cloud's api/sync host split, after an approval at <device-origin>: records that its data
# lives at <data-origin> FIRST, then buys the first token there. Recording first means a failed
# purchase still leaves the address known, so running the command again (or the next team of a
# reapprove --all) asks the data server with this approval instead of asking the device server for
# data and reading its 404 as "the server does not know this team". A purchase that fails for a
# passing reason (unreachable, an unreadable answer) is tried again within a few seconds; any other
# answer is said at once, with the reason the token module returned. <what> is "approved" or
# "approved again", for the message. 0 when the token was bought.
_remote_device_data_plane_adopt() {
  local origin="$1" data_origin="$2" team="$3" what="$4" state="" delay why
  # No node, nothing below can run: stop with node's own error, as before, rather than report an
  # empty answer as a token that could not be stored.
  agmsg_resolve_node >/dev/null || return 1
  for delay in 0 ${AGMSG_TEST_DP_RETRY_DELAYS:-2 4}; do
    [ "$delay" = 0 ] || sleep "$delay"
    if state="$(_remote_device_module adopt "$data_origin" "$REMOTE_DEVICE_ID" "" --api-origin "$origin" --data-origin "$data_origin" 2>/dev/null)"; then
      _remote_device_module record-data-plane "$origin" "$data_origin" >/dev/null 2>&1 || true
      return 0
    fi
    if _remote_device_unchanged_refusal "$state"; then return 1; fi
    state="${state%%$'\n'*}"; state="${state%$'\r'}"
    case "$state" in unreachable|bad_response|'') ;; *) break ;; esac
  done
  _remote_device_module record-data-plane "$origin" "$data_origin" >/dev/null 2>&1 || true
  local next=" The approval is kept: run the command again and it uses this approval without a new one."
  case "$state" in
    unreachable) why="$data_origin could not be reached." ;;
    bad_response) why="$data_origin gave an answer this machine could not read." ;;
    '') why="the token could not be stored on this machine." ;;
    rate_limited)
      # A wait the server asked for: nothing in this command waits it out, so the rerun line stays.
      why="$data_origin asked this machine to slow down." ;;
    *)
      # A refusal: its own words say what to do, and a plain rerun would only be refused again.
      next=""
      why="$(_remote_credential_say "$state" "$team" "$data_origin")" || why="$data_origin refused it ($state); the approval is kept, and running the command again asks once more." ;;
  esac
  echo "agmsg: the device was $what, but a token for the data server ($data_origin) could not be bought: $why$next" >&2
  return 1
}

# _remote_device_reuse_probe <device-origin> <team-id> [<team-endpoint> [<team-mode>]] -> 0 when this install already holds a
# live device at that origin and the team answers a read with its token (one machine, one
# approval: an approved device reaches every team of its organization, on agmsg cloud and on the
# reference server alike), with _REMOTE_REUSE_DATA_ORIGIN set to the origin that answered. 2 when
# the server does not know the team for this machine's organization. 1 otherwise (no live device, or any
# other answer): the caller asks for an approval as before. One read, once per command.
_REMOTE_REUSE_DATA_ORIGIN=""
_remote_device_reuse_probe() {
  local origin="${1%/}" team_id="$2" team_endpoint="${3:-}" team_mode="${4:-}" data out code
  _REMOTE_REUSE_DATA_ORIGIN=""
  [ -n "$team_id" ] || return 1
  _remote_has_device "$origin" || return 1
  # The data origin recorded for the approval; without one (an approval whose data origin was never
  # written), the address the team itself is bound to, which is where its data lives. Asking the
  # device origin for data is the last resort: on a split server it answers 404 for every team.
  data="$(_remote_endpoint_origin "${REMOTE_DEVICE_DATA_PLANE_NOW:-${team_endpoint:-$origin}}")"
  out="$(mktemp "${TMPDIR:-/tmp}/agmsg-reuse-probe.XXXXXX")" || return 1
  code="$(_remote_http_get_json_retrying "$data/v1/members" "$team_id" "$out" "$team_mode" 2>/dev/null)" || code="000"
  if [ "$code" = "200" ]; then
    rm -f "$out"
    _REMOTE_REUSE_DATA_ORIGIN="$data"
    return 0
  fi
  # agmsg cloud answers 404 for a team of another organization as for one it does not hold (other
  # organizations' team ids are not enumerable); an older answer was 403 other_tenant.
  if { [ "$code" = "404" ] && grep -q 'not_found' "$out" 2>/dev/null; } \
     || { [ "$code" = "403" ] && grep -q 'other_tenant' "$out" 2>/dev/null; }; then
    rm -f "$out"
    return 2
  fi
  rm -f "$out"
  return 1
}

# _remote_device_failure_file -> prints a fresh temp file for the engine to name a
# refusal in, or nothing outside a device pull (the manual path gains no work).
_remote_device_failure_file() {
  [ -n "${REMOTE_DEVICE_DROP_ORIGIN:-}" ] || return 0
  mktemp "${TMPDIR:-/tmp}/agmsg-engine-failure.XXXXXX"
}

# _remote_device_drop_if_refused <failure-file>
# Called after the engine failed a call made with an approved address. The engine
# writes the status code (and only that) to the file when the data side refused
# the address as no longer valid: 401 or 410. Then the saved approval is dropped
# and the next run approves again. Any other failure (a server error, an
# unreachable host) leaves it. The engine's own messages are untouched: they
# stream to the terminal as they always did.
_remote_device_drop_if_refused() {
  local file="${1:-}" code=""
  [ -n "$file" ] && [ -s "$file" ] || return 0
  [ -n "${REMOTE_DEVICE_DROP_ORIGIN:-}" ] || return 0
  IFS= read -r code < "$file" || true
  case "$code" in 401|410) ;; *) return 0 ;; esac
  rm -f "$(_remote_device_pending_file "$REMOTE_DEVICE_DROP_ORIGIN" "$REMOTE_DEVICE_DROP_TEAM")"
  _remote_device_module forget "$REMOTE_DEVICE_DROP_ORIGIN" >/dev/null 2>&1 || true
  # Agmsg cloud's device/sync host split: the refusal may have come from the data
  # origin, not the one the owner approved at. Forgetting both is harmless when
  # they are the same (OSS) or when the data origin never held a device.
  if [ -n "${REMOTE_DEVICE_DROP_DATA_ORIGIN:-}" ] && [ "$REMOTE_DEVICE_DROP_DATA_ORIGIN" != "$REMOTE_DEVICE_DROP_ORIGIN" ]; then
    _remote_device_module forget "$REMOTE_DEVICE_DROP_DATA_ORIGIN" >/dev/null 2>&1 || true
  fi
  echo "agmsg: the server refused this machine's credential; the saved approval was dropped. Run the command again to approve again." >&2
}

# --- start from now -----------------------------------------------------------
#
# Whether connecting a team sends the messages it already holds. The manual
# connect has always sent them; the device-approval connect does not unless the
# caller passes --with-history. The default for each path is one value here, so
# changing a path's default is this line and nothing else.
_REMOTE_HISTORY_DEFAULT_MANUAL=1
_REMOTE_HISTORY_DEFAULT_DEVICE=0

# The one place that says what happens when the storage driver cannot start a
# connection from now. Nothing has been sent when this runs.
_remote_history_cannot_start_from_now() {
  echo "agmsg: this storage driver cannot start from now, so this connect would upload the team's existing messages." >&2
  echo "agmsg: nothing was sent and nothing was changed. Pass --with-history to upload them, or use the manual connect." >&2
}

# _remote_history_mark <team> -> prints the position, or fails when the driver cannot
_remote_history_mark() {
  bash "$SCRIPT_DIR/internal/storage-sync-driver.sh" history-position "$1" 2>/dev/null
}

# _remote_history_count <team> -> prints how many messages the team holds here; fails when the driver cannot say
_remote_history_count() {
  bash "$SCRIPT_DIR/internal/storage-sync-driver.sh" history-count "$1" 2>/dev/null
}

# _remote_history_start_after <team> <cfg> <position>
# Reads the binding just written and starts its push after <position>.
_remote_history_start_after() {
  local team="$1" cfg="$2" position="$3" server remote protocol
  server="$(_remote_read_config_field "$cfg" '$.remote_binding.server_instance_id')"
  remote="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  protocol="$(_remote_read_config_field "$cfg" '$.remote_binding.protocol_version')"
  bash "$SCRIPT_DIR/internal/storage-sync-driver.sh" start-after \
    "$team" "$server" "$remote" "$protocol" "$position"
}

# _remote_archive_replaced_binding <cfg_escaped> <new_server_instance_id> \
#   <new_remote_team_id> <new_protocol_version> <stamp>
#
# Echoes the config document with the current $.remote_binding moved into
# $.previous_bindings, when — and only when — the binding being written names
# a DIFFERENT identity (#849). The caller passes the SQL-escaped document and
# re-escapes what comes back before splicing it into its own write.
#
# EVERY site that replaces $.remote_binding wholesale must run its document
# through this first. There are two such writers — _remote_write_binding
# below, and cmd_pull's bind-after-bootstrap write — and the non-destruction
# invariant of #849 holds at the writer boundary only if both archive. (The
# binding_revision-only touch-ups elsewhere replace nothing and are not
# writers in this sense.)
#
# One entry per (server_instance_id, remote_team_id, protocol_version): an
# entry for the identity being archived is replaced by the newer copy, and an
# entry matching the identity being written becomes the live binding again
# and leaves the archive. The array is therefore bounded by the number of
# distinct such identity tuples this team has ever been bound to -- one per
# server in the common case, more if the same server re-registers the team
# or the protocol version moves -- never by how often the team moved
# between them.
#
# `capabilities` is dropped from the archived copy: it is refetched on every
# connect, and an archived copy would be the one stale snapshot nobody
# re-reads. Restoring a previous binding is a reconnect to its endpoint --
# which refetches -- never a copy of the archived object back into
# $.remote_binding.
#
# A current binding with no server_instance_id never completed a
# registration; there is no partition behind it to point back to, so it is
# replaced without being archived, same as before.
_remote_archive_replaced_binding() {
  local cfg_escaped="$1" new_instance_sql new_team_sql pv="$4" stamp="$5"
  new_instance_sql="$(_agmsg_sqlesc "$2")"
  new_team_sql="$(_agmsg_sqlesc "$3")"
  _remote_sql \
    "WITH cfg(doc) AS (SELECT '$cfg_escaped'),
     cur(b) AS (SELECT json_extract(doc, '\$.remote_binding') FROM cfg),
     kept(arr) AS (SELECT coalesce((
       SELECT json_group_array(json(value))
         FROM cfg, json_each(coalesce(json_extract(cfg.doc, '\$.previous_bindings'), '[]'))
        WHERE NOT (json_extract(value, '\$.server_instance_id') IS json_extract((SELECT b FROM cur), '\$.server_instance_id')
               AND json_extract(value, '\$.remote_team_id')     IS json_extract((SELECT b FROM cur), '\$.remote_team_id')
               AND json_extract(value, '\$.protocol_version')   IS json_extract((SELECT b FROM cur), '\$.protocol_version'))
          AND NOT (json_extract(value, '\$.server_instance_id') IS '$new_instance_sql'
               AND json_extract(value, '\$.remote_team_id')     IS '$new_team_sql'
               AND json_extract(value, '\$.protocol_version')   IS $pv)), '[]'))
     SELECT CASE
       WHEN (SELECT b FROM cur) IS NOT NULL
        AND json_extract((SELECT b FROM cur), '\$.server_instance_id') IS NOT NULL
        AND NOT (json_extract((SELECT b FROM cur), '\$.server_instance_id') IS '$new_instance_sql'
             AND json_extract((SELECT b FROM cur), '\$.remote_team_id')     IS '$new_team_sql'
             AND json_extract((SELECT b FROM cur), '\$.protocol_version')   IS $pv)
       THEN json_set(doc, '\$.previous_bindings',
              json_insert((SELECT arr FROM kept), '\$[#]',
                json(json_set(json_remove((SELECT b FROM cur), '\$.capabilities'),
                              '\$.replaced_at', '$(_agmsg_sqlesc "$stamp")'))))
       ELSE doc
     END FROM cfg;"
}

# _remote_device_endpoint_json <endpoint> <device_endpoint> -> a SQL-embeddable JSON
# value: null when <device_endpoint> is empty or the same as <endpoint> (the OSS,
# single-origin case), else that value quoted. Agmsg cloud's api/sync host split
# records the two separately: <endpoint> is where data calls go (and stays the
# source for status/fetch/escrow, unchanged), <device_endpoint> is where device
# code/token/approval must be repeated (reapprove), kept only when it differs.
_remote_device_endpoint_json() {
  local endpoint="$1" device_endpoint="$2"
  if [ -n "$device_endpoint" ] && [ "$device_endpoint" != "$endpoint" ]; then
    printf "'%s'" "$(_agmsg_sqlesc "$device_endpoint")"
  else
    printf 'null'
  fi
}

# _remote_write_binding <cfg> <endpoint> <binding_cipher> <resp_file> [expected_binding_revision] [device_endpoint] [team_mode]
# Records the binding on the team config from a capability snapshot. No
# credential is stored: the snapshot holds nothing that cannot be fetched
# again, and the team_id is a value we minted ourselves.
#
# ONE writer for both the first connect and the adopt path below — but NOT
# for every path: cmd_pull binds after its bootstrap with a write of its own,
# which is why the archive step above is a shared primitive rather than a
# private step of this function.
#
# <team_mode> is one of "own", "default", or "none" -- the exact value the
# caller already decided, straight from _REMOTE_CONNECT_TEAM_MODE (own/default)
# or its own absence (none, the server does not list team-mode-header). This
# is NOT re-derived from <resp_file>'s own features list: that list is the
# team-scoped capability snapshot, which on at least one real deployment shape
# answers a DIFFERENT features list than the origin-level health check
# _REMOTE_CONNECT_TEAM_MODE was decided from, so re-deriving here could
# disagree with the value already sent on this same connect's own requests.
# Only the first-ever connect has the authority to decide this at all. Left
# empty (the adopt path's case: it is joining a registration this device did
# not decide), the existing team_mode already on the config being replaced
# carries forward unchanged, so adopting what somebody else set up neither
# invents a team_mode nor loses the one already recorded.
_remote_write_binding() {
  local cfg="$1" endpoint="$2" binding_cipher="$3" resp_file="$4" \
    expected_binding_revision="${5:-}" device_endpoint="${6:-}" team_mode="${7:-}"
  local resp_escaped cfg_escaped connected_at updated \
    server_instance_id remote_team_id remote_team_name protocol_version \
    current_binding_revision existing_team_mode team_mode_sql
  resp_escaped="$(LC_ALL=C sed "s/'/''/g" "$resp_file")"
  {
    IFS= read -r server_instance_id
    IFS= read -r remote_team_id
    IFS= read -r remote_team_name
    IFS= read -r protocol_version
  } < <(_remote_sql \
      "SELECT json_extract('$resp_escaped', '\$.server_instance_id');
       SELECT json_extract('$resp_escaped', '\$.team_id');
       SELECT json_extract('$resp_escaped', '\$.team_name');
       SELECT json_extract('$resp_escaped', '\$.protocol_version');")
  connected_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  agmsg_lock_acquire "$(dirname "$cfg")" || return 1
  # Optional compare-and-swap, same contract as _remote_local_disconnect: the
  # caller snapshotted the binding at revision N, verified against that
  # snapshot, and must not have its write land on a binding someone else moved
  # in between -- a concurrent disconnect would otherwise be silently undone
  # by this write's disconnected_at:null. Checked INSIDE the lock, against the
  # file as it is now, not as it was read.
  if [ -n "$expected_binding_revision" ] && [ "$expected_binding_revision" != "null" ]; then
    current_binding_revision="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
    if [ "$current_binding_revision" != "$expected_binding_revision" ]; then
      agmsg_lock_release
      echo "agmsg: the team's binding changed while this command was running (revision is now $current_binding_revision, this command verified revision $expected_binding_revision); nothing was written. Check 'remote status' and re-run." >&2
      return 2
    fi
  fi
  cfg_escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  case "$team_mode" in
    own|default) team_mode_sql="'$team_mode'" ;;
    none) team_mode_sql="null" ;;
    *)
      existing_team_mode="$(_remote_read_config_field "$cfg" '$.remote_binding.team_mode')"
      if [ -n "$existing_team_mode" ] && [ "$existing_team_mode" != "null" ]; then
        team_mode_sql="'$(_agmsg_sqlesc "$existing_team_mode")'"
      else
        team_mode_sql="null"
      fi
      ;;
  esac
  # A write that points the team at a DIFFERENT server must not orphan the
  # binding it replaces (#849). The local sync rows and keys for the old server
  # survive this write untouched -- they are keyed on (server_instance_id,
  # remote_team_id, protocol_version) -- but the endpoint string in the binding
  # is the only pointer back to them, so overwriting it strands data that is
  # still on disk. The shared archive primitive above moves the current
  # binding into $.previous_bindings, a sibling key the wholesale json_set on
  # $.remote_binding never touches.
  local archived_doc
  archived_doc="$(_remote_archive_replaced_binding "$cfg_escaped" \
    "$server_instance_id" "$remote_team_id" "$protocol_version" "$connected_at")"
  cfg_escaped="$(printf '%s' "$archived_doc" | LC_ALL=C sed "s/'/''/g")"
  updated=$(_remote_sql \
    "SELECT json_set('$cfg_escaped', '\$.remote_binding', json_object(
       'endpoint', '$(_agmsg_sqlesc "$endpoint")',
       'server_instance_id', '$(_agmsg_sqlesc "$server_instance_id")',
       'remote_team_id', '$(_agmsg_sqlesc "$remote_team_id")',
       'remote_team_name', '$(_agmsg_sqlesc "$remote_team_name")',
       'protocol_version', $protocol_version,
       'cipher_profile', '$binding_cipher',
       'capabilities', json('$resp_escaped'),
       'connected_at', '$(_agmsg_sqlesc "$connected_at")',
       'disconnected_at', null,
       'device_endpoint', $(_remote_device_endpoint_json "$endpoint" "$device_endpoint"),
       'team_mode', $team_mode_sql,
       'binding_revision',
         coalesce(json_extract('$cfg_escaped', '\$.remote_binding.binding_revision'), 0) + 1
     ));")
  agmsg_write_atomic "$cfg" "$updated"
  agmsg_lock_release
}

# _remote_adopt_registration <team> <cfg> <endpoint> <team_id> <binding_cipher>
#
# Takes over a registration this server already holds for <team_id> and writes
# the binding for it, so connect continues from the step that still has work
# instead of stopping. Two callers, one situation: a retry that already holds a
# binding, and a first attempt whose POST committed but whose response never
# arrived. In both, the REMOTE side is complete — /v1/connect commits the team,
# its opening policy and the whole roster in one transaction — and only local,
# derived state is missing. There is nothing to roll back on either side.
#
# Deliberately absent, and not an oversight: a route that REMOVES a
# registration. This protocol carries no credential — reaching the server is
# the permission, and the trust boundary is the network it sits on. A delete
# route would let anyone who can reach the server destroy a team's registration
# with nothing but a team_id, which is strictly worse than the dead end it
# would be removing. The reason /v1/connect refuses to WRITE to a team that
# already exists is the same reason it must not offer to delete one.
#
# Returns 0 when the binding was written; 1 when the server could not be read,
# its cipher profile is not the one asked for, or (with <on_instance_change>
# "refuse", the default) it answers as a different server instance. With
# "report" a different instance is said and the binding moves to it. A
# different team name or member list is reported and never refuses (#2035).
# <expected_server_instance> is the server_instance_id the caller already has
# recorded, or empty when it has none. When given it must match EXACTLY: the
# endpoint is an address, not an identity, and the same address can come back
# as a different server. Without the comparison a rebuilt (or substituted)
# server holding a team with the same id, name and roster would have its own
# instance id written over ours, silently re-anchoring the binding. Empty is
# for the path that has nothing to compare -- a POST whose response was lost
# leaves no recorded id, and there the first fetch IS the anchor.
# True when this team's roster journal shows the registration at
# <server_instance>/<team_id> is this team's own: at least one roster sync
# recorded against exactly that pair, and every member_id in <members_file>
# (the server's /v1/members answer) joined this team at some point. A missing,
# unreadable or empty journal is false.
_remote_registration_in_journal() {
  local team_dir="$1" server_instance="$2" team_id="$3" members_file="$4" \
    journal journal_sql members_sql verdict
  journal="$team_dir/roster.jsonl"
  [ -s "$journal" ] && [ -n "$server_instance" ] || return 1
  journal_sql="$(agmsg_sql_readfile_path "$journal")"
  members_sql="$(agmsg_sql_readfile_path "$members_file")"
  verdict="$(_remote_sql "
    WITH j(doc) AS (
      SELECT '[' || replace(rtrim(CAST(readfile('$journal_sql') AS TEXT), char(10)), char(10), ',') || ']'
    ), events AS (
      SELECT value AS e FROM j, json_each(j.doc)
    ), remote AS (
      SELECT json_extract(value, '\$.member_id') AS mid
        FROM json_each(json_extract(CAST(readfile('$members_sql') AS TEXT), '\$.members'))
    )
    SELECT
      (SELECT count(*) FROM events
        WHERE json_extract(e, '\$.type') = 'roster_synced'
          AND json_extract(e, '\$.server_instance_id') = '$(_agmsg_sqlesc "$server_instance")'
          AND json_extract(e, '\$.remote_team_id') = '$(_agmsg_sqlesc "$team_id")') > 0
      AND (SELECT count(*) FROM remote) > 0
      AND NOT EXISTS (
        SELECT 1 FROM remote r
         WHERE r.mid IS NULL OR NOT EXISTS (
           SELECT 1 FROM events
            WHERE json_extract(e, '\$.type') = 'member_joined'
              AND json_extract(e, '\$.member_id') = r.mid));" 2>/dev/null)" || return 1
  [ "${verdict%$'\r'}" = 1 ]
}

# _remote_roster_drift_report <team> <team_dir> <cfg> <members_file> <cipher>
# Prints how this team's members differ from the server's member list, by
# member id: members here that the server does not list (joined after the
# registration), server members this team's roster journal records as having
# left, and server members with no record here at all. Names are not compared:
# a rename keeps the id. An unreadable journal is named and the comparison is
# still printed; if even that cannot be made, one line says so. Never fails.
_remote_roster_drift_report() {
  local team="$1" team_dir="$2" cfg="$3" members_file="$4" cipher="$5" \
    journal journal_doc="'[]'" journal_ok=1 cfg_sql members_sql counts \
    local_only left unknown shared
  journal="$team_dir/roster.jsonl"
  cfg_sql="$(agmsg_sql_readfile_path "$cfg")"
  members_sql="$(agmsg_sql_readfile_path "$members_file")"
  # The journal only sorts server-only members into "left" and "no record";
  # the comparison itself stands on the config and the server's list. An
  # unreadable journal is said, and the comparison is still printed.
  if [ -e "$journal" ]; then
    journal_doc="(SELECT '[' || replace(rtrim(CAST(readfile('$(agmsg_sql_readfile_path "$journal")') AS TEXT), char(10)), char(10), ',') || ']')"
    [ -r "$journal" ] && [ "$(_remote_sql "SELECT json_valid($journal_doc);" 2>/dev/null)" = 1 ] || {
      journal_ok=0
      journal_doc="'[]'"
    }
  fi
  counts="$(_remote_sql "
    WITH events AS (
      SELECT value AS e FROM json_each($journal_doc)
    ), here AS (
      SELECT json_extract(value, '\$.member_id') AS mid
        FROM json_each(json_extract(CAST(readfile('$cfg_sql') AS TEXT), '\$.agents'))
    ), there AS (
      SELECT json_extract(value, '\$.member_id') AS mid
        FROM json_each(json_extract(CAST(readfile('$members_sql') AS TEXT), '\$.members'))
    ), left_ids AS (
      SELECT DISTINCT json_extract(e, '\$.member_id') AS mid FROM events
       WHERE json_extract(e, '\$.type') = 'member_left'
    )
    SELECT
      (SELECT count(*) FROM here h WHERE NOT EXISTS (SELECT 1 FROM there t WHERE t.mid IS h.mid)),
      (SELECT count(*) FROM there t WHERE NOT EXISTS (SELECT 1 FROM here h WHERE h.mid IS t.mid)
         AND EXISTS (SELECT 1 FROM left_ids l WHERE l.mid IS t.mid)),
      (SELECT count(*) FROM there t WHERE NOT EXISTS (SELECT 1 FROM here h WHERE h.mid IS t.mid)
         AND NOT EXISTS (SELECT 1 FROM left_ids l WHERE l.mid IS t.mid)),
      (SELECT count(*) FROM there t WHERE EXISTS (SELECT 1 FROM here h WHERE h.mid IS t.mid));" 2>/dev/null)" || counts=""
  IFS='|' read -r local_only left unknown shared <<<"${counts%$'\r'}"
  case "$local_only$left$unknown$shared" in
    ''|*[!0-9]*)
      echo "agmsg: team '$team': the server's member list differs from this team's roster, and the two could not be compared in detail. Connecting anyway: the sync engine pushes this team's roster changes and pulls the server's."
      return 0 ;;
  esac
  if [ "$journal_ok" -eq 1 ]; then
    echo "agmsg: team '$team': the server's member list differs from this team's roster ($shared in both; $local_only only here, joined after the registration; $left on the server that left this team; $unknown on the server with no record here). Connecting anyway: the sync engine pushes this team's roster changes and pulls the server's. The member ids decide who is who; a rename keeps its id."
  else
    echo "agmsg: team '$team': the server's member list differs from this team's roster ($shared in both; $local_only only here, joined after the registration; $unknown on the server and not here). This team's roster journal ($journal) could not be read, so members that left cannot be told apart from ones with no record. Connecting anyway: the sync engine pushes this team's roster changes and pulls the server's. The member ids decide who is who; a rename keeps its id."
  fi
  if [ "$shared" -eq 0 ] && [ "$cipher" = none ]; then
    echo "agmsg: no member of team '$team' is on the server's list for this team id. If this is a different team that happens to have the same id, stop syncing with: remote.sh disconnect $(agmsg_shq "$team")"
  fi
}

_remote_adopt_registration() {
  local team="$1" cfg="$2" endpoint="$3" team_id="$4" binding_cipher="$5" \
    expected_server_instance="${6:-}" expected_binding_revision="${7:-}" \
    on_instance_change="${8:-refuse}" device_endpoint="${9:-}"
  local caps_file members_file http_code remote_team_name local_team_name \
    local_ids remote_ids cfg_escaped members_escaped \
    fetched_server_instance declared_cipher team_mode
  caps_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-caps.XXXXXX")"
  members_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-members.XXXXXX")"
  trap 'rm -f "$caps_file" "$members_file"' EXIT INT TERM
  # Read from the cfg being adopted into, not derived here: when this is cmd_connect's own
  # first-ever adopt, that cfg has no team_mode yet and this is empty, so the request falls
  # back to _REMOTE_CONNECT_TEAM_MODE the same as every other request this connect sends (see
  # _remote_team_header_lines). When this runs outside a connect (set-endpoint, on an already
  # bound team), _REMOTE_CONNECT_TEAM_MODE is empty and this is the only source of the value.
  team_mode="$(_remote_team_mode_of "$cfg")"

  http_code="$(_remote_http_get_json_retrying "$endpoint/v1/capabilities" "$team_id" "$caps_file" "$team_mode")"
  if [ "$http_code" != "200" ]; then
    echo "agmsg: '$(_remote_endpoint_display "$endpoint")' holds a registration for team '$team' but its capabilities could not be read (HTTP $http_code); cannot confirm the registration is this team's." >&2
    rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
    return 1
  fi

  # Same server, not just the same address. Checked FIRST: if this is not the
  # server the binding was made against, nothing else it says about the team
  # means anything.
  fetched_server_instance="$(_remote_read_config_field "$caps_file" '$.server_instance_id')"
  if [ -n "$expected_server_instance" ] \
    && [ "$expected_server_instance" != "$fetched_server_instance" ]; then
    # The instance id is whatever the server says it is, so it cannot tell a
    # hostile server from ours; the address and its credential do that. What
    # it does catch is a server that was rebuilt behind the same address, and
    # re-attaching to one loses nothing: roster cursors and reservations are
    # kept per (server instance, team id), so the new instance starts from
    # zero, and the engine uploads this team's roster changes and messages to
    # it. connect says so and continues (#2035). set-endpoint keeps the
    # refusal: it moves a live binding's address and promises the identity
    # stays the same.
    #
    # An encrypted team is not re-attached: its age-v1 key history is
    # anchored to the instance it was set up against, and the setup on the
    # new instance fails ("age epoch snapshot is invalid") after the binding
    # would already have moved, leaving no engine. Measured the same through
    # disconnect + connect (#2037). Refused before anything is written.
    if [ "$on_instance_change" = report ] && [ "$binding_cipher" = age-v1 ]; then
      echo "agmsg: '$(_remote_endpoint_display "$endpoint")' now answers as server instance $fetched_server_instance, but team '$team' was bound to $expected_server_instance. The server was probably rebuilt. This encrypted team cannot be re-attached to a new server instance yet: its key history is tied to the old one, and setting it up again there fails. Nothing was changed; the binding still names $expected_server_instance. There is no command for this yet (https://github.com/fujibee/agmsg/issues/2037). Check the address points at the server this team was set up on; if it does, run remote.sh connect --endpoint <the same endpoint> --e2ee $(agmsg_shq "$team") again once it answers as $expected_server_instance." >&2
      rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
      return 1
    elif [ "$on_instance_change" = report ]; then
      echo "agmsg: '$(_remote_endpoint_display "$endpoint")' now answers as server instance $fetched_server_instance, but team '$team' was bound to $expected_server_instance. The server was probably rebuilt. Re-attaching to it; this team's roster and message history will be uploaded to it again." >&2
    else
      echo "agmsg: '$(_remote_endpoint_display "$endpoint")' is now server instance $fetched_server_instance, but team '$team' is bound to $expected_server_instance. Refusing to re-anchor the binding to a different server. If the server really was replaced, re-attach to it with: remote.sh disconnect $(agmsg_shq "$team"), then remote.sh connect --endpoint <the new endpoint> $(agmsg_shq "$team")" >&2
      rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
      return 1
    fi
  fi

  # Confirm the registration is OURS before adopting it. team_id is minted
  # locally, so a server holding it is almost certainly holding our own earlier
  # attempt -- but "almost certainly" is not something to write a binding on.
  # The name is the cheap check; the roster is the one that means it, because
  # every member_id was minted on this machine too.
  remote_team_name="$(_remote_read_config_field "$caps_file" '$.team_name')"
  local_team_name="$(_remote_read_config_field "$cfg" '$.name')"
  # The team id decides whose registration this is; it was minted on the
  # machine that created the team. A different name is reported, not refused
  # (#2035).
  if [ "$remote_team_name" != "$local_team_name" ]; then
    echo "agmsg: '$(_remote_endpoint_display "$endpoint")' registered team_id $team_id under the name '$remote_team_name'; this team is '$local_team_name'. The team id matches, so continuing." >&2
  fi

  http_code="$(_remote_http_get_json_retrying "$endpoint/v1/members" "$team_id" "$members_file" "$team_mode")"
  if [ "$http_code" != "200" ]; then
    echo "agmsg: '$(_remote_endpoint_display "$endpoint")' holds a registration for team '$team' but its roster could not be read (HTTP $http_code); cannot confirm the registration is this team's." >&2
    rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
    return 1
  fi
  cfg_escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  members_escaped="$(LC_ALL=C sed "s/'/''/g" "$members_file")"
  local_ids="$(_remote_sql \
    "SELECT coalesce(group_concat(mid, ','), '') FROM
       (SELECT json_extract(value, '\$.member_id') AS mid
          FROM json_each(json_extract('$cfg_escaped', '\$.agents')) ORDER BY mid);")"
  remote_ids="$(_remote_sql \
    "SELECT coalesce(group_concat(mid, ','), '') FROM
       (SELECT json_extract(value, '\$.member_id') AS mid
          FROM json_each(json_extract('$members_escaped', '\$.members')) ORDER BY mid);")"
  # The server's member list is the roster the team was REGISTERED with (plus
  # members registered later through the server); joins and leaves after that
  # travel in the encrypted roster journal and never reach this list. So once a
  # team's roster has changed, the two lists differ for the team's own
  # registration too, and an exact match alone would refuse it forever.
  # When they differ, the local journal decides: the registration is this
  # team's when the journal records roster syncs against this very server
  # instance and team id, and every member the server lists joined this team
  # at some point. A registration made by someone else has neither (#2030).
  if [ "$local_ids" != "$remote_ids" ] \
    && _remote_registration_in_journal "$(dirname "$cfg")" "$fetched_server_instance" "$team_id" "$members_file"; then
    echo "agmsg: the server's member list for team '$team' is an earlier state of this team's roster (this team's roster journal records syncs to this registration and every listed member); adopting it." >&2
    local_ids="$remote_ids"
  fi
  # Without that evidence the lists are still only lists: a machine that was
  # disconnected while seats joined or left, or a team restored from a backup,
  # differs from the registration for ordinary reasons. Say how they differ
  # and continue; the engine pushes this team's roster changes and pulls the
  # server's (#2035).
  if [ "$local_ids" != "$remote_ids" ]; then
    _remote_roster_drift_report "$team" "$(dirname "$cfg")" "$cfg" "$members_file" "$binding_cipher" >&2
  fi

  # The cipher profile of an existing registration is the DECLARATION already
  # on the server, and this invocation's --e2ee (or its absence) does not get
  # to restate it. Writing the requested mode here would let a plain re-run of
  # `connect` record 'none' locally for a team registered as age-v1 -- a
  # downgrade written by a retry, in the direction that matters.
  #
  # `null` is a real answer, distinct from 'none': nobody has declared yet.
  # Only then does this machine's request stand.
  declared_cipher="$(_remote_read_config_field "$caps_file" '$.cipher_profile')"
  case "$declared_cipher" in
    ''|null) ;;
    "$binding_cipher") ;;
    *)
      # Name the change to make, not the profile: connect takes no profile
      # argument -- age-v1 is --e2ee and none is its absence -- so "re-run for
      # age-v1" would be an instruction with no command behind it.
      #
      # The endpoint is deliberately NOT reproduced here: this line exists to be
      # read off a terminal and acted on, and the address stays in the team config.
      # So the instruction names the flag and the team, and refers to the
      # endpoint the caller already has rather than echoing it back.
      #
      # The team IS spliced in, so it goes through agmsg_shq: a team name may
      # legally contain a single quote (lib/validate.sh rejects only empty /
      # . / .. / slashes / a leading dash / control characters), and a bare
      # '...' would close early and leave the rest as syntax for whatever
      # shell this gets pasted into.
      local recovery
      case "$declared_cipher" in
        age-v1) recovery="re-run the same connect for $(agmsg_shq "$team") with --e2ee added" ;;
        none)   recovery="re-run the same connect for $(agmsg_shq "$team") without --e2ee" ;;
        *)      recovery="" ;;
      esac
      if [ -n "$recovery" ]; then
        echo "agmsg: team '$team' is registered on $(_remote_endpoint_display "$endpoint") as '$declared_cipher', but this connect asked for '$binding_cipher'. Refusing to record a profile the registration does not have: the other machines would get messages they cannot read, or plaintext would go to a team that encrypts. To connect it the way it is registered, $recovery." >&2
      else
        echo "agmsg: team '$team' is registered on $(_remote_endpoint_display "$endpoint") as '$declared_cipher', which this version does not know how to connect as (it understands 'none' and 'age-v1'). Refusing to record a profile the registration does not have. Update agmsg ($(bash "$SCRIPT_DIR/update-command.sh" --newest 2>/dev/null || echo 'see the update command in the agmsg skill')), then re-run the same connect." >&2
      fi
      rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
      return 1
      ;;
  esac

  echo "Team '$team' is already registered on $(_remote_endpoint_display "$endpoint"); adopting that registration and continuing." >&2
  _remote_write_binding "$cfg" "$endpoint" "$binding_cipher" "$caps_file" \
    "$expected_binding_revision" "$device_endpoint" || {
    rm -f "$caps_file" "$members_file"; trap - EXIT INT TERM
    return 1
  }
  rm -f "$caps_file" "$members_file"
  trap - EXIT INT TERM
  return 0
}

# _remote_local_disconnect <team> <cfg> [expected_binding_revision]
# Marks the binding disconnected. That is now the whole of it: there is no
# credential to delete and nothing to revoke, so this writes disconnected_at
# and bumps the revision, under the team lock.
#
# When <expected_binding_revision> is given, the comparison and the write happen
# under ONE lock acquisition, and the write only lands if the binding is still
# the generation the caller decided to disconnect. Without that, a concurrent
# reconnect between the caller's read and this lock would have its own, newer
# binding marked disconnected by a call that never touched it.
#
# The guard used to compare credential_id. That stopped meaning anything when
# connect stopped issuing credentials -- the expected value was always empty, so
# the comparison never ran -- while still reading like a live check.
# binding_revision is what every binding has and every write bumps.
#
# Returns 0 on success, 1 on lock failure, 2 if the revision no longer matches
# (the caller must treat that as "someone else changed this team's binding —
# abort, don't proceed").
_remote_local_disconnect() {
  local team="$1" cfg="$2" expected_binding_revision="${3:-}" \
    escaped updated disconnected_at current_binding_revision
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  if [ -n "$expected_binding_revision" ] && [ "$expected_binding_revision" != "null" ]; then
    current_binding_revision="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
    if [ "$current_binding_revision" != "$expected_binding_revision" ]; then
      agmsg_lock_release
      return 2
    fi
  fi
  disconnected_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  escaped=$(LC_ALL=C sed "s/'/''/g" "$cfg")
  # <escaped> is spliced as a genuine SQL string literal, NOT bound via
  # `.param set` (same tokenizer caveat as `_remote_read_config_field` above).
  updated=$(_remote_sql \
    "SELECT json_set('$escaped',
       '\$.remote_binding.disconnected_at', '$(_agmsg_sqlesc "$disconnected_at")',
       '\$.remote_binding.binding_revision',
         coalesce(json_extract('$escaped', '\$.remote_binding.binding_revision'), 0) + 1);")
  agmsg_write_atomic "$cfg" "$updated"
  agmsg_lock_release
}

# --- connect -------------------------------------------------------------















# Extract one field from a JSON document held in a variable. The file-based
# reader above cannot be used: this document is the engine's stdout, and
# writing it out just to read it back would put a team snapshot on disk for no
# reason.
# _remote_json_field <doc> <path> / _remote_json_array_length <doc> <path>
# The document can carry a secret (a data address, a device code), and an
# argument is readable by every process on the machine, so it never goes in one:
# it is written to a private (0600) temporary file that sqlite reads, and only
# the file's name and the (public) path are in the statement.
_remote_json_query() {
  local doc="$1" before="$2" after="$3" path="$4" file rc
  file="$(mktemp "${TMPDIR:-/tmp}/agmsg-json.XXXXXX")" || return 1
  chmod 600 "$file" 2>/dev/null || true
  printf '%s' "$doc" > "$file"
  _remote_sql "SELECT ${before}json_extract(CAST(readfile('$(agmsg_sql_readfile_path "$file")') AS TEXT), '$path')${after};"
  rc=$?
  rm -f "$file"
  return "$rc"
}

_remote_json_field() { _remote_json_query "$1" "COALESCE(" ", '')" "$2"; }

_remote_json_array_length() { _remote_json_query "$1" "COALESCE(json_array_length(" "), 0)" "$2"; }

# Writes the local team for a pull. Unlike _remote_ensure_team this does NOT
# mint a team_id: the id came from the server and is recorded as it arrived.
# Minting here would give one team two identities, which is the whole reason
# ids exist.
#
# The roster is deliberately left empty. The server does not hold one -- team
# membership travels inside the envelope, so under e2ee it cannot -- and a
# roster taken from anywhere else at this moment would be a guess presented as
# fact. It is derived by replaying the team journal.
_remote_write_pulled_team() {
  local team="$1" team_id="$2" endpoint="${3:-<url>}" cfg initial existing_id local_connected local_disconnected
  cfg="$(_remote_team_config "$team")"
  mkdir -p "$TEAMS_DIR/$team"
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  if [ -f "$cfg" ]; then
    existing_id="$(_remote_read_config_field "$cfg" '$.team_id')"
    if [ "$existing_id" != "$team_id" ]; then
      # The refusal is right and stays. What was missing is what to do next
      # (#680): the operator learned that two things disagreed and nothing
      # else -- not which ids, not that their own team was untouched, not that
      # there are two ways out and which is safe when.
      #
      # `_remote_resolve_team_id` a few lines down already answers the same
      # class of question this way -- print what tells the candidates apart,
      # then name the flag that settles it -- so this is that treatment, not a
      # new convention.
      {
        echo "agmsg: local team '$team' is a different team from the one on the server."
        echo "  local id:  $existing_id"
        echo "  server id: $team_id"
        # A fact, so it is said either way: the worst reading of a bare refusal
        # is that something was half-done.
        echo "Nothing local was changed."
        # The routes are the plain install's, so they are held back when a
        # caller owns the next step -- same split as everywhere else here.
        if agmsg_operator_guidance_is_ours; then
          # The first route must land somewhere the collision is not.
          # Re-running with --team-id and the SAME local name reproduces the
          # command that just failed: that flag picks between same-named teams
          # on the SERVER, and the local name is still taken either way. With a
          # free local name it is a route that completes -- and it is the one
          # that works even when the local team is connected and must not move.
          echo "Two ways forward:"
          echo "  keep your local '$team' and take the server's team under a free name:"
          # ${e2ee}: cmd_pull's own flag (this runs inside it), carried so the
          # suggested pull passes the same address rule this one did.
          echo "    bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") pull --endpoint $(agmsg_shq "$endpoint")$(_remote_pull_device_flag "$endpoint")$([ "${e2ee:-0}" -eq 1 ] && printf ' --e2ee') --team-id $(agmsg_shq "$team_id") <a-free-local-name>"
          # The second route frees THIS name, and only one of the two states can
          # take it. rename-team.sh is local only: it never reads or writes
          # `remote_binding` and never tells the server, so renaming a team that
          # is already connected leaves the binding naming the team the server
          # still knows by the old name. Which state the operator is in is
          # knowable here, so it is decided here rather than handed over as a
          # caveat to apply themselves.
          # STILL connected, which is not the same as "has ever connected".
          # A disconnected team keeps its `connected_at` and gains a
          # `disconnected_at`, so reading the first alone calls it connected
          # and withholds a route it is entitled to. This is the same predicate
          # `_remote_status_one` and `connect`'s re-adoption use: a binding is
          # live when it has a connected_at and no disconnected_at.
          local_connected="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
          local_disconnected="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
          if [ -n "$local_connected" ] && [ "$local_connected" != null ] \
            && { [ -z "$local_disconnected" ] || [ "$local_disconnected" = null ]; }; then
            echo "  renaming your local '$team' is NOT a way out: it is connected, and a"
            echo "  rename is local only — it does not tell the server, so the binding"
            echo "  would keep naming the team the server still knows by the old name."
          else
            echo "  or free this name first — your local '$team' is not connected, so:"
            echo "    bash $(agmsg_shq "$SKILL_DIR/scripts/rename-team.sh") $(agmsg_shq "$team") <a-new-name-for-it>"
            echo "  then pull again. Rename before connecting, never after: a rename is"
            echo "  local only and does not tell the server."
          fi
        fi
      } >&2
      agmsg_lock_release
      return 1
    fi
  else
    initial=$(_remote_sql "
      SELECT json_object('name','$(_agmsg_sqlesc "$team")',
                         'team_id','$(_agmsg_sqlesc "$team_id")',
                         'agents', json_object(),
                         'drivers', json_object('partition', 'per-team'),
                         'created_at','$(date -u +%Y-%m-%dT%H:%M:%SZ)');")
    agmsg_write_atomic "$cfg" "$initial"
  fi
  agmsg_lock_release
}

# _remote_pull_device_flag -> prints " --device-endpoint <address>" when the device approval of the
# pull that is running was made at an address other than the data address it now talks to, else nothing.
# A line that names a pull the operator should run next has to carry both addresses then: with the
# data address alone the new run opens its approval at the data host, which does not serve it (agmsg
# cloud's sync host answers 404 not_found), and the flag is the same pair the agmsg cloud CLI passes.
# It reads cmd_pull's own `device_origin` (the control address the approval ran at, empty when no
# approval was made) and its `data_endpoint` through the caller's scope, as `e2ee` is read below.
_remote_pull_device_flag() {
  local data="${1:-}" approval
  approval="${device_origin:-}"
  [ -n "$approval" ] || return 0
  [ "$(_remote_endpoint_display "$approval")" != "$(_remote_endpoint_display "$data")" ] || return 0
  printf ' --device-endpoint %s' "$(agmsg_shq "$(_remote_endpoint_display "$approval")")"
}

# Resolve a team name to one team_id, or explain why it cannot be resolved.
#
# A name is not unique on the server -- only team_id is -- so the answer is a
# list. One entry settles it. Several is not bad data: it is a question only the
# operator can answer, so the candidates are printed with what tells them apart
# and --team-id is offered.
_remote_resolve_team_id() {
  local endpoint="$1" name="$2" out status result count doc
  # The engine's exit status is read on its own rather than through a pipeline,
  # so a server that is unreachable and a server whose answer failed validation
  # stay distinguishable from a name that simply matched nothing. Collapsing
  # those into one message is how a rejected answer would get read as "no such
  # team" -- the wrong conclusion to hand an operator about their own team.
  #
  # stderr is NOT redirected here, on purpose (same as pull-bootstrap below):
  # the engine's own top-level handler already writes a specific message for
  # whatever actually went wrong -- a fetch failure, a protocol mismatch, a
  # malformed candidate -- and it needs to reach the operator, not get
  # replaced by a single line that names two different causes at once and
  # lets the reader guess which one happened.
  # The status is captured ON the assignment, not read bare on the next line:
  # under errexit a bare failing assignment ends the shell before either the
  # `status=$?` or the message below it (#1025). Today's sole caller happens to
  # suppress that (its `|| exit 1` disables errexit inside the substitution —
  # measured on bash 5.3 and 3.2), but a bare call dies silently on both, and
  # this function should not depend on how it is invoked for its own error
  # report to exist.
  status=0
  local failure_file
  failure_file="$(_remote_device_failure_file)"
  local err_file
  err_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-lookup.XXXXXX")"
  out="$(AGMSG_REMOTE_FAILURE_FILE="$failure_file" AGMSG_REMOTE_ENDPOINT="$endpoint" \
    "$SCRIPT_DIR/remote-sync.sh" resolve-team --name "$name" 2>"$err_file")" || status=$?
  if [ "$status" -ne 0 ]; then _remote_device_drop_if_refused "$failure_file"; fi
  [ -z "$failure_file" ] || rm -f "$failure_file"
  if [ "$status" -ne 0 ]; then
    if grep -q 'this server cannot look up teams by name' "$err_file"; then
      rm -f "$err_file"
      {
        echo "agmsg: this server cannot find teams by name, so '$name' cannot be looked up."
        echo "Give the team id instead:"
        echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") pull --endpoint $(agmsg_shq "$(_remote_endpoint_display "$endpoint")")$(_remote_pull_device_flag "$endpoint") --team-id <team-id> $(agmsg_shq "$name")"
        echo "The id is the remote_team_id field of 'remote.sh status <team> --json' on a machine that is already connected to this team."
      } >&2
      return 1
    fi
    cat "$err_file" >&2
    rm -f "$err_file"
    echo "agmsg: could not look up '$name'" >&2
    return 1
  fi
  rm -f "$err_file"
  result="$(printf '%s\n' "$out" | grep '"team_lookup_result"' | tail -1)" || true
  [ -n "$result" ] || { echo "agmsg: the server did not answer the lookup for '$name'" >&2; return 1; }

  doc="$(printf '%s' "$result" | LC_ALL=C sed "s/'/''/g")"
  count="$(_remote_sql "SELECT json_array_length(json_extract('$doc', '\$.teams'));")"
  case "$count" in ''|*[!0-9]*) count=0 ;; esac

  if [ "$count" -eq 0 ]; then
    echo "agmsg: no team named '$name' on this server" >&2
    return 1
  fi
  if [ "$count" -eq 1 ]; then
    _remote_sql "SELECT json_extract('$doc', '\$.teams[0].team_id');"
    return 0
  fi

  {
    echo "agmsg: $count teams are named '$name' on this server:"
    _remote_sql "
      SELECT '  ' || json_extract(value, '\$.team_id') ||
             '   registered ' || substr(json_extract(value, '\$.registered_at'), 1, 10) ||
             '   ' || json_extract(value, '\$.current_seq') || ' messages'
        FROM json_each('$doc', '\$.teams');"
    echo "re-run with --team-id <one of the above>"
  } >&2
  return 1
}

# The other half of connect: this machine takes a team it does not have.
# _remote_count_phrase <fetched> <messages> <roster> <sealed> [key-held] -> what a pull brought, told apart:
# messages a person can read, roster records (who is on the team; no text), and records still sealed
# because the key is not here yet. A roster record is never counted as a message.
_remote_count_phrase() {
  local total="$1" m="$2" r="$3" sealed="$4" key_held="${5:-0}" out
  for v in m r sealed; do eval "case \"\${$v}\" in ''|*[!0-9]*) $v=-1 ;; esac"; done
  if [ "$m" -lt 0 ] || [ "$r" -lt 0 ] || [ "$sealed" -lt 0 ]; then printf '%s record(s) fetched' "$total"; return; fi
  if [ "$sealed" -gt 0 ] && [ "$key_held" = 1 ]; then
    # The records arrived sealed and the key reached this machine before this line: what they are
    # (messages or roster records) is told by the Unlocked line, not guessed here.
    printf '%s record(s) fetched and opened with the team key' "$total"; return
  fi
  if [ "$m" -eq 0 ] && [ "$r" -eq 0 ] && [ "$sealed" -gt 0 ]; then
    printf '%s sealed record(s) fetched; they open once the key is installed' "$sealed"; return
  fi
  out="$m message(s)"
  [ "$r" -eq 0 ] || out="$out, $r roster record(s)"
  [ "$sealed" -eq 0 ] || out="$out, $sealed sealed until the key is installed"
  printf '%s' "$out"
}

cmd_pull() {
  local endpoint="" team_id="" team="" sync_kind="" device_endpoint_arg="" positional=() orig_args=("$@") e2ee=0
  REMOTE_DEVICE_RESUME_ORG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --endpoint) endpoint="${2:?--endpoint requires a value}"; shift 2 ;;
      --endpoint=*) endpoint="${1#--endpoint=}"; shift ;;
      --device-endpoint) device_endpoint_arg="${2:?--device-endpoint requires a value}"; shift 2 ;;
      --device-endpoint=*) device_endpoint_arg="${1#--device-endpoint=}"; shift ;;
      --team-id) team_id="${2:?--team-id requires a value}"; shift 2 ;;
      --team-id=*) team_id="${1#--team-id=}"; shift ;;
      --org) REMOTE_DEVICE_RESUME_ORG="${2:?--org requires a value}"; shift 2 ;;
      --org=*) REMOTE_DEVICE_RESUME_ORG="${1#--org=}"; shift ;;
      --machine-name) REMOTE_DEVICE_MACHINE_NAME="${2:?--machine-name requires a value}"; shift 2 ;;
      --machine-name=*) REMOTE_DEVICE_MACHINE_NAME="${1#--machine-name=}"; shift ;;
      --agent-name) REMOTE_DEVICE_AGENT_NAME="${2-}"; REMOTE_DEVICE_AGENT_NAME_SET=1; shift $(( $# > 1 ? 2 : 1 )) ;;
      --agent-name=*) REMOTE_DEVICE_AGENT_NAME="${1#--agent-name=}"; REMOTE_DEVICE_AGENT_NAME_SET=1; shift ;;
      --sync) sync_kind="${2:?--sync requires fetch or engine}"; shift 2 ;;
      --sync=*) sync_kind="${1#--sync=}"; shift ;;
      --e2ee) e2ee=1; shift ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  [ -n "$sync_kind" ] || sync_kind="$(_remote_default_sync_kind)"
  case "$sync_kind" in engine|fetch) ;; *) echo "agmsg: --sync takes fetch or engine; nothing was changed" >&2; exit 1 ;; esac
  : "${endpoint:?Usage: remote.sh pull --endpoint <url> [--device-endpoint <url>] [--e2ee] [--team-id <uuid>] [--org <org_id>] [--sync fetch|engine] [--machine-name <name>] [--agent-name <name>] <team>}"
  # A team being pulled has no local binding yet, so whether it is encrypted is
  # not known here before a request. --e2ee says so: the address rule is then
  # lifted the same as for connect --e2ee, and the pull refuses a team the
  # server declares plaintext right after its first answer, before any message
  # is fetched. Without --e2ee the rule applies before any request.
  if [ "$e2ee" -eq 1 ]; then
    _remote_validate_endpoint "$endpoint" sealed || exit 1
  else
    _remote_validate_endpoint "$endpoint" || exit 1
  fi
  endpoint="${endpoint%/}"
  # See cmd_connect: a caller that already adopted the device itself names the
  # control origin here, recorded as the binding's device_endpoint unchanged.
  if [ -n "$device_endpoint_arg" ]; then
    _remote_validate_endpoint "$device_endpoint_arg" || exit 1
    device_endpoint_arg="${device_endpoint_arg%/}"
  fi
  team="${positional[0]:-}"
  [ -n "$team" ] || { echo "agmsg: pull requires a local team name" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1

  # Device approval, when the server offers it: the origin becomes the data
  # address the rest of pull uses unchanged. A machine pulling holds no history
  # of this team (the guard below refuses otherwise), so there is nothing to
  # start from.
  local device_pulled=0 device_origin=""
  # A device already approved for this address is used (Bearer, no health check)
  # even when a core-only run was launched with --endpoint at the data host
  # directly (agmsg cloud's api/sync split): the feature check below only gates
  # STARTING a new approval, which only ever happens at the control host.
  if _remote_has_device "$endpoint" || _remote_server_lists_feature "$endpoint" device-approval; then
    device_origin="${device_endpoint_arg:-$endpoint}"
    # With --device-endpoint, the approval runs at the control origin named,
    # never at the data origin given as --endpoint (see cmd_connect). The
    # pending-approval file this device flow keeps is keyed by that same
    # origin, so a later refusal must be dropped by it, not by the data origin.
    local data_endpoint="$endpoint"
    REMOTE_DEVICE_DROP_ORIGIN="$device_origin"
    REMOTE_DEVICE_DROP_TEAM="$team"
    # By name only: with --team-id the local name is just a label.
    local asked_by_name=""
    [ -n "$team_id" ] || asked_by_name="$team"
    _remote_device_approve "$device_origin" "$team" "" "$team_id" "$asked_by_name" || exit 1
    endpoint="${REMOTE_DEVICE_ADDRESS%/}"
    if [ -n "$device_endpoint_arg" ] && [ "$endpoint" = "$device_origin" ]; then
      endpoint="$data_endpoint"
    fi
    _remote_validate_endpoint "$endpoint" || exit 1
    REMOTE_DEVICE_DROP_DATA_ORIGIN="$endpoint"
    device_pulled=1
  fi

  # The name is normally enough; --team-id remains for the case a name cannot settle (two teams
  # sharing it). The approval names no team: the server answers the name lookup for this device.
  if [ -z "$team_id" ] && [ -n "${REMOTE_DEVICE_TEAM_ID:-}" ]; then
    # The approval named the team: no lookup by name is needed (or possible, on a server without it).
    team_id="$REMOTE_DEVICE_TEAM_ID"
  fi
  if [ -z "$team_id" ]; then
    team_id="$(_remote_resolve_team_id "$endpoint" "$team")" || exit 1
  fi

  # Refused for the reason git refuses a non-fast-forward push: two teams that
  # each grew their own history do not become one by pointing at the same
  # remote. A second machine arrives empty and clones.
  local cfg
  cfg="$(_remote_team_config "$team")"
  if [ -f "$cfg" ]; then
    # Asked through the storage driver, never in SQL from here.
    #
    # The old guard counted `FROM events WHERE type='message_sent'` itself.
    # Two things were wrong with that. The SQLite driver keeps history in TWO
    # shapes -- the event log and the legacy `messages` table, which api.sh
    # unions -- so on a legacy store the query failed on a missing table every
    # time; and `existing="$(...)"` is an assignment, not a `local`
    # declaration, so its status is the substitution's and `set -e` ended pull
    # right there. With `2>/dev/null` swallowing the reason the operator got
    # exit 1 and a blank screen, and the guard never once ran -- including for
    # the team it exists to refuse.
    #
    # Copying api.sh's union here would fix today's store and break again on
    # the next driver; JSONL and partition drivers are in the same contract.
    # So the question goes to whoever owns the answer:
    #
    #   no store        history zero, continue. That is a local shell with
    #                   nothing in it -- exactly what a caller leaves behind
    #                   when it creates the team and installs a key before
    #                   pulling. Asking must not CREATE one either: a read
    #                   that materialises an empty database is how "does it
    #                   exist" stops being answerable.
    #   store, empty    continue.
    #   store, any row  refuse, as before.
    #   cannot read     refuse, and say so. An unknown history rounded down to
    #                   empty is how a non-fast-forward guard stops guarding.
    local backend history_status=0 first_row
    backend="$(agmsg_storage_driver 2>/dev/null || printf 'unknown')"
    if ! agmsg_storage_load; then
      echo "agmsg: cannot load the '$backend' storage driver to check team '$team' for history" >&2
      echo "agmsg: refusing to pull rather than treat an unknown history as an empty one." >&2
      exit 1
    fi
    if storage_store_exists "$team" 2>/dev/null; then
      # --limit 1: whether there is any history, not how much. Nothing here
      # needs a count, and asking for one makes a large team pay for a yes/no.
      first_row="$(storage_history "$team" --limit 1 2>/dev/null)" || history_status=$?
      if [ "$history_status" -ne 0 ]; then
        echo "agmsg: cannot read the local history of team '$team' from the '$backend' store" >&2
        echo "agmsg: refusing to pull rather than treat an unreadable history as an empty one." >&2
        exit 1
      fi
      if [ -n "$first_row" ]; then
        echo "agmsg: local team '$team' already has history; pull clones into an empty team" >&2
        exit 1
      fi
    fi
  fi

  # The roster driver projects imported identity events into this config while
  # the bootstrap is running. Publish the empty identity-bearing shell first;
  # retries reuse it, and the successful projection is never overwritten.
  # The endpoint travels so the refusal above can print a `pull --team-id` line
  # that runs, rather than one with a placeholder the operator has to fill in
  # from memory.
  _remote_write_pulled_team "$team" "$team_id" "$endpoint" || exit 1
  local bootstrap_cipher=()
  [ "$e2ee" -eq 1 ] && bootstrap_cipher=(--require-cipher age-v1)

  local pulled_phrase pulled_m pulled_r pulled_s result pulled_id pulled_name imported pulled_sid pulled_protocol pulled_caps \
    pulled_age_v1 pulled_cipher binding_cipher
  local failure_file bootstrap_status=0
  failure_file="$(_remote_device_failure_file)"
  # Start from now on a team whose key the server keeps: the roster snapshot is
  # sealed, so the key comes first. The bundle is opened into a private directory
  # that exists only for the bootstrap; the install below runs the usual way
  # afterwards. When the key cannot be had here the pull says so and takes its
  # stated full-pull fallback, as for any snapshot it cannot open.
  local key_dir="" key_bundle=""
  if [ "$sync_kind" = fetch ] && [ "$device_pulled" -eq 1 ] && \
      _remote_server_lists_feature "$device_origin" key-escrow && \
      [ "$(_remote_pull_team_cipher "$endpoint" "$team_id")" = "age-v1" ]; then
    key_dir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-pull-key.XXXXXX")" || exit 1
    chmod 700 "$key_dir" 2>/dev/null || true
    # Armed before the key is written, so a signal or an exit anywhere in this
    # span removes it. The path is baked in: the trap runs after this scope.
    trap "rm -rf $(printf '%q' "$key_dir")" EXIT
    trap 'exit 143' TERM
    trap 'exit 130' INT
    trap 'exit 129' HUP
    if _remote_escrow_open_bundle "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$team_id" "$key_dir/bundle"; then
      key_bundle="$key_dir/bundle"
    else
      echo "agmsg: --sync fetch could not get the team key before starting, so it cannot read the sealed roster snapshot." >&2
    fi
  fi
  result="$(AGMSG_SYNC_CONNECTION_DIR="$CONNECTION_ROOT" \
    AGMSG_SYNC_LOCAL_ROSTER_FILE="$cfg" \
    AGMSG_REMOTE_ENDPOINT="$endpoint" \
    AGMSG_REMOTE_FAILURE_FILE="$failure_file" \
    AGMSG_PULL_KEY_BUNDLE="$key_bundle" \
    "$SCRIPT_DIR/remote-sync.sh" pull-bootstrap \
      --team "$team" --team-id "$team_id" ${sync_kind:+--sync "$sync_kind"} \
      ${bootstrap_cipher[@]+"${bootstrap_cipher[@]}"})" || bootstrap_status=$?
  if [ -n "$key_dir" ]; then
    rm -rf "$key_dir"
    trap - EXIT TERM INT HUP
  fi
  if [ "$bootstrap_status" -ne 0 ]; then
    _remote_device_drop_if_refused "$failure_file"
    local refused_code=""
    if [ -n "$failure_file" ] && [ -s "$failure_file" ]; then IFS= read -r refused_code < "$failure_file" || true; fi
    [ -z "$failure_file" ] || rm -f "$failure_file"
    if [ "$refused_code" = 404 ] && [ "$device_pulled" -eq 1 ] && [ -z "${AGMSG_PULL_GRANT_TRIED:-}" ]; then
      # The machine is approved but the team is not allowed for it yet: ask for that now (the
      # owner approves in the browser), then run this same pull again once.
      echo "agmsg: this machine is not allowed to use that team yet; asking for it now." >&2
      if bash "$SCRIPT_DIR/remote.sh" grant-add --endpoint "$(_remote_endpoint_display "$device_origin")" --team-id "$team_id" "$team" >/dev/null; then
        AGMSG_PULL_GRANT_TRIED=1 exec bash "$SCRIPT_DIR/remote.sh" pull "${orig_args[@]}"
      fi
    fi
    if [ "$refused_code" = 404 ] && [ "$device_pulled" -eq 1 ]; then
      echo "agmsg: this machine is approved at $(_remote_endpoint_display "$device_origin"), but the server has no team with that id for it." >&2
      echo "  If the team exists, it has not been allowed for this machine yet. Allow it, then pull again:" >&2
      echo "    bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") grant-add --endpoint $(agmsg_shq "$(_remote_endpoint_display "$device_origin")") --team-id $(agmsg_shq "$team_id") $(agmsg_shq "$team")" >&2
    fi
    echo "agmsg: pull failed" >&2; exit 1
  fi
  [ -z "$failure_file" ] || rm -f "$failure_file"
  result="$(printf '%s\n' "$result" | grep '"pull_bootstrap_result"' | tail -1)"
  [ -n "$result" ] || { echo "agmsg: pull produced no result" >&2; exit 1; }

  pulled_id="$(_remote_json_field "$result" '$.team_id')"
  pulled_name="$(_remote_json_field "$result" '$.team_name')"
  imported="$(_remote_json_field "$result" '$.imported')"
  pulled_m="$(_remote_json_field "$result" '$.pulled_messages')"
  pulled_r="$(_remote_json_field "$result" '$.pulled_roster')"
  pulled_s="$(_remote_json_field "$result" '$.pulled_sealed')"
  pulled_sid="$(_remote_json_field "$result" '$.server_instance_id')"
  pulled_protocol="$(_remote_json_field "$result" '$.protocol_version')"
  pulled_caps="$(_remote_json_field "$result" '$.capabilities')"
  pulled_age_v1="$(_remote_json_field "$result" '$.age_v1_envelopes')"
  [ "$pulled_id" = "$team_id" ] || {
    echo "agmsg: server answered with a different team id" >&2; exit 1; }
  case "$pulled_age_v1" in ''|*[!0-9]*)
    echo "agmsg: pull returned an invalid encrypted-envelope count" >&2; exit 1 ;; esac

  # The team's cipher is a DECLARED fact, taken from the server's snapshot —
  # not inferred from how many encrypted envelopes this pull happened to carry.
  # The old inference read a team with no messages yet as unencrypted, wrote
  # 'none' into the binding, and `unlock` then refused a team that was in fact
  # sealed. Counting arrivals answers "what has been sent", never "what this
  # team uses".
  #
  # An empty answer means no machine has declared it (a team connected before
  # the declaration was carried). That is recorded as unknown rather than
  # collapsed into 'none': the two are different facts, and only one of them is
  # safe to act on.
  pulled_cipher="$(_remote_json_field "$result" '$.capabilities.cipher_profile')"
  case "$pulled_cipher" in
    age-v1|none) binding_cipher="$pulled_cipher" ;;
    ''|null)     binding_cipher="unknown" ;;
    *) echo "agmsg: server declared an unsupported cipher profile" >&2; exit 1 ;;
  esac

  # Bind AFTER the bootstrap, and by updating the config in place: the roster
  # driver has been projecting identity events into this file while the
  # bootstrap ran, so rewriting it wholesale would discard the roster it just
  # built. The binding is what lets the sync engine keep this team in sync
  # afterwards ("Machine two ... and continues", docs/design/remote-sync.md).
  case "$pulled_protocol" in ''|*[!0-9]*)
    echo "agmsg: server answered with an invalid protocol version" >&2; exit 1 ;; esac
  agmsg_lock_acquire "$TEAMS_DIR/$team" || exit 1
  local bind_at escaped caps_escaped updated archived_doc pulled_team_mode_sql pulled_existing_team_mode
  bind_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # A pull has no "own connect" of its own to decide this from -- same as adopt
  # (_remote_write_binding's own is_own-empty case): whatever team_mode this
  # team's local config already carried forward unchanged, nothing invented.
  pulled_existing_team_mode="$(_remote_read_config_field "$cfg" '$.remote_binding.team_mode')"
  if [ -n "$pulled_existing_team_mode" ] && [ "$pulled_existing_team_mode" != "null" ]; then
    pulled_team_mode_sql="'$(_agmsg_sqlesc "$pulled_existing_team_mode")'"
  else
    pulled_team_mode_sql="null"
  fi
  escaped=$(LC_ALL=C sed "s/'/''/g" "$cfg")
  # This is the second wholesale writer of $.remote_binding (#849): a pull
  # into a team that already holds a binding to a DIFFERENT server would
  # otherwise replace it with no way back. Same archive primitive as
  # _remote_write_binding, so the non-destruction invariant holds at the
  # writer boundary, not just on the connect path.
  archived_doc="$(_remote_archive_replaced_binding "$escaped" \
    "$pulled_sid" "$pulled_id" "$pulled_protocol" "$bind_at")"
  escaped="$(printf '%s' "$archived_doc" | LC_ALL=C sed "s/'/''/g")"
  caps_escaped=$(printf '%s' "$pulled_caps" | LC_ALL=C sed "s/'/''/g")
  updated=$(_remote_sql \
    "SELECT json_set('$escaped', '\$.remote_binding', json_object(
       'endpoint', '$(_agmsg_sqlesc "$endpoint")',
       'server_instance_id', '$(_agmsg_sqlesc "$pulled_sid")',
       'remote_team_id', '$(_agmsg_sqlesc "$pulled_id")',
       'remote_team_name', '$(_agmsg_sqlesc "$pulled_name")',
       'protocol_version', $pulled_protocol,
       'cipher_profile', '$binding_cipher',
       'capabilities', json('$caps_escaped'),
       'connected_at', '$bind_at',
       'disconnected_at', null,
       'device_endpoint', $(_remote_device_endpoint_json "$endpoint" "$device_origin"),
       'team_mode', $pulled_team_mode_sql,
       'binding_revision',
         coalesce(json_extract('$escaped', '\$.remote_binding.binding_revision'), 0) + 1));")
  agmsg_write_atomic "$cfg" "$updated"
  agmsg_lock_release

  # "Machine two runs the same three in reverse: it registers, pulls the team
  # down, and continues" (docs/design/remote-sync.md). Continuing IS the engine:
  # without it a send on this machine reports success, stays local, and nothing
  # says this team has an upstream it never reached. Found by the first real
  # second machine, whose pulled team answered "connected" while running nothing.
  local cmd_name
  cmd_name="$(basename "$SKILL_DIR")"
  # Whether the engine runs is a question about THIS MACHINE, not about the
  # team. The old test was `age-v1 envelopes arrived` -- which says the team is
  # sealed, and nothing at all about whether the key to open it is here. Those
  # came apart the moment a caller could deliver the key before the pull: the
  # key was installed, the engine was halted anyway because ciphertext had
  # arrived, and the operator was told to go import key material they already
  # had. Nothing decrypted, because the thing that decrypts was the thing that
  # had been stopped.
  #
  # Whether a key is NEEDED comes from the server's declaration, not from how
  # many sealed envelopes happened to arrive. A team declared age-v1 with an
  # empty history needs the key for everything it is about to receive; gating
  # on the count skipped the check entirely for that team and started the
  # engine on a machine that cannot read a word of what comes next -- the same
  # "connected, reading nothing" this is meant to end, reached from the other
  # side.
  #
  # Anything that is not a clear `none` is treated as needing the key:
  #   age-v1                 declared sealed
  #   unknown / legacy       nobody has said; assuming plaintext is the
  #                          optimistic guess, and the optimistic guess is
  #                          what produces a silently unreadable team
  #   none + age envelopes   the declaration and the traffic disagree, and a
  #                          disagreement is not permission to proceed
  #
  # Asked once, here, and every line below is a description of this answer.
  local needs_key=0
  case "$binding_cipher" in
    none) [ "$pulled_age_v1" -gt 0 ] && needs_key=1 ;;
    *)    needs_key=1 ;;
  esac

  # How this team syncs, recorded once the binding exists and BEFORE the key is
  # installed, so that the install knows this team runs no engine. With --sync fetch the
  # second line says whether the pull started from now or fell back to a full
  # pull (the reason was printed when it happened).
  local fetch_note=""
  if [ "$sync_kind" = fetch ]; then
    local from_now how
    from_now="$(_remote_json_field "$result" '$.from_now')"
    if [ "$from_now" = "1" ] || [ "$from_now" = "true" ]; then how="from-now"; else how="full: the pull could not start from now"; fi
    if ! _remote_team_switch_mode "$team" fetch "$how"; then
      echo "agmsg: team '$team' is pulled and bound, but its sync mode could not be set to fetch, so nothing was started. Run: remote.sh sync-mode $team fetch" >&2
      exit 1
    fi
    fetch_note=" This team syncs on demand; nothing runs in the background."
  else
    # Nothing is written for the default; a leftover record of an earlier fetch team is reset.
    if [ -e "$(_remote_team_mode_file "$team")" ] && ! _remote_team_switch_mode "$team" engine; then
      echo "agmsg: team '$team' is pulled and bound, but its sync mode could not be reset to engine, so nothing was started. Run: remote.sh sync-mode $team engine" >&2
      exit 1
    fi
  fi

  # A server that keeps a wrapped copy of the team key sends it sealed to this
  # machine's own device key. It is opened and imported through the same path as
  # a handed bundle (unlock); every check there applies, and nothing is
  # installed unless all of them pass. A manual end-to-end team never takes a
  # key from the server: this runs only for a team pulled by device approval.
  local escrow_refused=0 fetch_key=0 freshness=0 held_key=0 key_check_unconfirmed=0 key_installed=0
  _remote_holds_current_key "$team" "$cfg" && held_key=1
  if [ "$device_pulled" -eq 1 ] && [ "$binding_cipher" = "age-v1" ] \
      && [ "$(_remote_team_mode_of "$cfg")" != own ] \
      && _remote_server_lists_feature "$device_origin" key-escrow; then
    if [ "$held_key" -eq 0 ]; then
      fetch_key=1
    else
      _remote_escrow_key_current "$team" "$cfg" "$endpoint" "$pulled_id" || freshness=$?
      case "$freshness" in
        0) ;;
        1) fetch_key=1 ;;
        3) : ;; # the local reader already stated its own fault
        *)
          key_check_unconfirmed=1
          echo "agmsg: could not check with the server whether team '$team' has a newer key. Your messages are kept. Run the same command again later." >&2 ;;
      esac
    fi
  fi
  if [ "$fetch_key" -eq 1 ]; then
    # An approval opened by this very run (a pull by name opens it before the team's id is known, so
    # it names no team) is not followed by a second one here: the run ends with the command that
    # finishes it. An --e2ee team never takes a key from the server.
    local ask_for_team=1
    [ "$REMOTE_DEVICE_APPROVAL_OPENED_NOW" -eq 0 ] && [ "$e2ee" -eq 0 ] || ask_for_team=0
    [ "$held_key" -eq 0 ] || ask_for_team=0
    if _REMOTE_ESCROW_NO_KEY_QUIET=1 _remote_escrow_install_asking "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$pulled_id" "$device_origin" "$ask_for_team"; then
      echo "The team key came from the server's escrow."
      key_installed=1
    else
      if [ "$held_key" -eq 1 ]; then
        # A newer escrow entry need not have an effective change record yet.
        # Only the existing engine barrier may hold mail; pull keeps its key path.
        key_check_unconfirmed=1
        if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
          echo "agmsg: the server has a newer key for team '$team'. This computer has to be approved once more to get it. Run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")" >&2
        else
          echo "agmsg: could not check with the server whether team '$team' has a newer key. Your messages are kept. Run the same command again later." >&2
        fi
      else
        escrow_refused=1
        if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
          _remote_key_wait_record "$team" approval || true
        elif [ "$_REMOTE_ESCROW_NO_KEY" -ne 1 ]; then
          _remote_key_wait_record "$team" checking || true
        fi
        if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ] && [ "$ask_for_team" -eq 0 ] && [ "$e2ee" -eq 0 ]; then
          _remote_key_repair_say pulled "$team"
        elif [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
          _remote_key_repair_say failed "$team"
        elif [ "$_REMOTE_ESCROW_NO_KEY" -eq 1 ]; then
          echo "agmsg: the team was pulled; its key is not on this computer yet (the server holds no copy of it), and sync starts once the key is installed." >&2
          _remote_own_key_route "$team" "$endpoint"
        else
          echo "agmsg: the team was pulled but its key could not be installed from the server; the sync engine stays halted." >&2
          echo "agmsg: to try again: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")" >&2
        fi
      fi
    fi
  fi

  # Rows this pull stored sealed while the sync was not yet set up (cipher "not configured") may be
  # opened by a key this computer already holds, among them the record of a key change. Nothing
  # else reads them again: the cursor is past them, and the installed-key road (unlock) did not
  # run. One local reprocess here, only when the pull stored such rows, so the change reaches the
  # journal before this computer seals anything. A failure is said and does not fail the pull.
  if [ "$held_key" -eq 1 ] && [ "$key_installed" -eq 0 ] && [ "$binding_cipher" = "age-v1" ] \
      && [ "${pulled_s:-0}" != 0 ] && [ "${pulled_s:-0}" != -1 ]; then
    # Nothing to say when it fails: the engine's own catch-up runs before its next seal and tries again.
    bash "$SCRIPT_DIR/remote-sync.sh" reprocess --team "$team" >/dev/null 2>&1 || true
  fi

  # Named for what it HOLDS. It is set when the key is missing, so the name
  # has to say "cannot": a reader who trusts a `can_read` that means the
  # opposite writes `[ "$can_read" -eq 1 ] && start_engine` and reopens the
  # hole this decision closed. The value was always right; the label was the
  # dangerous part.
  local cannot_read=0 pull_key_wait_route=""
  if [ "$needs_key" -eq 1 ] && { [ "$escrow_refused" -eq 1 ] || ! _remote_holds_current_key "$team" "$cfg"; }; then
    cannot_read=1
  fi
  local opened_with_key=$((1 - cannot_read))
  [ "$key_check_unconfirmed" -eq 0 ] || opened_with_key=0
  pulled_phrase="$(_remote_count_phrase "$imported" "$pulled_m" "$pulled_r" "$pulled_s" "$opened_with_key")"
  if [ "$key_check_unconfirmed" -eq 1 ]; then
    pulled_phrase="$(_remote_count_phrase "$imported" -1 -1 "$pulled_s" 0)"
  fi
  # The binding is recorded, so the saved copy of the approved address has done
  # its job.
  [ "$device_pulled" -eq 0 ] || rm -f "$(_remote_device_pending_file "$device_origin" "$team")"

  if [ "$cannot_read" -ne 0 ]; then
    pull_key_wait_route="$(_remote_key_wait_route "$team")"
    echo "Pulled '$pulled_name' into local team '$team' ($pulled_phrase)."
    echo "This team is encrypted and this machine does not hold the key for its current epoch, so its sync engine is halted."
  else
    # Whether a start failure should end the command depends on what the command
    # was for: if the engine IS the purpose, not having one means the purpose was
    # not served and the command fails; if it is a side effect, the command
    # reports and returns. Pull's purpose is to bring the team here, and it has.
    # So this reports. (cmd_unlock exits 1 on the same failure for the opposite
    # reason -- its purpose is to make the team readable AND start syncing it.
    # The three are deliberately not uniform; making them uniform would be the
    # error.)
    local engine_started=1
    _remote_sync_engine_start "$team" || engine_started=0
    local engine_note=" Sync engine start requested (remote.sh status $team confirms)."
    [ "$engine_started" -eq 1 ] || engine_note=" The sync engine did not start; the reason is on stderr."
    [ -z "${_REMOTE_AGMSGD_NOT_STARTED:-}" ] || engine_note=" It is not syncing yet: agmsgd could not be started (the reason is on stderr)."
    [ -z "$fetch_note" ] || engine_note="$fetch_note"
    pull_key_wait_route="$(_remote_key_wait_route "$team")"
    if [ "$needs_key" -eq 1 ] && [ -n "$pull_key_wait_route" ]; then
      cannot_read=1
      pulled_phrase="$(_remote_count_phrase "$imported" "$pulled_m" "$pulled_r" "$pulled_s" 0)"
      echo "Pulled '$pulled_name' into local team '$team' ($pulled_phrase).$engine_note"
      local key_engine_state=stopped
      [ "$engine_started" -ne 1 ] || key_engine_state=running
      _remote_key_wait_say_status "$team" "$cfg" "$pull_key_wait_route" "$key_engine_state"
    elif [ "$needs_key" -eq 1 ]; then
      # Says what was checked, and stops there. The identity for the current
      # epoch is here; messages sealed to an earlier key are a different
      # question and this did not ask it.
      echo "Pulled '$pulled_name' into local team '$team' ($pulled_phrase).$engine_note"
      [ "$key_check_unconfirmed" -ne 0 ] || echo "This team is encrypted; this machine holds the key for its current epoch."
    else
      echo "Pulled '$pulled_name' into local team '$team' ($pulled_phrase).$engine_note"
    fi
  fi
  if [ "$cannot_read" -ne 0 ]; then
    # The state, always. Dropping this would let a finished pull read as a
    # usable team, which is the worse failure of the two: the messages are
    # here and none of them can be read yet.
    echo "This team is local but locked."

    # The route, only when nobody else owns it. Both halves of this are the
    # plain install's: `remote.sh` is not on PATH -- it lives in this
    # install's scripts directory, whose name is whatever the install was
    # given -- and "the secret handoff bundle you were given" describes
    # material a caller's operator was never handed. Theirs arrives through a
    # different ceremony entirely, and telling them to go find a bundle sends
    # them looking for something that does not exist.
    #
    # --confirm-digest is named alongside --bundle because unlock refuses the
    # one without the other a few lines in. A route worth printing is one that
    # runs.
    # Off agmsg cloud the own-key route printed above already names this unlock,
    # so it is not repeated. On agmsg cloud that route names the agmsg-cloud
    # steps only, and this is where the handoff-file route still shows.
    if [ -z "$pull_key_wait_route" ] && agmsg_operator_guidance_is_ours && ! { [ "$escrow_refused" -eq 1 ] && [ "$_REMOTE_ESCROW_NO_KEY" -eq 1 ] \
        && ! _remote_is_agmsg_cloud "$endpoint"; }; then
      echo "Unlock it with the secret handoff bundle you were given:"
      echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") unlock $(agmsg_shq "$team") --bundle <file> --confirm-digest <sha256>"
    fi
  else
    # The next instruction is "join with a new agent name", and the way an agent
    # picks a free one is by reading the roster. When the roster is empty that
    # instruction is worse than useless: every name looks available, including
    # the ones already answering on the other machine -- the exact collision
    # step 4 of docs/remote-setup.md exists to prevent (#743).
    #
    # Emptiness here is not a fault to be fixed by waiting longer in this
    # command. The roster arrives as messages, so it cannot exist until a
    # connected machine's engine has pushed them, and that machine may not be
    # running one yet. What this can do is stop implying otherwise.
    #
    # "ready for normal use" is withheld in that case rather than printed and
    # then qualified. It was the sentence the report quoted: a pull that says
    # ready, followed by a roster that says nobody, reads as a working team.
    if [ "$key_check_unconfirmed" -eq 1 ]; then
      : # line 1 already states what is unknown; the engine still runs
    elif [ "$(_remote_local_roster_count "$(_remote_team_config "$team")")" -eq 0 ]; then
      echo "This team is local, but not yet usable for joining."
      echo "No members are known here yet. The roster travels as messages, so it"
      echo "appears once a connected machine's sync engine has pushed it -- not at"
      echo "the moment of this pull, and not from this machine's own effort."
      echo "Until then '$cmd_name' cannot tell you which names are taken, and a name"
      # The facts above stay; the next step is the caller's when it has taken the guidance on.
      if agmsg_operator_guidance_is_ours; then
        echo "you pick may already answer on the other machine. Re-run:"
        echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/team.sh") $(agmsg_shq "$team")"
        echo "and join once it lists the members you expect."
      else
        echo "you pick may already answer on the other machine."
      fi
    else
      echo "This team is now local and ready for normal use."
      if agmsg_operator_guidance_is_ours; then
        echo "Open your agent and invoke its installed '$cmd_name' command, then join with a new agent name."
      fi
    fi
  fi
}

# remote.sh escrow-publish <team>: sends the team's first-epoch key to the server
# again (what connect does after the binding is recorded). Safe to repeat.
cmd_escrow_publish() {
  local team="${1:-}" cfg endpoint remote_team_id
  [ -n "$team" ] || { echo "Usage: remote.sh escrow-publish <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  _remote_has_device "$endpoint" || { echo "agmsg: team '$team' was not connected by device approval; there is no key to send." >&2; exit 1; }
  _remote_validate_endpoint "$endpoint" || exit 1
  _remote_escrow_publish_epoch "$team" "$cfg" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$remote_team_id" || exit 1
  rm -f "$(_remote_escrow_pending_file "$team")"
  echo "The team key is on the server."
  _remote_sync_engine_start "$team" || { echo "agmsg: the sync engine did not start; see remote.sh status $team" >&2; exit 1; }
  echo "Sync engine start requested (remote.sh status $team confirms)."
}

# remote.sh escrow-sync <team> [--fetch]: keeps this machine and the server's
# copy of the team key in step. Without --fetch it sends this machine's newest
# epoch (safe to repeat; a rotation made here with key.sh rotate reaches the
# server this way, and nothing else ever writes an epoch). With --fetch (another
# machine rotated the team key and this one does not hold the new key) it asks
# the server for its key bundle: when the server holds a newer epoch it is
# installed and the command exits 10 so the sync engine reloads; when it does
# not yet it exits 0 and the engine asks again shortly. An explicit own-key
# binding exits 11 for the handoff route; an explicit key authorization refusal
# exits 16 for the one approval command. Network failures remain 1. Nothing queued is dropped at any step.
cmd_escrow_sync() {
  _remote_escrow_with_query_cache _remote_cmd_escrow_sync "$@"
}

_remote_cmd_escrow_sync() {
  local engine_confirmation="${AGMSG_ESCROW_ENGINE_CONFIRMATION-}"
  local _REMOTE_ESCROW_REPORT_RESULT=0
  # Only the engine's caller consumes typed diagnostics. Preserve the public
  # escrow-sync stdout contract (retry-after alone, or nothing) for manual use.
  case "$engine_confirmation" in 0|1) _REMOTE_ESCROW_REPORT_RESULT=1 ;; esac
  unset AGMSG_ESCROW_ENGINE_CONFIRMATION
  local _REMOTE_ESCROW_BACKGROUND=1
  local _REMOTE_ESCROW_CONFIRMATION=0
  local team="" fetch=0 cfg endpoint remote_team_id snap_file snap local_epoch server_epoch
  while [ $# -gt 0 ]; do
    case "$1" in
      --fetch) fetch=1; shift ;;
      --*) echo "agmsg: unknown escrow-sync option: $1" >&2; return 1 ;;
      *) [ -z "$team" ] || { echo "Usage: remote.sh escrow-sync <team> [--fetch]" >&2; return 1; }
         team="$1"; shift ;;
    esac
  done
  [ -n "$team" ] || { echo "Usage: remote.sh escrow-sync <team> [--fetch]" >&2; return 1; }
  if [ "$fetch" -eq 0 ] && [ "$engine_confirmation" = 1 ]; then
    _REMOTE_ESCROW_CONFIRMATION=1
  fi
  agmsg_validate_team_name "$team" || return 1
  cfg="$(_remote_team_config "$team")" || return 1
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; return 1; }
  # An own-key binding never synchronizes a server-held copy, even if the
  # server claims to have one. Fetching it keeps the existing handoff route.
  if [ "$(_remote_team_mode_of "$cfg")" = own ]; then
    if [ "$fetch" -eq 1 ]; then
      _remote_key_wait_fetch_missing "$team" "$cfg" own
      return 11
    fi
    return 0
  fi
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')" || return 1
  # No device approval is not evidence that the team keeps its own key.
  # A fetch cannot check its newer key until a credential is available.
  _remote_has_device "$endpoint" || {
    if [ "$fetch" -eq 1 ]; then
      if ! _remote_is_agmsg_cloud "$endpoint"; then
        _remote_key_wait_fetch_missing "$team" "$cfg" own
      fi
      return 1
    fi
    return 0
  }
  _remote_validate_endpoint "$endpoint" || return 1
  [ "$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')" = "age-v1" ] || return 0
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')" || return 1
  if [ "$fetch" -eq 1 ]; then
    _remote_escrow_local_state "$team" || {
      echo "agmsg: could not read this machine's key state; the paused messages are kept." >&2; return 1; }
    local_epoch="$_REMOTE_ESCROW_LOCAL_EPOCH"
    _remote_escrow_query_epoch "$endpoint" "$remote_team_id" "$(_remote_team_mode_of "$cfg")" || {
      if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
        _remote_key_wait_fetch_missing "$team" "$cfg" approval
        return 16
      fi
      _remote_escrow_say_wait; echo "agmsg: could not ask the server about the team key; the paused messages are kept and sending will be tried again." >&2; return 1; }
    server_epoch="$_REMOTE_ESCROW_EPOCH"
    # A recorded default team keeps asking later. For a binding whose kind
    # was never recorded, preserve the existing conditional handoff route.
    if [ "$server_epoch" -eq 0 ]; then
      if [ -z "$(_remote_team_mode_of "$cfg")" ]; then
        _remote_key_wait_fetch_missing "$team" "$cfg" own
        return 11
      fi
      return 0
    fi
    if [ "$server_epoch" -gt "$local_epoch" ]; then
      echo "agmsg: another machine rotated the team key; installing the new key. Queued messages are kept and will be sent under it." >&2
      _remote_escrow_install_bundle "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$remote_team_id" >/dev/null || {
        if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
          _remote_key_wait_fetch_missing "$team" "$cfg" approval
          return 16
        fi
        echo "agmsg: could not install the new team key; the paused messages are kept. Run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-install $(agmsg_shq "$team")" >&2; return 1; }
      return 10
    fi
    # The server has no newer key yet (the other machine publishes it right after
    # its rotation is confirmed), so ask again soon.
    return 0
  fi
  # During an authenticated multi-key import the identity files precede the
  # confirmed sync configuration. There is no configured chain to publish yet.
  if [ ! -f "$(_remote_sync_config_file "$team")" ] \
      && [ "$(_remote_read_config_field "$cfg" '$.remote_key.epochs[1].key_id')" != null ] \
      && [ -n "$(_remote_read_config_field "$cfg" '$.remote_key.epochs[1].key_id')" ]; then
    return 0
  fi
  # A team that holds its own key (the server was never given epoch 1) has no
  # copy to keep in step, and nothing is sent for it.
  _remote_escrow_query_epoch "$endpoint" "$remote_team_id" "$(_remote_team_mode_of "$cfg")" || {
    _remote_escrow_say_wait; echo "agmsg: could not ask the server about the team key; nothing was sent and this will be tried again." >&2; return 1; }
  server_epoch="$_REMOTE_ESCROW_EPOCH"
  [ "$server_epoch" -gt 0 ] || return 0
  _remote_escrow_publish_epoch "$team" "$cfg" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$remote_team_id" || {
    _remote_escrow_say_wait
    echo "agmsg: the server's copy of the team key could not be updated; queued messages are kept. Run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-sync $(agmsg_shq "$team")" >&2; return 1; }
}

# remote.sh escrow-install <team>: fetches the team's key from the server again
# and installs it (what pull does right after a device-approved pull). Safe to
# repeat; nothing is installed unless every check passes.
cmd_escrow_install() {
  local team="${1:-}" cfg endpoint remote_team_id
  [ -n "$team" ] || { echo "Usage: remote.sh escrow-install <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  _remote_has_device "$endpoint" || { echo "agmsg: team '$team' was not pulled by device approval; there is no server key to fetch." >&2; exit 1; }
  _remote_validate_endpoint "$endpoint" || exit 1
  if [ "$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')" != "age-v1" ]; then
    echo "agmsg: team '$team' is not an encrypted team; there is no key to fetch." >&2; exit 1
  fi
  # A person running this command may be asked for one more approval (see
  # _remote_escrow_install_asking); a background run (fetch asks for the reason alone) never opens
  # an approval page: its last line says the command to run.
  local device_origin device_ep legacy_origin may_ask=1
  device_ep="$(_remote_read_config_field "$cfg" '$.remote_binding.device_endpoint')"
  [ "$device_ep" != "null" ] || device_ep=""
  if [ -n "$device_ep" ]; then
    device_origin="$(_remote_endpoint_display "$device_ep")"
  else
    legacy_origin="$(_remote_legacy_cloud_device_origin "$endpoint")"
    device_origin="$(_remote_endpoint_display "${legacy_origin:-$endpoint}")"
  fi
  [ "${AGMSG_ESCROW_INSTALL_REASON_ONLY:-0}" != 1 ] || may_ask=0
  _remote_escrow_install_asking "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$remote_team_id" "$device_origin" "$may_ask" || {
    if [ "$(_remote_team_mode_of "$cfg")" = own ]; then
      _remote_key_wait_record "$team" own || true
    elif [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
      _remote_key_wait_record "$team" approval || true
    else
      _remote_key_wait_record "$team" checking || true
    fi
    if [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ] && [ "$may_ask" -eq 0 ]; then
      _remote_key_repair_say background "$team"
    elif [ "$_REMOTE_ESCROW_NOT_FOUND" -eq 1 ]; then
      _remote_key_repair_say failed "$team"
    fi
    # fetch reads the last line of this command's stderr as its reason, so it asks
    # for the reason alone (AGMSG_ESCROW_INSTALL_REASON_ONLY=1).
    [ "$_REMOTE_ESCROW_NO_KEY" -eq 1 ] && [ "${AGMSG_ESCROW_INSTALL_REASON_ONLY:-0}" != 1 ] \
      && _remote_own_key_route "$team" "$endpoint"
    exit 1
  }
}

# Under a key file the team key is saved there and read back BEFORE anything reports success or
# configure runs. Reads the secret on stdin; prints nothing but a failure sentence on stderr.
# No key file in the environment: nothing to do (the older path alone applies).
_remote_keyfile_put_team_key() {
  local team_id="$1" kind="$2" key_id="$3" err ways seen_kind
  [ -n "${AGMSG_KEY_FILE:-}" ] || { cat >/dev/null; return 0; }
  # kind may be empty: the team then keeps the kind the file has for it (a new team is own-key).
  err="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/key-file-cli.mjs" put-team-key "$AGMSG_KEY_FILE" \
    --team "$team_id" ${kind:+--kind "$kind"} --key-id "$key_id" 2>&1 >/dev/null)" || {
    err="${err#agmsg: }"
    seen_kind="$kind"
    [ -n "$seen_kind" ] || seen_kind="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/key-file-cli.mjs" team-kind "$AGMSG_KEY_FILE" "$team_id" 2>/dev/null)" || seen_kind=""
    if [ "$seen_kind" = service-key ]; then
      ways="Fix the file and fetch the key bundle again (escrow-install), or use the recovery key."
    else
      ways="Fix the file and unlock again, or ask a holder for a fresh handoff, or use the recovery key."
    fi
    echo "agmsg: the team key was not saved in the key file (${err:-no detail}); nothing was acknowledged. $ways" >&2
    return 1
  }
}

# _remote_unlock_split <messages> <roster> -> " (M message(s), R roster record(s))", or nothing when the
# engine that answered did not tell them apart. Roster records are who is on the team; they carry no text.
_remote_unlock_split() {
  case "$1$2" in ''|*[!0-9]*) return 0 ;; esac
  printf ' (%s message(s), %s roster record(s))' "$1" "$2"
}

cmd_unlock() {
  local background_confirmation="${AGMSG_UNLOCK_BACKGROUND_CONFIRMATION:-0}"
  unset AGMSG_UNLOCK_BACKGROUND_CONFIRMATION AGMSG_ESCROW_ENGINE_CONFIRMATION
  local team="" identity_file="" identity_stdin=0 confirm_digest="" bundle="" \
    authenticated_stdin=0 snapshots=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --snapshot) snapshots+=("${2:?--snapshot requires a value}"); shift 2 ;;
      --snapshot=*) snapshots+=("${1#--snapshot=}"); shift ;;
      --bundle) bundle="${2:?--bundle requires a value}"; shift 2 ;;
      --bundle=*) bundle="${1#--bundle=}"; shift ;;
      --authenticated-bundle-stdin) authenticated_stdin=1; shift ;;
      --identity) identity_file="${2:?--identity requires a value}"; shift 2 ;;
      --identity=*) identity_file="${1#--identity=}"; shift ;;
      --identity-stdin) identity_stdin=1; shift ;;
      --confirm-digest) confirm_digest="${2:?--confirm-digest requires a value}"; shift 2 ;;
      --confirm-digest=*) confirm_digest="${1#--confirm-digest=}"; shift ;;
      --*) echo "agmsg: unknown unlock option: $1" >&2; exit 1 ;;
      *) [ -z "$team" ] || { echo "agmsg: unlock accepts one team" >&2; exit 1; }
         team="$1"; shift ;;
    esac
  done
  : "${team:?Usage: remote.sh unlock <team> (--bundle <file> --confirm-digest <sha256> | --authenticated-bundle-stdin | --snapshot <file> (--identity <file>|--identity-stdin)) }"
  agmsg_validate_team_name "$team" || exit 1
  if [ "$authenticated_stdin" -eq 1 ]; then
    # This mode REPLACES the digest gate rather than relaxing it, so it cannot
    # sit alongside another input mode: two authorities disagreeing about which
    # bytes were authenticated is worse than either alone. Fail closed.
    if [ -n "$bundle" ] || [ -n "$confirm_digest" ] || [ "${#snapshots[@]}" -gt 0 ] ||
        [ -n "$identity_file" ] || [ "$identity_stdin" -eq 1 ]; then
      echo "agmsg: --authenticated-bundle-stdin replaces --bundle/--confirm-digest and cannot be combined with them, --snapshot, or --identity" >&2
      exit 1
    fi
  elif [ -n "$bundle" ]; then
    if [ "${#snapshots[@]}" -gt 0 ] || [ -n "$identity_file" ] || [ "$identity_stdin" -eq 1 ]; then
      echo "agmsg: --bundle cannot be combined with --snapshot or --identity" >&2
      exit 1
    fi
    [ -n "$confirm_digest" ] || {
      echo "agmsg: --bundle requires --confirm-digest <sha256> verified over a separate live channel" >&2
      exit 1
    }
  else
    [ "${#snapshots[@]}" -gt 0 ] || { echo "agmsg: --snapshot or --bundle is required" >&2; exit 1; }
    if { [ -n "$identity_file" ] && [ "$identity_stdin" -eq 1 ]; } ||
        { [ -z "$identity_file" ] && [ "$identity_stdin" -eq 0 ]; }; then
      echo "agmsg: unlock requires exactly one of --identity <file> or --identity-stdin" >&2
      exit 1
    fi
  fi

  local cfg binding_cipher metadata digest epoch_revision key_id recipient restart_flag=""
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team not found: $team" >&2; exit 1; }
  binding_cipher="$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')"
  # "Unknown" is a distinct answer from "not encrypted", and it has a distinct
  # remedy, so it gets its own message. Refusing with the plain-team wording
  # would send someone looking for a mistake they did not make: their team may
  # well be sealed — nobody has told this server which.
  if [ "$binding_cipher" = "unknown" ]; then
    cat >&2 <<EOF
agmsg: the encryption setting for '$team' is not known to the server, so this
machine cannot tell a sealed history from an empty one and will not guess.

The team was connected before that setting was carried. It is recorded the next
time the machine that already has '$team' sends to it — one ordinary message is
enough:

    send.sh $team <an-agent-there> <another-agent> "hello"

Then pull '$team' here again and run this unlock.
EOF
    exit 1
  fi
  [ "$binding_cipher" = "age-v1" ] || {
    echo "agmsg: team '$team' is not an encrypted pulled team awaiting unlock" >&2
    exit 1
  }
  local snapshot_args=() identity_args=() snapshot handoff_tmp="" handoff_metadata=""
  if [ "$authenticated_stdin" -eq 1 ]; then
    handoff_tmp="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-handoff.XXXXXX")"
    chmod 700 "$handoff_tmp"
    trap 'rm -r "${handoff_tmp:-}" 2>/dev/null || true' EXIT INT TERM HUP
    bundle="$handoff_tmp/authenticated.bundle"
    # Capture the caller's bytes ONCE, into a directory only this process can
    # reach. That is the whole reason this mode takes stdin and not a path: the
    # caller authenticated a specific sequence of bytes, and re-opening a path it
    # named would let anything with write access substitute different bytes
    # between that authentication and this import. A filename is not the bytes.
    # umask rather than a chmod afterwards: `cat >` creates the file with the
    # caller's umask, and a chmod on the next line leaves a window where the
    # secret is already on disk at whatever mode that was. Setting it in a
    # subshell around the redirection means the file is never briefly wider.
    ( umask 077; cat > "$bundle" )
    [ -s "$bundle" ] || {
      echo "agmsg: --authenticated-bundle-stdin received no bundle bytes on stdin" >&2
      exit 1
    }
  fi
  if [ -n "$bundle" ]; then
    if [ -z "$handoff_tmp" ]; then
      handoff_tmp="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-handoff.XXXXXX")"
      chmod 700 "$handoff_tmp"
      trap 'rm -r "${handoff_tmp:-}" 2>/dev/null || true' EXIT INT TERM HUP
    fi
    handoff_metadata="$(bash "$SCRIPT_DIR/remote-sync.sh" verify-age-handoff \
      --team "$team" --bundle "$bundle" --out-dir "$handoff_tmp")" || exit 1
    local snapshot_count identity_count index mapped_key mapped_path
    snapshot_count="$(_remote_json_array_length "$handoff_metadata" '$.snapshot_paths')"
    identity_count="$(_remote_json_array_length "$handoff_metadata" '$.identities')"
    index=0
    while [ "$index" -lt "$snapshot_count" ]; do
      snapshots+=("$(_remote_json_field "$handoff_metadata" "\$.snapshot_paths[$index]")")
      index=$((index + 1))
    done
    index=0
    while [ "$index" -lt "$identity_count" ]; do
      mapped_key="$(_remote_json_field "$handoff_metadata" "\$.identities[$index].key_id")"
      mapped_path="$(_remote_json_field "$handoff_metadata" "\$.identities[$index].path")"
      identity_args+=("$mapped_key=$mapped_path")
      index=$((index + 1))
    done
  fi
  for snapshot in "${snapshots[@]}"; do snapshot_args+=(--age-snapshot "$snapshot"); done
  metadata="$(bash "$SCRIPT_DIR/remote-sync.sh" verify-age-snapshot \
    --team "$team" "${snapshot_args[@]}")" || exit 1
  metadata="$(printf '%s\n' "$metadata" | grep '"age_snapshot_verified"' | tail -1)"
  [ -n "$metadata" ] || { echo "agmsg: snapshot verification produced no result" >&2; exit 1; }
  digest="$(_remote_json_field "$metadata" '$.snapshot_sha256')"
  epoch_revision="$(_remote_json_field "$metadata" '$.epoch_revision')"
  key_id="$(_remote_json_field "$metadata" '$.key_id')"
  recipient="$(_remote_json_field "$metadata" '$.recipient')"
  if [ "$background_confirmation" = 1 ] &&
      [ "$(_remote_json_field "$metadata" '$.key_material_changed')" = 0 ]; then
    restart_flag=--if-not-running
  fi
  echo "Snapshot SHA-256: $digest"
  echo "Snapshot key_id: $key_id"

  if [ -n "$bundle" ]; then
    local bundle_digest
    bundle_digest="$(_remote_json_field "$handoff_metadata" '$.snapshot_sha256')"
    [ "$bundle_digest" = "$digest" ] || {
      echo "agmsg: handoff bundle verification disagrees with the snapshot chain" >&2
      exit 1
    }
  fi

  # The live-channel comparison is the ordinary authority over "are these the
  # bytes the other side sent". --authenticated-bundle-stdin substitutes a
  # different authority for it — an authenticator the invoking program already
  # verified over exactly these bytes — so the two are alternatives, never a
  # sequence where one can be skipped. Every other path still goes through the
  # gate unchanged.
  if [ "$authenticated_stdin" -ne 1 ]; then
    if [ -z "$confirm_digest" ]; then
      if [ "$identity_stdin" -eq 1 ] && { [ ! -r /dev/tty ] || [ ! -w /dev/tty ]; }; then
        echo "agmsg: --identity-stdin without a terminal also requires --confirm-digest <sha256>" >&2
        exit 1
      fi
      _remote_prompt_read confirm_digest \
        "Type the snapshot SHA-256 you verified over a separate live channel: " || exit 1
    fi
    if [ "$confirm_digest" != "$digest" ]; then
      echo "agmsg: confirmed snapshot digest does not match; refusing to import trust or key material" >&2
      exit 1
    fi
  fi

  local identity_tmp="" derived_recipient identity_dest mapping mapping_key mapping_path
  if [ -n "$bundle" ]; then
    local configured_identity_args=() first_key_id
    first_key_id="$(_remote_json_field "$handoff_metadata" '$.first_key_id')"
    # A team that already has a key record (a repeat install, or one whose
    # current epoch has moved on) is not started again from the first epoch.
    local have_current
    have_current="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
    [ "$have_current" != "null" ] || have_current=""
    for mapping in "${identity_args[@]}"; do
      mapping_key="${mapping%%=*}"
      mapping_path="${mapping#*=}"
      grep '^AGE-SECRET-KEY-' "$mapping_path" |
        _remote_keyfile_put_team_key "$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')" "${AGMSG_UNLOCK_KEY_KIND:-}" "$mapping_key" || exit 1
      # The chain's first epoch starts the team's key record, as before. The
      # later ones are kept by one operation that verifies the bundle again.
      if [ "$mapping_key" = "$first_key_id" ] && [ -z "$have_current" ]; then
        grep '^AGE-SECRET-KEY-' "$mapping_path" |
          bash "$SCRIPT_DIR/key.sh" import "$team" --key-id "$mapping_key" \
            --identity-stdin || exit 1
      fi
      identity_dest="$CONNECTION_ROOT/run/remote-credentials/$team/keys/$mapping_key.key"
      configured_identity_args+=(--age-identity "$mapping_key=$identity_dest")
    done
    bash "$SCRIPT_DIR/remote-sync.sh" install-age-handoff-identities \
      --team "$team" --bundle "$bundle" || exit 1
  else
    identity_tmp="$(mktemp "${TMPDIR:-/tmp}/agmsg-unlock-identity.XXXXXX")"
    chmod 600 "$identity_tmp"
    trap 'rm -f "${identity_tmp:-}"; [ -z "${handoff_tmp:-}" ] || rm -r "$handoff_tmp" 2>/dev/null || true' EXIT INT TERM HUP
    if [ "$identity_stdin" -eq 1 ]; then
      cat > "$identity_tmp"
    else
      cat "$identity_file" > "$identity_tmp"
    fi
    derived_recipient="$(agmsg_age_keygen -y "$identity_tmp" 2>/dev/null)" || {
      echo "agmsg: handed identity is not a valid age identity" >&2
      exit 1
    }
    if [ "$derived_recipient" != "$recipient" ]; then
      echo "agmsg: handed identity does not match the authority-confirmed snapshot" >&2
      exit 1
    fi
    grep '^AGE-SECRET-KEY-' "$identity_tmp" |
      _remote_keyfile_put_team_key "$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')" "${AGMSG_UNLOCK_KEY_KIND:-}" "$key_id" || exit 1
    grep '^AGE-SECRET-KEY-' "$identity_tmp" |
      bash "$SCRIPT_DIR/key.sh" import "$team" --key-id "$key_id" \
        --identity-stdin || exit 1
    identity_dest="$CONNECTION_ROOT/run/remote-credentials/$team/keys/$key_id.key"
    configured_identity_args=(--age-identity "$key_id=$identity_dest")
    rm -f "$identity_tmp"
    identity_tmp=""
  fi

  local endpoint remote_team_id configure_out reprocess_out reprocess_result imported unlock_split blocking
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  configure_out="$(AGMSG_REMOTE_ENDPOINT="$endpoint" bash "$SCRIPT_DIR/remote-sync.sh" configure \
    --team "$team" \
    --team-id "$remote_team_id" \
    --minimum-security e2ee-required \
    --cipher age-v1 \
    "${snapshot_args[@]}" \
    --age-checkpoint "$epoch_revision:$digest" \
    --age-confirmation operator-live \
    "${configured_identity_args[@]}")" || exit 1
  [ -n "$configure_out" ] && printf '%s\n' "$configure_out"
  reprocess_out="$(bash "$SCRIPT_DIR/remote-sync.sh" reprocess --team "$team")" || exit 1
  reprocess_result="$(printf '%s\n' "$reprocess_out" |
    grep '"event":"reprocess.complete"' | tail -1)"
  [ -n "$reprocess_result" ] || {
    echo "agmsg: reprocess produced no completion result" >&2
    exit 1
  }
  imported="$(_remote_json_field "$reprocess_result" '$.imported_count')"
  unlock_split="$(_remote_unlock_split "$(_remote_json_field "$reprocess_result" '$.imported_messages')" "$(_remote_json_field "$reprocess_result" '$.imported_roster')")"
  blocking="$(_remote_json_field "$reprocess_result" '$.blocking_remaining')"
  if [ "$blocking" != "0" ]; then
    echo "agmsg: encrypted envelopes remain blocked after reprocessing; no sync engine was started" >&2
    exit 1
  fi

  # A team that syncs on demand runs no engine, so there is nothing to restart
  # and nothing to wait for: the key is installed and the next fetch reads with it.
  if [ "$(_remote_team_sync_mode "$team")" = fetch ]; then
    # `pull --sync fetch` on this team's own key could not read the roster or
    # this member's read position before the key existed (see the no-replay
    # fix in pullBootstrap): the key is installed now, so bring both in before
    # calling this unlock done. No older pages are replayed beyond this
    # member's own read position.
    local catch_up_out catch_up_err catch_up_status=0 catch_up_err_tmp catch_up_line
    catch_up_err_tmp="$(mktemp "${TMPDIR:-/tmp}/agmsg-unlock-catch-up-err.XXXXXX")"
    catch_up_out="$(bash "$SCRIPT_DIR/remote-sync.sh" unlock-catch-up --team "$team" \
      2>"$catch_up_err_tmp")" || catch_up_status=$?
    catch_up_err=""
    while IFS= read -r catch_up_line || [ -n "$catch_up_line" ]; do
      [ -z "$catch_up_line" ] || catch_up_err="$catch_up_line"
    done < "$catch_up_err_tmp"
    catch_up_err="${catch_up_err#agmsg: }"
    case "$catch_up_err" in *agsy_*) catch_up_err="${catch_up_err%%agsy_*}(address withheld)" ;; esac
    rm -f "$catch_up_err_tmp"
    if [ "$catch_up_status" -ne 0 ]; then
      echo "agmsg: the key was imported, but bringing in the roster and this member's read position failed: ${catch_up_err:-no error detail was reported}" >&2
      if _remote_set_catch_up_owed "$team" 1; then
        echo "agmsg: the next fetch, send, or inbox on '$team' retries it by itself; until it finishes, this machine cannot say there is nothing new" >&2
      else
        echo "agmsg: rerun 'bash $(agmsg_shq "$SCRIPT_DIR/remote-sync.sh") unlock-catch-up --team $(agmsg_shq "$team")' by hand once that is fixed -- it cannot be retried automatically without a place to record that it is owed" >&2
      fi
      exit 1
    fi
    _remote_set_catch_up_owed "$team" 0 || true
    [ -z "$catch_up_err" ] || printf '%s\n' "$catch_up_err" >&2
    [ -n "$catch_up_out" ] && printf '%s\n' "$catch_up_out"
    # Under agmsgd the supervisor waits on this team's missing key and tries again by its own timer
    # (minutes); the key is here now, so it is asked to try at once.
    # Only a team agmsgd has reported on is asked: a team it knows nothing about has nothing waiting,
    # and no engine is started by this request (the supervisor retries one on-demand round trip).
    if _remote_mode_is_agmsgd && [ -f "$CONNECTION_ROOT/run/sync-supervisor/$team.json" ]; then
      _remote_sync_view request-restart "$team" "$restart_flag" >/dev/null || echo "agmsg: the key is installed, but agmsgd could not be asked to retry at once; it uses the key at its next try." >&2
    fi
    echo "Unlocked '$team': imported $imported envelope(s)$unlock_split; this team syncs on demand, so no sync engine was started."
    echo "This team is now local and ready for normal use."
    [ -z "$handoff_tmp" ] || rm -r "$handoff_tmp"
    trap - EXIT INT TERM HUP
    return 0
  fi

  # The key is installed. Ask agmsgd to retry with it and make sure the daemon
  # runs, as connect and pull do. This command never starts an engine itself
  # or waits for agmsgd to act on the request.
  if _remote_mode_is_agmsgd; then
    _remote_sync_view request-restart "$team" "$restart_flag" || echo "agmsg: the key is installed, but the restart request for '$team' could not be recorded; agmsgd uses the key when it next starts the engine." >&2
    _remote_agmsgd_ensure_running "$team" quiet
    if [ -n "${_REMOTE_AGMSGD_NOT_STARTED:-}" ]; then
      echo "Unlocked '$team': imported $imported envelope(s)$unlock_split. It is not syncing yet: agmsgd could not be started (the reason is on stderr)."
    else
      echo "Unlocked '$team': imported $imported envelope(s)$unlock_split; agmsgd runs the sync engine for this team."
      echo "This team is now local and ready for normal use."
    fi
    [ -z "$handoff_tmp" ] || rm -r "$handoff_tmp"
    trap - EXIT INT TERM HUP
    return 0
  fi

  # The same no-op confirmation must leave standalone and user-unit engines
  # alone too. This existing status check verifies the live script/team argv,
  # through the pidfile or systemd's MainPID. An explicit import still restarts.
  # If a lexical path alias made that older reader say stale/unknown, the
  # shared Node verifier checks the candidate's canonical script path again.
  if [ "$restart_flag" = --if-not-running ]; then
    local current_state current_pid
    IFS=$'\t' read -r current_state current_pid < <(_remote_sync_engine_status "$team")
    if [ "$current_state" = running ] ||
        _remote_sync_view is-running "$team" "$current_pid" >/dev/null; then
      echo "Unlocked '$team': imported $imported envelope(s)$unlock_split; engine running (pid $current_pid)."
      echo "This team is now local and ready for normal use."
      [ -z "$handoff_tmp" ] || rm -r "$handoff_tmp"
      trap - EXIT INT TERM HUP
      return 0
    fi
  fi
  _remote_sync_engine_stop "$team" || {
    echo "agmsg: the previous sync engine did not stop; unlock cannot safely restart it" >&2
    exit 1
  }
  local engine_log="$CONNECTION_ROOT/run/remote-sync.$team.log" log_offset=1
  [ -f "$engine_log" ] &&
    log_offset=$(( $(wc -c < "$engine_log" | tr -d ' ') + 1 ))
  # A refusal leaves REMOTE_SYNC_ENGINE_PID empty, which the readiness check
  # below already treats as "did not become ready" and reports with unlock's own
  # message. Tolerated here only because that handler exists.
  #
  # Detection is the handler's; the EXPLANATION is the refusal's, and it is
  # already on stderr by the time this runs -- `|| true` discards the status,
  # not the output, so the operator sees both the cause and the outcome. That
  # only holds while the refusal is printed BEFORE the return: move it after and
  # the two causes collapse into one message, which is the failure this whole
  # change is about.
  _remote_sync_engine_start "$team" || true
  local pid="${REMOTE_SYNC_ENGINE_PID:-}" ready=0 attempts=0
  while [ "$attempts" -lt 50 ]; do
    if [ -z "$pid" ] || ! _agmsg_pid_alive_local "$pid"; then
      break
    fi
    if tail -c "+$log_offset" "$engine_log" 2>/dev/null |
        grep -q '"event":"capabilities"'; then
      ready=1
      break
    fi
    attempts=$((attempts + 1))
    sleep 0.1
  done
  local pidfile="$(_remote_sync_engine_pidfile "$team")" recorded_pid=""
  [ -f "$pidfile" ] && recorded_pid="$(cat "$pidfile" 2>/dev/null || true)"
  if [ "$ready" -ne 1 ] || [ "$recorded_pid" != "$pid" ] ||
      ! _agmsg_pid_alive_local "$pid"; then
    _remote_sync_engine_stop "$team"
    echo "agmsg: encrypted sync was configured, but the sync engine did not become ready" >&2
    exit 1
  fi
  echo "Unlocked '$team': imported $imported envelope(s)$unlock_split; engine running (pid $pid)."
  echo "This team is now local and ready for normal use."
  [ -z "$handoff_tmp" ] || rm -r "$handoff_tmp"
  trap - EXIT INT TERM HUP
}

# The remote-sync engine runs as a background daemon: one per connected team,
# polling to push new local messages and pull remote ones. Its lifecycle mirrors
# watch.sh's FORM without sharing its code (see the instance-id.sh source note):
# one pidfile per unit under the connection's run dir, SIGTERM to stop, and
# _agmsg_pid_alive_local to tell a live engine from a stale pidfile.
#
# LOCAL, and that is not a detail. Every pid checked in this file came from `$!`
# in this shell, or was read back from the pidfile this shell wrote it to — and
# a pidfile does not move a number into another pid space. Under Git Bash those
# are MSYS pids, which `tasklist` has no record of, so the non-local probe
# answers "dead" for an engine that is running: the field report in #652, where
# `ps -W` found the process, the pidfile held the same number, and status still
# said stale. The rule is in instance-id.sh and it is about WHERE THE PID WAS
# MINTED, not about whether it arrived through a file. This leaves the
# pidfile lifecycle in two places (here and watch.sh); factoring it into a shared
# lib is intentionally deferred, not overlooked.
_remote_sync_engine_pidfile() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.pid"; }
# Written by the engine after a cycle completes (#756). Derived here the same way
# the pidfile is, because it has the same lifetime and the same owner.
_remote_sync_engine_cycle_stamp() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.cycles.json"; }
# shellcheck source=scripts/lib/read-before-send.sh
. "$SCRIPT_DIR/lib/read-before-send.sh"

# Written by the engine when the server REFUSED, and removed by the engine on
# the next successful cycle (#773). Same directory, same derivation, same
# lifetime as the two above.
#
# The reason for its existence is that the reason was already on disk and
# unread: `event()` writes a `fatal` line into the run log with a timestamp,
# and nothing `status` opens has ever mentioned it. This is a place to read
# from, not a new place to write.
_remote_sync_engine_refusal() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.refusal.json"; }

# Rows the engine found it cannot send and left out of the push so the rest went
# through (run/remote-sync.<team>.skipped.json). Nothing is dropped: the engine
# offers them again and sends them once they can be sent.
_remote_sync_engine_skipped() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.skipped.json"; }
# A confirmation retry belongs to this live engine only; it expires five minutes
# after its scheduled retry. File existence is not proof that a key is absent.
_remote_escrow_pending_current() { # <team> <engine-state> <pid> <text|json>
  local team="$1" state="$2" pid="$3" mode="$4" file view="" rendered="" command=""
  file="$CONNECTION_ROOT/run/remote-sync.$team.escrow-pending.json"
  [ -f "$file" ] || return 0
  if [ "$state" = agmsgd ] || _remote_mode_is_agmsgd; then
    view="$(_remote_agmsgd_view "$team" json)"
  elif [ "$state" != running ]; then
    return 0
  fi
  rendered="$(PENDING_VIEW="$view" python3 - "$file" "$state" "$pid" "$mode" <<'PYREAD'
import datetime, json, os, re, sys
try:
    file, state, pid, mode = sys.argv[1:]
    view = json.loads(os.environ.get("PENDING_VIEW") or "null")
    if isinstance(view, dict):
        state, pid = view.get("engine_state"), view.get("engine_pid")
    if state != "running":
        sys.exit(0)
    pid = int(pid)
    if pid < 1:
        sys.exit(0)
    os.kill(pid, 0)
    with open(file) as source:
        fact = json.load(source)
    if fact.get("type") != "escrow_publish_pending" or type(fact.get("pid")) is not int or fact["pid"] != pid:
        sys.exit(0)
    at = datetime.datetime.fromisoformat(fact["at"].replace("Z", "+00:00"))
    retry = datetime.datetime.fromisoformat(fact["retry_at"].replace("Z", "+00:00"))
    now = datetime.datetime.now(datetime.timezone.utc)
    if at > now or retry < at or retry - at > datetime.timedelta(minutes=15) or now > retry + datetime.timedelta(minutes=5):
        sys.exit(0)
    safe = {"pid": pid, "at": at.isoformat().replace("+00:00", "Z"),
            "retry_at": retry.isoformat().replace("+00:00", "Z")}
    if type(fact.get("attempts")) is int and fact["attempts"] > 0:
        safe["attempts"] = fact["attempts"]
    if fact.get("reason") in ("could_not_start", "timed_out", "server_confirmation_failed", "confirmation_failed"):
        safe["reason"] = fact["reason"]
    if type(fact.get("http_status")) is int and 100 <= fact["http_status"] <= 599:
        safe["http_status"] = fact["http_status"]
    if isinstance(fact.get("error_code"), str) and re.fullmatch(r"[a-z0-9_-]{1,80}", fact["error_code"]):
        safe["error_code"] = fact["error_code"]
    if type(fact.get("exit_status")) is int:
        safe["exit_status"] = fact["exit_status"]
    print(pid)
    if mode == "json":
        print(json.dumps(safe))
    else:
        print("\t\tkey: could not confirm that the server has this machine's newest team key; trying again at " + retry.isoformat().replace("+00:00", "Z") + " (queued messages are kept)")
except (OSError, ValueError, TypeError, KeyError, AttributeError):
    pass
PYREAD
  )"
  [ -n "$rendered" ] || return 0
  pid="${rendered%%$'\n'*}"
  rendered="${rendered#*$'\n'}"
  # Supervisor freshness and kill -0 cannot distinguish a reused PID from
  # this install's engine. Use the lifecycle reader's canonical path/team
  # proof, only after a current pending fact exists. Failure hides the fact.
  command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  if agmsg_cmdline_names_path "$command" "$SCRIPT_DIR/internal/remote-sync.mjs" &&
     case "$command" in *" run --team $team") true ;; *) false ;; esac; then
    printf '%s\n' "$rendered"
  fi
  return 0
}

_remote_sync_engine_read_paused() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.read-paused.json"; }

# The refusal record, or nothing when a cycle has SINCE succeeded.
#
# THE READER DOES NOT TRUST THE DELETE. The engine removes this file after a
# successful cycle, and that removal is best-effort — an unwritable run
# directory, a permission change, a crash between the two writes. If the
# removal is the only thing standing between a reversed decision and the
# operator, then a failed removal reports a refusal that is no longer true,
# for ever, on every `status` (raised in review).
#
# So the file is not the answer; the file COMPARED TO THE LAST SUCCESSFUL
# CYCLE is. Deleting can fail. Comparing cannot. That makes this the stronger
# of the two guarantees — "it does not lie even when the delete failed" rather
# than "the delete is made certain" — and it is why the clear stays
# best-effort in the engine rather than growing a retry.
#
# The comparison is lexicographic on the two timestamps, which is exact
# because BOTH are written by the same engine in the same format (an ISO-8601
# UTC instant). It is not a general date comparison and must not be reused as
# one.
#
# With no cycle stamp there is nothing to compare against, and the refusal is
# reported: an engine that has refused and never succeeded is exactly the case
# the record exists for.
_remote_sync_engine_refusal_current() {
  local team="$1" file stamp last_cycle refused_at
  file="$(_remote_sync_engine_refusal "$team")"
  [ -f "$file" ] || return 0
  # Quiet on purpose: an unreadable record is ABSENT, and saying so on stderr
  # would put a parse error into the same stream a caller reads the JSON from
  # (measured — it turned the "unreadable reads as absent" case red).
  refused_at="$(_remote_read_config_field "$file" '$.at' 2>/dev/null)"
  [ -n "$refused_at" ] && [ "$refused_at" != "null" ] || return 0
  stamp="$(_remote_sync_engine_cycle_stamp "$team")"
  if [ -f "$stamp" ]; then
    last_cycle="$(_remote_read_config_field "$stamp" '$.last_success_at' 2>/dev/null)"
    if [ -n "$last_cycle" ] && [ "$last_cycle" != "null" ] && [[ "$last_cycle" > "$refused_at" ]]; then
      return 0
    fi
  fi
  cat "$file" 2>/dev/null || true
}

# The team's run log -- a mix of JSON `event()` lines and the plain stderr
# text scripts like sqlite-sync.sh write to the same fd (see the engine
# start's `>> "$logfile" 2>&1` redirection). Same directory, same derivation
# as the pidfile/cycle-stamp/refusal files above.
_remote_sync_engine_log() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.log"; }

# The `message` of the LAST `fatal` event since the CURRENT run started, or
# nothing. `event()` writes one `fatal` line whenever the engine's main loop
# throws uncaught (remote-sync.mjs's top-level catch) -- a LOCAL failure (e.g.
# a missing `age` binary) as much as a server-side one, unlike
# `_remote_sync_engine_refusal` above, which only ever holds a 4xx the server
# sent. `status` never surfaced this: an engine that died at its first push
# read as merely "stale", with the reason sitting unread in the log (#1487).
#
# Scoped to the current run, not the whole log: the log is append-only across
# restarts (`>> "$logfile"` at every start), so a run that failed once, was
# restarted, and has since stopped normally must not have that old fatal
# reported as why it is stopped NOW (review). `_remote_sync_engine_start_locked`
# writes an `engine.start` line as the very first thing every start does,
# before the engine process even exists -- NOT `capabilities`, which only
# appears once a run has reached the server and so never appears at all for a
# run killed before that (a SIGTERM during startup; review round 2). A
# `fatal` only counts while no LATER `engine.start` line has appeared since
# it; awk resets the captured fatal every time it passes one.
#
# Matching on the literal `"event":"fatal"`/`"event":"engine.start"`
# substrings is enough to tell these apart from the plain-text stderr lines
# also written to this fd (see `_remote_sync_engine_log` above) -- none of
# those ever contain either exact substring.
_remote_last_fatal_message() {
  local team="$1" log line escaped
  log="$(_remote_sync_engine_log "$team")"
  [ -f "$log" ] || return 0
  line="$(awk '
    /"event":"engine\.start"/ { fatal = "" }
    /"event":"fatal"/ { fatal = $0 }
    END { print fatal }
  ' "$log" 2>/dev/null)"
  [ -n "$line" ] || return 0
  escaped=$(printf '%s' "$line" | LC_ALL=C sed "s/'/''/g")
  # Folded to one line: the caller prints this as a single status row, and an
  # error message carrying a literal newline or other control character (a
  # stack-trace-shaped message, say) would otherwise break that (review,
  # #1487).
  _remote_sql "SELECT json_extract('$escaped', '\$.message');" 2>/dev/null \
    | tr '\n\r\t\v\f' '     '
}

# _remote_holds_current_key <team> -> 0 when this machine holds the identity
# for the team's CURRENT epoch, 1 otherwise.
#
# What this measures, exactly, because the difference matters to what gets
# printed: the identity file for the epoch named in the config is present, and
# the recipient derived from it equals the recipient the config records for
# that epoch. That is "the key this team's current messages are sealed to is
# here and is the right one".
#
# It is NOT "every pulled message opens". A team that has rotated has older
# envelopes sealed to earlier keys, and this says nothing about those. The
# wording at the call site is held to that same line -- a check that proves
# one thing must not be reported as the other.
#
# No age binary, or a file that does not yield a recipient, answers 1: a
# machine that cannot derive the key cannot read with it either, and guessing
# in the optimistic direction is how "connected" came to mean "running
# nothing".
_remote_holds_current_key() {
  local team="$1" cfg="$2" key_id recipient identity derived
  key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
  recipient="$(_remote_read_config_field "$cfg" '$.remote_key.current.recipient')"
  case "$key_id" in ''|null) return 1 ;; esac
  case "$recipient" in ''|null) return 1 ;; esac
  identity="$CONNECTION_ROOT/run/remote-credentials/$team/keys/$key_id.key"
  [ -r "$identity" ] || return 1
  derived="$(agmsg_age_keygen -y "$identity" 2>/dev/null)" || return 1
  [ -n "$derived" ] && [ "$derived" = "$recipient" ]
}

# _remote_catch_up_owed_file <team> -> the marker for "unlock installed this
# team's key, but could not yet bring the roster and this member's read
# position in". Written by `unlock` on a failed `unlock-catch-up`; read and
# retried by the next `fetch` on this team (and anything that calls it:
# `send`'s round trip, `entry.sh`'s look, `inbox.sh` when it fetches first) so
# the gap closes by itself instead of needing a second manual command. While
# it is there, the key stays installed and nothing that already worked stops
# -- only the "there is nothing new" claim is withheld, because it is not
# known yet.
_remote_catch_up_owed_file() {
  printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.catch-up-owed"
}

# _remote_set_catch_up_owed <team> <0|1>
#
# Returns 1, with a stated reason on stderr, when the write/delete itself
# failed -- a caller promising "the next fetch retries it by itself" on a
# marker that was never actually written would be making that promise false
# (#2350 review): a later fetch has no marker to read and would go on to
# claim "nothing queued" without ever having retried the real gap. Equally,
# a marker that fails to clear on success must be said, not swallowed --
# left unreported, every later fetch keeps re-running a catch-up that
# already finished, for no visible reason.
_remote_set_catch_up_owed() {
  local file; file="$(_remote_catch_up_owed_file "$1")"
  if [ "$2" -eq 1 ]; then
    mkdir -p "$(dirname "$file")" 2>/dev/null
    if ! : > "$file" 2>/dev/null; then
      echo "agmsg: could not record that team '$1's catch-up is still owed ($file is not writable); automatic retry on the next fetch cannot be promised" >&2
      return 1
    fi
  else
    if ! rm -f "$file" 2>/dev/null; then
      echo "agmsg: could not clear team '$1's catch-up-owed marker ($file); later fetches may keep retrying a catch-up that already finished" >&2
      return 1
    fi
  fi
  return 0
}

_remote_catch_up_owed() { [ -e "$(_remote_catch_up_owed_file "$1")" ]; }

# Why a start failure has to be spoken here rather than left to the caller.
#
# This function used to end in `disown … || true`, so it always returned 0, and
# every caller was written around that. `cmd_sync_start` called it as
# `if ! _remote_sync_engine_start …`, where `set -e` is suspended — so a failed
# `echo > "$pidfile"` two lines from the end was stepped over, the function
# reported success, and the command died further down at `cat "$pidfile"` having
# printed nothing of its own. The others did not look at the return value at
# all. Measured with the run dir made unwritable: the caller saw success, then
# exit 1, silent.
#
# Five callers now, and they are deliberately not uniform — the rule is whether
# the engine is what the command was FOR:
#
#   cmd_sync_start    `if ! …`     the engine is the purpose; the command fails
#   cmd_unlock        `|| true`    same, but its own readiness handler converts
#                                  the empty pid into unlock's failure, and the
#                                  refusal is already on stderr by then
#   cmd_pull          capture      purpose already served; reports
#   cmd_connect       capture      purpose already served; reports
#   cmd_set_endpoint  capture      purpose already served; reports
#
# Derive the set before trusting it: `grep -n '_remote_sync_engine_start "'`.
# set-endpoint arrived while this change was in review, as a bare call, and the
# rebase that brought it did not conflict.
#
# The tolerant `mkdir … || true` was half of it. Tolerating the directory and
# then writing into it unguarded moves the failure to a line that cannot
# explain itself. Both halves are checked below, and the writability of the
# pidfile is proven BEFORE the engine is spawned — a spawn whose pidfile cannot
# be written produces an engine no `status` can see and no `stop` can reach.
_remote_sync_engine_start_refused() {
  local team="$1" path="$2" why="$3"
  {
    echo "agmsg: could not start the sync engine for '$team': $why"
    echo "  $path"
    echo "  Nothing is syncing for this team: messages written here will not"
    echo "  reach the server, and new ones will not arrive, until an engine runs."
    echo "  If this machine sandboxes the agent (Codex does), that directory has"
    echo "  to be writable by it. Then run:"
    echo "    remote.sh sync start $(agmsg_shq "$team")"
  } >&2
}

# The paths of the CA files this shell trusts, recorded per team (the PATH only, never
# the file) so an engine agmsgd starts later gets them: agmsgd's own environment is
# not the shell that ran `connect`. curl and Node name the file through two variables;
# NODE_EXTRA_CA_CERTS wins for Node, CURL_CA_BUNDLE is the fallback (#744). A native
# absolute path is recorded as it is (/x/y, C:\x\y, C:/x/y, \\host\share\y); the value goes
# through a JSON encoder, so a backslash or quote cannot corrupt the record. A relative
# path or one with a control character is not recorded, and that is said.
_remote_ca_path_ok() {
  case "$1" in
    /*|[A-Za-z]:[\\/]*|'\\'*) ;;
    *) return 1 ;;
  esac
  # Control characters only (bytes below 0x20 and 0x7f); a non-ASCII byte is part of a native path.
  # A shell pattern, so no process is started for it.
  local LC_ALL=C
  case "$1" in *[[:cntrl:]]*) return 1 ;; esac
  return 0
}

_remote_record_ca_paths() {
  local team="$1" curl_ca="${CURL_CA_BUNDLE:-}" node_ca="${NODE_EXTRA_CA_CERTS:-}" file
  [ -n "$node_ca" ] || node_ca="$curl_ca"
  [ -n "$curl_ca$node_ca" ] || return 0
  file="$CONNECTION_ROOT/run/remote-sync.$team.ca.json"
  if [ -n "$curl_ca" ] && ! _remote_ca_path_ok "$curl_ca"; then
    echo "agmsg: CURL_CA_BUNDLE is not an absolute path (or has a control character), so it is not recorded for the engine agmsgd starts" >&2
    curl_ca=""
  fi
  if [ -n "$node_ca" ] && ! _remote_ca_path_ok "$node_ca"; then
    echo "agmsg: NODE_EXTRA_CA_CERTS is not an absolute path (or has a control character), so it is not recorded for the engine agmsgd starts" >&2
    node_ca=""
  fi
  [ -n "$curl_ca$node_ca" ] || return 0
  mkdir -p "$CONNECTION_ROOT/run" 2>/dev/null || return 0
  ( umask 077; CA_CURL="$curl_ca" CA_NODE="$node_ca" python3 -c 'import json,os; print(json.dumps({"curl_ca_bundle": os.environ["CA_CURL"], "node_extra_ca_certs": os.environ["CA_NODE"]}))' > "$file.$$" ) 2>/dev/null &&
    mv -f "$file.$$" "$file" 2>/dev/null || { rm -f "$file.$$" 2>/dev/null; echo "agmsg: could not record the CA file paths for the engine agmsgd starts" >&2; }
  return 0
}

# Under agmsgd mode the engine is agmsgd's, so a connect, pull or unlock that brings a team here
# makes sure agmsgd runs, the way an earlier agmsg started the engine itself: a fresh install that
# pulls a team then syncs it without one more command. Started once, as `agmsg daemon start` does;
# keeping it across a restart stays `agmsg daemon enable` (said once, when it was not running).
# AGMSG_TEST_DAEMON_HEALTH (and AGMSG_TEST_DAEMON_START=ok|fail, AGMSG_TEST_DAEMON_START_ERROR) exist only so tests need no daemon; not user settings.
# A second argument "quiet" leaves out the line for an agmsgd that is already running (reapprove:
# its set-endpoint step may have said it already, and the approval line says what happened).
_remote_agmsgd_ensure_running() {
  local team="$1" quiet="${2:-}" health="${AGMSG_TEST_DAEMON_HEALTH:-}"
  if [ -z "$health" ]; then
    # shellcheck source=lib/daemon-state.sh
    . "$SCRIPT_DIR/lib/daemon-state.sh"
    agmsg_daemon_read_state
    health="${AGMSGD_HEALTH:-unknown}"
  fi
  if [ "$health" = ready ]; then
    [ "$quiet" = quiet ] || echo "agmsg: sync mode is agmsgd, so agmsgd runs the engine for '$team'; nothing was started here." >&2
    return 0
  fi
  local started=0 start_error=""
  if [ -n "${AGMSG_TEST_DAEMON_HEALTH:-}" ]; then
    [ "${AGMSG_TEST_DAEMON_START:-ok}" = ok ] && started=1
    start_error="${AGMSG_TEST_DAEMON_START_ERROR:-}"
  elif start_error="$(bash "$SCRIPT_DIR/agmsg" daemon start 2>&1 >/dev/null)"; then
    started=1
  fi
  if [ "$started" -eq 1 ]; then
    echo "agmsg: agmsgd was not running; it is started now and runs the engine for '$team'. To keep it running after a restart: agmsg daemon enable" >&2
  else
    # Read by connect and pull, so their summary line does not go on to say an
    # engine start was requested right after this said nothing is syncing.
    # The return stays 0: callers that stop on a failed engine start (unlock)
    # keep their behaviour.
    _REMOTE_AGMSGD_NOT_STARTED=1
    echo "agmsg: sync mode is agmsgd, but agmsgd is not running and could not be started, so '$team' is not syncing. Start it: agmsg daemon start (or run the engine without it: remote.sh sync mode standalone)" >&2
    # Why it could not start, in agmsgd's own words: an old Node names the
    # version it needs there. Without this line the reason only appeared when
    # the user ran `agmsg daemon start` by hand.
    [ -z "$start_error" ] || printf '%s\n' "$start_error" | head -n 1 | sed 's/^/  why: /' >&2
  fi
  return 0
}

_remote_sync_engine_start() {
  local team="$1"
  # A fetch team has no resident engine. Callers say so in their own summary.
  [ "$(_remote_team_sync_mode "$team")" = fetch ] && return 0
  # The CA paths are recorded for the engine agmsgd starts; standalone (and the 1.9 path agmsgd
  # being turned off takes) starts the engine from this shell, which needs no record.
  if _remote_mode_is_agmsgd && [ -z "${_REMOTE_START_HERE:-}" ]; then
    _remote_record_ca_paths "$team"
    _remote_agmsgd_ensure_running "$team"
    return 0
  fi
  # Skipped only when THIS PROCESS took the lock on the way in, proved by a flag
  # a caller sets after its own successful acquire -- not by `AGMSG_HELD_LOCKS`.
  # That variable is seeded from the environment (registry-lock.sh:27), so
  # anything upstream can export it and be believed, and a substring test over it
  # would additionally let one team's lock path vouch for another's when one name
  # is a prefix of the other. Ownership has to be something this process did, not
  # something it was told.
  # `agmsg_lock_acquire` installs its own EXIT/INT/TERM traps, and its comment
  # says so: "no current registry writer sets its own trap; a future caller that
  # does must chain these in." Acquiring here made that false. `cmd_unlock` sets
  # an EXIT trap to remove the handoff temp directory, and this acquire replaced
  # it -- the directory survived every unlock that reached an engine start, which
  # is how the suite caught it: an unrelated test asserts no such directory is
  # left anywhere in $TMPDIR.
  #
  # So the caller's trap is saved before the acquire and restored after the
  # release, and the window between them is exactly the critical section the
  # library's own traps are there to protect.
  local lock_taken=0 saved_traps=""
  if [ "${_REMOTE_ENGINE_CALLER_HOLDS_LOCK:-0}" != "1" ] && [ -d "$TEAMS_DIR/$team" ]; then
    # All THREE that the acquire overwrites, not just EXIT. `cmd_unlock` sets
    # its cleanup on EXIT INT TERM HUP; restoring EXIT alone leaves the
    # library's `agmsg_lock_release; exit 130` on INT and its TERM twin in
    # place, so a Ctrl-C during an unlock would exit without removing the
    # handoff directory -- the same leak this chaining was added to stop, on the
    # paths nobody presses on a good day. (HUP is not touched by the acquire, so
    # the caller's HUP handler survives on its own.)
    saved_traps="$(trap -p EXIT INT TERM)"
    if agmsg_lock_acquire "$TEAMS_DIR/$team"; then
      lock_taken=1
    else
      # The acquire has already said why on stderr. A start that cannot
      # serialise itself is refused rather than run unserialised: the failure
      # this covers is two live engines, and "probably alone" is not a property
      # anything downstream can check.
      _remote_sync_engine_start_refused "$team" "$TEAMS_DIR/$team" \
        "its team lock could not be acquired, so a second engine could start alongside this one"
      return 1
    fi
  fi

  # The lock is released on EVERY exit, so the work is a separate function and
  # this one is the only place that unlocks. Written inline it would need the
  # release repeated at six returns and the success path; one of those is how
  # a lock gets held for the life of a shell.
  local rc=0
  _remote_sync_engine_start_locked "$@" || rc=$?
  # `if`, not `[ ] && release`: under `set -e` an AND-OR list whose first half
  # is false makes the list false, and the list is a command like any other.
  # Releases the ONE lock this function took. `agmsg_lock_release` drops every
  # lock the process holds, and the library's contract is that a caller may hold
  # several: releasing all of them here would take locks away from an operation
  # that is still using them.
  if [ "$lock_taken" -eq 1 ]; then
    agmsg_lock_release_one "$TEAMS_DIR/$team"
    # Put back whatever the caller had, including "nothing": leaving the
    # library's `agmsg_lock_release` on EXIT would also make a later exit drop
    # locks this function never took.
    # Clear all three first, then replay whatever the caller had. `trap -p`
    # prints nothing for a signal with no handler, so replaying alone would
    # leave the library's handler on any signal the caller had not set.
    trap - EXIT INT TERM
    if [ -n "$saved_traps" ]; then eval "$saved_traps"; fi
  fi
  return "$rc"
}

# Starts a command detached from THIS shell's session, so a command that
# itself runs inside another process's whole process group (a Codex shell
# command, for one -- #1941) does not take the engine down with it when that
# group is reaped at the command's end. `nohup ... & disown` alone keeps the
# engine alive across a hangup but leaves it in the caller's process group,
# which is a different thing: the group itself can still be killed as a
# unit, engine included, with no SIGHUP involved at all.
#
# setsid (Linux, most Unix) makes the given command its own session leader
# WITHOUT forking -- by default it execs in place, so the pid setsid starts
# with is the pid the final command keeps; $! read right after this returns
# still names the engine itself, not a wrapper around it. macOS ships no
# setsid binary; `perl -MPOSIX` does the identical thing (POSIX::setsid()
# then exec, which replaces the process image in place, same pid) and perl
# is standard on macOS. Git Bash on Windows reliably ships neither, so when
# both are absent this falls back to the exact prior nohup-only start --
# no new stop or refusal behavior for that case; that would need its own
# decision, not a side effect of this fix.
#
# $1 is the logfile both stdout and stderr are appended to; the rest is the
# command to run. fds 3 and 4 are closed explicitly in every branch for the
# same reason the plain nohup call already closed them: under bats, fd 3 is
# the TAP pipe, and a daemon inheriting it keeps the whole test file open
# until the CI timeout.
_remote_sync_engine_spawn() {   # <logfile> <cmd...>
  local logfile="$1"; shift
  if command -v setsid >/dev/null 2>&1; then
    setsid "$@" >> "$logfile" 2>&1 3>&- 4>&- &
  elif command -v perl >/dev/null 2>&1; then
    perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' -- "$@" >> "$logfile" 2>&1 3>&- 4>&- &
  else
    nohup "$@" >> "$logfile" 2>&1 3>&- 4>&- &
  fi
}

_remote_sync_engine_start_locked() {
  local team="$1" startup_nonce="${2:-}" pidfile logfile old_pid old_state rundir
  # The mode is asked again here, inside the lock: a switch to fetch that landed
  # since the caller looked has the last word, and no engine starts for the team.
  [ "$(_remote_team_sync_mode "$team")" = fetch ] && return 0
  pidfile="$(_remote_sync_engine_pidfile "$team")"
  logfile="$CONNECTION_ROOT/run/remote-sync.$team.log"
  rundir="$CONNECTION_ROOT/run"

  # One engine per team, enforced where the invariant lives rather than at each
  # caller. Everything from here to the pidfile write is check-then-act -- read
  # the old pid, decide it is ours, kill it, truncate, spawn, record -- and two
  # callers inside that window both spawn. The pidfile then names the second,
  # and the FIRST is invisible to `status` and unreachable by `stop`: the orphan
  # state this file guards against elsewhere, produced by the guard's own gap.
  #
  # Of the five callers, only `sync start` held the lock across its spawn.
  # `pull`, `connect`, `unlock` and `set-endpoint` did not -- pull releases at
  # line 934 and spawns at 998, and the other three never take it at all (#762).
  #
  # Taken here, so a caller cannot forget, and skipped when this process already
  # holds it: the lock is a mkdir and is NOT reentrant, so acquiring it under
  # `sync start` would spin until its own timeout and then refuse to start an
  # engine because of a lock it is holding itself.
  # Cleared first: this is a global, and the early returns below happen before
  # any spawn. Left alone, a caller that reads it after a refusal would get the
  # pid of whatever this function started the previous time it was called.
  REMOTE_SYNC_ENGINE_PID=""
  if ! mkdir -p "$rundir" 2>/dev/null; then
    _remote_sync_engine_start_refused "$team" "$rundir" \
      "its run directory could not be created"
    return 1
  fi
  # The cycle record has to be clearable before anything is signalled.
  #
  # A start that will refuse must refuse while it is still free: past this point
  # the previous engine is killed, and a refusal after that has taken down a
  # working engine for a bookkeeping reason. So the pathological shapes are
  # rejected here, where the cost of being wrong is a message.
  #
  # "Clearable" means absent or a plain file. Anything else is refused rather
  # than removed: a directory cannot be removed by `rm -f` at all, and a symlink
  # is worse than unremovable -- the engine writes THROUGH it, so a link left in
  # place turns this record into a write to wherever it points. `-L` is tested
  # before `-e` because `-e` follows the link and calls a dangling one absent,
  # which would let exactly that case past (#756).
  local cycle_stamp
  cycle_stamp="$(_remote_sync_engine_cycle_stamp "$team")"
  if [ -L "$cycle_stamp" ] || { [ -e "$cycle_stamp" ] && [ ! -f "$cycle_stamp" ]; }; then
    _remote_sync_engine_start_refused "$team" "$cycle_stamp" \
      "the previous engine's cycle record is not a plain file, so it cannot be cleared and its successes would be read as this engine's"
    return 1
  fi
  # Stop only an engine whose argv proves that it owns this team. A stale
  # pidfile may point at a recycled, unrelated process and must never authorize
  # signalling that process.
  IFS=$'\t' read -r old_state old_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  if [ "$old_state" = "running" ]; then
    kill "$old_pid" 2>/dev/null || true
  fi
  # The cycle record belongs to the engine that made it, and this is where a new
  # one begins. Clearing it on STOP is not enough: an engine that crashes, is
  # killed, or leaves a stale pidfile never runs that path, so its record would
  # still be on disk when the replacement starts -- and `status` would attribute
  # a predecessor's success to an engine that has not completed a cycle yet.
  #
  # The shape was accepted before anything was signalled; the removal happens
  # HERE, after the old engine is dead, because an engine that is still alive can
  # write the record again between the clear and its own exit.
  #
  # Still checked, and the check is absence rather than rm's exit code: `rm -f`
  # reports success for a file that was not there (which is fine) and failure for
  # one it cannot remove -- e.g. under a parent that turned unwritable since the
  # precondition. Absence is tested lexically, `! -e` AND `! -L`, because `-e`
  # follows a symlink and calls a dangling one absent.
  #
  # It runs before the pidfile is truncated, so a refusal leaves no ownership
  # claim behind: an engine that will not start must not look like one that owns
  # this team (#756).
  rm -f "$cycle_stamp" 2>/dev/null || true
  if [ -e "$cycle_stamp" ] || [ -L "$cycle_stamp" ]; then
    _remote_sync_engine_start_refused "$team" "$cycle_stamp" \
      "the previous engine's cycle record could not be removed, and starting now would report its successes as this engine's"
    return 1
  fi
  # Writability proven before the spawn -- but AFTER the block above, not before
  # it. Truncating the pidfile first destroys the pid that _remote_sync_engine_status
  # reads to decide whether an old engine owns this team, so the old one is never
  # signalled and survives the restart: the orphan this guard exists to prevent,
  # manufactured by the guard. Caught by test_remote.bats "remote unlock … resumes
  # age-v1 sync"; by this point the previous engine has already been identified
  # and killed, so the truncation costs nothing.
  if ! : > "$pidfile" 2>/dev/null; then
    _remote_sync_engine_start_refused "$team" "$pidfile" \
      "its pidfile could not be written"
    return 1
  fi
  # An unconditional start marker, written by THIS process before the engine
  # exists at all -- unlike `capabilities`, which only appears once the engine
  # has reached the server, and so never appears at all for a run killed
  # before that (a SIGTERM during startup, review round on #1487).
  # `_remote_last_fatal_message` scopes a fatal to the run that logged it by
  # this line, not by `capabilities`, precisely so every run has a boundary to
  # scope to, whatever happens to it after this line is written.
  #
  # Checked, not fired-and-forgotten: the caller is `_remote_sync_engine_start`
  # via `_remote_sync_engine_start_locked "$@" || rc=$?`, which suspends `set
  # -e` for this whole function, so a failed write here would otherwise go
  # unnoticed and this proceeds to spawn the engine with no marker at all --
  # exactly the unguarded gap this line exists to close (review round 3).
  if ! printf '{"at":"%s","event":"engine.start","startup_nonce":"%s"}\n' \
      "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$startup_nonce" >> "$logfile"; then
    _remote_sync_engine_start_refused "$team" "$logfile" \
      "its start marker could not be written"
    return 1
  fi
  # Detached (own session when setsid/perl are available -- see
  # _remote_sync_engine_spawn above, #1941) so the engine outlives both a
  # hangup and the process group of whatever command started it;
  # remote-sync.sh execs node, so $! stays the engine's own pid and is
  # exactly what _remote_sync_engine_stop signals.
  AGMSG_SYNC_START_NONCE="$startup_nonce" \
    _remote_sync_engine_spawn "$logfile" bash "$SCRIPT_DIR/remote-sync.sh" run --team "$team"
  REMOTE_SYNC_ENGINE_PID=$!
  if ! echo "$REMOTE_SYNC_ENGINE_PID" > "$pidfile" 2>/dev/null; then
    # The engine is already running at this point. Leaving it without a pidfile
    # is the orphan state: invisible to status, and _remote_sync_engine_stop
    # returns 0 without looking for it. Take it back down rather than create one.
    kill "$REMOTE_SYNC_ENGINE_PID" 2>/dev/null || true
    REMOTE_SYNC_ENGINE_PID=""
    _remote_sync_engine_start_refused "$team" "$pidfile" \
      "its pidfile could not be written, so the engine was stopped again"
    return 1
  fi
  disown 2>/dev/null || true
}

_remote_sync_engine_stop() {
  local team="$1" pidfile pid state
  pidfile="$(_remote_sync_engine_pidfile "$team")"
  [ -f "$pidfile" ] || return 0
  IFS=$'\t' read -r state pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  if [ "$state" = "running" ]; then
    if ! _remote_sync_engine_reap_owned "$team" "$pid"; then
      echo "agmsg: sync engine pid $pid did not stop" >&2
      return 1
    fi
  fi
  rm -f "$pidfile"
  # The cycle record goes with the engine that made it. Left behind, the NEXT
  # engine's first `status` would report a predecessor's success as its own --
  # which is the exact claim this record was added to stop anyone making (#756).
  #
  # Quiet, and NOT this function's exit status. Written as a bare `rm -f` it was
  # both: an unclearable record made a successful stop report failure, and
  # set-endpoint then refused to move an endpoint over a piece of bookkeeping,
  # after the engine it was protecting had already been stopped. This function
  # promises one thing -- the engine is not running -- and that promise was kept
  # in every case where this line spoke. The start path is where an unclearable
  # record has to block, because that is where a stale one could be misread.
  rm -f "$(_remote_sync_engine_cycle_stamp "$team")" 2>/dev/null || true
}

# Return the systemd user-unit state as "state<TAB>pid".
#
# A unit that is not installed is not a systemd-managed team here, so callers
# retain the pidfile behavior. An existing unit is different: an active unit
# whose MainPID cannot be authenticated is UNKNOWN and must not be shadowed by
# a new unmanaged engine. The command can be replaced in tests; no host
# systemd query is needed there.
_remote_systemd_engine_status() {
  local team="$1" unit show load active sub pid command systemctl_bin
  unit="agmsg-remote-sync-$team.service"
  systemctl_bin="${AGMSG_SYSTEMCTL:-systemctl}"
  command -v "$systemctl_bin" >/dev/null 2>&1 || { printf 'unavailable\t\n'; return; }
  show="$($systemctl_bin --user show "$unit" -p LoadState -p ActiveState -p SubState -p MainPID 2>/dev/null)" || {
    printf 'absent\t\n'
    return
  }
  load="$(printf '%s\n' "$show" | sed -n 's/^LoadState=//p')"
  active="$(printf '%s\n' "$show" | sed -n 's/^ActiveState=//p')"
  sub="$(printf '%s\n' "$show" | sed -n 's/^SubState=//p')"
  pid="$(printf '%s\n' "$show" | sed -n 's/^MainPID=//p')"
  [ "$load" = "not-found" ] && { printf 'absent\t\n'; return; }
  case "$active:$sub" in
    active:running)
      if _agmsg_pid_valid "$pid" && _agmsg_pid_alive_local "$pid"; then
        command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
        if agmsg_cmdline_names_path "$command" "$SCRIPT_DIR/internal/remote-sync.mjs" &&
           case "$command" in *" run --team $team") true ;; *) false ;; esac; then
          printf 'running\t%s\n' "$pid"
        else
          printf 'unknown\t%s\n' "$pid"
        fi
      else
        printf 'unknown\t%s\n' "$pid"
      fi
      ;;
    active:starting|active:reloading|active:auto-restart|activating:*|deactivating:*)
      printf 'starting\t%s\n' "$pid"
      ;;
    inactive:*|failed:*)
      printf 'inactive\t%s\n' "$pid"
      ;;
    *)
      printf 'unknown\t%s\n' "$pid"
      ;;
  esac
}

# Print "<state>\t<pid>", where pid is empty when no valid pid is available.
# A live PID is not enough: PID reuse can make an unrelated process pass
# kill -0, so running requires the exact engine script/team suffix in argv.
# The optional --pidfile-only mode is internal: lifecycle operations use it
# when they must inspect only the unmanaged engine represented by this
# command's pidfile. Human/JSON status and sync-start admission deliberately
# omit it so an exported environment value cannot hide a systemd-owned engine.
_remote_sync_engine_status() {
  local team="$1" mode="${2:-}" pidfile pid command expected systemd_state systemd_pid
  case "$mode" in
    ""|--pidfile-only) ;;
    *)
      echo "agmsg: internal error: unknown sync engine status mode '$mode'" >&2
      return 2
      ;;
  esac
  REMOTE_SYNC_ENGINE_SUPERVISOR=""
  REMOTE_SYNC_ENGINE_SUPERVISOR_PID=""
  if [ "$mode" != --pidfile-only ]; then
    IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
  else
    systemd_state=absent
  fi
  case "$systemd_state" in
    running|starting|inactive|unknown)
      REMOTE_SYNC_ENGINE_SUPERVISOR="systemd"
      REMOTE_SYNC_ENGINE_SUPERVISOR_PID="$systemd_pid"
      printf '%s\t%s\n' "$systemd_state" "$systemd_pid"
      return
      ;;
  esac
  pidfile="$(_remote_sync_engine_pidfile "$team")"
  if [ ! -f "$pidfile" ]; then
    printf 'stopped\t\n'
    return
  fi
  pid="$(cat "$pidfile" 2>/dev/null || true)"
  if ! [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]]; then
    printf 'stale\t\n'
    return
  fi
  if ! _agmsg_pid_alive_local "$pid"; then
    printf 'stale\t%s\n' "$pid"
    return
  fi
  command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  # Two conditions where there was one suffix match, and neither one is written
  # in a path alphabet: the cmdline has to NAME the engine script -- asked
  # through the comparator, which knows the OS may spell that path its own way
  # (#652) -- and it has to END with this team's arguments, which is what kept
  # another team's engine from answering for this one.
  if agmsg_cmdline_names_path "$command" "$SCRIPT_DIR/internal/remote-sync.mjs" &&
     case "$command" in *" run --team $team") true ;; *) false ;; esac; then
    printf 'running\t%s\n' "$pid"
  else
    printf 'stale\t%s\n' "$pid"
  fi
}

# The live engine named in the team's lifetime lock when it has no pidfile of ours (started by a
# cron line or a unit that writes none). Prints its pid only when the process is this install's
# engine for this team ("engine <pid> <token>"); a live pid it cannot identify as that is "unknown <pid>";
# nothing when the lock is absent or its process is gone.
_remote_lock_engine_pid() {
  local team="$1" file pid token command
  file="$CONNECTION_ROOT/run/remote-sync.$team.lifetime"
  [ -f "$file" ] || return 0
  pid="$(_remote_read_config_field "$file" '$.pid' 2>/dev/null)"
  token="$(_remote_read_config_field "$file" '$.token' 2>/dev/null)"
  [[ "$pid" =~ ^[1-9][0-9]{0,9}$ ]] || return 0
  _agmsg_pid_alive_local "$pid" || return 0
  command="$(compat_get_cmdline "$pid" 2>/dev/null || true)"
  if agmsg_cmdline_names_path "$command" "$SCRIPT_DIR/internal/remote-sync.mjs" &&
     case "$command" in *" run --team $team") true ;; *) false ;; esac; then
    printf 'engine %s %s' "$pid" "$token"
  else
    printf 'unknown %s' "$pid"
  fi
}

# Ends the engine the lifetime lock names, like _remote_sync_engine_reap_owned does for the pidfile's:
# before each signal the lock is read again, and the signal goes out only while it still names the
# same pid and token and that pid is still this install's engine for the team. A pid that is gone
# is done; one that is alive but no longer confirmed gets nothing more (returns 1).
_remote_lock_engine_reap() {
  local team="$1" owned="$2" token="$3" signal attempts now
  for signal in TERM KILL; do
    _agmsg_pid_alive_local "$owned" || return 0
    now="$(_remote_lock_engine_pid "$team")"
    [ "$now" = "engine $owned $token" ] || return 1
    kill "-$signal" "$owned" 2>/dev/null || true
    attempts=0
    while [ "$attempts" -lt 100 ]; do
      _agmsg_pid_alive_local "$owned" || return 0
      attempts=$((attempts + 1))
      sleep 0.05
    done
  done
  ! _agmsg_pid_alive_local "$owned"
}

_remote_sync_engine_reap_owned() {
  local team="$1" owned_pid="$2" state pid signal attempts
  for signal in TERM KILL; do
    IFS=$'\t' read -r state pid < <(_remote_sync_engine_status "$team" --pidfile-only)
    if ! _agmsg_pid_alive_local "$owned_pid"; then return 0; fi
    [ "$state" = "running" ] && [ "$pid" = "$owned_pid" ] || return 1
    kill "-$signal" "$owned_pid" 2>/dev/null || true
    attempts=0
    while [ "$attempts" -lt 100 ]; do
      _agmsg_pid_alive_local "$owned_pid" || return 0
      attempts=$((attempts + 1))
      sleep 0.01
    done
  done
  ! _agmsg_pid_alive_local "$owned_pid"
}

# Upgrade a team that predates local ids: mint a team_id AND a member_id for
# every current member, in one shot, then persist. connect is the point an old
# team first needs ids, and the invariant is all-or-none — a team carries ids
# for every member or for none — so this never leaves a half-id-holding roster.
_remote_mint_team_ids() {
  local team="$1" cfg="$2" cfg_json escaped names name mid
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  cfg_json="$(cat "$cfg")"
  escaped="$(printf '%s' "$cfg_json" | LC_ALL=C sed "s/'/''/g")"
  names="$(_remote_sql "SELECT key FROM json_each(json_extract('$escaped', '\$.agents'));")"
  cfg_json="$(_remote_sql "SELECT json_set('$escaped', '\$.team_id', '$(compat_uuid7)');")"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    mid="$(compat_uuid7)"
    escaped="$(printf '%s' "$cfg_json" | LC_ALL=C sed "s/'/''/g")"
    # A quoted path key ("name") lets a member name carry characters a bare
    # path token could not; the whole statement is a single-quoted SQL literal.
    cfg_json="$(_remote_sql "SELECT json_set('$escaped', '\$.agents.\"$(printf '%s' "$name" | LC_ALL=C sed "s/'/''/g")\".member_id', '$mid');")"
  done <<EOF_MINT_NAMES
$names
EOF_MINT_NAMES
  agmsg_write_atomic "$cfg" "$cfg_json"
  agmsg_lock_release
}

_remote_binding_allows_cipher() {
  local cfg="$1" cipher="$2" cfg_escaped
  cfg_escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  [ "$(_remote_sql \
    "SELECT EXISTS(
       SELECT 1
         FROM json_each(json_extract('$cfg_escaped',
           '\$.remote_binding.capabilities.write_allowed_ciphers'))
        WHERE value = '$(_agmsg_sqlesc "$cipher")'
     );")" = "1" ]
}

_remote_configure_keyed_team() {
  local team="$1" cfg="$2" key_id endpoint remote_team_id \
    identity_file snapshot_file snapshot_sha chain_dir chain_meta chain_count chain_why chain_tmp chain_args=()
  key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
  if [ -z "$key_id" ] || [ "$key_id" = "null" ]; then
    return 0
  fi

  if ! _remote_binding_allows_cipher "$cfg" age-v1; then
    echo "agmsg: team '$team' has an encryption key, but this remote does not allow age-v1; refusing to fall back to plaintext." >&2
    return 1
  fi

  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  identity_file="$CONNECTION_ROOT/run/remote-credentials/$team/keys/$key_id.key"
  if [ ! -f "$identity_file" ]; then
    echo "agmsg: team '$team' has key_id=$key_id but its local identity file is missing; refusing to start plaintext sync." >&2
    return 1
  fi

  # The team's whole key chain goes to the setup, oldest first, with the checkpoint at the newest revision
  # (a team whose key was changed has more than one snapshot, and the setup wants every revision from 0).
  # mktemp -d makes the directory private (0700). The caller runs with errexit off, so its result is checked here.
  chain_tmp="${TMPDIR:-/tmp}"; chain_tmp="${chain_tmp%/}"
  chain_dir="$(mktemp -d "$chain_tmp/agmsg-age-chain.XXXXXX")" || chain_dir=""
  if [ -z "$chain_dir" ] || [ ! -d "$chain_dir" ]; then
    echo "agmsg: Could not make a private working directory for the key history of team '$team', so sync was not started." >&2
    return 1
  fi
  chain_meta="$(bash "$SCRIPT_DIR/remote-sync.sh" export-age-chain --team "$team" --out-dir "$chain_dir/snapshots" 2>"$chain_dir/err.txt")" || {
    chain_why=""; IFS= read -r chain_why < "$chain_dir/err.txt" || true
    _remote_rm_chain_dir "$chain_dir"
    echo "agmsg: The key history of team '$team' on this computer cannot be read in full (${chain_why:-no reason given}), so sync was not started. Run the same command on a computer that holds the whole key history." >&2
    return 1
  }
  snapshot_sha="$(_remote_json_field "$chain_meta" '$.newest_sha256')"
  chain_count="$(_remote_json_field "$chain_meta" '$.newest_revision')"
  case "$chain_count" in ''|*[!0-9]*)
    _remote_rm_chain_dir "$chain_dir"
    echo "agmsg: The key history of team '$team' on this computer cannot be read in full (no newest revision), so sync was not started. Run the same command on a computer that holds the whole key history." >&2
    return 1 ;;
  esac
  for snapshot_file in "$chain_dir"/snapshots/*.json; do chain_args+=(--age-snapshot "$snapshot_file"); done
  if ! AGMSG_REMOTE_ENDPOINT="$endpoint" bash "$SCRIPT_DIR/remote-sync.sh" configure \
      --team "$team" \
      --team-id "$remote_team_id" \
      --minimum-security e2ee-required \
      --cipher age-v1 \
      "${chain_args[@]}" \
      --age-checkpoint "$chain_count:$snapshot_sha" \
      --age-confirmation operator-live \
      --age-identity "$key_id=$identity_file"; then
    _remote_rm_chain_dir "$chain_dir"
    echo "agmsg: age-v1 setup failed for team '$team'; refusing to start plaintext sync." >&2
    return 1
  fi
  _remote_rm_chain_dir "$chain_dir"
}

# Removes a chain directory made by _remote_configure_keyed_team and nothing else: the path must be a
# directory named agmsg-age-chain.* directly under the temp directory, and only its own files are removed.
_remote_rm_chain_dir() {
  local dir="$1" f tmp="${TMPDIR:-/tmp}"
  tmp="${tmp%/}"
  case "$dir" in "$tmp"/agmsg-age-chain.*/*) return 0 ;; "$tmp"/agmsg-age-chain.*) ;; *) return 0 ;; esac
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  for f in "$dir"/snapshots/*.json "$dir"/err.txt; do [ -f "$f" ] && rm -f "$f"; done
  rmdir "$dir/snapshots" 2>/dev/null || true
  rmdir "$dir" 2>/dev/null || true
}

# _remote_encrypted_only_stop <why> <command> [<what stays>]: --encrypted-only found no way to keep the team
# encrypted. One plain sentence and a command that works; the team is never registered. <what stays> names any earlier step that was already done and is kept.
_remote_encrypted_only_stop() {
  echo "agmsg: --encrypted-only: $1. The team was not registered and nothing was stored unencrypted.${3:+ $3}" >&2
  echo "agmsg: to connect it with a key of its own instead, run: ${2}" >&2
  exit 1
}

_REMOTE_CONNECT_USAGE='remote.sh connect --endpoint <url> [--device-endpoint <url>] [--org <org_id>] [--e2ee|--plain] [--encrypted-only] [--with-history] [--sync fetch|engine] [--machine-name <name>] [--agent-name <name>] <team>'

# _remote_one_kind_ask_mode <endpoint> <team> <team-id> -> asks a listing server, with this computer's own
# approval, what kind of team this is for the signed-in account: sets _REMOTE_ONE_KIND_MODE (own | default |
# new), _REMOTE_ONE_KIND_KEY_FORM (old | account | empty) and _REMOTE_ONE_KIND_ACCOUNT_KEY (true | false).
# Returns 1 with a stated stop, never a guess, when the answer is missing, refused or not one of these words.
_REMOTE_ONE_KIND_MODE=""
_REMOTE_ONE_KIND_KEY_FORM=""
_REMOTE_ONE_KIND_ACCOUNT_KEY=""
_remote_one_kind_ask_mode() {
  local endpoint="${1%/}" team="$2" team_id="$3" resp code doc
  _REMOTE_ONE_KIND_MODE=""; _REMOTE_ONE_KIND_KEY_FORM=""; _REMOTE_ONE_KIND_ACCOUNT_KEY=""
  resp="$(mktemp "${TMPDIR:-/tmp}/agmsg-kind-resp.XXXXXX")"
  code="$(_remote_http_get_json_retrying "$endpoint/v1/teams/$team_id/mode" "$team_id" "$resp" "")" || code="000"
  doc="$(cat "$resp" 2>/dev/null || true)"; rm -f "$resp"
  if [ "$code" = "200" ]; then
    _REMOTE_ONE_KIND_MODE="$(_remote_device_field "$doc" '$.mode')"
    _REMOTE_ONE_KIND_KEY_FORM="$(_remote_device_field "$doc" '$.key_form')"
    _REMOTE_ONE_KIND_ACCOUNT_KEY="$(_remote_device_field "$doc" '$.account_key')"
    # sqlite's json reader gives a JSON true as 1: only a true is a key; false, absent or anything else is none.
    case "$_REMOTE_ONE_KIND_ACCOUNT_KEY" in 1|true) _REMOTE_ONE_KIND_ACCOUNT_KEY=true ;; *) _REMOTE_ONE_KIND_ACCOUNT_KEY=false ;; esac
    case "$_REMOTE_ONE_KIND_MODE" in own|default|new) return 0 ;; esac
  fi
  _REMOTE_ONE_KIND_MODE=""; _REMOTE_ONE_KIND_KEY_FORM=""; _REMOTE_ONE_KIND_ACCOUNT_KEY=""
  echo "agmsg: Could not check with the server how team '$team' keeps its key, so it was not connected. Run the same command again. None of its keys were sent." >&2
  return 1
}

# _remote_one_kind_make_account_key <origin> <team> <team-id>: a fresh approval of this computer that names the
# team's own key (own_key_team_ids), so the server makes the account's key. Runs the same flow as reapprove
# (new body, device flow, adopt); never reuses the approval this computer already holds.
_remote_one_kind_make_account_key() {
  local origin="$1" team="$2" team_id="$3" machine body flow_rc=0
  machine="$(_remote_device_machine_label)" || return 1
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-body.XXXXXX")" || return 1
  REMOTE_DEVICE_E2EE=1
  _remote_device_new_body "$origin" "$team_id" "$machine" "$body" || {
    [ "$?" -eq 3 ] || echo "agmsg: could not prepare the device keys; nothing was changed" >&2
    rm -f "$body"; return 1; }
  _remote_device_flow "$origin" "set up the key of your account for team '$team'" "$body" "$team_id" "$machine" || flow_rc=$?
  rm -f "$body"
  [ "$flow_rc" -eq 0 ] || return 1
  _remote_device_adopt "$origin" "$team" || return 1
  _remote_device_machine_remember "$machine"
  return 0
}

# _remote_own_key_preflight <team> -> 0 when this computer holds the private key of every epoch of the team's
# key history; 1 with a stated stop, naming every missing epoch in one line, when it does not (or cannot tell).
_remote_own_key_preflight() {
  local team="$1" doc missing count list i n
  doc="$(bash "$SCRIPT_DIR/remote-sync.sh" check-epoch-keys --team "$team" 2>/dev/null)" || {
    echo "agmsg: Could not read the key history of team '$team' on this computer, so it was not connected. None of its keys were sent." >&2; return 1; }
  count="$(_remote_device_field "$doc" '$.epochs')"
  missing="$(_remote_sql "SELECT coalesce(group_concat(value, ' '), '') FROM json_each(json_extract('$(LC_ALL=C printf '%s' "$doc" | sed "s/'/''/g")', '\$.missing'));" 2>/dev/null)" || missing=""
  [ "$count" != "0" ] || missing="1"
  [ -n "$missing" ] || return 0
  set -- $missing
  n=$#
  if [ "$n" -eq 1 ]; then
    list="the key for epoch $1 is missing"
  else
    local head="" last="${!n}" idx=0
    for i in "$@"; do
      idx=$((idx + 1))
      [ "$idx" -lt "$n" ] || break
      head="${head:+$head, }$i"
    done
    list="the keys for epochs $head and $last are missing"
  fi
  echo "agmsg: This computer does not hold every key of team '$team': $list. Run the same command on a computer that holds them all. The team was not connected, and none of its keys were sent. If no computer holds them, this team cannot be connected; make a new team instead. The messages of this team stay on this computer." >&2
  return 1
}

cmd_connect() {
  # Register a team you already own with a remote, then move it to its own
  # store and start syncing. No token, no credential: reaching the server is
  # the permission (docs/design/remote-sync.md). The team_id and every
  # member_id were minted locally at team creation; the server records what it
  # is sent and never originates a team.
  local endpoint="" team="" e2ee=0 plain=0 encrypted_only=0 with_history="" sync_kind="" device_endpoint_arg="" positional=()
  REMOTE_DEVICE_RESUME_ORG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --endpoint) endpoint="${2:?--endpoint requires a value}"; shift 2 ;;
      --endpoint=*) endpoint="${1#--endpoint=}"; shift ;;
      --device-endpoint) device_endpoint_arg="${2:?--device-endpoint requires a value}"; shift 2 ;;
      --device-endpoint=*) device_endpoint_arg="${1#--device-endpoint=}"; shift ;;
      --org) REMOTE_DEVICE_RESUME_ORG="${2:?--org requires a value}"; shift 2 ;;
      --org=*) REMOTE_DEVICE_RESUME_ORG="${1#--org=}"; shift ;;
      --e2ee) e2ee=1; REMOTE_DEVICE_E2EE=1; shift ;;
      --plain) plain=1; shift ;;
      --encrypted-only) encrypted_only=1; shift ;;
      --with-history) with_history=1; shift ;;
      --machine-name) REMOTE_DEVICE_MACHINE_NAME="${2:?--machine-name requires a value}"; shift 2 ;;
      --machine-name=*) REMOTE_DEVICE_MACHINE_NAME="${1#--machine-name=}"; shift ;;
      --agent-name) REMOTE_DEVICE_AGENT_NAME="${2-}"; REMOTE_DEVICE_AGENT_NAME_SET=1; shift $(( $# > 1 ? 2 : 1 )) ;;
      --agent-name=*) REMOTE_DEVICE_AGENT_NAME="${1#--agent-name=}"; REMOTE_DEVICE_AGENT_NAME_SET=1; shift ;;
      --sync) sync_kind="${2:?--sync requires fetch or engine}"; shift 2 ;;
      --sync=*) sync_kind="${1#--sync=}"; shift ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  if [ "$e2ee" -eq 1 ] && [ "$plain" -eq 1 ]; then
    echo "agmsg: --e2ee and --plain are opposites; pass at most one" >&2; exit 1
  fi
  if [ "$encrypted_only" -eq 1 ] && [ "$plain" -eq 1 ]; then
    echo "agmsg: --encrypted-only and --plain are opposites; pass at most one" >&2; exit 1
  fi
  [ -n "$sync_kind" ] || sync_kind="$(_remote_default_sync_kind)"
  case "$sync_kind" in engine|fetch) ;; *) echo "agmsg: --sync takes fetch or engine; nothing was changed" >&2; exit 1 ;; esac
  : "${endpoint:?Usage: $_REMOTE_CONNECT_USAGE}"
  # The plaintext-address rule protects message bodies that would otherwise
  # cross the network unencrypted. Under --e2ee those bodies are sealed before
  # they leave this machine, so any http:// address is accepted (#1019); only
  # a malformed endpoint is refused.
  if [ "$e2ee" -eq 1 ]; then
    _remote_validate_endpoint "$endpoint" sealed || exit 1
  else
    _remote_validate_endpoint "$endpoint" || exit 1
  fi
  endpoint="${endpoint%/}"
  # A caller that already adopted the device itself (agmsg cloud's own CLI, at
  # login) names the control origin here, since nothing in this run's own device
  # flow -- there may be none, if the device was pre-adopted -- would otherwise
  # discover it. Recorded as the binding's device_endpoint unchanged.
  if [ -n "$device_endpoint_arg" ]; then
    _remote_validate_endpoint "$device_endpoint_arg" || exit 1
    device_endpoint_arg="${device_endpoint_arg%/}"
  fi
  team="${positional[0]:-}"
  [ -n "$team" ] || { echo "agmsg: connect requires a team: $_REMOTE_CONNECT_USAGE" >&2; exit 1; }

  local cfg team_id team_name key_id binding_cipher
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  team_id="$(_remote_read_config_field "$cfg" '$.team_id')"
  team_name="$(_remote_read_config_field "$cfg" '$.name')"
  case "$team_id" in
    ''|null)
      # A team that predates local ids: mint them now (connect is the point it
      # first needs them), for the whole roster at once, then re-read.
      _remote_mint_team_ids "$team" "$cfg" || {
        echo "agmsg: could not mint local ids for team '$team'" >&2; exit 1; }
      team_id="$(_remote_read_config_field "$cfg" '$.team_id')"
      ;;
  esac
  # A server that lists one-team-kind takes one kind of team: each computer's own key, sealed under
  # the account's lock. --e2ee and --plain ask for another kind, so they stop here, before the
  # approval, before a key is made and before anything is sent. A server that does not list the name
  # (the open-source server, an older cloud) and a health answer that cannot be read go on as today.
  if [ "$e2ee" -eq 1 ] || [ "$plain" -eq 1 ]; then
    if _remote_server_lists_feature "$endpoint" one-team-kind; then
      if [ "$e2ee" -eq 1 ]; then
        echo "agmsg: This server does not use --e2ee. Without it, this team's messages are encrypted on your computers, and its key is stored on the server only under the lock of your account. Run the same command without --e2ee. Nothing was changed." >&2
      else
        echo "agmsg: This server only takes encrypted messages, so --plain cannot be used here. Run the same command without --plain. Nothing was changed." >&2
      fi
      exit 1
    fi
  fi
  # Device approval, when the server offers it and this team is not already
  # connected. `endpoint` is then the server's origin; the approval turns it
  # into the data address the rest of this command uses unchanged. A team that
  # is already connected is left as it is -- a manual end-to-end key in
  # particular is not moved here -- and the command says so.
  local device_approved=0 device_origin="" live_endpoint live_disconnected history_pos="" use_device=0
  live_endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  live_disconnected="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  # A NEW connect of a team that keeps its own key, on a server that lists one-team-kind: every epoch of the
  # team's key history must have its private key on this computer, because the whole history goes to the
  # server in order. Read in one process, before the approval and before anything is sent. A team that is
  # already connected is not touched by this: it keeps syncing.
  if { [ -z "$live_endpoint" ] || [ "$live_endpoint" = "null" ] || { [ -n "$live_disconnected" ] && [ "$live_disconnected" != "null" ]; }; } \
     && [ -n "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" ] \
     && [ "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" != "null" ] \
     && _remote_server_lists_feature "$endpoint" one-team-kind; then
    _remote_own_key_preflight "$team" || exit 1
  fi
  # A new connect of a team that holds a key of its own: the server's health decides what the server is. A health
  # that cannot be read is not known, so the connect stops here rather than treat the server as an older one.
  if { [ -z "$live_endpoint" ] || [ "$live_endpoint" = "null" ] || { [ -n "$live_disconnected" ] && [ "$live_disconnected" != "null" ]; }; } \
     && [ -n "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" ] \
     && [ "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" != "null" ]; then
    _remote_server_lists_feature "$endpoint" one-team-kind || true
    if [ "$_REMOTE_HEALTH_OK" -ne 1 ]; then
      echo "agmsg: Could not check with the server how team '$team' keeps its key, so it was not connected. Run the same command again. None of its keys were sent." >&2
      exit 1
    fi
  fi
  # Key escrow: a server that keeps a wrapped copy of the team key gets a team
  # sealed with a new key (age-v1), so another machine can join without a
  # hand-carried key. This is the default whenever the server offers it and
  # the team has no key of its own yet; --e2ee instead takes the manual path
  # (a hand-carried key, never escrowed), and --plain stays unencrypted even
  # though escrow is on offer. A team that already has its own key keeps that
  # manual key and the manual path regardless of any of these.
  local escrow=0 resume_escrow=0 escrow_pending
  escrow_pending="$(_remote_escrow_pending_file "$team")"
  if [ "$e2ee" -eq 1 ] || [ "$plain" -eq 1 ]; then
    if ! rm -f "$escrow_pending"; then
      echo "agmsg: could not remove this team's unfinished key-publication record; nothing was sent." >&2
      exit 1
    fi
  fi
  # A connect that chose escrow and stopped after the binding was recorded but before
  # the team's key reached the server (a failed configure, a dropped upload): the
  # same line finishes it. Without this, the team now holds a key of its own, so the
  # rerun would keep it on the manual key and the server would never get one.
  # It is finished only toward the same destination: the --endpoint given is exactly
  # the data endpoint or the control origin the first run used (agmsg cloud's api and
  # sync entries both name it), and --device-endpoint, when given, is that control
  # origin. Any other address, another path on the same host included, is a different
  # connect and never reaches the first one.
  # A binding that exists must be live and at that data endpoint.
  if [ -e "$escrow_pending" ] && [ "$e2ee" -eq 0 ] && [ "$plain" -eq 0 ]; then
    if ! _remote_escrow_pending_read "$escrow_pending"; then
      # Stopped, not guessed past: the team chose escrow, and running on without the
      # record would take the manual-key (or plain) path for a team that already has
      # its key. Stop with the cause and a way to recover the unfinished connect.
      echo "agmsg: the record of this team's unfinished connect ($escrow_pending) cannot be read; nothing was sent." >&2
      echo "agmsg: to go on, remove that file and run the line again with --e2ee: the team then keeps its own key, and another machine needs that key by hand (key.sh handoff)." >&2
      exit 1
    else
      if { [ "$endpoint" = "${REMOTE_ESCROW_PENDING_DATA%/}" ] || [ "$endpoint" = "${REMOTE_ESCROW_PENDING_CONTROL%/}" ]; } \
         && { [ -z "$device_endpoint_arg" ] || [ "$device_endpoint_arg" = "${REMOTE_ESCROW_PENDING_CONTROL%/}" ]; } \
         && { [ -z "$live_endpoint" ] || [ "$live_endpoint" = "null" ] \
              || { [ "${live_endpoint%/}" = "${REMOTE_ESCROW_PENDING_DATA%/}" ] \
                   && { [ -z "$live_disconnected" ] || [ "$live_disconnected" = "null" ]; }; }; } \
         && _remote_has_device "$REMOTE_ESCROW_PENDING_DATA"; then
        resume_escrow=1
      elif [ "$encrypted_only" -eq 1 ]; then
        # Which part of the resume test failed decides the reason and the way out; a command that
        # would stop again for the same cause is never offered.
        local why_no_resume cmd_no_resume rbase
        rbase="bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") connect"
        if [ "$endpoint" != "${REMOTE_ESCROW_PENDING_DATA%/}" ] && [ "$endpoint" != "${REMOTE_ESCROW_PENDING_CONTROL%/}" ]; then
          why_no_resume="an unfinished connect of this team is recorded for another address ($(_remote_endpoint_display "${REMOTE_ESCROW_PENDING_DATA%/}")), so it cannot be finished here"
          cmd_no_resume="$rbase --endpoint $(agmsg_shq "${REMOTE_ESCROW_PENDING_DATA%/}") --encrypted-only $(agmsg_shq "$team")"
        elif [ -n "$device_endpoint_arg" ] && [ "$device_endpoint_arg" != "${REMOTE_ESCROW_PENDING_CONTROL%/}" ]; then
          why_no_resume="an unfinished connect of this team was started with another --device-endpoint ($(_remote_endpoint_display "${REMOTE_ESCROW_PENDING_CONTROL%/}")), so it cannot be finished with the one given"
          cmd_no_resume="$rbase --endpoint $(agmsg_shq "$endpoint") --device-endpoint $(agmsg_shq "${REMOTE_ESCROW_PENDING_CONTROL%/}") --encrypted-only $(agmsg_shq "$team")"
        elif [ -n "$live_endpoint" ] && [ "$live_endpoint" != "null" ] \
             && { [ "${live_endpoint%/}" != "${REMOTE_ESCROW_PENDING_DATA%/}" ] \
                  || { [ -n "$live_disconnected" ] && [ "$live_disconnected" != "null" ]; }; }; then
          why_no_resume="this team's binding is not live at the address of its unfinished connect, so that connect cannot be finished"
          cmd_no_resume="$rbase --endpoint $(agmsg_shq "$endpoint") --e2ee $(agmsg_shq "$team")"
        else
          why_no_resume="this machine has no approved device for the address of this team's unfinished connect (the approval is gone or was replaced)"
          cmd_no_resume="$rbase --endpoint $(agmsg_shq "$endpoint") --e2ee $(agmsg_shq "$team")"
        fi
        _remote_encrypted_only_stop "$why_no_resume" "$cmd_no_resume"
      fi
    fi
  fi
  local escrow_probe_origin="$endpoint"
  # A device already approved for this address is used (Bearer, no health check)
  # even when a core-only run was launched with --endpoint at the data host
  # directly (agmsg cloud's api/sync split): the feature check below only gates
  # STARTING a new approval, which only ever happens at the control host.
  if [ "$resume_escrow" -eq 1 ]; then
    use_device=1
    escrow=1
    device_approved=1
    endpoint="${REMOTE_ESCROW_PENDING_DATA%/}"
    device_origin="${REMOTE_ESCROW_PENDING_CONTROL%/}"
    # The push starts where the first run said it would, so a message written since
    # (a hello after the stop) is still sent, and nothing older than that is.
    if [ "$REMOTE_ESCROW_PENDING_HISTORY" = all ]; then
      with_history=1 history_pos=""
    else
      with_history=0 history_pos="$REMOTE_ESCROW_PENDING_HISTORY"
    fi
    _remote_escrow_need_age "$endpoint" "$team" "$with_history" || exit 1
    echo "Team '$team' is connected, but its key has not reached the server yet; finishing the connect." >&2
  elif _remote_has_device "$endpoint" || _remote_server_lists_feature "$endpoint" device-approval; then
    use_device=1
    key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
    if { [ -z "$key_id" ] || [ "$key_id" = "null" ]; } && [ "$e2ee" -eq 0 ] && [ "$plain" -eq 0 ] && _remote_server_lists_feature "$endpoint" key-escrow; then
      escrow=1
      _remote_escrow_need_age "$endpoint" "$team" "$with_history" || exit 1
    elif [ -n "$key_id" ] && [ "$key_id" != "null" ] && _remote_server_lists_feature "$endpoint" key-escrow; then
      echo "Note: team '$team' has its own key, so this server's key escrow is not used for it; it stays on the manual key." >&2
    elif [ "$plain" -eq 1 ] && { [ -z "$key_id" ] || [ "$key_id" = "null" ]; } && _remote_server_lists_feature "$endpoint" key-escrow; then
      echo "Note: --plain was given, so this server's key escrow is not used; the team stays unencrypted." >&2
    fi
    # A team that already keeps its own key is an end-to-end team whether or not --e2ee was typed this
    # time: the device code request names it, so the server keeps today's route for it and asks for no
    # account key. Only a team with no key of its own is sent as ordinary.
    if [ -n "$key_id" ] && [ "$key_id" != "null" ]; then REMOTE_DEVICE_E2EE=1; fi
  fi
  # --encrypted-only: the team is never registered with cipher none. With no escrow on offer
  # it uses the key it already has; with neither, it stops here, before any request that
  # registers or approves anything.
  if [ "$encrypted_only" -eq 1 ] && [ "$resume_escrow" -eq 0 ] && [ "$escrow" -eq 0 ] && [ "$e2ee" -eq 0 ]; then
    key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
    if [ -n "$key_id" ] && [ "$key_id" != "null" ]; then
      # The team connects with its own key: as much an --e2ee team as one given --e2ee, and the
      # device code request (sent after this) says so.
      e2ee=1; REMOTE_DEVICE_E2EE=1
    else
      _remote_encrypted_only_stop "this server does not keep a copy of the team key (key escrow), and the team has no key of its own" \
        "bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") connect --endpoint $(agmsg_shq "$endpoint") --e2ee $(agmsg_shq "$team")"
    fi
  fi
  if [ -z "$with_history" ]; then
    if [ "$use_device" -eq 1 ]; then with_history="$_REMOTE_HISTORY_DEFAULT_DEVICE"
    else with_history="$_REMOTE_HISTORY_DEFAULT_MANUAL"; fi
  fi
  # Taken before the approval, so a message written while the user is still
  # approving is newer than the command and is sent. When the driver cannot
  # answer, stop here, before anything is asked of the server.
  if [ "$with_history" -eq 0 ] && [ "$resume_escrow" -eq 0 ]; then
    history_pos="$(_remote_history_mark "$team")" || {
      _remote_history_cannot_start_from_now; exit 1; }
    # Said BEFORE the approval, while the connect can still be run again with --with-history: once
    # the team is connected, a second connect leaves it as it is and sends nothing more.
    if [ "$use_device" -eq 1 ]; then
      local held_count
      held_count="$(_remote_history_count "$team")" || held_count=""
      case "$held_count" in ''|0|*[!0-9]*) ;; *)
        echo "agmsg: $held_count earlier message(s) of this team stay on this computer and are not sent; a connect by approval starts from now." >&2
        # Under a caller that gives its own guidance (agmsg cloud) the way to send them is the
        # caller's to name, and only if it has one; this core names only its own command.
        if agmsg_operator_guidance_is_ours; then
          echo "agmsg: to send them too, stop here, before you approve, and run the same connect again with --with-history." >&2
        fi ;;
      esac
    fi
  fi
  if [ "$use_device" -eq 1 ] && [ "$resume_escrow" -eq 0 ]; then
    if [ -n "$live_endpoint" ] && [ "$live_endpoint" != "null" ] \
       && { [ -z "$live_disconnected" ] || [ "$live_disconnected" = "null" ]; }; then
      echo "Team '$team' is already connected; it stays as it is (a manual end-to-end key is not moved by device approval)." >&2
    else
      device_origin="${device_endpoint_arg:-$endpoint}"
      # With --device-endpoint, the approval (fresh or dropped-and-redone) runs at
      # the control origin the caller named, never at the data origin given as
      # --endpoint: a device/code POST there would answer 404 (agmsg cloud's
      # api/sync split).
      local data_endpoint="$endpoint"
      # No eager grant-add here: on agmsg cloud grants are already org-wide (asking
      # would cost the owner a second approval it does not need), so the registration
      # below is tried first with the approval this machine already holds; only a
      # per-team-grants server's own refusal of it asks for the grant.
      _remote_device_approve "$device_origin" "$team" "$history_pos" "$team_id" || exit 1
      endpoint="${REMOTE_DEVICE_ADDRESS%/}"
      # No data_plane_url this time (an edge case --device-endpoint should not
      # depend on): stay on the data origin the caller already named, not on the
      # control origin _remote_device_approve defaults REMOTE_DEVICE_ADDRESS to.
      if [ -n "$device_endpoint_arg" ] && [ "$endpoint" = "$device_origin" ]; then
        endpoint="$data_endpoint"
      fi
      [ "$with_history" -ne 0 ] || history_pos="$REMOTE_DEVICE_POSITION"
      _remote_validate_endpoint "$endpoint" || exit 1
      device_approved=1
    fi
  fi
  # Capabilities can change between the first read and now: a server that stopped listing
  # key-escrow is asked again, and under --encrypted-only that ends the connect before the
  # record, the key and the registration.
  if [ "$encrypted_only" -eq 1 ] && [ "$escrow" -eq 1 ] && [ "$resume_escrow" -eq 0 ]; then
    _REMOTE_HEALTH_ORIGIN=""
    if ! _remote_server_lists_feature "$escrow_probe_origin" key-escrow; then
      _remote_encrypted_only_stop "this server stopped offering to keep a copy of the team key (key escrow) during the connect" \
        "bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") connect --endpoint $(agmsg_shq "$escrow_probe_origin") --e2ee $(agmsg_shq "$team")" \
        "This machine's approval on the server was already completed and is kept, so the command above needs no new approval."
    fi
  fi
  # A listing server, a team that keeps its own key, an approved computer: the server says what kind of team
  # this is for the account, BEFORE the team is registered. A team it keeps under its own key goes today's
  # route (nothing is sent). Any other team is registered in the ordinary mode and its whole key history,
  # epoch 1 up, is sent under the account's lock.
  if [ "$device_approved" -eq 1 ] && [ "$resume_escrow" -eq 0 ] && [ "$REMOTE_DEVICE_E2EE" -eq 1 ] \
     && [ -n "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" ] \
     && [ "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" != "null" ]; then
    # The server's own health decides, not the shape of an answer: a health that lists one-team-kind is asked
    # the mode question; one that does not list it is an older or open-source server (today's route, no
    # question); a health that cannot be read is not known, so a new connect stops rather than guess.
    if _remote_server_lists_feature "$endpoint" one-team-kind; then _REMOTE_ONE_KIND_LISTED=1; else _REMOTE_ONE_KIND_LISTED=0; fi
  fi
  if [ "$device_approved" -eq 1 ] && [ "$resume_escrow" -eq 0 ] && [ "$REMOTE_DEVICE_E2EE" -eq 1 ] \
     && [ -n "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" ] \
     && [ "$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')" != "null" ] \
     && [ "$_REMOTE_ONE_KIND_LISTED" -eq 1 ]; then
    _remote_one_kind_ask_mode "$endpoint" "$team" "$team_id" || exit 1
    if [ "$_REMOTE_ONE_KIND_MODE" != "own" ] && [ "$_REMOTE_ONE_KIND_ACCOUNT_KEY" != "true" ]; then
      # The account has no key yet: one approval by this run (never a loop) makes it, then the question is asked
      # again. Without a key after that, the team is not connected and none of its keys are sent.
      _remote_one_kind_make_account_key "$device_origin" "$team" "$team_id" || exit 1
      _remote_one_kind_ask_mode "$endpoint" "$team" "$team_id" || exit 1
      if [ "$_REMOTE_ONE_KIND_MODE" != "own" ] && [ "$_REMOTE_ONE_KIND_ACCOUNT_KEY" != "true" ]; then
        echo "agmsg: Your account has no key yet, so team '$team' was not connected. Open the approval page again and finish setting up the key there, then run the same command again. None of its keys were sent." >&2
        exit 1
      fi
    fi
    if [ "$_REMOTE_ONE_KIND_MODE" = "own" ]; then
      # The server keeps this team under its own key (the request named it as such): it connects with that key,
      # as an encrypted team, however the options were typed. Never as a plain one with the key left unused.
      e2ee=1
    else
      REMOTE_DEVICE_E2EE=0
      escrow=1
      _REMOTE_ONE_KIND_FROM_FIRST_EPOCH=1
    fi
  fi
  if [ "$escrow" -eq 1 ] && [ "$device_approved" -eq 1 ]; then
    e2ee=1
    echo "This server keeps a wrapped copy of the team key, so another machine can join without a hand-carried key." >&2
    if [ "$resume_escrow" -eq 0 ]; then
      _remote_escrow_pending_write "$escrow_pending" "$endpoint" "$device_origin" "$history_pos"
    fi
  fi
  key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
  # Asked HERE: before the key is minted and before the registration POST.
  # Every SHA-256 in the e2ee path -- the fingerprint printed by `key.sh
  # generate`, and the age-v1 checkpoint that starts the sync engine -- happens
  # at or after those, so a device without one used to register the team and
  # only then fail, reporting "binding recorded, sync engine not started" for
  # what is a missing command-line tool. Same category as the `age` preflight:
  # a prerequisite of end-to-end encryption, so it is only asked under --e2ee.
  if [ "$e2ee" -eq 1 ]; then
    agmsg_require_sha256 || exit 1
  fi
  if [ "$e2ee" -eq 1 ] && { [ -z "$key_id" ] || [ "$key_id" = "null" ]; }; then
    # With key escrow the server holds a copy and another machine joins without
    # a hand-carried key, so the "back this up by hand" advice would be untrue.
    if [ "$escrow" -eq 1 ]; then
      AGMSG_OPERATOR_GUIDANCE=caller bash "$SCRIPT_DIR/key.sh" generate "$team" || exit 1
    else
      bash "$SCRIPT_DIR/key.sh" generate "$team" || exit 1
    fi
    key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
  elif [ "$e2ee" -eq 0 ] && [ -n "$key_id" ] && [ "$key_id" != "null" ]; then
    echo "Note: this team has a key, but plain sync was selected. The key will not be used; pass --e2ee to seal remote messages." >&2
  fi
  if [ "$e2ee" -eq 1 ]; then
    binding_cipher="age-v1"
  else
    binding_cipher="none"
  fi

  # Decided once, here: the value every request THIS connect sends from now on uses for
  # Agmsg-Team-Mode, including the /v1/connect POST below, which runs before any binding
  # exists to read a stored value from -- see _REMOTE_CONNECT_TEAM_MODE's own comment.
  _REMOTE_CONNECT_TEAM_MODE=""
  if _remote_server_lists_feature "$endpoint" team-mode-header; then
    if [ "$REMOTE_DEVICE_E2EE" -eq 1 ]; then
      _REMOTE_CONNECT_TEAM_MODE="own"
    else
      _REMOTE_CONNECT_TEAM_MODE="default"
    fi
  fi

  # The body: the team's id and name, plus the roster from .agents — each
  # agent's key is its name and its minted member_id comes with it.
  local cfg_escaped body_file resp_file header_file http_code
  cfg_escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  body_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-connect-body.XXXXXX")"
  resp_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-connect-resp.XXXXXX")"
  header_file="$(mktemp "${TMPDIR:-/tmp}/agmsg-connect-hdr.XXXXXX")"
  # Guard each name with ${var:-}: this trap also fires on the script's own EXIT,
  # by which point these function-locals are out of scope and a bare reference
  # would abort under `set -u`.
  trap 'rm -f "${body_file:-}" "${resp_file:-}" "${header_file:-}"' EXIT INT TERM

  # `cipher_profile` is this machine's DECLARATION, decided above from --e2ee —
  # not a guess. Sending it is what lets a second machine be told what the team
  # uses instead of inferring it from how many encrypted messages happen to have
  # arrived, which reads an empty team as an unencrypted one.
  _remote_sql "SELECT json_object(
      'team_id', json_extract('$cfg_escaped', '\$.team_id'),
      'team_name', json_extract('$cfg_escaped', '\$.name'),
      'cipher_profile', '$binding_cipher',
      'members', json(coalesce(
        (SELECT json_group_array(json_object(
            'member_id', json_extract(value, '\$.member_id'),
            'name', key))
           FROM json_each(json_extract('$cfg_escaped', '\$.agents'))),
        '[]'))
    );" > "$body_file"

  # A connect that already registered this team here must not register it
  # again. The steps AFTER registration -- key setup, the store move, the
  # engine -- are the ones that fail, and they are all local and all
  # re-derivable, so the way back in is to skip the one step that is already
  # done. Matching on endpoint AND remote_team_id, and requiring a recorded
  # server_instance_id: a binding pointing somewhere else is not this
  # connection's business, and one with no server_instance_id never completed a
  # registration to adopt. The recorded id is not just required to EXIST -- it
  # is handed to the adopt path, which refuses unless the server answering now
  # is the same one. Existence is a precondition; the identity check is there.
  #
  # A DISCONNECTED binding is not a live anchor. disconnect leaves the fields
  # in place and records disconnected_at, and that record is the operator
  # saying they no longer claim this anchor -- so connect must stop holding
  # them to it. Without this, the refusal below would tell them to disconnect
  # and connect again, and the retry would re-enter with the same stale
  # expected id and refuse identically, forever. A refusal has to leave a move
  # that actually works.
  local existing_endpoint existing_remote_team_id existing_server_instance \
    existing_disconnected_at
  existing_endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  existing_remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  existing_server_instance="$(_remote_read_config_field "$cfg" '$.remote_binding.server_instance_id')"
  existing_disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ "$existing_endpoint" = "$endpoint" ] \
    && [ "$existing_remote_team_id" = "$team_id" ] \
    && [ -n "$existing_server_instance" ] && [ "$existing_server_instance" != "null" ] \
    && { [ -z "$existing_disconnected_at" ] || [ "$existing_disconnected_at" = "null" ]; }; then
    _remote_adopt_registration "$team" "$cfg" "$endpoint" "$team_id" \
      "$binding_cipher" "$existing_server_instance" "" report "$device_origin" || exit 1
  else
    echo "Connecting team '$team' to $(_remote_endpoint_display "$endpoint") ..." >&2
    http_code="$(_remote_http_post_json_retrying "$endpoint/v1/connect" "$body_file" "$resp_file" "$header_file" "$team_id")"
    if [ "$http_code" = "404" ] && [ "$device_approved" -eq 1 ] \
      && [ "$(_remote_device_field "$(cat "$resp_file" 2>/dev/null || true)" '$.error.code')" = "team-not-found" ]; then
      # An already-approved device is not yet granted this team (a per-team-grants
      # server; agmsg cloud's grants are org-wide and never refuse here). Ask for the
      # grant, once, and retry the registration with it.
      echo "  asking for team '$team' to be allowed for this machine" >&2
      bash "$SCRIPT_DIR/remote.sh" grant-add --endpoint "$device_origin" --team-id "$team_id" "$team" >/dev/null || exit 1
      http_code="$(_remote_http_post_json_retrying "$endpoint/v1/connect" "$body_file" "$resp_file" "$header_file" "$team_id")"
    fi
    if [ "$http_code" = "409" ]; then
      # The server holds this team_id and we hold no binding for it. That is
      # what a POST which committed but whose response never arrived leaves
      # behind -- the registration is complete, and the only thing missing is
      # our record of it. Rebuild that record instead of stopping: the
      # capability snapshot behind /v1/capabilities is the same object
      # /v1/connect returns on success. _remote_adopt_registration refuses if
      # the team there turns out not to be ours.
      _remote_adopt_registration "$team" "$cfg" "$endpoint" "$team_id" "$binding_cipher" \
        "" "" refuse "$device_origin" || exit 1
    elif [ "$http_code" != "200" ]; then
      # The server's own sentence (over_teams_cap and the like) on its own
      # line, cut at 400 characters and never mid-word; nothing is retried on
      # this path and nothing above here has written the binding yet, so
      # exiting below leaves this team exactly as unconnected as before.
      _remote_say_server_message "$(cat "$resp_file" 2>/dev/null || true)" 400
      echo "agmsg: connect failed — $(_remote_endpoint_display "$endpoint")/v1/connect returned HTTP $http_code" >&2
      # A credential the data side says is gone (401, 410) can never work
      # again, however many times it is retried, so the saved approval goes
      # and the next run asks for a new one. Any other failure -- a server
      # error, an unreachable data host -- may pass, so the approval is kept.
      case "$http_code" in
        401|410)
          if [ "$device_approved" -eq 1 ]; then
            rm -f "$(_remote_device_pending_file "$device_origin" "$team")"
            _remote_device_module forget "$device_origin" >/dev/null 2>&1 || true
            # This POST ran against $endpoint (the data origin on agmsg cloud's split, same as
            # $device_origin everywhere else), which is what actually answered the refusal.
            if [ "$endpoint" != "$device_origin" ]; then
              _remote_device_module forget "$endpoint" >/dev/null 2>&1 || true
            fi
            echo "agmsg: the server refused this machine's credential; the saved approval was dropped. Run the command again to approve again." >&2
          fi ;;
      esac
      exit 1
    else
      _remote_write_binding "$cfg" "$endpoint" "$binding_cipher" "$resp_file" "" "$device_origin" \
        "${_REMOTE_CONNECT_TEAM_MODE:-none}" || exit 1
    fi
  fi

  # Read back what was recorded, rather than what any one path parsed. Both
  # ways in write the binding through _remote_write_binding, so the config is
  # the single place that knows the answer after either.
  local remote_team_name
  remote_team_name="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_name')"
  # The address is recorded in the binding now; the saved copy has done its job.
  [ "$device_approved" -eq 0 ] || rm -f "$(_remote_device_pending_file "$device_origin" "$team")"

  if [ "$e2ee" -eq 0 ] && ! _remote_binding_allows_cipher "$cfg" none; then
    echo "agmsg: this remote does not allow $binding_cipher; no sync engine was started." >&2
    exit 1
  fi

  if [ "$e2ee" -eq 1 ]; then
    # The explicit switch, not key presence, selects E2EE. Configure before
    # migration or engine startup so a capability/trust failure cannot fall
    # back to plaintext.
    if ! _remote_configure_keyed_team "$team" "$cfg"; then
      echo "agmsg: the remote binding was recorded, but no sync engine was started." >&2
      exit 1
    fi
  fi

  # Move the team out of the shared store into its own before the engine runs:
  # a connected team's rows carry ids, and one column cannot hold both those and
  # a local team's names. The copy is verified and the shared rows are dropped
  # only after — see migrate-team-store.sh. Teams that never connect are left in
  # the shared store untouched.
  bash "$SCRIPT_DIR/internal/migrate-team-store.sh" "$team" || {
    echo "agmsg: connect recorded the binding but the per-team store migration failed — see 'remote status $team'." >&2
    exit 1
  }

  # The store now holds the binding, so the push can be told where to begin.
  # Before the engine exists: its first cycle would otherwise offer the history.
  if [ "$with_history" -eq 0 ] && [ -n "$history_pos" ]; then
    _remote_history_start_after "$team" "$cfg" "$history_pos" || {
      echo "agmsg: could not start the push from now; the sync engine was not started, so nothing was sent. Run: remote.sh disconnect $team" >&2
      exit 1
    }
  fi

  # Write the first roster snapshot, so a later machine can bootstrap its
  # cursor from it instead of replaying the whole roster-mutation history
  # (design: "Roster snapshot"). Only when the server lists the feature in
  # the capabilities just recorded in $cfg — without it, today's path is
  # unchanged. Best-effort: a connect that already wrote the binding and
  # moved the store must not fail here over this, so a failure is reported
  # rather than silent, and connect still continues and exits 0. Nothing
  # retries this write on its own yet, so the line names the exact command
  # that does -- not a claim a later sync will pick it up, which would not
  # be true today.
  if _remote_binding_lists_feature "$cfg" roster-snapshot; then
    local snap_rc=0
    bash "$SCRIPT_DIR/remote-sync.sh" write-roster-snapshot --team "$team" >/dev/null || snap_rc=$?
    if [ "$snap_rc" -eq 15 ]; then
      # 403 e2ee_required: the server keeps end-to-end encrypted teams only. The retry command would
      # be refused every time, so the line names the way out instead.
      echo "agmsg: team '$team' is connected, but this server stores end-to-end encrypted teams only and refused its plain roster snapshot; retrying will not help. Disconnect it (remote.sh disconnect $(agmsg_shq "$team")) and connect it again without --plain." >&2
    elif [ "$snap_rc" -ne 0 ]; then
      echo "agmsg: team '$team' is connected, but the initial roster snapshot could not be written. Run: bash $(agmsg_shq "$SCRIPT_DIR/remote-sync.sh") write-roster-snapshot --team $(agmsg_shq "$team") to retry." >&2
    fi
  fi

  # Start the polling engine in the background: it pushes what we have, pulls
  # anything already there, and keeps running so new messages flow both ways as
  # they are written. Stop it with 'remote.sh disconnect <team>'.
  #
  # Connect's purpose is the binding, and the binding is written by this point,
  # so a start failure reports rather than fails the command -- same rule as
  # cmd_pull, opposite of cmd_unlock, and the note there explains why the three
  # differ. What it must not do is end by saying the engine runs: the line below
  # made that claim unconditionally, from a function that could not fail.
  # The team's key goes to the server before anything is sent under it.
  if [ "$escrow" -eq 1 ] && [ "$device_approved" -eq 1 ]; then
    if ! _remote_escrow_publish_epoch "$team" "$cfg" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"; then
      echo "agmsg: the remote binding was recorded, but the team key was not sent and no sync engine was started." >&2
      echo "agmsg: run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") escrow-publish $(agmsg_shq "$team")" >&2
      exit 1
    fi
    rm -f "$escrow_pending"
  fi

  # How this team syncs, recorded before the engine is asked to start.
  local fetch_note=""
  if [ "$sync_kind" = fetch ]; then
    if ! _remote_team_switch_mode "$team" fetch "connected"; then
      echo "agmsg: team '$team' is connected, but its sync mode could not be set to fetch, so nothing was started. Run: remote.sh sync-mode $team fetch" >&2
      exit 1
    fi
    fetch_note=" This team syncs on demand; nothing runs in the background."
  else
    # Nothing is written for the default; a leftover record of an earlier fetch team is reset.
    if [ -e "$(_remote_team_mode_file "$team")" ] && ! _remote_team_switch_mode "$team" engine; then
      echo "agmsg: team '$team' is connected, but its sync mode could not be reset to engine, so nothing was started. Run: remote.sh sync-mode $team engine" >&2
      exit 1
    fi
  fi
  local engine_started=1
  _remote_sync_engine_start "$team" || engine_started=0

  local connection_security="plain"
  [ "$binding_cipher" = "age-v1" ] && connection_security="age-v1 encrypted"
  # `remote_team_name` is the team's name ON THE SERVER, read out of the connect
  # response above. That response carries no org — server_instance_id, team_id,
  # team_name, min_available_seq — so the word "org" named something the server
  # had never sent. While the two names match it reads as harmless repetition,
  # which is why it lasted: every test connected a team whose local and remote
  # names were the same string.
  #
  # So it is said only when it is news. Same name, nothing to add; different
  # name, the operator is told which one the server is using, under a label
  # that is true.
  local server_side=""
  if [ -n "$remote_team_name" ] && [ "$remote_team_name" != "$team" ]; then
    server_side=" (on the server: '$remote_team_name')"
  fi
  # "start requested", not "running": all this path knows is that the engine was
  # spawned and its pid recorded. The child can still die on its own -- a log
  # redirection it cannot make, a Node that will not start -- and nothing here
  # waits to find out. Confirming would mean a readiness wait of up to 16s in a
  # command whose purpose is the binding, not the engine; the sentence is
  # narrowed instead, and points at the command that does check. Saying
  # "running" from a check that only proves "spawned" is the defect this change
  # exists to remove, one step smaller. Found in review.
  #
  # Names the stream, not a position. The refusal goes to stderr and this line
  # to stdout, so "above" is only true on a terminal that interleaves them --
  # `remote.sh connect … | tee log` puts them in different places, and a note
  # that points at nothing is the kind of sentence this change exists to remove.
  local engine_note=" Sync engine start requested (remote.sh status $team confirms)."
  [ "$engine_started" -eq 1 ] || engine_note=" The sync engine did not start; the reason is on stderr."
  [ -z "${_REMOTE_AGMSGD_NOT_STARTED:-}" ] || engine_note=" It is not syncing yet: agmsgd could not be started (the reason is on stderr)."
  [ -z "$fetch_note" ] || engine_note="$fetch_note"
  echo "Connected: team '$team'$server_side ($connection_security).$engine_note"
  if _remote_mode_is_agmsgd && [ -f "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" ] && [ ! -f "$CONNECTION_ROOT/run/connect-into/$team.json" ]; then
    echo "agmsgd is holding sync for '$team' (it was stopped on request); run: remote.sh sync start $team"
  fi
  agmsg_note_jq "$team"
  # Carrying the snapshot and key by hand is the plain install's answer to
  # getting a second machine in. A larger tool may have a ceremony for exactly
  # that, and this line would talk its operator out of it -- into doing by hand
  # the thing the ceremony exists to make unnecessary. So it is said only when
  # nobody else owns the next step.
  if [ "$e2ee" -eq 1 ] && [ "$escrow" -eq 0 ] && agmsg_operator_guidance_is_ours; then
    # The bundle, not the snapshot pair (#668). Both are accepted by `unlock`
    # and that has not changed; what changed is which one this screen names.
    #
    # It named the snapshot, and `pull` on the other machine asks for "the
    # secret handoff bundle you were given" -- so each side named the other's
    # route and an operator following the screens produced the wrong artifact.
    #
    # The bundle wins on a measurement rather than a preference: the snapshot
    # route needs the private key too, and the only command that hands it over
    # is `key.sh show --reveal-secret`, which refuses without a TTY. The
    # walkthrough that leads here tells the reader to drive this with an agent,
    # so that route stops at its second step for the reader it is written for.
    # `key.sh handoff` needs no terminal, is one artifact instead of two, and
    # is the one `unlock` gates behind a confirmed digest.
    echo "Export one secret handoff bundle for the other machine:"
    echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/key.sh") handoff $(agmsg_shq "$team") --out <file>"
    echo "That file IS the key: transfer it only through a channel you trust, and never"
    echo "into agent chat. Compare the snapshot digest it prints over a separate live"
    echo "channel — the other machine's unlock refuses the bundle without it."
  fi
}

# --- connect --into ---------------------------------------------------------
#
# remote.sh connect --into <cloud-team-id> [--json] [--check] [--endpoint <url>] [--device-endpoint <url>]
#                   [--sync fetch|engine] [--machine-name <name>] <local-team>
#
# Connects a LOCAL team into a team that already exists on the server: the local team takes that
# team's id and key, keeps its members and its history (older messages are never sent), and the
# team's members on the server and here meet through the ordinary roster sync. Without --into every
# connect runs exactly as before; the dispatcher below is the only place that tells them apart.
#
# Order (each stage is written to a resume record, mode 600, before it is done; the same line again
# finishes a cut run): check -> key fetched and opened into a private folder (proof, nothing kept)
# -> cloud roster read, names compared -> record -> backup -> claim files -> config takes the new id
# -> registration adopted -> store moved -> push starts after the position taken -> key installed
# (the engine starts there) -> record removed.

_CI_USAGE='remote.sh connect --into <cloud-team-id> [--json] [--check] --endpoint <url> [--device-endpoint <url>] [--sync fetch|engine] [--machine-name <name>] <local-team>'
_CI_JSON=0
_CI_TEAM=""
_CI_CLOUD_ID=""
_CI_CHECK=0

_ci_dir() { printf '%s' "$CONNECTION_ROOT/run/connect-into"; }
_CI_GUARD=""
# One run per team at a time: a second one says so and changes nothing. A guard whose process is gone is taken over.
_ci_guard_take() {   # <team>
  local g pid
  mkdir -p "$(_ci_dir)" && chmod 700 "$(_ci_dir)" 2>/dev/null || true
  g="$(_ci_dir)/$1.guard"
  # Taken and cleared while the team's own lock is held (the lock every writer of the team takes, which also
  # works where a symbolic link does not): a plain file holding the pid, read again inside the lock.
  agmsg_lock_acquire "$TEAMS_DIR/$1" || { echo "agmsg: could not take the team's lock; nothing was changed." >&2; _ci_say refused running 1; }
  pid=""; [ ! -f "$g" ] || IFS= read -r pid < "$g" 2>/dev/null || true
  case "$pid" in ''|*[!0-9]*) pid="" ;; esac
  if [ -n "$pid" ] && [ "$pid" != "$$" ] && kill -0 "$pid" 2>/dev/null; then
    agmsg_lock_release
    echo "agmsg: another run of connect --into is at work on team '$1' (process $pid). Nothing was changed." >&2
    _ci_say refused running 1
  fi
  printf '%s\n' "$$" > "$g.tmp.$$" && mv -f "$g.tmp.$$" "$g" || { rm -f "$g.tmp.$$"; agmsg_lock_release; echo "agmsg: could not write the guard of this run; nothing was changed." >&2; _ci_say refused running 1; }
  agmsg_lock_release
  _CI_GUARD="$g"; _CI_GUARD_TEAM="$1"
}
_CI_GUARD_TEAM=""
_ci_guard_drop() {
  local pid=""
  [ -n "$_CI_GUARD" ] || return 0
  if agmsg_lock_acquire "$TEAMS_DIR/$_CI_GUARD_TEAM"; then
    [ ! -f "$_CI_GUARD" ] || IFS= read -r pid < "$_CI_GUARD" 2>/dev/null || true
    [ "$pid" != "$$" ] || rm -f "$_CI_GUARD"
    agmsg_lock_release
  fi
  _CI_GUARD=""
}
_ci_record() { printf '%s/%s.json' "$(_ci_dir)" "$1"; }

# _ci_cloud_names -> a JSON array with the member names of the CLOUD team (read now; [] when it cannot be read)
_CI_ENDPOINT=""
_ci_cloud_names() {
  local f code esc out="[]"
  [ -n "$_CI_ENDPOINT" ] && [ -n "$_CI_CLOUD_ID" ] || { printf '[]'; return 0; }
  f="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-names.XXXXXX")" || { printf '[]'; return 0; }
  code="$(_remote_http_get_json_retrying "$_CI_ENDPOINT/v1/members" "$_CI_CLOUD_ID" "$f" 2>/dev/null)" || code="000"
  if [ "$code" = 200 ]; then
    esc="$(LC_ALL=C sed "s/'/''/g" "$f")"
    out="$(_remote_sql "SELECT CASE WHEN json_valid('$esc') AND json_type('$esc','\$.members')='array' THEN (SELECT coalesce(json_group_array(json_extract(value,'\$.name')),'[]') FROM json_each(json_extract('$esc','\$.members'))) ELSE '[]' END;" 2>/dev/null)" || out="[]"
  fi
  rm -f "$f"
  printf '%s' "${out:-[]}"
}

# _ci_names <cfg> -> a JSON array of the local member names
_ci_names() {
  local esc; esc="$(LC_ALL=C sed "s/'/''/g" "$1")"
  _remote_sql "SELECT coalesce((SELECT json_group_array(key) FROM json_each(json_extract('$esc','\$.agents'))),'[]');" 2>/dev/null || printf '[]'
}

# _ci_say <result> <reason> [exit code]: the one JSON line on stdout (with --json), then the exit.
_ci_say() {
  local result="$1" reason="$2" code="${3:-0}" names="[]" kept="0" cfg
  _ci_guard_drop
  if [ "$_CI_JSON" -eq 1 ]; then
    names="$(_ci_cloud_names)"
    kept="$(_remote_history_count "$_CI_TEAM" 2>/dev/null || true)"; case "$kept" in ''|*[!0-9]*) kept=0 ;; esac
    printf '{"result":"%s","reason":"%s","team":"%s","cloud_team_id":"%s","names":%s,"history_kept":%s,"check":%s}\n' \
      "$result" "$reason" "$(_agmsg_sqlesc "$_CI_TEAM")" "$_CI_CLOUD_ID" "$names" "$kept" "$( [ "$_CI_CHECK" -eq 1 ] && echo true || echo false )"
  fi
  exit "$code"
}
_ci_refuse() { echo "agmsg: $2" >&2; echo "agmsg: nothing was changed." >&2; _ci_say refused "$1" 1; }

# _ci_write_record <file> <stage> <old_id> <new_id> <pos> <backup> <endpoint> <device_origin> <sync> <boundary>
_ci_write_record() {
  local f="$1" doc
  mkdir -p "$(dirname "$f")" && chmod 700 "$(dirname "$f")" 2>/dev/null || true
  doc="$(_remote_sql "SELECT json_object('format','agmsg-connect-into/1','stage','$(_agmsg_sqlesc "$2")','old_id','$(_agmsg_sqlesc "$3")','new_id','$(_agmsg_sqlesc "$4")','position','$(_agmsg_sqlesc "$5")','backup','$(_agmsg_sqlesc "$6")','endpoint','$(_agmsg_sqlesc "$7")','device_origin','$(_agmsg_sqlesc "$8")','sync','$(_agmsg_sqlesc "$9")','boundary','$(_agmsg_sqlesc "${10:-}")');")" || return 1
  ( umask 077; printf '%s\n' "$doc" > "$f.tmp.$$" ) && chmod 600 "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
}
_ci_rec_field() { _remote_read_config_field "$1" "\$.$2"; }

# _ci_stage_rank <name>
_ci_stage_rank() {
  case "$1" in started) echo 1 ;; backed_up) echo 2 ;; taken) echo 3 ;; prepared) echo 4 ;; bound) echo 5 ;; keyed) echo 6 ;; *) echo 0 ;; esac
}

# Files whose NAME carries '<old id>__' in run/ get the same name with the new id, as a hard link:
# a running seat keeps the old name for its whole life and still finds its claim.
_ci_claim_links() {   # <old> <new>
  local f base
  [ -n "$1" ] || return 0   # a team that had no id has no claim files named for one
  [ -d "$CONNECTION_ROOT/run" ] || return 0
  for f in "$CONNECTION_ROOT/run"/*"$1"__*; do
    [ -e "$f" ] || continue
    base="${f##*/}"
    [ -e "$CONNECTION_ROOT/run/${base//$1/$2}" ] || ln "$f" "$CONNECTION_ROOT/run/${base//$1/$2}" 2>/dev/null \
      || cp -p "$f" "$CONNECTION_ROOT/run/${base//$1/$2}" || return 1
  done
}

# The old key, binding and stored sync settings go into the backup folder (mode 700). The config
# itself is copied whole first, so the way back is one file.
_ci_backup() {   # <team> <cfg> <backup_dir>: COPIES only; nothing of the team moves before the server route
  local team="$1" cfg="$2" bdir="$3" kd f base sid rid
  mkdir -p "$bdir/keys" && chmod 700 "$bdir" "$bdir/keys" || return 1
  [ -f "$bdir/config.json" ] || { cp -p "$cfg" "$bdir/config.json" && chmod 600 "$bdir/config.json"; } || return 1
  kd="$CONNECTION_ROOT/run/remote-credentials/$team/keys"
  if [ -d "$kd" ]; then
    for f in "$kd"/*.key; do
      [ -e "$f" ] || continue
      base="${f##*/}"; cp -p "$f" "$bdir/keys/$base" && chmod 600 "$bdir/keys/$base" || return 1
    done
  fi
  f="$CONNECTION_ROOT/db/remote-sync/$team.json"
  [ ! -f "$f" ] || { cp -p "$f" "$bdir/keys/stored-sync-config.json" && chmod 600 "$bdir/keys/stored-sync-config.json"; } || return 1
  sid="$(_remote_read_config_field "$bdir/config.json" '$.remote_binding.server_instance_id')"
  rid="$(_remote_read_config_field "$bdir/config.json" '$.remote_binding.remote_team_id')"
  if [ -n "$sid" ] && [ "$sid" != null ] && [ -n "$rid" ] && [ "$rid" != null ]; then
    f="$CONNECTION_ROOT/run/remote-trust/age-v1-$sid-$rid-v1.json"
    [ ! -f "$f" ] || { cp -p "$f" "$bdir/keys/trust-$sid-$rid.json" && chmod 600 "$bdir/keys/trust-$sid-$rid.json"; } || return 1
  fi
  return 0
}

# After the new configuration is in place: the old key's files, stored sync settings and trust record
# leave their places (the copies in the backup stay). Safe to repeat.
_ci_put_aside() {   # <team> <bdir>
  local team="$1" bdir="$2" f base sid rid
  for f in "$bdir/keys"/*.key; do
    [ -e "$f" ] || continue
    base="${f##*/}"; rm -f "$CONNECTION_ROOT/run/remote-credentials/$team/keys/$base"
  done
  [ ! -f "$bdir/keys/stored-sync-config.json" ] || rm -f "$CONNECTION_ROOT/db/remote-sync/$team.json"
  for f in "$bdir/keys"/trust-*.json; do
    [ -e "$f" ] || continue
    base="${f##*/}"; base="${base#trust-}"; base="${base%.json}"
    sid="${base%%-*}"
    rm -f "$CONNECTION_ROOT/run/remote-trust/age-v1-$base-v1.json"
  done
  return 0
}

_ci_set_id_and_clear() {   # <cfg> <team> <new_id>
  local cfg="$1" team="$2" new="$3" esc updated
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  esc="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
  updated="$(_remote_sql "SELECT json_set(json_remove('$esc','\$.remote_key','\$.remote_binding'),'\$.team_id','$(_agmsg_sqlesc "$new")');")" \
    && [ -n "$updated" ] && agmsg_write_atomic "$cfg" "$updated"
  local rc=$?
  agmsg_lock_release
  return "$rc"
}

# _ci_swap <team> <cfg> <into> <endpoint> <device_origin> <pos> <old_id>
# The ONE write: the new id, the binding and (already out of it) the old key, in a single replacement of
# config.json. It is built from the configuration AS IT IS at that moment (a seat that joined after a cut is
# still there), the registration is adopted into that copy, and the push start for the new pair is stored
# before the copy goes in. The copy replaces config.json only if the configuration did not change while it was
# built; otherwise it is built again (up to four times). Already swapped: nothing to do.
_ci_swap() {
  local team="$1" cfg="$2" into="$3" endpoint="$4" device_origin="$5" pos="$6" old_id="$7" try=0 cand snap cesc cur
  cand="$cfg.into.$$"; snap="$cfg.into-snap.$$"
  while [ "$try" -lt 4 ]; do
    try=$((try + 1))
    if [ "$(_remote_read_config_field "$cfg" '$.team_id')" = "$into" ] \
       && [ "$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')" = "$into" ]; then
      rm -f "$cand" "$snap"; return 0
    fi
    cp -p "$cfg" "$snap" || { rm -f "$cand" "$snap"; echo "agmsg: the team's configuration could not be read; run the same line again." >&2; return 1; }
    # the live team must be the one this run started with (its old id); anything else is a team made anew
    cur="$(_remote_read_config_field "$snap" '$.team_id')"; case "$cur" in null) cur="" ;; esac
    if [ "$cur" != "$old_id" ]; then
      rm -f "$cand" "$snap"
      echo "agmsg: team '$team' is not the team this connect started with (its id changed). Nothing more was done and the record was left as it is." >&2
      return 2
    fi
    cesc="$(LC_ALL=C sed "s/'/''/g" "$snap")"
    _remote_sql "SELECT json_set(json_remove('$cesc','\$.remote_key','\$.remote_binding'),'\$.team_id','$(_agmsg_sqlesc "$into")');" > "$cand" \
      && [ -s "$cand" ] || { rm -f "$cand" "$snap"; echo "agmsg: could not prepare the new configuration; run the same line again." >&2; return 1; }
    _REMOTE_CONNECT_TEAM_MODE=""
    if _remote_server_lists_feature "$endpoint" team-mode-header; then _REMOTE_CONNECT_TEAM_MODE="default"; fi
    if ! _remote_adopt_registration "$team" "$cand" "$endpoint" "$into" age-v1 "" "" refuse "$device_origin"; then
      rm -f "$cand" "$snap"; echo "agmsg: the registration could not be adopted; run the same line again." >&2; return 1
    fi
    if [ -n "$pos" ]; then
      _remote_history_start_after "$team" "$cand" "$pos" \
        || { rm -f "$cand" "$snap"; echo "agmsg: the push could not be set to start from now; nothing was sent. Run the same line again." >&2; return 1; }
    fi
    agmsg_lock_acquire "$TEAMS_DIR/$team" || { rm -f "$cand" "$snap"; return 1; }
    if cmp -s "$cfg" "$snap"; then
      # the claim links again, inside the lock, just before the replacement: a seat that came after the first links gets one
      _ci_claim_links "$old_id" "$into" || { agmsg_lock_release; rm -f "$cand" "$snap"; echo "agmsg: the seats' claim files could not be linked; run the same line again." >&2; return 1; }
      local mv_rc=0; mv -f "$cand" "$cfg" || mv_rc=$?
      agmsg_lock_release
      rm -f "$snap"
      [ "$mv_rc" -eq 0 ] || { echo "agmsg: the configuration could not be replaced; run the same line again." >&2; return 1; }
      return 0
    fi
    agmsg_lock_release
    rm -f "$cand"
  done
  rm -f "$cand" "$snap"
  echo "agmsg: the team's configuration kept changing while it was being connected; run the same line again." >&2
  return 1
}

cmd_connect_into() {
  local into="" status_only=0 check=0 endpoint="" device_endpoint_arg="" sync_kind="" team="" positional=()
  REMOTE_DEVICE_RESUME_ORG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --into) into="${2:?--into requires a team id}"; shift 2 ;;
      --into=*) into="${1#--into=}"; shift ;;
      --into-status) status_only=1; shift ;;
      --json) _CI_JSON=1; shift ;;
      --check) check=1; shift ;;
      --endpoint) endpoint="${2:?--endpoint requires a value}"; shift 2 ;;
      --endpoint=*) endpoint="${1#--endpoint=}"; shift ;;
      --device-endpoint) device_endpoint_arg="${2:?--device-endpoint requires a value}"; shift 2 ;;
      --device-endpoint=*) device_endpoint_arg="${1#--device-endpoint=}"; shift ;;
      --sync) sync_kind="${2:?--sync requires fetch or engine}"; shift 2 ;;
      --sync=*) sync_kind="${1#--sync=}"; shift ;;
      --machine-name) REMOTE_DEVICE_MACHINE_NAME="${2:?--machine-name requires a value}"; shift 2 ;;
      --machine-name=*) REMOTE_DEVICE_MACHINE_NAME="${1#--machine-name=}"; shift ;;
      --org) REMOTE_DEVICE_RESUME_ORG="${2:?--org requires a value}"; shift 2 ;;
      --org=*) REMOTE_DEVICE_RESUME_ORG="${1#--org=}"; shift ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  team="${positional[0]:-}"
  _CI_TEAM="$team"; _CI_CLOUD_ID="$into"
  if [ "$status_only" -eq 1 ]; then _ci_status; return; fi
  [ -n "$team" ] || { echo "agmsg: connect --into requires a local team: $_CI_USAGE" >&2; exit 2; }
  agmsg_validate_team_name "$team" || exit 2
  local cfg rec
  cfg="$(_remote_team_config "$team")"
  rec="$(_ci_record "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 2; }

  if [ "$status_only" -eq 1 ]; then _ci_status; return; fi
  [ -n "$sync_kind" ] || sync_kind="$(_remote_default_sync_kind)"
  case "$sync_kind" in engine|fetch) ;; *) echo "agmsg: --sync takes fetch or engine; nothing was changed" >&2; exit 2 ;; esac
  case "$into" in
    ????????-????-????-????-????????????) ;;
    *) echo "agmsg: --into needs the cloud team's id: $_CI_USAGE" >&2; exit 2 ;;
  esac
  : "${endpoint:?Usage: $_CI_USAGE}"
  _remote_validate_endpoint "$endpoint" || exit 2
  endpoint="${endpoint%/}"
  if [ -n "$device_endpoint_arg" ]; then
    _remote_validate_endpoint "$device_endpoint_arg" || exit 2
    device_endpoint_arg="${device_endpoint_arg%/}"
  fi
  local device_origin="${device_endpoint_arg:-$endpoint}"
  _CI_ENDPOINT="$endpoint"

  [ "$check" -eq 1 ] || _ci_guard_take "$team"
  # RESUME FIRST: a record of an unfinished run decides before any other check.
  local stage="" old_id="" pos="" bdir="" resumed=0 boundary=""
  if [ -e "$rec" ]; then
    if ! [ -f "$rec" ] || [ "$(_ci_rec_field "$rec" format)" != "agmsg-connect-into/1" ]; then
      _ci_refuse cut "the record of an unfinished connect ($rec) cannot be read; it was left as it is."
    fi
    if [ "$(_ci_rec_field "$rec" new_id)" != "$into" ]; then
      echo "agmsg: an unfinished connect of team '$team' into another team ($(_ci_rec_field "$rec" new_id)) is recorded; run that one again (the id is in the JSON line)." >&2
      _CI_CLOUD_ID="$(_ci_rec_field "$rec" new_id)"
      _ci_say resumable cut 3
    fi
    # What the first run recorded is what this one uses: another address, control address or sync kind is a
    # different connect and is refused with the record left as it is.
    if [ "$(_ci_rec_field "$rec" endpoint)" != "$endpoint" ] || [ "$(_ci_rec_field "$rec" device_origin)" != "$device_origin" ] \
       || [ "$(_ci_rec_field "$rec" sync)" != "$sync_kind" ]; then
      echo "agmsg: the unfinished connect of team '$team' was started for $(_remote_endpoint_display "$(_ci_rec_field "$rec" endpoint)") (sync $(_ci_rec_field "$rec" sync)); run the same line as before, with the same address. The record was left as it is." >&2
      _ci_say refused cut 1
    fi
    stage="$(_ci_rec_field "$rec" stage)"; old_id="$(_ci_rec_field "$rec" old_id)"
    pos="$(_ci_rec_field "$rec" position)"; bdir="$(_ci_rec_field "$rec" backup)"
    # A record that does not say a known stage, or whose backup folder is not one this team's runs make, is not
    # followed: nothing is done and the record stays as it is.
    case "$stage" in started|backed_up|taken|prepared|bound|keyed) ;; *)
      echo "agmsg: the unfinished connect of team '$team' has a record this version does not understand (stage '$stage'). Nothing was done; the record was left as it is." >&2
      _ci_say refused cut 1 ;;
    esac
    # the backup folder is exactly "<run>/connect-into/<team>.backup.<UTC stamp>": the literal prefix, a stamp of
    # fifteen digits/T and a Z, no separator, and not a link
    local bprefix="$CONNECTION_ROOT/run/connect-into/$team.backup." bstamp
    bstamp="${bdir#"$bprefix"}"
    if [ "$bstamp" = "$bdir" ] || ! printf '%s' "$bstamp" | LC_ALL=C grep -Eq '^[0-9]{8}T[0-9]{6}Z$' || [ -L "$bdir" ]; then
      echo "agmsg: the unfinished connect of team '$team' names a backup folder that is not one of its own. Nothing was done; the record was left as it is." >&2
      _ci_say refused cut 1
    fi
    boundary="$(_ci_rec_field "$rec" boundary)"; case "$boundary" in null) boundary="" ;; esac
    resumed=1
    [ "$check" -eq 0 ] || { _CI_CHECK=1; _ci_say resumable cut 3; }
    echo "agmsg: finishing the unfinished connect of team '$team' (stage: $stage)." >&2
  fi

  if [ "$resumed" -eq 0 ]; then
    # --- checks: nothing below changes anything --------------------------------------------
    local cur_id; cur_id="$(_remote_read_config_field "$cfg" '$.team_id')"
    case "$cur_id" in null) cur_id="" ;; esac   # a team without an id is not given one here: the cloud id is its first
    if [ "$cur_id" = "$into" ]; then
      _ci_refuse id_in_use "team '$team' already has that id; connect it the ordinary way."
    fi
    local t d other_id
    for d in "$TEAMS_DIR"/*/; do
      t="${d%/}"; t="${t##*/}"; [ "$t" != "$team" ] || continue
      [ -f "$d/config.json" ] || continue
      other_id="$(_remote_read_config_field "$d/config.json" '$.team_id')"
      [ "$other_id" != "$into" ] || _ci_refuse id_in_use "another local team ('$t') already has the id of that cloud team."
    done
    # an old binding: gone or disconnected is a candidate; a server that still answers for it is not
    local b_end b_dis b_rid
    b_end="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
    b_dis="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
    b_rid="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
    if [ -n "$b_end" ] && [ "$b_end" != null ] && { [ -z "$b_dis" ] || [ "$b_dis" = null ]; }; then
      local pr code
      pr="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-probe.XXXXXX")"
      code="$(_remote_http_get_json_retrying "${b_end%/}/v1/capabilities" "$b_rid" "$pr" 2>/dev/null)" || code="000"
      rm -f "$pr"
      case "$code" in
        404|410) ;;   # the server does not know this team: the binding is dead
        200) _ci_refuse has_binding "team '$team' is connected, and its server still answers for it. Disconnect it first (remote.sh disconnect $(agmsg_shq "$team"))." ;;
        *) echo "agmsg: if that server is gone for good, run: remote.sh disconnect $(agmsg_shq "$team"), then this same line again." >&2
           _ci_refuse has_binding "could not ask the server of team '$team's earlier connection ($(_remote_endpoint_display "$b_end")) whether it still knows the team (answer: $code). A missing answer is not proof that it is gone; try again." ;;
      esac
    fi
    if _remote_engine_running_for "$team"; then
      _ci_refuse running "the sync engine of team '$team' still runs; disconnect stops it."
    fi
    _remote_has_device "$endpoint" || _ci_refuse not_approved "this computer is not approved at that server; this command never asks for an approval. Approve it first."
    # the key: fetched and opened into a private folder (proof), nothing is kept
    local kdir
    kdir="$(mktemp -d "${TMPDIR:-/tmp}/agmsg-ci-key.XXXXXX")" || _ci_refuse key_unavailable "no private folder for the key could be made."
    chmod 700 "$kdir" 2>/dev/null || true
    if ! _REMOTE_ESCROW_NOT_FOUND_QUIET=1 _REMOTE_ESCROW_NO_KEY_QUIET=1 _remote_escrow_open_bundle "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$into" "$kdir/bundle"; then
      rm -rf "$kdir"
      _ci_refuse key_unavailable "the key of the cloud team could not be fetched and opened with this computer's approval."
    fi
    rm -rf "$kdir"
    # the cloud roster: equal names with two ids are not decided yet
    local mf mcode
    mf="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-members.XXXXXX")"
    mcode="$(_remote_http_get_json_retrying "$endpoint/v1/members" "$into" "$mf" 2>/dev/null)" || mcode="000"
    if [ "$mcode" != 200 ]; then
      rm -f "$mf"
      _ci_refuse key_unavailable "the roster of the cloud team could not be read (answer: $mcode)."
    fi
    # the cloud team's current sequence, read once: the earlier messages are those at or below it
    local capf ccode
    capf="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-caps.XXXXXX")"
    ccode="$(_remote_http_get_json_retrying "$endpoint/v1/capabilities" "$into" "$capf" 2>/dev/null)" || ccode="000"
    boundary=""
    if [ "$ccode" = 200 ]; then
      boundary="$(_remote_sql "SELECT CASE WHEN json_valid('$(LC_ALL=C sed "s/'/''/g" "$capf")') THEN COALESCE(json_extract('$(LC_ALL=C sed "s/'/''/g" "$capf")','\$.current_seq'),'') ELSE '' END;" 2>/dev/null || true)"
      case "$boundary" in ''|*[!0-9]*) boundary="" ;; esac
    fi
    rm -f "$capf"
    local cesc mesc clash
    cesc="$(LC_ALL=C sed "s/'/''/g" "$cfg")"; mesc="$(LC_ALL=C sed "s/'/''/g" "$mf")"
    # the list must be a roster: an object with a members array; anything else is not "no clash"
    if [ "$(_remote_sql "SELECT CASE WHEN json_valid('$mesc') AND json_type('$mesc','\$.members')='array' THEN 'ok' ELSE 'bad' END;" 2>/dev/null)" != ok ]; then
      rm -f "$mf"; _ci_refuse key_unavailable "the roster of the cloud team could not be read (its answer has no list of members)."
    fi
    clash="$(_remote_sql "SELECT coalesce(group_concat(l.key,','),'') FROM json_each(json_extract('$cesc','\$.agents')) l
      JOIN json_each(json_extract('$mesc','\$.members')) r ON json_extract(r.value,'\$.name') = l.key
      WHERE json_extract(r.value,'\$.member_id') IS NOT json_extract(l.value,'\$.member_id');" 2>/dev/null)" || { rm -f "$mf"; _ci_refuse key_unavailable "the member names could not be compared; nothing was changed."; }
    rm -f "$mf"
    if [ -n "$clash" ]; then
      _ci_refuse name_taken "the cloud team already has a member with the same name as one of this team's members, under another id ($clash)."
    fi
    if [ "$check" -eq 1 ]; then
      echo "agmsg: --check: team '$team' can be connected into the cloud team; nothing was changed." >&2
      _CI_CHECK=1; _ci_say connected check 0
    fi
    old_id="$cur_id"
    pos="$(_remote_history_mark "$team")" || { _remote_history_cannot_start_from_now; exit 1; }
    bdir="$CONNECTION_ROOT/run/connect-into/$team.backup.$(date -u +%Y%m%dT%H%M%SZ)"
    _ci_write_record "$rec" started "$old_id" "$into" "$pos" "$bdir" "$endpoint" "$device_origin" "$sync_kind" "$boundary" || { echo "agmsg: could not write the record of this connect; nothing was changed." >&2; exit 1; }
    stage=started
  fi

  # --- stages: each one is written to the record before the next begins -------------------
  # Before the server route is asked nothing of the team changes: only the record, the backup (copies)
  # and the private key folder exist. The route is the point of no return; after it only forward.
  local rank swap_rc; rank="$(_ci_stage_rank "$stage")"
  # a run that goes on from a record: the live team must be the old one (before "prepared"), either (at
  # "prepared"), or exactly the finished destination, its address included (at "bound" and "keyed"), before any effect
  local live_id live_rid live_ep id_ok=0 dest_ok=0
  live_id="$(_remote_read_config_field "$cfg" '$.team_id')"; case "$live_id" in null) live_id="" ;; esac
  live_rid="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  live_ep="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  [ "$live_id" = "$old_id" ] && id_ok=1
  { [ "$live_id" = "$into" ] && [ "$live_rid" = "$into" ] && [ "${live_ep%/}" = "${endpoint%/}" ]; } && dest_ok=1
  if [ "$rank" -ge 1 ] && [ "$rank" -lt 4 ] && [ "$id_ok" -ne 1 ]; then dest_ok=-1; fi
  if [ "$rank" -eq 4 ] && [ "$id_ok" -ne 1 ] && [ "$dest_ok" -ne 1 ]; then dest_ok=-1; fi
  if [ "$rank" -ge 5 ] && [ "$dest_ok" -ne 1 ]; then dest_ok=-1; fi
  if [ "$dest_ok" -eq -1 ]; then
    echo "agmsg: team '$team' is not the team this connect started with (its id or address is not the one recorded). Nothing was done and the record was left as it is." >&2
    _ci_say refused cut 1
  fi
  _ci_mark() { _ci_write_record "$rec" "$1" "$old_id" "$into" "$pos" "$bdir" "$endpoint" "$device_origin" "$sync_kind" "$boundary" || { echo "agmsg: could not update the record of this connect ($rec)." >&2; _ci_say resumable cut 3; }; stage="$1"; }
  trap '' PIPE
  if [ "$rank" -lt 2 ]; then
    _ci_backup "$team" "$cfg" "$bdir" || { echo "agmsg: the backup failed; nothing of the team changed." >&2; rm -f "$rec"; _ci_say refused cut 1; }
    local old_ep; old_ep="$(_remote_read_config_field "$bdir/config.json" '$.remote_binding.endpoint')"
    if [ -n "$old_ep" ] && [ "$old_ep" != null ]; then
      echo "agmsg: This team was connected to $(_remote_endpoint_display "$old_ep") before. That connection is put aside; a copy is kept in $bdir." >&2
    fi
    _ci_mark backed_up
  fi
  if [ "$rank" -lt 3 ]; then
    # The server's one conditional route: take the fresh first team for this computer under this name.
    # Asked again after a cut it answers the same good answer (same computer, same id, same name).
    local ab ar ah acode
    ab="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-adopt.XXXXXX")"; ar="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-adopt-r.XXXXXX")"; ah="$(mktemp "${TMPDIR:-/tmp}/agmsg-ci-adopt-h.XXXXXX")"
    _remote_sql "SELECT json_object('expected_name','my-team','new_name','$(_agmsg_sqlesc "$team")');" > "$ab"
    acode="$(_remote_http_post_json_retrying "$device_origin/v1/edge/teams/$into/adopt-name" "$ab" "$ar" "$ah" "$into")" || acode="000"
    case "$acode" in
      200) ;;
      404|405|409)
        _remote_say_server_message "$(cat "$ar" 2>/dev/null || true)" 400
        rm -f "$ab" "$ar" "$ah"
        if [ "$acode" = 409 ]; then
          echo "agmsg: the server did not take the name: that team is no longer the fresh first team (another computer took it), or the name is in use. Nothing of team '$team' was changed." >&2
        else
          echo "agmsg: this server has no route to take the name, so it is not safe to go on. Nothing of team '$team' was changed." >&2
        fi
        rm -f "$rec"; rm -rf "$CONNECTION_ROOT/run/connect-into/$team.backup.${bdir##*.backup.}"
        if [ "$acode" = 409 ]; then _ci_say refused name_taken 1; else _ci_say refused route_missing 1; fi ;;
      *) rm -f "$ab" "$ar" "$ah"; echo "agmsg: the server's answer was not clear (HTTP $acode). The request may have reached it; run the same line again." >&2; _ci_say resumable cut 3 ;;
    esac
    rm -f "$ab" "$ar" "$ah"
    _ci_mark taken
  fi
  if [ "$rank" -lt 4 ]; then
    # Everything the engine could trip over comes BEFORE the one configuration write, and the team's sync
    # is on hold (agmsgd's own hold file) until the key is in. Only the key cannot come first: installing
    # it needs the binding, which is in the configuration written below.
    mkdir -p "$CONNECTION_ROOT/run/sync-supervisor" && : > "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" \
      || { echo "agmsg: could not put the team's sync on hold; run the same line again." >&2; _ci_say resumable cut 3; }
    agmsg_lock_acquire "$TEAMS_DIR/$team" || { echo "agmsg: could not take the team's lock; run the same line again." >&2; _ci_say resumable cut 3; }
    local cl_rc=0; _ci_claim_links "$old_id" "$into" || cl_rc=$?
    agmsg_lock_release
    [ "$cl_rc" -eq 0 ] || { echo "agmsg: the seats' claim files could not be linked; run the same line again." >&2; _ci_say resumable cut 3; }
    bash "$SCRIPT_DIR/internal/migrate-team-store.sh" "$team" \
      || { echo "agmsg: the store move failed; run the same line again." >&2; _ci_say resumable cut 3; }
    # Records of an OLD key in the roster journal are taken out of it (into the backup).
    agmsg_lock_acquire "$TEAMS_DIR/$team" || { echo "agmsg: could not take the team's lock; run the same line again." >&2; _ci_say resumable cut 3; }
    local jr_rc=0
    "$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/connect-into-journal.mjs" aside "$TEAMS_DIR/$team" "$bdir/roster-key-records.jsonl" >/dev/null || jr_rc=$?
    agmsg_lock_release
    [ "$jr_rc" -eq 0 ] || { echo "agmsg: the old key records could not be taken out of the roster journal; nothing was sent. Run the same line again." >&2; _ci_say resumable cut 3; }
    if [ "$sync_kind" = fetch ]; then
      _remote_team_switch_mode "$team" fetch connected \
        || { echo "agmsg: the sync mode could not be set; run the same line again." >&2; _ci_say resumable cut 3; }
    fi
    _ci_mark prepared
  fi
  if [ "$rank" -lt 5 ]; then
    swap_rc=0; _ci_swap "$team" "$cfg" "$into" "$endpoint" "$device_origin" "$pos" "$old_id" || swap_rc=$?
    [ "$swap_rc" -ne 2 ] || _ci_say refused cut 1
    [ "$swap_rc" -eq 0 ] || _ci_say resumable cut 3
    _ci_put_aside "$team" "$bdir"
    _ci_mark bound
  fi
  if [ "$rank" -lt 6 ]; then
    if ! _REMOTE_ESCROW_NO_KEY_QUIET=1 _remote_escrow_install_asking "$team" "$(_remote_endpoint_origin "$endpoint")" "$(_remote_endpoint_origin "$endpoint")" "$into" "$device_origin" 0; then
      echo "agmsg: the team key could not be installed; nothing was sent. Run the same line again." >&2
      _ci_say resumable cut 3
    fi
    _ci_mark keyed
  fi
  # The key is in: the hold ends and the engine starts (agmsgd reads the team's id and binding again
  # when it is asked to start; a standalone engine is started here).
  rm -f "$CONNECTION_ROOT/run/sync-supervisor/$team.hold"
  if [ "$sync_kind" != fetch ]; then
    _remote_sync_engine_start "$team" || echo "agmsg: the sync engine did not start; the reason is above. Run: remote.sh sync start $(agmsg_shq "$team")" >&2
  fi
  # The cloud team's earlier messages come in as READ for the local members (they are history, not news): those
  # pulled from this server and team at or below the boundary read when the connect began. The line waits for the
  # pull cursor to reach the boundary (60 s at most), then marks; when that does not happen, it says so once.
  local rd_out rd_marked=0 rd_seen=0 rd_reached=0 mem_list sid_now rid_now rd_wait="${AGMSG_CONNECT_INTO_READ_WAIT:-60}"
  case "$rd_wait" in ''|*[!0-9]*) rd_wait=60 ;; esac
  mem_list="$(_ci_names "$cfg" | tr -d '[]"' | tr ',' ' ')"
  sid_now="$(_remote_read_config_field "$cfg" '$.remote_binding.server_instance_id')"
  rid_now="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  if [ "$sync_kind" != fetch ] && [ -n "$boundary" ] && [ -n "$mem_list" ] && [ -n "$sid_now" ] && [ -n "$rid_now" ]; then
    # shellcheck disable=SC2086
    rd_out="$(bash "$SCRIPT_DIR/internal/connect-into-read.sh" "$team" "$sid_now" "$rid_now" "$boundary" "$rd_wait" $mem_list 2>/dev/null)" || rd_out=""
    case "$rd_out" in marked=*" seen="*" reached="*)
      rd_marked="${rd_out#marked=}"; rd_marked="${rd_marked%% *}"
      rd_seen="${rd_out#*seen=}"; rd_seen="${rd_seen%% *}"
      rd_reached="${rd_out##*reached=}" ;;
    esac
  fi
  if [ "$boundary" != "" ] && [ "$boundary" != 0 ] && { [ "$rd_reached" != 1 ] || [ "$rd_marked" != "$rd_seen" ]; }; then
    echo "agmsg: the $boundary earlier messages of the cloud team may show as unread here." >&2
  fi
  rm -f "$rec"
  echo "Connected: team '$team' is now connected to the cloud team, with its members and its history kept here. Earlier messages stay on this computer." >&2
  echo "agmsg: a copy of the team's earlier settings (it may hold its old key) is kept in $bdir; it is never deleted by this command." >&2
  _ci_say connected "" 0
}

# --into-status [--json]: read-only list of unfinished connects (one JSON line), exit 0.
_ci_status() {
  local f team stage id out="" first=1
  for f in "$(_ci_dir)"/*.json; do
    [ -f "$f" ] || continue
    [ "$(_ci_rec_field "$f" format)" = "agmsg-connect-into/1" ] || continue
    team="${f##*/}"; team="${team%.json}"; stage="$(_ci_rec_field "$f" stage)"; id="$(_ci_rec_field "$f" new_id)"
    [ "$first" -eq 1 ] || out="$out,"; first=0
    out="$out{\"team\":\"$(_agmsg_sqlesc "$team")\",\"cloud_team_id\":\"$id\",\"stage\":\"$stage\"}"
  done
  printf '{"resumable":[%s]}\n' "$out"
  exit 0
}

# true when the team's own sync engine is running (pidfile check only)
_remote_engine_running_for() {
  local st
  st="$(_remote_sync_engine_status "$1" --pidfile-only 2>/dev/null | cut -f1)" || return 1
  [ "$st" = running ]
}


# --- status --------------------------------------------------------------

# _remote_config_shape_ok <content> -> true (0) if <content> parses as a
# JSON OBJECT; false (1) for invalid JSON, or valid JSON that isn't an
# object (`[]`, `null`, `42`, `"text"`). The ONE predicate both status
# forms call for this question (review): a first version of this fix put
# an equivalent check only on the human-text path (as bash+sqlite), while
# _remote_status_json_one kept its own separate python
# `isinstance(cfg, dict)` check. Two implementations of one question drift
# -- exactly what happened here: tightening the --json side's check left
# the human side still falling through to json_extract-returns-null,
# rc=1 "never connected", for the same file the --json side correctly
# called unreadable. Same structural mistake as #722 (two independent
# implementations of one endpoint-validity question), fixed the same way:
# collapse to one function, both callers use its answer.
#
# Takes CONTENT, not a path, on purpose: _remote_status_json_one already
# does one locked read of the file for its own strict-ABI reasons (see its
# header comment) and must not read it a second time here, unlocked --
# that would reopen exactly the TOCTOU race that single read exists to
# close. Callers that only have a path (the human-text side) read the
# file themselves and pass the content in.
#
# `json_type` only runs inside the CASE branch taken when json_valid is
# true (SQLite's CASE WHEN is lazy per-branch), specifically so it is
# never asked to type a string that failed to parse at all -- evaluating
# it unconditionally would risk erroring on the same invalid input this
# function exists to classify, rather than answering false.
_remote_config_shape_ok() {
  local content="$1" escaped top_type
  escaped=$(printf '%s' "$content" | LC_ALL=C sed "s/'/''/g")
  top_type=$(_remote_sql "SELECT CASE WHEN json_valid('$escaped') THEN json_type('$escaped') ELSE 'invalid' END;" 2>/dev/null || echo "")
  [ "$top_type" = "object" ]
}

# _remote_config_malformed <cfg> -> true (0) when the file EXISTS but its
# content does not satisfy _remote_config_shape_ok; false (1) when it's
# missing (the ordinary "never connected" case _remote_read_config_field
# already answers with "null") or genuinely a valid object. #650: a config
# that exists but cannot be read is a FAILURE, not the same answer as
# "there is nothing to read" -- callers below must check this before
# treating field-read results as meaningful, or a parse failure quietly
# reads as "no binding" (and, via _remote_read_config_field, leaks a raw
# sqlite error line onto stdout/stderr first).
_remote_config_malformed() {
  local cfg="$1"
  [ -f "$cfg" ] || return 1
  _remote_config_shape_ok "$(cat "$cfg" 2>/dev/null)" && return 1
  return 0
}

_remote_status_one() {
  local team="$1" cfg connected_at disconnected_at write_allowed_ciphers key_id \
    binding_cipher engine_state engine_pid
  cfg="$(_remote_team_config "$team")"
  if _remote_config_malformed "$cfg"; then
    return 2
  fi
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then
    return 1
  fi
  if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then
    echo "$team	disconnected (was connected until $disconnected_at)"
    return 0
  fi

  write_allowed_ciphers="$(_remote_read_config_field "$cfg" '$.remote_binding.capabilities.write_allowed_ciphers')"
  key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
  binding_cipher="$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')"

  if [ -f "$CONNECTION_ROOT/run/connect-into/$team.json" ]; then
    echo "$team	not finished: connecting it into a cloud team was cut; run the same line again (remote.sh connect --into-status names it)"
  fi
  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team")
  # Read once: the start advice below and the credential rows both use it.
  local cred_doc
  cred_doc="$(_remote_credential_info "$team")"
  # A team that syncs on demand has no engine to be running or stopped, so the
  # engine rows would read as a fault ("stopped -- run: sync start"). It says how
  # it syncs and what the last round trip and the unsent count are instead.
  local fetch_rows="" fetch_row fetch_failed=0
  if [ "$(_remote_team_sync_mode "$team")" = fetch ]; then
    engine_state=fetch
    fetch_rows="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/fetch-status.mjs" "$team" 2>&1)" || fetch_failed=1
  fi
  # Under agmsgd mode agmsgd owns the engine, so the unit and pidfile states above say nothing
  # true about it (a disabled old unit reads "inactive" and its advice would start a second
  # engine). The same words `sync status` uses are shown instead; the unit advice stays for
  # standalone mode.
  local agmsgd_rows="" agmsgd_row
  if [ "$engine_state" != fetch ] && _remote_mode_is_agmsgd; then
    engine_state=agmsgd
    agmsgd_rows="$(_remote_agmsgd_view "$team" text)"
  fi
  case "$engine_state" in
    agmsgd)
      echo "$team	connected (sync mode agmsgd: agmsgd runs the engine) since $connected_at"
      while IFS= read -r agmsgd_row; do
        [ -n "$agmsgd_row" ] && echo "		$agmsgd_row"
      done <<< "$agmsgd_rows"
      ;;
    fetch)
      echo "$team	connected (syncs on demand; no engine runs) since $connected_at"
      if [ "$fetch_failed" -eq 1 ]; then
        # Not an empty answer: the reader failed, and its own words say why.
        echo "		mode: fetch (syncs on demand; no engine runs in the background)"
        echo "		fetch status could not be read: $(printf '%s\n' "$fetch_rows" | { grep -m1 -iE 'error' || head -n 1; } | cut -c1-200)"
      else
        while IFS= read -r fetch_row; do
          [ -n "$fetch_row" ] && echo "		$fetch_row"
        done <<< "$fetch_rows"
      fi
      ;;
    running)
      echo "$team	connected (engine running, pid $engine_pid) since $connected_at" ;;
    starting)
      echo "$team	connected (engine starting under systemd, pid $engine_pid; do not run sync start) since $connected_at" ;;
    inactive)
      echo "$team	connected (engine inactive under systemd; run: systemctl --user restart agmsg-remote-sync-$team.service) since $connected_at" ;;
    unknown)
      echo "$team	connected (engine state unknown under systemd; do not run sync start; inspect systemctl --user status agmsg-remote-sync-$team.service) since $connected_at" ;;
    stopped)
      echo "$team	connected (engine stopped$(_remote_start_hint "$team" " — " "$cred_doc")) since $connected_at" ;;
    stale)
      # Names the command, exactly as `stopped` does. The asymmetry mattered:
      # `stopped` is what an operator reaches by stopping the engine themselves,
      # and `stale` is what a REBOOT leaves — so the branch with no remedy was
      # the one reached by someone who did nothing and has the least idea what
      # to type (#761).
      if [ -n "$engine_pid" ]; then
        echo "$team	connected (engine stale — pidfile $engine_pid points at a dead or foreign process$(_remote_start_hint "$team" "; " "$cred_doc")) since $connected_at"
      else
        echo "$team	connected (engine stale — pidfile does not contain a valid process id$(_remote_start_hint "$team" "; " "$cred_doc")) since $connected_at"
      fi
      ;;
  esac
  if [ "$engine_state" = running ] || [ "$engine_state" = agmsgd ]; then
    local reading_line
    if [ "$engine_state" = running ]; then
      reading_line="$(agmsg_read_before_send "$team" text "$engine_pid")"
    else
      reading_line="$(agmsg_read_before_send "$team" text)"
    fi
    [ -z "$reading_line" ] || echo "\t\t$reading_line"
  fi
  # Not running, and the server was never asked -- this is the engine's OWN
  # last word on why, read from the run log rather than left silent (#1487).
  if [ "$engine_state" != running ] && [ "$engine_state" != fetch ]; then
    local fatal_msg
    fatal_msg="$(_remote_last_fatal_message "$team")"
    if [ -n "$fatal_msg" ] && [ "$fatal_msg" != "null" ]; then
      echo "		last fatal: $fatal_msg"
    fi
  fi
  # A roster state file the engine could not read is set aside and rebuilt; say
  # so, so a reset never passes unseen. The set-aside copy is never deleted here.
  local _reset_file
  for _reset_file in "$TEAMS_DIR/$team"/roster-sync.json.corrupt-*; do
    [ -e "$_reset_file" ] || continue
    echo "		roster state was reset: unreadable copy kept at $_reset_file (delete it once the roster looks right)"
  done
  # Connected, and unable to name anybody.
  #
  # `status` could say "engine running" indefinitely while `team.sh` said
  # `0 member(s)`, and neither line was wrong -- the process was alive and the
  # roster was empty. What was missing was anything connecting the two, so the
  # state read as a working team with no members rather than as a wait (#743).
  #
  # Only the empty case is reported, because it is the only one this can
  # establish without asking the server: a partial roster is indistinguishable
  # from a complete small one from here. The engine, which holds both numbers,
  # logs `roster.incomplete` with the missing names.
  if [ "$(_remote_local_roster_count "$cfg")" -eq 0 ]; then
    echo "		roster: no members known here yet — it arrives from a connected machine's engine"
  fi
  # Whether anything has actually synced, as opposed to whether a process is up.
  #
  # `engine running` says the process is alive, which is true and is not the
  # question. An engine that has never completed a cycle and one that completed a
  # cycle four seconds ago were indistinguishable here, and in #744's report the
  # first case ran for an entire session while this line said `running` (#756).
  #
  # Only for a running engine: for a stopped one the line above already says the
  # useful thing, and "no cycles" beside "engine stopped" reads as a second fault
  # rather than the same one.
  if [ "$engine_state" = "running" ]; then
    local stamp last_cycle
    stamp="$(_remote_sync_engine_cycle_stamp "$team")"
    last_cycle="$(_remote_read_config_field "$stamp" '$.last_success_at')"
    if [ -z "$last_cycle" ] || [ "$last_cycle" = "null" ]; then
      # Says what is absent, not what did not happen. The record is written
      # best-effort, so its absence covers three states this cannot tell apart:
      # no cycle has completed, one completed seconds ago and the write has not
      # landed, or the run directory is unwritable and cycles are succeeding
      # unrecorded. "nothing has synced yet" picks one of the three and asserts
      # it -- a claim wider than the check, which is the defect this whole line
      # exists to remove from `status` rather than to reintroduce.
      echo "		cycles: no successful cycle recorded since this engine started"
    else
      echo "		cycles: last successful sync $last_cycle"
    fi
  fi
  # WHY IT IS NOT SYNCING, when the server has said so (#773).
  #
  # Printed for a running engine AND a stopped one: a refusal recorded by an
  # engine that has since been stopped is still the last thing the server said,
  # and the operator asking "why" is owed it either way.
  #
  # REPEATED, NOT INTERPRETED. The status and the code are the server's words.
  # This client talks to *a* remote — self-hosted, someone else's, or a service
  # — and cannot know what a particular one means by a particular code. A
  # sentence invented here is wrong for some server. What it may add is where
  # the operator of that server would be reached, which is the host the
  # binding already names.
  local refusal_raw refusal_status refusal_code refusal_at refusal_host refusal_retry_at key_wait_route=""
  # Through the currency check, not straight off the file — see the helper.
  refusal_raw="$(_remote_sync_engine_refusal_current "$team")"
  if [ -n "$refusal_raw" ]; then
    local refusal_file="$(_remote_sync_engine_refusal "$team")"
    refusal_status="$(_remote_read_config_field "$refusal_file" '$.status')"
    refusal_code="$(_remote_read_config_field "$refusal_file" '$.code')"
    refusal_at="$(_remote_read_config_field "$refusal_file" '$.at')"
    refusal_host="$(_remote_read_config_field "$refusal_file" '$.endpoint_host')"
    case "$refusal_code" in
      key-approval-required|key-import-required)
        key_wait_route="$(_remote_read_config_field "$refusal_file" '$.key_route')"
        case "$key_wait_route" in approval|checking|own) ;; *) key_wait_route="" ;; esac ;;
    esac
    if [ -n "$key_wait_route" ]; then
      _remote_key_wait_say_status "$team" "$cfg" "$key_wait_route" "$engine_state"
    elif [ "$refusal_code" = "over_capacity" ] && . "$SCRIPT_DIR/lib/storage-full-notice.sh"; then
      # Must not outlive the fault: an engine that has since stopped is
      # not still trying this push, so "full" would be a stale guess rather
      # than the last real answer the way an ordinary refusal's "stopped
      # because of this" is; and a team re-bound to a different server since
      # this was recorded is no longer asking the server that said it. Either
      # way this says nothing, rather than falling through to the generic
      # "refused" line below, which would be just as stale a claim.
      #
      # storage_full_detail (lib/storage-full-notice.sh, shared with
      # send.sh/inbox.sh) also applies the same currency check `status`
      # already runs for every other refusal kind above -- a push that has
      # since landed, or a newer cycle's own fresher refusal, both leave this
      # one behind even with the engine still running and the host unchanged.
      local refusal_detail
      if [ "$engine_state" = running ] \
        && [ "$refusal_host" = "$(_remote_endpoint_display "$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')" | sed -E 's#^[a-z][a-z0-9+.-]*://##')" ] \
        && refusal_detail="$(storage_full_detail "$team" "$CONNECTION_ROOT")"; then
        # The clause after the server's own sentence, if any, is either the
        # server's own words or nothing -- never a line of mine. "queued
        # messages go out when space frees" was mine and is gone.
        if [ -n "$refusal_detail" ]; then
          echo "		storage is full: $refusal_detail"
        else
          echo "		storage is full"
        fi
      fi
    elif [ "$refusal_status" = "429" ]; then
      # Not a refusal: the server asked this machine to slow down. The engine waits and asks again
      # by itself; nothing is dropped. The time is the one the engine wrote.
      refusal_retry_at="$(_remote_read_config_field "$refusal_file" '$.retry_at' 2>/dev/null)"
      case "$refusal_retry_at" in *[!0-9TZ:.-]*) refusal_retry_at="" ;; esac
      if [ -n "$refusal_retry_at" ] && [ "$refusal_retry_at" != "null" ]; then
        echo "		rate limited by the server, retrying at $refusal_retry_at; queued messages are kept"
      else
        echo "		rate limited by the server, retrying shortly; queued messages are kept"
      fi
    elif [ -n "$refusal_status" ] && [ "$refusal_status" != "null" ]; then
      echo "		refused: the server answered $refusal_status${refusal_code:+ $refusal_code} at $refusal_at"
      if [ "$refusal_status" = "404" ] && _remote_old_binding "$team"; then
        echo "		         $(_remote_reapprove_needed_line "$team")"
      elif [ -n "$refusal_host" ] && [ "$refusal_host" != "null" ]; then
        echo "		         that server is $refusal_host — what the answer means is theirs to say"
      fi
    fi
  fi
  _remote_escrow_pending_current "$team" "$engine_state" "$engine_pid" text
  # Named, one line each (the first few): which message, why. An unreadable record
  # reads as absent, like the refusal above.
  local skipped_file skipped_i skipped_id skipped_reason
  skipped_file="$(_remote_sync_engine_skipped "$team")"
  if [ -f "$skipped_file" ]; then
    for skipped_i in 0 1 2 3 4; do
      skipped_id="$(_remote_read_config_field "$skipped_file" "\$.rows[$skipped_i].id" 2>/dev/null)"
      { [ -n "$skipped_id" ] && [ "$skipped_id" != "null" ]; } || break
      skipped_reason="$(_remote_read_config_field "$skipped_file" "\$.rows[$skipped_i].reason" 2>/dev/null)"
      echo "		skipped: message $skipped_id could not be sent (push: $skipped_reason); the rest went through, and it is offered again"
    done
    skipped_id="$(_remote_read_config_field "$skipped_file" '$.rows[5].id' 2>/dev/null)"
    { [ -z "$skipped_id" ] || [ "$skipped_id" = "null" ]; } || echo "		skipped: and more (see $skipped_file)"
  fi
  # Whose read marks the server refused for now (#2467), one line each. The engine tries them
  # again by itself, so the line says there is nothing to run.
  # One sed and one sqlite3 for the whole list, however many members it names; an unreadable
  # record prints nothing, like the skipped one above.
  local paused_file paused_escaped paused_agent
  paused_file="$(_remote_sync_engine_read_paused "$team")"
  if [ -f "$paused_file" ]; then
    paused_escaped=$(LC_ALL=C sed "s/'/''/g" "$paused_file")
    # Each entry: agent, then its reason (none from older engines), then the last sequence sent,
    # tab-separated (a name cannot hold a control character; /bin/bash 3.2 does not split on \037).
    local paused_reason paused_above
    while IFS=$'\t' read -r paused_agent paused_reason paused_above; do
      [ -n "$paused_agent" ] || continue
      case "$paused_reason" in
        deferred)
          echo "		read marks for $paused_agent are waiting: they are split into more runs than the server keeps. They go out by themselves once the unread messages between them are read." ;;
        clipped)
          echo "		read marks for $paused_agent above $paused_above are not synced yet: they go out by themselves once the unread messages below them are read." ;;
        *)
          echo "		read marks for $paused_agent are paused: too many reads after an unread message. They resume by themselves once that message is read." ;;
      esac
    done <<EOF
$(agmsg_sqlite_mem "SELECT json_extract(value,'\$.agent')||char(9)||COALESCE(json_extract(value,'\$.reason'),'')||char(9)||COALESCE(json_extract(value,'\$.above'),'')
  FROM json_each(json_extract('$paused_escaped','\$.members'))
  WHERE json_valid('$paused_escaped') AND json_type(value,'\$.agent')='text';" 2>/dev/null)
EOF
  fi
  if [ "$binding_cipher" = "age-v1" ]; then
    if [ -n "$key_wait_route" ]; then
      printf '\t\t%s\n' "encryption: age-v1, but this computer may not hold the newest key"
    elif [ -n "$key_id" ] && [ "$key_id" != "null" ]; then
      # A key on disk is not a readable team: until the engine has configured
      # this team's sealed sync, it reads nothing.
      if [ -f "$(_remote_escrow_pending_file "$team")" ]; then
        # This machine's own connect stopped before the key reached the server, so
        # there is nothing to fetch: the same connect line finishes it.
        echo "		encryption: age-v1, key present but not yet sent to the server (nothing is read; to finish: remote.sh connect --endpoint <the same endpoint> $team)"
      elif [[ "$(_remote_last_fatal_message "$team")" == *"authenticated sync configuration is missing"* ]]; then
        echo "		encryption: age-v1, key present but the sealed sync is not configured (nothing is read; to try again: remote.sh escrow-install $team)"
      else
        echo "		encryption: age-v1, key present"
      fi
      final_unreadable="$(_remote_quarantine_final_count "$team")"
      if [ -n "$final_unreadable" ]; then
        echo "		messages not shown: $final_unreadable (sent with an older key after the key was changed)"
      fi
    else
      echo "		encryption: age-v1, local key missing"
    fi
  elif [ -n "$key_id" ] && [ "$key_id" != "null" ]; then
    echo "		encryption: none (local key is not used by this binding)"
  elif [[ "$write_allowed_ciphers" != *none* ]]; then
    echo "		encryption: required, no local key"
  else
    echo "		encryption: none"
  fi
  local credential_row
  while IFS= read -r credential_row; do
    [ -n "$credential_row" ] && echo "		$credential_row"
  done < <(_remote_credential_rows "$team" "$cred_doc")
  # What this team was bound to before, and when it was replaced (#849). The
  # archived binding is the only pointer back to that server's local sync rows
  # and keys, so a repair must not depend on the operator remembering the URL.
  #
  # Displayed through _remote_endpoint_display, which keeps scheme/host/port
  # and DROPS the path.
  # That means the printed form is NOT the value to reconnect with; the exact
  # endpoint stays in the team's config, and the trailing line says so instead
  # of pretending the display is it.
  #
  # One JSON object per row, NOT tab-separated fields: validateEndpoint now
  # refuses raw control bytes, but a binding written by an OLDER version can
  # hold an endpoint carrying them, and the archive keeps whatever the binding
  # held. JSON escapes every byte below 0x20, so a row is one line whatever
  # the endpoint contains; the per-field extraction below re-reads each row as
  # JSON, and the printed values are additionally stripped of control bytes so
  # nothing steers the terminal.
  local prev_row prev_endpoint prev_replaced prev_any=0
  while IFS= read -r prev_row; do
    [ -n "$prev_row" ] || continue
    prev_endpoint="$(_remote_sql \
      "SELECT json_extract('$(printf '%s' "$prev_row" | LC_ALL=C sed "s/'/''/g")', '\$.e');")"
    prev_replaced="$(_remote_sql \
      "SELECT json_extract('$(printf '%s' "$prev_row" | LC_ALL=C sed "s/'/''/g")', '\$.a');")"
    prev_endpoint="$(_remote_endpoint_display "$prev_endpoint")"
    prev_endpoint="${prev_endpoint//[[:cntrl:]]/}"
    prev_replaced="${prev_replaced//[[:cntrl:]]/}"
    prev_any=1
    echo "		previous: was bound to $prev_endpoint until $prev_replaced"
  done < <(_remote_sql \
    "SELECT json_object('e', json_extract(value, '\$.endpoint'),
                        'a', coalesce(json_extract(value, '\$.replaced_at'), 'an unrecorded time'))
       FROM json_each(coalesce(json_extract('$(LC_ALL=C sed "s/'/''/g" "$cfg")', '\$.previous_bindings'), '[]'));")
  if [ "$prev_any" -eq 1 ]; then
    echo "		          to restore one, reconnect to its full endpoint — it is kept under previous_bindings in this team's config.json, and is not printed here because it can embed the access token"
  fi
}

# _remote_status_json_one <team> — prints one JSONL object for <team>'s
# binding. Return code carries which of two different answers a caller got
# (#650): 1 means the team has never been connected (no config, or a valid
# config with no remote_binding) -- ordinary, matches _remote_status_one's
# own gate. 2 means the team's config could not actually be read (its lock
# could not be acquired, or its file exists but is not parseable JSON) --
# a FAILURE distinct from "never connected", because a caller enumerating
# every locally-known team (e.g. deciding what to back up) must not treat a
# team it failed to read as identical to one that was genuinely never bound.
#
# Strict, machine-consumed ABI (ADR 0007 addendum): a cloud/self-hosted
# driver correlates this against its own operation-status record to decide
# whether a given connect attempt is the one that actually committed, or a
# stale retry against an already-superseded binding — so the field set and
# "null on unknown" contract are load-bearing, not just a debugging aid.
# credential_id/server_instance_id/remote_team_id are opaque ids, never the
# credential itself — this stays exactly as secret-free as the human-text
# status output above.
#
# Reads config.json exactly ONCE (delta review, ported from
# feat/remote-connect-onboarding) — six independent
# `_remote_read_config_field` calls would each independently re-open the
# file from disk; a concurrent disconnect/reconnect/force-rebind's atomic
# rename could swap in a new version in between any two of those six reads,
# so the assembled object could mix fields from two different on-disk
# versions that never actually coexisted at any instant — a real defect for
# a strict ABI another process correlates fields against (unlike the
# human-text status path above, which is read for a person to glance at and
# where this same multi-read shape is only cosmetically stale, not a spec
# violation). Also acquired under the team's own write lock, so the single
# read can't land mid-write either. All fields are derived from that one
# in-memory snapshot by a single python parse — not hand-rolled string
# concatenation, since this is a strict schema a driver parses and a value
# containing a quote/backslash must not silently produce malformed JSON the
# way E3's hand-rolled credential escaping once did.
_remote_status_json_one() {
  local team="$1" cfg raw engine_state engine_pid
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || return 1

  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 2
  raw="$(cat "$cfg" 2>/dev/null)"
  agmsg_lock_release

  # Authoritative shape gate (review, #650): the same _remote_config_shape_ok
  # the human-text path uses, called here against the already-locked-read
  # $raw rather than re-reading the file. Python's own json.loads/isinstance
  # below stays as defensive-only belt-and-suspenders after this -- it should
  # never actually trigger once this has passed, but a shell string escape
  # and a SQLite JSON parser are not literally the same implementation as
  # Python's, so it stays rather than assuming they can never disagree.
  _remote_config_shape_ok "$raw" || return 2

  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team")
  # THE SURFACE AN AGENT READS (#773).
  #
  # Someone asks their agent "why isn't this syncing?" and the agent has to be
  # able to answer. `/agmsg remote status` runs this with `--json`, and it is
  # the only thing an agent consults about the engine — so the refusal has to
  # be here, not only in a line a human reads.
  #
  # Passed as a whole file rather than as parsed fields: whatever the engine
  # recorded is what the reader gets, and adding a field there does not need a
  # change here.
  # Same currency check as the human line, from the same helper: the two must
  # not be able to disagree about whether a refusal still stands.
  local refusal_raw skipped_raw=""
  refusal_raw="$(_remote_sync_engine_refusal_current "$team")"
  [ ! -f "$(_remote_sync_engine_skipped "$team")" ] || skipped_raw="$(cat "$(_remote_sync_engine_skipped "$team")" 2>/dev/null || true)"
  # Only a team that syncs on demand carries sync_mode and fetch; an engine team's
  # object is exactly what it was.
  local fetch_raw="" fetch_mode="" fetch_error=""
  if [ "$(_remote_team_sync_mode "$team")" = fetch ]; then
    fetch_mode=1
    fetch_raw="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/fetch-status.mjs" "$team" --json 2>&1)" || {
      fetch_error="$(printf '%s\n' "$fetch_raw" | { grep -m1 -iE 'error' || head -n 1; } | cut -c1-200)"; [ -n "$fetch_error" ] || fetch_error="the reader failed with no message"
      fetch_raw=""
    }
  fi
  # Under agmsgd mode the engine is agmsgd's: its state and pid come from the supervisor's
  # state file (the source `sync status` reads), and engine_runner names who runs it.
  local runner="" view_json=""
  if [ -z "$fetch_mode" ]; then
    if _remote_mode_is_agmsgd; then
      runner=agmsgd
      # Read by the one python below, which also builds the object. The view is asked once per run
      # for every team, so this adds no process per team.
      view_json="$(_remote_agmsgd_view "$team" json)"
    else
      runner=standalone
    fi
  fi
  local reading_json=""
  if [ "$engine_state" = running ] || [ "$runner" = agmsgd ]; then
    if [ "$runner" = agmsgd ]; then
      reading_json="$(agmsg_read_before_send "$team" json)"
    else
      reading_json="$(agmsg_read_before_send "$team" json "$engine_pid")"
    fi
  fi
  local escrow_pending_json=""
  if [ -f "$CONNECTION_ROOT/run/remote-sync.$team.escrow-pending.json" ]; then
    escrow_pending_json="$(_remote_escrow_pending_current "$team" "$engine_state" "$engine_pid" json)"
  fi
  local credential_json
  credential_json="$(_remote_credential_info "$team")"
  printf '%s' "$raw" | OLD_KEY_COUNT="$(_remote_quarantine_final_count "$team")" READING_JSON="$reading_json" ESCROW_PENDING_JSON="$escrow_pending_json" CREDENTIAL_JSON="$credential_json" ENGINE_RUNNER="$runner" VIEW_JSON="$view_json" REFUSAL_JSON="$refusal_raw" SKIPPED_JSON="$skipped_raw" FETCH_JSON="$fetch_raw" FETCH_MODE="$fetch_mode" FETCH_ERROR="$fetch_error" python3 -c '
import json, os, re, shlex, sys
team, engine_state, engine_pid_text = sys.argv[1:4]
try:
    cfg = json.loads(sys.stdin.read())
except Exception:
    sys.exit(2)
if not isinstance(cfg, dict):
    sys.exit(2)
def shown_endpoint(value):
    if not isinstance(value, str):
        return value
    scheme, rest = "", value
    if "://" in value:
        scheme, rest = value.split("://", 1)
        scheme += "://"
    rest = re.split(r"[/?#]", rest, maxsplit=1)[0]
    return scheme + rest.rsplit("@", 1)[-1]
binding = cfg.get("remote_binding")
if not isinstance(binding, dict) or not binding.get("connected_at"):
    sys.exit(1)
state = "disconnected" if binding.get("disconnected_at") else "active"
engine_pid = int(engine_pid_text) if engine_pid_text else None
if os.environ.get("ENGINE_RUNNER") == "agmsgd":
    # agmsgd runs the engine: state and pid are the supervisor view values (unknown when the
    # view could not be read), not the unit or pidfile ones.
    try:
        view = json.loads(os.environ.get("VIEW_JSON") or "null")
        engine_state = str(view["engine_state"])
        engine_pid = view["engine_pid"] if isinstance(view["engine_pid"], int) else None
    except Exception:
        engine_state, engine_pid = "unknown", None
if state == "disconnected":
    engine_state = "stopped"
    engine_pid = None
try:
    refusal = json.loads(os.environ.get("REFUSAL_JSON") or "null")
except Exception:
    refusal = None
if not isinstance(refusal, dict):
    refusal = None
try:
    skipped = json.loads(os.environ.get("SKIPPED_JSON") or "null")
except Exception:
    skipped = None
skipped = skipped.get("rows") if isinstance(skipped, dict) and isinstance(skipped.get("rows"), list) and skipped["rows"] else None
try:
    fetch = json.loads(os.environ.get("FETCH_JSON") or "null")
except Exception:
    fetch = None
if not isinstance(fetch, dict):
    fetch = None
status = {
    "local_team": team,
    # The stored path is not printed: scheme and host[:port] only, the form
    # _remote_endpoint_display gives every other message.
    "endpoint": shown_endpoint(binding.get("endpoint")),
    "server_instance_id": binding.get("server_instance_id"),
    "remote_team_id": binding.get("remote_team_id"),
    "credential_id": binding.get("credential_id"),
    "state": state,
    "engine_state": engine_state,
    "engine_pid": engine_pid,
    # null when the server has refused nothing, or when what was recorded
    # cannot be read. An unreadable record is reported as absent rather than
    # guessed at; the human line above is derived from the same file.
    "refusal": refusal,
    # The rows left out of the push (position, id, reason, first_seen, count),
    # null when none, or when the record cannot be read.
    "skipped": skipped,
}
if refusal and refusal.get("code") in ("key-approval-required", "key-import-required"):
    route = refusal.get("key_route")
    if route in ("approval", "checking", "own"):
        status["key_status"] = {
            "state": {"approval": "approval_required", "checking": "checking", "own": "handoff_required"}[route],
            "command": "bash " + shlex.quote(sys.argv[4]) + " escrow-install " + shlex.quote(team) if route == "approval" else None,
        }
        if route == "own" and binding.get("team_mode") != "own":
            status["key_status"]["state"] = "checking"
            status["key_status"]["handoff_if_own_key"] = True
try:
    reading = json.loads(os.environ.get("READING_JSON") or "null")
except ValueError:
    reading = None
if isinstance(reading, dict) and engine_state == "running":
    status["read_before_send"] = reading
# Messages sealed with a key older than the one in force at their place: final, never
# blocking. Always present, 0 when none; a missing key is reported elsewhere.
status["messages_sealed_with_older_key"] = int(os.environ["OLD_KEY_COUNT"]) \
    if os.environ.get("OLD_KEY_COUNT", "").isdigit() else 0
try:
    escrow_pending = json.loads(os.environ.get("ESCROW_PENDING_JSON") or "null")
except ValueError:
    escrow_pending = None
if isinstance(escrow_pending, dict) and engine_state == "running":
    status["escrow_publish_pending"] = escrow_pending
if os.environ.get("ENGINE_RUNNER"):
    status["engine_runner"] = os.environ["ENGINE_RUNNER"]
# The device credential, when this install holds one: the device id, how long the cached token
# is good, and the last refusal of the token exchange. Never the token itself.
try:
    credential = json.loads(os.environ.get("CREDENTIAL_JSON") or "null")
except ValueError:
    credential = None
if isinstance(credential, dict) and credential.get("device_id"):
    status["device_id"] = credential.get("device_id")
    status["token_valid_until"] = credential.get("token_valid_until")
    status["credential_state"] = credential.get("state") or "ok"
if os.environ.get("FETCH_MODE"):
    status["sync_mode"] = "fetch"
    status["fetch"] = {k: v for k, v in fetch.items() if k != "mode"} if fetch is not None else None
    if fetch is None:
        # the reader failed or answered nothing readable: say so, never an empty success
        status["fetch_error"] = os.environ.get("FETCH_ERROR") or "the fetch status could not be read"
print(json.dumps(status, sort_keys=True))
' "$team" "$engine_state" "$engine_pid" "$SKILL_DIR/scripts/remote.sh"
}

cmd_status() {
  # Asked once, here, in the main shell (a $( ) would lose the cache): one node process for
  # every team in agmsgd mode, none otherwise.
  if _remote_mode_is_agmsgd; then _remote_agmsgd_view_load; fi
  local team="" json=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --json) json=1; shift ;;
      *) team="$1"; shift ;;
    esac
  done

  if [ -n "$team" ]; then
    agmsg_validate_team_name "$team" || exit 1
    local rc=0
    if [ "$json" -eq 1 ]; then
      _remote_status_json_one "$team" || rc=$?
    else
      _remote_status_one "$team" || rc=$?
    fi
    case "$rc" in
      0) : ;;
      2) echo "agmsg: team '$team' could not be read -- its config exists but could not be parsed (or its lock could not be acquired -- doctor.sh lists registry locks with no holder record and prints the rmdir line); connection state is unknown, not confirmed unconnected (#650)" >&2; exit 2 ;;
      *) echo "agmsg: team '$team' has never been connected" >&2; exit 1 ;;
    esac
    return
  fi

  local any=0 t
  if [ ! -d "$TEAMS_DIR" ]; then
    [ "$json" -eq 1 ] || echo "No teams found."
    return
  fi
  local rc
  for t in "$TEAMS_DIR"/*/; do
    [ -d "$t" ] || continue
    t="$(basename "$t")"
    if [ "$json" -eq 1 ]; then
      rc=0; _remote_status_json_one "$t" || rc=$?
      case "$rc" in
        0) any=1 ;;
        # #650: absence of a line must mean "never connected", nothing else --
        # a team whose config could not be read gets an explicit line instead
        # of silently vanishing from what a caller treats as the full set.
        2) python3 -c 'import json, sys; print(json.dumps({"local_team": sys.argv[1], "state": "unreadable"}))' "$t"
           any=1 ;;
      esac
    else
      rc=0; _remote_status_one "$t" || rc=$?
      case "$rc" in
        0) any=1 ;;
        2) echo "$t	could not be read (config exists but could not be parsed) (#650)"
           any=1 ;;
      esac
    fi
  done
  if [ "$any" -ne 1 ] && [ "$json" -ne 1 ]; then
    echo "No teams are connected."
  fi
  [ "$json" -eq 1 ] || _remote_duet_backup_line
}

# On a Claude Duet container: when this install was last backed up (see
# scripts/lib/duet-backup.sh). Prints nothing on any other terminal.
_remote_duet_backup_line() {
  local ts="" when=""
  # shellcheck source=lib/duet-backup.sh
  source "$SCRIPT_DIR/lib/duet-backup.sh" 2>/dev/null || return 0
  agmsg_duet_terminal_active "$SKILL_DIR" || return 0
  { IFS= read -r ts < "$SKILL_DIR/run/duet-backup-last"; } 2>/dev/null || true
  case "$ts" in ''|*[!0-9]*) echo "Backup: none yet (to $(agmsg_duet_backup_root "$SKILL_DIR"))"; return 0 ;; esac
  when="$(date -u -d "@$ts" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$ts" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo "$ts")"
  echo "Backup: last good at $when (to $(agmsg_duet_backup_root "$SKILL_DIR"))"
}

# --- sync lifecycle --------------------------------------------------------

# Literal, char-by-char digit check -- not a `case ... [0-9]*)` bracket
# expression. A bracket expression's character class is the CALLER's locale,
# not this file's, and some locales widen it past ASCII (full-width digits
# among them); `test =` against an explicit alphabet is locale- and
# nocasematch-proof on both interpreters, the same reasoning
# self-identity.sh's _agmsg_self_chars_in_set documents (kept local here
# rather than sourcing that file, since nothing else in this script needs
# it).
_remote_ceiling_is_plain_digits() {   # <string>
  # n=${#s} is its own statement, not part of the `local` line above it: under
  # `set -u`, a later name in one `local ... =` list that reads an earlier
  # one's value sees it as still-unbound (measured), the same reason
  # self-identity.sh's _agmsg_self_chars_in_set splits them too.
  local s="${1-}" alphabet="0123456789" m=10 i=0 j c found n
  n=${#s}
  [ "$n" -gt 0 ] || return 1
  while [ "$i" -lt "$n" ]; do
    c="${s:$i:1}"
    found=""
    j=0
    while [ "$j" -lt "$m" ]; do
      [ "$c" = "${alphabet:$j:1}" ] && { found=1; break; }
      j=$((j + 1))
    done
    [ -n "$found" ] || return 1
    i=$((i + 1))
  done
  return 0
}

# A local, read-only peek at whether this team has anything #1284's reprocess
# would attempt -- no network. cmd_sync_start's automatic call (below) uses
# this to skip the health check and capabilities fetch reprocessCycle always
# opens with, on the overwhelmingly common case of nothing pending, rather
# than pay a round trip against the server on every single engine start --
# including a start driven by a test double that answers nothing. An
# unconditional call here hung the fake-node engine-start suite, which never
# expects sync start to make a network call at all.
#
# Three outcomes, not two: a confirmed zero and a check that
# could not run are different facts, and collapsing them into one "nothing to
# do" used to let an unreadable local state skip reprocessing in silence.
#   0  confirmed rows pending.
#   1  confirmed nothing pending: no store path exists at all, or the table
#      was never created -- both mean quarantine was never written, not that
#      reading it failed. Nothing existing at the path is a fact this can
#      read, not a read that failed, so it is 1 (confirmed), not 2.
#   2  could not determine (a non-sqlite driver, for which this pre-check has
#      no way to read local state; something at the store path that is not a
#      plain, readable file -- a directory, a FIFO, a permissions problem;
#      or a query against an existing store/table that itself failed). Names
#      what could not be read on stderr, together
#      with the command to check by hand. The caller does NOT fall through to
#      the real reprocess here: that reopened the exact hang this local check
#      exists to avoid (a test double with no server behind it), so 2 skips
#      the automatic reprocess the same as 1 -- the difference is only that 2
#      says so, on stderr, rather than passing in silence.
_remote_quarantine_has_malformed() {
  local team="$1" store_path="" count="" team_lit driver="" fix_hint
  fix_hint="run it by hand: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") reprocess $(agmsg_shq "$team")"
  # Every reassignment below is guarded with `|| name=""`: this runs under
  # `set -e`, and a PLAIN reassignment of an already-`local`-declared name
  # (unlike `local name=$(...)`) DOES trip errexit on a failing command
  # substitution -- measured directly; without the guard, a genuinely
  # unreadable store did not reach any of the `case` branches below at all,
  # it took the whole sourcing script down with sqlite3's own exit code.
  driver="$(agmsg_storage_driver 2>/dev/null)" || driver="unknown"
  [ -n "$driver" ] || driver="unknown"
  if [ "$driver" != sqlite ]; then
    echo "agmsg: local quarantine pre-check does not support storage driver '$driver' for '$team'; $fix_hint" >&2
    return 2
  fi
  store_path="$(agmsg_storage_dir 2>/dev/null)" || store_path=""
  if [ -z "$store_path" ]; then
    echo "agmsg: cannot resolve the local store directory for '$team'; $fix_hint" >&2
    return 2
  fi
  store_path="$store_path/teams/$team/messages.db"
  # Nothing AT ALL there is a fact, not an unreadable one: a team with no
  # local store has no rows of any kind, quarantine included, so "nothing
  # pending" is simply true here, the same as a store whose sync_quarantine
  # table was never created below. Something at that path that is not a
  # plain, readable file (a directory, a FIFO, a permissions problem) is a
  # DIFFERENT fact -- this cannot say there is nothing there, only that it
  # cannot read what there is -- so that case is 2, named, not a silent 1.
  [ -e "$store_path" ] || return 1
  if [ ! -f "$store_path" ] || [ ! -r "$store_path" ]; then
    echo "agmsg: local store '$store_path' for '$team' is not a readable regular file; $fix_hint" >&2
    return 2
  fi
  count="$(agmsg_sqlite "$store_path" \
    "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_quarantine';" \
    2>/dev/null | LC_ALL=C tr -d '\r')" || count=""
  case "$count" in
    1) ;;
    0) return 1 ;;
    *)
      echo "agmsg: cannot inspect local store '$store_path' for '$team'; $fix_hint" >&2
      return 2
      ;;
  esac
  team_lit="'$(printf '%s' "$team" | LC_ALL=C sed "s/'/''/g")'"
  count="$(agmsg_sqlite "$store_path" \
    "SELECT COUNT(*) FROM sync_quarantine WHERE local_team=$team_lit AND status='malformed';" \
    2>/dev/null | LC_ALL=C tr -d '\r')" || count=""
  case "$count" in
    ''|*[!0-9]*)
      echo "agmsg: cannot read quarantine state from local store '$store_path' for '$team'; $fix_hint" >&2
      return 2
      ;;
    0) return 1 ;;
    *) return 0 ;;
  esac
}

# Count of this team's stored rows refused because they were sealed with a key OLDER
# than the one in force at their place. They are final (no key makes them readable
# here, so they never block), and status says how many. Rows waiting for a missing
# key are never counted here. The storage driver answers it (every driver, whichever
# store file or partition the team uses): one driver process per call, read only. A
# driver without the operation, or any failure, prints nothing, and status goes on.
_remote_quarantine_final_count() {
  local team="$1" cfg server remote protocol out count
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || return 0
  # A row can only be "older than the key in force" where a key change is known here:
  # a key_rotated line in the roster journal, or an epoch revision above the first in the
  # team config (key.sh gives the first epoch revision 0 and writes it twice, as
  # remote_key.current and remote_key.epochs[0]; every later epoch has a higher number; a
  # computer that started above a change holds one and may have no journal line).
  # Anywhere else the answer is 0 without a process. Read with the shell's own read and
  # a regular expression: no command substitution, no dirname, and nothing quadratic
  # (a prefix cut or a replace over the whole text is, in bash 3.2).
  local _kc_text _kc_known=0 _kc_re='"epoch_revision"[[:space:]]*:[[:space:]]*"?0*[1-9]'
  if [ -f "${cfg%/*}/roster.jsonl" ]; then
    IFS= read -r -d '' _kc_text < "${cfg%/*}/roster.jsonl" || true
    case "$_kc_text" in *'"key_rotated"'*) _kc_known=1 ;; esac
  fi
  if [ "$_kc_known" = 0 ]; then
    IFS= read -r -d '' _kc_text < "$cfg" || true
    [[ "$_kc_text" =~ $_kc_re ]] && _kc_known=1
  fi
  if [ "$_kc_known" = 0 ]; then
    # A computer that started above a change (unlock or escrow) holds its epochs in the
    # sync configuration kept with the store, not in the team config.
    local _kc_sync
    _kc_sync="$(_remote_sync_config_file "$team")"
    if [ -f "$_kc_sync" ]; then
      IFS= read -r -d '' _kc_text < "$_kc_sync" || true
      [[ "$_kc_text" =~ $_kc_re ]] && _kc_known=1
    fi
  fi
  [ "$_kc_known" = 1 ] || return 0
  # The three binding fields in ONE read (one sqlite process, not three).
  local ids
  ids="$(_remote_sql "SELECT json_extract(j,'\$.remote_binding.server_instance_id') || ' ' ||
    json_extract(j,'\$.remote_binding.remote_team_id') || ' ' ||
    json_extract(j,'\$.remote_binding.protocol_version')
    FROM (SELECT CAST(readfile('$(agmsg_sql_readfile_path "$cfg")') AS TEXT) AS j);" 2>/dev/null)" || return 0
  # shellcheck disable=SC2086
  set -- $ids
  server="${1:-}"; remote="${2:-}"; protocol="${3:-}"
  [ -n "$server" ] && [ -n "$remote" ] && [ -n "$protocol" ] || return 0
  out="$(bash "$SCRIPT_DIR/internal/storage-sync-driver.sh" final-count \
    "$team" "$server" "$remote" "$protocol" </dev/null 2>/dev/null)" || return 0
  count="$(printf '%s' "$out" | sed -n 's/.*"count":\([0-9][0-9]*\).*/\1/p' | head -n 1)"
  case "$count" in ''|0) return 0 ;; esac
  printf '%s' "$count"
}

# Re-evaluates quarantine rows this client's own earlier parser could not
# understand (unknown kind, invalid roster mutation, ...) against the CURRENT
# parser (#1284). A parser only gets newer through an update, and an update
# always restarts the engine (#963), so this is called from cmd_sync_start on
# every path that is about to (re)start it; it is also available by hand,
# without restarting anything, as `remote.sh reprocess <team>`. Idempotent:
# nothing pending is a normal, cheap 0-row outcome, not an error, and this
# never touches the transport cursor or read frontier (storage_sync_reprocess
# does not either) -- an imported row lands as unread through the ordinary
# oracle, same as any other pull.
_remote_reprocess_team() {
  local team="$1" out pending pending_count result reprocessed imported unrecoverable
  out="$(bash "$SCRIPT_DIR/remote-sync.sh" reprocess --team "$team" --scope malformed 2>&1)" || {
    printf '%s\n' "$out" >&2
    echo "agmsg: reprocess failed for '$team'" >&2
    return 1
  }
  pending="$(printf '%s\n' "$out" | grep '"event":"reprocess.pending"' | tail -1)"
  if [ -n "$pending" ]; then
    pending_count="$(_remote_json_field "$pending" '$.count')"
    case "$pending_count" in
      ''|0) ;;
      *) echo "agmsg: $pending_count quarantined row(s) will come back as unread" ;;
    esac
  fi
  result="$(printf '%s\n' "$out" | grep '"event":"reprocess.complete"' | tail -1)"
  [ -n "$result" ] || {
    echo "agmsg: reprocess produced no completion result for '$team'" >&2
    return 1
  }
  reprocessed="$(_remote_json_field "$result" '$.count')"
  imported="$(_remote_json_field "$result" '$.imported_count')"
  case "$reprocessed" in ''|*[!0-9]*) reprocessed=0 ;; esac
  case "$imported" in ''|*[!0-9]*) imported=0 ;; esac
  unrecoverable=$((reprocessed - imported))
  echo "quarantine: reprocessed=$reprocessed imported=$imported unrecoverable=$unrecoverable pending=$unrecoverable"
}

# Per-team sync mode: `engine` (the resident engine, today's default) or `fetch`
# (syncs on demand; nothing runs in the background). Stored next to the team's
# other sync state, 0600, and not in the authenticated team config. Line 1 is the
# mode; line 2, when present, says how the team was started ("from-now", or
# "full: <reason>" when --sync fetch fell back to a full pull). Absent or
# unreadable is `engine`.
_remote_team_mode_file() { printf '%s' "$CONNECTION_ROOT/run/remote-sync.$1.mode"; }

_remote_team_sync_mode() {
  local file mode=""
  file="$(_remote_team_mode_file "$1")"
  [ -f "$file" ] && { IFS= read -r mode < "$file" || true; }
  mode="${mode%$'\r'}"
  [ "$mode" = fetch ] && printf 'fetch' || printf 'engine'
}

# _remote_team_sync_mode_write <team> <fetch|engine> [<how started>]
# Returns non-zero, and says why, when the record could not be saved. The
# destination must be absent or a regular file: `mv` onto a directory would move
# the temporary file INTO it and still succeed, leaving the mode unsaved.
_remote_team_sync_mode_write() {
  local team="$1" mode="$2" how="${3:-}" file saved=""
  file="$(_remote_team_mode_file "$team")"
  mkdir -p "$CONNECTION_ROOT/run" 2>/dev/null || { echo "agmsg: could not create the run directory for the sync mode of '$team'" >&2; return 1; }
  if [ -e "$file" ] || [ -L "$file" ]; then
    if [ -L "$file" ] || [ ! -f "$file" ]; then
      echo "agmsg: the sync mode record of '$team' is not a regular file; nothing was changed" >&2
      return 1
    fi
  fi
  ( umask 077
    if [ -n "$how" ]; then printf '%s\n%s\n' "$mode" "$how"; else printf '%s\n' "$mode"; fi > "$file.$$" ) 2>/dev/null &&
    mv -f "$file.$$" "$file" 2>/dev/null || { rm -f "$file.$$" 2>/dev/null; echo "agmsg: could not save the sync mode of '$team'" >&2; return 1; }
  # Read back: what is on disk is what was asked for.
  [ -f "$file" ] && { IFS= read -r saved < "$file" || true; }
  [ "${saved%$'\r'}" = "$mode" ] || { echo "agmsg: the sync mode of '$team' did not take; nothing was started" >&2; return 1; }
}

# _remote_team_switch_mode <team> <fetch|engine> [<how started>]
# The one path every change of a team's sync mode takes (connect, pull,
# sync-mode). Under the team lock, so a concurrent start cannot slip in between:
# going to fetch stops a running engine and checks it is gone before the record
# is written, and a record that cannot be written leaves the team as it was.
# The caller starts no engine after a failure.
_remote_team_switch_mode() {
  local team="$1" want="$2" how="${3:-}" engine_state engine_pid systemd_state systemd_pid rc=0
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  if [ "$want" = fetch ]; then
    if ! _remote_mode_is_agmsgd; then
      IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
      case "$systemd_state" in
        running|starting|inactive|unknown)
          echo "agmsg: systemd owns team '$team'; stop the user unit first. The sync mode was not changed" >&2
          agmsg_lock_release; return 1 ;;
      esac
      IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
      if [ "$engine_state" = "running" ]; then
        _remote_sync_engine_stop "$team" || true
        IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
        if [ "$engine_state" = "running" ]; then
          echo "agmsg: sync engine pid $engine_pid for '$team' did not stop; the sync mode was not changed" >&2
          agmsg_lock_release; return 1
        fi
      fi
    fi
  fi
  _remote_team_sync_mode_write "$team" "$want" "$how" || rc=1
  agmsg_lock_release
  return "$rc"
}

# The line every command that would start or stop an engine says for a fetch team.
_remote_fetch_team_note() { echo "Team '$1' syncs on demand; nothing runs in the background."; }

# The mode file the sync supervisor in agmsgd reads: `agmsgd` (agmsgd runs the engine)
# or `standalone` (the default: engines are started as before). Anything else, or no
# file, is standalone.
# Read once per run, in the main shell at dispatch (no subshell, no head/tr per call); a command
# that writes the file sets the cache itself.
_remote_prime_sync_mode() {
  local mode=""
  if [ -f "$SKILL_DIR/run/sync-mode" ]; then
    IFS= read -r mode < "$SKILL_DIR/run/sync-mode" || true
    mode="${mode//[ $'\r']/}"
  fi
  if [ "$mode" = "agmsgd" ]; then _REMOTE_SYNC_MODE_CACHE=agmsgd; else _REMOTE_SYNC_MODE_CACHE=standalone; fi
}
# True when the sync mode is agmsgd. No subshell: it reads (and primes) the per-run cache.
_remote_mode_is_agmsgd() {
  [ -n "${_REMOTE_SYNC_MODE_CACHE:-}" ] || _remote_prime_sync_mode
  [ "$_REMOTE_SYNC_MODE_CACHE" = agmsgd ]
}
_remote_sync_mode() {
  [ -n "${_REMOTE_SYNC_MODE_CACHE:-}" ] || _remote_prime_sync_mode
  echo "$_REMOTE_SYNC_MODE_CACHE"
}

# The agmsgd view of every connected team, asked once per run (one node process, however many
# teams): lines `<team><TAB>json|text<TAB>...`. `_remote_agmsgd_view <team> <json|text>` prints a team's.
_remote_agmsgd_view_load() {
  [ -n "${_REMOTE_AGMSGD_VIEW_LOADED:-}" ] && return 0
  _REMOTE_AGMSGD_VIEW_LOADED=1
  _REMOTE_AGMSGD_VIEW="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/sync-view.mjs" all 2>/dev/null)" || _REMOTE_AGMSGD_VIEW=""
}
_remote_agmsgd_view() {
  local want_team="$1" want_kind="$2" row_team row_kind row_value
  _remote_agmsgd_view_load
  while IFS=$'\t' read -r row_team row_kind row_value; do
    [ "$row_team" = "$want_team" ] && [ "$row_kind" = "$want_kind" ] && printf '%s\n' "$row_value"
  done <<< "$_REMOTE_AGMSGD_VIEW"
  return 0
}

# Under agmsgd mode `sync start|stop|restart|status` are views onto agmsgd: they read
# its state files and leave it a request file. They never start an engine themselves.
# A third argument (--after-daemon-start) is passed on to the view.
_remote_sync_view() {
  local action="$1" team="${2:-}" flag="${3:-}" node_bin
  [ -n "$team" ] || { echo "Usage: remote.sh sync $action <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  case "$action" in start|restart|request-restart) _remote_record_ca_paths "$team" ;; esac
  node_bin="$(agmsg_resolve_node)"
  local rc=0
  "$node_bin" "$SCRIPT_DIR/internal/sync-view.mjs" "$action" "$team" $flag || rc=$?
  # The view says agmsgd is not running; when agmsgd cannot run here at all (an
  # old Node, no user services), say why, so `agmsg daemon start` is not the
  # first place the reason shows up. Read-only, and only on this failure.
  if [ "$rc" -ne 0 ] && { [ "$action" = start ] || [ "$action" = restart ]; }; then
    local offer
    # AGMSG_TEST_DAEMON_OFFER: test-only, so a test needs no daemon; not a user setting.
    offer="${AGMSG_TEST_DAEMON_OFFER:-$(bash "$SCRIPT_DIR/agmsg" daemon offer claude-code 2>/dev/null | head -n 1)}"
    case "$offer" in
      agmsgd=unavailable\ reason=*|agmsgd=not-running\ reason=*)
        echo "  why: ${offer#* reason=}" >&2 ;;
    esac
  fi
  return "$rc"
}

# Where agmsgd stands, read the way `agmsg daemon offer` reads it: off = it was not turned on
# (daemon_intent is not "on", or there is no install record), down = turned on but not
# confirmed running (crashed, never started this boot), up = running. One sqlite read, plus
# the daemon's own heartbeat check when it is turned on.
_remote_agmsgd_health() {
  local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
  # shellcheck source=lib/daemon-state.sh
  source "$SCRIPT_DIR/lib/daemon-state.sh" 2>/dev/null || { echo off; return 0; }
  agmsg_daemon_read_state
  if [ "${AGMSGD_DESIRED:-unknown}" = unknown ]; then
    # The install record could not be read: not "turned off". agmsgd is tried first.
    echo "agmsg: could not read whether agmsgd is turned on; trying agmsgd first" >&2
    echo down
  elif [ "${AGMSGD_DESIRED:-unknown}" != on ]; then echo off
  elif [ "${AGMSGD_HEALTH:-}" = ready ]; then echo up
  else echo down; fi
}

# ---- hand-over of a running engine to agmsgd ---------------------------------------
#
# Under agmsgd mode the engine for a team is agmsgd's. This moves a team there without
# a second writer: a record is written BEFORE the
# engine is touched (so a stop that stalls or a crash is resumable and `status` can say
# "pending"), the old engine is ended by the existing stop path, and only then does the
# supervisor's own check (no live foreign engine for the team) let it start its own. An
# engine that does not release keeps serving; nothing is killed beyond what the stop
# path already does, and running this again finishes the job.
_remote_handover_record() {
  local team="$1" state="$2" old_pid="${3:-}" reason="${4:-}" launchers="${5:-}" dir file now
  dir="$CONNECTION_ROOT/run/sync-handover"
  file="$dir/$team.json"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  ( umask 077; mkdir -p "$dir" ) 2>/dev/null || return 1
  case "$old_pid" in ''|*[!0-9]*) old_pid="null" ;; esac
  # The launchers this hand-over disabled and what each was before, kept so that going back
  # to standalone can say how to restore them. Read from the existing record when none is
  # passed, so a later step does not lose them.
  # The FIRST recorded state is kept while the hand-over is pending: a retry sees the unit
  # already disabled, and must not overwrite "it was enabled" with "it is not". Once the
  # hand-over is done, or the install went back to standalone ("reverted"), the next one
  # records fresh -- except that a "done" record is kept when the new look shows nothing to
  # record (unit already off), so running it again does not forget what was disabled.
  local existing="" existing_state=""
  if [ -f "$file" ]; then
    existing="$(sed -n 's/.*"launchers":\(\[[^]]*\]\).*/\1/p' "$file" 2>/dev/null | head -n 1)"
    existing_state="$(sed -n 's/.*"state":"\([a-z]*\)".*/\1/p' "$file" 2>/dev/null | head -n 1)"
  fi
  if [ -n "$existing" ] && [ "$existing" != "[]" ]; then
    case "$existing_state" in
      pending) launchers="$existing" ;;
      done) case "$launchers" in *'"enabled":"yes"'*|*'"active":"yes"'*) ;; *) launchers="$existing" ;; esac ;;
    esac
  fi
  [ -n "$launchers" ] || launchers="[]"
  # reason is always one of this file's own fixed strings
  ( umask 077; printf '{"type":"sync_handover","team":"%s","state":"%s","old_pid":%s,"reason":"%s","launchers":%s,"updated_at":"%s"}\n' \
      "$team" "$state" "$old_pid" "$reason" "$launchers" "$now" > "$file.$$" ) 2>/dev/null &&
    mv -f "$file.$$" "$file" 2>/dev/null || { rm -f "$file.$$" 2>/dev/null; return 1; }
}

# A live engine for the team that the pidfile does not name (a hand-written unit, cron,
# an old script). Report-only: finds the pid and, on Linux, the systemd unit it runs in.
_remote_handover_foreign_engine() {
  local team="$1" recorded pid command unit script line
  recorded="$(cat "$(_remote_sync_engine_pidfile "$team")" 2>/dev/null || true)"
  script="$SCRIPT_DIR/internal/remote-sync.mjs"
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    pid="${line%% *}"
    command="${line#* }"
    [ -n "$pid" ] && [ "$pid" != "$recorded" ] || continue
    # This install's engine script as a whole word, and exactly this team as the argument of
    # --team (or --team=<team>), wherever it sits among the other options: no pattern, so a dot
    # in a team name is a dot, and another install whose path merely contains this one's is not
    # this install. Text only, so it goes first: the presence check below can cost a ps for a
    # pid that is gone, and the other teams' engines stopped earlier in this run are gone.
    _remote_cmdline_is_engine_of "$command" "$script" "$team" || continue
    # The table was read once, before this team's own engine was stopped: only a process that is
    # still there counts.
    _agmsg_pid_alive_local "$pid" || continue
    unit=""
    if [ -r "/proc/$pid/cgroup" ]; then
      unit="$(sed -n 's#.*/\([^/]*\.service\)$#\1#p' "/proc/$pid/cgroup" 2>/dev/null | head -n 1)"
    fi
    printf '%s\t%s\n' "$pid" "$unit"
  done <<< "$_REMOTE_PS_TABLE"
}

# The process table is read once per hand-over run, in the main shell, and filtered per team from
# that text (one ps per run, not one per team). Only lines naming an engine script are kept.
_REMOTE_PS_TABLE=""
_remote_load_ps_table() {
  _REMOTE_PS_TABLE="$(ps -ax -o pid= -o command= 2>/dev/null | grep -F -- "internal/remote-sync.mjs" || true)"
}

# Whether a command line is this install's engine (script as a whole word) run for exactly this team.
_remote_cmdline_is_engine_of() {   # <command line> <script path> <team>
  # ps prints the arguments joined by single spaces, so a path with a space cannot be split back
  # into words. Nothing is split here (no word splitting, no pathname expansion): the script path
  # is looked for as text between spaces, and what follows it must hold `--team <team>` or
  # `--team=<team>` as whole tokens. Every pattern is quoted, so a glob character in a path or an
  # argument is only itself.
  local command="$1" script="$2" team="$3" native="" candidate padded rest
  if command -v cygpath >/dev/null 2>&1; then native="$(cygpath -m "$script" 2>/dev/null || true)"; fi
  padded=" $command "
  for candidate in "$script" "$native"; do
    [ -n "$candidate" ] || continue
    case "$padded" in
      *" $candidate "*)
        rest=" ${padded#*" $candidate "}"
        case "$rest" in
          *" --team $team "*|*" --team=$team "*) return 0 ;;
        esac
        ;;
    esac
  done
  return 1
}

_remote_handover_team() {
  local team="$1" unit systemd_state systemd_pid engine_state engine_pid="" fpid funit left=""
  unit="agmsg-remote-sync-$team.service"
  agmsg_lock_acquire "$TEAMS_DIR/$team" || { echo "agmsg: hand-over for '$team': could not take the team lock; run it again" >&2; return 1; }
  IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
  case "$systemd_state" in
    running|starting|unknown)
      # A unit the user wrote is theirs: it is never disabled or stopped here. The team stays
      # as it is, and the line says how to hand it over later.
      agmsg_lock_release
      echo "  ~ $team: stays under your own systemd unit $unit (not touched). To hand it over to agmsgd later: disable that unit, then run: remote.sh sync mode agmsgd"
      return 0
      ;;
    inactive)
      # A unit that is not running is not started or changed here either; with nothing holding
      # the team, agmsgd runs it, and the line says so and how to give it back to the unit.
      agmsg_lock_release
      echo "  ~ $team: your own systemd unit $unit is not running and is left as it is; agmsgd runs this team now. To have the unit run it again: remote.sh sync mode standalone, then systemctl --user start $unit"
      return 0
      ;;
  esac
  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  _remote_handover_record "$team" pending "$engine_pid" "stopping-engine" || {
    echo "agmsg: hand-over for '$team' did not stop the engine: its record could not be written under $CONNECTION_ROOT/run/sync-handover, so nothing further was changed." >&2
    agmsg_lock_release
    return 1
  }
  # The engine agmsg itself started (the pidfile's) is handed over.
  if [ "$engine_state" = "running" ] && ! _remote_sync_engine_stop "$team"; then
    echo "agmsg: hand-over for '$team' is pending: engine pid $engine_pid did not release and keeps serving." >&2
    echo "  Finish with: remote.sh sync mode agmsgd" >&2
    agmsg_lock_release
    return 1
  fi
  # An engine the pidfile does not name (a cron entry, a script, a unit under another name) is
  # the user's: left running, and said.
  while IFS=$'\t' read -r fpid funit; do
    [ -n "$fpid" ] || continue
    left=1
    if [ -n "${AGMSG_HANDOVER_FROM_UPDATE:-}" ]; then
      # During an update that engine still runs the code from before it, so it stands down by
      # itself at its next check; agmsg cannot start it again, and agmsgd takes the team after it.
      echo "  ~ $team: an engine you started yourself (pid $fpid) still runs the code from before this update and stops by itself at its next check; agmsg cannot start it again, so agmsgd runs this team after it. Stop what starts it (a cron entry or script): a copy started later finds the team taken and exits."
    else
      echo "  ~ $team: an engine you started yourself (pid $fpid) keeps running and is not touched. To hand the team over to agmsgd later: stop what starts it (a unit, cron entry or script), then run: remote.sh sync mode agmsgd"
    fi
  done < <(_remote_handover_foreign_engine "$team")
  if [ -n "$left" ]; then
    _remote_handover_record "$team" left "" "engine-outside-agmsgd" || true
    agmsg_lock_release
    return 0
  fi
  if ! _remote_handover_record "$team" done "" ""; then
    echo "agmsg: hand-over for '$team' ended its engine, but the 'done' record could not be written; not reported as done. Run: remote.sh sync mode agmsgd" >&2
    agmsg_lock_release
    return 1
  fi
  agmsg_lock_release
  echo "Hand-over for '$team' is done; agmsgd runs its engine."
}

# The teams whose running standalone engine this run's hand-over stopped (or began to): filled by
# cmd_sync_handover, read by _remote_handover_recover when the switch to agmsgd does not finish.
_REMOTE_HANDOVER_TOUCHED=""

# The switch to agmsgd did not finish, and in standalone mode agmsgd runs nothing: every team whose
# engine the hand-over had stopped gets its standalone engine started again, and the state of each
# is said. Both
# `remote.sh sync mode agmsgd` and an update reach this through that command.
# The team is standalone again, so its hand-over record must not go on saying the hand-over is
# done or pending: a status read in between would call the team agmsgd's. A team with no record
# has nothing to mark; a record that cannot be rewritten keeps its state, and that is said.
_remote_handover_mark_reverted() {   # <team>
  local file="$CONNECTION_ROOT/run/sync-handover/$1.json"
  [ -f "$file" ] || return 0
  if ! { ( umask 077; sed 's/"state":"[a-z]*"/"state":"reverted"/' "$file" > "$file.$$" ) 2>/dev/null && mv -f "$file.$$" "$file" 2>/dev/null; }; then
    rm -f "$file.$$" 2>/dev/null
    echo "  ! $1: its engine runs standalone again, but the hand-over record $file could not be marked reverted, so it keeps its old state." >&2
  fi
  return 0
}

_remote_handover_recover() {
  local team
  for team in $_REMOTE_HANDOVER_TOUCHED; do
    _remote_handover_mark_reverted "$team"
    if bash "$SCRIPT_DIR/remote.sh" sync start "$team" >/dev/null 2>&1; then
      echo "  ~ $team: its sync engine is running (standalone), as before" >&2
    else
      echo "  ! $team: its sync engine could not be started; run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") sync start $(agmsg_shq "$team")" >&2
    fi
  done
  _REMOTE_HANDOVER_TOUCHED=""
}

cmd_sync_handover() {
  local only="" team rc=0 cfg connected_at disconnected_at engine_state engine_pid
  _remote_load_ps_table
  if [ "${1:-}" = "--team" ]; then only="${2:-}"; [ -n "$only" ] || { echo "Usage: remote.sh sync handover [--team <team>]" >&2; exit 1; }; shift 2; fi
  [ $# -eq 0 ] || { echo "Usage: remote.sh sync handover [--team <team>]" >&2; exit 1; }
  if [ -n "$only" ]; then
    agmsg_validate_team_name "$only" || exit 1
    IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$only" --pidfile-only)
    [ "$engine_state" != running ] || _REMOTE_HANDOVER_TOUCHED="$_REMOTE_HANDOVER_TOUCHED $only"
    _remote_handover_team "$only" || rc=1
    return "$rc"
  fi
  for cfg in "$TEAMS_DIR"/*/config.json; do
    [ -f "$cfg" ] || continue
    team="$(basename "$(dirname "$cfg")")"
    agmsg_validate_team_name "$team" >/dev/null 2>&1 || continue
    connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
    disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
    if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then continue; fi
    if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then continue; fi
    IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
    [ "$engine_state" != running ] || _REMOTE_HANDOVER_TOUCHED="$_REMOTE_HANDOVER_TOUCHED $team"
    _remote_handover_team "$team" || rc=1
  done
  return "$rc"
}

# agmsgd must be alive before a hand-over begins: otherwise it would stop a working
# engine into nothing. AGMSG_TEST_DAEMON_HEALTH exists only so tests need no daemon.
_remote_handover_preflight() {
  local health="${AGMSG_TEST_DAEMON_HEALTH:-}"
  if [ -z "$health" ]; then
    # shellcheck source=lib/daemon-state.sh
    . "$SCRIPT_DIR/lib/daemon-state.sh"
    agmsg_daemon_read_state
    health="${AGMSGD_HEALTH:-unknown}"
  fi
  [ "$health" = ready ] && return 0
  echo "agmsg: agmsgd is not running (it reports '$health'), so no engine was touched and the sync mode is unchanged." >&2
  echo "  Start it with: agmsg daemon start   then run this again." >&2
  return 1
}

# Going back to standalone: agmsgd ends the engines it started, and this starts them again as
# standalone engines, then says per team what runs. A team stopped on request stays stopped; a
# team under the user's own unit or engine is left as it is.
_remote_standalone_resume() {   # <previous mode>
  local prev="${1:-}" cfg team connected_at disconnected_at systemd_state systemd_pid engine_state engine_pid waited
  for cfg in "$TEAMS_DIR"/*/config.json; do
    [ -f "$cfg" ] || continue
    team="$(basename "$(dirname "$cfg")")"
    agmsg_validate_team_name "$team" >/dev/null 2>&1 || continue
    connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
    disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
    if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then continue; fi
    if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then continue; fi
    if [ -f "$CONNECTION_ROOT/run/connect-into/$team.json" ]; then
      echo "  ~ $team: not finished (connecting it into a cloud team was cut); run the same connect --into line again"
      continue
    fi
    if [ -f "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" ]; then
      echo "  ~ $team: stopped on request; start it with: remote.sh sync start $team"
      continue
    fi
    IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
    case "$systemd_state" in
      running|starting|inactive|unknown) echo "  ~ $team: runs under your own systemd unit agmsg-remote-sync-$team.service (not touched)"; continue ;;
    esac
    # agmsgd ends its own engine on its next poll; wait for it, a bounded time, so the new one
    # does not meet the old one's lifetime lock.
    waited=0
    IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
    while [ "$prev" = agmsgd ] && [ "$engine_state" = running ] && [ "$waited" -lt 15 ]; do
      sleep 1; waited=$((waited + 1))
      IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
    done
    if [ "$engine_state" = running ]; then
      echo "  ~ $team: an engine is still running (pid $engine_pid); if agmsgd's, it ends on its next poll, then: remote.sh sync start $team"
      continue
    fi
    if bash "$SCRIPT_DIR/remote.sh" sync start "$team" >/dev/null 2>&1; then
      echo "  ~ $team: its sync engine is running (standalone)"
    else
      echo "  ! $team: its sync engine could not be started; run: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") sync start $(agmsg_shq "$team")"
    fi
  done
}

cmd_sync_mode() {
  local want="${1:-}" file="$SKILL_DIR/run/sync-mode" record prev_mode unmarked=""
  # The mode as the file says it now, read before anything is written (builtins only).
  prev_mode=""
  if [ -f "$file" ]; then IFS= read -r prev_mode < "$file" || true; prev_mode="${prev_mode//[ $'\r']/}"; fi
  case "$want" in
    "") echo "Sync mode: $(_remote_sync_mode)" ;;
    agmsgd)
      _remote_handover_preflight || return 1
      # The mode file is written LAST, after every team is released: a failure or crash
      # before it leaves a standalone install whose own start paths still work, and a
      # failure after it leaves agmsgd mode with the supervisor starting each team.
      if ! cmd_sync_handover; then
        echo "Hand-over is pending for at least one team, so the sync mode stays $(_remote_sync_mode)." >&2
        echo "  Finish the steps printed above, then run: remote.sh sync mode agmsgd" >&2
        _remote_handover_recover
        return 1
      fi
      mkdir -p "$SKILL_DIR/run"
      printf 'agmsgd\n' > "$file.$$" && mv -f "$file.$$" "$file" || {
        echo "agmsg: could not write the sync mode" >&2
        _remote_handover_recover
        return 1
      }
      _REMOTE_SYNC_MODE_CACHE=agmsgd
      # Going to agmsgd ends an earlier explicit choice of standalone. A marker that cannot be
      # removed is said, not hidden: it would make a later `sync mode standalone` look chosen
      # twice and tells the next reader something that is no longer true.
      if ! rm -f "$SKILL_DIR/run/sync-mode-chosen" 2>/dev/null || [ -e "$SKILL_DIR/run/sync-mode-chosen" ]; then
        echo "agmsg: the sync mode is agmsgd, but the record of an earlier explicit standalone ($SKILL_DIR/run/sync-mode-chosen) could not be removed. Remove that file by hand; until then an update treats the install as if standalone had been chosen on purpose, which only matters if the mode is ever standalone again." >&2
        return 1
      fi
      echo "Sync mode: agmsgd. agmsgd starts one engine per connected team; an engine started any other way now exits."
      ;;
    standalone)
      mkdir -p "$SKILL_DIR/run"
      printf 'standalone\n' > "$file.$$" && mv -f "$file.$$" "$file" || { echo "agmsg: could not write the sync mode" >&2; return 1; }
      _REMOTE_SYNC_MODE_CACHE=standalone
      # Written only by this command: an update keeps a standalone that was chosen on purpose
      # and moves one that was only the default for an install that already synced a team.
      if ! printf 'standalone\n' > "$SKILL_DIR/run/sync-mode-chosen" 2>/dev/null; then
        echo "agmsg: the sync mode is standalone, but the choice could not be recorded ($SKILL_DIR/run/sync-mode-chosen is not writable), so the next update would hand this install over to agmsgd again. Make the run directory writable and run: remote.sh sync mode standalone" >&2
        # The mode is already standalone, so agmsgd ends its engines: they are started again below
        # all the same, and the command still ends non-zero.
        unmarked=1
      fi
      echo "Sync mode: standalone. agmsgd ends the engines it started; the engines agmsg ran are started again here."
      _remote_standalone_resume "$prev_mode"
      # Hand-over records are marked reverted, so the next hand-over looks at things as they are then.
      for record in "$CONNECTION_ROOT"/run/sync-handover/*.json; do
        [ -f "$record" ] || continue
        if ! { ( umask 077; sed 's/"state":"[a-z]*"/"state":"reverted"/' "$record" > "$record.$$" ) 2>/dev/null && mv -f "$record.$$" "$record" 2>/dev/null; }; then
          rm -f "$record.$$" 2>/dev/null
          echo "agmsg: the sync mode is standalone, but the hand-over record $record could not be marked reverted, so it keeps its old state." >&2
          echo "  Make $(dirname "$record") writable and run: remote.sh sync mode standalone" >&2
          unmarked=1
        fi
      done
      [ -z "$unmarked" ] || return 1
      ;;
    *) echo "Usage: remote.sh sync mode [agmsgd|standalone]" >&2; exit 1 ;;
  esac
}

# Routes `sync start|restart` under agmsgd mode by where agmsgd stands. Returns 0 when it was
# handled (the result is in _REMOTE_ROUTE_RC), 1 when agmsgd is turned off and the caller runs the
# 1.9 path itself (agmsgd is not turned on for the user).
_remote_agmsgd_route() {
  local action="$1" team="$2" health started
  health="$(_remote_agmsgd_health)"
  _REMOTE_ROUTE_RC=0
  case "$health" in
    up) _remote_sync_view "$action" "$team" || _REMOTE_ROUTE_RC=$?; return 0 ;;
    down)
      # Turned on but not running: start it, wait for it to take the team, then report.
      if ! started="$(bash "$SCRIPT_DIR/daemon.sh" start 2>&1)"; then
        echo "agmsg: agmsgd is turned on but is not running, and starting it failed:" >&2
        printf '%s\n' "$started" | sed 's/^/  /' >&2
        echo "  Start it with: agmsg daemon start   (or run the engine without it: remote.sh sync mode standalone)" >&2
        _REMOTE_ROUTE_RC=1; return 0
      fi
      _remote_sync_view "$action" "$team" --after-daemon-start || _REMOTE_ROUTE_RC=$?
      return 0 ;;
  esac
  echo "agmsg: agmsgd is turned off here, so the engine for '$team' is handled directly, as before." >&2
  rm -f "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" 2>/dev/null || true
  _REMOTE_START_HERE=1
  return 1
}

# true (and says so) when a connect --into of this team is not finished: a sync start or restart must not take the hold away
_ci_unfinished() {   # <team>
  [ -f "$CONNECTION_ROOT/run/connect-into/$1.json" ] || return 1
  echo "agmsg: team '$1' is not finished: connecting it into a cloud team was cut. Run the same line again (remote.sh connect --into-status names it). Nothing was started." >&2
  return 0
}

cmd_sync_start() {
  if [ -n "${1:-}" ] && agmsg_validate_team_name "$1" >/dev/null 2>&1 && _ci_unfinished "$1"; then return 1; fi
  [ -z "${1:-}" ] || agmsg_note_jq "$1"
  if [ -n "${1:-}" ] && [ "$(_remote_team_sync_mode "$1")" = fetch ] && agmsg_validate_team_name "$1"; then
    _remote_fetch_team_note "$1"; return 0
  fi
  if _remote_mode_is_agmsgd && [ -z "${_REMOTE_START_HERE:-}" ]; then
    local team_arg="${1:-}"
    [ -n "$team_arg" ] || { echo "Usage: remote.sh sync start <team>" >&2; exit 1; }
    agmsg_validate_team_name "$team_arg" || exit 1
    if _remote_agmsgd_route start "$team_arg"; then return "$_REMOTE_ROUTE_RC"; fi
  fi
  local team="${1:?Usage: remote.sh sync start <team>}" cfg connected_at disconnected_at \
    engine_state engine_pid started_pid ready_pid startup_nonce ready=0 i=0 \
    logfile log_offset=1 readiness_started readiness_elapsed
  # Test-only override of the readiness-wait ceiling below, default unchanged
  # (1600). Exists so a test that drives the engine into never becoming
  # ready does not have to spend this command's real production wait
  # (measured ~1min+: the ceiling is counted in iterations, not time (#779),
  # and each turn spawns several processes) to prove the timeout path.
  #
  # Anything but a plain positive integer falls back to the production
  # default rather than being trusted -- in particular an empty or zero
  # value must NOT make the `while` below skip straight to "not ready": that
  # would silently change this command's real behavior on a malformed
  # environment, not just its test-only timing (the same reasoning that kept
  # an env-var knob out of herdr's boot wait previously).
  local ready_ceiling="${AGMSG_TEST_SYNC_START_READY_CEILING:-1600}"
  _remote_ceiling_is_plain_digits "$ready_ceiling" || ready_ceiling=1600
  [ "$ready_ceiling" -gt 0 ] || ready_ceiling=1600
  # BUDGETED IN TIME, NOT ONLY ITERATIONS (#779). The attempt ceiling above
  # was documented as roughly sixteen seconds at its default, but every turn
  # also starts the status probe, tail, awk and sleep -- that arithmetic
  # holds only where they are free. Keep the attempt ceiling as a safety cap,
  # but also bound the real wait by the wall clock: whichever arrives first
  # ends readiness polling. Sixteen seconds, unconditionally, in production.
  #
  # Test-only override of the budget above, same shape and same reason as
  # AGMSG_TEST_SYNC_START_READY_CEILING just above: a test that drives the
  # engine into never becoming ready does not have to spend this command's
  # real sixteen-second production wait to prove the timeout path. Not a
  # user-facing setting -- there is no supported way to change the
  # production default.
  #
  # Anything but a plain positive integer falls back to the production
  # default rather than being trusted, for the same reason as the ceiling
  # above.
  local readiness_budget="${AGMSG_TEST_SYNC_START_READY_SECONDS:-16}"
  _remote_ceiling_is_plain_digits "$readiness_budget" || readiness_budget=16
  [ "$readiness_budget" -gt 0 ] || readiness_budget=16
  [ $# -eq 1 ] || { echo "Usage: remote.sh sync start <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  agmsg_lock_acquire "$TEAMS_DIR/$team" || exit 1
  # Set only after the acquire returned success, and only in the process that
  # made the call: this is what _remote_sync_engine_start trusts instead of the
  # inheritable AGMSG_HELD_LOCKS, so it must never be set optimistically (#762).
  _REMOTE_ENGINE_CALLER_HOLDS_LOCK=1
  cfg="$(_remote_team_config "$team")"
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then
    echo "agmsg: team '$team' has no active remote binding; connect or pull it first" >&2
    agmsg_lock_release
    exit 1
  fi
  if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then
    echo "agmsg: team '$team' is disconnected; connect or pull it before starting sync" >&2
    agmsg_lock_release
    exit 1
  fi

  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team")
  case "$engine_state" in
    running)
      echo "Sync engine already running (pid $engine_pid)."
      agmsg_lock_release
      return
      ;;
    starting|inactive|unknown)
      echo "agmsg: systemd owns team '$team' in state '$engine_state'; inspect or restart the user unit instead of sync start" >&2
      agmsg_lock_release
      return 1
      ;;
  esac

  logfile="$CONNECTION_ROOT/run/remote-sync.$team.log"
  [ -f "$logfile" ] && log_offset=$(( $(wc -c < "$logfile" | tr -d ' ') + 1 ))
  startup_nonce="$(compat_uuid7)"
  if ! _remote_sync_engine_start "$team" "$startup_nonce"; then
    _REMOTE_ENGINE_CALLER_HOLDS_LOCK=0
    agmsg_lock_release
    return 1
  fi
  # Cleared as soon as the start is over. The flag says "the caller holds the
  # lock RIGHT NOW"; left standing past the release below, a second engine start
  # in the same process would read a stale yes and skip its own locking.
  _REMOTE_ENGINE_CALLER_HOLDS_LOCK=0
  started_pid="$(cat "$(_remote_sync_engine_pidfile "$team")")"

  # RELEASED HERE, BEFORE THE WAIT, AND THAT IS THE WHOLE FIX (#817).
  #
  # The lock exists to serialise "is one running, and if not, start one". Both
  # halves are over by this line: the pidfile names a live engine, so a second
  # `sync start` that takes this lock now reads `running` from
  # `_remote_sync_engine_status` -- which asks the pidfile, the pid's liveness
  # and its cmdline, and never asks about readiness -- and returns
  # "already running" without starting anything. Nothing below needs exclusion:
  # the loop only reads status and tails a log.
  #
  # WHAT THE FIELD REPORT ACTUALLY WAS, in the order it happened.
  #
  # The engine emits the capabilities marker BEFORE it asks for this lock, so the
  # ordinary sequence is: marker, this loop sees it, release, then `roster
  # prepare` takes the lock. That order was never the problem, and an earlier
  # version of this comment said it was.
  #
  # On the reporting machine the loop never reached the marker check at all.
  # `_remote_sync_engine_status` answered `stale` for a pid this shell had just
  # started -- the non-local probe cannot see it on Windows (#652) -- so
  # `engine_state = running` was false and the condition short-circuited before
  # the marker was ever read. The loop then ran to its ceiling, which is counted
  # in ITERATIONS and not in time (#779), and on that host 1600 turns of four
  # spawned processes each is not sixteen seconds. The lock was held for all of
  # it, and every other operation for that team waited on a directory that was
  # not going to be removed.
  #
  # #812 removed the direct cause: the status probe is local now. This release is
  # not a second fix for that. It is a separate contract -- the lock covers
  # deciding whether to start and starting, and nothing after -- so that a marker
  # that is late or missing for ANY reason costs this caller its own wait and
  # not the rest of the machine.
  #
  # readiness_budget (declared above) starts counting here, right before the
  # loop that spends it.
  readiness_started="$(date +%s)"
  agmsg_lock_release
  while [ "$i" -lt "$ready_ceiling" ]; do
    IFS=$'\t' read -r engine_state ready_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
    if [ "$engine_state" = "running" ] && [ "$ready_pid" = "$started_pid" ] &&
       tail -c "+$log_offset" "$logfile" 2>/dev/null |
         awk -v nonce="\"startup_nonce\":\"$startup_nonce\"" '
           index($0, "\"event\":\"capabilities\"") && index($0, nonce) { found = 1 }
           END { exit(found ? 0 : 1) }
         '; then
      ready=1
      break
    fi
    i=$((i + 1))
    readiness_elapsed=$(( $(date +%s) - readiness_started ))
    [ "$readiness_elapsed" -ge "$readiness_budget" ] && break
    sleep 0.01
  done
  if [ "$ready" -ne 1 ]; then
    # TAKEN BACK FOR THE CLEANUP, because the cleanup WRITES SHARED STATE.
    #
    # The pidfile and the cycle stamp are per team, not per caller. Releasing
    # before the wait -- which is the point of this change -- means another
    # `sync start` may have taken the lock, decided this engine was gone and
    # started its own by the time we get here. Removing those two files without
    # the lock would then delete the state of an engine this call never
    # started, and the pidfile is the only thing that names it (raised in
    # review). Reaping is guarded by `_remote_sync_engine_reap_owned`, which
    # refuses a pid it cannot prove is ours; the file removal had no such guard.
    #
    # A lock that cannot be retaken must not swallow the diagnostic below, so
    # the failure is reported and the files are left rather than removed blind:
    # a stale pidfile is what `status` already knows how to describe.
    local relocked=1
    agmsg_lock_acquire "$TEAMS_DIR/$team" || relocked=0
    if _remote_sync_engine_reap_owned "$team" "$started_pid"; then
      if [ "$relocked" -eq 1 ]; then
        # AND ONLY IF IT IS STILL OURS. Retaking the lock stops the file from
        # changing under the removal; it does not make the file this call's to
        # remove. Between the release and here another `sync start` may have
        # completed and written its own pid, and that pidfile is the only thing
        # naming its engine -- removing it would leave a live engine nothing
        # points at, which is the shape `set-endpoint` already warns about.
        local recorded
        recorded="$(cat "$(_remote_sync_engine_pidfile "$team")" 2>/dev/null || true)"
        if [ "$recorded" = "$started_pid" ]; then
          rm -f "$(_remote_sync_engine_pidfile "$team")"
          rm -f "$(_remote_sync_engine_cycle_stamp "$team")"   # same reason as in _remote_sync_engine_stop
        fi
        agmsg_lock_release
      else
        echo "agmsg: could not retake the registry lock to clear the engine's records for '$team'" >&2
        echo "  the engine is stopped; its pidfile is left, and 'remote.sh status' reads it as stale." >&2
      fi
      echo "agmsg: sync engine for '$team' did not become ready" >&2
      if _remote_old_binding "$team"; then echo "agmsg: $(_remote_reapprove_needed_line "$team")" >&2; fi
      return 1
    fi
    [ "$relocked" -eq 1 ] && agmsg_lock_release
    # The reap did not stop it, and the engine is still running.
    #
    # _remote_sync_engine_reap_owned returns non-zero for two different
    # reasons, and this branch cannot tell them apart:
    #
    #   ownership unproven   it returns BEFORE any kill -- deliberately, since
    #                        it must never signal a pid it cannot prove is ours
    #   signalling failed    TERM then KILL were sent and it survived
    #
    # So the text below says what is known -- it is running, and this command
    # did not stop it -- and offers the sandbox as the likely reason rather
    # than the established one. An earlier version asserted "this shell was not
    # allowed to signal it" unconditionally, which is false on the first path,
    # and the test here drives exactly that path. Naming a cause the check did
    # not establish sends the next reader somewhere the evidence does not.
    #
    # The Codex observation is still worth carrying, because it produces BOTH:
    # measured there, `kill -0` and `kill -TERM` on the engine this shell just
    # started return "Operation not permitted" while the same signal from
    # outside is allowed -- so ownership cannot be confirmed from in there
    # either.
    #
    # Saying only "the pidfile was preserved" read as a file kept for
    # diagnosis. It is a live process that cannot reach the server and retries
    # on a backoff forever -- and since the pidfile only ever names the most
    # recent one, a second attempt leaves the first with nothing pointing at
    # it. Measured: one after the first failed attempt, two after the second.
        {
      echo "agmsg: sync engine for '$team' did not become ready, and this command did not stop it."
      echo "  pid $started_pid is still running. It cannot reach the server -- that is why"
      echo "  it never became ready -- and it will keep retrying on a backoff."
      echo "  This shell either could not confirm the process was ours or could not signal it."
      echo "  A sandboxed agent (Codex is one) produces both: signals to other processes are"
      echo "  blocked inside it, and ownership cannot be confirmed from in there either."
      echo "  Nothing is syncing for this team meanwhile."
      echo "  Running sync start again leaves another one behind, and only the newest"
      echo "  is recorded in $(_remote_sync_engine_pidfile "$team")."
      echo "  Stop it from a shell that can signal it:"
      echo "    kill $started_pid"
      echo "  or give up the binding entirely:"
      echo "    remote.sh disconnect $(agmsg_shq "$team")"
    } >&2
    return 1
  fi
    echo "Sync engine started for '$team' (pid $started_pid)."
  # Best-effort and after the engine is already up: a stale parser's leftover
  # quarantine is a backlog to catch up on, not a reason to delay or refuse
  # this start, and network trouble here must not read as "sync did not
  # start" when it did. Gated on the local peek above: the real,
  # authoritative reprocess runs ONLY on a CONFIRMED pending count (0). An
  # undetermined local state (2, already named on stderr by the peek itself,
  # with the command to check by hand) is left for the operator, not
  # attempted here -- an automatic call on that path is exactly what reopened
  # the hang against a test double with no server behind it; 1 (confirmed
  # zero) has nothing to do either, silently.
  local pending_rc=0
  _remote_quarantine_has_malformed "$team" || pending_rc=$?
  case "$pending_rc" in
    0)
      _remote_reprocess_team "$team" || echo "agmsg: quarantine reprocess did not complete for '$team'; sync start still succeeded" >&2
      ;;
  esac
}

# Stop a running, unmanaged engine and start a fresh one on whatever code is
# on disk right now (#963). A systemd-owned unit is left alone entirely --
# not just refused past the admission check inside cmd_sync_start, but never
# signalled here either, since systemd's own restart policy is that team's
# supervisor, not this command. A team with no engine running is simply
# started, same as `sync start` would do.
cmd_sync_restart() {
  if [ -n "${1:-}" ] && agmsg_validate_team_name "$1" >/dev/null 2>&1 && _ci_unfinished "$1"; then return 1; fi
  if [ -n "${1:-}" ] && [ "$(_remote_team_sync_mode "$1")" = fetch ] && agmsg_validate_team_name "$1"; then
    _remote_fetch_team_note "$1"; return 0
  fi
  if _remote_mode_is_agmsgd && [ -z "${_REMOTE_START_HERE:-}" ]; then
    local team_arg="${1:-}"
    [ -n "$team_arg" ] || { echo "Usage: remote.sh sync restart <team>" >&2; exit 1; }
    agmsg_validate_team_name "$team_arg" || exit 1
    if _remote_agmsgd_route restart "$team_arg"; then return "$_REMOTE_ROUTE_RC"; fi
  fi
  local team="${1:?Usage: remote.sh sync restart <team>}" systemd_state systemd_pid \
    engine_state engine_pid
  [ $# -eq 1 ] || { echo "Usage: remote.sh sync restart <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  agmsg_lock_acquire "$TEAMS_DIR/$team" || exit 1
  # Asked directly, and BEFORE the pidfile-only status read below: a
  # systemd-owned unit is refused unconditionally, in every one of its own
  # states, not just the ones cmd_sync_start's admission check already
  # refuses (starting/inactive/unknown) -- a systemd-owned engine that
  # happens to be running right now must not be touched here either, since
  # systemd's own restart policy is that team's supervisor, not this command.
  IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
  case "$systemd_state" in
    running|starting|inactive|unknown)
      echo "agmsg: systemd owns team '$team'; inspect or restart the user unit instead of sync restart" >&2
      agmsg_lock_release
      return 1
      ;;
  esac
  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  if [ "$engine_state" = "running" ]; then
    if ! _remote_sync_engine_stop "$team"; then
      echo "agmsg: sync engine pid $engine_pid for '$team' did not stop; not starting a new one" >&2
      agmsg_lock_release
      return 1
    fi
  fi
  # Released before delegating: cmd_sync_start takes this same lock itself,
  # and mkdir-based locking is not reentrant within one process (a second
  # acquire here would spin against itself for the full budget, then fail).
  agmsg_lock_release
  cmd_sync_start "$team"
}

# Stops a running engine and leaves it stopped (an update that has to move files
# the engine uses stops it, then `sync restart`s it). Nothing here is automatic:
# it runs only when asked. A team with no engine running is already stopped.
cmd_sync_stop() {
  if [ -n "${1:-}" ] && [ "$(_remote_team_sync_mode "$1")" = fetch ] && agmsg_validate_team_name "$1"; then
    _remote_fetch_team_note "$1"; return 0
  fi
  local view_rc=0
  if _remote_mode_is_agmsgd; then
    # The hold is written first, so agmsgd never brings the team back by itself. An engine
    # agmsgd does not own (started by hand, a unit, cron) is stopped here, as 1.9 stopped it.
    _remote_sync_view stop "${1:-}" || view_rc=$?
    [ "$view_rc" -eq 3 ] || return "$view_rc"
  fi
  local team="${1:?Usage: remote.sh sync stop <team>}" systemd_state systemd_pid \
    engine_state engine_pid
  [ $# -eq 1 ] || { echo "Usage: remote.sh sync stop <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  agmsg_lock_acquire "$TEAMS_DIR/$team" || exit 1
  IFS=$'\t' read -r systemd_state systemd_pid < <(_remote_systemd_engine_status "$team")
  case "$systemd_state" in
    running|starting|inactive|unknown)
      echo "agmsg: systemd owns team '$team'; stop the user unit instead of sync stop" >&2
      agmsg_lock_release
      return 1
      ;;
  esac
  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  if [ "$engine_state" = "running" ] && ! _remote_sync_engine_stop "$team"; then
    echo "agmsg: sync engine pid $engine_pid for '$team' did not stop" >&2
    agmsg_lock_release
    return 1
  fi
  if [ "$engine_state" != "running" ] && [ "$view_rc" -eq 3 ]; then
    # An engine that holds the lifetime lock but wrote no pidfile (a cron line, a unit).
    local locked locked_pid locked_token
    locked="$(_remote_lock_engine_pid "$team")"
    read -r _ locked_pid locked_token <<<"$locked"
    if [ "${locked%% *}" = unknown ]; then
      echo "agmsg: the lock of '$team' names pid $locked_pid, which is alive but could not be identified as this install's engine, so nothing was stopped. If it is the engine, end it by hand: kill $locked_pid" >&2
      agmsg_lock_release
      return 1
    fi
    if [ "${locked%% *}" = engine ] && ! _remote_lock_engine_reap "$team" "$locked_pid" "$locked_token"; then
      echo "agmsg: sync engine pid $locked_pid for '$team' (it holds the team's lock and wrote no pidfile) did not stop, or could no longer be confirmed as the engine before the next signal, so nothing more was sent. If it is still the engine, end it by hand: kill $locked_pid" >&2
      agmsg_lock_release
      return 1
    fi
  fi
  agmsg_lock_release
  echo "Sync engine for '$team' is stopped."
}

cmd_sync() {
  local action="${1:-}"
  case "$action" in
    start) shift; cmd_sync_start "$@" ;;
    restart) shift; cmd_sync_restart "$@" ;;
    stop) shift; cmd_sync_stop "$@" ;;
    mode) shift; cmd_sync_mode "$@" ;;
    handover)
      shift
      # A hand-over ends the standalone engine; only agmsgd mode starts one in its place.
      # Under standalone this step belongs to `sync mode agmsgd`, which does all of it.
      if ! _remote_mode_is_agmsgd; then
        echo "agmsg: sync handover is a step of 'remote.sh sync mode agmsgd' and is refused in standalone mode; nothing was stopped." >&2
        echo "  Run: remote.sh sync mode agmsgd" >&2
        return 1
      fi
      _remote_handover_preflight || return 1
      cmd_sync_handover "$@"
      ;;
    status)
      shift
      # A team that syncs on demand has no engine in either mode; say how it syncs.
      if [ -n "${1:-}" ] && [ "$(_remote_team_sync_mode "$1")" = fetch ] && agmsg_validate_team_name "$1"; then
        _remote_sync_view status "$1"; return
      fi
      if _remote_mode_is_agmsgd; then _remote_sync_view status "${1:-}"; return; fi
      echo "Sync mode is standalone; the engine state is in: remote.sh status ${1:-<team>}"
      ;;
    *) echo "Usage: remote.sh sync start|restart|stop|status <team> | sync mode [agmsgd|standalone] | sync handover [--team <team>]" >&2; exit 1 ;;
  esac
}

# remote.sh sync-mode <team> [fetch|engine]: how this team syncs. Only the mode
# changes: the binding, the cursor and the stored messages are kept.
cmd_team_sync_mode() {
  local team="${1:-}" want="${2:-}" cfg connected_at disconnected_at current
  [ -n "$team" ] && [ $# -le 2 ] || { echo "Usage: remote.sh sync-mode <team> [fetch|engine]" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ] || { [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; }; then
    echo "agmsg: team '$team' has no active remote binding; connect or pull it first" >&2
    exit 1
  fi
  current="$(_remote_team_sync_mode "$team")"
  case "$want" in
    "") echo "Team '$team' sync mode: $current" ; return 0 ;;
    fetch|engine) ;;
    *) echo "Usage: remote.sh sync-mode <team> [fetch|engine]" >&2; exit 1 ;;
  esac
  if [ "$want" = "$current" ]; then
    echo "Team '$team' already syncs in $want mode; nothing changed."
    return 0
  fi
  if [ "$want" = fetch ]; then
    # The resident engine ends first, under the team lock, and the record is
    # written only once it is gone. The cursor and the binding stay as they are.
    _remote_team_switch_mode "$team" fetch "switched" || exit 1
    echo "Team '$team' now syncs on demand: no engine runs in the background. The cursor and the binding are kept."
    ! _remote_mode_is_agmsgd || echo "agmsgd ends its engine for '$team' at its next pass."
  else
    _remote_team_switch_mode "$team" engine || exit 1
    echo "Team '$team' now syncs with the resident engine, from the cursor it has. Start it with: remote.sh sync start $team (agmsgd starts it itself in agmsgd sync mode)."
  fi
}

# remote.sh fetch <team> [--bound <seconds>] [--no-keys]
#
# One round trip for a team that syncs on demand: the key bundle (the same step
# the engine takes at start), then one `remote-sync.mjs once`, which pushes what
# is queued and pulls what the server holds after the cursor. The caller is
# send.sh, inbox.sh, agmsgd's fetch tick, or a host's own scheduler.
#
# Exit status, so a caller never has to read prose:
#   0   the round trip finished and nothing is left unsent
#   3   the round trip finished and something is still queued (the reason is on stderr)
#   14  the round trip did not finish within --bound
#   75  another fetch of this team is running; nothing was sent or fetched
#   2   this team syncs continuously (engine mode): fetch is for on-demand teams
#   1   it failed; the reason is on stderr
#
# One fetch per team at a time: a lock file in run/, taken without waiting and
# recording the pid. A holder that is gone is broken. Not the team config lock:
# that one guards config writes, and a round trip over the network would hold it
# for seconds.
#
# --no-keys skips the key bundle: send and inbox ask for a round trip they can
# bound, and the key step is several processes and a server call of its own. The
# tick and a plain `remote.sh fetch` do it.
_remote_fetch_lock_file() { printf '%s' "$CONNECTION_ROOT/run/remote-fetch.$1.lock"; }

# The lock is a file in the family of the engine's lifetime lock: created
# exclusively, 0600, one line of JSON {format, team, pid, token, host, started_at,
# command}, never waited for. A holder counts as live only when its pid answers
# AND its command line still names `remote.sh fetch <team>` (a bare pid can be
# reused); a command line that cannot be read counts as live. A stale one is
# replaced under a short `<lock>.takeover` directory (itself stale after 30 s),
# comparing the token before the file is removed. Released only if the token is
# still ours. This is its own file: the engine's lifetime lock is about an engine.
_REMOTE_FETCH_LOCK_TOKEN=""
_REMOTE_FETCH_BUSY=""

# Published whole: written to a private temporary file and then linked into
# place, so the lock never exists half written (a half-written one would read as a
# holder that is gone). `ln` fails when the lock is already there.
_remote_fetch_lock_write() {   # <lock> <team> -> 0 when this process now holds it
  local lock="$1" team="$2" started tmp="$1.$$.tmp" rc=0
  # `ln` into a directory (or a symlink to one) would put the link INSIDE it and
  # succeed, so every fetch could "hold" a lock nobody else sees. Only a regular
  # file, or nothing, is a lock path.
  if [ -L "$lock" ] || { [ -e "$lock" ] && [ ! -f "$lock" ]; }; then return 2; fi
  started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  _REMOTE_FETCH_LOCK_TOKEN="$$.$RANDOM$RANDOM$RANDOM"
  ( umask 077
    printf '{"format":1,"team":"%s","pid":%s,"token":"%s","host":"%s","started_at":"%s","command":"remote.sh fetch %s"%s}\n' \
      "$team" "$$" "$_REMOTE_FETCH_LOCK_TOKEN" "${HOSTNAME:-unknown}" "$started" "$team" \
      "$([ "${AGMSG_SYNC_SUPERVISED:-}" = agmsgd ] && printf ',"by":"agmsgd"')" > "$tmp" ) 2>/dev/null || { rm -f "$tmp"; return 1; }
  ln "$tmp" "$lock" 2>/dev/null || rc=1
  rm -f "$tmp"
  return "$rc"
}

# Returns 0 when the holder recorded in the lock is alive. The command line has to
# be a `remote.sh fetch` whose arguments include this team, in any order and with
# any options (`remote.sh fetch --bound 10 <team>`).
_remote_fetch_lock_held() {   # <lock> <team>
  local lock="$1" team="$2" doc="" pid="" cmd
  [ -f "$lock" ] && { IFS= read -r doc < "$lock" || true; }
  [[ "$doc" =~ \"pid\":([0-9]+) ]] && pid="${BASH_REMATCH[1]}"
  [ -n "$pid" ] || return 1                       # no readable holder: stale
  # Gone is the only "stale": a probe that cannot be answered is undecidable and
  # counts as held, never as gone (the liveness rule of lib/instance-id.sh).
  _agmsg_pid_valid "$pid" || return 1              # not a pid: no holder
  _agmsg_pid_alive_local "$pid" || return 1        # gone: stale
  # The platform's own reader (/proc, ps, or CIM under Git Bash on Windows), the one
  # the other holder checks use, not a bare `ps`.
  if ! declare -F compat_get_cmdline >/dev/null 2>&1; then
    # shellcheck source=lib/compat.sh
    . "$SCRIPT_DIR/lib/compat.sh" 2>/dev/null || true
  fi
  cmd=""
  if declare -F compat_get_cmdline >/dev/null 2>&1; then cmd="$(compat_get_cmdline "$pid" 2>/dev/null)" || cmd=""; fi
  [ -n "$cmd" ] || return 0                       # cannot be read: counts as held
  cmd=" ${cmd//[\'\"]/ } "
  # Three plain tests rather than one pattern: " fetch " and " <team> " can share a
  # space when the team follows `fetch` directly, and one pattern would miss that.
  case "$cmd" in *"remote.sh"*) ;; *) return 1 ;; esac
  case "$cmd" in *" fetch "*) ;; *) return 1 ;; esac
  case "$cmd" in *" $team "*) return 0 ;; esac
  return 1
}

_remote_fetch_lock_token_of() {   # <lock> -> the token recorded in it, or nothing
  local doc=""
  [ -f "$1" ] && { IFS= read -r doc < "$1" || true; }
  [[ "$doc" =~ \"token\":\"([^\"]*)\" ]] && printf '%s' "${BASH_REMATCH[1]}"
  return 0
}

_remote_fetch_lock_take() {   # <team> <lock> -> 0 taken; 1 busy (_REMOTE_FETCH_BUSY says how; the caller says it)
  local team="$1" lock="$2" takeover="$2.takeover" age stale_token wrote=0
  _remote_fetch_lock_write "$lock" "$team" || wrote=$?
  if [ "$wrote" -eq 0 ]; then return 0; fi
  if [ "$wrote" -eq 2 ]; then
    echo "agmsg: the fetch lock path for team '$team' is not a regular file ($lock); nothing was sent or fetched. Remove it and run the command again." >&2
    return 2
  fi
  if _remote_fetch_lock_held "$lock" "$team"; then
    _REMOTE_FETCH_BUSY=running
    return 1
  fi
  stale_token="$(_remote_fetch_lock_token_of "$lock")"
  # Stale. One taker at a time; a takeover directory older than 30 s is itself stale. The directory
  # is the namespace and the owner marker inside it decides who has it (mkdir can report success to
  # both of two racing callers).
  if ! _agmsg_dir_take "$takeover" 2>/dev/null; then
    age="$(( $(date +%s) - $(stat -c %Y "$takeover" 2>/dev/null || stat -f %m "$takeover" 2>/dev/null || echo 0) ))"
    if [ "$age" -gt 30 ]; then
      _agmsg_dir_drop "$takeover" 2>/dev/null || true
      _agmsg_dir_take "$takeover" 2>/dev/null || { _REMOTE_FETCH_BUSY=starting; return 1; }
    else
      _REMOTE_FETCH_BUSY=starting
      return 1
    fi
  fi
  # Alone now: the lock has to still be the stale one we judged (same token) and
  # still stale. A different token means someone replaced it first.
  if [ "$(_remote_fetch_lock_token_of "$lock")" != "$stale_token" ] || _remote_fetch_lock_held "$lock" "$team"; then
    _agmsg_dir_drop "$takeover" 2>/dev/null || true
    _REMOTE_FETCH_BUSY=running
    return 1
  fi
  rm -f "$lock"
  if _remote_fetch_lock_write "$lock" "$team"; then _agmsg_dir_drop "$takeover" 2>/dev/null || true; return 0; fi
  _agmsg_dir_drop "$takeover" 2>/dev/null || true
  _REMOTE_FETCH_BUSY=running
  return 1
}

_remote_fetch_lock_release() {   # <lock> <token>
  local doc=""
  [ -f "$1" ] && { IFS= read -r doc < "$1" || true; }
  case "$doc" in *"\"token\":\"$2\""*) rm -f "$1" ;; esac
}

# A fetch of this team is already running. That is not a failure, so it is not said as one. When the
# holder is agmsgd's own background round trip, wait for it (within the command's bound, 60 s when no
# bound was given) and report what it did; otherwise say that what arrives will be delivered. The exit
# code stays 75 for the busy answer; a finished background round trip is a success (0).
_remote_fetch_busy() {   # <team> <lock> <bound>
  local team="$1" lock="$2" bound="${3:-60}" doc="" before after t0 pulled="" l
  if [ "$_REMOTE_FETCH_BUSY" = running ]; then
    [ -f "$lock" ] && { IFS= read -r doc < "$lock" || true; }
    case "$doc" in *'"by":"agmsgd"'*)
      before="$(_remote_fetch_last_success "$team")"
      t0=$SECONDS
      while _remote_fetch_lock_held "$lock" "$team"; do
        [ $((SECONDS - t0)) -lt "$bound" ] || break
        sleep 3
      done
      if ! _remote_fetch_lock_held "$lock" "$team"; then
        after="$(_remote_fetch_last_success "$team")"
        if [ -n "$after" ] && [ "$after" != "$before" ]; then
          while IFS= read -r l || [ -n "$l" ]; do
            case "$l" in *'"event":"fetch.summary"'*) [[ "$l" =~ \"pulled\":([0-9]+) ]] && pulled="${BASH_REMATCH[1]}" ;; esac
          done < "$CONNECTION_ROOT/run/remote-sync.$team.log" 2>/dev/null
          echo "Fetched team '$team' by the background round trip just now: received ${pulled:-an unknown number of} message(s)."
          return 0
        fi
      fi ;;
    esac
  fi
  if [ "$_REMOTE_FETCH_BUSY" = starting ]; then
    echo "agmsg: a fetch of team '$team' is being started by another command; it will deliver what arrives. This is not an error: this command sent and fetched nothing itself." >&2
  else
    echo "agmsg: a fetch of team '$team' is already running; it will deliver what arrives. This is not an error: this command sent and fetched nothing itself." >&2
  fi
  return 75
}

_remote_fetch_last_success() {   # <team> -> the time of the last successful round trip, or nothing
  local t="" f="$CONNECTION_ROOT/run/remote-sync.$1.cycles.json"
  [ -f "$f" ] && t="$(grep -o '"last_success_at": *"[^"]*"' "$f" 2>/dev/null | head -n 1)"
  printf '%s' "$t"
}

cmd_fetch() {
  local team="" bound="" keys=1 cfg connected_at disconnected_at lock holder rc=0 \
    out err reason line sent unsent pulled blocked more
  while [ $# -gt 0 ]; do
    case "$1" in
      --bound) bound="${2:?--bound requires a number of seconds}"; shift 2 ;;
      --bound=*) bound="${1#--bound=}"; shift ;;
      --no-keys) keys=0; shift ;;
      --*) echo "agmsg: unknown fetch option: $1" >&2; exit 1 ;;
      *) [ -z "$team" ] || { echo "Usage: remote.sh fetch <team> [--bound <seconds>] [--no-keys]" >&2; exit 1; }
         team="$1"; shift ;;
    esac
  done
  [ -n "$team" ] || { echo "Usage: remote.sh fetch <team> [--bound <seconds>] [--no-keys]" >&2; exit 1; }
  case "$bound" in ''|*[!0-9]*) [ -z "$bound" ] || { echo "agmsg: --bound takes a whole number of seconds" >&2; exit 1; } ;; esac
  [ -z "$bound" ] || { [ "$bound" -ge 1 ] && [ "$bound" -le 3600 ]; } || { echo "agmsg: --bound takes 1 to 3600 seconds" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ] || { [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; }; then
    echo "agmsg: team '$team' has no active remote binding; connect or pull it first" >&2
    exit 1
  fi
  if [ "$(_remote_team_sync_mode "$team")" != fetch ]; then
    echo "agmsg: team '$team' syncs continuously (engine mode), so fetch does not run a second round trip beside it. To sync on demand: remote.sh sync-mode $team fetch" >&2
    exit 2
  fi

  mkdir -p "$CONNECTION_ROOT/run" 2>/dev/null || { echo "agmsg: could not create the run directory for the fetch lock" >&2; exit 1; }
  lock="$(_remote_fetch_lock_file "$team")"
  rc=0
  _remote_fetch_lock_take "$team" "$lock" || rc=$?
  if [ "$rc" -eq 2 ]; then exit 1; fi
  if [ "$rc" -ne 0 ]; then rc=0; _remote_fetch_busy "$team" "$lock" "$bound" || rc=$?; exit "$rc"; fi
  # shellcheck disable=SC2064
  trap "_remote_fetch_lock_release $(printf '%q' "$lock") $(printf '%q' "$_REMOTE_FETCH_LOCK_TOKEN")" EXIT
  # A signal ENDS the command (the EXIT trap above does the cleanup). A trap that
  # only cleaned up let the command carry on into the files it had just removed.
  trap 'exit 143' TERM
  trap 'exit 130' INT
  out="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-out.XXXXXX")"
  err="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-err.XXXXXX")"
  # shellcheck disable=SC2064
  trap "_remote_fetch_lock_release $(printf '%q' "$lock") $(printf '%q' "$_REMOTE_FETCH_LOCK_TOKEN"); rm -f $(printf '%q' "$out") $(printf '%q' "$err")" EXIT

  local key_reason=""
  if [ "$keys" -eq 1 ]; then
    # A team pulled before any machine had put its key on the server holds no
    # key here at all. The key is taken from the server's copy as soon as it is
    # there, so such a team unlocks by itself on a later tick. Checked from the
    # team config alone (no process), so a team that holds its key pays nothing.
    local key_id kerr
    key_id="$(_remote_read_config_field "$cfg" '$.remote_key.current.key_id')"
    if { [ -z "$key_id" ] || [ "$key_id" = "null" ] \
         || [ ! -r "$CONNECTION_ROOT/run/remote-credentials/$team/keys/$key_id.key" ]; } \
       && [ "$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')" = "age-v1" ]; then
      kerr="$(mktemp "${TMPDIR:-/tmp}/agmsg-fetch-kerr.XXXXXX")"
      if ! AGMSG_ESCROW_INSTALL_REASON_ONLY=1 bash "$SCRIPT_DIR/remote.sh" escrow-install "$team" >/dev/null 2>"$kerr"; then
        while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || key_reason="$line"; done < "$kerr"
        key_reason="${key_reason#agmsg: }"; key_reason="${key_reason%.}"
      fi
      rm -f "$kerr"
    else
      # Failure here is not the end: the round trip below fails the same way when
      # the server cannot be reached, and says so.
      local key_fetch_status=0
      bash "$SCRIPT_DIR/remote.sh" escrow-sync "$team" --fetch >/dev/null 2>>"$err" || key_fetch_status=$?
      case "$key_fetch_status" in
        16) _remote_key_wait_fetch_denied "$team" ;;
        0|10|11) : ;; # no newer key, installed, or own-key intent (not a missing key by itself)
        *) : ;; # the round trip below reports a network/credential failure
      esac
    fi
  fi

  # unlock installed this team's key but once could not finish bringing the
  # roster and this member's read position in (see `_remote_catch_up_owed_file`
  # above): retry it here, on every fetch, instead of making the user run the
  # internal command named in that earlier failure. Not gated on --no-keys --
  # that flag is about the server-escrow check above, a different concern.
  #
  # A retry that still fails must NOT stop this fetch: the round trip below is
  # what actually moves mail, and an own-key team whose catch-up keeps failing
  # (no identity for the snapshot's key_id, a lasting server-side refusal of
  # roster-snapshot) must go on receiving and sending normally forever, not
  # just until the first retry attempt (#2350 review: this is the no-stop rule,
  # on an own-key team's message delivery). So: say the one line, keep the
  # marker, and carry on into `once` either way. Only the final "nothing
  # queued" claim is withheld while the marker is still set (below), because
  # the roster/read-position gap it names was never actually confirmed closed.
  local catch_up_still_owed=0 catch_up_err=""
  if _remote_catch_up_owed "$team"; then
    if bash "$SCRIPT_DIR/remote-sync.sh" unlock-catch-up --team "$team" >/dev/null 2>>"$err"; then
      _remote_set_catch_up_owed "$team" 0 || true
    else
      while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || catch_up_err="$line"; done < "$err"
      catch_up_err="${catch_up_err#agmsg: }"
      case "$catch_up_err" in *agsy_*) catch_up_err="${catch_up_err%%agsy_*}(address withheld)" ;; esac
      echo "agmsg: fetch of team '$team' still owes bringing in the roster and this member's read position (owed since unlock): ${catch_up_err:-no error detail was reported}; retrying on the next fetch" >&2
      catch_up_still_owed=1
    fi
  fi
  bash "$SCRIPT_DIR/remote-sync.sh" once --team "$team" ${bound:+--max-seconds "$bound"} >"$out" 2>>"$err" || rc=$?

  if [ "$rc" -ne 0 ]; then
    reason=""
    while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || reason="$line"; done < "$err"
    reason="${reason#agmsg: }"
    reason="$(printf '%.200s' "$reason")"
    [ -n "$reason" ] || reason="the round trip failed (exit $rc)"
    # A team with no key yet: say why the key is not here, not only that the
    # round trip had nothing to work with. agmsgd retries such a team every few
    # minutes (its unlock retry), not on every fetch tick.
    if [ "$rc" -eq 12 ] && [ -n "$key_reason" ]; then
      reason="no team key on this machine yet ($(printf '%.160s' "$key_reason")); it is tried again at the next fetch"
    fi
    # A capability address never belongs in a reason: whatever carries one is
    # cut, after every part of the reason is composed.
    case "$reason" in *agsy_*) reason="${reason%%agsy_*}(address withheld)" ;; esac
    echo "agmsg: fetch of team '$team' failed: $reason" >&2
    # 14: past --bound. 12: the team has no sync configuration yet (a supervisor reads that as awaiting_unlock).
    # 18: a newer team key is needed (the one-shot engine's own stated status), so a caller can fetch it.
    if [ "$rc" -eq 14 ] || [ "$rc" -eq 12 ] || [ "$rc" -eq 18 ]; then exit "$rc"; fi
    exit 1
  fi
  line=""
  while IFS= read -r l || [ -n "$l" ]; do case "$l" in *'"event":"fetch.summary"'*) line="$l" ;; esac; done < "$out"
  sent=0 unsent="" pulled=0 blocked="" more=false catching=""
  [[ "$line" =~ \"sent\":([0-9]+) ]] && sent="${BASH_REMATCH[1]}"
  [[ "$line" =~ \"queued\":([0-9]+) ]] && unsent="${BASH_REMATCH[1]}"
  [[ "$line" =~ \"pulled\":([0-9]+) ]] && pulled="${BASH_REMATCH[1]}"
  [[ "$line" =~ \"blocked\":\"([^\"]*)\" ]] && blocked="${BASH_REMATCH[1]}"
  [[ "$line" =~ \"more_waiting\":true ]] && more=true
  # This round's read marks could not go out in time (the bound ran out after the mail was read): a caller that
  # would send them in the same run does not, they go with the next round trip. Said into the file the caller
  # named (agmsg_fetch_round); a hand-run command names none and prints nothing extra.
  if [[ "$line" =~ \"read_state_owed\":true ]] && [ -n "${AGMSG_FETCH_FLAGS_FILE:-}" ]; then
    printf 'read_state_owed\n' > "$AGMSG_FETCH_FLAGS_FILE" 2>/dev/null || true
  fi
  # A bounded round trip that stopped between pages of a long backlog: the server was reached, this computer is
  # still reading older messages. Exit 4 (not a failure; nothing is lost, the place is saved page by page).
  [[ "$line" =~ \"catching_up\":\"([0-9]+)\" ]] && catching="${BASH_REMATCH[1]}"
  if [ -n "$catching" ]; then
    echo "agmsg: team '$team' is still reading older messages: about $catching to go (fetched $pulled this time)" >&2
    exit 4
  fi
  # Owed takes priority over every other successful-round outcome below,
  # including the ordinary "something queued for the next round trip" case:
  # a caller that reads exit 3 (unlike 1/12/14) as "the check still counts,
  # just with a sender-side note" would otherwise see that same reading on
  # a round whose older roster/read-position gap was never actually
  # confirmed closed, and say "nothing new" on an empty local inbox when it
  # cannot know that (#2350 review). So this is checked and exits FIRST,
  # before blocked/unsent are allowed to produce their own exit 3 -- the
  # queued/blocked fact is still stated, inside the same exit-13 line,
  # rather than lost.
  if [ "$catch_up_still_owed" -eq 1 ]; then
    local owed_detail="queued here: 0"
    if [ -n "$blocked" ]; then
      owed_detail="nothing was sent: $blocked"
    elif [ -z "$unsent" ]; then
      owed_detail="whether anything is still queued could not be read"
    elif [ "$unsent" -gt 0 ] || [ "$more" = true ]; then
      owed_detail="$unsent still queued for the next round trip"
    fi
    echo "Fetched team '$team': sent $sent, received $pulled message(s), $owed_detail -- the roster/read-position gap from before unlock is still owed." >&2
    exit 13
  fi
  if [ -n "$blocked" ]; then
    echo "agmsg: team '$team' fetched $pulled message(s); nothing was sent: $blocked" >&2
    exit 3
  fi
  if [ -z "$unsent" ]; then
    echo "agmsg: team '$team' fetched $pulled message(s); whether anything is still queued could not be read" >&2
    exit 3
  fi
  if [ "$unsent" -gt 0 ] || [ "$more" = true ]; then
    echo "agmsg: team '$team' fetched $pulled message(s); sent $sent, $unsent still queued for the next round trip" >&2
    exit 3
  fi
  echo "Fetched team '$team': sent $sent, received $pulled message(s), queued here: 0."
}

# The explicit form of the same catch-up cmd_sync_start already runs
# automatically (#1284): reprocesses quarantine rows this client's own
# earlier parser could not understand, against the parser on disk right now,
# without starting or restarting anything.
cmd_reprocess() {
  local team="${1:?Usage: remote.sh reprocess <team>}"
  [ $# -eq 1 ] || { echo "Usage: remote.sh reprocess <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  local cfg connected_at disconnected_at
  cfg="$(_remote_team_config "$team")"
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then
    echo "agmsg: team '$team' has no active remote binding; connect or pull it first" >&2
    exit 1
  fi
  if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then
    echo "agmsg: team '$team' is disconnected; connect or pull it before reprocessing" >&2
    exit 1
  fi
  _remote_reprocess_team "$team" || exit 1
}

# --- disconnect ------------------------------------------------------------

cmd_disconnect() {
  local team="${1:?Usage: remote.sh disconnect <team>}"
  agmsg_validate_team_name "$team" || exit 1
  local cfg
  cfg="$(_remote_team_config "$team")"
  # "Is it connected" and "which generation" have to come from ONE snapshot, and
  # the snapshot has to be the moment the decision is made. Read under the team
  # lock so a concurrent reconnect cannot land between the two fields, and read
  # both BEFORE stopping the engine: taking the generation afterwards would mean
  # a reconnect during the stop got its own, newer binding adopted as the thing
  # this call had decided to disconnect, and the check would then agree with
  # itself and disconnect the wrong one.
  #
  # binding_revision is the generation: every binding carries one and every write
  # bumps it. The guard used to compare credential_id, which stopped meaning
  # anything the moment connect stopped issuing credentials.
  # The stop is inside the same hold, and that is the point. connect writes its
  # binding under this lock and starts the engine after releasing it, so a
  # reconnect that landed between the snapshot and an unlocked stop would have
  # ITS engine killed by a disconnect that then refuses to write -- the config
  # protected by the check, the engine killed outside it. Holding through the
  # stop means the replacement cannot exist yet when the engine is stopped.
  local connected_at binding_revision
  agmsg_lock_acquire "$TEAMS_DIR/$team" || exit 1
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  binding_revision="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then
    agmsg_lock_release
    echo "agmsg: team '$team' is not connected" >&2
    exit 1
  fi

  # Leaving the engine polling a team we are tearing the binding off of would
  # just error every cycle.
  _remote_sync_engine_stop "$team"
  agmsg_lock_release
  # A disconnected team is not held or restarted: those requests do not outlive the binding.
  rm -f "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" "$CONNECTION_ROOT/run/sync-supervisor/$team.restart"

  # `|| status=$?`, not a bare call followed by `$?`: under `set -e` a function
  # returning non-zero as a statement aborts the script before the next line
  # runs, so the branches below would never be reached and the caller would see
  # a bare exit 2 with nothing said. That was unreachable while the guard was
  # keyed on credential_id and always inert; making the guard work exposed it.
  local local_disconnect_status=0
  _remote_local_disconnect "$team" "$cfg" "$binding_revision" || local_disconnect_status=$?
  if [ "$local_disconnect_status" -eq 2 ]; then
    echo "agmsg: team '$team's binding changed to something else during disconnect — aborting rather than risk clobbering a concurrent connection. Retry if you still want to disconnect the CURRENT binding." >&2
    exit 1
  elif [ "$local_disconnect_status" -ne 0 ]; then
    exit 1
  fi

  rm -f "$(_remote_escrow_pending_file "$team")"
  _remote_set_catch_up_owed "$team" 0 || true
  echo "Disconnected '$team'. Local sync state cleared; sends/reads continue locally."
}

# --- forget ---------------------------------------------------------------

cmd_forget() {
  local team="" yes=0 positional=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --yes) yes=1; shift ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  [ "${#positional[@]}" -eq 1 ] || {
    echo "Usage: remote.sh forget [--yes] <team>" >&2
    exit 1
  }
  team="${positional[0]}"
  agmsg_validate_team_name "$team" || exit 1

  local team_dir cfg connected_at disconnected_at binding_before binding_current \
    binding_revision_before binding_revision_current escaped updated
  team_dir="$TEAMS_DIR/$team"
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || {
    echo "agmsg: team '$team' has no local remote binding to forget" >&2
    exit 1
  }
  agmsg_lock_acquire "$team_dir" || exit 1
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  binding_revision_before="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
  if [ -z "$binding_revision_before" ] || [ "$binding_revision_before" = "null" ]; then
    escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
    updated="$(_remote_sql \
      "SELECT json_set('$escaped', '\$.remote_binding.binding_revision', 1);")"
    agmsg_write_atomic "$cfg" "$updated"
    binding_revision_before=1
  fi
  binding_before="$(_remote_read_config_field "$cfg" '$.remote_binding')"
  agmsg_lock_release
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ]; then
    echo "agmsg: team '$team' has never been connected" >&2
    exit 1
  fi
  if [ -z "$disconnected_at" ] || [ "$disconnected_at" = "null" ]; then
    echo "agmsg: team '$team' is still connected; run this first:" >&2
    echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") disconnect $(agmsg_shq "$team")" >&2
    exit 1
  fi

  # A successful remote connection owns this exact directory. Never resolve
  # through agmsg_db_path here: a malformed or interrupted partition selection
  # must not turn a team-scoped delete into deletion of the shared store.
  local store_dir store_path event_count=0 tables
  store_dir="$(agmsg_storage_dir)/teams/$team"
  store_path="$store_dir/messages.db"
  if [ -f "$store_path" ]; then
    tables="$(agmsg_sqlite "$store_path" \
      "SELECT name FROM sqlite_master WHERE type='table';")" || {
      echo "agmsg: cannot inspect team store '$store_path'; refusing to delete it" >&2
      exit 1
    }
    if case $'\n'"$tables"$'\n' in *$'\nevents\n'*) true ;; *) false ;; esac; then
      event_count="$(agmsg_sqlite "$store_path" "SELECT COUNT(*) FROM events;")"
    fi
    if case $'\n'"$tables"$'\n' in *$'\nmessages\n'*) true ;; *) false ;; esac; then
      # Only legacy rows the event log does not already carry: every message is
      # written to both tables (#689), so counting both in full reports twice
      # the number of messages about to be deleted.
      #
      # The column is asked about rather than assumed. This inspects a store
      # file directly and deliberately never initializes it, so a store written
      # before that column existed is a state this path must survive -- and it
      # has no mirrored rows anyway, which makes the plain count the right
      # answer there. Naming a column that is not there fails the whole query,
      # and an empty result then breaks the arithmetic below rather than the
      # SQL, which is a long way from the cause.
      legacy_dedupe=""
      if [ "$(agmsg_sqlite "$store_path" \
            "SELECT COUNT(*) FROM pragma_table_info('events') WHERE name='legacy_id';" \
            2>/dev/null | LC_ALL=C tr -d '\r')" = "1" ]; then
        legacy_dedupe=" WHERE NOT EXISTS (SELECT 1 FROM events e WHERE e.legacy_id = m.id)"
      fi
      legacy_count="$(agmsg_sqlite "$store_path" \
        "SELECT COUNT(*) FROM messages m$legacy_dedupe;" | LC_ALL=C tr -d '\r')" || {
        echo "agmsg: cannot count messages in team store '$store_path'; refusing to delete it" >&2
        exit 1
      }
      # A count that cannot be proved is not zero. The inspection above already
      # refuses when it cannot read the table list, and this is the same kind of
      # claim: normalising a failed query to 0 would tell the operator there is
      # less to lose than there is, immediately before deleting it. A missing
      # column is a different thing and is handled by the probe above -- that is
      # a store shape we support, not a failure.
      case "$legacy_count" in
        ''|*[!0-9]*)
          echo "agmsg: message count in team store '$store_path' was not a number; refusing to delete it" >&2
          exit 1
          ;;
      esac
      event_count="$((event_count + legacy_count))"
    fi
  fi

  echo "This will forget local team '$team' from this machine."
  echo "Store: $store_path"
  echo "Events: $event_count"
  echo "The server copy remains. Local roster, history, sync configuration, keys, and trust will be deleted."

  if [ "$yes" -ne 1 ]; then
    if [ ! -t 0 ]; then
      echo "agmsg: forget requires an interactive terminal or --yes" >&2
      exit 1
    fi
    local answer=""
    IFS= read -r -p "Type '$team' to confirm: " answer
    if [ "$answer" != "$team" ]; then
      echo "Forget cancelled."
      return
    fi
  fi

  # Revalidate under the registry lock after the operator has confirmed. A
  # reconnect racing the prompt must not have its new active binding deleted.
  agmsg_lock_acquire "$team_dir" || exit 1
  binding_current="$(_remote_read_config_field "$cfg" '$.remote_binding')"
  binding_revision_current="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
  if [ "$binding_revision_current" != "$binding_revision_before" ] ||
     [ "$binding_current" != "$binding_before" ]; then
    agmsg_lock_release
    echo "agmsg: team '$team' changed while forget was waiting; nothing was deleted" >&2
    exit 1
  fi
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  if [ -z "$disconnected_at" ] || [ "$disconnected_at" = "null" ]; then
    agmsg_lock_release
    echo "agmsg: team '$team' became connected while forget was waiting; nothing was deleted" >&2
    exit 1
  fi

  local sync_config trust_root trust_file server_instance_id remote_team_id \
    protocol_version retired_dir
  retired_dir="$TEAMS_DIR/.forget-$team.$$"
  [ ! -e "$retired_dir" ] || {
    agmsg_lock_release
    echo "agmsg: temporary forget path already exists; nothing was deleted" >&2
    exit 1
  }
  sync_config="$(_remote_sync_config_file "$team")"
  trust_root="${AGMSG_SYNC_TRUST_DIR:-$CONNECTION_ROOT/run/remote-trust}"
  server_instance_id="$(_remote_read_config_field "$cfg" '$.remote_binding.server_instance_id')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  protocol_version="$(_remote_read_config_field "$cfg" '$.remote_binding.protocol_version')"
  if ! [[ "$server_instance_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] ||
      ! [[ "$remote_team_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] ||
      [ "$protocol_version" != "1" ]; then
    agmsg_lock_release
    echo "agmsg: team '$team' has an invalid remote binding; refusing to derive deletion paths from it" >&2
    exit 1
  fi
  trust_file="$trust_root/age-v1-$server_instance_id-$remote_team_id-v$protocol_version.json"

  _remote_sync_engine_stop "$team"
  # The files this machine's sync supervision keeps for the team go with it, so a team made
  # later under the same name does not start out held or with the old CA record.
  rm -f "$sync_config" \
    "$CONNECTION_ROOT/run/remote-sync.$team.log" \
    "$CONNECTION_ROOT/run/remote-sync.$team.ca.json" \
    "$CONNECTION_ROOT/run/sync-supervisor/$team.hold" \
    "$CONNECTION_ROOT/run/sync-supervisor/$team.restart"
  _remote_set_catch_up_owed "$team" 0 || true
  local other_cfg trust_referenced=0
  for other_cfg in "$TEAMS_DIR"/*/config.json; do
    [ -f "$other_cfg" ] || continue
    [ "$other_cfg" = "$cfg" ] && continue
    if [ "$(_remote_read_config_field "$other_cfg" '$.remote_binding.server_instance_id')" = "$server_instance_id" ] &&
       [ "$(_remote_read_config_field "$other_cfg" '$.remote_binding.remote_team_id')" = "$remote_team_id" ] &&
       [ "$(_remote_read_config_field "$other_cfg" '$.remote_binding.protocol_version')" = "$protocol_version" ]; then
      trust_referenced=1
      break
    fi
  done
  [ "$trust_referenced" -eq 1 ] || rm -f "$trust_file"
  [ ! -d "$CRED_ROOT/$team" ] || rm -r "$CRED_ROOT/$team"
  [ ! -d "$store_dir" ] || rm -r "$store_dir"

  # Rename is the local commit point: after it, a fresh join may safely create
  # the same display name without racing deletion of the forgotten registry.
  mv "$team_dir" "$retired_dir"
  AGMSG_HELD_LOCKS=""
  trap - EXIT INT TERM
  rm -r "$retired_dir"

  echo "Forgot '$team' on this machine. The server copy was not changed."
}

# _remote_snapshot_binding_for_update <team> <cfg>
# Prints one tab-separated line:
#   endpoint  server_instance_id  remote_team_id  cipher_profile
#   connected_at  disconnected_at  binding_revision
#
# ONE lock acquisition covers both the legacy-revision initialization and the
# reads, so every field describes the same generation of the binding and the
# revision printed is the revision that generation really has. Read outside a
# single lock, the pieces can straddle a concurrent write: the caller judges
# "connected" from one generation and then snapshots the NEXT generation's
# revision -- at which point its CAS validates a write against a state it
# never examined, and a disconnect landing in the gap is silently undone
# (#739 review, round 5).
#
# The revision initialization is cmd_forget's compat move, hoisted: a binding
# written before revisions existed has none, and both CAS functions skip their
# comparison entirely for an empty expected value -- which would disable the
# lifecycle guard for exactly those legacy teams.
_remote_snapshot_binding_for_update() {
  local team="$1" cfg="$2" escaped updated revision endpoint server_instance \
    remote_team_id cipher connected_at disconnected_at
  agmsg_lock_acquire "$TEAMS_DIR/$team" || return 1
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  if [ -n "$endpoint" ] && [ "$endpoint" != "null" ]; then
    revision="$(_remote_read_config_field "$cfg" '$.remote_binding.binding_revision')"
    if [ -z "$revision" ] || [ "$revision" = "null" ]; then
      escaped="$(LC_ALL=C sed "s/'/''/g" "$cfg")"
      updated="$(_remote_sql \
        "SELECT json_set('$escaped', '\$.remote_binding.binding_revision', 1);")"
      agmsg_write_atomic "$cfg" "$updated"
      revision=1
    fi
  else
    revision=""
  fi
  server_instance="$(_remote_read_config_field "$cfg" '$.remote_binding.server_instance_id')"
  remote_team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  cipher="$(_remote_read_config_field "$cfg" '$.remote_binding.cipher_profile')"
  connected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')"
  disconnected_at="$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')"
  agmsg_lock_release
  # Unit separator, NOT tab: several of these fields are legitimately empty
  # (a JSON null reads back as ""), and tab is IFS whitespace -- `read`
  # collapses consecutive whitespace delimiters, shifting every later field
  # left. A non-whitespace separator keeps empty fields empty.
  printf '%s\037%s\037%s\037%s\037%s\037%s\037%s\n' "$endpoint" "$server_instance" \
    "$remote_team_id" "$cipher" "$connected_at" "$disconnected_at" "$revision"
}

# --- set-endpoint ----------------------------------------------------------
#
# Move a connected team's binding to a new address. Only the ADDRESS moves:
# what the team is bound TO is the identity triple (server_instance_id,
# remote_team_id, protocol_version), and the server answering at the new
# address must prove it is that same identity before anything is written.
# _remote_adopt_registration is both the proof and the only writer: it fetches
# the new address's capabilities, refuses unless the server instance matches
# the recorded one (naming both ids when it does not), re-checks that the
# registration is this team's (name and roster), and only then rewrites the
# binding -- endpoint included, binding_revision advanced. There is
# deliberately no unverified path to the write.
#
# A disconnected team is refused: disconnect is the operator renouncing the
# anchor, and `connect --endpoint <new>` is the deliberate re-anchoring move
# for that state. set-endpoint exists for the live team whose address was
# never meant to be permanent -- a port-forward, a tunnel, a machine that
# later got a stable name (#718).
cmd_set_endpoint() {
  local endpoint="" device_endpoint="" team="" positional=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --endpoint) endpoint="${2:?--endpoint requires a value}"; shift 2 ;;
      --endpoint=*) endpoint="${1#--endpoint=}"; shift ;;
      --device-endpoint) device_endpoint="${2:?--device-endpoint requires a value}"; shift 2 ;;
      --device-endpoint=*) device_endpoint="${1#--device-endpoint=}"; shift ;;
      *) positional+=("$1"); shift ;;
    esac
  done
  : "${endpoint:?Usage: remote.sh set-endpoint --endpoint <url> [--device-endpoint <url>] <team>}"
  endpoint="${endpoint%/}"
  if [ -n "$device_endpoint" ]; then
    _remote_validate_endpoint "$device_endpoint" || exit 1
    device_endpoint="${device_endpoint%/}"
  fi
  team="${positional[0]:-}"
  [ -n "$team" ] || { echo "agmsg: set-endpoint requires a team: remote.sh set-endpoint --endpoint <url> <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1

  local cfg old_endpoint server_instance remote_team_id binding_cipher \
    connected_at disconnected_at binding_revision align_out \
    engine_state engine_pid end_state end_pid was_running=0
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  # One atomic snapshot: the fields this command JUDGES from (connected,
  # disconnected, identity) and the revision its CAS will later verify all
  # come from the same generation of the binding, read under one lock hold.
  # Any change after this point -- a disconnect included -- advances the
  # revision past this snapshot and the write refuses.
  IFS=$'\037' read -r old_endpoint server_instance remote_team_id binding_cipher \
    connected_at disconnected_at binding_revision \
    < <(_remote_snapshot_binding_for_update "$team" "$cfg") || {
    echo "agmsg: could not snapshot team '$team' state for the update" >&2
    exit 1
  }
  if [ -z "$connected_at" ] || [ "$connected_at" = "null" ] \
    || [ -z "$server_instance" ] || [ "$server_instance" = "null" ]; then
    echo "agmsg: team '$team' has no remote binding; there is no endpoint to move. Connect or pull it first." >&2
    exit 1
  fi
  if [ -n "$disconnected_at" ] && [ "$disconnected_at" != "null" ]; then
    echo "agmsg: team '$team' is disconnected; set-endpoint moves a live binding only. To re-anchor it deliberately, run connect with the new endpoint." >&2
    exit 1
  fi
  # Decided by the team's own binding, read above with no request: an age-v1
  # team may move to any http:// address, a plaintext team keeps the address rule.
  if [ "$binding_cipher" = age-v1 ]; then
    _remote_validate_endpoint "$endpoint" sealed || exit 1
  else
    _remote_validate_endpoint "$endpoint" || exit 1
  fi
  if [ "$old_endpoint" = "$endpoint" ]; then
    # The binding already names this address -- but the binding is only ONE of
    # the two places that pin it. A failure between the binding write below
    # and the stored-config alignment leaves binding=new / stored config=old,
    # and the remedy this command prints for that state is to re-run itself.
    # So this path must REPAIR, not return on the binding comparison alone
    # (#739 review): the alignment runs, fixing a mismatched stored config and
    # recording a no-op when the two already agree. An engine cannot be
    # running against a mismatched stored config (loadConfig refuses the
    # pair), so there is nothing to stop here.
    align_out="$(bash "$SCRIPT_DIR/remote-sync.sh" set-endpoint --team "$team")" || {
      echo "agmsg: the stored sync configuration could not be aligned with the binding; the sync engine stays stopped until it is. Fix what the message above names, then re-run set-endpoint." >&2
      exit 1
    }
    if printf '%s' "$align_out" | grep -Fq '"changed":true'; then
      echo "Team '$team' already had its binding on $(_remote_endpoint_display "$endpoint"); the stored sync configuration has now been aligned to it. Restart sync with: remote.sh sync start $(agmsg_shq "$team")"
    else
      echo "Team '$team' already uses $(_remote_endpoint_display "$endpoint"); nothing to change."
    fi
    exit 0
  fi

  # Test seam: a two-file barrier that lets the lifecycle-race regressions
  # land a concurrent disconnect / sync start deterministically between this
  # command's state snapshot and its write. No-op unless set.
  if [ -n "${AGMSG_TEST_SET_ENDPOINT_BARRIER:-}" ]; then
    : > "$AGMSG_TEST_SET_ENDPOINT_BARRIER.reached"
    _agmsg_barrier_waited=0
    while [ ! -e "$AGMSG_TEST_SET_ENDPOINT_BARRIER.release" ]; do
      sleep 0.05
      _agmsg_barrier_waited=$((_agmsg_barrier_waited + 1))
      [ "$_agmsg_barrier_waited" -ge 1200 ] && break # 60s safety cap
    done
  fi

  IFS=$'\t' read -r engine_state engine_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  [ "$engine_state" = "running" ] && was_running=1
  _remote_sync_engine_stop "$team" || {
    echo "agmsg: the sync engine did not stop; refusing to move the endpoint under it" >&2
    exit 1
  }

  # The write is compare-and-swap on the snapshotted binding_revision: a
  # concurrent disconnect (or any other binding writer) advances the revision,
  # and this write must refuse rather than overwrite that newer state -- the
  # adopt path rewrites the whole binding, disconnected_at:null included.
  _remote_adopt_registration "$team" "$cfg" "$endpoint" "$remote_team_id" \
    "$binding_cipher" "$server_instance" "$binding_revision" refuse "$device_endpoint" || {
    # A refusal writes nothing, so the binding is as it was: put the engine
    # back rather than leave a refused move to stop sync silently (#1512).
    if [ "$was_running" -eq 1 ]; then
      if _remote_sync_engine_start "$team"; then
        echo "agmsg: the binding was not changed; the sync engine was restarted." >&2
      else
        echo "agmsg: the binding was not changed, but the sync engine is stopped; start it with: remote.sh sync start $(agmsg_shq "$team")" >&2
      fi
    fi
    exit 1
  }

  # Two places pin the address: the binding (moved above) and the stored sync
  # config, whose server_url loadConfig requires to match the binding. The
  # engine-side subcommand aligns the latter after re-verifying the identity
  # end to end; a plain team with no stored config is a recorded no-op. On
  # failure the engine stays stopped and the next start says exactly which
  # two things disagree -- and re-running set-endpoint reaches the repair
  # path above, which retries this alignment.
  bash "$SCRIPT_DIR/remote-sync.sh" set-endpoint --team "$team" >/dev/null || {
    echo "agmsg: the binding now names $(_remote_endpoint_display "$endpoint") but the stored sync configuration still names the old address; re-run set-endpoint (the sync engine stays stopped until both agree)" >&2
    exit 1
  }

  # Decide from BOTH the snapshot and the present: an engine that was running
  # at the snapshot is restarted, and an engine somebody started while this
  # command ran is restarted too (never silently left stopped, and a restart
  # is what hands it the moved address -- a running engine keeps its old
  # config in memory). _remote_sync_engine_start kills a live engine first.
  IFS=$'\t' read -r end_state end_pid < <(_remote_sync_engine_status "$team" --pidfile-only)
  if [ "$was_running" -eq 1 ] || [ "$end_state" = "running" ]; then
    # Same rule as cmd_pull and cmd_connect: the move is this command's purpose
    # and it is done by here, so a start failure reports rather than fails --
    # and, unlike before, does not end the line by claiming a restart that did
    # not happen. This call site arrived while #730 was in review; without the
    # capture the bare call would abort here under `set -e`, because the helper
    # can now return non-zero.
    local engine_restarted=1
    _remote_sync_engine_start "$team" || engine_restarted=0
    local engine_note=" Sync engine restarted."
    [ "$engine_restarted" -eq 1 ] || engine_note=" The sync engine did not restart; the reason is on stderr."
    echo "Endpoint for '$team' moved: $(_remote_endpoint_display "$old_endpoint") -> $(_remote_endpoint_display "$endpoint") (same server instance).$engine_note"
  else
    echo "Endpoint for '$team' moved: $(_remote_endpoint_display "$old_endpoint") -> $(_remote_endpoint_display "$endpoint") (same server instance)."
  fi
}

# ---- device credential flow (accounts contract: device keys, nonce, signed token) ----

# _remote_device_module <args...> runs the shared token module and prints its answer. The module
# keeps the device keys, signs, and holds the token cache; nothing here reads those files.
_remote_device_module() {
  local mod="${AGMSG_DEVICE_TOKEN_MODULE:-$SCRIPT_DIR/internal/device-token.mjs}"
  [ -f "$mod" ] || { echo "agmsg: the device credential module is missing from this install (${mod##*/}); update agmsg" >&2; return 1; }
  AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$(agmsg_resolve_node)" "$mod" "$@"
}

# _remote_device_flow_show <what> <uri> <complete-uri> <user-code> <resumed 0|1> <seconds left>
# Prints the approval link (or address and code) and the wait line.
_remote_device_flow_show() {
  local what="$1" uri="$2" complete_uri="$3" user_code="$4" resumed="$5" expires="$6"
  [ "$expires" -gt 0 ] 2>/dev/null || expires=60
  # The server may prefill the code into a one-click link; use it only when its origin
  # matches verification_uri's, so a server cannot point us at an address we never asked for.
  # The code line stays printed either way: the fallback if the link is unusable, and the
  # value the page shows to compare against, which the walk scripts also read.
  if [ -n "$complete_uri" ] && [ "$(_remote_endpoint_origin "$complete_uri")" = "$(_remote_endpoint_origin "$uri")" ]; then
    echo "To $what, open this link and approve (sign in as an owner or admin):" >&2
    echo "  $complete_uri" >&2
  else
    echo "To $what, open this address, sign in as an owner or admin, and enter the code:" >&2
    echo "  $uri" >&2
  fi
  echo "  code: $user_code" >&2
  if [ "$resumed" -eq 1 ]; then
    echo "(This is the request an earlier run opened; if you already approved it, this finishes now.)" >&2
  fi
  # --link-only returns right after this, so it does not say it is waiting.
  [ "${REMOTE_DEVICE_LINK_ONLY:-0}" = 1 ] || echo "Waiting for approval (up to $(( (expires + 59) / 60 )) minutes)..." >&2
}

# _remote_device_sent_form <body-file> -> listed (the team's id is in e2ee_team_ids or, for a server that lists
# one-team-kind, in own_key_team_ids), empty (that field is an empty list) or absent (no field), as the request
# body says it. A body carries one of the two fields, never both.
_remote_device_sent_form() {
  local doc listed field=e2ee_team_ids
  doc="$(cat "$1" 2>/dev/null)"
  case "$doc" in *'"own_key_team_ids"'*) field=own_key_team_ids ;; esac
  # No field for a team recorded as own can only be a server that does not list the flag: said as nofield,
  # so a saved request to such a server is still resumed.
  case "$doc" in *"\"$field\""*) ;; *) if [ "$REMOTE_DEVICE_TEAM_KIND" = own ]; then printf nofield; else printf absent; fi; return 0 ;; esac
  listed="$(_remote_device_field "$doc" "\$.$field[0]")"
  if [ -n "$listed" ] && [ "$listed" != null ]; then printf listed; else printf empty; fi
}

# _remote_device_flow <origin> <what> <body-file> -> sets REMOTE_DEVICE_ID and REMOTE_DEVICE_NONCE
#
# Opens an approval with the body already built (keys for a new device, or a signed grant request
# for an existing one), shows the address and code, waits, and returns the device id and the
# first nonce. The server sends no credential here: the token is bought afterwards with the
# nonce, through the token module. Nothing local changes in this function.
_remote_device_flow_run() {
  local origin="${1%/}" what="$2" body="$3" allow_resume="${4:-0}" team_id="${5-}" machine="${6-}" rebuild="${7:-0}" out code doc err uri complete_uri user_code device_code interval expires deadline pollbody resumed=0 transient=0 last_transient="" rec="${REMOTE_DEVICE_GRANT_FILE:-}"
  REMOTE_DEVICE_ID=""
  REMOTE_DEVICE_NONCE=""
  REMOTE_DEVICE_DATA_PLANE_URL=""
  REMOTE_DEVICE_FLOW_CODE_HTTP_STATUS=""
  out="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-out.XXXXXX")"
  pollbody="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-poll.XXXXXX")"
  # A request the owner may already be approving: an earlier run of this same command was
  # stopped while it waited. Its device code (a polling secret, never printed) is kept in a
  # private record; a rerun polls that same grant first, so the owner's approval is not wasted.
  if [ "$allow_resume" = 1 ] && [ -n "$rec" ] && [ -s "$rec" ]; then
    local tag exp_at ivl dc uc u cu
    local ignored_what ignored_line sent_form
    { IFS= read -r tag; IFS= read -r exp_at; IFS= read -r ivl; IFS= read -r dc; IFS= read -r uc; IFS= read -r u; IFS= read -r cu; IFS= read -r ignored_what; IFS= read -r ignored_line; IFS= read -r sent_form; } < "$rec" || true
    # A request an older version saved said nothing about its team's kind (or said the empty list), and the
    # approval would then write an ordinary record for a team that keeps its own key. For such a team only a
    # request that carried the right form is polled; any other is dropped and asked for anew.
    case "$REMOTE_DEVICE_TEAM_KIND:$sent_form" in
      own:listed|own:nofield|unrecorded:absent|unrecorded:nofield|default:*|:*) ;;
      own:*|unrecorded:*) tag="" ;;
    esac
    # The saved code is polled even when the clock says the first window is over: an approved grant
    # may be collected well after the request's own 15 minutes, and only the server knows. A code a
    # day past its end is dropped without asking.
    if [ "$tag" = device-grant-v1 ] && [ -n "$dc" ] && [ -n "$uc" ] && [ -n "$u" ] && [[ "$exp_at" =~ ^[0-9]+$ ]] \
       && [ $(( exp_at + 86400 )) -gt "$(date +%s)" ]; then
      resumed=1
      device_code="$dc"; user_code="$uc"; uri="$u"; complete_uri="$cu"; interval="$ivl"
      case "$interval" in ''|*[!0-9]*) interval=5 ;; esac
      expires=$(( exp_at - $(date +%s) ))
      # Past the first window: a new bound for this wait, in case the owner has not approved yet.
      [ "$expires" -gt 0 ] || expires=900
    else
      echo "agmsg: the approval request an earlier run opened is no longer usable; asking for a new one." >&2
      rm -f "$rec"
    fi
  fi
  local rl_try=0 rl_wait rl_said=0
  # Device resume (rc.11: an approved key set never needs a second approval), tried before
  # asking for a new code at all -- only when there is no saved request to poll instead (the
  # branch above) and this install's own records show no device id for this origin yet: a
  # restored backup that kept the sign and age keys but lost run/device/device.json may still
  # hold a key the owner already approved, through some other run entirely.
  if [ "$resumed" -eq 0 ] && ! _remote_device_known_at "$origin"; then
    if _remote_device_recover_by_proof "$origin"; then
      # Resume already bought and cached the first token (the module's job, same as this
      # function's own adopt step below): nothing more to exchange here.
      rm -f "$out" "$pollbody"
      return 0
    fi
    # An ambiguous match or a persistent rate limit is a stop here too, not a silent
    # fallback to a new approval code.
    if [ "$REMOTE_DEVICE_RECOVER_FALLBACK" -eq 0 ]; then
      rm -f "$out" "$pollbody"
      return 1
    fi
  fi
  if [ "$resumed" -eq 0 ]; then
    local reused_try=0
    while :; do
      code="$(_remote_http_json_call POST "$origin/v1/device/code" "$body" "$out")" || code="000"
      if [ "$code" = "429" ]; then
        # Rate limited: ask again after the server's wait instead of ending the approval. When the
        # wait is longer than this command's own bound, or after a few asks, say so and stop;
        # nothing has changed.
        rl_try=$((rl_try + 1))
        rl_wait="$(_remote_rate_limit_wait "$out" "$rl_try")"
        if [ "$rl_try" -ge "$_REMOTE_RATE_LIMIT_TRIES" ] || [ "$rl_wait" -gt 60 ]; then
          echo "agmsg: rate limited by the server, retry after ${rl_wait} seconds: no approval was opened, and nothing was changed." >&2
          break
        fi
        echo "agmsg: the server asked this machine to slow down; asking again in ${rl_wait} seconds." >&2
        sleep "$rl_wait"
        # The key proof's issued_at is checked against the clock, not just signed once: a body
        # built before the wait would be stale by the time it is sent again, so it is rebuilt
        # fresh (strictly later issued_at, new key_proof) rather than resent as-is (rc.12). A
        # rebuild that fails ends the one-shot here: posting the old body again would risk a
        # second request the server already saw once (key_proof_reused) or a stale one it never
        # would have accepted.
        if [ "$rebuild" = 1 ]; then
          _remote_device_rebuild_body "$origin" "$team_id" "$machine" "$body" || { rm -f "$out" "$pollbody"; return 1; }
        fi
        continue
      fi
      if [ "$rebuild" = 1 ] && [ "$code" = "400" ] \
         && [ "$(_remote_device_field "$(cat "$out")" '$.error')" = "key_proof_reused" ] && [ "$reused_try" -eq 0 ]; then
        # The server accepts each (sign key, issued_at) proof once: this body's answer was
        # already consumed by a request whose own answer this run never saw (lost on the wire,
        # or a previous run of this same command). One fresh signature, one more try; a second
        # key_proof_reused past that is a real stated error, not a request kept forever.
        reused_try=1
        _remote_device_rebuild_body "$origin" "$team_id" "$machine" "$body" || { rm -f "$out" "$pollbody"; return 1; }
        continue
      fi
      break
    done
    # Read by a caller (reapprove, grant-add) that wants to tell "this address does
    # not serve device routes at all" apart from a real refusal on a route it does
    # serve -- without a second request, and correct whatever a stale health
    # listing says (agmsg cloud's sync host lists device-approval for older
    # clients even though it does not serve it).
    REMOTE_DEVICE_FLOW_CODE_HTTP_STATUS="$code"
    if [ "$code" != "200" ]; then
      err="$(_remote_device_field "$(cat "$out")" '$.error')"
      _remote_say_server_message "$(cat "$out" 2>/dev/null || true)"
      rm -f "$out" "$pollbody"
      case "$err" in
        device_keys_required) echo "agmsg: this server asks for device keys, which this agmsg does not send; update agmsg and run the command again. Nothing was changed" >&2 ;;
        key_proof_reused) echo "agmsg: the server saw this request twice; run the command again" >&2 ;;
        *) echo "agmsg: the server did not open an approval (HTTP $code${err:+, $err}); nothing was changed" >&2 ;;
      esac
      return 1
    fi
    doc="$(cat "$out")"
    device_code="$(_remote_device_field "$doc" '$.device_code')"
    user_code="$(_remote_device_field "$doc" '$.user_code')"
    uri="$(_remote_device_field "$doc" '$.verification_uri')"
    complete_uri="$(_remote_device_field "$doc" '$.verification_uri_complete')"
    interval="$(_remote_device_field "$doc" '$.interval')"
    expires="$(_remote_device_field "$doc" '$.expires_in')"
    case "$interval" in ''|*[!0-9]*) interval=5 ;; esac
    case "$expires" in ''|*[!0-9]*) expires=900 ;; esac
    if [ -z "$device_code" ] || [ -z "$user_code" ] || [ -z "$uri" ]; then
      rm -f "$out" "$pollbody"
      echo "agmsg: the server's approval answer was incomplete; nothing was changed" >&2
      return 1
    fi
    # Kept so that a rerun after this process is stopped polls the same grant. 0600; the device
    # code is a polling secret and is never printed. A record that cannot be written is said once.
    if [ -n "$rec" ]; then
      mkdir -p "$CRED_ROOT" 2>/dev/null
      if ! ( umask 077; printf 'device-grant-v1\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n' "$(( $(date +%s) + expires ))" "$interval" "$device_code" "$user_code" "$uri" "$complete_uri" "$what" "${REMOTE_RERUN_LINE:-}" "$(_remote_device_sent_form "$body")" > "$rec.tmp.$$" ) 2>/dev/null \
         || ! mv -f "$rec.tmp.$$" "$rec" 2>/dev/null; then
        rm -f "$rec.tmp.$$" 2>/dev/null
        echo "agmsg: the approval request could not be saved, so stopping this command before the owner approves would waste the request." >&2
      fi
    fi
  fi
  # A saved request is polled once before its link is shown: a link that has expired or was denied
  # is never printed, so the user only sees the new one the caller asks for next.
  local shown=0
  if [ "$resumed" -eq 0 ]; then
    _remote_device_flow_show "$what" "$uri" "$complete_uri" "$user_code" 0 "$expires"
    shown=1
  fi
  printf '{"device_code":"%s","client_id":"%s"}' "$device_code" "$_REMOTE_DEVICE_CLIENT_ID" > "$pollbody"
  deadline=$(( $(date +%s) + expires ))
  while :; do
    code="$(_remote_http_json_call POST "$origin/v1/device/token" "$pollbody" "$out")" || code="000"
    doc="$(cat "$out" 2>/dev/null || true)"
    if [ "$code" = "200" ]; then
      [ "$shown" -eq 1 ] || echo "agmsg: the request an earlier run opened was approved; finishing." >&2
      break
    fi
    err="$(_remote_device_field "$doc" '$.error')"
    if [ "$code" = "429" ]; then
      # Rate limited while waiting: the approval is still open, so this is a longer pause and not an
      # end. The server's wait is a minimum for the next poll; without one the poll interval stands.
      rl_wait="$(_remote_device_field "$doc" '$.retry_after_s')"
      case "$rl_wait" in ''|*[!0-9]*) rl_wait=0 ;; esac
      [ "${#rl_wait}" -le 4 ] || rl_wait=3600
      [ "$rl_wait" -le "$interval" ] || interval="$rl_wait"
      if [ "$rl_said" -eq 0 ]; then
        rl_said=1
        echo "agmsg: the server asked this machine to slow down; still waiting for the approval." >&2
      fi
      err="authorization_pending"
    fi
    case "$err" in
      authorization_pending) : ;;
      slow_down)
        interval="$(_remote_device_field "$doc" '$.interval')"
        case "$interval" in ''|*[!0-9]*) interval=10 ;; esac ;;
      access_denied)
        rm -f "$out" "$pollbody"
        if [ "$resumed" -eq 1 ]; then
          echo "agmsg: the approval request an earlier run opened was denied; asking for a new one." >&2; return 3
        fi
        echo "agmsg: the approval was denied; nothing was changed" >&2; return 1 ;;
      machine_exists)
        rm -f "$out" "$pollbody"
        echo "agmsg: a device with this name is already connected on that server; nothing was changed." >&2
        echo "agmsg: run the command again with --machine-name <another name> for this machine." >&2
        return 1 ;;
      expired_token)
        rm -f "$out" "$pollbody"
        if [ "$resumed" -eq 1 ]; then
          echo "agmsg: the approval request an earlier run opened expired; asking for a new one." >&2; return 3
        fi
        echo "agmsg: the approval expired; run the command again for a new code. Nothing was changed" >&2; return 1 ;;
      *)
        # On a resumed poll only a definitive refusal ends the saved request: a JSON error answer on a 4xx
        # (other than 429). A 429, a 5xx, a body that is not JSON, or no answer at all says nothing about
        # the grant: it is kept and asked again, more slowly.
        if [ "$resumed" -eq 1 ]; then
          case "$code" in
            429) transient=1 ;;
            4??) if [ -n "$err" ]; then transient=0; else transient=1; fi ;;
            *) transient=1 ;;
          esac
          if [ "$transient" -eq 1 ]; then
            last_transient="${code:-000}"
            [ "$interval" -ge 30 ] || interval=$(( interval * 2 > 30 ? 30 : interval * 2 ))
            [ "$interval" -gt 0 ] || interval=5
          else
            rm -f "$out" "$pollbody"
            # A grant that was approved but already consumed (or is gone) cannot be collected again. A server
            # route that gives the device id back on proof of possession of this machine's keys belongs here:
            # when _remote_device_recover_by_proof answers, the approval is not asked for again.
            if _remote_device_recover_by_proof "$origin" "$device_code"; then
              return 0
            fi
            if [ "$REMOTE_DEVICE_RECOVER_FALLBACK" -eq 0 ]; then
              # The stop was already stated by _remote_device_recover_by_proof itself
              # (an organization it will not guess, or a persistent 429/5xx/network):
              # never a new approval here, which would only waste the owner's attention.
              # The saved request is kept: it may still settle (the rate limit clears, or
              # the server comes to list one less organization) without asking again.
              REMOTE_DEVICE_KEEP_GRANT=1
              return 1
            fi
            echo "agmsg: the approval request an earlier run opened can no longer be used (HTTP $code${err:+, $err}); asking for a new one." >&2
            return 3
          fi
        elif [ "$code" != "000" ]; then
          _remote_say_server_message "$doc"
          rm -f "$out" "$pollbody"
          echo "agmsg: the server refused the approval (HTTP $code${err:+, $err}); nothing was changed" >&2
          return 1
        fi ;;
    esac
    if [ "$shown" -eq 0 ]; then
      _remote_device_flow_show "$what" "$uri" "$complete_uri" "$user_code" 1 "$(( deadline - $(date +%s) ))"
      shown=1
    fi
    # `reapprove --link-only` (REMOTE_DEVICE_LINK_ONLY=1): the request is open and its link has been
    # shown; stop here and keep the saved request, so the same command without the option polls this
    # very grant and finishes it. Reached only when the answer was still pending (an approved or
    # refused grant left the loop above), and only the one caller sets the variable.
    if [ "${REMOTE_DEVICE_LINK_ONLY:-0}" = 1 ]; then
      rm -f "$out" "$pollbody"
      REMOTE_DEVICE_KEEP_GRANT=1
      return 4
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
      rm -f "$out" "$pollbody"
      if [ "$resumed" -eq 1 ] && [ -n "$last_transient" ] && [ "$err" != authorization_pending ]; then
        # The server could not be reached for an answer in time: nothing is known about the grant, so
        # the saved request stays and the same line, run again, polls it.
        REMOTE_DEVICE_KEEP_GRANT=1
        echo "agmsg: the server did not answer about the earlier approval request in time (last answer: HTTP $last_transient); the request is kept. Run the same line again. Nothing was changed" >&2
        return 1
      fi
      echo "agmsg: no approval before the code expired; run the command again. Nothing was changed" >&2
      return 1
    fi
    sleep "$interval"
  done
  REMOTE_DEVICE_ID="$(_remote_device_field "$doc" '$.device_id')"
  REMOTE_DEVICE_NONCE="$(_remote_device_field "$doc" '$.nonce')"
  REMOTE_DEVICE_ORG="$(_remote_device_field "$doc" '$.org_id')"
  [ "$REMOTE_DEVICE_ORG" != null ] || REMOTE_DEVICE_ORG=""
  # Agmsg cloud's api/sync host split: data calls move to this origin when the server
  # names one and it is exactly an https origin (no path/query/userinfo) -- anything
  # else is not a partial match, it is not used, and device code/token/approval stay
  # on the endpoint given.
  local data_plane_url
  data_plane_url="$(_remote_device_field "$doc" '$.data_plane_url')"
  if [ -n "$data_plane_url" ] && _remote_valid_data_plane_url "$data_plane_url"; then
    REMOTE_DEVICE_DATA_PLANE_URL="$data_plane_url"
  fi
  # The team the owner chose (or allowed), when the server names exactly one: a pull by name then
  # needs no lookup. Several, or none, leave the lookup / --team-id path as it was.
  local poll_team poll_second
  poll_team="$(_remote_device_field "$doc" '$.team_ids[0]')"
  poll_second="$(_remote_device_field "$doc" '$.team_ids[1]')"
  REMOTE_DEVICE_TEAM_ID=""
  if [ -n "$poll_team" ] && [ -z "$poll_second" ] && [ "${#poll_team}" -eq 36 ]; then
    case "$poll_team" in *[!0-9A-Fa-f-]*) ;; *) REMOTE_DEVICE_TEAM_ID="$poll_team" ;; esac
  fi
  rm -f "$out" "$pollbody"
  if [ -z "$REMOTE_DEVICE_ID" ] || [ -z "$REMOTE_DEVICE_NONCE" ]; then
    echo "agmsg: the server approved but sent no device id; nothing was changed" >&2
    return 1
  fi
}

# _remote_device_hint_data_origin <origin> -> the data origin of a local team already bound
# through this exact control origin, if there is exactly one such team on disk; printed and 0,
# or 1 and nothing printed. One pass over local team configs (no network): used only to tell
# device-resume which organization this install already had, never to pick one it never had.
_remote_device_hint_data_origin() {
  local origin="${1%/}" node out
  node="$(agmsg_resolve_node)" || return 1
  # One process reading every local team's config directly (no sqlite, no jq): the set of
  # teams is normally small and this runs once per recovery attempt, never on a tick.
  out="$("$node" -e '
    const fs = require("fs"), path = require("path");
    const [teamsDir, origin] = process.argv.slice(1);
    let found = null, entries = [];
    try { entries = fs.readdirSync(teamsDir); } catch { entries = []; }
    for (const name of entries) {
      let cfg;
      try { cfg = JSON.parse(fs.readFileSync(path.join(teamsDir, name, "config.json"), "utf8")); } catch { continue; }
      const rb = cfg && cfg.remote_binding;
      if (!rb || typeof rb.endpoint !== "string" || !rb.endpoint) continue;
      const ep = rb.endpoint.replace(/\/$/u, "");
      const control = (typeof rb.device_endpoint === "string" && rb.device_endpoint ? rb.device_endpoint : ep).replace(/\/$/u, "");
      if (control !== origin) continue;
      if (found !== null && found !== ep) process.exit(1);
      found = ep;
    }
    if (found === null) process.exit(1);
    process.stdout.write(found);
  ' "$TEAMS_DIR" "$origin" 2>/dev/null)" || return 1
  printf '%s' "$out"
}

# _remote_device_recover_by_proof <origin> <device-code> -> 0 when the device id (and a first
# nonce) were recovered by proving possession of this machine's two device keys, with
# REMOTE_DEVICE_ID / REMOTE_DEVICE_NONCE set (REMOTE_DEVICE_NONCE empty: the caller's adopt buys
# its own nonce). 1 otherwise. REMOTE_DEVICE_RECOVER_FALLBACK then tells the caller whether to ask
# for a new approval (1: no row answers to these keys, or the server does not offer the feature --
# the same as a plain 404 always was) or to stop instead (0: a saved organization's row was not
# among the answer -- never picked from a different organization, automatically; no saved hint and
# any answer, even a single one -- never picked silently with nothing this install already had; or
# the server kept answering 429/5xx/network past this one call's own bound -- never turned into a
# new, needless approval).
REMOTE_DEVICE_RECOVER_FALLBACK=1
_remote_device_recover_by_proof() {
  local origin="${1%/}" node doc status orgs hint args
  REMOTE_DEVICE_RECOVER_FALLBACK=1
  _remote_server_lists_feature "$origin" device-resume || return 1
  node="$(agmsg_resolve_node)" || return 1
  args=(resume "$origin")
  if [ -n "${REMOTE_DEVICE_RESUME_ORG:-}" ]; then
    args+=(--org "$REMOTE_DEVICE_RESUME_ORG")
  else
    hint="$(_remote_device_hint_data_origin "$origin" 2>/dev/null)" || hint=""
    [ -n "$hint" ] && args+=(--data-origin "$hint")
  fi
  if doc="$(AGMSG_INSTALL_DIR="$CONNECTION_ROOT" "$node" "$(_remote_device_token_module)" "${args[@]}" 2>/dev/null)"; then
    REMOTE_DEVICE_ID="$(_remote_device_field "$doc" '$.device_id')"
    REMOTE_DEVICE_NONCE=""
    REMOTE_DEVICE_DATA_PLANE_URL=""
    local dp org
    dp="$(_remote_device_field "$doc" '$.data_origin')"
    if [ -n "$dp" ] && [ "$dp" != null ] && _remote_valid_data_plane_url "$dp"; then
      REMOTE_DEVICE_DATA_PLANE_URL="$dp"
    fi
    [ -n "$REMOTE_DEVICE_ID" ] || return 1
    # The answer is used as it is (rc.12): one organization, or the saved one breaking a tie among
    # several. Either way nothing was guessed, but the owner never asked for this one by hand, so
    # it is named rather than joined silently.
    org="$(_remote_device_field "$doc" '$.org_id')"
    [ -z "$org" ] || [ "$org" = null ] || echo "agmsg: this machine was already approved in organization '$org'; using it." >&2
    return 0
  fi
  if _remote_device_unchanged_refusal "$doc"; then
    REMOTE_DEVICE_RECOVER_FALLBACK=0
    return 1
  fi
  status="$(_remote_device_field "$doc" '$.status')"
  case "$status" in
    ''|not_found) REMOTE_DEVICE_RECOVER_FALLBACK=1 ;;
    ambiguous)
      REMOTE_DEVICE_RECOVER_FALLBACK=0
      orgs="$(_remote_device_field "$doc" '$.orgs')"
      echo "agmsg: this machine's device key is already approved in more than one organization on that server, and agmsg will not guess which one is yours (organizations: ${orgs:-unknown}). Run the same line again with --org <org> naming the right one, or remove the machine from the organization that is not yours. Nothing was changed." >&2 ;;
    rate_limited)
      REMOTE_DEVICE_RECOVER_FALLBACK=0
      echo "agmsg: the server is rate-limiting this machine's approval recovery; run the same command again shortly. Nothing was changed" >&2 ;;
    *)
      REMOTE_DEVICE_RECOVER_FALLBACK=0
      echo "agmsg: could not recover this machine's earlier approval ($status); run the same command again shortly. Nothing was changed" >&2 ;;
  esac
  return 1
}

# _remote_device_flow <origin> <what> <body-file> [<team_id> <machine>]: _remote_device_flow_run
# with the request kept between runs. The record is keyed by the server and by who asks for what
# (see below), so another request never reuses it. It stays only when this
# process is stopped while it waits; every way the flow ends removes it. A request the server no
# longer accepts (expired, denied, refused) is said and replaced by a new one, once.
#
# <team_id> and <machine>, when given, mark <body-file> as a fresh-device code body built by
# _remote_device_new_body (key proof included): a re-post after a 429 or a key_proof_reused signs
# a new one rather than resending the same issued_at (rc.12). grant-add's body carries no key
# proof and is resent as-is, so it calls this with 3 arguments.
_remote_device_flow() {
  local origin="${1%/}" body="$3" team_id="${4-}" machine="${5-}" rebuild=0 k1 k2 rc=0 doc
  [ $# -ge 5 ] && rebuild=1
  # Keyed by the server and by who is asking for what: this machine's two public device keys and
  # the team asked for. Not by the machine's label or the markers, which a rebuilt computer
  # (another host name) would change without changing the request.
  doc="$(cat "$body" 2>/dev/null)"
  k1="$(printf '%s' "$origin" | agmsg_sha1)"
  k2="$(printf '%s|%s|%s|%s' "$(_remote_device_field "$doc" '$.device_recipient')" "$(_remote_device_field "$doc" '$.device_sign_key')" \
        "$(_remote_device_field "$doc" '$.device_id')" "$(_remote_device_field "$doc" '$.team_ids[0]')" | agmsg_sha1)"
  REMOTE_DEVICE_GRANT_FILE="$CRED_ROOT/device-grant.${k1:0:12}${k2:0:12}"
  REMOTE_DEVICE_KEEP_GRANT=0
  _remote_device_flow_run "$1" "$2" "$3" 1 "$team_id" "$machine" "$rebuild" || rc=$?
  if [ "$rc" -eq 3 ]; then
    rm -f "$REMOTE_DEVICE_GRANT_FILE"
    rc=0
    _remote_device_flow_run "$1" "$2" "$3" 0 "$team_id" "$machine" "$rebuild" || rc=$?
  fi
  [ "$REMOTE_DEVICE_KEEP_GRANT" = 1 ] || rm -f "$REMOTE_DEVICE_GRANT_FILE"
  REMOTE_DEVICE_GRANT_FILE=""
  return "$rc"
}

# _remote_host_line -> the one host answer (terminal-record.sh identify --write), printed once per
# run on stderr before an approval body is built, so the env markers and anchor in the body come
# from the same answer the line shows. It reads and writes the record of the store the body is
# built from (CONNECTION_ROOT, which AGMSG_SYNC_CONNECTION_DIR may move), and tells the body
# builder that store is already done. Best effort: an identification that fails says plain.
_REMOTE_HOST_LINE_SAID=0
_remote_host_line() {
  [ "$_REMOTE_HOST_LINE_SAID" -eq 0 ] || return 0
  _REMOTE_HOST_LINE_SAID=1
  echo "agmsg: $(SKILL_DIR="$CONNECTION_ROOT" bash "$SCRIPT_DIR/terminal-record.sh" identify --write 2>/dev/null || echo "host: plain (could not be identified)")" >&2
  export AGMSG_HOST_RECONCILED="$CONNECTION_ROOT"
}

# _remote_device_new_body <origin> <team-id> <machine> <body-file> [<issued-at-after>] -> the
# device/code body for a new device: this install's two public device keys, the machine label,
# the team asked for and the environment markers. Only public keys are in it. The markers go only
# to a server that lists "env-markers" (an older one refuses a field it does not know), and then
# even when none matched (an empty array): a missing field reads as a pre-1.10 client that is
# always-on (#2124).
#
# <issued-at-after>, when given, is the key proof's issued_at from a body this same device/code
# request already sent once (a 429 or a key_proof_reused on it): the new body's issued_at is
# forced strictly past it, never the clock's own second alone, so a re-sign within the same wall
# clock second cannot reproduce the refused request's exact signature (rc.12).
_remote_device_new_body() {
  local origin="$1" team_id="$2" machine="$3" body="$4" issued_at_after="${5:-}" args
  # One builder for this body (device-token.mjs code-body), shared with the agmsg
  # cloud CLI: env markers and the install anchor are added only when the server
  # lists env-markers / machine-anchor. The feature list read here (one /v1/health
  # call, cached per origin) is passed in, so the module does not read it again.
  # A server whose health cannot be read gets a body with neither, as before.
  local features=""
  _remote_server_lists_feature "$origin" env-markers >/dev/null || true
  [ "$_REMOTE_HEALTH_OK" -eq 1 ] && features="${_REMOTE_HEALTH_FEATURES# }"
  # Keys kept in a key file are made (or found, never replaced), written and read back BEFORE the
  # request body is built, so an approval always binds a key that is already on disk.
  if [ -n "${AGMSG_KEY_FILE:-}" ]; then
    local kf_err
    kf_err="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/key-file-cli.mjs" create "$AGMSG_KEY_FILE" 2>&1 >/dev/null </dev/null)" || {
      echo "${kf_err:-agmsg: the key file could not be made or read}; nothing was asked of the server" >&2; return 1; }
  fi
  args=(code-body "$origin" --machine "$machine" --features "$features")
  # The module checks the name after NFC, with the server's own rule, and refuses with a stated
  # line; an empty --agent-name= is passed on so it is refused too, never taken as "not given".
  [ "$REMOTE_DEVICE_AGENT_NAME_SET" -eq 1 ] && args+=("--agent=$REMOTE_DEVICE_AGENT_NAME")
  [ -n "$team_id" ] && args+=(--team "$team_id")
  # Said only for a team connected with --e2ee; the server keeps it and refuses a server-held epoch later.
  if [ "$REMOTE_DEVICE_E2EE" -eq 1 ] || [ "$REMOTE_DEVICE_TEAM_KIND" = own ]; then args+=(--e2ee)
  elif [ "$REMOTE_DEVICE_TEAM_KIND" = unrecorded ]; then args+=(--e2ee-unset)
  fi
  [[ "$issued_at_after" =~ ^[0-9]+$ ]] && args+=(--issued-at-after "$issued_at_after")
  # Exit 3 is a refused --agent-name, already stated by the module; passed on so the caller adds
  # no second line.
  _remote_device_module "${args[@]}" > "$body" || return $?
}

# _remote_device_rebuild_body <origin> <team-id> <machine> <body-file> -> re-signs <body-file> in
# place with a fresh, strictly-later issued_at (read from the body already there) before a 429 or
# a key_proof_reused is asked again. On any failure (the module crashes, the write fails) <body-
# file> is left exactly as it was and this returns 1: the caller must end the one-shot without
# posting it again, never fall back to resending a body that may already be stale or reused.
_remote_device_rebuild_body() {
  local origin="$1" team_id="$2" machine="$3" body="$4" prev issued_at_after=""
  prev="$(_remote_device_field "$(cat "$body" 2>/dev/null)" '$.issued_at')"
  [[ "$prev" =~ ^[0-9]+$ ]] && issued_at_after="$prev"
  if ! _remote_device_new_body "$origin" "$team_id" "$machine" "$body.rebuild" "$issued_at_after"; then
    rm -f "$body.rebuild"
    echo "agmsg: could not sign a fresh request; nothing more was sent" >&2
    return 1
  fi
  mv -f "$body.rebuild" "$body"
}

# _remote_device_adopt <origin> -> stores the approved device and buys its first token.
# The module's answer is a state word; a refusal is stated, never retried here.
_remote_device_adopt() {
  local origin="$1" team="$2" state args
  args=(adopt "$origin" "$REMOTE_DEVICE_ID" "$REMOTE_DEVICE_NONCE" --api-origin "$origin")
  [ -z "${REMOTE_DEVICE_DATA_PLANE_URL:-}" ] || args+=(--data-origin "$REMOTE_DEVICE_DATA_PLANE_URL")
  if state="$(_remote_device_module "${args[@]}" 2>/dev/null)"; then
    # Keys kept in a key file: the organization the server named is recorded in it now, the one
    # write at approval. A failure is said and does not undo the approval.
    if [ -n "${AGMSG_KEY_FILE:-}" ] && [ -n "$REMOTE_DEVICE_ORG" ] && [ -n "$REMOTE_DEVICE_AGENT_NAME" ]; then
      local ns_err
      ns_err="$("$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/key-file-cli.mjs" set-namespace "$AGMSG_KEY_FILE" \
        --org "$REMOTE_DEVICE_ORG" --agent "$REMOTE_DEVICE_AGENT_NAME" 2>&1 >/dev/null </dev/null)" \
        || echo "agmsg: approved, but ${ns_err#agmsg: }. To finish saving this approval in the key file, run: $(agmsg_shq "$(agmsg_resolve_node)") $(agmsg_shq "$SCRIPT_DIR/internal/key-file-cli.mjs") set-namespace $(agmsg_shq "$AGMSG_KEY_FILE") --org $(agmsg_shq "$REMOTE_DEVICE_ORG") --agent $(agmsg_shq "$REMOTE_DEVICE_AGENT_NAME")" >&2
    fi
    # A refusal the engine recorded under the old credential says nothing about the new one, and
    # status would keep printing it until an engine cycle succeeds. The approval is done and stays
    # done either way; a record that cannot be removed is said, with the path to remove by hand.
    local refusal_file
    refusal_file="$(_remote_sync_engine_refusal "$team")"
    local refusal_code
    refusal_code="$(_remote_read_config_field "$refusal_file" '$.code' 2>/dev/null)" || refusal_code=""
    case "$refusal_code" in
      key-import-required|key-approval-required)
        case "$(_remote_read_config_field "$refusal_file" '$.status' 2>/dev/null)" in ''|null) return 0 ;; esac ;;
    esac
    if ! rm -f "$refusal_file" 2>/dev/null; then
      echo "agmsg: the new credential is stored, but the old refusal record for team '$team' could not be removed, so status may still show it until a sync cycle succeeds. Look at $(agmsg_shq "$refusal_file"): if it is the refusal file, fix its permissions and remove it; if it is something else, move it aside and run this command again" >&2
    fi
    return 0
  fi
  if _remote_device_unchanged_refusal "$state"; then return 1; fi
  case "$state" in
    '') echo "agmsg: the approved device could not be stored; run the command again" >&2 ;;
    *) echo "agmsg: $(_remote_credential_say "$state" "$team" "$origin" || echo "the server refused the new credential ($state)")" >&2 ;;
  esac
  return 1
}

# remote.sh reapprove <team> [--machine-name <name>] [--agent-name <name>]
#
# Runs the device approval again and replaces only the credential. The team binding, its
# cursors, the unsent messages, read state and installed keys stay as they are. The binding
# keeps the server's address only (no secret path), so an address an older version stored with
# a path is cut back to the server's own address afterwards.
# _remote_legacy_cloud_device_origin <endpoint> -> the approval (device) origin for a team bound by
# an agmsg 1.9 cloud address (https://sync.<domain>/t/<secret>), or nothing. That address names the
# sync host only; 1.10 approves at the API host. In order: the agmsg cloud CLI's own record of the
# address (its credentials file names the API origin it was issued by), then the sync. -> api. rule
# for agmsg cloud's own host names only (sync.agmsg.cloud, sync.<env>.agmsg.cloud). Prints nothing for any other address (OSS: the same origin).
_remote_legacy_cloud_device_origin() {
  local endpoint="$1" path host origin cred found=""
  case "$endpoint" in *://*/t/?*) ;; *) return 0 ;; esac
  cred="${AGMSG_CLOUD_HOME:-$HOME/.agmsg-cloud}/credentials.json"
  if [ -f "$cred" ] && command -v python3 >/dev/null 2>&1; then
    found="$(python3 - "$cred" "$endpoint" <<'PY' 2>/dev/null
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
want = sys.argv[2].rstrip("/")
for entry in (doc.get("credentials") or {}).values():
    if isinstance(entry, dict) and str(entry.get("capabilityUrl", "")).rstrip("/") == want:
        ep = entry.get("endpoint")
        if isinstance(ep, str) and ep.startswith(("https://", "http://")):
            print(ep.rstrip("/"))
        break
PY
)"
  fi
  if [ -n "$found" ]; then printf '%s\n' "$(_remote_endpoint_origin "$found")"; return 0; fi
  origin="$(_remote_endpoint_origin "$endpoint")"
  host="${origin#*://}"
  # Only agmsg cloud's own names: a self-hosted server that happens to be called sync.<anything>
  # keeps its single origin (the caller falls back to the team's own server).
  case "$host" in
    sync.agmsg.cloud|sync.*.agmsg.cloud) printf '%s://api.%s\n' "${origin%%://*}" "${host#sync.}" ;;
  esac
}

# _remote_reapprove_all [options] -> reapprove every live binding of this install that needs it: a
# team still bound by an agmsg 1.9 cloud address (`https://sync.<domain>/t/<secret>`), or one whose
# approval at its server was refused (revoked, expired, replaced). Teams run one after another, so
# the first one of a server opens the approval and every later one of that server reuses it.
_remote_reapprove_all() {
  local cfgf team endpoint connected disconnected need n=0 failed=0
  local -a failed_teams=()
  for cfgf in "$TEAMS_DIR"/*/config.json; do
    [ -f "$cfgf" ] || continue
    team="${cfgf%/config.json}"; team="${team##*/}"
    agmsg_validate_team_name "$team" 2>/dev/null || continue
    endpoint="$(_remote_read_config_field "$cfgf" '$.remote_binding.endpoint')"
    connected="$(_remote_read_config_field "$cfgf" '$.remote_binding.connected_at')"
    disconnected="$(_remote_read_config_field "$cfgf" '$.remote_binding.disconnected_at')"
    case "$endpoint" in ''|null) continue ;; esac
    case "$connected" in ''|null) continue ;; esac
    case "$disconnected" in ''|null) : ;; *) continue ;; esac
    need=0
    case "$endpoint" in */t/*) need=1 ;; esac
    if [ "$need" -eq 0 ] && _remote_device_meta_present; then
      _remote_reapprove_all_check "$cfgf" "$endpoint"
      case "$_REMOTE_ALL_CHECK" in
        ok) continue ;;
        need) need=1 ;;
        *)
          echo "== team '$team'"
          echo "agmsg: could not check whether team '$team' needs approving again (${_REMOTE_ALL_CHECK#unknown:}); nothing was changed for it." >&2
          failed=$((failed + 1)); failed_teams+=("$team"); n=$((n + 1))
          continue ;;
      esac
    fi
    [ "$need" -eq 1 ] || continue
    n=$((n + 1))
    echo "== team '$team'"
    if ! bash "$SCRIPT_DIR/remote.sh" reapprove "$@" "$team"; then
      failed=$((failed + 1)); failed_teams+=("$team")
    fi
  done
  if [ "$n" -eq 0 ]; then
    echo "No team of this install needs approving again."
    return 0
  fi
  if [ "$failed" -gt 0 ]; then
    echo "agmsg: not approved again: ${failed_teams[*]}. Run remote.sh reapprove <team> for each to see why." >&2
    return 1
  fi
  echo "Every team that needed it is approved again ($n)."
}

# _remote_reapprove_team_present <data-origin> <team-id> [<team-mode>] -> 1 only when the server says the team is
# not there for this machine (404 not_found or 403 other_tenant on its member list); any other
# answer, a failure to ask included, is 0, so a passing outage never reads as a deleted team.
_remote_reapprove_team_present() {
  local resp code rc=0 team_mode="${3:-}"
  resp="$(mktemp "${TMPDIR:-/tmp}/agmsg-reapprove-team.XXXXXX")"
  code="$(_remote_http_get_json_retrying "${1%/}/v1/members" "$2" "$resp" "$team_mode" 2>/dev/null)" || code="000"
  if { [ "$code" = 404 ] && grep -q 'not_found' "$resp" 2>/dev/null; } ||
     { [ "$code" = 403 ] && grep -q 'other_tenant' "$resp" 2>/dev/null; }; then
    rc=1
  fi
  rm -f "$resp"
  return "$rc"
}

# _remote_reapprove_all_check <config-file> <endpoint> -> sets _REMOTE_ALL_CHECK to ok, need, or
# unknown:<why>. One authenticated read of the team's member list at its data origin asks the
# server, not this machine's records: a cached token that is still valid says nothing about a
# machine removed since (an organization reset leaves exactly that). A 401 there exchanges the
# token once (_remote_http_get_json_retrying), and the exchange records the refusal, which the
# info read then reports, at the data origin where it was recorded. A team this device cannot
# reach (404 not_found, 403 other_tenant) needs an approval too; reapprove says why first.
_REMOTE_ALL_CHECK=""
_remote_reapprove_all_check() {
  local cfgf="$1" endpoint="$2" team_id data resp code err refusal state team_mode
  _REMOTE_ALL_CHECK="unknown:no team id on record"
  team_id="$(_remote_read_config_field "$cfgf" '$.remote_binding.remote_team_id')"
  case "$team_id" in ''|null) return 0 ;; esac
  team_mode="$(_remote_team_mode_of "$cfgf")"
  data="$(_remote_endpoint_origin "$endpoint")"
  resp="$(mktemp "${TMPDIR:-/tmp}/agmsg-reapprove-all.XXXXXX")"
  err="$(mktemp "${TMPDIR:-/tmp}/agmsg-reapprove-all-err.XXXXXX")"
  refusal="$(mktemp "${TMPDIR:-/tmp}/agmsg-reapprove-all-refusal.XXXXXX")"
  code="$(_REMOTE_AUTH_REFUSAL_FILE="$refusal" _remote_http_get_json_retrying "$data/v1/members" "$team_id" "$resp" "$team_mode" 2>"$err")" || code="000"
  if [ "$code" = 200 ]; then rm -f "$resp" "$err" "$refusal"; _REMOTE_ALL_CHECK=ok; return 0; fi
  # Only a refusal of this read's credential, returned by the token module just now, marks the team:
  # a refusal recorded earlier, an unreachable or failing token exchange, an outage, a 5xx or a 429
  # never starts an approval.
  state="$(head -n 1 "$refusal" 2>/dev/null || true)"
  case "$state" in
    device_revoked|device_expired|device_replaced|grant_missing|unauthenticated|audience_mismatch) _REMOTE_ALL_CHECK=need ;;
    *)
      if { [ "$code" = 404 ] && grep -q 'not_found' "$resp" 2>/dev/null; } ||
         { [ "$code" = 403 ] && grep -q 'other_tenant' "$resp" 2>/dev/null; }; then
        _REMOTE_ALL_CHECK=need
      elif [ "$code" = 000 ] && [ -s "$err" ]; then
        _REMOTE_ALL_CHECK="unknown:$(head -n 1 "$err" | sed 's/^agmsg: //')"
      else
        _REMOTE_ALL_CHECK="unknown:the server answered HTTP $code"
      fi ;;
  esac
  rm -f "$resp" "$err" "$refusal"
  return 0
}

cmd_reapprove() {
  local team="" machine team_id endpoint device_endpoint origin cfg body device_endpoint_arg="" legacy_origin="" all=0 reuse_rc link_only=0 flow_rc=0
  local -a pass=()
  REMOTE_DEVICE_RESUME_ORG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --all) all=1; shift ;;
      --machine-name) REMOTE_DEVICE_MACHINE_NAME="${2:?--machine-name requires a value}"; pass+=(--machine-name "$2"); shift 2 ;;
      --machine-name=*) REMOTE_DEVICE_MACHINE_NAME="${1#--machine-name=}"; pass+=("$1"); shift ;;
      --agent-name) REMOTE_DEVICE_AGENT_NAME="${2-}"; REMOTE_DEVICE_AGENT_NAME_SET=1; pass+=("--agent-name=${2-}"); shift $(( $# > 1 ? 2 : 1 )) ;;
      --agent-name=*) REMOTE_DEVICE_AGENT_NAME="${1#--agent-name=}"; REMOTE_DEVICE_AGENT_NAME_SET=1; pass+=("$1"); shift ;;
      --link-only) link_only=1; shift ;;
      --org) REMOTE_DEVICE_RESUME_ORG="${2:?--org requires a value}"; pass+=(--org "$2"); shift 2 ;;
      --org=*) REMOTE_DEVICE_RESUME_ORG="${1#--org=}"; pass+=("$1"); shift ;;
      --device-endpoint) device_endpoint_arg="${2:?--device-endpoint requires a value}"; shift 2 ;;
      --device-endpoint=*) device_endpoint_arg="${1#--device-endpoint=}"; shift ;;
      -*) echo "agmsg: unknown option $1; usage: remote.sh reapprove <team>|--all [--link-only] [--machine-name <name>] [--agent-name <name>] [--org <org_id>] [--device-endpoint <url>]" >&2; exit 1 ;;
      *) [ -z "$team" ] || { echo "agmsg: usage: remote.sh reapprove <team>|--all [--link-only] [--machine-name <name>] [--agent-name <name>] [--org <org_id>] [--device-endpoint <url>]" >&2; exit 1; }; team="$1"; shift ;;
    esac
  done
  if [ "$all" -eq 1 ]; then
    [ "$link_only" -eq 0 ] || { echo "agmsg: --link-only works on one team; use it with a team name" >&2; exit 1; }
    [ -z "$team" ] || { echo "agmsg: --all takes no team name" >&2; exit 1; }
    [ -z "$device_endpoint_arg" ] || { echo "agmsg: --device-endpoint names one team's server; use it with a team name" >&2; exit 1; }
    _remote_reapprove_all ${pass[@]+"${pass[@]}"}
    exit $?
  fi
  [ -n "$team" ] || { echo "agmsg: usage: remote.sh reapprove <team>|--all [--link-only] [--machine-name <name>] [--agent-name <name>] [--org <org_id>] [--device-endpoint <url>]" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
  if [ -z "$endpoint" ] || [ "$endpoint" = "null" ] \
     || [ -z "$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')" ] \
     || [ "$(_remote_read_config_field "$cfg" '$.remote_binding.connected_at')" = "null" ]; then
    echo "agmsg: team '$team' has no remote binding; there is nothing to approve again. Connect or pull it first." >&2
    exit 1
  fi
  case "$(_remote_read_config_field "$cfg" '$.remote_binding.disconnected_at')" in ''|null) : ;;
    *) echo "agmsg: team '$team' is disconnected; reapprove replaces the credential of a live binding. Connect it again instead." >&2; exit 1 ;;
  esac
  # Agmsg cloud's api/sync host split: device code/token/approval repeat against
  # the device origin recorded at the last approval, not the data origin that
  # $endpoint names (they are the same address, unrecorded, on OSS).
  device_endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.device_endpoint')"
  [ "$device_endpoint" != "null" ] || device_endpoint=""
  # Where to approve: the address given, then the recorded device origin, then (a team bound by an
  # agmsg 1.9 cloud address, which names only the sync host) the API origin found for it, then the
  # team's own server (OSS: one origin for both).
  if [ -n "$device_endpoint_arg" ]; then
    _remote_validate_endpoint "$device_endpoint_arg" || exit 1
    origin="$(_remote_endpoint_display "$device_endpoint_arg")"
  elif [ -n "$device_endpoint" ]; then
    origin="$(_remote_endpoint_display "$device_endpoint")"
  else
    legacy_origin="$(_remote_legacy_cloud_device_origin "$endpoint")"
    origin="$(_remote_endpoint_display "${legacy_origin:-$endpoint}")"
  fi
  team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
  [ "$team_id" != "null" ] || team_id=""
  # One machine, one approval: a live device at that origin that the team already answers to is
  # used as it is, with no page (another team of the same install was approved a moment ago, say).
  # A name given with --machine-name is a rename, which only an approval records: that runs the
  # approval as before instead of dropping the name. --agent-name is the same: the approval
  # screen is the only place it is shown, so it runs the approval too.
  reuse_rc=1
  if [ -z "${REMOTE_DEVICE_MACHINE_NAME:-}" ] && [ "$REMOTE_DEVICE_AGENT_NAME_SET" -eq 0 ]; then
    reuse_rc=0
    _remote_device_reuse_probe "$origin" "$team_id" "$endpoint" "$(_remote_team_mode_of "$cfg")" || reuse_rc=$?
  fi
  if [ "$reuse_rc" -eq 0 ]; then
    local reuse_device_endpoint=""
    [ "$_REMOTE_REUSE_DATA_ORIGIN" = "$(_remote_endpoint_origin "$origin")" ] || reuse_device_endpoint="$origin"
    if [ "$endpoint" != "$_REMOTE_REUSE_DATA_ORIGIN" ] || [ "$device_endpoint" != "$reuse_device_endpoint" ]; then
      bash "$SCRIPT_DIR/remote.sh" set-endpoint --endpoint "$_REMOTE_REUSE_DATA_ORIGIN" \
        ${reuse_device_endpoint:+--device-endpoint "$reuse_device_endpoint"} "$team" >/dev/null || {
        echo "agmsg: this machine is already approved on $origin, but the address of team '$team' could not be updated; run: remote.sh set-endpoint --endpoint $_REMOTE_REUSE_DATA_ORIGIN $team" >&2
        exit 1
      }
    fi
    # Found through the team's own address: write it down for the approval, so the next command
    # (another team, a pull) asks the data server first too.
    if [ -z "$REMOTE_DEVICE_DATA_PLANE_NOW" ] && [ -n "$reuse_device_endpoint" ]; then
      _remote_device_module record-data-plane "$origin" "$_REMOTE_REUSE_DATA_ORIGIN" >/dev/null 2>&1 || true
    fi
    _remote_reapprove_clear_refusal "$team"
    echo "Team '$team' uses this machine's existing approval on $origin; no new approval was needed. Its messages, read state and keys are unchanged."
    _remote_reapprove_resume_sync "$team"
    exit 0
  fi
  if [ "$reuse_rc" -eq 2 ]; then
    echo "agmsg: the server does not know team '$team' for the organization this machine is approved in; if the team belongs to another organization, approve this machine there. Asking for an approval now." >&2
  fi
  machine="$(_remote_device_machine_label)" || exit 1
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-body.XXXXXX")"
  _remote_host_line
  # The request names what this team's binding says it is, so the approval does not turn a team that keeps
  # its own key into an ordinary one.
  REMOTE_DEVICE_TEAM_KIND="$(_remote_team_mode_of "$cfg")"
  [ -n "$REMOTE_DEVICE_TEAM_KIND" ] || REMOTE_DEVICE_TEAM_KIND=unrecorded
  _remote_device_new_body "$origin" "$team_id" "$machine" "$body" || {
    [ "$?" -eq 3 ] || echo "agmsg: could not prepare the device keys; nothing was changed" >&2
    rm -f "$body"; exit 1; }
  [ "$link_only" -eq 0 ] || REMOTE_DEVICE_LINK_ONLY=1
  _remote_device_flow "$origin" "approve this machine again for team '$team'" "$body" "$team_id" "$machine" || flow_rc=$?
  REMOTE_DEVICE_LINK_ONLY=0
  if [ "$flow_rc" -eq 4 ]; then
    # Link only: the request is open and kept. Not a stop and not a failure; the same command
    # without the option finishes this grant once the owner has approved.
    rm -f "$body"
    echo "The approval link is above. When it is approved, run: remote.sh reapprove $(agmsg_shq "$team") (it finishes this same request)."
    exit 0
  fi
  if [ "$flow_rc" -ne 0 ]; then
    rm -f "$body"
    # No recorded device_endpoint (a binding made by something that adopted the
    # device itself, such as agmsg cloud's own CLI, without ever telling this
    # client the control origin) and a 404 on the device route itself: this is
    # the wrong address to approve at, whatever its health answers. Say plainly
    # where to approve instead, never mind what health lies about.
    if [ -z "$device_endpoint" ] && [ -z "$device_endpoint_arg" ] && [ "$REMOTE_DEVICE_FLOW_CODE_HTTP_STATUS" = "404" ]; then
      echo "agmsg: team '$team' has no recorded device approval origin, and $origin answered 404 to it; reapprove cannot find where to approve. Name the server's approval address: remote.sh reapprove $(agmsg_shq "$team") --device-endpoint <the server's approval address>" >&2
    fi
    exit 1
  fi
  rm -f "$body"
  _remote_device_adopt "$origin" "$team" || exit 1
  _remote_device_machine_remember "$machine"
  local new_endpoint="$origin" new_device_endpoint=""
  if [ -n "$REMOTE_DEVICE_DATA_PLANE_URL" ]; then
    new_endpoint="$(_remote_endpoint_origin "$REMOTE_DEVICE_DATA_PLANE_URL")"
    if [ "$new_endpoint" != "$origin" ]; then
      _remote_device_data_plane_adopt "$origin" "$new_endpoint" "$team" "approved again" || exit 1
      new_device_endpoint="$origin"
    fi
  fi
  # The approval stands for the machine; whether the team is still there is asked now, with the new
  # credential, so a team the server no longer has is said plainly instead of "approved again".
  if [ -n "$team_id" ] && ! _remote_reapprove_team_present "$new_endpoint" "$team_id" "$(_remote_team_mode_of "$cfg")"; then
    echo "agmsg: this machine is approved again on $origin, but team '$team' no longer exists on the server (it may have been removed by an organization reset), so it cannot sync. Its messages stay on this machine, and its binding was left as it was. Connect a new team (remote.sh connect --endpoint $(_remote_endpoint_display "$origin") <new-team>) or pull another (remote.sh pull --endpoint $(_remote_endpoint_display "$origin") <team>)." >&2
    exit 1
  fi
  if [ "$endpoint" != "$new_endpoint" ] || [ "$device_endpoint" != "$new_device_endpoint" ]; then
    # An address stored with a path is the old form; the server's own address (and,
    # on a split server, the device origin found above) replaces it.
    bash "$SCRIPT_DIR/remote.sh" set-endpoint --endpoint "$new_endpoint" \
      ${new_device_endpoint:+--device-endpoint "$new_device_endpoint"} "$team" >/dev/null || {
      echo "agmsg: the new credential is stored, but the address of team '$team' could not be updated; run: remote.sh set-endpoint --endpoint $new_endpoint $team" >&2
      exit 1
    }
  fi
  echo "Team '$team' is approved again on $origin. Its messages, read state and keys are unchanged."
  _remote_reapprove_resume_sync "$team"
}

# account new-lock <team> [--print-link]: renew the account's lock from this connected computer
# when every other way in (passkey, digits, the recovery key) is lost. <team> only picks which of
# this org's cloud bindings on this machine supplies the account -- any team of that org gives
# the same one. The actual request/poll/confirm/commit sequence, and every check the server's
# answers go through before anything is signed, live in account-key-new-lock.mjs; this command
# resolves the local paths and hands them to it.
cmd_account_new_lock() {
  local team="" cfg
  local -a node_args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --print-link) node_args+=(--print-link); shift ;;
      -*) echo "agmsg: unknown option $1; usage: remote.sh account new-lock <team> [--print-link]" >&2; exit 1 ;;
      *) [ -z "$team" ] || { echo "agmsg: usage: remote.sh account new-lock <team> [--print-link]" >&2; exit 1; }; team="$1"; shift ;;
    esac
  done
  [ -n "$team" ] || { echo "agmsg: usage: remote.sh account new-lock <team> [--print-link]" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  cfg="$(_remote_team_config "$team")"
  [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team" >&2; exit 1; }
  [ -n "${AGMSG_KEY_FILE:-}" ] || { echo "agmsg: this install has no device key file; there is no identity to renew the account's lock with" >&2; exit 1; }

  # The y/N confirmation happens here, in bash, before node is ever started: a node command
  # asking it against an opened console device cannot be made to end reliably when nobody
  # answers -- measured directly on both macOS and Windows, destroying the stream and even a
  # self-inflicted SIGKILL left it sitting in the kernel's own exit teardown. bash's own `read
  # -t` instead waits on a timer and a poll/select, never a blocking read(), so a timeout
  # returns control to this script and nothing is left pending. Only after a y does node start
  # at all, and the node entry (account-key-new-lock-cli.mjs's main()) no longer asks anything.
  # AGMSG_ACCOUNT_NEW_LOCK_CONFIRM_TIMEOUT_S is internal and undocumented, read only so tests
  # never wait out the real two minutes.
  local confirm_timeout_s="${AGMSG_ACCOUNT_NEW_LOCK_CONFIRM_TIMEOUT_S:-120}"
  local confirm_prompt="This makes a new passkey the lock of your agmsg account. The old passkey and 6 digits stop working. Continue? (y/N) "
  if ! printf '%s' "$confirm_prompt" 2>/dev/null > /dev/tty; then
    echo "agmsg: this needs a terminal to confirm; refusing to read from a pipe, a file, or an argument" >&2
    exit 1
  fi
  # $? right after `if ! read ...; then` is the status of the negated CONDITION (0, since the
  # condition was true), not read's own exit code -- a real-machine run on Windows measured this
  # exactly: typing "y" with no Enter, then closing input (Ctrl-D), left confirm_rc at 0 and a
  # partial "y" in confirm_answer, which then matched the yes pattern below and went on. `read`'s
  # own status has to be captured with ||, in the same statement, before anything else runs.
  local confirm_answer="" confirm_rc=0
  read -r -t "$confirm_timeout_s" confirm_answer < /dev/tty || confirm_rc=$?
  if [ "$confirm_rc" -ne 0 ]; then
    # A timeout or a closed input leaves the cursor on the prompt's own line (it has no
    # trailing newline, and nobody typed one) -- print one before the refusal below so it does
    # not run on.
    printf '\n' > /dev/tty 2>/dev/null
  fi
  if [ "$confirm_rc" -ne 0 ] || ! [[ "$confirm_answer" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    echo "Nothing changed on your account."
    exit 1
  fi

  AGMSG_SYNC_CONNECTION_DIR="$CONNECTION_ROOT" \
    "$(agmsg_resolve_node)" "$SCRIPT_DIR/internal/account-key-new-lock-cli-entry.mjs" "$cfg" "$AGMSG_KEY_FILE" \
    ${node_args[@]+"${node_args[@]}"}
}

cmd_account() {
  case "${1:-}" in
    new-lock) shift; cmd_account_new_lock "$@" ;;
    *) echo "Usage: remote.sh account <new-lock> ..." >&2; exit 1 ;;
  esac
}

# _remote_reapprove_resume_sync <team> -> after an approval, the team syncs again without one more
# command: under agmsgd mode agmsgd is started when it is not running; in standalone mode the
# team's engine is started (an engine already running is left as it is and buys a token with the
# new credential on its next call). A new engine start also ends the old run's "last fatal" line in
# status, which described the credential that was just replaced. A fetch team has no engine.
_remote_reapprove_resume_sync() {
  local team="$1"
  [ "$(_remote_team_sync_mode "$team")" = fetch ] && return 0
  if _remote_mode_is_agmsgd && [ -z "${_REMOTE_START_HERE:-}" ]; then
    _remote_agmsgd_ensure_running "$team" quiet
    return 0
  fi
  [ "${AGMSG_TEST_REAPPROVE_NO_ENGINE:-}" = 1 ] && return 0
  if ! bash "$SCRIPT_DIR/remote.sh" sync start "$team" >/dev/null 2>&1; then
    echo "agmsg: team '$team' is approved, but its sync engine could not be started, so it is not syncing yet; run: remote.sh sync start $(agmsg_shq "$team")" >&2
  fi
}

# _remote_reapprove_clear_refusal <team> -> the refusal the engine recorded under the old credential
# is removed, as _remote_device_adopt does after a new approval; one that cannot be removed is said.
_remote_reapprove_clear_refusal() {
  local team="$1" refusal_file refusal_code
  refusal_file="$(_remote_sync_engine_refusal "$team")"
  refusal_code="$(_remote_read_config_field "$refusal_file" '$.code' 2>/dev/null)" || refusal_code=""
  case "$refusal_code" in
      key-import-required|key-approval-required)
        case "$(_remote_read_config_field "$refusal_file" '$.status' 2>/dev/null)" in ''|null) return 0 ;; esac ;;
    esac
  if ! rm -f "$refusal_file" 2>/dev/null; then
    echo "agmsg: the old refusal record for team '$team' could not be removed, so status may still show it until a sync cycle succeeds. Look at $(agmsg_shq "$refusal_file"): if it is the refusal file, fix its permissions and remove it; if it is something else, move it aside and run this command again" >&2
  fi
}

# remote.sh grant-add <team>
#
# Asks the server to let this machine's existing device use one more team, with the same
# approval page and no new keys: the request is signed with the device key.
cmd_grant_add() {
  local team="" cfg endpoint="" origin team_id="" body bound=1 device_endpoint=""
  REMOTE_DEVICE_RESUME_ORG=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --endpoint) endpoint="${2:?--endpoint requires a value}"; shift 2 ;;
      --endpoint=*) endpoint="${1#--endpoint=}"; shift ;;
      --team-id) team_id="${2:?--team-id requires a value}"; shift 2 ;;
      --team-id=*) team_id="${1#--team-id=}"; shift ;;
      --org) REMOTE_DEVICE_RESUME_ORG="${2:?--org requires a value}"; shift 2 ;;
      --org=*) REMOTE_DEVICE_RESUME_ORG="${1#--org=}"; shift ;;
      -*) echo "agmsg: unknown option $1; usage: remote.sh grant-add [--endpoint <url> --team-id <id>] [--org <org_id>] <team>" >&2; exit 1 ;;
      *) [ -z "$team" ] || { echo "agmsg: usage: remote.sh grant-add [--endpoint <url> --team-id <id>] [--org <org_id>] <team>" >&2; exit 1; }; team="$1"; shift ;;
    esac
  done
  [ -n "$team" ] || { echo "agmsg: usage: remote.sh grant-add [--endpoint <url> --team-id <id>] [--org <org_id>] <team>" >&2; exit 1; }
  agmsg_validate_team_name "$team" || exit 1
  if [ -n "$endpoint" ] || [ -n "$team_id" ]; then
    # A team this machine does not hold yet: the server address and the team id come from the caller.
    { [ -n "$endpoint" ] && [ -n "$team_id" ]; } || { echo "agmsg: --endpoint and --team-id go together" >&2; exit 1; }
    case "$team_id" in *[!0-9A-Fa-f-]*) echo "agmsg: --team-id is not a team id" >&2; exit 1 ;; esac
    _remote_validate_endpoint "$endpoint" || exit 1
    bound=0
  else
    cfg="$(_remote_team_config "$team")"
    [ -f "$cfg" ] || { echo "agmsg: team '$team' is not a local team; to allow a team this machine does not hold yet: remote.sh grant-add --endpoint <url> --team-id <id> $team" >&2; exit 1; }
    endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.endpoint')"
    team_id="$(_remote_read_config_field "$cfg" '$.remote_binding.remote_team_id')"
    if [ -z "$endpoint" ] || [ "$endpoint" = "null" ] || [ -z "$team_id" ] || [ "$team_id" = "null" ]; then
      echo "agmsg: team '$team' has no remote binding; connect or pull it first." >&2
      exit 1
    fi
    # Agmsg cloud's api/sync host split: grant-add is a device-flow route, so it
    # goes to the control origin device/code approval ran against, never to the
    # data origin -- the sync host does not serve it, however the feature check
    # on it reads.
    device_endpoint="$(_remote_read_config_field "$cfg" '$.remote_binding.device_endpoint')"
    [ "$device_endpoint" != "null" ] || device_endpoint=""
    [ -z "$device_endpoint" ] || endpoint="$device_endpoint"
  fi
  origin="$(_remote_endpoint_display "$endpoint")"
  body="$(mktemp "${TMPDIR:-/tmp}/agmsg-device-body.XXXXXX")"
  # The module fetches a nonce, signs the request and prints the whole body (client id, device id,
  # nonce, audience, team ids, signature). Only a signature is in it.
  if ! _remote_device_module sign-grant "$origin" "$team_id" > "$body.answer"; then
    rm -f "$body" "$body.answer"
    if [ "$bound" -eq 1 ]; then
      echo "agmsg: this machine has no approved device at that server yet; run: remote.sh reapprove $team" >&2
    else
      # The fact first. The next step is a pull of the team on this computer, which asks for the approval,
      # and the line for it is printed only where it is right as printed: when the server at this address
      # itself says it takes approvals. Otherwise (agmsg cloud's sync address, say) no command is printed
      # and no address is named.
      echo "agmsg: this computer is not approved at that server yet, so nothing was changed." >&2
      if _remote_server_lists_feature "$origin" device-approval; then
        echo "Pull the team on this computer first; the pull asks for the approval:" >&2
        echo "  bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") pull --endpoint $(agmsg_shq "$origin") --team-id $(agmsg_shq "$team_id") $(agmsg_shq "$team")" >&2
      else
        echo "Pull the team on this computer first; the pull asks for the approval." >&2
      fi
    fi
    exit 1
  fi
  # The module answers {"status":"ok","body":{...}}; the server is sent the body alone.
  python3 -c '
import json, sys
answer = json.load(open(sys.argv[1]))
open(sys.argv[2], "w").write(json.dumps(answer["body"]))
' "$body.answer" "$body" || { rm -f "$body" "$body.answer"; echo "agmsg: the device module answered something unreadable; nothing was changed" >&2; exit 1; }
  rm -f "$body.answer"
  if ! _remote_device_flow "$origin" "allow this machine to use team '$team'" "$body"; then
    rm -f "$body"
    # Bound to a local team, no recorded device_endpoint, and a 404 on the
    # device route itself: this is the wrong address to ask at, whatever its
    # health answers. Say plainly where to ask instead.
    if [ "$bound" -eq 1 ] && [ -z "$device_endpoint" ] && [ "$REMOTE_DEVICE_FLOW_CODE_HTTP_STATUS" = "404" ]; then
      echo "agmsg: team '$team' has no recorded device approval origin, and $origin answered 404 to it; grant-add cannot find where to ask. If this team was connected by agmsg cloud's own CLI, approve it there (sign in again); otherwise run: remote.sh grant-add --endpoint <the server's approval address> --team-id $(agmsg_shq "$team_id") $(agmsg_shq "$team")." >&2
    fi
    exit 1
  fi
  rm -f "$body"
  echo "Team '$team' is allowed for this machine on $origin."
  if [ "$bound" -eq 0 ]; then
    echo "Now pull it: bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh") pull --endpoint $(agmsg_shq "$origin") --team-id $(agmsg_shq "$team_id") $(agmsg_shq "$team")"
  fi
}

# The dispatcher runs only when this file is EXECUTED. Sourcing it defines the
# functions and stops there, which is what makes the internal lock/trap wiring
# testable at all: driven through the CLI, a wrapper's trap bookkeeping leaves
# no trace an outside process can read, and a test that re-implements it is
# testing its own copy (#762).
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
_remote_prime_sync_mode
# On a Claude Duet container a command that changed what identifies this machine
# or its teams is followed by one backup (scripts/lib/duet-backup.sh); on any
# other terminal this runs the command as it is.
# shellcheck source=lib/duet-backup.sh
source "$SCRIPT_DIR/lib/duet-backup.sh" 2>/dev/null || { agmsg_duet_run_then_backup() { shift; "$@"; }; agmsg_dots_gate() { return 0; }; }
# The line that finishes a device approval another run left waiting; recorded with the request so
# the next check of a turn-based host can name it.
REMOTE_RERUN_LINE=""
case "${1:-}" in
  connect|pull|reapprove|grant-add)
    REMOTE_RERUN_LINE="bash $(agmsg_shq "$SKILL_DIR/scripts/remote.sh")"
    for _a in "$@"; do REMOTE_RERUN_LINE="$REMOTE_RERUN_LINE $(agmsg_shq "$_a")"; done
    unset _a ;;
esac
case "${1:-}" in
  # connect --help (first argument only): the usage line on stdout, exit 0, ahead of python3, the gates and
  # the backup wrapper, so a probe touches nothing and never counts as a connect.
  connect) shift; case " $* " in *" --into "*|*" --into="*|*" --into-status "*) agmsg_require_python3 "remote connect" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_connect_into "$@"; exit $? ;; esac; if [ "${1:-}" = "--help" ]; then printf 'Usage: %s\n' "$_REMOTE_CONNECT_USAGE"; printf 'Usage: %s\n' "$_CI_USAGE"; exit 0; fi; agmsg_require_python3 "remote connect" || exit 1; agmsg_dots_gate "$SKILL_DIR" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_connect "$@" ;;
  pull) shift; agmsg_require_python3 "remote pull" || exit 1; agmsg_require_jq "remote pull" || exit 1; agmsg_dots_gate "$SKILL_DIR" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_pull "$@" ;;
  unlock) shift; agmsg_require_python3 "remote unlock" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_unlock "$@" ;;
  escrow-publish) shift; cmd_escrow_publish "$@" ;;
  escrow-sync) shift; cmd_escrow_sync "$@" ;;
  escrow-install) shift; agmsg_require_python3 "remote escrow-install" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_escrow_install "$@" ;;
  status) shift; agmsg_require_python3 "remote status" || exit 1; cmd_status "$@" ;;
  sync) shift; cmd_sync "$@" ;;
  sync-mode) shift; cmd_team_sync_mode "$@" ;;
  fetch) shift; cmd_fetch "$@" ;;
  reprocess) shift; cmd_reprocess "$@" ;;
  disconnect) shift; agmsg_require_python3 "remote disconnect" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_disconnect "$@" ;;
  set-endpoint) shift; agmsg_require_python3 "remote set-endpoint" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_set_endpoint "$@" ;;
  reapprove) shift; agmsg_require_python3 "remote reapprove" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_reapprove "$@" ;;
  grant-add) shift; agmsg_require_python3 "remote grant-add" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_grant_add "$@" ;;
  forget) shift; agmsg_require_python3 "remote forget" || exit 1; agmsg_duet_run_then_backup "$SKILL_DIR" cmd_forget "$@" ;;
  doctor) shift; cmd_doctor "$@" ;;
  account) shift; cmd_account "$@" ;;
  *)
    echo "Usage: remote.sh <connect|pull|unlock|status|sync|sync-mode|fetch|reprocess|set-endpoint|reapprove|grant-add|disconnect|forget|doctor|account> ..." >&2
    echo "  connect: $_REMOTE_CONNECT_USAGE" >&2
    exit 1 ;;
esac
fi
