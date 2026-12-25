#!/usr/bin/env bash
set -u
# shellcheck disable=SC1091
source "$(cd "$(dirname "$0")" && pwd)/lib/compat.sh"

# Captured before anything below parses or resolves them, so a self-restart
# (see _install_changed's handling in the main loop) can exec the installed
# watch.sh with the exact argv this process was launched with, rather than
# replaying already-resolved values through resolution logic a second time.
ORIG_ARGS=("$@")

# Stream new agmsg messages for the current session as they arrive.
#
# Intended to be launched by Claude Code's Monitor tool from the SessionStart
# hook (`session-start.sh`), but also works standalone as `tail -f` for
# inbox: any agent runtime that can read stdout can consume it.
#
# Usage: watch.sh <session_id> <project_path> <agent_type> [active_name]
#
# Behavior:
#   - Resolves (team, agent) pairs for (project_path, agent_type) via
#     identities.sh. By default, subscribes to messages addressed to any
#     of those pairs.
#   - When [active_name] is given, narrows the subscription to only pairs
#     whose agent name matches — useful for `actas` exclusive role mode.
#   - Inbox and monitor share the driver's persistent per-(team,agent) read
#     cursor. A restart resumes from consumed state, and a fresh watcher delivers
#     existing unread messages instead of jumping over them. See the
#     read-state synchronization specification.
#   - Polls the SQLite DB at AGMSG_WATCH_INTERVAL seconds (default 5, also
#     overridable via the delivery.monitor.poll_interval config key).
#   - Emits one line per new message:
#         <ts> | <team> | <from> → <to> | <body>
#     Newlines in body are escaped to literal "\n" so each message stays a
#     single line — easier for Monitor to deliver as one event.
#   - Writes a pidfile at ~/.agents/agmsg/run/watch.<session_id>.pid and
#     removes it on EXIT / SIGTERM / SIGINT.

# session_id is normally baked into the launch command (CLAUDE_CODE_SESSION_ID /
# GROK_SESSION_ID). An empty first arg is tolerated and resolved below (after the
# libs are sourced) rather than failing hard, so a runtime that cannot bake one
# in — notably Grok Build's `monitor` tool, where "$GROK_SESSION_ID" expands to
# empty — still starts the watcher. project_path and agent_type are required.
# `--max-seconds=N` (a trailing option agmsg's own Claude Code launch commands
# add) turns on self-managed renewal; see _watch_renew_or_stop below. It is
# taken out of the positional list here so the rest of the script is unchanged,
# and it stays in ORIG_ARGS so a self-restart and the re-arm line replay it.
WATCH_MAX_SECONDS=""
_wargs=()
for _a in "$@"; do
  case "$_a" in
    --max-seconds=*) WATCH_MAX_SECONDS="${_a#--max-seconds=}" ;;
    *) _wargs+=("$_a") ;;
  esac
done
set -- ${_wargs[@]+"${_wargs[@]}"}
unset _wargs _a

SESSION_ID="${1:-}"
[ "$SESSION_ID" = "-" ] && SESSION_ID="" # #477: caller sentinel for empty session id
PROJECT_PATH="${2:?Missing project_path}"
AGENT_TYPE="${3:?Missing agent_type}"
ACTIVE_NAME="${4:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# Polling and its child operations must never run the user-operation notice.
export AGMSG_DAEMON_NOTICE_SKIP=1
source "$SCRIPT_DIR/lib/storage.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/down-notice.sh"
agmsg_storage_load
# Warm agmsg_storage_dir's own process-lifetime cache as a PLAIN STATEMENT,
# not via $(...): every real caller (agmsg_db_path -> ... -> _agmsg_db_file)
# reaches it through at least one command substitution of its own, and a
# subshell forked from a still-cold top level can never leave the cache warm
# for the NEXT such call -- each one forks fresh from this same cold state.
# Doing it once here, before any subshell exists, is what lets every later
# call (however many $(...) layers deep) inherit the already-resolved value
# instead of re-deriving it (a `dirname`/`cd`+`pwd` resolution) on every single
# poll cycle for a value that cannot change for the life of this process.
agmsg_storage_dir >/dev/null
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/actas-lock.sh"
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/resolve-project.sh"
# Terminal driver registry — the graceful-despawn teardown resolves this
# member's own pane through it. Guarded: an install predating the terminals
# axis simply has no registry, and close_own_placement says so rather than
# reaching for $TMUX_PANE behind its own back.
# shellcheck disable=SC1091
[ -r "$SCRIPT_DIR/lib/terminal-registry.sh" ] && . "$SCRIPT_DIR/lib/terminal-registry.sh"
# Same libs actas-claim.sh reads the native-delivery record through
# (role-session.sh's messaging_socket field here, daemon-state.sh's
# AGMSGD_HEALTH loaded lazily in _agmsg_watch_native_delivery_active below).
# Guarded the same way: an install predating native delivery simply lacks
# these files, and the re-arm loop falls back to its original
# always-renew-or-stop-on-silence behavior.
# shellcheck disable=SC1091
[ -r "$SCRIPT_DIR/lib/role-session.sh" ] && . "$SCRIPT_DIR/lib/role-session.sh"
# shellcheck disable=SC1091
[ -r "$SCRIPT_DIR/lib/seat-destination.sh" ] && . "$SCRIPT_DIR/lib/seat-destination.sh"

# Resolve a session id when the launcher could not bake one in (empty first arg).
# Grok Build's `monitor` tool runs the watcher with $GROK_SESSION_ID unset, so
# neither the env var nor the instance-id ppid walk (it keys on the claude/codex
# agent binaries) yields grok's session. Bind to a composite "<session_id>.<grok
# _pid>" instead — keyed this way the watermark/pidfile are stable across watcher
# relaunches (no replay gap) and liveness-gated on the grok pid, so the watcher
# self-exits once grok dies rather than lingering as a bare-id orphan (#245).
# agmsg_grok_instance_id handles both `grok --resume <id>` and a fresh `grok`
# (no --resume). Fall back to a throwaway id only if no live grok is found, so the
# watcher still starts (#238). Uses the raw project path the watcher was launched
# with, before agmsg_resolve_project rewrites it, to match grok's session dir.
if [ -z "$SESSION_ID" ]; then
  case "$AGENT_TYPE" in
    grok-build)
      SESSION_ID="$(agmsg_grok_instance_id "$PROJECT_PATH" 2>/dev/null || true)"
      # A fresh grok watcher reaps bare-id grok watchers left behind by older
      # (pre-composite) versions whose grok has since exited (#245). Specific-PID
      # kill only — never a pattern kill.
      agmsg_reap_orphan_grok_watchers "$PROJECT_PATH" "$$" 2>/dev/null || true
      ;;
  esac
  [ -z "$SESSION_ID" ] && SESSION_ID="agmsg-$(compat_uuidgen | tr 'A-Z' 'a-z')"
fi

# Resolve the session's real project root (see #92). The actas/drop/ensure-
# monitor flows relaunch this watcher with a raw "$(pwd)"; without resolution a
# watcher started from a subdir/worktree finds no registration and exits, so
# actas would switch the from-line yet silently kill the receive side. A
# detached watcher (no agent process to walk to) degrades to the ancestor /
# git-common-dir signals, which still recover the nested/worktree cases.
PROJECT_PATH="$(agmsg_resolve_project "$PROJECT_PATH" "$AGENT_TYPE")"

# Disambiguate parallel --continue/--resume sessions that share a session_id
# (#93). All per-process state below — pidfile, actas owner, ready
# sentinel — keys on this per-process instance id rather than the bare
# session_id, so two processes that share a session_id no longer collide on the
# same pidfile and kill each other (#66 was a within-session dedup; here it must
# not fire across sibling processes). Idempotent: the SessionStart directive
# already passes a composite id (no re-derive); the command template's manual
# monitor/actas/drop steps pass a bare session_id and we self-derive here.
SESSION_ID="$(agmsg_normalize_instance_id "$SESSION_ID" "$AGENT_TYPE")"

RUN_DIR="$SKILL_DIR/run"
PIDFILE="$RUN_DIR/watch.$SESSION_ID.pid"
LOGFILE="$RUN_DIR/watch.$SESSION_ID.log"

# Everything this process has to say, somewhere a person can read afterwards.
#
# stderr alone was not that place (#691). In the configuration this actually
# runs in, fd2 is /dev/null: the watcher's fd1 is the socket to its session and
# its fd2 goes nowhere. So every message explaining an otherwise invisible
# state -- roles skipped, a claim refused, the reason a watcher stopped -- was
# written to a file descriptor with no reader. A delivery investigation then
# has to reconstruct from process tables and database state what the one
# component that knew was unable to say.
#
# Beside the pidfile, because this process already owns that directory and the
# pair is what a reader wants: which pid, and what it thought it was doing.
#
# Bounded by rotation, one generation kept: an unbounded log in a directory
# nobody prunes is its own defect. The ceiling is stated exactly, because the
# first version claimed one it did not deliver -- it compared the size BEFORE
# the write, so a live log at cap-1 could take one more line and end over the
# cap, and a live log already past the cap was moved to `.1` still oversized.
#
# The decision includes the bytes about to be written, so:
#
#   live file    never exceeds cap, EXCEPT when one record is itself larger
#                than cap -- then the file is exactly that record, because
#                rotating first and writing it whole is better than dropping
#                the one line someone is looking for.
#   `.1`         a former live file, so bounded the same way.
#   on disk      at most 2 x max(cap, longest single record).
#
# A record here is one diagnostic line with a timestamp and a pid; the longest
# realistic one is a few hundred bytes against a 128 KiB default.
#
# Still echoed to stderr: when someone runs watch.sh by hand, stderr IS the
# place they are looking, and losing that to make the file work would trade one
# silence for another.
WATCH_LOG_MAX_BYTES="${AGMSG_WATCH_LOG_MAX_BYTES:-131072}"
# Normalized the way INTERVAL above is. What an un-normalized value costs was
# measured rather than assumed, because the first version of this comment named
# a failure that does not happen here: the value never enters `$(( ))`, so it
# cannot be read as a variable name, and this script sets `-u` but not `-e`, so
# nothing dies.
#
# It reaches the right-hand side of `[ ... -gt "$WATCH_LOG_MAX_BYTES" ]`. A
# word there makes the test error non-fatally and read as false, forever, so
# rotation simply never fires and the log grows unbounded -- the one property
# this design was chosen for. A cap of `0` is the opposite failure: every
# record is over it, so each one rotates and throws the previous generation
# away, which is the diagnostics this exists to keep.
#
# Anything that is not a positive integer -- empty, words, 0, negative --
# becomes the default, so a misconfigured cap degrades to the shipped bound
# rather than to no bound or to a one-line window.
case "$WATCH_LOG_MAX_BYTES" in
  ''|*[!0-9]*) WATCH_LOG_MAX_BYTES=131072 ;;
  *) [ "$WATCH_LOG_MAX_BYTES" -gt 0 ] || WATCH_LOG_MAX_BYTES=131072 ;;
esac

# Pairs already reported as storeless, so the notice is once per process.
NO_STORE_REPORTED=""

# Two front doors onto one log.
#
# `watch_log` announces on stderr, which is right for a diagnostic nobody has to
# act on. `watch_report` announces on STDOUT, for the ones an operator must see:
# the shipped launcher runs the watcher with fd2 on /dev/null (#691, measured
# while fixing #1045), so a teardown that failed and said so on stderr said so
# nowhere. Same log file either way — the difference is only which channel the
# person watching gets it on.
watch_report() {
  printf 'agmsg watch: %s\n' "$*"
  _watch_log_file "$*"
}

watch_log() {
  printf 'agmsg watch: %s\n' "$*" >&2
  _watch_log_file "$*"
}

_watch_log_file() {
  local msg="$*" record size=0 bytes
  mkdir -p "$RUN_DIR" 2>/dev/null || return 0
  # Built first, so the rotation decision can weigh what is actually going to
  # be appended rather than only what is already there.
  record="$(printf '%s [%s] %s' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$$" "$msg")"
  if [ -f "$LOGFILE" ]; then
    size="$(compat_file_size "$LOGFILE" 2>/dev/null || echo 0)"
    case "$size" in ''|*[!0-9]*) size=0 ;; esac
    # +1 for the newline. Rotate when this write WOULD cross the cap, not once
    # it already has.
    #
    # Counted in BYTES, with `wc -c`, because the cap is bytes and so is the
    # size `stat` returns. `${#record}` counts CHARACTERS in a UTF-8 locale, and
    # a team or agent name may legally be Unicode -- the storeless and actas
    # diagnostics put those names in the record. A multibyte line then passes a
    # character-count check and lands over the byte cap, which is the contract
    # this rotation exists to hold. One extra process per diagnostic is nothing:
    # these are emitted a handful of times per watcher, not per poll.
    bytes="$(printf '%s' "$record" | wc -c | tr -d '[:space:]' 2>/dev/null)"
    # If the byte count cannot be had, rotate rather than guess. Falling back
    # to `${#record}` would reinstate the character count this just replaced --
    # the exact wrong unit, and fail-OPEN: the bound would quietly stop holding
    # whenever `wc` is missing or answers oddly. Rotating costs one early
    # generation; the diagnostic itself is still written whole below.
    case "$bytes" in ''|*[!0-9]*) bytes="$WATCH_LOG_MAX_BYTES" ;; esac
    if [ "$(( size + bytes + 1 ))" -gt "$WATCH_LOG_MAX_BYTES" ]; then
      mv -f "$LOGFILE" "$LOGFILE.1" 2>/dev/null || true
    fi
  fi
  # Never fatal: a sandbox that cannot write here must not take delivery down.
  printf '%s\n' "$record" >> "$LOGFILE" 2>/dev/null || true
}

