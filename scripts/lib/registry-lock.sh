#!/usr/bin/env bash
# Per-team advisory lock for the team registry (teams/<team>/config.json).
#
# Every registry writer (join / leave / reset / rename / rename-team) does a
# read-modify-write: it reads the whole config, computes a new version, and
# overwrites the file. Run concurrently against the same team these races lost
# updates — two joins both read the old config, and whichever writes last clobbers
# the other's agent, so a registration silently disappears even though both
# commands exit 0 (#141).
#
# The fix serializes each team's read-modify-write behind a lock. A directory is
# the lock namespace; a shell noclobber owner marker provides exclusion, so it works
# on macOS (where flock(1) is absent) under bash 3.2, and on Windows Git Bash.
# This is the same idiom the jsonl storage driver uses. The lock is per-team
# (teams/<team>/.config.lock), so operations on different teams never serialize
# against each other.
#
# A process may hold more than one team lock at a time (rename-team locks both the
# source and the target team), so the held locks are tracked as a set and all are
# released together by agmsg_lock_release / the cleanup trap.
#
# Callers pair the lock with a write through agmsg_write_atomic so an unlocked
# reader (whoami / identities / inbox read config.json without the lock) never
# observes a half-written file.

# Newline-separated set of lock dirs this process currently holds.
AGMSG_HELD_LOCKS="${AGMSG_HELD_LOCKS:-}"

# mkdir(1) can report success for a racing EEXIST (uutils 0.10.0).
# The directory remains the namespace; only the noclobber marker creator owns it.
_agmsg_dir_take() {
  mkdir "$1" || return $?
  # The marker carries the owner's record and is read back (see
  # _agmsg_lock_claim_owner): ownership is what the marker says, not the mkdir.
  _agmsg_lock_claim_owner "$1" "${2:-}" "${3:-}"
}

# Call only after ownership (or a positively dead holder) is established.
# Moving the marker aside also works on the minimal PATH without rm. If another
# delayed contender takes the marker while rmdir runs, ownership has transferred:
# never restore the old holder over that successor. Otherwise restore our marker
# on failure so the caller can roll its holder record back safely.
_agmsg_dir_drop() {
  local dir="$1" staged="$1.owner.releasing.$$.${RANDOM:-0}" rc=0
  if [ ! -e "$dir/.owner" ]; then
    rmdir "$dir"
    return $?
  fi
  mv "$dir/.owner" "$staged" || return $?
  rmdir "$dir" || rc=$?
  if [ "$rc" -ne 0 ]; then
    if ! ( umask 077; set -C; : > "$dir/.owner" ) 2>/dev/null; then
      # The namespace may have disappeared or changed hands since rmdir.
      # Without reacquiring the marker we have no authority to restore a holder.
      rc=0
    fi
  fi
  if command -v rm >/dev/null 2>&1; then rm -f "$staged" 2>/dev/null || :; fi
  return "$rc"
}

# agmsg_lock_acquire <team_dir>
# Acquire <team_dir>'s lock. <team_dir> (teams/<team>) must already exist — the
# caller creates it for a brand-new/target team before locking, so this never
# resurrects a team dir that a concurrent leave/reset just removed. Spins with a
# short sleep until AGMSG_LOCK_SECONDS elapse (default 10), then fails non-zero
# so the caller can abort rather than silently skip the team.
#
# BUDGETED IN TIME, NOT ITERATIONS (#779). The old budget was 1000 attempts and
# the comment beside it read "= ~10s", which is arithmetic that holds only where
# an mkdir and a sleep are free. Measured on macOS: 100 attempts take 3 seconds,
# not 1 — already three times the stated figure, before Windows, where the
# report that raised this saw minutes. A wait announced in seconds has to be
# counted in seconds, or the number in the message is not about the wait.
#
# AGMSG_LOCK_TRIES still caps the attempt count and still defaults to 1000. It
# is set by four tests to make them fail fast and by nothing in production, so
# it stays as a ceiling — whichever bound is reached first ends the wait, and
# each one names itself when it does.
# Who owns the directory and what this process is, for a failure that is about
# neither the team nor the lock. `ls -ld` and `id` rather than stat(1), whose
# flags differ between BSD and GNU, and both are already required here.
_agmsg_lock_describe_dir() {
  local dir="$1"
  echo "agmsg:   $(ls -ld "$dir" 2>/dev/null || printf '%s (cannot stat)' "$dir")" >&2
  echo "agmsg:   running as: $(id 2>/dev/null || echo 'unknown')" >&2
}

# LIVENESS, from the library that already answers this question (#865).
#
# `kill -0` on its own reads EPERM as dead, which in a sandbox turns "cannot
# signal" into "not running" — and here that would break a lock somebody is
# holding. `_agmsg_pid_alive_local` treats EPERM as alive, a zombie as gone, and
# cross-checks with `ps`. Sourced rather than reimplemented.
#
# LOADED ON FIRST USE, and located with builtins only. This file is sourced on
# PATHs that carry almost nothing (`join` is required to work on one, and a test
# runs a write with `rm` and `dirname` missing), so loading it must not need an
# external command, and the uncontended path -- which never asks who holds a
# lock -- must not pay for a library it does not use. Where this file lives is
# worked out here, at load, because a relative path is only good until the
# caller changes directory.
_AGMSG_LOCK_SELF="${BASH_SOURCE[0]:-$0}"
case "$_AGMSG_LOCK_SELF" in
  */*) _AGMSG_LOCK_SELF_DIR="$(cd "${_AGMSG_LOCK_SELF%/*}" 2>/dev/null && pwd)" || _AGMSG_LOCK_SELF_DIR="" ;;
  *) _AGMSG_LOCK_SELF_DIR="$(pwd)" ;;
esac

# Returns 0 when the liveness helpers are available, 1 when they could not be
# loaded -- and then nothing here can ask whether a holder is running, which is
# "cannot tell", never "dead".
_agmsg_lock_load_liveness() {
  if declare -f _agmsg_pid_alive_local >/dev/null 2>&1; then return 0; fi
  [ -n "$_AGMSG_LOCK_SELF_DIR" ] && [ -f "$_AGMSG_LOCK_SELF_DIR/instance-id.sh" ] || return 1
  # shellcheck source=instance-id.sh
  source "$_AGMSG_LOCK_SELF_DIR/instance-id.sh" 2>/dev/null || return 1
  declare -f _agmsg_pid_alive_local >/dev/null 2>&1
}

# Was this holder record written on THIS machine?
#
# The store can be shared (a second machine pointed at the first one's, which is
# how the ownership message below came to exist), and a pid is a number in ONE
# machine's table. A record from another machine whose number is not running
# HERE says nothing about whether it is running THERE, so it is never judged.
# The two spellings are what the two writers use: bash's HOSTNAME, and uname -n
# (which is what the Node side's os.hostname() reports). A record that names no
# host is not judged either.
_agmsg_lock_same_host() {
  local recorded="$1"
  [ -n "$recorded" ] || return 1
  [ "$recorded" = "${HOSTNAME:-}" ] && return 0
  [ "$recorded" = "$(uname -n 2>/dev/null)" ] && return 0
  return 1
}

# Is this lock's recorded holder gone?
#
# TRUE ONLY WHEN THERE IS SOMETHING TO ASK ABOUT, AND IT CAN BE ASKED HERE. No
# holder file, one with no pid, or one written on another machine answers "no"
# -- not because such a lock is healthy, but because nothing here can tell a lock
# written by an older version of this file from one created microseconds ago
# whose owner has not written its record yet, or say whether a process on
# another machine is running. Breaking on "I cannot tell" would take a live lock
# away, which is worse than the leak. A lock with no holder file is left to the
# operator: the timeout below says how, and `doctor.sh` lists such locks.
#
# THE PID HAS TO BE A USABLE NUMBER BEFORE IT IS ASKED ABOUT.
# `_agmsg_pid_alive_local` answers "not running" for a value it never put to the
# process table at all (empty, zero, non-numeric, past the POSIX ceiling), so a
# damaged record would read as a dead holder. Such a record is "cannot tell".
#
# The copy a killed release leaves behind (`<lock>.holder.releasing.<pid>`) is
# deliberately NOT a record. Nothing ties it to the directory that is there now:
# a release that finished normally can leave one too, and a new owner who
# stopped right after its mkdir would then be judged by the previous owner's
# pid. Such a lock is handled like one with no holder file.
#
# A recycled pid reads as ALIVE here, and that is the safe direction: this
# process waits and reports contention instead of breaking a lock whose number
# now belongs to a stranger. Fencing the number with a start time is the third
# piece of #865 and is not in this change.
_agmsg_lock_holder_gone() {
  local lock="$1" pid host
  [ -f "$lock.holder" ] || return 1
  _agmsg_lock_load_liveness || return 1
  pid="$(sed -n 's/^pid //p' "$lock.holder" 2>/dev/null | head -1)"
  host="$(sed -n 's/^host //p' "$lock.holder" 2>/dev/null | head -1)"
  _agmsg_pid_valid "$pid" 2147483647 || return 1
  _agmsg_lock_same_host "$host" || return 1
  _agmsg_pid_alive_local "$pid" && return 1
  return 0
}

# Break a lock whose recorded holder is gone.
#
# CLAIM FIRST, JUDGE SECOND, and the order is the whole correctness argument.
#
# The first version read the holder, decided it was dead, and then renamed
# whatever was at that path. Review took it apart: between the two, a different
# breaker can claim the old holder and remove the directory, a new owner can
# take the same path and write a LIVE holder — and the rename then succeeds
# against the new file, because the path is the same. The `rmdir` after it
# removes the new owner's lock. "If the lock changed hands the rename fails" was
# not true of a path.
#
# Renaming first makes the claim the thing that is judged: whatever record is
# claimed is the one that gets asked about, so a new owner's live record is
# found alive and put back. Two processes cannot both claim: `mv` of a given
# file succeeds for exactly one of them. And once the holder is claimed, nobody
# else can legitimately break this lock (the file they would have to claim is
# gone) and no new owner can appear (the directory is still there, so `mkdir`
# still fails) — so the directory removed below is necessarily the one the
# claimed holder belonged to.
#
# A claim that turns out to be alive is put back. That costs a rename on a live
# lock, which is why the caller checks `_agmsg_lock_holder_gone` first: the
# cheap read filters the common case, and this is the judgement that counts.
_agmsg_lock_break_dead() {
  local lock="$1" claimed="$1.dead.$$.${RANDOM:-0}" pid host
  _agmsg_lock_load_liveness || return 1
  mv "$lock.holder" "$claimed" 2>/dev/null || return 1
  pid="$(sed -n 's/^pid //p' "$claimed" 2>/dev/null | head -1)"
  host="$(sed -n 's/^host //p' "$claimed" 2>/dev/null | head -1)"
  if ! _agmsg_pid_valid "$pid" 2147483647 || ! _agmsg_lock_same_host "$host" || _agmsg_pid_alive_local "$pid"; then
    # Alive, or nothing here can say otherwise. Put it back — the next reader
    # must still find out who the lock says is holding it.
    mv "$claimed" "$lock.holder" 2>/dev/null || true
    return 1
  fi
  if ! _agmsg_dir_drop "$lock" 2>/dev/null; then
    # Not taking it after all, so the record goes back where it was.
    mv "$claimed" "$lock.holder" 2>/dev/null || true
    return 1
  fi
  # `rm` is not on every allow-listed PATH that takes this lock — the same
  # reason the holder lives beside the directory rather than inside it.
  if command -v rm >/dev/null 2>&1; then
    rm -f "$claimed" 2>/dev/null || true
  fi
  return 0
}

# A lock whose release was interrupted: the owner moved its record aside
# (`<lock>.holder.releasing.<pid>`) and died before the rmdir, so the directory
# stays with no record of its own. The staged copy is not a record, and a
# release that finished normally can leave one too, so it counts only with all
# of these:
#   - the staged copy is readable and says this machine, and the pid in its
#     name is the pid it records and is not running (a copy that cannot be read
#     says nothing about which machine wrote it, so it is left alone: the same
#     rule as a holder record from another machine);
#   - it is the only staged copy there (several cannot be claimed as one);
#   - the directory is more than a minute old, so no new owner is between its
#     mkdir and writing its record;
#   - the directory is not newer than the staged copy, which keeps the time its
#     record was written at acquire, so the directory is the one that record
#     belonged to and no later owner created it.
# A recycled pid reads as alive, which leaves the lock alone, the safe direction.
#
# CLAIM FIRST, JUDGE SECOND, as _agmsg_lock_break_dead does: the staged copy is
# renamed away (one breaker wins that rename), and only then are the age and
# generation checked against the claimed copy. Once it is claimed nobody else can
# legitimately remove this directory, so the rmdir below cannot reach a successor
# that a check made before the claim would have missed.
_agmsg_lock_break_interrupted_release() {
  local lock="$1" staged claimed pid host recorded count=0 only=""
  [ ! -e "$lock.holder" ] || return 1
  _agmsg_lock_load_liveness || return 1
  # Exactly one staged copy. Breakers can only compete for the same claim
  # object when there is one; with several (normal releases leave them too) each
  # could claim a different one and both go on to remove the directory.
  for staged in "$lock".holder.releasing.*; do
    [ -f "$staged" ] || continue
    count=$((count + 1)); only="$staged"
  done
  [ "$count" = 1 ] || return 1
  for staged in "$only"; do
    pid="${staged##*.holder.releasing.}"
    claimed="$lock.dead.$$.${RANDOM:-0}"
    mv "$staged" "$claimed" 2>/dev/null || continue
    recorded="$(sed -n 's/^pid //p' "$claimed" 2>/dev/null | head -1)"
    host="$(sed -n 's/^host //p' "$claimed" 2>/dev/null | head -1)"
    if _agmsg_pid_valid "$pid" 2147483647 && [ "$recorded" = "$pid" ] \
        && [ -n "$host" ] && _agmsg_lock_same_host "$host" \
        && ! _agmsg_pid_alive_local "$pid" \
        && [ ! -e "$lock.holder" ] \
        && [ -n "$(find "$lock" -maxdepth 0 -mmin +1 2>/dev/null)" ] \
        && [ ! "$lock" -nt "$claimed" ] \
        && _agmsg_dir_drop "$lock" 2>/dev/null; then
      if command -v rm >/dev/null 2>&1; then
        rm -f "$claimed" "$lock".holder.releasing.* 2>/dev/null || true
      fi
      return 0
    fi
    # Not proven: the copy goes back where it was, unless something else has
    # taken that name meanwhile.
    if [ ! -e "$staged" ]; then mv "$claimed" "$staged" 2>/dev/null || true; fi
  done
  return 1
}

# ---------------------------------------------------------------------------
# A LOCK NOBODY HOLDS ANY MORE, judged from what is on disk (launch condition).
#
# The three breakers above each need something to ask about: a record naming
# this machine and a pid that is not running. A host that is killed, rebuilt or
# restored at any moment leaves locks that fail that test, and then a team
# stays wedged until a person removes a directory:
#   a. killed between the mkdir and the record: no record at all;
#   b. the record names a former hostname;
#   c. the pid was handed out again after a restart and reads as alive;
#   d. the Node side (withTeamConfigLock) broke nothing and only told a person.
# One judgement serves the shell and Node alike (scripts/internal/lock-break-stale.sh
# is the way Node asks, and only when it already waits). The order is the same
# as above: CLAIM FIRST, JUDGE SECOND.
#
# The rules (every number is a figure about THIS lock, never a guess about a
# person):
#   1. Same machine, the pid runs, but that process STARTED AFTER the record was
#      written: the pid was given out again, the holder is gone. A record
#      written before this machine started: gone (pids restart at boot).
#   2. No record: gone when the directory is older than 10 minutes (a live
#      owner writes its record in the same breath as the mkdir), or when it is
#      older than a minute and was made before this machine started.
#   3. A record of another machine, or one that cannot be judged: gone only when
#      it is older than the longest time any holder may keep the lock
#      (AGMSG_LOCK_MAX_HOLD_SECONDS, default 3600). A store shared by two
#      machines is real, so a live lock of the other machine is never taken
#      inside that time. This rule does not use this machine's boot time: the
#      other machine did not restart with this one.
#   6. A clock that jumped back, a time in the future: cannot judge, wait.
# Rule 4 is this section (one function); rule 5 is in agmsg_lock_acquire.

# Modification time (epoch seconds) of a file or directory. GNU stat first: on
# BSD/macOS `stat -c` fails and `stat -f %m` answers; the other way round GNU
# stat -f prints filesystem facts, not a time.
_agmsg_lock_mtime() {
  local m
  m="$(stat -c %Y "$1" 2>/dev/null)" || m=""
  case "$m" in ''|*[!0-9]*) m="$(stat -f %m "$1" 2>/dev/null)" || m="" ;; esac
  case "$m" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$m"
}

# This machine's start time (epoch seconds), "" when it cannot be read.
_agmsg_lock_boot_epoch() {
  local b=""
  if [ -r /proc/stat ]; then b="$(sed -n 's/^btime //p' /proc/stat 2>/dev/null | head -1)"; fi
  case "$b" in ''|*[!0-9]*) b="$(sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9][0-9]*\).*/\1/p')" ;; esac
  case "$b" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$b"
}