# Close THIS member's own pane at the end of a graceful despawn, through the
# terminal driver named by its placement record.
#
# It used to be `tmux kill-pane -t "$TMUX_PANE"`, which is the asymmetry the v1
# scope named: a tmux member could fold itself away and a herdr member could
# not, for no reason other than which multiplexer the teardown was written
# against. The record already says which terminal placed the pane, and
# despawn.sh already tears down through it; this is the same route for the
# member tearing down ITSELF.
#
# Two things this deliberately does NOT do:
#
# 1. It does not fall back to $TMUX_PANE when the record is unusable. Keeping
#    that fallback would leave tmux on a private path and reinstate the very
#    asymmetry being removed — and it would make the failure invisible, because
#    the one terminal that still worked is the one nobody would notice.
#
# 2. It does not fold a pane it cannot show is its own. `despawn.sh` tears down
#    SOMEBODY ELSE from a record; this path tears down ITSELF, and the two need
#    different proof. A record naming (team, name) says a pane was placed for
#    that seat — it does not say the pane this process is running in IS that
#    pane. Acting on the weaker fact is how a record gets used as authority it
#    was never given. So the record's terminal+id must match what this session
#    resolves to right now, and anything short of a match is reported, not
#    guessed at.
#
# Silence is never the answer here: a pane that should have closed and did not
# is exactly the state an operator cannot see. Every path that declines says
# why, on stderr and in the watcher log.
# Fold this session's own pane, and SAY WHICH of three things happened:
#
#   0  closed            the driver confirmed the pane is folded
#   1  could-not-close   a pane was placed for this seat and this call did not
#                        fold it — it may still be open
#   2  nothing-to-close  nothing of ours was ever placed here (no record, or the
#                        record names another session's pane)
#
# The channel follows the same split, and that is the rule rather than a habit:
# 1 goes to STDOUT (`watch_report`) because an operator has a window to deal
# with and the shipped launcher discards stderr (#691); 2 goes to stderr, because
# there is nothing for anyone to do.
#
# Every branch used to `return 0`, including the one where the driver refused —
# so the caller could not tell a folded pane from an open one, and reported
# success either way (#1051). The failures also announced themselves only on
# stderr, which the shipped launcher discards (#691), so they reached nobody.
# Re-verify, at the act, that this pair is still in the state the turn read it
# in. #983: the lock is read once per pair per turn (`pair_state=`), and the
# irreversible acts happen ~200 lines later; a claim landing in between made this
# watcher deliver, consume and even fold on behalf of a role it no longer held.
#
# The comparison is against the state we READ, not against "is it ours": the gate
# serves a pair that is `free` as well as one that is `mine` (a broad watcher
# holds no lock at all), so demanding `mine` here would stop the ordinary case.
# What must not happen is the state CHANGING under us — `free`/`mine` becoming
# `other:<sid>` — and equality catches that without needing to know which of the
# two we started from.
#
# LIMIT, stated rather than left to be discovered: this NARROWS the window to the
# distance between this re-read and the syscall after it. It does not make
# read-and-act atomic, and it cannot see an ABA (the same instance id releasing
# and reclaiming) — unreachable in practice because the id carries the pid, but
# not impossible. Closing it means holding the actas lock across the turn, which
# needs a critical-section protocol the lock does not have today; that is its own
# issue, deliberately not smuggled in here.
_pair_unchanged_since_read() {   # <team> <agent> <owner-as-read-this-turn>
  # 0 unchanged | 1 changed | 2 unknown (unknown is refused, same as changed).
  #
  # ONE read, and the comparison is on the RAW owner. Two earlier shapes were both
  # wrong, and the second is the subtler one:
  #
  #   `|| echo free`        turned an unreadable lock into "free", which COMPARED
  #                         EQUAL to a pair read as free (review, round 1).
  #   probe then re-derive  checked the status of one read and then used a second
  #                         one's answer: actas_lock_state does its own read and
  #                         collapses ITS failure to free/rc0, so for a broad
  #                         watcher (pair_state=free) the unknown was laundered
  #                         back into unchanged (review, round 2).
  #
  # Deriving `free`/`mine`/`other:` also drags in liveness, and
  # actas_lock_sid_alive -> agmsg_instance_alive is a boolean with no "cannot
  # tell": an unreadable run dir makes a live owner look dead, i.e. free again.
  # None of that is needed to answer THIS question. "Did the pair move?" is
  # answered by the owner string alone, so the guard reads it once, checks that
  # read's own status, and compares bytes.
  #
  # A stale owner that dies mid-turn keeps the same string and is correctly
  # `unchanged` — the role did not move to anyone. A lock removed mid-turn reads
  # empty against a non-empty capture and is `changed`, which refuses; that is the
  # conservative direction and costs one cycle.
  #
  # The reader is the three-valued one (#983): `absent` and `unreadable` are
  # NOT the same answer here. Absent means there is no owner, which compares
  # equal to an empty baseline and is correctly `unchanged` -- that is the
  # ordinary case for a broad watcher on a free pair. Unreadable means we cannot
  # say, and cannot say is refused. `actas_lock_owner` returned "" and rc 0 for
  # both, so a run directory that became unsearchable mid-turn matched the free
  # baseline exactly and the guard waved the act through (review).
  local _r _rd _now
  # Cached path resolution (actas_lock_read_cached): this guard runs several
  # times per cycle for the same pair, and the path it resolves cannot change
  # for the life of this process's PAIRS subscription -- see
  # actas_lock_path_cached's own comment for exactly what is and is not
  # memoized. The LOCK CONTENTS are still read fresh every call; only the
  # path computation is skipped on a repeat.
  _r="$(actas_lock_read_cached "$1" "$2")" || return 2
  _rd="${_r%%$'\t'*}"
  case "$_rd" in
    ok)     _now="${_r#*$'\t'}" ;;
    absent) _now="" ;;
    *)      return 2 ;;
  esac
  [ "$3" = "__unreadable__" ] && return 2
  [ "$_now" = "$3" ] && return 0
  return 1
}

# Say why an act was refused, on the channel a reason survives on. The three
# refusals below use watch_report (stdout), NOT watch_log: the shipped launcher
# runs the watcher with fd2 on /dev/null (#691), so a refusal on stderr is a
# refusal nobody can see -- and this is the moment an operator most needs to know
# why their message did not arrive. `unknown` is reported with different words
# from `changed`: one says the role moved, the other says we could not tell, and
# the operator's next step differs.
_report_pair_refusal() {   # <verdict-rc> <team> <agent> <what-was-skipped>
  case "$1" in
    2) watch_report "${2}/${3}: could not verify who holds this role (the actas lock could not be read), so ${4} was skipped this cycle; it will be retried." ;;
    *) watch_report "${2}/${3} changed hands while this turn was running; ${4} skipped, and its messages stay for the session that claimed it." ;;
  esac
}

close_own_placement() {
  local team="$1" name="$2"
  local rec ref rec_term rec_id mine my_term my_id

  rec="$(agmsg_spawn_path "$team" "$name")"
  if [ ! -f "$rec" ]; then
    # A record is written when a pane is PLACED. A seat that joined by hand and
    # never went through spawn has none — normal, not an error, and there is
    # nothing here to close. Say so rather than exiting quietly, because the
    # same silence would also cover "the record was lost".
    watch_log "despawned '$name' (role dropped); no placement record for '$team/$name', so there is no pane to close from here — if a window remains it was not placed by agmsg; close it directly"
    return 2
  fi
  IFS=$'\t' read -r ref _ _ _ < "$rec"
  if [ -z "$ref" ]; then
    watch_report "despawned '$name' (role dropped); the placement record at $rec is empty, so the pane cannot be identified — close this window manually"
    return 1
  fi

  if ! declare -F agmsg_terminal_ref_terminal >/dev/null 2>&1; then
    watch_report "despawned '$name' (role dropped); the terminal registry is not available in this install, so the recorded pane cannot be closed — close this window manually"
    return 1
  fi

  # The ref parser fails CLOSED (non-zero) on a corrupt/unknown-scheme ref. A bare
  # assignment would leave rec_term/rec_id empty and fall through to the "belongs to
  # someone else" branch with an empty recorded side — a misleading message, and
  # under a caller's `set -e` it would take the watcher down with no log at all.
  # Give the unresolvable ref its OWN contract, in the sibling guards' shape.
  rec_term=""; rec_id=""
  rec_term="$(agmsg_terminal_ref_terminal "$ref")" || rec_term=""
  rec_id="$(agmsg_terminal_ref_id "$ref")" || rec_id=""
  if [ -z "$rec_term" ] || [ -z "$rec_id" ]; then
    watch_report "despawned '$name' (role dropped); the placement record's pane ref ($ref) did not resolve to a terminal and pane id, so the pane cannot be identified — close this window manually"
    return 1
  fi

  # Which pane is THIS process in, right now. resolve-for-name is the strict
  # resolver: it answers only with a self-id it could actually establish, and
  # says why when it cannot. That is the property wanted here — an unidentified
  # pane must not be matched against a record by default.
  #
  # The BARE session id, not $SESSION_ID. watch.sh normalises its argument into
  # an instance id (watch.sh:99), which for claude-code is the composite
  # "<sid>.<pid>" — that composite exists only inside agmsg. What a terminal
  # knows is what the CLI told it at SessionStart, which is the bare sid; herdr
  # stores exactly that in agent_session.value. Handing it the composite asks a
  # question no terminal can answer, and the answer comes back as "this session
  # cannot identify its own pane" — a fail-closed that looks like a resolution
  # problem and is really an identifier mismatch. Caught by the herdr test,
  # which is the whole reason it stubs a session id rather than trusting one.
  mine=""
  if declare -F agmsg_terminal_resolve_name >/dev/null 2>&1; then
    local bare_sid="$SESSION_ID"
    if declare -F agmsg_instance_bare_sid >/dev/null 2>&1; then
      bare_sid="$(agmsg_instance_bare_sid "$SESSION_ID")"
    fi
    mine="$(agmsg_terminal_resolve_name "$bare_sid" 2>/dev/null || true)"
  fi
  if [ -z "$mine" ]; then
    watch_report "despawned '$name' (role dropped); this session cannot identify its own pane, so the recorded placement ($ref) is not provably ours and was left alone — close this window manually"
    return 1
  fi
  my_term="${mine%%	*}"
  my_id="${mine#*	}"

  # Compare at the precision BOTH sides have. A record written before refs
  # carried the tmux socket says `%9`; this session now resolves itself as
  # `<socket>:%9`, and a literal comparison calls its own pane someone else's —
  # measured: the member stopped being able to fold itself. So when either side
  # is missing the socket, compare the bare ids.
  #
  # That is the legacy ambiguity, not a new one: a bare `%9` cannot name a server
  # (two servers can both hold it), and this is the same assumption the record
  # has always carried. New records carry the socket and compare at full
  # precision.
  local _my_cmp="$my_id" _rec_cmp="$rec_id"
  case "$my_id:$rec_id" in
    *:*)
      if [ "${my_id#*:}" = "$my_id" ] || [ "${rec_id#*:}" = "$rec_id" ]; then
        _my_cmp="${my_id##*:}"; _rec_cmp="${rec_id##*:}"
      fi ;;
  esac
  if [ "$my_term" != "$rec_term" ] || [ "$_my_cmp" != "$_rec_cmp" ]; then
    watch_log "despawned '$name' (role dropped); the placement record names $rec_term:$rec_id but this session is in $my_term:$my_id, so that pane belongs to someone else and was left alone — close this window manually"
    return 2
  fi

  if ! agmsg_terminal_load "$rec_term" 2>/dev/null; then
    watch_report "despawned '$name' (role dropped); the '$rec_term' terminal driver would not load, so the pane could not be closed — close this window manually"
    return 1
  fi
  if ! terminal_despawn "$rec_id" >/dev/null 2>&1; then
    # 13 is the drivers' "unsupported" — plain has no addressable pane, so there
    # is genuinely nothing to close and the member must be told, not left with a
    # window it thinks was folded.
    watch_report "despawned '$name' (role dropped); the '$rec_term' terminal did not close pane $rec_id — close this window manually"
    return 1
  fi
  return 0
}

# Resolve poll interval. Env var wins over config, default 5s.
INTERVAL="${AGMSG_WATCH_INTERVAL:-}"
if [ -z "$INTERVAL" ]; then
  INTERVAL="$("$SCRIPT_DIR/config.sh" get delivery.monitor.poll_interval 5 2>/dev/null || echo 5)"
fi
case "$INTERVAL" in ''|*[!0-9]*) INTERVAL=5 ;; esac

mkdir -p "$RUN_DIR" 2>/dev/null || true

# Sequential re-invocation of Monitor for this same session_id leaves the
# previous watch.sh running but loses track of it (pidfile gets clobbered).
# The prior holder has to go. ps args check defends against pid recycling —
# only touch processes whose cmdline still matches our watch.sh. See #66.
#
# When ps is unavailable (e.g. Claude Code sandbox), fall back to kill -0
# which confirms the pid is alive but cannot validate the cmdline.
#
# WHO to displace is decided here; the signal is sent AFTER this process has
# written its own pid (#595). Sending it first is what made the predecessor's
# own EXIT guard unsound: that guard removes the pidfile only if it still
# records the predecessor's pid, and read-check-remove is three steps, so a
# successor writing between the read and the remove has its record deleted by
# a process on its way out. The successor never writes again, so the slot
# stays empty while a live watcher owns it.
#
# Claiming first removes the interleaving rather than narrowing it: once the
# file names the successor before the predecessor is ever signalled, the read
# that the predecessor's cleanup performs cannot see the predecessor's own
# pid, so the guard's condition is false and it deletes nothing.
#
# The comment on that guard already described this order as the one in force.
# It was not; the code signalled first.
PREV_PID_TO_DISPLACE=""
if [ -f "$PIDFILE" ]; then
  prev_pid=$(cat "$PIDFILE" 2>/dev/null || true)
  if [ -n "$prev_pid" ] && [ "$prev_pid" != "$$" ] && _agmsg_pid_alive_local "$prev_pid"; then
    prev_cmd=$(compat_get_cmdline "$prev_pid" 2>/dev/null || true)
    if [ -n "$prev_cmd" ]; then
      if agmsg_cmdline_names_path "$prev_cmd" "$SKILL_DIR/scripts/watch.sh"; then
        PREV_PID_TO_DISPLACE="$prev_pid"
      fi
    else
      # ps unavailable (sandboxed) — skip cmdline validation, rely on kill -0
      PREV_PID_TO_DISPLACE="$prev_pid"
    fi
  fi
fi

# Metadata BEFORE the pidfile, deliberately.
#
# A reader that finds a live pid with no filter file cannot tell what that
# watcher is doing OR which project it serves, so it SKIPS it. Written the other
# way round, every filtered watcher spends its startup window in exactly that
# state, and a scan landing in the window reaches the opposite conclusion from
# the one this metadata exists to support -- it would count nothing where there
# is something to count, or, before the project was recorded, warn about a
# watcher sharing nothing. The pidfile is what makes this process visible at
# all, so nothing may be visible before what describes it (raised in review).
#
# The project is part of the record because RUN_DIR is per INSTALL, not per
# project: two projects using the same install both write here, and their
# watchers do not share a subscription -- the pairs come from the project's own
# registrations. Counting across projects would warn about a hazard that does
# not exist (also raised in review).
FILTERFILE="$RUN_DIR/watch.$SESSION_ID.filter"
# Three lines: role, project, and OWNER PID.
#
# The owner is what makes this survive a successor. The replacement path signals
# the previous watcher and does not wait for it, so the order is: successor
# writes this file, predecessor's EXIT runs, reads the pidfile (still its own
# pid), and removes both -- taking the successor's fresh metadata with it. The
# successor is then live with a pidfile and no filter, which a reader classifies
# as pre-change and skips, so a real second unfiltered watcher in this project
# goes unreported. The pidfile transfers ownership by being overwritten; this
# file has to carry its own (raised in review).
printf '%s\n%s\n%s\n' "${ACTIVE_NAME:-unfiltered}" "$PROJECT_PATH" "$$" > "$FILTERFILE" 2>/dev/null || true

echo $$ > "$PIDFILE"

# The slot is ours on disk; now the previous holder can be told to go (#595).
# Nothing waits for it to finish: it is displaced, not depended on, and its
# EXIT will find a pidfile that names this process and leave it alone.
if [ -n "$PREV_PID_TO_DISPLACE" ]; then
  kill "$PREV_PID_TO_DISPLACE" 2>/dev/null || true
fi