# When a running process started (epoch seconds), from ps's elapsed time
# ([[dd-]hh:]mm:ss, the same on macOS and Linux).
_agmsg_lock_proc_started() {
  local pid="$1" et days=0 a b c h m s now
  et="$(LC_ALL=C ps -o etime= -p "$pid" 2>/dev/null | tr -d ' ')"
  [ -n "$et" ] || return 1
  case "$et" in *-*) days="${et%%-*}"; et="${et#*-}" ;; esac
  IFS=: read -r a b c <<EOF
$et
EOF
  if [ -n "$c" ]; then h="$a"; m="$b"; s="$c"; else h=0; m="$a"; s="$b"; fi
  case "$days$h$m$s" in ''|*[!0-9]*) return 1 ;; esac
  now="$(date +%s)"
  printf '%s\n' "$(( now - (10#$days * 86400 + 10#$h * 3600 + 10#$m * 60 + 10#$s) ))"
}

# _agmsg_lock_judge_gone <recfile-or-empty> <agefile>: prints the reason and
# returns 0 when nobody holds the lock any more; 1 for "held, or cannot tell".
# <recfile> is the record text to judge (the ownership marker's own text, or
# the .holder copy older versions write); empty when there is none, and then
# the age of <agefile> (the moved-aside marker, or the directory itself) decides.
_agmsg_lock_judge_gone() {
  local rec="$1" agefile="$2" now age_m rec_m boot pid host started age limit
  now="$(date +%s)"
  age_m="$(_agmsg_lock_mtime "$agefile")" || return 1
  [ "$age_m" -le $((now + 5)) ] || return 1   # a time in the future: cannot judge (rule 6)
  boot="$(_agmsg_lock_boot_epoch)" || boot=""
  if [ -z "$rec" ]; then
    age=$((now - age_m))
    if [ "$age" -gt 600 ]; then
      echo "it has no record and is older than 10 minutes"; return 0
    fi
    if [ -n "$boot" ] && [ "$age" -gt 60 ] && [ "$age_m" -lt "$boot" ]; then
      echo "it has no record and was made before this machine started"; return 0
    fi
    return 1
  fi
  rec_m="$(_agmsg_lock_mtime "$rec")" || return 1
  [ "$rec_m" -le $((now + 5)) ] || return 1
  pid="$(sed -n 's/^pid //p' "$rec" 2>/dev/null | head -1)"
  host="$(sed -n 's/^host //p' "$rec" 2>/dev/null | head -1)"
  if _agmsg_pid_valid "$pid" 2147483647 2>/dev/null && _agmsg_lock_same_host "$host"; then
    _agmsg_lock_load_liveness || return 1
    if ! _agmsg_pid_alive_local "$pid"; then
      echo "its holder (pid $pid) is not running"; return 0
    fi
    if [ -n "$boot" ] && [ "$rec_m" -lt "$boot" ]; then
      echo "its record was written before this machine started (pid $pid belongs to another process now)"; return 0
    fi
    # The margin: ps counts whole seconds, so a holder that takes the lock in
    # its first second can read as started up to one second after the record's
    # own time. Five seconds clear that; a holder is only "started after" when
    # it began more than 5 s after the record was written.
    if started="$(_agmsg_lock_proc_started "$pid")" && [ "$started" -gt $((rec_m + 5)) ]; then
      echo "pid $pid started after the lock was taken, so the holder is gone"; return 0
    fi
    return 1
  fi
  limit="${AGMSG_LOCK_MAX_HOLD_SECONDS:-3600}"
  case "$limit" in ''|*[!0-9]*) limit=3600 ;; esac
  if [ $((now - rec_m)) -gt "$limit" ]; then
    echo "its record is of another machine or cannot be judged, and is older than ${limit}s"; return 0
  fi
  return 1
}

# OWNERSHIP IS THE MARKER, and the record goes INTO it. The marker is created
# with noclobber and written in the same redirection, then read back with
# builtins: only a process whose own token is in it owns the lock. A process
# frozen before the create finds a successor's marker there and waits; one
# frozen between the create and the write writes into a file that is no longer
# at that name, and the read-back shows another token. Prints nothing; 0 = mine.
_agmsg_lock_claim_owner() {
  local lock="$1" rec="$2" token="$3" line got=""
  ( umask 077; set -C; printf '%s' "$rec" > "$lock/.owner" ) 2>/dev/null || return 1
  [ -z "$token" ] && return 0
  [ -f "$lock/.owner" ] || return 1
  while IFS= read -r line; do
    case "$line" in "token "*) got="${line#token }"; break ;; esac
  done < "$lock/.owner"
  [ "$got" = "$token" ]
}

# The token the marker holds now ("" when none). A judge moves the marker aside
# for a few milliseconds; a holder that looks for it in that moment waits for it
# to come back (bounded, about a second) before it says the lock is not its own.
_agmsg_lock_owner_token() {
  local lock="$1" line got="" tries=0
  while [ ! -f "$lock/.owner" ] && [ "$tries" -lt 20 ]; do
    tries=$((tries + 1)); sleep 0.05
  done
  [ -f "$lock/.owner" ] || return 0
  while IFS= read -r line; do
    case "$line" in "token "*) got="${line#token }"; break ;; esac
  done < "$lock/.owner"
  printf '%s' "$got"
}

# A lock nobody holds is TAKEN OVER, never removed: the directory stays, so no
# other acquirer can get in through a free path name while this is judged.
#   - The marker is moved aside to a name inside the directory (one winner;
#     mkdir by others keeps failing), the moved copy is judged, and a live one
#     goes straight back without overwriting. Every move makes the directory
#     young again, so a judge at work is never taken for a lock with no marker.
#   - A directory with no marker is taken only when it is older than 10 minutes
#     (or over a minute old and made before this machine started) and its
#     .holder, if any, is judged gone.
# When this returns 0 the marker holds THIS process's record: the lock is its own.
_agmsg_lock_break_stale() {
  local lock="$1" rec="$2" token="$3" judging recfile reason
  _AGMSG_LOCK_BREAK_REASON=""
  [ -d "$lock" ] || return 1
  _agmsg_lock_load_liveness || return 1
  if [ -e "$lock/.owner" ]; then
    judging="$lock/.judging.$$.${RANDOM:-0}"
    mv "$lock/.owner" "$judging" 2>/dev/null || return 1
    recfile=""
    if [ -s "$judging" ]; then recfile="$judging"
    elif [ -s "$lock.holder" ]; then recfile="$lock.holder"; fi
    if reason="$(_agmsg_lock_judge_gone "$recfile" "$judging")" && _agmsg_lock_claim_owner "$lock" "$rec" "$token"; then
      if command -v rm >/dev/null 2>&1; then rm -f "$judging" "$lock"/.judging.* 2>/dev/null || true; fi
      _AGMSG_LOCK_BREAK_REASON="$reason"
      return 0
    fi
    # Held, or not provable: the marker goes back, without overwriting one that has appeared.
    mv -n "$judging" "$lock/.owner" 2>/dev/null || true
    if [ -e "$judging" ] && command -v rm >/dev/null 2>&1; then rm -f "$judging" 2>/dev/null || true; fi
    return 1
  fi
  # No marker.
  recfile=""
  [ -s "$lock.holder" ] && recfile="$lock.holder"
  if reason="$(_agmsg_lock_judge_gone "$recfile" "$lock")" && _agmsg_lock_claim_owner "$lock" "$rec" "$token"; then
    if command -v rm >/dev/null 2>&1; then rm -f "$lock"/.judging.* 2>/dev/null || true; fi
    _AGMSG_LOCK_BREAK_REASON="$reason"
    return 0
  fi
  return 1
}