# --- Say when this watcher is sharing an inbox with another. ---
#
# A watcher started WITHOUT an active name subscribes to every (team, agent)
# registered for this project that nobody else has claimed. The read cursor is
# one per pair, so when two such watchers exist, whoever polls first takes the
# row and the other sees nothing -- the comment at the subscription site says
# exactly this. The message is not duplicated and it is not lost loudly: it is
# delivered to one of them, and the other's `inbox.sh` truthfully answers "no
# new messages" because the row was read.
#
# Nothing observable is left behind, which is why this has to be said at the one
# moment something can be said: startup.
#
# NOT a lease. This process still subscribes to exactly what it would have
# subscribed to; it only stops being quiet about the fact that someone else is
# doing the same. Exclusion is a separate decision.
# Only when the hazard is real. A warning printed on every start is a warning
# nobody reads, and an unfiltered watcher running alone is not in danger.
if [ -z "$ACTIVE_NAME" ]; then
  _sharing=0
  for _pf in "$RUN_DIR"/watch.*.pid; do
    [ -f "$_pf" ] || continue
    [ "$_pf" = "$PIDFILE" ] && continue
    _other_pid="$(cat "$_pf" 2>/dev/null || true)"
    case "$_other_pid" in ''|*[!0-9]*) continue ;; esac
    # `_agmsg_pid_alive_local`, not a bare `kill -0`. The bare form reads EPERM
    # as "dead", so a watcher this process cannot signal -- another user, a
    # sandbox -- would be counted as gone and its inbox-sharing left unsaid. The
    # repo enforces this (`no shipped script decides liveness with a bare
    # kill -0`), and it caught this line: the first version used the bare form
    # while the comment above it claimed to use what the rest of the file uses.
    #
    # A pidfile left by a crashed watcher names nobody, which is why liveness is
    # checked at all: counting one would fire the warning on an installation
    # that has no second watcher.
    _agmsg_pid_alive_local "$_other_pid" || continue
    _other_filter="${_pf%.pid}.filter"
    # An absent filter file is a watcher from BEFORE this change. It cannot be
    # asked which project it serves, so it is not counted: warning on it would
    # fire for every unrelated project sharing this install, and this warning is
    # only worth having if it is true. A pre-change watcher in the SAME project
    # is a real hazard that goes unreported here -- named in the PR rather than
    # papered over, and it disappears as installs update.
    [ -f "$_other_filter" ] || continue
    _other_name="$(sed -n '1p' "$_other_filter" 2>/dev/null || true)"
    _other_project="$(sed -n '2p' "$_other_filter" 2>/dev/null || true)"
    # Same project only. RUN_DIR is per install; the subscription is per
    # project, so a watcher in another project shares no pairs with this one.
    [ "$_other_project" = "$PROJECT_PATH" ] || continue
    [ "$_other_name" = "unfiltered" ] || continue
    _sharing=$((_sharing + 1))
  done
  if [ "$_sharing" -gt 0 ]; then
    watch_log "another watcher ($_sharing) is receiving for the same unclaimed roles in this project."
    watch_log "messages addressed to those roles will reach whichever of us polls first, and the others will not see them."
    watch_log "to receive only your own: /agmsg actas <name>"
  fi
fi
# Readiness sentinels this watcher created (see #108). Populated once the
# subscription is resolved; removed on exit so the file is present iff a live
# watcher is currently receiving for that role.
READY_FILES=""
cleanup() {
  # This watcher's own down and install-state notices go with it.
  down_notice_clear "watch.$$" 2>/dev/null || true
  [ -n "${_INSTALL_KEEP_NOTICE:-}" ] || down_notice_clear "watch-install.$$" 2>/dev/null || true
  # EXIT only removes the pidfile if it still records our pid. A successor
  # watcher (Monitor re-invoked for the same session_id) overwrites $PIDFILE
  # with its own pid before signalling us, so this read sees the successor's
  # pid and leaves its record alone. See #66, and #595 for what happened when
  # the signal came first: read, then the successor's write, then this remove
  # — a guard that is three steps cannot decide anything about a file another
  # process may write between them. The order is what makes it sound, not the
  # comparison.
  #
  # This is still not atomic, and it is not relied on to be: a predecessor
  # that entered cleanup for its OWN reasons before any successor existed can
  # still race a newcomer's write. That window is not the relaunch path and
  # is not what #595 observed.
  local pidfile_pid=""
  [ -f "$PIDFILE" ] && IFS= read -r pidfile_pid < "$PIDFILE" || true
  # Both files are removed by their owner, but they do not share an owner test:
  # the pidfile's owner is whoever it names, and the filter file's is whoever it
  # records. See below for why the pidfile cannot answer for both.
  #
  # Neither may be left behind. A stale pidfile makes the next watcher count a
  # ghost. A stale filter file is worse in the direction that matters: it keeps
  # asserting a role on behalf of a dead process, and if that role is a name,
  # every other watcher reads it as "filtered, not sharing" -- so the warning is
  # SUPPRESSED by a process that no longer exists.
  [ "$pidfile_pid" = "$$" ] && rm -f "$PIDFILE"
  # The filter file is judged on ITS OWN recorded owner, not on the pidfile.
  # During a replacement the pidfile still names the predecessor while the
  # successor's metadata is already on disk, so deciding by the pidfile lets the
  # predecessor delete a file it did not write.
  _ff="$RUN_DIR/watch.$SESSION_ID.filter"
  if [ -f "$_ff" ] && [ "$(sed -n '3p' "$_ff" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$_ff" 2>/dev/null || true
  fi
  if [ -n "$READY_FILES" ]; then
    while IFS= read -r _rf; do
      [ -z "$_rf" ] && continue
      # Only remove a sentinel we still own. A successor actas watcher for the
      # same (team, name) overwrites it with its own session_id before this one
      # exits; without this guard our EXIT could delete the live successor's
      # sentinel. Mirrors the pidfile guard above. See #108 review.
      local _owner=""
      [ -f "$_rf" ] && IFS= read -r _owner < "$_rf" || true
      [ "$_owner" = "$SESSION_ID" ] && rm -f "$_rf" 2>/dev/null || true
    done <<< "$READY_FILES"
  fi
  [ -n "${INSTALL_STAMP:-}" ] && rm -f "$INSTALL_STAMP" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# A resident process keeps executing the code it was started with. An update
# rewrites the scripts in place (same inode -- confirmed with lsof, #684), so
# after one this watcher is running code from before it while everything it
# talks to has moved on. Measured on the reported pair: a 1.1.13 watcher, after
# `npx agmsg@1.2.0-rc.1 install` landed under it, stayed ALIVE and stopped
# delivering -- the message was never printed and never marked read, and
# nothing was written to stderr. Liveness is exactly what made it invisible.
#
# The guard is a timestamp rather than a version comparison, so it does not
# only catch the table that moved this time: an install that finished after this
# watcher started (VERSION, its last write, is newer than the start) means the
# code it is running is no longer the code on disk, whatever changed -- which is
# the class, not the instance. A file changed under scripts/ without an install
# finishing does not count: the watcher keeps running (#1863).
#
# `run/` is deliberately outside the watched tree: pidfiles and readiness
# sentinels are written by watchers themselves and would trip it immediately.
#
# Keyed on the PID as well as the session id, because two watchers can hold the
# same session id at once: Monitor re-invoked for one session leaves the old
# watcher running until the successor kills it (#66), and both run cleanup. A
# stamp named for the session alone is one file they share, so the loser's EXIT
# trap deletes the winner's. `_install_changed` returns false when its stamp is
# missing, so the successor would go on running with the guard silently off --
# the same shape as the bug this guard exists for, and failing in the same
# reassuring direction. $PIDFILE and $READY_FILES carry ownership checks for
# exactly this; a per-process name gets it without a check to keep in sync.
# Found in review.
#
# A SIGKILLed watcher leaves its stamp behind, which is the same exposure the
# pidfile already has, and the file is empty.
INSTALL_STAMP="$RUN_DIR/.watch-start.$SESSION_ID.$$"
: > "$INSTALL_STAMP" 2>/dev/null || true

# True once an install has finished writing VERSION after this watcher started.
# VERSION is install.sh's last write (see _install_complete), so this is the
# install finishing, not a file appearing: a file added or edited under scripts/
# by hand leaves it false and the watcher keeps running (#1863). It is a single
# test with no process spawned, where a tree walk used to run every cycle.
_install_changed() {
  [ -f "$INSTALL_STAMP" ] || return 1
  _install_complete
}

# True only once the install that touched scripts/ has FINISHED, not merely
# started (review finding: install.sh rewrites the tree over a window, #963,
# so watch.sh itself can already be executable while a sibling file it
# sources is still old, missing, or half-written -- _install_changed alone
# cannot tell "one file so far" from "the whole generation").
#
# VERSION is install.sh's own last write that touches anything under
# scripts/ (cp -R scripts/, then chmod, THEN VERSION -- confirmed by reading
# both its --update and fresh-install paths). No new marker to invent: an
# install that has finished leaves VERSION newer than everything it just
# copied, and one still mid-copy has not written it yet, or has not written
# it again since this watcher's own start.
#
# STRICTLY newer, not "at least as new as" (review finding, round 3): a
# non-strict comparison lets an OLD, unrelated VERSION whose timestamp
# happens to TIE with this watcher's own start -- a real possibility on a
# coarse-timestamp filesystem -- pass as "complete" the moment a later
# install's scripts write lands, before that install has written its OWN
# VERSION. A tie proves nothing either way, so it is treated as NOT
# complete: the one cost is that a genuinely-finished install landing in the
# very same clock tick as this watcher's own start falls back to today's
# visible exit instead of restarting -- rare, and no worse than before this
# PR, never a mixed-generation exec.
_install_complete() {
  local version_file="$SKILL_DIR/VERSION"
  [ -f "$version_file" ] || return 1
  [ "$version_file" -nt "$INSTALL_STAMP" ]
}

# True once BOTH a complete generation and an executable watch.sh are in
# place -- the two conditions a restart actually needs. Split out so the main
# handler below can ask "can I go now?" without repeating both checks.
_install_ready() {
  _install_complete && [ -x "$SCRIPT_DIR/watch.sh" ]
}

# How long an install that has started (changed files exist) but not yet
# finished (not _install_ready) is tolerated before falling back to the
# reported state (review finding, round 4, #684 follow-up). install.sh writes
# scripts/ over many separate file operations before its own last write
# (VERSION); a watcher's poll can land in that window on essentially any real
# install, not just a rare half-written one, so committing to the visible
# exit the FIRST time this is observed was giving up too early.
#
# Time-based, not a poll count (#779's own reasoning applies here too): the
# poll interval is itself configurable, so a count-based bound would silently
# change how long this actually waits whenever the interval changes.
#
# Fixed production ceiling of 60s. The environment may only LOWER it, to an
# integer from 1 to 60 inclusive (review finding, round 5): anything else --
# non-numeric, zero, or above 60 -- is rejected back to 60, so an inherited or
# forged value can never raise or remove the bound. 3-or-more-digit input is
# rejected by pattern alone, before any numeric comparison, specifically so a
# very long digit string is never handed to `[ -gt ]`/`-lt` at all -- some
# shells' arithmetic evaluation is not guaranteed well-defined for arbitrarily
# large integers, and this avoids relying on it being.
AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT="${AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT:-60}"
case "$AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT" in
  [1-9]|[1-5][0-9]|60) ;;
  *) AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT=60 ;;
esac

# Time this cycle first observed "changed but not ready" -- empty means
# either nothing has changed yet, or it already resolved (readied and
# restarted, which never returns here to clear it -- exec starts a fresh
# process with this unset again -- so no explicit reset is needed there).
#
# Measured with $SECONDS, not `date +%s`: it needs no external command (so it
# has no failure mode to handle), but it is NOT a monotonic clock -- per
# bash's own manual, both the value recorded at shell startup and each later
# reference are obtained by querying the system clock, so an administrative
# clock change moves it exactly as it would move `date +%s`. The negative-
# elapsed handling below stays in place because of this, not despite it.
_INSTALL_INCOMPLETE_SINCE=""
# Set once the grace has run out and that was said, so the line appears once.
_INSTALL_STALL_REPORTED=""
# Same, for the consecutive-restart cap.
_INSTALL_CHURN_REPORTED=""
# Set only once the matching degraded record is verified written, so a failed write
# is tried again on the next pass while the report line above still appears once.
_INSTALL_STALL_NOTICED=""
_INSTALL_CHURN_NOTICED=""

# Fixed, internal, non-negotiable (review finding: an env-supplied limit can
# be forged or inherited from an unrelated process). Tagged with this exact
# (session id, pid) chain so a restart count inherited from a DIFFERENT
# watcher's chain -- e.g. a stray leaked environment variable -- is never
# mistaken for this one's own; exec preserves both session id and pid, so
# this chain's own count always matches itself across every restart in it.
_WATCH_INSTALL_RESTART_LIMIT=5
_WATCH_INSTALL_RESTART_CHAIN="$SESSION_ID.$$"

# Counts only CONSECUTIVE restarts: reset to zero the first time a cycle
# passes with nothing changed (see the main loop below), so an ordinary,
# well-spaced-out install is never more than one restart closer to the cap,
# no matter how many separate installs this watcher has already lived
# through.
_install_restart_count() {
  if [ "${AGMSG_WATCH_RESTART_CHAIN:-}" = "$_WATCH_INSTALL_RESTART_CHAIN" ]; then
    case "${AGMSG_WATCH_RESTART_COUNT:-}" in
      ''|*[!0-9]*) printf '0' ;;
      *) printf '%s' "$AGMSG_WATCH_RESTART_COUNT" ;;
    esac
  else
    printf '0'
  fi
}

_install_restart_count_reset() {
  if [ -n "$_INSTALL_CLEAR_PENDING" ] && [ "$SECONDS" -ge "$_INSTALL_NOTICE_RETRY_AT" ]; then
    _install_notice_clear
  fi
  [ -z "${AGMSG_WATCH_RESTART_COUNT:-}" ] && [ -z "${AGMSG_WATCH_RESTART_CHAIN:-}" ] && return 0
  unset AGMSG_WATCH_RESTART_COUNT AGMSG_WATCH_RESTART_CHAIN
  # A run of restarts just ended: any "keeps changing" notice from it is over.
  _install_notice_clear
}

# Degraded notice for an install that is not settling (shown by doctor, status
# and the session-start hook). Keyed on the pid, which an exec keeps, so the
# image that clears it is the one that set it.
# A write or removal that did not verifiably happen (the helper returns non-zero) is
# tried again, but not on every poll: no sooner than _INSTALL_NOTICE_RETRY seconds
# after the last failure. Nothing here ever stops the watcher.
_INSTALL_NOTICE_RETRY=10
_INSTALL_NOTICE_RETRY_AT=0
_INSTALL_CLEAR_PENDING=""
# Returns 0 only when the record is verified written; 1 when it was not (or when it
# is too soon to try again), so a caller records "written" only on 0.
_install_notice_set() {   # <reason> <recovery>
  [ "$SECONDS" -ge "$_INSTALL_NOTICE_RETRY_AT" ] || return 1
  down_notice_set "watch-install.$$" degraded "$1" "$2" && return 0
  _INSTALL_NOTICE_RETRY_AT=$((SECONDS + _INSTALL_NOTICE_RETRY))
  return 1
}
# Removes the record; if that fails the removal stays pending and is retried from
# the clean-cycle hook below until it works.
_install_notice_clear() {
  if down_notice_clear "watch-install.$$"; then
    _INSTALL_CLEAR_PENDING=""
  else
    _INSTALL_CLEAR_PENDING=1
    _INSTALL_NOTICE_RETRY_AT=$((SECONDS + _INSTALL_NOTICE_RETRY))
  fi
  return 0
}

# Past the consecutive-restart cap a restart is still allowed, but only once this
# process image has lived this long: an install that never stops looking changed
# (a VERSION stamped in the future, a clock that stepped back) then costs one
# restart a minute instead of a tight exec loop, and delivery goes on between them.
# Lower-only, like the install grace above: the environment can shorten it (tests),
# never lengthen it or remove it.
_WATCH_INSTALL_RESTART_MIN_AGE="${AGMSG_WATCH_INSTALL_RESTART_MIN_AGE:-60}"
case "$_WATCH_INSTALL_RESTART_MIN_AGE" in
  [1-9]|[1-5][0-9]|60) ;;
  *) _WATCH_INSTALL_RESTART_MIN_AGE=60 ;;
esac
# Set just before the exec of a restart that is past the cap: the record that says
# the install is not settling must survive the hand-over to the next image.
_INSTALL_KEEP_NOTICE=""

# Restart on the new code in place of exiting (#684 follow-up). `exec` replaces
# this process image without forking, so there is never a moment with two
# watchers polling the same subscription, and the read cursor lives in the
# storage driver, not in this process, so a restart resumes from consumed
# state and delivers nothing twice, exactly as a manual restart already does
# today.
#
# `cleanup` (the EXIT trap's own function) runs BEFORE exec, releasing
# $PIDFILE/$FILTERFILE/$READY_FILES under THIS image's own naming -- exec
# skips the EXIT trap, so without this a future release that ever changes one
# of those paths or formats would orphan the old-named file forever, nobody
# left holding its name to clean it up. The new image re-creates all three
# fresh under whichever naming its own code uses, exactly as a freshly
# launched watcher would.
#
# The actas lock is deliberately NOT released here. Its lock file names this
# session's own owner token ($SESSION_ID), and exec changes neither that nor
# the pid, so the file stays continuously correct across the swap -- there is
# no window where it reads as free. The new image's own startup still calls
# actas_lock_claim for each pair it owns; since the recorded owner already
# equals its own sid, that call is a no-op self-confirmation (see
# _actas_lock_try_claim's existing==sid branch), never a fresh claim that
# could race a peer.
#
# This is scoped to today's lock ABI, unlike $PIDFILE/$FILTERFILE/$READY_FILES
# above: cleanup does not touch the lock at all, so nothing here migrates it.
# If a future release ever changes the lock's own path or format, the new
# image's claim can no longer be counted on to see existing==sid, and this
# self-restart path must not be used for that release -- it falls back to
# today's stop-and-manually-rearm behavior instead, same as before this PR.
#
# Not ready yet is NOT an immediate exit (review finding, round 4): it just
# returns, leaving the rest of this cycle's loop body -- the liveness guard,
# message delivery, the sleep -- to run exactly as it would have if nothing
# had changed. Delivery keeps working while an install is still in flight;
# only once AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT seconds have passed
# without ever becoming ready does this say so (once, plus a degraded record) --
# and it still keeps delivering with the code it has and re-asks every cycle, so
# the restart onto the new code happens as soon as the install is complete and
# watch.sh is executable. Nothing is exec'd before that.
#
# A negative elapsed reading (round 5: only possible if the system clock was
# moved backward mid-wait, since $SECONDS is wall-clock-based, not monotonic
# -- confirmed against bash's own manual) is treated the same as "timeout
# elapsed", not as "keep waiting": an elapsed time that cannot be trusted is
# exactly the case the report exists for, the same reasoning as an
# install that is taking implausibly long.
_handle_install_changed() {
  local new_watch="$SCRIPT_DIR/watch.sh" restarts elapsed

  if _install_ready; then
    _INSTALL_INCOMPLETE_SINCE=""
    if [ -n "$_INSTALL_STALL_REPORTED$_INSTALL_STALL_NOTICED" ]; then
      _INSTALL_STALL_REPORTED=""
      _INSTALL_STALL_NOTICED=""
      _install_notice_clear
    fi
    restarts="$(_install_restart_count)"
    if [ "$restarts" -lt "$_WATCH_INSTALL_RESTART_LIMIT" ] || [ "$SECONDS" -ge "$_WATCH_INSTALL_RESTART_MIN_AGE" ]; then
      watch_log "the agmsg installation was updated while this watcher was running; restarting on the new code (same process, same subscription)."
      # A restart past the cap keeps the "not settling" record across the exec.
      [ "$restarts" -lt "$_WATCH_INSTALL_RESTART_LIMIT" ] || _INSTALL_KEEP_NOTICE=1
      cleanup
      AGMSG_WATCH_RESTART_COUNT=$((restarts + 1))
      AGMSG_WATCH_RESTART_CHAIN="$_WATCH_INSTALL_RESTART_CHAIN"
      # The renewal clock and delivery count (see _watch_renew_or_stop) belong
      # to the whole run, not to this process image: without them an update
      # mid-run would restart the clock past the host's own cap.
      AGMSG_WATCH_ELAPSED_BASE=$((SECONDS + _WATCH_ELAPSED_BASE))
      AGMSG_WATCH_DELIVERED_BASE="$_WATCH_DELIVERED"
      export AGMSG_WATCH_RESTART_COUNT AGMSG_WATCH_RESTART_CHAIN AGMSG_WATCH_ELAPSED_BASE AGMSG_WATCH_DELIVERED_BASE
      # The watch_report call below is reached only if exec itself fails to
      # replace the process image (e.g. an interpreter it can no longer
      # exec); it is the fallback for that failure, not dead code.
      # shellcheck disable=SC2093
      exec "$new_watch" "${ORIG_ARGS[@]}"
      watch_report "exec of the updated watch.sh failed; exiting instead of running stale code."
      exit 1
    fi
    # Too many restarts in a row, and this image is young: keep delivering with the
    # code it has and try again later (at most one restart a minute). Said once, in
    # the image that reaches the cap.
    if [ "$restarts" -ge "$_WATCH_INSTALL_RESTART_LIMIT" ]; then
      # The line only when the cap is first reached, and once per image.
      if [ -z "$_INSTALL_CHURN_REPORTED" ]; then
        _INSTALL_CHURN_REPORTED=1
        if [ "$restarts" -eq "$_WATCH_INSTALL_RESTART_LIMIT" ]; then
          watch_report "the agmsg installation kept changing across $restarts restart(s) in a row. This watcher keeps delivering with the code it has and will try to restart onto the new code again, at most once a minute. If it keeps happening, restart this session (or run /agmsg actas <name>).$(_agmsg_watch_agmsgd_note)"
        fi
      fi
      # The record in every image that is still past the cap (an image that
      # restarted after the cap starts here again); retried until it is written.
      if [ -z "$_INSTALL_CHURN_NOTICED" ]; then
        if _install_notice_set "the installation kept changing across $restarts restarts in a row; the inbox watcher keeps delivering with older code and retries a restart at most once a minute" "restart this session or run /agmsg actas <name> if it does not settle"; then
          _INSTALL_CHURN_NOTICED=1
        fi
      fi
    fi
    return 0
  fi

  if [ -z "$_INSTALL_INCOMPLETE_SINCE" ]; then
    _INSTALL_INCOMPLETE_SINCE="$SECONDS"
    return 0
  fi
  elapsed=$((SECONDS - _INSTALL_INCOMPLETE_SINCE))
  if [ "$elapsed" -ge 0 ] && [ "$elapsed" -lt "$AGMSG_WATCH_INSTALL_INCOMPLETE_TIMEOUT" ]; then
    return 0
  fi

  # Still not ready after the grace: keep delivering with the code it has (it works
  # for everything it does today) and keep asking every cycle, so the restart onto
  # the new code happens the moment the install is complete and watch.sh is
  # runnable. Said once. Nothing is exec'd until it is ready.
  if [ -z "$_INSTALL_STALL_REPORTED" ]; then
    _INSTALL_STALL_REPORTED=1
    watch_report "the agmsg installation was updated while this watcher was running, so it is still executing the code from before the update. It keeps delivering, and restarts onto the new code once the install is complete and watch.sh is runnable. If that does not happen, restart this session (or run /agmsg actas <name>).$(_agmsg_watch_agmsgd_note)"
  fi
  if [ -z "$_INSTALL_STALL_NOTICED" ]; then
    if _install_notice_set "the installation was updated but the new watch.sh is not runnable or the install did not finish; the inbox watcher keeps delivering with older code" "repair the install (re-run the installer), then it restarts by itself; or restart this session / run /agmsg actas <name>"; then
      _INSTALL_STALL_NOTICED=1
    fi
  fi
  return 0
}

# Resolve subscription set.
PAIRS="$("$SCRIPT_DIR/identities.sh" "$PROJECT_PATH" "$AGENT_TYPE")"
if [ -n "$ACTIVE_NAME" ]; then
  PAIRS=$(printf '%s\n' "$PAIRS" | awk -v n="$ACTIVE_NAME" -F'\t' 'NF >= 2 && $2 == n')
fi

# Honor actas exclusivity locks. A (team, agent) pair currently owned by
# another live session is removed from this watcher's subscription so
# messages addressed to that role only reach the owning session. Pairs we
# own (or that are free) stay in. See #62.
#
# When ACTIVE_NAME is set (the watcher was launched by an `actas` flow),
# we also CLAIM the lock for each surviving pair. Implicit claim here makes
# the exclusivity take effect machine-wide on the next peer watcher cycle,
# without needing the skill cmd templates to call a separate helper. If a
# claim fails because another live session beat us to it, exit with an
# error — the user's host agent surfaces stderr and the original (broad)
# watcher was already stopped by the actas flow, so this state is recoverable
# by `drop` on the other session.
if [ -n "$PAIRS" ]; then
  filtered=""
  skipped=""
  held=""
  while IFS=$'\t' read -r _team _agent; do
    [ -z "$_team" ] && continue
    state=$(actas_lock_state "$_team" "$_agent" "$SESSION_ID")
    case "$state" in
      # Startup: an unverified pair is not subscribed. Falling through would have
      # this watcher take a role whose holder it could not determine, which is
      # how two watchers end up serving one inbox. Reported with its own word, so
      # "someone else has it" and "we could not find out" are not the same line
      # in the startup summary. (#983)
      unknown:*)
        if [ -n "$ACTIVE_NAME" ]; then
          held="${held:+$held }${_team}/${_agent}(unverified:${state#unknown:})"
        else
          skipped="${skipped:+$skipped }${_team}/${_agent}(unverified:${state#unknown:})"
        fi
        continue
        ;;
      other:*)
        # If the caller is asking specifically for this name (actas flow),
        # treat the conflict as a hard failure. Otherwise (broad subscribe)
        # silently skip — peer owns the role, we don't need it.
        if [ -n "$ACTIVE_NAME" ]; then
          held="${held:+$held }${_team}/${_agent}(${state#other:})"
        else
          skipped="${skipped:+$skipped }${_team}/${_agent}(${state#other:})"
        fi
        continue
        ;;
    esac
    if [ -n "$ACTIVE_NAME" ]; then
      # Implicit claim — `actas` was the invoking flow. Covers the race
      # where state-check said free but a peer claimed it between then and
      # now.
      result=$(actas_lock_claim "$_team" "$_agent" "$SESSION_ID" 2>/dev/null || true)
      # ONLY an explicit `ok` subscribes. Every other answer — named or not —
      # skips. The previous shape listed the two refusals and let everything else
      # fall through to success, so a claim that failed before it learned
      # anything (mktemp, an uncreatable lock dir, three contended reclaim
      # rounds) printed nothing and was read as "we got it". Naming the success
      # instead of the failures is what makes an unanticipated answer safe.
      # (#983, review)
      case "$result" in
        ok) : ;;
        held:*)
          held="${held:+$held }${_team}/${_agent}(${result#held:})"
          continue
          ;;
        unknown:*)
          skipped="${skipped:+$skipped }${_team}/${_agent}(unverified:${result#unknown:})"
          continue
          ;;
        *)
          skipped="${skipped:+$skipped }${_team}/${_agent}(unverified:claim_unrecognized)"
          continue
          ;;
      esac
    fi
    filtered="${filtered:+$filtered$'\n'}${_team}"$'\t'"${_agent}"
  done <<< "$PAIRS"
  PAIRS="$filtered"
  if [ -n "$skipped" ]; then
    # Not all of these are held: a pair whose lock could not be read is skipped
    # too, and it is listed as (unverified:<reason>). Saying "held by other
    # sessions" over that list asserts a holder we never established — the same
    # invented certainty as doctor's `lock=none`. (#983)
    echo "agmsg watch: not serving these pairs (held by another session, or unverified): $skipped" >&2
  fi
  if [ -n "$held" ]; then
    echo "agmsg watch: cannot claim (held by other sessions): $held" >&2
    echo "agmsg watch: run \`/agmsg drop <name>\` in the owning session, then retry." >&2
    exit 1
  fi
fi

if [ -z "$PAIRS" ]; then
  if [ -n "$ACTIVE_NAME" ]; then
    echo "agmsg watch: no registration for agent '$ACTIVE_NAME' in $PROJECT_PATH ($AGENT_TYPE); nothing to do"
  else
    echo "agmsg watch: no available identities (all held by other sessions, or none joined); nothing to do"
  fi
  exit 0
fi

# The read frontier lives in the storage driver, once per (team,agent). Core
# never compares its opaque local-position component. Each pair is scanned and
# consumed independently so a broad watcher cannot advance one role merely by
# delivering another role's traffic.

# DB-open healthcheck (#197). The main loop guards every query with
# `2>/dev/null || true`, so when sqlite3 cannot open the store the watcher keeps
# spinning and silently delivers nothing — a silent outage. The native
# sqlite3.exe / Git Bash path mismatch behind #197 is one trigger (now fixed in
# agmsg_db_path), but permissions, a missing binary, or a corrupt file fail the
# same way. A *missing* DB file is normal (no messages sent yet), so only flag
# the case where the file exists but a trivial query cannot run: emit one line
# on stdout (the Monitor event stream) and exit, turning the silent failure into
# a visible one. Done before the ready sentinel so we never signal "ready" for a
# watcher that cannot read the store.
# Resolved from this watcher's own subscription rather than a bare default:
# the store is selected per team now. Every pair here shares a team (the
# subscription is one project's roster); when stores actually split, this
# becomes one check per distinct team in PAIRS.
DB="$(agmsg_db_path "$(printf '%s\n' "$PAIRS" | head -1 | cut -f1)")" || exit 1
if [ -f "$DB" ] && ! agmsg_sqlite "$DB" "SELECT 1;" >/dev/null 2>&1; then
  echo "ERROR: cannot open message DB $DB"
  exit 1
fi