agmsg_lock_acquire() {
  local team_dir="$1" lock i=0 max="${AGMSG_LOCK_TRIES:-1000}" err=""
  local budget="${AGMSG_LOCK_SECONDS:-10}" started elapsed
  local tpid thost q staged last_judged=-1
  started="$(date +%s)"
  lock="$team_dir/.config.lock"
  # EVERYTHING THE RECORD NEEDS IS MADE BEFORE THE LOCK IS TAKEN. The record
  # (below) names the holder, and a lock with no record cannot be told from one
  # taken a moment ago, so nothing ever breaks it -- the team waits until a
  # person removes the directory. The old order took the lock and THEN produced
  # the token (od, tr and date, each a fork), the host and a $(...) read-back;
  # a kill in those milliseconds left exactly that lock. Now nothing is forked
  # between mkdir and the record: what remains is one write.
  local nonce="" token="" rec_host
  nonce="$(LC_ALL=C od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')"
  [ -n "$nonce" ] || nonce="${RANDOM:-}${RANDOM:-}${RANDOM:-}"
  # FAIL SAFE MEANS NO TOKEN, not a weak one. With neither /dev/urandom nor
  # $RANDOM, what is left is host.pid.second -- which collides across hosts, and
  # a collision makes this process delete someone else's successor. That is the
  # hazard the token exists to close, so the degraded path must not produce a
  # token at all: no token recorded means release finds no match and refuses to
  # remove anything. The lock leaks, and leaking is the failure this file chose
  # over taking a live lock away.
  [ -n "$nonce" ] && token="${HOSTNAME:-h}.$$.$(date +%s).$nonce"
  rec_host="${HOSTNAME:-$(uname -n 2>/dev/null || echo unknown)}"
  local record="" took=0
  [ -n "$token" ] && printf -v record 'token %s\npid %s\ncommand %s\nhost %s\n' "$token" "$$" "${0##*/}" "$rec_host"
  until err="$(_agmsg_dir_take "$lock" "$record" "$token" 2>&1)"; do
    # WHY mkdir failed decides whether waiting can help, and only one reason
    # ever clears on its own: somebody holds the lock. Everything else -- no
    # write permission on the team dir, a read-only mount -- is a standing
    # condition, and spinning ten seconds on it then reporting a timeout
    # describes contention that never existed.
    #
    # That mattered in the field. A second machine, running as a different OS
    # account, pointed at the first one's store; the team dir was 0755 and
    # owned by the other user, so mkdir could never succeed. The message named
    # a lock, so the search went to processes: an unrelated sync engine was
    # killed, and when it happened again with no engine running and no lock
    # directory present, the same sentence was still the only evidence. The
    # `2>/dev/null` had thrown away the one line that said EACCES.
    #
    # Decided from the lock's presence rather than from the error text, which
    # is locale-dependent. Checked in this order because the lock existing is
    # the common case and settles it: only when it is absent is the question
    # "can we write here at all". Absent AND writable is a lost race with a
    # holder that has already released -- genuinely transient, so it spins.
    if [ ! -d "$lock" ] && [ ! -w "$team_dir" ]; then
      echo "agmsg: cannot create the registry lock in $team_dir" >&2
      echo "agmsg: mkdir: $err" >&2
      echo "agmsg: nothing is holding the lock — this directory cannot be written to, so waiting will not clear it." >&2
      _agmsg_lock_describe_dir "$team_dir"
      return 1
    fi
    # IS ANYBODY THERE? Until #865 this loop never asked. A lock whose holder
    # had been killed was indistinguishable from one held by a live process
    # doing slow work, so it waited out its budget and failed — every time,
    # forever, and the team stayed wedged until somebody removed a directory by
    # hand. The observed case is `roster-sync-driver.sh`, which acquires and
    # then runs node in the foreground: the lock is held for as long as that
    # runs, so one `kill -9`, one OOM kill or one force-quit in that span leaves
    # a lock with a holder record and no holder.
    if _agmsg_lock_holder_gone "$lock" && _agmsg_lock_break_dead "$lock"; then
      echo "agmsg: broke a registry lock in $team_dir whose recorded holder is gone" >&2
      continue
    fi
    if _agmsg_lock_break_interrupted_release "$lock"; then
      echo "agmsg: broke a registry lock in $team_dir whose release was interrupted (its owner is gone)" >&2
      continue
    fi
    i=$((i + 1))
    elapsed=$(( $(date +%s) - started ))
    # A lock nobody holds, judged from what is on disk (rules above): only after
    # a second of waiting, and once a second, so an ordinary short wait pays for
    # nothing.
    if [ "$elapsed" -ge "${AGMSG_LOCK_JUDGE_AFTER:-1}" ] && [ "$elapsed" != "$last_judged" ]; then
      last_judged="$elapsed"
      if _agmsg_lock_break_stale "$lock" "$record" "$token"; then
        echo "agmsg: took over a registry lock in $team_dir that nobody holds: $_AGMSG_LOCK_BREAK_REASON" >&2
        took=1
        break
      fi
    fi
    # Whichever bound arrives first, and the message says which — "1000 tries"
    # and "10 seconds" are different facts about a wait, and an operator
    # deciding whether to retry needs the one that actually stopped it.
    if [ "$elapsed" -ge "$budget" ] || [ "$i" -ge "$max" ]; then
      # ONE PHRASE, then which bound. Callers match on "timed out acquiring
      # registry lock" — `test_remote.bats` does, with a short attempt budget —
      # and inventing a second sentence for the attempt ceiling broke them
      # while telling the operator nothing they could not be told in a clause.
      if [ "$elapsed" -ge "$budget" ]; then
        echo "agmsg: timed out acquiring registry lock for $team_dir after ${elapsed}s" >&2
      else
        echo "agmsg: timed out acquiring registry lock for $team_dir after $i attempts (${elapsed}s)" >&2
      fi
      # WHAT WAS HOLDING IT, in the same breath. Since #865 a timeout means one
      # of exactly two things — a holder that answered as alive, or a lock this
      # process could not account for and would not break — and which one
      # decides where the operator looks next. Without this the message says
      # "contention" for a lock that has no holder at all, which is the sentence
      # that sent the last three diagnoses after processes that were not there.
      if [ -f "$lock.holder" ]; then
        echo "agmsg: the lock records: $(tr '\n' ' ' < "$lock.holder" 2>/dev/null)" >&2
        # ALIVE AND UNCHECKABLE ARE NOT THE SAME ANSWER. A record with no `pid`
        # line, an empty one, a value `_agmsg_pid_valid` rejects, or one written
        # on another machine all leave `_agmsg_lock_holder_gone` false -- which
        # is "this could not be asked", not "it answered yes". Saying the second
        # puts the operator back where the old message put them: hunting a
        # process on the strength of a sentence that never checked (raised in
        # review).
        tpid="$(sed -n 's/^pid //p' "$lock.holder" 2>/dev/null | head -1)"
        thost="$(sed -n 's/^host //p' "$lock.holder" 2>/dev/null | head -1)"
        if ! _agmsg_lock_load_liveness; then
          echo "agmsg: the liveness check could not be loaded, so nothing here could ask whether it is held." >&2
        elif ! _agmsg_pid_valid "$tpid" 2147483647; then
          echo "agmsg: that record names no usable pid, so nothing here could ask whether it is held." >&2
        elif ! _agmsg_lock_same_host "$thost"; then
          echo "agmsg: that record was not written on this machine, so nothing here could ask whether it is held." >&2
        elif _agmsg_pid_alive_local "$tpid"; then
          echo "agmsg: that process answered as alive, so this was contention." >&2
        else
          echo "agmsg: that process is not running — the lock was being broken as this wait ended." >&2
        fi
      else
        # Quote the exact lock path for the recovery command, including spaces,
        # apostrophes and shell metacharacters. Only lock metadata lives inside.
        q="$(printf '%q' "$lock")"
        echo "agmsg: the lock records no holder, so nothing here could ask whether it is held." >&2
        for staged in "$lock".holder.releasing.*; do
          [ -f "$staged" ] || continue
          echo "agmsg: a release was interrupted: $staged is what its owner (pid ${staged##*.holder.releasing.}) staged. If that record cannot be read, nothing here can say which machine wrote it, so the lock is kept." >&2
        done
        echo "agmsg: a lock with no holder record is not broken automatically. If no agmsg command is running for this team, remove it:" >&2
        if [ -e "$lock/.owner" ] || [ -L "$lock/.owner" ]; then
          echo "agmsg:   rm -r -- $q" >&2
        else
          echo "agmsg:   rmdir $q" >&2
        fi
        echo "agmsg: doctor.sh lists such locks." >&2
      fi
      # The reason travels with the timeout too. If the wait was hopeless for
      # a cause this function did not anticipate, the errno is the only thing
      # that will say so.
      [ -n "$err" ] && echo "agmsg: last mkdir error: $err" >&2
      return 1
    fi
    sleep 0.01
  done
  # WHO HOLDS IT, written the moment it is held (#778).
  #
  # A lock directory with nothing in it can say that something is holding it and
  # nothing about what. When one leaks, the operator's only options are to guess
  # or to remove it blind — and removing a live lock is worse than the leak. The
  # pid and the command are what turn "a lock is here" into "this process, and
  # it is gone".
  #
  # Best-effort on purpose: the lock is HELD as of the mkdir above, and a failure
  # to annotate it must not undo that. An unannotated lock is exactly the lock
  # this file had before, which is worse than one that names its holder and no
  # worse than nothing.
  #
  # The token is what release checks. A pid is not enough: the directory can be
  # removed by an operator while this process still believes it holds the lock —
  # the remedy printed further down tells them to do exactly that — and a second
  # process can then take the same path. Releasing on "it is mine because I once
  # took this path" would delete the SUCCESSOR's lock and break the exclusion
  # this file exists for (raised in review). The token makes "mine" checkable.
  # PER LOCK, not per process. This library's own contract is that a process can
  # hold several locks at once — rename-team takes two — so a single global
  # token is overwritten by the second acquire, and releasing the first then
  # reads a mismatch, calls it someone else's, and leaks it (raised in review).
  #
  # Entropy: a pid and a second are not unique across hosts on a shared store,
  # and $RANDOM is 15 bits where it exists at all. /dev/urandom is the source
  # when there is one; the fallbacks degrade toward "cannot prove it is mine",
  # and an unprovable lock is one this process will refuse to delete rather
  # than one it deletes on a coincidence.
  #
  # One write, with nothing forked since the mkdir: the values were made above.
  # The token is registered for release right after; a kill in between leaves a
  # lock WITH a record, which the next acquirer can judge and break.
  printf 'token %s\npid %s\ncommand %s\nhost %s\n' \
    "$token" "$$" "${0##*/}" "$rec_host" > "$lock.holder" 2>/dev/null || true
  [ -n "$token" ] && _agmsg_lock_set_token "$lock" "$token"
  AGMSG_HELD_LOCKS="${AGMSG_HELD_LOCKS:+$AGMSG_HELD_LOCKS
}$lock"
  # Idempotent: re-arming the same handlers each acquire is harmless.
  #
  # WHAT THEY COVER, AND WHAT THEY DO NOT. These release every lock this process
  # holds, so an ordinary exit or a Ctrl-C leaves nothing behind. `SIGKILL`, an
  # OOM kill and the machine going down run no trap at all, and the lock stays.
  # This sentence used to end at "a crash leaves no stale lock", with no
  # qualifier, so the next reader believed crashes were covered — and the crash
  # that is not covered is the one #865 was reported from. What covers it is the
  # staleness check in the loop above, not this.
  # EXIT releases only. INT/TERM release AND exit, so a signal arriving between
  # commands in a critical section can't release the lock and then let the script
  # continue into an unprotected config move/write (matters for 2-lock
  # rename-team). NOTE: no current registry writer sets its own trap; a future
  # caller that does must chain these in.
  trap 'agmsg_lock_release' EXIT
  trap 'agmsg_lock_release; exit 130' INT
  trap 'agmsg_lock_release; exit 143' TERM
}