# Signal readiness. Once the subscription is resolved and the watcher is live,
# this watcher will deliver anything that arrives from here on, so it is safe
# for a leader to start sending. Only exclusive (actas) watchers signal — a
# spawned agent always starts its watcher in actas mode — and the sentinel is
# removed on exit (cleanup), so it tracks "a live watcher is receiving for this
# role". `spawn --wait-ready` polls for it. See #108.
if [ -n "$ACTIVE_NAME" ]; then
  while IFS=$'\t' read -r _rt _ra; do
    [ -z "$_rt" ] && continue
    # #1023 review: agmsg_ready_path fails (empty, rc 1) when both an
    # id-keyed and a legacy sentinel exist for this pair. Checked explicitly
    # -- an unchecked empty path here would silently drop the sentinel write
    # (the redirect below fails quietly against ""), and a spawn.sh waiter
    # would then just see a plain, unexplained status=timeout.
    if ! _rp="$(agmsg_ready_path "$_rt" "$_ra")"; then
      watch_log "warning: readiness sentinel path is ambiguous for '$_rt/$_ra' (both an id-keyed and a legacy sentinel exist); not signaling ready for this pair until the stale one is removed"
      continue
    fi
    # Stamp our session_id so cleanup (and a successor watcher) can tell whose
    # sentinel it is — keeps "present iff a live watcher is receiving" honest
    # across a quick actas restart. See #108 review.
    printf '%s\n' "$SESSION_ID" > "$_rp" 2>/dev/null || true
    READY_FILES="${READY_FILES:+$READY_FILES$'\n'}$_rp"
  done <<< "$PAIRS"
fi

# Re-assert this pane's name (#1044). Naming is an invariant, not an assignment
# made once at a chosen place: measured across the nine agent types, no single
# entry point covers them all — `actas` is reached by every type but does not
# always know the session id yet, SessionStart fires at launch on claude-code
# and on the first turn on codex and not at all on grok, the watcher exists only
# where `monitor=yes`, and the per-turn hook is absent on hermes. So every entry
# point that knows the session id asserts it, idempotently, and whichever
# arrives first wins. This is the watcher's turn.
#
# Outside the `ACTIVE_NAME` block above on purpose: a broad watcher knows the
# session id and its pairs just as well, and the requirement is about the pane
# having a name, not about which mode the watcher is in.
#
# No record is written: holding the seat is `actas`'s claim to make, and a
# watcher can be running for a seat it did not claim.
if declare -F agmsg_terminal_name_self_safe >/dev/null 2>&1; then
  while IFS=$'\t' read -r _nt _na; do
    [ -z "$_nt" ] && continue
    agmsg_terminal_name_self_safe "$SESSION_ID" "$_nt" "$_na" "$PROJECT_PATH" "$AGENT_TYPE" || true
  done <<< "$PAIRS"
fi

# Pairs another session currently holds, so each departure and each return is
# announced once instead of every cycle. Membership is not a decision -- the
# lock is -- it only records what has already been said.
#
# Held as newline-separated entries and compared as EXACT strings, never as
# patterns. A team name is arbitrary UTF-8 minus a path deny-list and an agent
# name minus a JSON-path deny-list (validate.sh), so either may contain glob
# metacharacters, a sed delimiter, or a space. A `case` pattern or an
# `s|…|…|` built out of one is a bug that only appears for some names --
# the class this repo has paid for before with quotes in names (#87). Newline
# is the one byte a name cannot contain, control characters being rejected, so
# it is the safe separator.
HELD_ELSEWHERE=""

_held_elsewhere_has() {
  local want="$1" line
  [ -n "$HELD_ELSEWHERE" ] || return 1
  while IFS= read -r line; do
    [ "$line" = "$want" ] && return 0
  done <<< "$HELD_ELSEWHERE"
  return 1
}

_held_elsewhere_without() {
  local drop="$1" line out=""
  [ -n "$HELD_ELSEWHERE" ] || return 0
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    [ "$line" = "$drop" ] && continue
    out="${out:+$out
}$line"
  done <<< "$HELD_ELSEWHERE"
  printf '%s' "$out"
}

# fix 2 (#1045): a pair whose read cursor never advances while it still has pending
# rows is STUCK -- delivery is failing every cycle and the failure is INVISIBLE: ps
# shows a healthy process, the cursor is frozen, and stdout is silent. The symptom this
# fixes is not "not delivered" but "not knowing it is not delivered". So count, per pair,
# the number of CONSECUTIVE poll cycles the cursor stayed at the same value while a
# pending batch waited -- an EVENT count, not elapsed time, which fires the same on a
# slow and a fast machine (time would misfire on one and never fire on the other). At
# the threshold, print WHY (once per episode) and keep running -- ending the watcher would leave the session deaf. The report goes to STDOUT deliberately: the
# watcher's stderr is /dev/null in every launcher we ship (#691) and the Monitor tool
# surfaces only stdout as an event, so a reason on stderr would share the fate of the
# delivery it reports on -- exactly the invisibility being fixed. It is a plain
# "agmsg watch:" line, NOT the "ts | team | from -> to | body" delivery shape, so a
# reader does not mistake it for a message. Saying it once and then retrying every cycle
# keeps the problem visible without ending the watcher (a watcher that ends without a
# reason cannot be told from a crash, #983). The threshold is FIXED, not an env knob -- an empty/0/non-numeric knob
# would silently disable the very guard against silence.
STUCK_THRESHOLD=3
# A failed store read or a wedged cursor does not end the watcher: the next cycle
# asks again, and the state is reported once per episode (and once more when it
# clears), not once per cycle. These lists hold the "<team>:<agent>" keys now in
# each state, newline-separated so a name with a space stays one entry.
READ_FAILING=""
STUCK_REPORTED=""
_flag_has() { case $'\n'"$1"$'\n' in *$'\n'"$2"$'\n'*) return 0 ;; esac; return 1; }
_flag_add() { printf '%s' "${1:+$1$'\n'}$2"; }
_flag_without() {
  local line out="" 
  while IFS= read -r line; do
    [ -n "$line" ] && [ "$line" != "$2" ] && out="${out:+$out$'\n'}$line"
  done <<< "$1"
  printf '%s' "$out"
}
# A pair this watcher no longer serves (another session took the role, or its store
# is gone) is no longer observed: drop it from both state lists without calling that
# a recovery, and keep the notice while another pair is still failing.
_watch_pair_not_observed() {   # <team:agent>
  local key="$1" changed=0
  if _flag_has "$READ_FAILING" "$key"; then READ_FAILING="$(_flag_without "$READ_FAILING" "$key")"; changed=1; fi
  if _flag_has "$STUCK_REPORTED" "$key"; then STUCK_REPORTED="$(_flag_without "$STUCK_REPORTED" "$key")"; changed=1; fi
  [ "$changed" -eq 0 ] || _watch_notice_sync
}

# Down/degraded notice (shown by doctor, status and the session-start hook) while
# any pair is in one of those states; cleared when none is.
#
# A write or removal that did not verifiably happen (the helper returns non-zero)
# stays pending and is tried again from the top of the poll loop, no sooner than
# _WATCH_NOTICE_RETRY seconds after the last failure; nothing here stops the watcher.
_WATCH_NOTICE_RETRY=10
_WATCH_NOTICE_DIRTY=""
_WATCH_NOTICE_RETRY_AT=0
_watch_notice_sync() {
  local rc=0
  if [ -n "$READ_FAILING$STUCK_REPORTED" ]; then
    down_notice_set "watch.$$" degraded "the inbox watcher is running but cannot deliver: ${READ_FAILING:+store read failing for ${READ_FAILING//$'\n'/ }}${STUCK_REPORTED:+ read cursor stuck for ${STUCK_REPORTED//$'\n'/ }}; it retries every cycle" "restart this session or run /agmsg actas <name> if it does not clear" || rc=$?
  else
    down_notice_clear "watch.$$" || rc=$?
  fi
  if [ "$rc" -eq 0 ]; then
    _WATCH_NOTICE_DIRTY=""
  else
    _WATCH_NOTICE_DIRTY=1
    _WATCH_NOTICE_RETRY_AT=$((SECONDS + _WATCH_NOTICE_RETRY))
  fi
  return 0
}
# The watcher was told to fold itself, released its role, and the pane is STILL
# THERE. A distinct code, because the operator's next
# move is different: the placement record is deliberately left in place and
# `despawn --force` works from it.
_AGMSG_EXIT_TEARDOWN_INCOMPLETE=76
# Per-pair tracker state and its map operations (_stuck_get/_stuck_set/
# _stuck_drop). Kept in a sourced lib so the record framing -- which broke for
# names with spaces once and must not again -- can be unit-tested away from this
# script's poll loop; see lib/watch-stuck-map.sh for the data-structure contract.
STUCK_MAP=""
source "$SCRIPT_DIR/lib/watch-stuck-map.sh"

# #1842: per-pair idle-skip checkpoint (fingerprint + safety-net maps, and
# the per-team db-path cache). See lib/watch-idle-skip.sh for the full
# design note -- kept in its own file, same reasoning as watch-stuck-map.sh
# above, so its correctness properties can be unit-tested directly rather
# than only through a timing-dependent end-to-end run.
# shellcheck disable=SC1091
source "$SCRIPT_DIR/lib/watch-idle-skip.sh"

# Self-managed renewal, for hosts that cap how long a watch may run (Claude Code's
# Monitor kills one at 30 minutes and leaves no completion record, which piles up
# as "background shell command tasks did not finish" on every resume).
# --max-seconds is added only by the launch commands agmsg writes for that host;
# without it (every other caller) the watcher never ends on its own.
# Shortly before the cap, at the top of a cycle (so nothing is mid-delivery and
# the read cursor has already been consumed), the watcher decides for itself and
# prints one line on stdout -- one notification per cycle:
#   - it delivered something this run, or AGMSG_CC_MONITOR_KEEP_ALIVE is set:
#     "agmsg watch: re-arm ..." naming the command and description to hand back
#     to Monitor unchanged;
#   - otherwise "agmsg watch: stopping ...": nothing to renew.
# Then it exits 0. A restart resumes from the persistent read cursor, so the gap
# before the host re-arms loses nothing.
case "$WATCH_MAX_SECONDS" in ''|*[!0-9]*) WATCH_MAX_SECONDS="" ;; esac
_WATCH_ELAPSED_BASE="${AGMSG_WATCH_ELAPSED_BASE:-0}"
case "$_WATCH_ELAPSED_BASE" in ''|*[!0-9]*) _WATCH_ELAPSED_BASE=0 ;; esac
_WATCH_DELIVERED="${AGMSG_WATCH_DELIVERED_BASE:-0}"
case "$_WATCH_DELIVERED" in ''|*[!0-9]*) _WATCH_DELIVERED=0 ;; esac
unset AGMSG_WATCH_ELAPSED_BASE AGMSG_WATCH_DELIVERED_BASE

# True only once agmsgd has actually taken over delivery for every pair this
# watcher serves -- the same two reads actas-claim.sh/daemon.sh status use to
# decide and report native delivery (daemon-state.sh's AGMSGD_HEALTH, role-
# session.sh's messaging_socket field), reused rather than re-derived so this
# can never disagree with what `delivery=native`/`daemon.sh status` already
# told the seat.
#
# Native delivery is only ever claimed for an exclusive (actas) role (see
# actas-claim.sh's own TYPE=claude-code, NAME-scoped gate) -- a broad watcher
# (no ACTIVE_NAME) never has a role-session record to check, and must keep
# renewing exactly as before.
#
# "Recorded" means agmsg_role_session_uuid for THIS pair equals this session's
# own bare sid (not merely that some session claimed native once) -- a stale
# record from a since-exited session must not stop a watcher that is this
# seat's only remaining delivery path. AGMSGD_HEALTH=ready is re-checked every
# call (not cached) so a daemon that stops after actas claimed native
# correctly falls back to normal re-arming instead of leaving the seat with
# neither channel.
#
# Beyond the bare sid match, this mirrors every other gate
# claude-code-queue.mjs's createPending itself applies to the SAME record
# before it will ever enqueue a nudge for this pair (follow-up to #1633
# review: checking messaging_socket alone proved the record existed, not that
# the daemon would actually treat it as addressable):
#   - type must read "claude-code" (role_session_type_mismatch)
#   - claude_config_dir must be non-empty, same as messaging_socket
#     (messaging_destination_missing)
#   - project must canonically match this watcher's own project
#     (role_session_project_mismatch) -- agmsg_canonical_path is the same
#     normalization actas-claim.sh applies before writing PROJECT_PHYS, so
#     comparing against it here can never disagree with what was recorded.
# team/agent identity mismatch (the mjs reader's own first check,
# role_session_identity_mismatch) DOES need its own comparison here (review
# round 2): being looked up BY (team, agent) only proves the FILENAME
# encodes this pair -- the daemon's reader separately checks the record's own
# team=/agent= CONTENT fields, which a corrupted or hand-edited record can
# disagree with the name it is filed under. The shell getters have no
# built-in enforcement of that either, so it is compared explicitly, the
# same as every other field above.
#
# AGMSGD_DESIRED must also be `on`, not just HEALTH=ready (review, #1633):
# during `daemon disable`, the intent flips to off before the still-running
# owner finishes shutting down, so HEALTH can read `ready` for a window after
# DESIRED already reads `off`. The queue this seat would otherwise rely on
# (claude-code-queue.mjs createPending) refuses to enqueue at all once
# desired != on, so stopping on HEALTH alone during that window would leave
# the seat with no delivery path whatsoever -- exactly the failure this whole
# check exists to avoid, just reached from the other direction (disable
# in-flight instead of a dead executor).
# 0 when run/delivery-choice (the single source of truth, 2026-11-20
# decision) EXPLICITLY records this (type, project)'s mode as agmsgd --
# reads agmsg_delivery_choice_get (daemon-state.sh) directly, the same
# record delivery.sh status and team.sh also read. Deliberately does NOT
# check whether agmsgd is actually alive or reachable for this seat (no
# AGMSGD_HEALTH, no terminal-poke check): once a project has explicitly
# chosen agmsgd, the chosen mode alone decides whether THIS watcher should
# run.
#
# A project that never recorded a choice is also treated as agmsgd here
# while agmsgd is desired on (agmsg_type_mode_is_agmsgd's own no-choice
# fallback, shared with delivery.sh status/team.sh) -- 2026-11-20 decision
# (2026-11-20 decision): this applies uniformly to every type, including
# claude-code, and this watcher does not check whether agmsgd is actually
# alive/registered for this seat either way. That retires #1848's own
# role for this watcher (it used to keep running with a warning for a
# session with no confirmed destination yet); `agmsg daemon status --all`
# is where that is diagnosed now, named in the stop message below.
_agmsg_watch_delivery_choice_is_agmsgd() {
  declare -F agmsg_type_mode_is_agmsgd >/dev/null 2>&1 \
    || { [ -r "$SCRIPT_DIR/lib/daemon-state.sh" ] && . "$SCRIPT_DIR/lib/daemon-state.sh"; } \
    || return 1
  declare -F agmsg_type_mode_is_agmsgd >/dev/null 2>&1 || return 1
  agmsg_type_mode_is_agmsgd "$AGENT_TYPE" "$PROJECT_PATH"
}