# agmsg_lock_release
# Release every lock this process holds (no-op if none). rmdir only removes the
# (empty) lock dirs, never a team dir or its config.
# agmsg_lock_release_one <team_dir>
# Release ONE lock and leave every other held lock alone.
#
# `agmsg_lock_release` drops everything this process holds, which is right for a
# command that is finishing and wrong for anything that acquires a lock inside a
# larger operation: the caller may hold locks for other teams, and this library's
# own contract is that it can. A caller that acquired one lock and released all
# of them has taken locks away from code that is still using them.
#
# The line is matched WHOLE, not as a substring: lock paths nest (a team named
# `a` and a team named `ab` under the same root), so a substring test would let
# one team's release take another's.
# Release one lock directory, and say so when it cannot be released (#778).
#
# `rmdir … || true` treated two different events as one. A lock that is already
# gone is a released lock — nothing to report. A lock that will not go is the
# leak this file's own contract promises not to leave, and the operator learned
# about it only when the next command blocked, with nothing naming the cause.
#
# The holder file written at acquire time makes the directory non-empty, so the
# removal is two steps. Both are this process's own file and its own lock; a
# failure of either is reported rather than swallowed.
# Per-lock token storage, kept in one newline-separated variable because bash
# 3.2 has no associative arrays and this library targets it.
#
# Format: one "<lock path>\t<token>" per line. The path is matched WHOLE, for
# the reason AGMSG_HELD_LOCKS already documents: lock paths nest, so a substring
# test would let one team's entry answer for another's.
_agmsg_lock_set_token() {
  local path="$1" token="$2" kept="" line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "$path	"*) ;;
      *) kept="${kept:+$kept
}$line" ;;
    esac
  done <<EOF
${_AGMSG_LOCK_TOKENS:-}
EOF
  _AGMSG_LOCK_TOKENS="${kept:+$kept
}$path	$token"
}

_agmsg_lock_get_token() {
  local path="$1" line
  while IFS= read -r line; do
    case "$line" in
      "$path	"*) printf '%s' "${line#*	}"; return 0 ;;
    esac
  done <<EOF
${_AGMSG_LOCK_TOKENS:-}
EOF
  return 1
}