# True only once agmsgd has actually taken over delivery for every pair this
# watcher serves -- the same two reads actas-claim.sh/daemon.sh status use to
# decide and report native delivery (daemon-state.sh's AGMSGD_HEALTH, role-
# session.sh's messaging_socket field), reused rather than re-derived so this
# can never disagree with what `delivery=native`/`daemon.sh status` already
# told the seat. claude-code-only, unchanged by the 2026-11-20
# delivery-choice decision above: this checks something narrower and more
# specific than "this project's chosen mode is agmsgd" -- that a Claude
# Code SEAT actually has a live, matching native-delivery registration
# right now, which can still become true mid-session (after an `actas`)
# even while _agmsg_watch_delivery_choice_is_agmsgd was false at startup.
_agmsg_watch_native_delivery_active() {
  [ "$AGENT_TYPE" = claude-code ] && [ -n "$ACTIVE_NAME" ] || return 1
  declare -F agmsg_role_session_uuid >/dev/null 2>&1 || return 1
  # Loaded only here: a watcher and its children otherwise never pay for it.
  # shellcheck disable=SC1091
  declare -F agmsg_daemon_read_state >/dev/null 2>&1 \
    || { [ -r "$SCRIPT_DIR/lib/daemon-state.sh" ] && . "$SCRIPT_DIR/lib/daemon-state.sh"; } \
    || return 1
  local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
  agmsg_daemon_read_state
  agmsg_daemon_apply_project_choice claude-code "$PROJECT_PATH"
  [ "${AGMSGD_DESIRED:-}" = on ] && [ "${AGMSGD_HEALTH:-}" = ready ] || return 1
  declare -F _agmsg_detect_platform >/dev/null 2>&1 && _agmsg_detect_platform
  declare -F agmsg_claude_code_native_storage_ready >/dev/null 2>&1 || return 1
  agmsg_claude_code_native_storage_ready || return 1
  local bare_sid="$SESSION_ID"
  if declare -F agmsg_instance_bare_sid >/dev/null 2>&1; then
    bare_sid="$(agmsg_instance_bare_sid "$SESSION_ID")"
  fi
  [ -n "$bare_sid" ] || return 1
  local _canon_project
  _canon_project="$(agmsg_canonical_path "$PROJECT_PATH")"
  [ -n "$_canon_project" ] || return 1
  local _team _agent _any=0
  while IFS=$'\t' read -r _team _agent; do
    [ -z "$_team" ] && continue
    _any=1
    [ "$(agmsg_role_session_uuid "$_team" "$_agent" 2>/dev/null)" = "$bare_sid" ] || return 1
    [ "$(agmsg_role_session_get "$_team" "$_agent" team 2>/dev/null)" = "$_team" ] || return 1
    [ "$(agmsg_role_session_get "$_team" "$_agent" agent 2>/dev/null)" = "$_agent" ] || return 1
    [ "$(agmsg_role_session_get "$_team" "$_agent" type 2>/dev/null)" = claude-code ] || return 1
    # The seat-destination reader (#2095): the same answer delivery status,
    # team.sh and doctor give for this record.
    [ "$(agmsg_seat_destination_state "$_team" "$_agent")" = ok ] || return 1
    [ -n "$(agmsg_role_session_get "$_team" "$_agent" claude_config_dir 2>/dev/null)" ] || return 1
    [ "$(agmsg_role_session_get "$_team" "$_agent" project 2>/dev/null)" = "$_canon_project" ] || return 1
  done <<< "$PAIRS"
  [ "$_any" -eq 1 ]
}

# What a stop message adds when this watch is the last thing delivering to a
# session that agmsgd is not yet delivering to (#1848): agmsgd is on for this
# project (chosen, or no choice recorded) but the native-delivery check fails
# (no destination registered for this session, or agmsgd not ready), so once
# the watch ends nothing delivers. The cause is not diagnosed here, only named. Prints nothing otherwise. Read only on
# a stop path, once; it changes no stop condition.
_agmsg_watch_agmsgd_note() {
  [ "$AGENT_TYPE" = claude-code ] || return 0
  declare -F agmsg_role_session_uuid >/dev/null 2>&1 || return 0
  # shellcheck disable=SC1091
  declare -F agmsg_daemon_read_state >/dev/null 2>&1 \
    || { [ -r "$SCRIPT_DIR/lib/daemon-state.sh" ] && . "$SCRIPT_DIR/lib/daemon-state.sh"; } \
    || return 0
  # shellcheck disable=SC2034  # AGMSGD_REASON is set by the readers below, kept local
  local AGMSGD_DESIRED AGMSGD_HEALTH AGMSGD_REASON
  agmsg_daemon_read_state
  agmsg_daemon_apply_project_choice claude-code "$PROJECT_PATH"
  [ "${AGMSGD_DESIRED:-}" = on ] || return 0
  _agmsg_watch_native_delivery_active && return 0
  printf ' agmsgd is on for this project but is not delivering to this session yet (no destination registered for it, or agmsgd is not ready), so nothing will be delivered to it after this. Run /agmsg actas <name> (or restart this session) to register it, and /agmsg daemon status --all shows why if it still is not.'
}

_watch_renew_or_stop() {
  local elapsed=$((SECONDS + _WATCH_ELAPSED_BASE)) cmd desc arg
  [ "$elapsed" -ge "$WATCH_MAX_SECONDS" ] || return 0
  if _agmsg_watch_delivery_choice_is_agmsgd; then
    watch_report "stopping - this project's delivery choice is agmsgd, so this watch is not re-armed (if nothing is actually being delivered, agmsg daemon status --all shows why)"
    exit 0
  fi
  if _agmsg_watch_native_delivery_active; then
    watch_report "stopping - this seat's delivery has moved to agmsgd's native channel, so this watch is not re-armed"
    exit 0
  fi
  if [ "$_WATCH_DELIVERED" -gt 0 ] || [ -n "${AGMSG_CC_MONITOR_KEEP_ALIVE:-}" ]; then
    cmd="$(printf '%q' "$SCRIPT_DIR/watch.sh")"
    for arg in "${ORIG_ARGS[@]}"; do
      cmd="$cmd $(printf '%q' "$arg")"
    done
    desc="agmsg inbox stream"
    [ -n "$ACTIVE_NAME" ] && desc="$desc (acting as $ACTIVE_NAME)"
    watch_report "re-arm - this watch is about to reach the host's time cap; invoke the Monitor tool again with command: $cmd description: $desc persistent: true timeout_ms: 1800000"
  else
    watch_report "stopping - no messages were delivered in the last ${elapsed}s, so this watch is not re-armed (set AGMSG_CC_MONITOR_KEEP_ALIVE to keep it running)$(_agmsg_watch_agmsgd_note)"
  fi
  exit 0
}

# Checked once at startup too, not only at the renewal point above: a
# watcher launched (or relaunched by a host-side re-arm) for a seat agmsgd
# already delivers to must never run at all, rather than running until its
# first renewal (observed live, 2026-11-20: a grok-build seat's watch.sh
# stayed resident across its 10h runtime cap and every "monitors were
# killed" resume reminder, because this check used to be claude-code-only).
# Recovery if agmsgd is not actually delivering: a fresh watch.sh (from
# the normal ensure-monitor/actas flow, or the host's own "monitors were
# killed" resume reminder) re-evaluates this SAME delivery-choice check at
# its own startup and stops again just the same, AS LONG AS the choice
# stays agmsgd -- re-arming the watch never recovers this on its own
# (review, 2026-11-20). What actually recovers it: `agmsg daemon status
# --all` to see why agmsgd is not ready, then `agmsg daemon start` (or
# `agmsg delivery agmsgd` to turn agmsgd on for this install first); or,
# to stop waiting on agmsgd for this project, `agmsg delivery monitor`
# (or `turn`) to choose a different delivery explicitly.
if _agmsg_watch_delivery_choice_is_agmsgd; then
  watch_report "stopping - this project's delivery choice is agmsgd, so no watch is started (if nothing is actually being delivered, agmsg daemon status --all shows why)"
  exit 0
fi

while true; do
  # Renewal point: see _watch_renew_or_stop above.
  [ -n "$WATCH_MAX_SECONDS" ] && _watch_renew_or_stop
  # A degraded record that could not be written or removed last time: try again
  # (builtins only while nothing is pending).
  if [ -n "$_WATCH_NOTICE_DIRTY" ] && [ "$SECONDS" -ge "$_WATCH_NOTICE_RETRY_AT" ]; then
    _watch_notice_sync
  fi
  # Advance the per-cycle cache epoch as a PLAIN STATEMENT (never via $(...) —
  # see the actas-lock cache warming below for why): this is what lets
  # _agmsg_partition_load's per-team driver cache (lib/storage.sh) reuse one
  # cycle's answer across that cycle's several independent callers while
  # still forcing a fresh read at the start of THIS new one, so a team
  # migrated mid-run (internal/migrate-team-store.sh) is noticed within one
  # extra cycle instead of never (#1330 second stage).
  _AGMSG_POLL_CYCLE_EPOCH=$((_AGMSG_POLL_CYCLE_EPOCH + 1))
  # The installation changed under us (#684). _handle_install_changed execs
  # the new watch.sh in place once it can prove the generation is finished,
  # so the stream never visibly stops; its own exit paths still report on
  # STDOUT (watch_report, not watch_log -- every launcher we ship sends this
  # watcher's stderr to /dev/null) so "the monitor stopped" is what the
  # session sees, instead of a live process silently delivering nothing.
  # Not-yet-ready is handled by returning rather than exiting, so this falls
  # through to the rest of the loop body below on a cycle spent waiting --
  # delivery is not paused while an install is still in flight.
  if _install_changed; then
    _handle_install_changed
  else
    # Reaching here means this cycle saw no change at all -- the "one clean
    # cycle" that ends a run of consecutive restarts (see
    # _install_restart_count above). A no-op on a watcher that never
    # restarted. Deliberately NOT run on a cycle spent waiting for
    # completion (the `if` branch above): the change is still pending, so
    # resetting the consecutive-restart count here would let a rapid
    # restart-wait-restart cycle dodge the cap it exists to enforce.
    _install_restart_count_reset
  fi
  # Liveness guard (#67): exit promptly once the originating agent session is
  # gone. A plain pipe gives no portable way to notice a *downstream* consumer
  # that closed silently — printf '' raises no EPIPE, and macOS buffers a final
  # write into an already-dead reader — so a quiet watcher whose session died
  # would otherwise spin forever (the macOS-runner 33-min stall; #210's job
  # timeout only caps the symptom). `kill -0` on the agent pid embedded in the
  # composite instance id is portable (Git Bash falls back to tasklist; see
  # _agmsg_pid_alive). Gated on a composite id only: a bare id (degraded, no
  # resolved agent pid) keeps the prior behavior and is not liveness-gated.
  # Exit only on a POSITIVE dead (rc 1). `! agmsg_instance_alive` was true for
  # rc 2 as well, and rc 2 is "could not find out" — an unreadable `run/` made
  # every watcher on the machine decide it was dead and exit, which is the same
  # fleet-wide stop as #684's install guard by a different road. Cannot-tell is
  # not a reason to stop; the next cycle asks again. (#983)
  _sid_alive_rc=0
  agmsg_instance_alive "$SESSION_ID" || _sid_alive_rc=$?
  if agmsg_instance_is_composite "$SESSION_ID" && [ "$_sid_alive_rc" -eq 1 ]; then
    # Say which condition fired and which token it decided about (#692). The
    # guard is right; the silence is what costs. A watcher that stops here, one
    # that was killed, one that crashed early and one that was never started
    # were four indistinguishable states -- and a test watcher launched with a
    # session id that does not resolve hits this immediately, so the test then
    # runs against no watcher at all while looking exactly like one that did.
    # That happened twice in one investigation before anyone noticed.
    watch_log "session $SESSION_ID is no longer alive; stopping."
    exit 0
  fi
  # #1842 review round 2: one `stat` for every pair's idle-skip paths this
  # cycle, not one per pair -- a per-pair call scales with how many pairs a
  # broad subscription serves, which measurement showed dominates the gap
  # against a real multi-member report far more than the two sqlite3 calls
  # this feature actually set out to remove. Teams are deduped (their
  # db/db-wal paths are shared by every agent in them); a team whose path
  # cannot be resolved yet (its safety net never fired, so
  # _watch_db_path_for has nothing cached) simply contributes nothing to
  # this batch -- every pair of that team then takes the unknown-never-skip
  # fallback below, exactly as if this cycle's batch had failed outright.
  _agmsg_watch_batch_paths=()
  _agmsg_watch_batch_seen_teams=""
  while IFS=$'\t' read -r _agmsg_wbt _agmsg_wba; do
    [ -z "$_agmsg_wbt" ] && continue
    case "$_agmsg_watch_batch_seen_teams" in
      *" $_agmsg_wbt "*) continue ;;
    esac
    _agmsg_watch_batch_seen_teams="$_agmsg_watch_batch_seen_teams $_agmsg_wbt "
    _watch_db_path_for "$_agmsg_wbt" || continue
    _agmsg_watch_batch_paths+=("$_WATCH_DB_PATH")
    [ -e "${_WATCH_DB_PATH}-wal" ] && _agmsg_watch_batch_paths+=("${_WATCH_DB_PATH}-wal")
  done <<< "$PAIRS"
  if [ "${#_agmsg_watch_batch_paths[@]}" -gt 0 ]; then
    _watch_fingerprint_batch "${_agmsg_watch_batch_paths[@]}"
  else
    _AGMSG_WATCH_PATH_FP=""
  fi
  # #1842 review round 3: "now", for the idle-skip checkpoint's coarse-mtime
  # safety check -- once per CYCLE, not once per pair (that check's whole
  # tolerance is "within one second", so a value at most one cycle stale
  # cannot change its answer). Empty on failure; every caller treats that
  # the same as "unknown", which _watch_mtime_too_recent's own fallback
  # already does.
  _agmsg_watch_now_epoch="$(date +%s 2>/dev/null)" || _agmsg_watch_now_epoch=""
  while IFS=$'\t' read -r pair_team pair_agent; do
    [ -z "$pair_team" ] && continue
    # Warm both per-cycle caches as PLAIN STATEMENTS, never via $(...): a
    # command substitution forks a subshell, and a cache array populated
    # inside one is discarded the instant that subshell exits (the exact
    # hazard role-session.sh's own _agmsg_role_session_path_into documents,
    # #466). Every real consumer below (actas_lock_observe_cached,
    # _pair_unchanged_since_read's actas_lock_read_cached, and every
    # storage_* call this cycle that resolves this team's partition driver)
    # reaches its own cache through a $(...) of its own, so warming both
    # here, in this loop's own top-level (non-subshell) frame, is what makes
    # the warmth actually survive WITHIN this cycle instead of being rebuilt
    # from scratch on every single call (#1321 first stage; #1330 second
    # stage for the partition-driver cache, scoped to
    # _AGMSG_POLL_CYCLE_EPOCH rather than the process lifetime — see its own
    # comment in lib/storage.sh for why). storage_init's OWN schema check
    # is deliberately NOT cached this way: unlike the driver cache, its
    # existing callers include tests and one-shot scripts that call it
    # directly, more than once, without ever advancing the epoch -- an
    # epoch-scoped cache there could not tell that repeat apart from a
    # genuine same-cycle repeat, and would revive the #1001 regression this
    # function's own fast path exists to avoid (verified: it broke "a
    # revision mismatch runs the real init, and the stamp follows the
    # schema").
    _actas_lock_primitives_into "$pair_team" "$pair_agent"
    _agmsg_partition_load "$pair_team" >/dev/null 2>&1
    # Ownership is re-read every cycle, because it can change under a running
    # watcher and nothing else notices. The subscription set and the startup
    # lock check both happen once, above; a session that claims this role
    # afterwards moves the lock file and starts its own watcher, and this
    # process would otherwise keep polling the same pair forever.
    #
    # That is not a harmless duplicate. The read cursor is one per
    # (team, agent) and storage_watch_after excludes rows already read, so
    # whoever polls first TAKES the row and the other sees nothing. When the
    # one that takes it is this stale process, its printf succeeds -- stdout is
    # still an open pipe to a live session -- so the id is marked read and the
    # message is gone, delivered to a stream nobody is reading (#983).
    #
    # Only the lock file is read here, not the whole subscription set: losing a
    # pair is the half a running process can detect for the price of a file
    # read. Gaining one is the caller's job, at the point it creates the team.
    # ONE read, in the lock library, returning BOTH the classification and the raw
    # owner (actas_lock_observe). Reading state and owner separately left a window
    # between the two calls: a claim landing there produced a stale `free` state
    # (so the gate chose serve) paired with a FRESH owner baseline (so the guard
    # compared new-to-new and said unchanged), and the pair was served for a role
    # someone else held. Found in review; the fix belongs in the library, so every
    # caller that needs both gets them from one observation. (#983)
    # actas_lock_observe_cached: same read-and-verdict rule as
    # actas_lock_observe, only the path resolution behind it is memoized
    # per (team, agent) for the life of this process (#1321 first-stage
    # follow-up) -- see actas_lock_path_cached's comment in actas-lock.sh.
    IFS="$(printf '\t')" read -r pair_state pair_owner <<EOF