_agmsg_lock_drop() {
  local l="$1" err="" seen="" mine=""
  [ -d "$l" ] || return 0
  # OWNERSHIP FIRST. The directory being at the path this process locked is not
  # evidence that it is the same directory: an operator can remove a stuck lock
  # — the message below tells them to — and another process can take the path
  # before this one releases. Deleting then would take the exclusion away from
  # a process that is using it, which is worse than the leak this whole change
  # is about (raised in review).
  #
  # Compared against the token written at acquire, not the pid: a pid recurs.
  seen="$(sed -n 's/^token //p' "$l.holder" 2>/dev/null | head -1)"
  mine="$(_agmsg_lock_get_token "$l" || printf '')"
  # THE MARKER SAYS WHO OWNS IT: when this process's token is not the one in
  # the marker (a judge took the lock over, or it is another owner's), nothing
  # here is removed. A marker that is only moved aside for a moment is waited for.
  if [ -n "$mine" ] && [ -d "$l" ]; then
    local marker
    marker="$(_agmsg_lock_owner_token "$l")"
    if [ -n "$marker" ] && [ "$marker" != "$mine" ]; then
      echo "agmsg: not releasing $l — it is held by another process now" >&2
      return 0
    fi
  fi
  # An empty recorded token means this process never proved ownership of this
  # path — refuse rather than guess. Same branch as a genuine mismatch.
  if [ -z "$mine" ] || [ "$seen" != "$mine" ]; then
    # Someone else's lock, or one whose holder file could not be written. Either
    # way this process has no standing to remove it, and saying so is the whole
    # report — there is nothing here for the operator to fix.
    if [ -z "$mine" ]; then
      # This process never recorded a token for this path: either the holder
      # could not be written, or there was no entropy to make one with. Saying
      # "another process holds it" would be a claim about someone else that
      # nothing here supports.
      echo "agmsg: not releasing $l — this process cannot prove the lock is its own" >&2
    else
      echo "agmsg: not releasing $l — it is held by another process now" >&2
    fi
    return 0
  fi
  # The holder is a sibling of the lock directory, not inside it (so the
  # directory can be rmdir'd without needing it gone first — no `rm` is
  # needed on the path that just removes an EMPTY directory). That used to
  # mean removing it only AFTER rmdir succeeded: read nothing, rmdir, then
  # best-effort `rm -f` the now-orphaned holder file.
  #
  # #994: that order raced. Once rmdir succeeds, this process no longer
  # holds the lock — the path is open, and another process's mkdir can
  # win it and write ITS OWN holder file before this process reaches its
  # own `rm -f "$l.holder"`. That call has no way to tell "the stale file
  # I just orphaned" from "a brand-new holder's file", so it deletes
  # whichever is there — the new lock survives, with no holder anyone can
  # ever identify or reclaim, i.e. exactly the leak this file exists to
  # prevent. Measured live under load (#994): a `rmdir` that returned 0
  # with no error, immediately followed by a DIFFERENT process's lock
  # directory sitting there with no `.holder` file next to it at all.
  #
  # Fixed by moving OUR OWN holder file out of the way FIRST, while the
  # directory (and so the exclusion) is still ours — no other process can
  # succeed at mkdir until AFTER the rmdir below, so there is no window
  # left in which a stranger's holder file could exist for this step to
  # hit.
  #
  # Staged with `mv`, not read-then-remove-then-restore (review round 2 on
  # #994): a rename either lands whole or not at all, so there is no step
  # where the holder is simply gone with nothing recorded to put back if
  # the next step fails. The read/remove/restore version had exactly that
  # gap on both ends — a remove that failed but let `rmdir` proceed anyway,
  # and a restore that failed after `rmdir` itself failed — each reaching
  # "directory present, holder missing" by a different path than the
  # original bug. Folding the failure of the initial move into the same
  # "could not release" report closes both at once: neither one is a
  # silent `|| true` any more.
  #
  # `mv` needs no fallback here the way `rm` did before it: this file's own
  # minimal-PATH contract (see agmsg_write_atomic above) already requires
  # `mv` unconditionally — `test_local_team_ids.bats` runs the core join on
  # a PATH with `mv` but no `rm` at all, which is exactly why the holder
  # lives beside the directory rather than inside it (a holder INSIDE would
  # make the directory unremovable there, leaking a lock on every call —
  # the earlier bug this design already fixed). `rm` is used only for the
  # final, optional tidy-up of the staged file after a successful release;
  # its absence there is harmless, not a fallback path.
  local staged="$l.holder.releasing.$$"
  local q
  q="$(printf "'%s'" "$(printf '%s' "$l" | sed "s/'/'\\''/g")")"
  if ! mv "$l.holder" "$staged" 2>/dev/null; then
    echo "agmsg: could not release the registry lock at $l" >&2
    echo "agmsg: could not move $l.holder aside to release it" >&2
    echo "agmsg: until this directory is removed, commands for this team will wait" >&2
    echo "agmsg: for a lock nothing holds." >&2
    echo "agmsg: look at what is in it, then remove the directory:" >&2
    echo "agmsg:   ls -la $q" >&2
    echo "agmsg:   rm -r $q" >&2
    echo "agmsg: nothing but this lock lives in there — it holds no team data." >&2
    return 1
  fi
  if err="$(_agmsg_dir_drop "$l" 2>&1)"; then
    # Best-effort: nothing but this staged copy is left to clean up, and
    # leaving it behind (no `rm`, or a failed `rm`) is inert — it sits
    # under a name no acquirer ever looks for, so it is not this process's
    # exit status to carry. `|| :` matters here specifically: callers run
    # under `set -e`, and this line is the whole statement, not an `if`
    # condition — an unguarded failing `rm` after a SUCCESSFUL release
    # would abort the caller right after the lock was correctly let go
    # (raised in review).
    if command -v rm >/dev/null 2>&1; then
      rm -f "$staged" 2>/dev/null || :
    fi
    return 0
  fi
  # rmdir failed: move the staged copy back — one atomic rename, same
  # guarantee as the stage above — so the message below can still name who
  # was holding it.
  if ! mv "$staged" "$l.holder" 2>/dev/null; then
    echo "agmsg: could not release the registry lock at $l" >&2
    echo "agmsg: rmdir: $err" >&2
    echo "agmsg: additionally, could not move the holder back from $staged" >&2
    echo "agmsg: its content may still be readable there — check before removing the lock." >&2
    echo "agmsg: until this directory is removed, commands for this team will wait" >&2
    echo "agmsg: for a lock nothing holds." >&2
    echo "agmsg: look at what is in it, then remove the directory:" >&2
    echo "agmsg:   ls -la $q" >&2
    echo "agmsg:   rm -r $q" >&2
    echo "agmsg: nothing but this lock lives in there — it holds no team data." >&2
    return 1
  fi
  echo "agmsg: could not release the registry lock at $l" >&2
  echo "agmsg: rmdir: $err" >&2
  echo "agmsg: until this directory is removed, commands for this team will wait" >&2
  echo "agmsg: for a lock nothing holds." >&2
  # The remedy has to work for the case that produced it. `rmdir` is what just
  # failed — printing it back is a route that ends where the operator already
  # is. Measured: the only reason release gets here with the directory present
  # is that something is inside it, and that is precisely what rmdir refuses.
  # QUOTED, because a printed command is meant to be pasted into a shell. The
  # store root and the team name can both contain a space — team names are
  # validated against empty / `.` / `..` / `/` / `\` / a leading `-` / control
  # characters, and nothing else — so an unquoted path becomes several
  # arguments, and `rm -r` then removes something the operator did not read
  # about (raised in review). Same scheme as lib/shquote.sh, inline rather than
  # sourced so this library keeps its single-file contract.
  echo "agmsg: look at what is in it, then remove the directory:" >&2
  echo "agmsg:   ls -la $q" >&2
  echo "agmsg:   rm -r $q" >&2
  echo "agmsg: nothing but this lock lives in there — it holds no team data." >&2
  return 1
}

agmsg_lock_release_one() {
  local lock="$1/.config.lock" kept="" l
  [ -n "${AGMSG_HELD_LOCKS:-}" ] || return 0
  while IFS= read -r l; do
    [ -n "$l" ] || continue
    if [ "$l" = "$lock" ]; then
      # `|| true` here does NOT swallow the failure: `_agmsg_lock_drop` has
      # already reported it on stderr. What it does is keep the loop going, so
      # one stuck lock does not strand the others this process holds — the
      # opposite of the `rmdir … || true` this file replaced, where the failure
      # had nowhere else to appear.
      _agmsg_lock_drop "$l" || true
    else
      kept="${kept:+$kept
}$l"
    fi
  done <<EOF
$AGMSG_HELD_LOCKS
EOF
  AGMSG_HELD_LOCKS="$kept"
}

agmsg_lock_release() {
  [ -n "${AGMSG_HELD_LOCKS:-}" ] || return 0
  local l
  while IFS= read -r l; do
    # Reported inside the helper; `|| true` only keeps the loop alive so one
    # stuck lock cannot strand the rest. See the note in release_one.
    [ -n "$l" ] && { _agmsg_lock_drop "$l" || true; }
  done <<EOF
$AGMSG_HELD_LOCKS
EOF
  AGMSG_HELD_LOCKS=""
}

# agmsg_write_atomic <dest> <content>
# Write <content> (plus a trailing newline, matching the previous `echo >`) to a
# temp file in the same directory, then rename(2) it over <dest>. The rename is
# atomic, so a concurrent unlocked reader sees either the old or the new file,
# never a truncated one.
# Best effort, and said out loud rather than assumed: `rm` is NOT on the PATH
# that `join` is required to work under, so on that path a failed write leaves
# its temp behind. The temp is 0600 and holds no more than the destination
# would have, so what is lost is tidiness, not privacy -- and this is the one
# place in here allowed to shrug, because it runs only after a failure that has
# already been reported.
_agmsg_discard_temp() {
  if command -v rm >/dev/null 2>&1; then
    rm -f "$1"
  fi
}

# Remove what a failed attempt left, and NEVER let the removal speak for the
# attempt.
#
# Both commands are neutralised with `|| :`. Many of this repository's scripts
# run under `set -e`, where a `rmdir` that fails on a directory it could not
# empty aborts the shell BEFORE the caller's diagnostic is printed and before
# its `return 1` -- turning a named failure into a silent exit. Cleanup is
# allowed to fail here. It is not allowed to decide (#804, raised in review).
_agmsg_cleanup_attempt() {
  _agmsg_discard_temp "$1" || :
  _agmsg_dir_drop "$2" 2>/dev/null || :
}

# SAID, NOT SWALLOWED (#802). On the PATH `join` is required to work under there
# is no `rm`, so a failed write cannot be removed and the directory holding it
# cannot be removed either. What survives is 0700 with a 0600 file inside --
# privacy intact, tidiness not -- and the operator is told WHERE in the same
# breath as the failure rather than finding it later.
_agmsg_say_residue() {
  if [ -d "$1" ]; then
    printf 'agmsg: a private copy of the failed attempt is left in %s\n' "$1" >&2
  fi
}

agmsg_write_atomic() {
  local dest="$1" content="$2" tmp
  # The temp is CREATED, never adopted, using only what the minimal PATH
  # guarantees: `umask` and `printf` from the shell, and `mkdir`, `mv` and
  # `rmdir`, which are on that list. It said "only shell builtins" while calling
  # three external commands -- true of a revision that used `noclobber`, and
  # contradicted twelve lines further down by the paragraph explaining why
  # `mkdir` and `rmdir` are safe to depend on.
  #
  # `> "$dest.tmp.$$"` onto a file a killed run left behind only truncates it:
  # the redirect does not touch the mode, and `umask` applies to creation, so
  # the content would exist at whatever that leftover was set to. For a binding
  # that is a disclosure -- `remote_binding.endpoint` is the credential on a
  # hosted deployment (#804).
  #
  # `mktemp` would solve it and CANNOT BE USED HERE. `join` is required to work
  # on a PATH that carries only bash, dirname, sqlite3, sed, date, mkdir, rmdir,
  # cat, mv, head, od, tr, sort, basename and paste -- there is a test for it,
  # and it caught the first attempt at this fix. `chmod` is not on that list
  # either; the version before this one called it and only survived because its
  # failure was ignored.
  #
  # So: `umask`, plus `mkdir` and `rmdir`, which that list does carry. An
  # earlier revision of this fix used `noclobber` (`set -C`) to refuse an
  # existing file; that is gone, and the paragraph describing it went with it,
  # because a comment that explains a primitive the code no longer uses is read
  # as enforcement by whoever arrives next. What replaced it is below: the temp
  # lives inside a directory this call created, and the name carries $RANDOM so
  # a leftover does not block the write forever.
  #
  # 0600 applies to every caller of this helper -- team configs, roster
  # journals, the codex port file, migrations. That is deliberate: it is how
  # this product already treats its own state (`key.sh`, the handoff bundle).
  # THE TEMP LIVES IN A DIRECTORY THIS CALL MADE, and that is the whole point.
  #
  # Two earlier shapes were refused by review, and the second one is why this is
  # a directory:
  #
  #   - creating the temp empty under `set -C` and then opening `$tmp` AGAIN to
  #     write it. The second open resolves the name a second time, so what the
  #     exclusive creation established could be replaced in between. An
  #     exclusive create whose result is reached BY NAME is not exclusive.
  #
  #   - merging those into one `>` and testing `[ -e ]` first. That test is a
  #     filter and not a guarantee -- which the comment said -- and then the
  #     failure branch removed `$tmp` on the reading that this process must have
  #     made it. When the loser of a real race takes that branch, the file it
  #     removes belongs to the WINNER. `$$` does not rescue the reasoning: a
  #     subshell shares its parent's pid, so two concurrent calls in one process
  #     tree draw from the same `$$.$RANDOM` space. The removal was the defect,
  #     not the detection.
  #
  # mkdir plus an exclusive noclobber marker answers both. Only the marker
  # creator owns the directory, even when mkdir reports a racing EEXIST as
  # success: everything inside belongs to this call, so the payload is written
  # into a name nothing else can be holding, and removing that name cannot
  # remove anyone else's. It is the same primitive this file already trusts for
  # the registry lock, for the same reason.
  #
  # `mkdir` and `rmdir` are both on the PATH `join` is required to work under --
  # checked, because that list is what ruled out `mktemp` and `chmod`.
  local attempts=0 tmpdir
  while :; do
    tmpdir="$dest.tmp.$$.$RANDOM.d"
    if ( umask 077; _agmsg_dir_take "$tmpdir" ) 2>/dev/null; then
      break
    fi
    # Taken, by anyone, for any reason: draw another name. Nothing is removed
    # here, because nothing here was created.
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 32 ]; then
      printf 'agmsg: could not create a private temporary directory beside %s\n' "$dest" >&2
      return 1
    fi
  done
  tmp="$tmpdir/new"

  # 0700 on the directory and 0600 on the file. The content is written once,
  # into a fresh name inside a directory only this call can enter.
  if ! ( umask 077; printf '%s\n' "$content" > "$tmp" ) 2>/dev/null; then
    _agmsg_cleanup_attempt "$tmp" "$tmpdir"
    printf 'agmsg: could not write the new contents for %s\n' "$dest" >&2
    _agmsg_say_residue "$tmpdir"
    return 1
  fi

  # The `mv` is what makes a reader see the whole new file or the whole old one.
  # The gate above is what makes the CONTENT whole: a `printf` that wrote half
  # the payload and then failed would otherwise be published, indivisibly, as
  # the truncated destination.
  if ! mv "$tmp" "$dest"; then
    _agmsg_cleanup_attempt "$tmp" "$tmpdir"
    printf 'agmsg: could not move the new contents into place at %s\n' "$dest" >&2
    _agmsg_say_residue "$tmpdir"
    return 1
  fi

  # PUBLISHED. EVERYTHING BELOW IS TIDYING, AND TIDYING DOES NOT GET A VOTE.
  #
  # This function used to end on a bare `rmdir`, so the status of the tidy-up
  # became the status of the write: a `rmdir` that failed after a `mv` that
  # succeeded returned non-zero, and the caller treated a committed write as a
  # failure. That needs no `set -e` to happen -- the last command's status is
  # the function's -- and under `set -e` it is worse, because the caller aborts
  # on a write that in fact landed. Review named it (#804).
  #
  # So the removal is checked, its failure is SAID rather than swallowed (#802),
  # and the return is explicit and unconditional. After a successful `mv` the
  # directory is empty and 0700, so a failure here is close to impossible; if it
  # happens, what leaks is an empty private directory, and the operator is told
  # which one rather than left to find it.
  if ! _agmsg_dir_drop "$tmpdir" 2>/dev/null; then
    printf 'agmsg: wrote %s, but could not remove the temporary directory %s\n' "$dest" "$tmpdir" >&2
  fi
  return 0
}