$(actas_lock_observe_cached "$pair_team" "$pair_agent" "$SESSION_ID")
EOF
    # Test seam: a two-file barrier that parks the watcher immediately AFTER the
    # lock read, so the race regression test can land a claim inside the window
    # deterministically instead of guessing a sleep wide enough to hit it. Same
    # shape as inbox.sh's AGMSG_TEST_MARK_BARRIER; no-op unless set.
    if [ -n "${AGMSG_TEST_CLAIM_BARRIER:-}" ]; then
      : > "$AGMSG_TEST_CLAIM_BARRIER.reached"
      _agmsg_claim_barrier_waited=0
      while [ ! -e "$AGMSG_TEST_CLAIM_BARRIER.release" ]; do
        sleep 0.05
        _agmsg_claim_barrier_waited=$((_agmsg_claim_barrier_waited + 1))
        # 60s cap. Deliberately much longer than the time a test waits to NOTICE
        # `.reached`: the two are a race, and if the cap is the same order as the
        # test's wait, a loaded machine releases the watcher before the test has
        # acted and the window the barrier exists to hold is simply gone. Measured
        # — four of these back to back under load never saw `.reached` at a 10s
        # cap, and each passed alone. The cap only bounds a wedged test; it costs
        # nothing in production, where the variable is unset and none of this runs.
        [ "$_agmsg_claim_barrier_waited" -ge 1200 ] && break
      done
    fi
    # actas-fatal: a watcher that exists to serve exactly this one role, and no
    # longer owns it, stops -- and says so on stderr (the only place a reason
    # survives; a watcher that ends without one is indistinguishable from a
    # crash). This is decided here, before the gate, because it EXITS rather than
    # skips; the gate only decides serve-vs-skip for a watcher that keeps running.
    if [ -n "$ACTIVE_NAME" ]; then
      case "$pair_state" in
        other:*)
          watch_log "${pair_team}/${pair_agent} is now held by session ${pair_state#other:}."
          watch_log "this watcher no longer owns that role and is stopping."
          watch_log "messages for it stay unread and reach the session that claimed it."
          exit 0
          ;;
      esac
    fi
    # Serve-or-skip, with the stuck-tracker drop tied to the skip (see _pair_gate
    # in lib/watch-stuck-map.sh). held/nostore -> skip and the count is already
    # forgotten; serve -> proceed. The transition logging stays here, keyed on the
    # verdict, so it is announced once per transition, not once per cycle.
    _pair_gate "$pair_team" "$pair_agent" "$pair_state"
    case "$PAIR_VERDICT" in
      held:*)
        # Broad subscription: this watcher serves other roles too, so skip the
        # pair rather than ending the process -- exiting here would take down a
        # whole session's delivery because one of its roles moved elsewhere.
        # Skipped FOR AS LONG AS someone else holds it: when the holder goes away
        # the lock reads free again and this watcher takes the pair back (a stale
        # lock is free, the startup filter's rule). Announced on each transition,
        # not each cycle, and not only the first time (a second departure must
        # still be visible).
        if ! _held_elsewhere_has "${pair_team}/${pair_agent}"; then
          HELD_ELSEWHERE="${HELD_ELSEWHERE:+$HELD_ELSEWHERE
}${pair_team}/${pair_agent}"
          echo "agmsg watch: ${pair_team}/${pair_agent} was claimed by session ${PAIR_VERDICT#held:}; not serving it while they hold it." >&2
        fi
        _watch_pair_not_observed "$pair_team:$pair_agent"
        continue
        ;;
      unverified:*)
        # We could not establish who holds this pair. Neither serve nor stop:
        # skip it this cycle and say why on the channel that survives (#691) —
        # the next poll asks again and nothing is lost. Decided in _pair_gate
        # rather than before it, so there is ONE place that turns a state into a
        # verdict; a second decision here would be the arm that never runs.
        watch_report "${pair_team}/${pair_agent}: ${PAIR_VERDICT#unverified:} — skipping this pair this cycle; it will be retried."
        continue
        ;;
      nostore)
        # Per team: with a store per team, "one team has no store yet" is a
        # normal state, and a single check outside this loop would silence
        # delivery for every OTHER team as well. Said once per pair per process
        # (#692) -- a line every poll interval would bury the log it exists to
        # make readable.
        case " $NO_STORE_REPORTED " in
          *" $pair_team:$pair_agent "*) ;;
          *) NO_STORE_REPORTED="$NO_STORE_REPORTED $pair_team:$pair_agent"
             watch_log "${pair_team}/${pair_agent}: no store yet; skipping this pair until one exists." ;;
        esac
        _watch_pair_not_observed "$pair_team:$pair_agent"
        continue
        ;;
    esac
    # serve: free or ours, store present. If we had stepped aside for it, say we
    # are taking it back -- otherwise the log shows a role leaving and never
    # returning, which reads as a permanent drop.
    if _held_elsewhere_has "${pair_team}/${pair_agent}"; then
      HELD_ELSEWHERE="$(_held_elsewhere_without "${pair_team}/${pair_agent}")"
      echo "agmsg watch: ${pair_team}/${pair_agent} is unheld again; serving it here." >&2
    fi
    # #1842: skip the real store read entirely when THIS PAIR's own fresh
    # fingerprint still matches the one its last clean read armed. A failed
    # path resolution, an empty fingerprint, or no armed entry yet all fall
    # through to the real check below (unknown -> never skip, favor
    # running) -- the skip only ever fires on a definite, observed
    # "unchanged". $_WATCH_FP_BEFORE is computed unconditionally (one `stat`
    # call) because it is also this cycle's pre-read snapshot if a real
    # check does end up running.
    _agmsg_pair_key="$pair_team:$pair_agent"
    _agmsg_watch_force=0
    if _watch_safety_due "$_agmsg_pair_key"; then
      _agmsg_watch_force=1
      _watch_db_path_forget "$pair_team"
    fi
    _WATCH_FP_BEFORE=""
    _agmsg_fp_before_db_mtime=""
    _agmsg_fp_before_wal_mtime=""
    if _watch_db_path_for "$pair_team" && _watch_pair_fingerprint "$_WATCH_DB_PATH" "${_WATCH_DB_PATH}-wal"; then
      _WATCH_FP_BEFORE="$_WATCH_FP"
      _agmsg_fp_before_db_mtime="$_WATCH_FP_DB_MTIME"
      _agmsg_fp_before_wal_mtime="$_WATCH_FP_WAL_MTIME"
    fi
    if [ "$_agmsg_watch_force" -eq 0 ] \
       && [ -n "$_WATCH_FP_BEFORE" ] \
       && _watch_armed_fp_get "$_agmsg_pair_key" \
       && [ "$_WATCH_FP_BEFORE" = "$_WATCH_ARMED_FP" ]; then
      continue
    fi
    # Read this pair's delivery state -- its read frontier, then the messages
    # past it -- and KEEP THE STATUS separate from the output. A failed read must
    # not collapse to "" and fall into the caught-up arm below: that arm drops the
    # tracker and continues in silence, which is the exact outage #1045 exists to
    # catch, one level earlier. The stuck guard cannot see this one -- a failed
    # scan returns no message_sent row to count, so the pair looks caught up
    # forever. So on a failed observation, say why on stdout (a plain
    # "agmsg watch:" line, not the delivery shape), once, and retry next cycle:
    # visible, never silent continuation, and the watcher stays up. This is the same failure-is-not-empty
    # collapse the cursor-only fix above closed, at the read itself.
    #
    # The two OTHER reads in this cycle that also fall back to empty are the
    # DIFFERENT case the stuck guard already covers, so they are left as-is: the
    # mktemp and the ':memory:' delivery query (below) can fail to "", but OUT
    # still holds the message_sent rows, so a frozen cursor climbs to the
    # threshold and fires. actas_lock_state's fall back to "free" (above) is a
    # deliberate fail-open (a stale/unreadable lock is free, #595), not this
    # class. Reverting either read here to `|| true` reopens the silent hole --
    # a mutation test asserts it.
    if READ_CURSOR="$(storage_read_cursor_get "$pair_team" "$pair_agent" 2>/dev/null)" \
       && OUT="$(storage_watch_after "$READ_CURSOR" "$pair_team:$pair_agent" 2>/dev/null)"; then
      [ -n "$READ_CURSOR" ] || READ_CURSOR=0
    else
      # Not "no messages", and not the end of the watcher either: whether mail is
      # waiting is unknown, so say so once and ask again next cycle. The store
      # that failed to read (busy, locked, briefly unreachable) usually comes
      # back; ending the process would leave the session deaf until someone
      # noticed (#1045/#777).
      if ! _flag_has "$READ_FAILING" "$pair_team:$pair_agent"; then
        READ_FAILING="$(_flag_add "$READ_FAILING" "$pair_team:$pair_agent")"
        watch_report "cannot read delivery state for $pair_team:$pair_agent — the store read failed, so whether messages are waiting is unknown. This watcher stays up and tries again every cycle; it will say when the read works again. If it keeps failing, restart this session (or run /$(basename "$SKILL_DIR") actas <name>) (#1045/#777)."
        _watch_notice_sync
      fi
      continue
    fi
    if _flag_has "$READ_FAILING" "$pair_team:$pair_agent"; then
      READ_FAILING="$(_flag_without "$READ_FAILING" "$pair_team:$pair_agent")"
      watch_report "delivery state for $pair_team:$pair_agent can be read again; delivery continues."
      _watch_notice_sync
    fi
    # #1842: a real check just ran for this pair -- reset ITS OWN safety-net
    # clock (never the whole team's, see the review note above the maps).
    # Whether this cycle's checkpoint ARMS is decided below, once the read's
    # own outcome (nothing pending vs. something still waiting) is known.
    _watch_safety_mark "$_agmsg_pair_key"
    # fix 2 (#1045): update this pair's stuck-cursor tracker (see the block comment
    # before the loop). "Pending" here means real undelivered MESSAGE rows -- not a
    # non-empty OUT. storage_watch_after also emits a trailing "cursor" high-water
    # line, and that line is present for a CAUGHT-UP pair too, because the team's
    # sequence advances whenever ANY pair in the team receives a message. Keying the
    # tracker on [ -n "$OUT" ] would therefore treat every idle pair as perpetually
    # pending, and on any cycle its cursor could not advance (e.g. a delivery stall
    # that is not this pair's fault) the count would climb and fire the guard on a
    # perfectly healthy watcher. So track a pair only while a message_sent row is
    # actually waiting for it; a glob avoids forking grep in the poll loop. When
    # READ_CURSOR is UNCHANGED from the previous cycle delivery did not advance it --
    # count that; at the threshold say why on stdout (once) and keep retrying. With no message row
    # waiting the pair is caught up, so drop its tracker and a future backlog starts
    # a fresh count.
    #
    # _agmsg_has_new_message, set here alongside the stuck-tracker's own read
    # of the same fact, gates the formatting pass below (#1321 first-stage
    # follow-up: watch.sh process-count reduction) -- one case statement,
    # reused, rather than testing the same glob against $OUT twice.
    _agmsg_has_new_message=0
    case "$OUT" in
      *'"type":"message_sent"'*)
        _agmsg_has_new_message=1
        # #1842: something is pending for this pair this cycle -- never arm
        # on that, whatever happens to the store's bytes (review: arming on
        # a cycle with an unread backlog, or one that is about to hit the
        # STUCK exit below, would make the NEXT cycle skip re-trying a
        # delivery that has not actually succeeded).
        _watch_armed_fp_drop "$_agmsg_pair_key"
        IFS=$'\x1f' read -r _agmsg_prev_c _agmsg_prev_n <<< "$(_stuck_get "$_agmsg_pair_key")"
        [ -n "$_agmsg_prev_n" ] || _agmsg_prev_n=0
        if [ "$_agmsg_prev_c" = "$READ_CURSOR" ]; then
          _agmsg_n=$((_agmsg_prev_n + 1))
        else
          _agmsg_n=1
        fi
        if [ "$_agmsg_n" -ge "$STUCK_THRESHOLD" ] && ! _flag_has "$STUCK_REPORTED" "$_agmsg_pair_key"; then
          # Said once per episode, then the watcher keeps trying: ending it would
          # leave the session deaf, and the same batch is simply retried next cycle.
          _agmsg_bytes="$(printf '%s' "$OUT" | wc -c | tr -d ' ')"
          STUCK_REPORTED="$(_flag_add "$STUCK_REPORTED" "$_agmsg_pair_key")"
          watch_report "delivery for $_agmsg_pair_key is STUCK — its read cursor ($READ_CURSOR) has not advanced for $_agmsg_n poll cycles while $_agmsg_bytes bytes of messages wait behind it, so nothing is being delivered and nothing is being marked read. This watcher stays up and retries every cycle; it will say when delivery resumes. If it recurs, the pending batch may be hitting a system limit; restart this session (or run /$(basename "$SKILL_DIR") actas <name>) if it does not clear (#1045/#777)."
          _watch_notice_sync
        fi
        _stuck_set "$_agmsg_pair_key" "$READ_CURSOR" "$_agmsg_n"
        ;;
      *)
        _stuck_drop "$_agmsg_pair_key"
        # #1842: nothing was pending for this pair this cycle -- arm with
        # the fingerprint taken BEFORE this read (see the maps' own comment
        # for why pre-read, not post-read), so a write landing anywhere from
        # that moment on, including mid-read, is caught by a later cycle's
        # fresh comparison rather than silently folded into "unchanged".
        #
        # Unless subsecond precision has never actually been confirmed on
        # this filesystem/stat combination (review round 2): a same-second,
        # same-size overwrite is then indistinguishable from no write at
        # all, so arming on an mtime that reads as "now" would risk hiding
        # exactly that write for up to the 60s safety net. Refuse to arm in
        # that narrow case instead -- the pair simply tries again next
        # cycle, same as any other "unknown" outcome.
        if [ -n "$_WATCH_FP_BEFORE" ] \
           && ! _watch_fp_unsafe_to_arm "$_agmsg_watch_now_epoch" "$_agmsg_fp_before_db_mtime" "$_agmsg_fp_before_wal_mtime"; then
          _watch_armed_fp_set "$_agmsg_pair_key" "$_WATCH_FP_BEFORE"
        else
          _watch_armed_fp_drop "$_agmsg_pair_key"
        fi
        ;;
    esac
    # Delivery resumed (the cursor moved, or the batch is gone): close the episode.
    if _flag_has "$STUCK_REPORTED" "$_agmsg_pair_key" \
       && { [ "$_agmsg_has_new_message" -eq 0 ] || [ "${_agmsg_n:-0}" -lt "$STUCK_THRESHOLD" ]; }; then
      STUCK_REPORTED="$(_flag_without "$STUCK_REPORTED" "$_agmsg_pair_key")"
      watch_report "delivery for $_agmsg_pair_key resumed."
      _watch_notice_sync
    fi
    if [ "$_agmsg_has_new_message" -eq 1 ]; then
    # The quote is held in a variable, never written as \' in the pattern: bash 3.2
    # (macOS /bin/bash) keeps the backslash of a \' REPLACEMENT, so the inline form
    # doubles a quote into \'\' there while producing '' on bash 4+. Same shape as
    # _sqlite_sync_lit_into in sqlite-sync.sh, which documents the same hazard.
    _AGMSG_SQ="'"
    _arr="[$(printf '%s' "$OUT" | LC_ALL=C paste -sd, -)]"
    # #777/#1045: this pair's undelivered backlog grows independently of
    # anything this loop bounds, so interpolating it into ONE argv element
    # eventually exceeds the OS's per-argument ceiling (Linux
    # MAX_ARG_STRLEN=131,072 bytes; smaller still on Windows/macOS) and
    # `agmsg_sqlite` fails with "Argument list too long" -- every single
    # poll, since a single long body can carry it past the ceiling on its
    # own too, and because the failure below was already swallowed by
    # `|| true` and the read cursor is only advanced from
    # FINAL_CURSOR/DELIVERED_IDS further down, a silently empty ROWS here
    # left the cursor stuck forever, repeating the same failure on every
    # future poll -- a silent, self-locking outage. Pass the statement on
    # stdin instead, mirroring drivers/storage/sqlite-sync.sh:1301
    # (`_sqlite_data_stdin`, #882) and history.sh/inbox.sh: printf is a bash
    # builtin, so writing a large value to a temp file never execs and can
    # hit neither that ceiling nor argv's at all.
    #
    # No trap here: this script installs `trap cleanup EXIT` and
    # `trap 'exit 0' INT TERM HUP` once, near the top (bash traps do not
    # stack -- the last one set wins), and this runs inside that same
    # process's long-lived polling loop, once per pair per interval. Adding a
    # loop-local trap here would silently replace those for the rest of the
    # process's life. The temp file is removed explicitly on every path
    # instead; the one path that leaks it (a signal landing between mktemp
    # and the following rm) is caught by the pre-existing INT/TERM/HUP
    # handler tearing down the whole process. The stuck-cursor guard below is
    # a separate backstop, for any OTHER cause that leaves the cursor stuck.
    _agmsg_watch_sql="$(mktemp "${TMPDIR:-/tmp}/agmsg-watch-rows.XXXXXX" 2>/dev/null || true)"
    if [ -n "$_agmsg_watch_sql" ]; then
      {
        printf "%s\n" "SELECT COALESCE(json_extract(value,'\$.type'),'') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.id'),'') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.at'),'') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.team'),'') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.from'),'') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.to'),'') || char(31) ||"
        printf "%s\n" "       replace(replace(replace(COALESCE(${_AGMSG_SQL_BODY_DISPLAY},''), char(13), ''), char(10), '\\n'), char(9), '\t') || char(31) ||"
        printf "%s\n" "       COALESCE(json_extract(value,'\$.cursor'),'')"
        printf "FROM json_each('"
        printf '%s' "${_arr//$_AGMSG_SQ/$_AGMSG_SQ$_AGMSG_SQ}"
        printf "');\n"
      } > "$_agmsg_watch_sql"
      ROWS="$(agmsg_sqlite ':memory:' < "$_agmsg_watch_sql" 2>/dev/null || true)"
      rm -f "$_agmsg_watch_sql"
    else
      ROWS=""
    fi

    # Deliver (#983): re-verify at the act, like the two below. Checked ONCE here
    # rather than per row, and that is a deliberate trade rather than an oversight:
    # the loop's harm is a stranger's message appearing on this session's stdout,
    # which is visible and leaves the row unread — recoverable, unlike consuming it
    # or folding on it. A lock read per row would buy a narrower window at a file
    # read per message; the two acts whose damage is permanent get their own check
    # immediately before them.
    _pair_verdict=0
    _pair_unchanged_since_read "$pair_team" "$pair_agent" "$pair_owner" || _pair_verdict=$?
    if [ "$_pair_verdict" -ne 0 ]; then
      _report_pair_refusal "$_pair_verdict" "$pair_team" "$pair_agent" "delivery"
      continue
    fi
    FINAL_CURSOR=""
    DELIVERED_IDS=()
    DESPAWN_TARGET=""
    while IFS=$'\x1f' read -r kind id ts team from to body cursor; do
      [ -z "$kind" ] && continue
      if [ "$kind" = "cursor" ]; then
        FINAL_CURSOR="$cursor"
        continue
      fi
      [ "$kind" = "message_sent" ] || continue
      [ -z "$id" ] && continue
      # Control message: a leader's `despawn` sends `ctrl:despawn` to this
      # role. Tear ourselves down rather than printing it — drop the role
      # (releases the lock + registration) then close our own tmux pane,
      # which also ends the agent CLI sharing it. Deterministic teardown, no
      # dependence on the agent LLM noticing the message. See #109.
      if [ "$body" = "ctrl:despawn" ]; then
        DELIVERED_IDS+=("$id")
        # Only an EXCLUSIVE watcher dedicated to exactly this role tears
        # itself down. A broad-subscription watcher (e.g. a leader whose
        # default watcher subscribes to every project role, including the
        # despawn target) must NOT act on it — its $TMUX_PANE is the leader's
        # own pane, so killing it would take down the leader's session. The
        # spawned member's watcher runs in actas mode (ACTIVE_NAME=$to) in its
        # own pane; that's the one meant to respond. A broad watcher `continue`s
        # and consumes the control row without acting. An exclusive target
        # consumes the complete scanned batch before teardown.
        if [ -z "$ACTIVE_NAME" ] || [ "$to" != "$ACTIVE_NAME" ]; then
          continue
        fi
        DESPAWN_TARGET="$to"
        continue
      fi
      if ! printf '%s | %s | %s → %s | %s\n' "$ts" "$team" "$from" "$to" "$body"; then
        cleanup
        exit 0
      fi
      _WATCH_DELIVERED=$((_WATCH_DELIVERED + 1))
      DELIVERED_IDS+=("$id")
    done <<< "$ROWS"
    # Second test seam, parked BETWEEN delivery and consume. One barrier cannot
    # reach the consume guard: the deliver check runs first and `continue`s, so a
    # claim landing before delivery never gets as far as the consume. That is not
    # the consume guard being dead — it covers a claim landing DURING the delivery
    # loop, a narrower window the first seam cannot express — but it does mean the
    # guard needs its own seam to be provable. Measured: with only the first
    # barrier, deleting the consume guard left every test green.
    if [ -n "${AGMSG_TEST_CONSUME_BARRIER:-}" ]; then
      : > "$AGMSG_TEST_CONSUME_BARRIER.reached"
      _agmsg_consume_barrier_waited=0
      while [ ! -e "$AGMSG_TEST_CONSUME_BARRIER.release" ]; do
        sleep 0.05
        _agmsg_consume_barrier_waited=$((_agmsg_consume_barrier_waited + 1))
        [ "$_agmsg_consume_barrier_waited" -ge 1200 ] && break   # 60s, see above
      done
    fi
    if [ -n "$FINAL_CURSOR" ]; then
      # Consume (#983): the permanent one. Advancing the read frontier removes
      # these rows from the RIGHTFUL owner's unread set for good — there is no
      # "unread again". So the pair is re-verified immediately before it, and a
      # pair that changed hands is left entirely alone: no consume, no cursor
      # advance, so the session that now owns it still sees everything.
      _pair_verdict=0
      _pair_unchanged_since_read "$pair_team" "$pair_agent" "$pair_owner" || _pair_verdict=$?
      if [ "$_pair_verdict" -ne 0 ]; then
        _report_pair_refusal "$_pair_verdict" "$pair_team" "$pair_agent" "marking them read"
        continue
      fi
      # Bash 3 with `set -u` treats an empty array expansion as unbound. A
      # cursor-only page is valid, so advance it without optional IDs in that
      # case (and preserve exact delivered IDs when there are any).
      if [ "${#DELIVERED_IDS[@]}" -gt 0 ]; then
        storage_read_cursor_consume "$pair_team" "$pair_agent" "$FINAL_CURSOR" \
          "${DELIVERED_IDS[@]}" >/dev/null 2>&1 || true
      else
        storage_read_cursor_consume "$pair_team" "$pair_agent" "$FINAL_CURSOR" \
          >/dev/null 2>&1 || true
      fi
    fi
    # Third test seam, parked between consume and the fold. Seams follow GUARDS,
    # not acts: a guard for act N is only exercised by a scenario that passes
    # N-1's guard and stops at N's, so the interference has to land BETWEEN them.
    # Measured, twice: with one seam the consume guard never ran; with two, the
    # fold guard never ran either — the deliver guard `continue`s first, so a
    # claim landing before delivery reaches neither. Deleting the fold guard left
    # its own test green.
    if [ -n "${AGMSG_TEST_FOLD_BARRIER:-}" ]; then
      : > "$AGMSG_TEST_FOLD_BARRIER.reached"
      _agmsg_fold_barrier_waited=0
      while [ ! -e "$AGMSG_TEST_FOLD_BARRIER.release" ]; do
        sleep 0.05
        _agmsg_fold_barrier_waited=$((_agmsg_fold_barrier_waited + 1))
        [ "$_agmsg_fold_barrier_waited" -ge 1200 ] && break   # 60s, see above
      done
    fi
    if [ -n "$DESPAWN_TARGET" ]; then
      # The hardest act to undo, so it is verified last-moment (#983). A
      # `ctrl:despawn` is sent at exactly the moment a role changes hands, which
      # is precisely when the state read at the top of this turn is most likely to
      # be stale — folding on a stranger's instruction would drop OUR role and
      # close OUR pane. Say why on stderr and keep running: the pair is simply not
      # ours any more, which the gate will act on next turn.
      _pair_verdict=0
      _pair_unchanged_since_read "$pair_team" "$pair_agent" "$pair_owner" || _pair_verdict=$?
      if [ "$_pair_verdict" -ne 0 ]; then
        _report_pair_refusal "$_pair_verdict" "$pair_team" "$pair_agent" "its ctrl:despawn"
        DESPAWN_TARGET=""
        continue
      fi
      "$SCRIPT_DIR/reset.sh" "$PROJECT_PATH" "$AGENT_TYPE" "$DESPAWN_TARGET" "$SESSION_ID" >/dev/null 2>&1 || true
      # The status is used, not discarded: 1 means a pane of ours is still open.
      # Nothing here deletes the placement record — that is what `--force` works
      # from, and the caller now reads its presence rather than assuming.
      _close_rc=0
      close_own_placement "$pair_team" "$DESPAWN_TARGET" || _close_rc=$?
      if [ "$_close_rc" -eq 1 ]; then
        exit "$_AGMSG_EXIT_TEARDOWN_INCOMPLETE"
      fi
      exit 0
    fi
    elif [ -n "$OUT" ]; then
      # No new message for THIS pair, but storage_watch_after's trailing
      # "cursor" line (present on every call, caught-up pair or not, because
      # the team's sequence advances whenever ANY pair receives a message)
      # moved. Advance our own frontier to it without the mktemp + `sqlite3
      # :memory:` json_each/json_extract pass above: that pass exists to turn
      # message ROWS into shell-safe delimited text (escaping newlines in a
      # body, etc.), and a cursor-only page carries no message body needing
      # that treatment -- so paying for it here forked sqlite3+mktemp on
      # EVERY poll cycle a pair was simply idle, which is most of them
      # (#1321 first-stage follow-up: watch.sh process-count reduction).
      #
      # The cursor line's own shape is controlled (storage_watch_after's own
      # `json_object('type','cursor','cursor', CAST(... AS TEXT))`, always
      # emitted last in the batch), so parameter-expansion pattern removal in
      # pure bash is exactly equivalent to the sqlite3 json_extract this
      # replaces for this one field, with no forks at all.
      _agmsg_cursor_line="${OUT##*$'\n'}"
      FINAL_CURSOR=""
      case "$_agmsg_cursor_line" in
        *'"cursor":"'*)
          FINAL_CURSOR="${_agmsg_cursor_line#*'"cursor":"'}"
          FINAL_CURSOR="${FINAL_CURSOR%%'"'*}"
          ;;
      esac
      # With no delivered IDs and an unchanged frontier, consume would only
      # take a write transaction to store MAX(position, position). Re-read the
      # frontier next cycle as usual; only a changed cursor needs consuming.
      if [ -n "$FINAL_CURSOR" ] && [ "$FINAL_CURSOR" != "$READ_CURSOR" ]; then
        # Consume (#983): the same re-verification the heavy path above does
        # immediately before advancing the read frontier — a pair that
        # changed hands is left entirely alone, cursor included, so the
        # session that now owns it still sees everything from where it was.
        _pair_verdict=0
        _pair_unchanged_since_read "$pair_team" "$pair_agent" "$pair_owner" || _pair_verdict=$?
        if [ "$_pair_verdict" -ne 0 ]; then
          _report_pair_refusal "$_pair_verdict" "$pair_team" "$pair_agent" "marking them read"
        else
          storage_read_cursor_consume "$pair_team" "$pair_agent" "$FINAL_CURSOR" >/dev/null 2>&1 || true
        fi
      fi
    fi
  done <<< "$PAIRS"

  # Run sleep in the background and `wait` for it so signal traps fire
  # immediately. Bash defers traps while a foreground builtin like `sleep`
  # is blocking, which would otherwise delay shutdown by up to $INTERVAL.
  sleep "$INTERVAL" 3>&- 4>&- &
  wait $! 2>/dev/null
done
