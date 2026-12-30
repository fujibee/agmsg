#!/usr/bin/env bash
# Optional Stage-1 remote synchronization extension for the SQLite driver.
# See docs/spec/ref/stage-1-remote-sync.md. All bulk input/output is JSONL.

# Exit 13 is this driver's "a check failed", and it was the ONLY thing a caller
# received: 113 sites across 13 functions returned it with nothing on stderr, so
# `storage sync reprocess failed (exit 13)` named no check and no line. Working
# out which one had fired meant reading the whole file against the failing
# machine's state.
#
# The location is derived, not written. A hand-written reason per site is one
# more sentence that can drift from the condition beside it -- the same drift
# #781 removed by folding an authority-file fault and its wording into one
# function. FUNCNAME/BASH_LINENO cannot disagree with where the return actually
# is, because the shell computes them from it.
#
# stderr because remote-sync.mjs already prefers it: `stderr.trim() || "driver
# returned a non-zero exit without diagnostics"`. Nothing above needs changing
# for this to surface -- and that fallback message is now what it always meant,
# "the driver said nothing", rather than the only thing it could ever say.
#
# Callers keep their own `return`. A function cannot return on behalf of the one
# that called it, so this only reports; replacing a bare return with a call to
# this would let execution fall through and change control flow.
_sqlite_sync_why() {
  printf 'agmsg: sqlite-sync: %s failed at %s:%s\n' \
    "${FUNCNAME[1]:-?}" "${BASH_SOURCE[1]##*/}" "${BASH_LINENO[0]:-?}" >&2
}

_sqlite_sync_uuid4() {
  local h n variant
  h=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n') || return 1
  [ "${#h}" -eq 32 ] || return 1
  n=$((16#${h:16:1}))
  variant=$(printf '%x' $(((n & 3) | 8)))
  printf '%s-%s-4%s-%s%s-%s\n' \
    "${h:0:8}" "${h:8:4}" "${h:13:3}" "$variant" "${h:17:3}" "${h:20:12}"
}

# Reservations are committed in groups rather than one transaction per message:
# a sqlite3 fork costs far more than the seal it records. The bounds are what
# an interrupted backfill re-does — at most this many messages, or this much
# accumulated SQL, are re-sealed by the next prepare.
_SQLITE_SYNC_COMMIT_CHUNK=50
_SQLITE_SYNC_COMMIT_BYTES=131072

# The statement goes in on stdin, not in argv. A single encrypted blob is legal
# up to max_blob_bytes, which is already larger than ARG_MAX once base64 and SQL
# quoting are applied — so an argv statement could not hold even one such row,
# and no group bound would have saved it.
#
# -bail on EVERY transaction this file feeds sqlite3 on stdin (here, reconcile,
# read-prepare, read-apply; the page apply already had it). On stdin the CLI
# runs on past a failed statement, so a BEGIN IMMEDIATE that loses the busy
# timeout to another writer is followed by the body executing anyway — each
# statement waiting its own timeout, and the ones that land after the other
# writer lets go commit on their own, outside any transaction. A lock that frees
# mid-script would apply the tail without the head. Statements handed over as an
# argv string do not have this problem: there the CLI stops at the first error.
# -bail makes the stdin form stop too, which is what lets the engine retry a busy
# call: nothing of a transaction that never began has been written.
_sqlite_sync_commit_chunk() {
  local db="$1" sql="$2"
  [ -n "$sql" ] || return 0
  agmsg_sqlite_warm
  printf 'BEGIN IMMEDIATE;\n%s\nCOMMIT;\n' "$sql" | agmsg_sqlite -bail "$db" >/dev/null 2>&1
}

# Builtin single-quote escaping, assigned into _SQLITE_SYNC_LIT in the CALLER's
# shell. _sqlite_lit forks printf|sed per call, which the bulk loop calls three
# times per message; a `$( )` wrapper here would fork just as surely.
#
# The quote is held in a variable rather than written as \' in the pattern:
# bash 3.2 (macOS /bin/bash) keeps the backslash of a \' REPLACEMENT, so
# `${1//\'/\'\'}` turns it's into it\'\'s there and into it''s on bash 4+. A
# variable is read the same way by every bash, and the contract test in
# tests/test_remote_sync.bats holds this equal to _sqlite_lit byte for byte.
_sqlite_sync_lit_into() { local q="'"; _SQLITE_SYNC_LIT="${1//$q/$q$q}"; }

# The UUIDv4 wire-id shape, for [[ =~ ]]: held in a variable because that is
# the one form every bash reads the same way -- an inline pattern with braces
# is at the mercy of each version's quoting rules. Kept byte-identical to the
# grep -E pattern it replaces on the per-message path (#908): checking a wire
# id used to cost a printf and a grep per pulled message.
_SQLITE_SYNC_WIRE_RE='^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'

# Bulk form of _sqlite_sync_uuid4: one /dev/urandom read and builtin-only
# formatting for `count` ids. A 1000-message catch-up page costs one fork here
# instead of one per message.
_sqlite_sync_uuid4_bulk() {
  local count="$1" hex out="" i off n
  local digits=0123456789abcdef
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -ge 1 ] || return 0
  hex=$(od -An -N$((count * 16)) -tx1 /dev/urandom | tr -d ' \n') || return 1
  [ "${#hex}" -eq $((count * 32)) ] || return 1
  for ((i = 0; i < count; i++)); do
    off=$((i * 32))
    n=$((16#${hex:$((off + 16)):1}))
    out="${out}${hex:$off:8}-${hex:$((off + 8)):4}-4${hex:$((off + 13)):3}"
    out="${out}-${digits:$(((n & 3) | 8)):1}${hex:$((off + 17)):3}-${hex:$((off + 20)):12}
"
  done
  printf '%s' "$out"
}

# A version-7 UUID, in the shell's own regex matcher: this check runs in every driver call, and two
# `printf | grep` pipelines were four process starts of the seventeen a quiet cycle used to cost.
# `grep` accepted a value when ANY of its lines matched, so a value with a newline in it is still
# tried line by line; a value on one line (every real one) is a single match with no loop.
_SQLITE_SYNC_UUID7_RE='^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
_sqlite_sync_uuid7() {
  local value="$1" line
  case "$value" in
    *$'\n'*)
      while IFS= read -r line || [ -n "$line" ]; do
        [[ $line =~ $_SQLITE_SYNC_UUID7_RE ]] && return 0
      done <<EOF
$value
EOF
      return 1 ;;
    *) [[ $value =~ $_SQLITE_SYNC_UUID7_RE ]] ;;
  esac
}

_sqlite_sync_valid_binding() {
  _sqlite_sync_uuid7 "$1" || return 1
  _sqlite_sync_uuid7 "$2" || return 1
  case "$3" in ''|*[!0-9]*) return 1 ;; esac
}

_sqlite_sync_decimal_le() {
  # Reports through the exit status (0 = left <= right, 1 = not), not by
  # echoing "0"/"1" for a caller to capture with `$( )`: every caller used to
  # wrap this in a command substitution, which forks a subshell exactly like
  # the `printf | sed` this same fix removed above -- and #968's
  # roster_seqs validation calls this once per entry, so that subshell was
  # still one fork per entry even after the pipelines were gone (measured:
  # ~103s left on a 10,001-entry list after that first fix alone). A bash
  # function's own exit status is already whatever its last command's was,
  # so returning the boolean directly costs nothing extra here.
  local left="$1" right="$2"
  # Strip leading zeros with a plain loop, not `printf | sed`: bash 3.2 has
  # no extglob to strip a run of zeros in one substitution, so this walks one
  # character at a time; `-gt 1`, not `-gt 0`, is what keeps a lone "0" from
  # being stripped down to an empty string.
  while [ "${#left}" -gt 1 ] && [ "${left:0:1}" = 0 ]; do left="${left:1}"; done
  while [ "${#right}" -gt 1 ] && [ "${right:0:1}" = 0 ]; do right="${right:1}"; done
  [ -n "$left" ] || left=0
  [ -n "$right" ] || right=0
  [ "${#left}" -lt "${#right}" ] ||
    { [ "${#left}" -eq "${#right}" ] && [[ "$left" < "$right" || "$left" = "$right" ]]; }
}

_sqlite_sync_sequence() {
  case "$1" in ''|*[!0-9]*|0[0-9]*) return 1 ;; esac
  _sqlite_sync_decimal_le "$1" 9223372036854775807
}


# `jq -b` IS REQUIRED HERE, AND THE REQUIREMENT FAILS CLOSED (#829).
#
# A native Windows jq opens stdout in text mode, so every line it prints ends
# CRLF. Two values this driver sends ride out of a final-stage `jq … | @tsv`
# read by `while IFS=$'\t' read -r`: `read` consumes the LF, `IFS` has no CR,
# so the CR sticks to the LAST field -- the message `wire_id` and the base64
# envelope `blob`. The server then answers HTTP 400. Measured on the reporting
# machine: `hex(wire_id)` and `hex(blob)` both end `0D`, and stripping that byte
# and resending produces `push.ack … stored`.
#
# `-b` is jq's own answer to this and the manual names this exact case. It is
# the short form on purpose: `--binary` is rejected by jq-1.7.1-apple (measured:
# rc 2, same as an unknown option), while `-b` is accepted there and on the
# reporting machine's jq 1.8.2.
#
# REFUSING IS THE POINT. This repository checks that jq EXISTS and never that it
# is a particular version -- `doctor` does not look at jq at all -- so there is
# no floor to lean on. A jq without `-b` would exit 2 on every call, which is a
# failure either way; saying so by name here is the difference between "the sync
# is broken" and "this jq cannot do binary output". Falling back to stripping CR
# afterwards is deliberately NOT offered: it guesses at which CRs were added,
# and the guess is wrong for any value that legitimately ends a line with one.
_AGMSG_JQ_BINARY_OK=""

# Said every time it refuses, not only the first time (#829, raised in review).
#
# The result is cached because the probe costs a process, but a cached NO used to
# `return 1` in silence: the first push in a long-lived shell explained itself and
# every push after it just failed. A caller that retries -- which is what the
# engine does on its cycle -- would see one sentence and then nothing, and the
# one sentence scrolls away.
_sqlite_sync_jq_binary_refusal() {
  echo "agmsg: sending requires a jq whose -b (binary output) produces LF-terminated lines" >&2
  echo "agmsg:   this jq: $(jq --version 2>/dev/null || echo 'unknown')" >&2
  echo "agmsg:   a Windows jq without it emits CRLF, and the trailing CR rides into" >&2
  echo "agmsg:   the values this sends, which the server rejects (#829)." >&2
}

# Said every retry, same as the refusal above: a probe that cannot run is not
# cached in `_AGMSG_JQ_BINARY_OK` (see below), so this also fires every time
# until whatever stopped the probe from running at all is gone.
_sqlite_sync_jq_binary_probe_error() {
  echo "agmsg: could not check whether jq supports -b (binary output); not sending yet" >&2
  echo "agmsg:   $1" >&2
}

_sqlite_sync_require_jq_binary() {
  case "$_AGMSG_JQ_BINARY_OK" in
    yes) return 0 ;;
    no)  _sqlite_sync_jq_binary_refusal; return 1 ;;
  esac
  if ! command -v jq >/dev/null 2>&1; then
    # Not cached: jq showing up later (PATH fixed, disk back) must be re-probed,
    # not stuck behind a stale "no". Said as what it is -- jq is missing --
    # not as a failed check of a jq feature, which is what this used to say.
    echo "agmsg: jq is not installed; remote sync needs it to apply and send messages. Install jq (brew install jq, sudo apt install jq, or winget install jqlang.jq), then retry." >&2
    return 1
  fi
  # ONE jq INVOCATION. ONE ATTEMPT CLASSIFIED, NEVER TWO JUDGED AS IF THEY
  # WERE THE SAME ONE.
  #
  # An earlier version of this function ran jq a second time, after the first
  # attempt's content check failed, purely to read its exit status and stderr
  # for the diagnostic. That is wrong whenever the FIRST attempt is the one
  # that actually failed to start (a transient fork failure, #829's field
  # report) and the SECOND, separate attempt happens to succeed cleanly: the
  # content check sees the second attempt's correct LF output, but nothing
  # about the first attempt's failure was real information about this jq's
  # `-b` support at all -- and the result still got cached as a flat NO
  # (review finding). A probe may only classify the one jq run it actually
  # made.
  #
  # So everything this needs -- the sentinel bytes (CR-exactness matters, see
  # below), whether jq exited 0, and its stderr text if it did not -- comes out
  # of a SINGLE jq call, through a SINGLE stream, with no shared file:
  #
  # The first attempt at getting byte-exact output and a reachable exit status
  # together wrote jq's output to `${TMPDIR}/agmsg-jq-probe.$$` and took the
  # status from the pipeline. `$$` is the PARENT's pid inside a subshell, so
  # concurrent sealers in one process tree shared that path: one removed it
  # while another was still reading, and the driver refused a jq that was
  # fine. `concurrent age-v1 sealers` caught it. Same reasoning about `$$`
  # that was wrong once already (#804).
  #
  # fd 3 carries jq's own stdout through untouched (so the sentinel's bytes,
  # CRLF included if that is what a broken jq writes, survive to the `read`
  # below) while `$( )` on fd 1/2 captures only jq's stderr -- which is plain
  # diagnostic prose, not something that needs byte-exact preservation, so
  # the MSYS `$( )` trailing-CR-drop this file measured does not apply to it.
  # `read`, not `$( )`, is still what jq's own output travels through.
  #
  # Reading it by FIXED POSITION (sentinel line, then ok line, then the
  # marker) breaks the moment jq writes NOTHING: with zero pre-marker lines,
  # a fixed-position read puts the `AGMSG_RC=` marker itself into the
  # "sentinel" slot instead of leaving it empty (measured). So this instead
  # reads lines in a loop and keeps them until it SEES the marker -- which
  # cannot collide with anything jq itself could print, since nothing this
  # probe asks jq to emit starts with that prefix.
  local pre1="" pre2="" n_pre=0 rc_marker="" err_rest="" line
  { while IFS= read -r line; do
      case "$line" in
        AGMSG_RC=*) rc_marker="$line"; break ;;
        *)
          n_pre=$((n_pre + 1))
          if [ "$n_pre" -eq 1 ]; then pre1="$line"; else pre2="$line"; fi
          ;;
      esac
    done
    err_rest="$(cat)"
  } < <(
    {
      local _stderr_text _rc=0 _restore_e=0
      if [[ $- == *e* ]]; then _restore_e=1; fi
      set +e
      _stderr_text="$(printf '{}\n' | jq -b -r '"agmsg-probe"' 2>&1 1>&3)"
      _rc=$?
      [ "$_restore_e" = 1 ] && set -e
      [ "$_rc" -eq 0 ] && printf 'agmsg-ok\n' >&3
      printf 'AGMSG_RC=%d\n' "$_rc" >&3
      printf '%s' "$_stderr_text" >&3
    } 3>&1
  )
  if [ "$rc_marker" = "AGMSG_RC=0" ] && [ "$pre1" = "agmsg-probe" ] && [ "$pre2" = "agmsg-ok" ]; then
    _AGMSG_JQ_BINARY_OK=yes
    return 0
  fi
  local rc="${rc_marker#AGMSG_RC=}"
  if [ -n "$pre1" ] || [ "$rc" = "2" ]; then
    # Output present (jq ran -- whatever came out, correct or CRLF-mangled,
    # proves it executed and wrote something) or rc 2 (jq ran long enough to
    # reject `-b` as an unknown option, measured on jq-1.7.1-apple -- see the
    # block comment above _AGMSG_JQ_BINARY_OK -- and wrote nothing at all).
    # Either way THIS attempt ran and jq's own behavior is what failed it --
    # the #829 refusal, cached, is correct here.
    _AGMSG_JQ_BINARY_OK=no
    _sqlite_sync_jq_binary_refusal
    return 1
  fi
  # No output and not the known rejection code: THIS attempt could not even
  # start, was killed, or exited some other way the two expected cases above
  # don't cover -- "the probe itself did not run", not "this jq lacks -b".
  # Never cached: whatever stopped it may be gone by the next call, which gets
  # its own fresh attempt rather than reusing this one's verdict.
  _sqlite_sync_jq_binary_probe_error "jq -b probe exited ${rc:-unknown}: ${err_rest:-no output}"
  return 1
}

# The roster-mutation kinds this client version accepts, cached for the life
# of this process the same way `_AGMSG_JQ_BINARY_OK` is: one node fork per
# `storage_sync_apply_pull` call (warmed at function scope, below), not one
# per roster-kind message in the page. scripts/internal/wire-kinds.mjs is the
# single definition; this is the only place that shells out to read it.
_AGMSG_ROSTER_KINDS=""
_AGMSG_ROSTER_KINDS_OK=""
_sqlite_sync_roster_kinds() {
  case "$_AGMSG_ROSTER_KINDS_OK" in
    yes) printf '%s' "$_AGMSG_ROSTER_KINDS"; return 0 ;;
    no)  return 1 ;;
  esac
  local node_bin kinds_script
  node_bin="${AGMSG_SYNC_NODE_BIN:-${AGMSG_NODE:-node}}"
  kinds_script="${SKILL_DIR:-}/scripts/internal/wire-kinds-cli.mjs"
  if command -v "$node_bin" >/dev/null 2>&1 && [ -f "$kinds_script" ] &&
     _AGMSG_ROSTER_KINDS="$("$node_bin" "$kinds_script" roster-kinds 2>/dev/null)" &&
     [ -n "$_AGMSG_ROSTER_KINDS" ]; then
    _AGMSG_ROSTER_KINDS_OK=yes
    printf '%s' "$_AGMSG_ROSTER_KINDS"
    return 0
  fi
  _AGMSG_ROSTER_KINDS=""
  _AGMSG_ROSTER_KINDS_OK=no
  return 1
}

# EVERY jq invocation in this driver goes through this wrapper, not `jq`
# directly. #829's fix covered only the two values this driver SENDS through a
# final `| @tsv` stage; #968 found a value this driver RECEIVES -- `roster_seqs`,
# read via a plain `jq -r` -- carrying the same Windows CRLF into a caller that
# then rejected it as non-canonical. The defect was never "the wrong flag on one
# call", it was "no single place forces the flag", so a wrapper is the fix: a
# future call site cannot forget `-b` because it never has occasion to spell out
# `jq` at all.
#
# `_sqlite_sync_require_jq_binary` is cheap to call on every invocation: its
# result is cached in `_AGMSG_JQ_BINARY_OK` after the first probe, so this adds
# one `case` and nothing else once resolved. Call sites that already had an
# explicit `_sqlite_sync_require_jq_binary || return N` earlier in the same
# function (placed there to fail before anything is reserved or written) keep
# that check -- it is now redundant with this wrapper's own check, not wrong.
_sqlite_sync_jq() {
  _sqlite_sync_require_jq_binary || return 1
  jq -b "$@"
}

# <team> is the storage selector, threaded from the contract that called us.
# The change counter the read-state step compares instead of re-reading the whole history.
#
# sync_read_dirty holds, per team, two numbers that triggers in the STORE raise on every write the
# frontier walk reads:
#   n      any such write (a new row, a status or mapping update, a delete, a read mark moving);
#   n_low  the writes that could LOWER a member's answer: an update or delete of a held row at or
#          below the binding's transport cursor, a row that arrives there, a read cursor that moves
#          back, an event removed. (The cleanup that removes an imported row whose identical
#          mapping stays is not one: the sequence is held by the mapping before and after.) A new message above the cursor, a read mark moving forward and
#          the cursor itself moving forward can only raise an answer or leave it, so they raise n
#          only.
# The triggers live in the store file, so an older install that writes to it raises them too. A
# trigger is created only when it is missing, and it never changes what the write itself does.
_sqlite_sync_read_dirty_schema() {
  local _roster_cols
  _roster_cols="$(agmsg_sqlite "$1" "
    CREATE TABLE IF NOT EXISTS sync_read_dirty (
      local_team TEXT PRIMARY KEY,
      n INTEGER NOT NULL DEFAULT 0,
      n_low INTEGER NOT NULL DEFAULT 0,
      skips INTEGER NOT NULL DEFAULT 0
    );
    -- A member the frontier walk stopped at a first bad sequence, kept so a changed cycle need not walk
    -- the history above that member's base again. One row per member; written in the same short write
    -- as the answer and used only while the mark of that write is still current (see the read step).
    CREATE TABLE IF NOT EXISTS sync_read_pin (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      member_id TEXT NOT NULL,
      agent TEXT NOT NULL,
      bad INTEGER NOT NULL,
      kind TEXT NOT NULL CHECK(kind IN ('own','global')),
      msg_id TEXT,
      local_position INTEGER,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,member_id)
    );
    CREATE TABLE IF NOT EXISTS sync_read_mark (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      algo TEXT NOT NULL,
      n INTEGER NOT NULL,
      n_low INTEGER NOT NULL,
      ctx TEXT NOT NULL,
      ctx_raw TEXT NOT NULL DEFAULT '',
      roster TEXT NOT NULL DEFAULT '',
      runs INTEGER NOT NULL DEFAULT 1,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation)
    );
    -- The range reads of the frontier step go through these, so the cost of a cycle follows the
    -- span above the slowest member's base and not the length of the history. The expressions
    -- are the ones the queries use, character for character.
    CREATE INDEX IF NOT EXISTS sync_quarantine_seq_int ON sync_quarantine(
      local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
      CAST(server_seq AS INTEGER));
    CREATE INDEX IF NOT EXISTS sync_messages_seq_int ON sync_messages(
      local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
      CAST(server_seq AS INTEGER)) WHERE server_seq IS NOT NULL;
    CREATE INDEX IF NOT EXISTS sync_read_aliases_null ON sync_read_aliases(
      local_team,server_instance_id,remote_team_id,protocol_version,driver_generation)
      WHERE server_seq IS NULL;
    CREATE INDEX IF NOT EXISTS sync_read_aliases_seq ON sync_read_aliases(
      local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,agent,
      CAST(server_seq AS INTEGER)) WHERE server_seq IS NOT NULL;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_ins_low AFTER INSERT ON sync_quarantine
    WHEN CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_ins AFTER INSERT ON sync_quarantine
    WHEN CAST(NEW.server_seq AS INTEGER) > COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_ins_low AFTER INSERT ON sync_messages
    WHEN NEW.server_seq IS NOT NULL AND CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_ins AFTER INSERT ON sync_messages
    WHEN NEW.server_seq IS NULL OR CAST(NEW.server_seq AS INTEGER) > COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_upd_low AFTER UPDATE ON sync_quarantine
    WHEN (NEW.server_seq IS NOT NULL AND CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)) OR (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_upd AFTER UPDATE ON sync_quarantine
    WHEN NOT ((NEW.server_seq IS NOT NULL AND CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)) OR (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807)))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_del_low AFTER DELETE ON sync_quarantine
    WHEN NOT (OLD.status IN ('imported','reconciled') AND EXISTS(SELECT 1 FROM sync_messages m
        WHERE m.server_instance_id=OLD.server_instance_id AND m.remote_team_id=OLD.remote_team_id
          AND m.protocol_version=OLD.protocol_version AND m.wire_id=OLD.wire_id
          AND m.server_seq=OLD.server_seq))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_del AFTER DELETE ON sync_quarantine
    WHEN OLD.status IN ('imported','reconciled') AND EXISTS(SELECT 1 FROM sync_messages m
        WHERE m.server_instance_id=OLD.server_instance_id AND m.remote_team_id=OLD.remote_team_id
          AND m.protocol_version=OLD.protocol_version AND m.wire_id=OLD.wire_id
          AND m.server_seq=OLD.server_seq)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_upd_low AFTER UPDATE ON sync_messages
    WHEN (NEW.server_seq IS NOT NULL AND CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)) OR (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_upd AFTER UPDATE ON sync_messages
    WHEN NOT ((NEW.server_seq IS NOT NULL AND CAST(NEW.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=NEW.local_team AND b.server_instance_id=NEW.server_instance_id
         AND b.remote_team_id=NEW.remote_team_id AND b.protocol_version=NEW.protocol_version
         AND b.driver_generation=NEW.driver_generation),9223372036854775807)) OR (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807)))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_del_low AFTER DELETE ON sync_messages
    WHEN (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_del AFTER DELETE ON sync_messages
    WHEN NOT (OLD.server_seq IS NOT NULL AND CAST(OLD.server_seq AS INTEGER) <= COALESCE((SELECT CAST(b.transport_cursor AS INTEGER)
        FROM sync_bindings b WHERE b.local_team=OLD.local_team AND b.server_instance_id=OLD.server_instance_id
         AND b.remote_team_id=OLD.remote_team_id AND b.protocol_version=OLD.protocol_version
         AND b.driver_generation=OLD.driver_generation),9223372036854775807))
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_e_read AFTER INSERT ON events WHEN NEW.type='message_read'
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_e_del AFTER DELETE ON events
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_c_ins AFTER INSERT ON read_cursors
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_c_upd_up AFTER UPDATE ON read_cursors
    WHEN NEW.local_position > OLD.local_position AND NEW.team IS OLD.team AND NEW.agent IS OLD.agent
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_c_upd_low AFTER UPDATE ON read_cursors
    WHEN NEW.local_position < OLD.local_position OR NEW.team IS NOT OLD.team OR NEW.agent IS NOT OLD.agent
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_c_moved AFTER UPDATE ON read_cursors
    WHEN OLD.team IS NOT NEW.team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_q_moved AFTER UPDATE ON sync_quarantine
    WHEN OLD.local_team IS NOT NEW.local_team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_m_moved AFTER UPDATE ON sync_messages
    WHEN OLD.local_team IS NOT NEW.local_team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_b_moved AFTER UPDATE ON sync_bindings
    WHEN OLD.local_team IS NOT NEW.local_team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rm_ins AFTER INSERT ON sync_read_members
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rm_up AFTER UPDATE ON sync_read_members
    WHEN CAST(NEW.remote_server_seq AS INTEGER) > CAST(OLD.remote_server_seq AS INTEGER) AND NEW.member_id IS OLD.member_id AND NEW.local_team IS OLD.local_team AND NEW.agent IS OLD.agent AND NEW.remote_agent IS OLD.remote_agent AND NEW.active IS OLD.active AND NEW.name_mismatch IS OLD.name_mismatch
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rm_upd AFTER UPDATE ON sync_read_members
    WHEN NOT (CAST(NEW.remote_server_seq AS INTEGER) > CAST(OLD.remote_server_seq AS INTEGER) AND NEW.member_id IS OLD.member_id AND NEW.local_team IS OLD.local_team AND NEW.agent IS OLD.agent AND NEW.remote_agent IS OLD.remote_agent AND NEW.active IS OLD.active AND NEW.name_mismatch IS OLD.name_mismatch)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rm_del AFTER DELETE ON sync_read_members
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rm_moved AFTER UPDATE ON sync_read_members
    WHEN OLD.local_team IS NOT NEW.local_team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rp_ins AFTER INSERT ON sync_read_prepared
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rp_upd AFTER UPDATE ON sync_read_prepared
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rp_del AFTER DELETE ON sync_read_prepared
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_rp_moved AFTER UPDATE ON sync_read_prepared
    WHEN OLD.local_team IS NOT NEW.local_team
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_c_del AFTER DELETE ON read_cursors
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_b_up AFTER UPDATE OF transport_cursor ON sync_bindings
    WHEN CAST(NEW.transport_cursor AS INTEGER) > CAST(OLD.transport_cursor AS INTEGER)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,0)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_b_down AFTER UPDATE OF transport_cursor ON sync_bindings
    WHEN CAST(NEW.transport_cursor AS INTEGER) < CAST(OLD.transport_cursor AS INTEGER)
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(NEW.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    CREATE TRIGGER IF NOT EXISTS sync_read_dirty_b_del AFTER DELETE ON sync_bindings
    BEGIN INSERT INTO sync_read_dirty(local_team,n,n_low) VALUES(OLD.local_team,1,1)
      ON CONFLICT(local_team) DO UPDATE SET n=n+1,n_low=n_low+1; END;
    -- Read back by the check below, in this same call, so an up-to-date store costs no extra process.
    SELECT count(*) FROM pragma_table_info('sync_read_mark') WHERE name='roster';
  " 2>/dev/null)" || return $?
  _roster_cols="${_roster_cols//$'\r'/}"
  _roster_cols="${_roster_cols##*$'\n'}"
  # A mark table made by the build that only had the idle skip has no roster column: add it, keeping
  # its rows (their algorithm tag no longer matches, so the next cycle works the answer out once).
  if [ "$_roster_cols" = 0 ]; then
    if ! agmsg_sqlite "$1" "ALTER TABLE sync_read_mark ADD COLUMN roster TEXT NOT NULL DEFAULT '';" >/dev/null 2>&1; then
      # Two processes upgrading the same store at once: the loser's ALTER fails because the winner
      # added the column. Look again before calling it a failure.
      _roster_cols="$(agmsg_sqlite "$1" "SELECT count(*) FROM pragma_table_info('sync_read_mark') WHERE name='roster';" 2>/dev/null)" || return 1
      _roster_cols="${_roster_cols//$'\r'/}"
      [ "$_roster_cols" = 1 ] || return 1
    fi
  fi
}

# Bumped whenever the sync schema below changes (tests/test_sqlite_sync_schema_rev.bats holds a
# checksum of the functions that make it, so a change without a bump fails there). A store whose
# storage revision and sync revision are both current, and which has a generation, skips the whole
# step with one read; anything else (no stamp, another number, a failed read) runs it as before.
# The stamp is written only after every statement of the step has succeeded, so a store never
# carries the current number over an older schema.
_SQLITE_SYNC_SCHEMA_REV=1
# Set by the step in this process, so later calls in the same driver process cost nothing, and the
# generation it read is reused by _sqlite_sync_generation. Only inside a driver process, which is one
# operation (_AGMSG_PARTITION_PROCESS_CACHE=1, set by storage-sync-driver.sh): any longer-lived shell
# looks at the store again on every call.
_SQLITE_SYNC_SCHEMA_DB=
_SQLITE_SYNC_GENERATION=

_sqlite_sync_schema() {
  command -v jq >/dev/null 2>&1 || {
    echo "agmsg: Stage-1 sync requires jq" >&2
    return 10
  }
  local db fast
  db="$(_sqlite_db "$1")"
  if [ "${_AGMSG_PARTITION_PROCESS_CACHE:-0}" = 1 ] && [ "$_SQLITE_SYNC_SCHEMA_DB" = "$db" ]; then
    return 0
  fi
  if [ -f "$db" ]; then
    fast="$(agmsg_sqlite "$db" "SELECT (SELECT user_version FROM pragma_user_version)||' '||
      COALESCE((SELECT value FROM storage_metadata WHERE key='sync_schema_rev'),'-')||' '||
      COALESCE((SELECT generation FROM sync_store_metadata WHERE singleton=1),'');" 2>/dev/null)" || fast=""
    fast="${fast//$'\r'/}"
    case "$fast" in
      "$_AGMSG_STORAGE_SCHEMA_REV $_SQLITE_SYNC_SCHEMA_REV "?*)
        _SQLITE_SYNC_GENERATION="${fast#"$_AGMSG_STORAGE_SCHEMA_REV $_SQLITE_SYNC_SCHEMA_REV "}"
        _SQLITE_SYNC_SCHEMA_DB="$db"
        return 0 ;;
    esac
  fi
  _sqlite_sync_schema_apply "$1" "$db"
}

# The full schema step: run when the store's stamp does not match (see _SQLITE_SYNC_SCHEMA_REV).
_sqlite_sync_schema_apply() {
  storage_init "$1" >/dev/null || { _sqlite_sync_why; return 13; }
  local db="$2" generation members_cols
  members_cols="$(agmsg_sqlite "$db" "
    CREATE TABLE IF NOT EXISTS sync_store_metadata (
      singleton INTEGER PRIMARY KEY CHECK(singleton=1),
      generation TEXT NOT NULL UNIQUE
    );
    CREATE TABLE IF NOT EXISTS sync_bindings (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      push_cursor INTEGER NOT NULL DEFAULT 0,
      transport_cursor TEXT NOT NULL DEFAULT '0',
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation)
    );
    CREATE TABLE IF NOT EXISTS sync_messages (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      local_position INTEGER NOT NULL,
      local_id TEXT NOT NULL,
      wire_id TEXT NOT NULL,
      envelope_v INTEGER NOT NULL,
      cipher TEXT NOT NULL,
      key_id TEXT,
      blob TEXT NOT NULL,
      server_seq TEXT,
      direction TEXT NOT NULL CHECK(direction IN ('push','pull')),
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,local_position),
      UNIQUE(server_instance_id,remote_team_id,protocol_version,wire_id)
    );
    -- The one lookup on this table that the UNIQUE above cannot serve: the
    -- apply conflict guard asks whether a server_seq is already mapped to a
    -- DIFFERENT wire id, so it comes in by (binding, server_seq). Without
    -- this index that guard walked every row of the binding and fetched each
    -- one (rows carry the wire blob), once per imported message: 68.6 ms per
    -- message on a 21,471-row store, 73 percent of the import batch, and the
    -- reason import time grew with the store (#910). sync_quarantine already
    -- has the equivalent path as its second UNIQUE constraint.
    CREATE INDEX IF NOT EXISTS sync_messages_server_seq
      ON sync_messages(server_instance_id,remote_team_id,protocol_version,server_seq);
    CREATE TABLE IF NOT EXISTS sync_quarantine (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      server_seq TEXT NOT NULL,
      wire_id TEXT NOT NULL,
      server_received_at TEXT NOT NULL,
      envelope_v INTEGER NOT NULL,
      cipher TEXT NOT NULL,
      key_id TEXT,
      blob TEXT NOT NULL,
      status TEXT NOT NULL,
      policy_revision TEXT,
      local_security_revision TEXT,
      reason TEXT,
      PRIMARY KEY(server_instance_id,remote_team_id,protocol_version,wire_id),
      UNIQUE(server_instance_id,remote_team_id,protocol_version,server_seq)
    );
    CREATE TABLE IF NOT EXISTS sync_conflicts (
      conflict_id INTEGER PRIMARY KEY AUTOINCREMENT,
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      server_seq TEXT NOT NULL,
      wire_id TEXT NOT NULL,
      envelope_v INTEGER NOT NULL,
      cipher TEXT NOT NULL,
      key_id TEXT,
      blob TEXT NOT NULL,
      reason TEXT NOT NULL,
      observed_at TEXT NOT NULL,
      UNIQUE(server_instance_id,remote_team_id,protocol_version,
             server_seq,wire_id,reason)
    );
    CREATE TABLE IF NOT EXISTS sync_resync_audits (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      expected_transport_cursor TEXT NOT NULL,
      accepted_floor TEXT NOT NULL,
      gap_start TEXT NOT NULL,
      gap_end TEXT NOT NULL,
      reason TEXT NOT NULL CHECK(reason='retention-gap-accepted'),
      accepted_at TEXT NOT NULL,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,accepted_floor)
    );
    CREATE TABLE IF NOT EXISTS sync_read_members (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      member_id TEXT NOT NULL,
      agent TEXT NOT NULL,
      remote_agent TEXT NOT NULL,
      active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1)),
      name_mismatch INTEGER NOT NULL DEFAULT 0 CHECK(name_mismatch IN (0,1)),
      blocked_reason TEXT,
      blocked_frontier TEXT,
      blocked_limit INTEGER,
      remote_server_seq TEXT NOT NULL DEFAULT '0',
      min_available_seq TEXT NOT NULL DEFAULT '0',
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,member_id),
      UNIQUE(local_team,server_instance_id,remote_team_id,
             protocol_version,driver_generation,agent)
    );
    CREATE TABLE IF NOT EXISTS sync_read_remote_exact (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      member_id TEXT NOT NULL,
      wire_id TEXT NOT NULL,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,member_id,wire_id)
    );
    CREATE TABLE IF NOT EXISTS sync_read_aliases (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      agent TEXT NOT NULL,
      local_id TEXT NOT NULL,
      wire_id TEXT NOT NULL,
      server_seq TEXT,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,agent,local_id),
      UNIQUE(server_instance_id,remote_team_id,protocol_version,agent,wire_id)
    );
    -- Remote read state as covered ranges of server_seq (feature read-state-ranges): the union of
    -- every range the server confirmed for a member, coalesced. A covered sequence makes the
    -- message read for that member when it is addressed to the member.
    CREATE TABLE IF NOT EXISTS sync_read_ranges (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      member_id TEXT NOT NULL,
      lo INTEGER NOT NULL CHECK(lo>=0),
      hi INTEGER NOT NULL,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,member_id,lo),
      CHECK(hi>=lo)
    );
    CREATE TABLE IF NOT EXISTS sync_read_prepared (
      local_team TEXT NOT NULL,
      server_instance_id TEXT NOT NULL,
      remote_team_id TEXT NOT NULL,
      protocol_version INTEGER NOT NULL,
      driver_generation TEXT NOT NULL,
      member_id TEXT NOT NULL,
      server_seq TEXT NOT NULL,
      PRIMARY KEY(local_team,server_instance_id,remote_team_id,
                  protocol_version,driver_generation,member_id)
    );
    -- Read back by the checks below, in this same call, so an up-to-date store costs no extra process.
    SELECT (SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name='remote_agent')
      || ' ' || (SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name='blocked_frontier');
  " 2>/dev/null)" || { _sqlite_sync_why; return 13; }
  members_cols="${members_cols//$'\r'/}"
  members_cols="${members_cols##*$'\n'}"
  local blocked_cols="${members_cols#* }"
  members_cols="${members_cols%% *}"
  _sqlite_sync_read_dirty_schema "$db" || { _sqlite_sync_why; return 13; }
  if [ "$members_cols" = 0 ]; then
    if ! agmsg_sqlite "$db" "BEGIN IMMEDIATE;
      ALTER TABLE sync_read_members ADD COLUMN remote_agent TEXT NOT NULL DEFAULT '';
      ALTER TABLE sync_read_members ADD COLUMN name_mismatch INTEGER NOT NULL DEFAULT 0
        CHECK(name_mismatch IN (0,1));
      ALTER TABLE sync_read_members ADD COLUMN blocked_reason TEXT;
      UPDATE sync_read_members SET remote_agent=agent;
      COMMIT;" >/dev/null 2>&1; then
      # Two processes doing their first run at once: the loser's ALTER fails because the winner
      # added the columns (the whole block then rolls back). Look again before calling it a failure.
      members_cols="$(agmsg_sqlite "$db" "SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name='remote_agent';" 2>/dev/null)" ||
        { _sqlite_sync_why; return 13; }
      members_cols="${members_cols//$'\r'/}"
      [ "$members_cols" = 1 ] || { _sqlite_sync_why; return 13; }
    fi
  fi
  # Where a member's read state was when the server refused it, and the limit the server named
  # (#2467). A store made before these columns may already hold a refused member: its stored answer
  # is set aside, so the next cycle works the answer out once and that member is looked at again.
  if [ "$blocked_cols" = 0 ]; then
    if ! agmsg_sqlite "$db" "BEGIN IMMEDIATE;
      ALTER TABLE sync_read_members ADD COLUMN blocked_frontier TEXT;
      ALTER TABLE sync_read_members ADD COLUMN blocked_limit INTEGER;
      UPDATE sync_read_mark SET algo='' WHERE local_team IN
        (SELECT local_team FROM sync_read_members WHERE blocked_reason='read-state-limit-exceeded');
      COMMIT;" >/dev/null 2>&1; then
      # Two processes upgrading the same store at once: the loser's ALTER fails because the winner
      # added the columns. Look again before calling it a failure.
      blocked_cols="$(agmsg_sqlite "$db" "SELECT count(*) FROM pragma_table_info('sync_read_members') WHERE name='blocked_frontier';" 2>/dev/null)" ||
        { _sqlite_sync_why; return 13; }
      blocked_cols="${blocked_cols//$'\r'/}"
      [ "$blocked_cols" = 1 ] || { _sqlite_sync_why; return 13; }
    fi
  fi
  generation=$(agmsg_sqlite "$db" \
    "SELECT generation FROM sync_store_metadata WHERE singleton=1;" 2>/dev/null | LC_ALL=C tr -d '\r')
  if [ -z "$generation" ]; then
    generation=$(_sqlite_sync_uuid4) || { _sqlite_sync_why; return 13; }
    agmsg_sqlite "$db" "INSERT OR IGNORE INTO sync_store_metadata(singleton,generation)
      VALUES(1,'$(_sqlite_lit "$generation")');" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
    generation=$(agmsg_sqlite "$db" \
      "SELECT generation FROM sync_store_metadata WHERE singleton=1;" 2>/dev/null | LC_ALL=C tr -d '\r')
    [ -n "$generation" ] || { _sqlite_sync_why; return 13; }
  fi
  agmsg_sqlite "$db" "INSERT OR REPLACE INTO storage_metadata(key,value)
    VALUES('sync_schema_rev','$_SQLITE_SYNC_SCHEMA_REV');" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
  _SQLITE_SYNC_GENERATION="$generation"
  _SQLITE_SYNC_SCHEMA_DB="$db"
}

# Read-only cursor/audit lookup for explicit retention-gap recovery. This
# deliberately does not call _sqlite_sync_schema or initialize a binding.
storage_sync_resync_status() {
  local team="$1" server="$2" remote="$3" protocol="$4" floor="$5"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_sequence "$floor" || { _sqlite_sync_why; return 13; }
  local db tl generation table_count
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  [ -f "$db" ] || { _sqlite_sync_why; return 13; }
  table_count=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master
    WHERE type='table' AND name IN ('sync_store_metadata','sync_bindings','sync_resync_audits');" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  [ "$table_count" = 3 ] || { _sqlite_sync_why; return 13; }
  generation=$(agmsg_sqlite "$db" "SELECT generation FROM sync_store_metadata WHERE singleton=1;" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  [ -n "$generation" ] || { _sqlite_sync_why; return 13; }
  local output
  output=$(_sqlite_data "$team" "SELECT json_object(
      'type','sync_resync_status','driver_generation',b.driver_generation,
      'transport_cursor',b.transport_cursor,'audit',CASE WHEN a.accepted_floor IS NULL
        THEN NULL ELSE json_object(
          'expected_transport_cursor',a.expected_transport_cursor,
          'accepted_floor',a.accepted_floor,'gap_start',a.gap_start,
          'gap_end',a.gap_end,'reason',a.reason) END)
    FROM sync_bindings b LEFT JOIN sync_resync_audits a
      ON a.local_team=b.local_team AND a.server_instance_id=b.server_instance_id
     AND a.remote_team_id=b.remote_team_id AND a.protocol_version=b.protocol_version
     AND a.driver_generation=b.driver_generation AND a.accepted_floor='$floor'
    WHERE b.local_team='$tl' AND b.server_instance_id='$server'
      AND b.remote_team_id='$remote' AND b.protocol_version=$protocol
      AND b.driver_generation='$(_sqlite_lit "$generation")';") || { _sqlite_sync_why; return 13; }
  [ -n "$output" ] || { _sqlite_sync_why; return 13; }
  printf '%s\n' "$output"
}

# Atomically records an operator-accepted unavailable interval and advances
# only the pull transport cursor.
storage_sync_resync() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  local line expected floor current reason generation db tl gap_start node_bin strict_parser
  node_bin="${AGMSG_SYNC_NODE_BIN:-${AGMSG_NODE:-node}}"
  strict_parser="$SKILL_DIR/scripts/internal/strict-jsonl-cli.mjs"
  command -v "$node_bin" >/dev/null 2>&1 && [ -f "$strict_parser" ] || return 10
  # AFTER the node/parser check, unlike the other entries in this file.
  # `storage_sync_resync` answers 10 for "no node, no strict parser" and 13 for
  # everything else, and callers tell those apart. Resolving jq first would turn
  # a missing node into a 13 whenever the jq also lacked `-b` -- measured: 10
  # before this commit, 13 with the gate placed first. The gate buys an earlier,
  # clearer refusal; it does not get to outrank an existing return code.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  line=$("$node_bin" "$strict_parser" current_seq expected_transport_cursor \
    min_available_seq reason type) || { _sqlite_sync_why; return 13; }
  printf '%s\n' "$line" | _sqlite_sync_jq -e '
    (keys == ["current_seq","expected_transport_cursor","min_available_seq","reason","type"])
    and .type == "sync_resync" and .reason == "retention-gap-accepted"
    and (.expected_transport_cursor|type)=="string"
    and (.min_available_seq|type)=="string" and (.current_seq|type)=="string"' \
    >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
  expected=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.expected_transport_cursor')
  floor=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.min_available_seq')
  current=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.current_seq')
  reason=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.reason')
  _sqlite_sync_sequence "$expected" && _sqlite_sync_sequence "$floor" &&
    _sqlite_sync_sequence "$current" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_decimal_le "$expected" "$floor" && [ "$expected" != "$floor" ] || { _sqlite_sync_why; return 13; }
  _sqlite_sync_decimal_le "$floor" "$current" || { _sqlite_sync_why; return 13; }
  gap_start=$((10#$expected + 1))
  _sqlite_sync_sequence "$gap_start" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  generation=$(_sqlite_sync_generation "$team"); db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"

  agmsg_sqlite "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE resync_assert(ok INTEGER CHECK(ok=1));
    INSERT INTO resync_assert SELECT CASE WHEN COUNT(*)=1 THEN 1 ELSE 0 END
      FROM sync_bindings WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$(_sqlite_lit "$generation")'
       AND transport_cursor='$expected';
    INSERT INTO sync_resync_audits
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,expected_transport_cursor,accepted_floor,gap_start,
       gap_end,reason,accepted_at)
    VALUES('$tl','$server','$remote',$protocol,'$(_sqlite_lit "$generation")',
      '$expected','$floor','$gap_start','$floor','$reason',
      strftime('%Y-%m-%dT%H:%M:%fZ','now'));
    UPDATE sync_bindings SET transport_cursor='$floor'
     WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$(_sqlite_lit "$generation")'
       AND transport_cursor='$expected';
    COMMIT;" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }

  _sqlite_data "$team" "SELECT json_object(
      'type','sync_resync_result','driver_generation',driver_generation,
      'expected_transport_cursor',expected_transport_cursor,
      'transport_cursor',accepted_floor,'accepted_floor',accepted_floor,
      'gap_start',gap_start,'gap_end',gap_end,'reason',reason)
    FROM sync_resync_audits WHERE local_team='$tl' AND server_instance_id='$server'
      AND remote_team_id='$remote' AND protocol_version=$protocol
      AND driver_generation='$(_sqlite_lit "$generation")' AND accepted_floor='$floor';"
}

# <team> is the storage selector, threaded from the contract that called us.
_sqlite_sync_generation() {
  local db; db="$(_sqlite_db "$1")"
  if [ "${_AGMSG_PARTITION_PROCESS_CACHE:-0}" = 1 ] && [ -n "$_SQLITE_SYNC_GENERATION" ] &&
     [ "$_SQLITE_SYNC_SCHEMA_DB" = "$db" ]; then
    printf '%s\n' "$_SQLITE_SYNC_GENERATION"
    return 0
  fi
  agmsg_sqlite "$db" \
    "SELECT generation FROM sync_store_metadata WHERE singleton=1;" | LC_ALL=C tr -d '\r'
}

# Legacy rows live in `messages`, which predates the event log and which nothing
# writes any more. The push candidate query reads `events` only, so a team whose
# history is entirely legacy would connect and upload nothing -- silently, since
# an empty page is a normal answer. This projects those rows into the event log
# once, per team, at the moment that team first prepares a push.
#
# The synthesized seq is `id - _AGMSG_LEGACY_SEQ_OFFSET`, which is negative and
# therefore below every existing position. That single choice satisfies all
# three things the position has to be at once:
#
#   collision-free  existing seq values are the positive AUTOINCREMENT space
#   stable          it is a pure function of the legacy row id, so a re-run
#                   reproduces it and the wire id reserved against it in
#                   sync_messages stays valid
#   ordered         legacy ids ascend, so the projected history sorts ahead of
#                   every event that already exists -- chronologically correct
#
# It also leaves read state alone. `read_cursors.local_position` holds positive
# values and the unread query asks for `seq > cursor`, so projected rows are
# below every cursor and stay delivered, which is what the phase-3 adoption
# already decided about them.
#
# Explicit negative rowids do not disturb AUTOINCREMENT: sqlite_sequence keeps
# the high-water it had, so the delivery tip (which reads it) is unaffected.
_AGMSG_LEGACY_SEQ_OFFSET=1000000000

_sqlite_sync_project_legacy() {
  local team="$1" db tl done_marker max_id
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"

  done_marker=$(agmsg_sqlite "$db" "SELECT value FROM storage_metadata
    WHERE key='legacy_push_projected_v1';" 2>/dev/null | LC_ALL=C tr -d '\r')
  [ -z "$done_marker" ] || return 0

  # A legacy id at or above the offset would project to a NON-negative seq and
  # collide with the live space. Refuse rather than corrupt: this is a constant
  # chosen to sit far above any real store, and "far above" is an assumption
  # worth failing on rather than assuming quietly.
  max_id=$(agmsg_sqlite "$db" "SELECT COALESCE(MAX(id),0) FROM messages
    WHERE team='$tl';" 2>/dev/null | LC_ALL=C tr -d '\r')
  case "$max_id" in ''|*[!0-9]*) max_id=0 ;; esac
  if [ "$max_id" -ge "$_AGMSG_LEGACY_SEQ_OFFSET" ]; then
    echo "agmsg: legacy message id $max_id exceeds the projection offset" >&2
    _sqlite_sync_why; return 13
  fi

  agmsg_sqlite "$db" "
    INSERT INTO events(seq,type,id,team,from_agent,to_agent,body,at,legacy_id)
      SELECT m.id - $_AGMSG_LEGACY_SEQ_OFFSET,'message_sent',CAST(m.id AS TEXT),
             m.team,m.from_agent,m.to_agent,m.body,m.created_at,
             -- Record which legacy row this event IS. The readers dedupe on
             -- events.legacy_id = messages.id, so a projected row without it is
             -- returned from both branches -- the same duplicate the mirror
             -- exists to avoid, arriving from the other direction (#689).
             m.id
        FROM messages m
       WHERE m.team='$tl'
         AND NOT EXISTS(SELECT 1 FROM events e
                         WHERE e.seq=m.id - $_AGMSG_LEGACY_SEQ_OFFSET)
         -- Never project a row this store wrote as the legacy copy of an event
         -- it already has (#689). Every message is now written to both tables,
         -- so without this the projection would put the mirror back into the
         -- event log as a SECOND event -- different id, different seq, no link
         -- to the first -- and the rewind below would push that duplicate to
         -- the server and on to every other machine.
         AND NOT EXISTS(SELECT 1 FROM events e2 WHERE e2.legacy_id = m.id);
    INSERT OR REPLACE INTO storage_metadata(key,value)
      VALUES('legacy_push_projected_v1','1');" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
}

# Bindings default their push cursor to 0, which is above the projected space,
# so a team with legacy history would prepare zero candidates. Lower the cursor
# to just under the oldest projected position -- for a team with no legacy rows
# the subquery is NULL and this leaves the cursor exactly where it was.
#
# Lowering an already-advanced cursor is safe: both the candidate query and the
# emission filter on `server_seq IS NULL`, so rows the server already
# acknowledged are skipped rather than resent. The cost is a wider scan.
_sqlite_sync_rewind_to_legacy() {
  local team="$1" db tl
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  agmsg_sqlite "$db" "
    UPDATE sync_bindings
       SET push_cursor = MIN(push_cursor,
             COALESCE((SELECT MIN(seq)-1 FROM events
                        WHERE type='message_sent' AND team='$tl' AND seq<0),
                      push_cursor))
     WHERE local_team='$tl'
       AND NOT EXISTS (SELECT 1 FROM storage_metadata
                        WHERE key='sync_start_after:'||server_instance_id||':'||
                                  remote_team_id||':'||protocol_version);" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
}

_sqlite_sync_ensure_binding() {
  local team="$1" server="$2" remote="$3" protocol="$4" generation="$5" db tl
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  # Looked up first: an INSERT OR IGNORE that finds the row still asks for the writer lock, and a
  # cycle that has nothing to write must not wait behind someone who has it.
  [ "$(agmsg_sqlite "$db" "SELECT 1 FROM sync_bindings WHERE local_team='$tl'
    AND server_instance_id='$server' AND remote_team_id='$remote' AND protocol_version=$protocol
    AND driver_generation='$generation';" 2>/dev/null | LC_ALL=C tr -d '\r')" = 1 ] && return 0
  agmsg_sqlite "$db" "INSERT OR IGNORE INTO sync_bindings
    (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation)
    VALUES('$tl','$server','$remote',$protocol,'$generation');" \
    >/dev/null 2>&1
}

# The highest local message position this team holds, as a decimal (0 when it
# has none). Read before a connection is approved, so that "start from now" can
# mean "from the moment the command began" and not "from the moment the
# approval arrived": a message written while the user is still approving is
# newer than the command and is sent.
storage_sync_history_position() {
  local team="$1" db tl pos
  _sqlite_sync_schema "$team" || return $?
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  pos="$(agmsg_sqlite "$db" "SELECT COALESCE(MAX(seq),0) FROM events
          WHERE type='message_sent' AND team='$tl';" 2>/dev/null)" || { _sqlite_sync_why; return 13; }
  case "$pos" in ''|*[!0-9-]*) _sqlite_sync_why; return 13 ;; esac
  printf '%s\n' "$pos"
}

# How many messages the team holds on this machine (the ones a connect that starts from now leaves here).
storage_sync_history_count() {
  local team="$1" db tl n
  _sqlite_sync_schema "$team" || return $?
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  n="$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM events WHERE type='message_sent' AND team='$tl';" 2>/dev/null)" || { _sqlite_sync_why; return 13; }
  case "$n" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac
  printf '%s\n' "$n"
}

# Where this binding's local history begins, for `history --before`: the
# transport cursor, the lowest server sequence this machine holds (pulled or
# pushed, importable or quarantined) with the date it carries, and the lowest
# sequence an earlier --before already fetched. A page of older history can land
# only roster or key events, which are not stored as messages, so the held
# minimum alone would not move and the next --before would ask for the same
# page; the marker is what lets it walk back.
storage_sync_history_bound() {
  local team="$1" server="$2" remote="$3" protocol="$4" generation tl out key db tables empty
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Read only, and without the schema pass every writing operation makes: a store
  # that was never synced has no history to report, and says so.
  empty='{"type":"sync_history_bound","transport_cursor":"0","held_low":null,"held_low_at":null,"marker":null}'
  db="$(_sqlite_db "$team")"
  if [ ! -f "$db" ]; then printf '%s\n' "$empty"; return 0; fi
  tables=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN
    ('sync_store_metadata','sync_bindings','sync_messages','sync_quarantine','events','storage_metadata');" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  if [ "$tables" != 6 ]; then printf '%s\n' "$empty"; return 0; fi
  generation=$(agmsg_sqlite "$db" "SELECT generation FROM sync_store_metadata WHERE singleton=1;" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  [ -n "$generation" ] || { printf '%s\n' "$empty"; return 0; }
  generation="$(_sqlite_lit "$generation")"
  tl="$(_sqlite_lit "$team")"; key="sync_history_low:$server:$remote:$protocol"
  out=$(_sqlite_data "$team" "SELECT json_object('type','sync_history_bound',
      'transport_cursor',COALESCE((SELECT transport_cursor FROM sync_bindings
         WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
           AND protocol_version=$protocol AND driver_generation='$generation'),'0'),
      'held_low',(SELECT CAST(MIN(CAST(q AS INTEGER)) AS TEXT) FROM (
         SELECT server_seq AS q FROM sync_messages WHERE local_team='$tl'
           AND server_instance_id='$server' AND remote_team_id='$remote' AND protocol_version=$protocol
         UNION ALL
         SELECT server_seq FROM sync_quarantine WHERE local_team='$tl'
           AND server_instance_id='$server' AND remote_team_id='$remote' AND protocol_version=$protocol)),
      'held_low_at',(SELECT x.at FROM (
         SELECT CAST(m.server_seq AS INTEGER) AS q, e.at AS at FROM sync_messages m
           JOIN events e ON e.id=m.local_id
          WHERE m.local_team='$tl' AND m.server_instance_id='$server'
            AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
         UNION ALL
         SELECT CAST(server_seq AS INTEGER), server_received_at FROM sync_quarantine
          WHERE local_team='$tl' AND server_instance_id='$server'
            AND remote_team_id='$remote' AND protocol_version=$protocol
         ORDER BY 1 LIMIT 1) x),
      'marker',(SELECT value FROM storage_metadata WHERE key='$key'));") || { _sqlite_sync_why; return 13; }
  [ -n "$out" ] || { _sqlite_sync_why; return 13; }
  printf '%s\n' "$out"
}

# The messages this machine holds for server sequences <from>..<through>, as the
# same JSON rows storage_history prints (optionally only those to or from
# <agent>), so a listing can show a page that history --before just fetched
# whatever the usual window is. Read only.
storage_sync_history_range() {
  local team="$1" from="$2" through="$3" agent="${4:-}" tl al afilter=""
  case "$from:$through" in *[!0-9:]*|:*|*:) _sqlite_sync_why; return 13 ;; esac
  [ -f "$(_sqlite_db "$team")" ] || return 0
  tl="$(_sqlite_lit "$team")"
  if [ -n "$agent" ]; then al="$(_sqlite_lit "$agent")"; afilter="AND (e.to_agent='$al' OR e.from_agent='$al')"; fi
  _sqlite_data "$team" "SELECT json_object('type','message_sent','id',e.id,'team',e.team,
      'from',e.from_agent,'to',e.to_agent,'body',e.body,'at',e.at)
    FROM sync_messages m JOIN events e ON e.id=m.local_id
    WHERE m.local_team='$tl' AND e.type='message_sent' AND e.team='$tl' $afilter
      AND CAST(m.server_seq AS INTEGER) BETWEEN $from AND $through
    ORDER BY CAST(m.server_seq AS INTEGER);" || { _sqlite_sync_why; return 13; }
}

# How many local messages this binding has not got onto the server yet: the ones
# its next push would send. Read only -- no schema is created or changed -- so a
# status call can ask. Prints {"type":"sync_queued_count","queued":N}, or
# "queued":null when the store or this binding does not exist yet (nothing has
# synced, so there is no cursor to count from).
storage_sync_queued_count() {
  local team="$1" server="$2" remote="$3" protocol="$4" db tl generation count tables
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  if [ ! -f "$db" ]; then printf '%s\n' '{"type":"sync_queued_count","queued":null}'; return 0; fi
  tables=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table'
    AND name IN ('sync_store_metadata','sync_bindings','sync_messages','events');" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  if [ "$tables" != 4 ]; then printf '%s\n' '{"type":"sync_queued_count","queued":null}'; return 0; fi
  generation=$(agmsg_sqlite "$db" "SELECT generation FROM sync_store_metadata WHERE singleton=1;" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  [ -n "$generation" ] || { printf '%s\n' '{"type":"sync_queued_count","queued":null}'; return 0; }
  count=$(agmsg_sqlite "$db" "SELECT CASE WHEN EXISTS(SELECT 1 FROM sync_bindings b
      WHERE b.local_team='$tl' AND b.server_instance_id='$server' AND b.remote_team_id='$remote'
        AND b.protocol_version=$protocol AND b.driver_generation='$(_sqlite_lit "$generation")')
    THEN (SELECT COUNT(*) FROM events e
      JOIN sync_bindings b ON b.local_team='$tl' AND b.server_instance_id='$server'
       AND b.remote_team_id='$remote' AND b.protocol_version=$protocol
       AND b.driver_generation='$(_sqlite_lit "$generation")'
      LEFT JOIN sync_messages m ON m.local_team=b.local_team
       AND m.server_instance_id=b.server_instance_id AND m.remote_team_id=b.remote_team_id
       AND m.protocol_version=b.protocol_version AND m.driver_generation=b.driver_generation
       AND m.local_position=e.seq
      WHERE e.type='message_sent' AND e.team='$tl' AND e.seq>b.push_cursor AND m.server_seq IS NULL)
    ELSE -1 END;" 2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  case "$count" in
    -1) printf '%s\n' '{"type":"sync_queued_count","queued":null}' ;;
    ''|*[!0-9]*) _sqlite_sync_why; return 13 ;;
    *) printf '{"type":"sync_queued_count","queued":%s}\n' "$count" ;;
  esac
}

# How many stored rows were refused because their key is OLDER than the one in force at
# their place (status `key-older-than-in-force`, final: never blocking). Read only: it
# creates nothing and answers 0 for a store that has no such table yet. The count is
# bound to this team, this server, this remote team and the store's current generation.
storage_sync_final_count() {
  local team="$1" server="$2" remote="$3" protocol="$4" db tl generation tables count
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  if [ ! -f "$db" ]; then printf '%s\n' '{"type":"sync_final_count","count":0}'; return 0; fi
  tables=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table'
    AND name IN ('sync_store_metadata','sync_quarantine');" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  if [ "$tables" != 2 ]; then printf '%s\n' '{"type":"sync_final_count","count":0}'; return 0; fi
  generation=$(agmsg_sqlite "$db" "SELECT generation FROM sync_store_metadata WHERE singleton=1;" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  [ -n "$generation" ] || { printf '%s\n' '{"type":"sync_final_count","count":0}'; return 0; }
  count=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_quarantine
    WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$(_sqlite_lit "$generation")'
      AND status='policy_violation' AND reason='key-older-than-in-force';" \
    2>/dev/null | LC_ALL=C tr -d '\r') || { _sqlite_sync_why; return 13; }
  case "$count" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac
  printf '{"type":"sync_final_count","count":%s}\n' "$count"
}

# Whether one local message has been acknowledged by the server: prints "yes" when a
# pushed row of it carries a server sequence, "no" otherwise. Read only. send.sh asks
# this after a round trip that did not finish cleanly, so a message the server did take
# is never reported as still queued (the round trip can fail on a later step, or another
# process's round trip can carry it).
storage_sync_message_on_server() {   # <team> <local id>
  local team="$1" id="$2" db tl n
  case "$id" in ''|*[!0-9A-Fa-f-]*) return 13 ;; esac
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  [ -f "$db" ] || { echo no; return 0; }
  # No sync table yet means nothing of this store has reached a server: a plain "no".
  # (Asked first: sqlite prepares a subquery on a missing table even under CASE.)
  n=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_messages';" \
    2>/dev/null | LC_ALL=C tr -d '\r') || return 13
  [ "$n" = 0 ] && { echo no; return 0; }
  n=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sync_messages WHERE local_team='$tl'
    AND local_id='$id' AND direction='push' AND server_seq IS NOT NULL;" 2>/dev/null | LC_ALL=C tr -d '\r') || return 13
  case "$n" in ''|*[!0-9]*) return 13 ;; 0) echo no ;; *) echo yes ;; esac
}

# The server's own sequence number for one local message: prints it when a pushed row
# of that id carries one, prints "none" when the server has not acknowledged it, and
# returns 13 when the record could not be read. Read only. agmsgd's deliver answers
# "delivered" from this and from nothing else.
storage_sync_message_server_seq() {   # <team> <local id>
  local team="$1" id="$2" db tl n seq
  case "$id" in ''|*[!0-9A-Fa-f-]*) return 13 ;; esac
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  [ -f "$db" ] || { echo none; return 0; }
  n=$(agmsg_sqlite "$db" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='sync_messages';" \
    2>/dev/null | LC_ALL=C tr -d '\r') || return 13
  [ "$n" = 0 ] && { echo none; return 0; }
  seq=$(agmsg_sqlite "$db" "SELECT COALESCE(MAX(CAST(server_seq AS INTEGER)),'none') FROM sync_messages WHERE local_team='$tl'
    AND local_id='$id' AND direction='push' AND server_seq GLOB '[0-9]*';" 2>/dev/null | LC_ALL=C tr -d '\r') || return 13
  case "$seq" in none) echo none ;; ''|*[!0-9]*) return 13 ;; *) echo "$seq" ;; esac
}

# Starts this binding's push after <position>: every local message at or before
# it is left out of what this binding sends, and stays local. The position is
# recorded under the binding so that the legacy-history rewind in prepare does
# not lower the cursor back over it. Idempotent; a position can only be moved
# forward, never back, because moving it back would resend what the caller
# asked not to send.
storage_sync_start_after() {
  local team="$1" server="$2" remote="$3" protocol="$4" position="$5" generation db tl
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  case "$position" in ''|*[!0-9-]*|-|*?-*) _sqlite_sync_why; return 13 ;; esac
  _sqlite_sync_schema "$team" || return $?
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  agmsg_sqlite "$db" "
    INSERT OR REPLACE INTO storage_metadata(key,value)
      VALUES('sync_start_after:$server:$remote:$protocol','$position');
    UPDATE sync_bindings SET push_cursor=MAX(push_cursor,$position)
     WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation';" >/dev/null 2>&1 || { _sqlite_sync_why; return 13; }
}

# One line that changes whenever storage_sync_prepare_push could find something
# new to send for this binding, read with a single query and no write of any
# kind. The engine compares it across idle cycles to decide that a `prepare`
# would find nothing (#1836) instead of watching the store's files: `prepare`
# and the read-state step both write bookkeeping rows on every cycle, so the
# files change on every cycle whether or not anything new was sent.
#
# It is built from what the candidate query in storage_sync_prepare_push reads:
# the store, its generation, the binding's push_cursor, the newest sent event,
# how many sent events past the cursor the server has not acknowledged, and
# whether the one-time legacy projection has run. A new message moves the
# newest event; an ack moves the unacknowledged count; a reset moves the
# generation or the cursor. No binding yet prints nothing, which the engine
# reads as "unknown" and answers with a real `prepare`.
storage_sync_push_fingerprint() {
  local team="$1" server="$2" remote="$3" protocol="$4" db tl
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # The team's partition is looked up here, in this shell, once: the `$( )` below runs in a subshell,
  # and a lookup memoised there dies with it, so `_sqlite_data` asked again (one more sqlite3 start per
  # call). Its output and any error text are the same as before: the later calls print what they
  # printed, this one prints nothing.
  agmsg_db_path "$team" >/dev/null 2>&1 || true
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  _sqlite_data "$team" "SELECT json_object('type','sync_push_fingerprint','fingerprint',
      json_array('$(_sqlite_lit "$db")', g.generation, b.push_cursor,
        (SELECT value FROM storage_metadata WHERE key='legacy_push_projected_v1'),
        (SELECT MAX(seq) FROM events WHERE type='message_sent' AND team='$tl'),
        (SELECT COUNT(*) FROM events e
           LEFT JOIN sync_messages m ON m.local_team=b.local_team
            AND m.server_instance_id=b.server_instance_id
            AND m.remote_team_id=b.remote_team_id
            AND m.protocol_version=b.protocol_version
            AND m.driver_generation=b.driver_generation AND m.local_position=e.seq
          WHERE e.type='message_sent' AND e.team='$tl' AND e.seq>b.push_cursor
            AND m.server_seq IS NULL)))
    FROM sync_store_metadata g
    JOIN sync_bindings b ON b.local_team='$tl' AND b.server_instance_id='$server'
     AND b.remote_team_id='$remote' AND b.protocol_version=$protocol
     AND b.driver_generation=g.generation
   WHERE g.singleton=1;"
}

# Emits sync_state followed by ordered, durable push reservations.
storage_sync_prepare_push() {
  local team="$1" server="$2" remote="$3" protocol="$4" limit="$5"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  case "$limit" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac
  [ "$limit" -ge 1 ] && [ "$limit" -le 1000 ] || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  # HERE, NOT IN THE SCHEMA. `_sqlite_sync_schema` gates every Stage-1 call, so
  # requiring `-b` there refused receiving and status as well -- on a POSIX jq
  # that never needed binary stdout. The defect this closes is "can receive but
  # never send", and this is the only path that produces the two values the CR
  # rides on. Placed before anything is reserved or written (raised in review).
  _sqlite_sync_require_jq_binary || return 10

  local prepare generation db tl version cipher key_json key_id recipients max_blob allow_new
  local skip_positions recheck_positions skip_filter="" skipped=0 skipped_csv=","
  local -a skip_lines
  prepare=$(cat)
  # One jq reads the whole prepare record: it checks the shape, the cipher and
  # key pairing and the recipient list, and prints one value per line (a line
  # per value is safe: each is a number, a fixed token, a key id that matched
  # the pattern below, or compact JSON). Nothing is printed for a record that
  # does not pass, which is the same refusal as before.
  local fields
  fields=$(printf '%s\n' "$prepare" | _sqlite_sync_jq -r '
    select(type=="object" and .type=="sync_prepare" and (.envelope_v|type)=="number" and
           (.cipher|type)=="string" and has("key_id") and
           (.max_blob_bytes|type)=="number" and (.allow_new|type)=="boolean")
    | (.recipients // []) as $r
    | (if .cipher=="none" then (.key_id==null and $r==[])
       elif .cipher=="age-v1" then
         ((.key_id|type)=="string" and (.key_id|test("[\r\n]")|not)
          and (.key_id|test("^[a-z0-9][a-z0-9._-]{0,63}$"))
          and ($r|type)=="array" and ($r|length)>=1 and ($r|length)<=256
          and ($r|all(.[]; type=="string")))
       else false end) as $ok
    | select($ok)
    | (.envelope_v|tostring), .cipher, (.key_id // ""), ($r|tojson), (.max_blob_bytes|tostring),
      ([(if .allow_new then 1 else 0 end),
        ((.skip_positions // []) | map(tostring) | join(",")),
        ((.recheck_positions // []) | map(tostring) | join(",")),
        ((.server_current_seq // "") | tostring)] | join("|"))' 2>/dev/null) || true
  [ -n "$fields" ] || { _sqlite_sync_why; return 13; }
  { IFS= read -r version; IFS= read -r cipher; IFS= read -r key_id; IFS= read -r recipients
    IFS= read -r max_blob; IFS= read -r allow_new; } <<EOF
$fields
EOF
  if [ -n "$key_id" ]; then key_json="\"$key_id\""; else key_json=null; fi
  # The last field is the server's current sequence when the caller says it (empty
  # otherwise). A store whose cursor is behind it seals and reserves NOTHING in this
  # call and answers behind=true: the caller reads first and asks again. Deciding it
  # here, in the one statement that selects the rows, leaves no gap between the check
  # and the seal.
  server_current_seq="${allow_new##*|}"; allow_new="${allow_new%|*}"
  recheck_positions="${allow_new##*|}"; allow_new="${allow_new%|*}"
  skip_positions="${allow_new#*|}"; allow_new="${allow_new%%|*}"
  case "$server_current_seq" in ''|0) ;; *[!0-9]*) _sqlite_sync_why; return 13 ;; esac
  # Both lists are interpolated into SQL below, so each element stays a whitelisted
  # integer. A local position may be negative: projected legacy history sits under
  # the live space, and an unsendable legacy row comes back here as a skip or
  # recheck position from the second cycle on. Empty elements (a leading,
  # trailing or doubled comma) and a lone minus are refused.
  local position_list position_rest position_item
  for position_list in "$skip_positions" "$recheck_positions"; do
    [ -n "$position_list" ] || continue
    position_rest="$position_list,"
    while [ -n "$position_rest" ]; do
      position_item="${position_rest%%,*}"; position_rest="${position_rest#*,}"
      case "$position_item" in
        '' | '-') _sqlite_sync_why; return 13 ;;
        -*) case "${position_item#-}" in
              *[!0-9]*) _sqlite_sync_why; return 13 ;;
            esac ;;
        *[!0-9]*) _sqlite_sync_why; return 13 ;;
      esac
    done
  done
  [ "$version" = 1 ] || { _sqlite_sync_why; return 13; }
  case "$max_blob" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac

  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  _sqlite_sync_project_legacy "$team" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_rewind_to_legacy "$team" || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  [ -z "$skip_positions" ] || skip_filter="AND e.seq NOT IN ($skip_positions)"
  local behind_cond="1=1"
  if [ -n "$server_current_seq" ] && [ "$server_current_seq" != 0 ]; then
    behind_cond="CAST((SELECT transport_cursor FROM sync_bindings WHERE local_team='$tl'
      AND server_instance_id='$server' AND remote_team_id='$remote' AND protocol_version=$protocol
      AND driver_generation='$generation') AS INTEGER) >= $server_current_seq"
  fi

  local rows uuids
  local pos local_id wire idx status blob q cipher_lit chunk_sql="" chunk_count=0
  local cipher_helper node_bin pending=0 prepared=0 sealed=0
  local -a seal_pos seal_local seal_wire
  cipher_helper="${AGMSG_SYNC_CIPHER_HELPER:-$SKILL_DIR/scripts/internal/sync-cipher-cli.mjs}"
  node_bin="${AGMSG_SYNC_NODE_BIN:-${AGMSG_NODE:-node}}"
  [ -f "$cipher_helper" ] || { _sqlite_sync_why; return 13; }
  # 'reserved' carries the LEFT JOIN's existing wire_id so the immutability
  # check below is a filter on rows already in hand, not a lookup per message.
  local row_columns row_source
  row_columns="json_object('local_position',CAST(e.seq AS TEXT),'local_id',e.id,
                       'body_hex',lower(hex(CAST(e.body AS BLOB))),'at',e.at,'from_agent',e.from_agent,
                       'to_agent',e.to_agent,'reserved',m.wire_id)"
  row_source="FROM events e
      JOIN sync_bindings b ON b.local_team='$tl'
       AND b.server_instance_id='$server' AND b.remote_team_id='$remote'
       AND b.protocol_version=$protocol AND b.driver_generation='$generation'
      LEFT JOIN sync_messages m ON m.local_team=b.local_team
       AND m.server_instance_id=b.server_instance_id
       AND m.remote_team_id=b.remote_team_id
       AND m.protocol_version=b.protocol_version
       AND m.driver_generation=b.driver_generation AND m.local_position=e.seq
     WHERE e.type='message_sent' AND e.team='$tl' AND e.seq>b.push_cursor
       AND m.server_seq IS NULL
       AND ($allow_new=1 OR m.wire_id IS NOT NULL) AND $behind_cond"
  # The position lists grow with the number of bad rows, so a query that carries
  # one goes over stdin (no command-line limit, #882); one that carries none keeps
  # the command-line form it always had.
  if [ -z "$skip_positions" ] && [ -z "$recheck_positions" ]; then
    rows=$(_sqlite_data "$team" "
    SELECT $row_columns $row_source
     ORDER BY e.seq LIMIT $limit;
  ") || { _sqlite_sync_why; return 13; }
  elif [ -z "$recheck_positions" ]; then
    rows=$(_sqlite_data_stdin "$team" "
    SELECT $row_columns $row_source $skip_filter
     ORDER BY e.seq LIMIT $limit;
  ") || { _sqlite_sync_why; return 13; }
  else
    # The engine asked for these positions to be looked at again, whatever the
    # page limit: they are added to the page (a row in both is one row, the
    # compound's UNION), so a retry examines every row it names.
    rows=$(_sqlite_data_stdin "$team" "
    SELECT j FROM (
      SELECT s, j FROM (SELECT e.seq AS s, $row_columns AS j $row_source $skip_filter
                         ORDER BY e.seq LIMIT $limit)
      UNION
      SELECT e.seq AS s, $row_columns AS j $row_source AND e.seq IN ($recheck_positions)
    ) ORDER BY s;
  ") || { _sqlite_sync_why; return 13; }
  fi

  # A reservation an earlier call already produced is immutable: the final
  # SELECT republishes it verbatim and it is never re-sealed.
  #
  # `rows` already holds the whole page, as it did before this was batched, and
  # a body is legal up to max_blob_bytes. So nothing below is allowed to keep a
  # SECOND copy of it: the filtered rows, the uuid-joined rows and the seal
  # requests are all produced as streams straight into the helper. The only
  # thing retained per message is its position, local id and wire id — ids
  # only, no body, a handful of bytes each.
  if [ -n "$rows" ]; then
    pending=$(printf '%s\n' "$rows" | _sqlite_sync_jq -c 'select(.reserved==null)' | wc -l) || { _sqlite_sync_why; return 13; }
    pending=$((pending))
  fi

  if [ "$pending" -gt 0 ]; then
    uuids=$(_sqlite_sync_uuid4_bulk "$pending") || { _sqlite_sync_why; return 13; }
    # @tsv is lossless for ids. The seal request must NOT ride in a TSV —
    # @tsv escapes backslashes, which would corrupt every body containing a
    # quote — so it is built separately, as JSONL.
    while IFS=$'\t' read -r pos local_id wire; do
      [ -n "$pos" ] || continue
      seal_pos[$prepared]="$pos"; seal_local[$prepared]="$local_id"
      seal_wire[$prepared]="$wire"; prepared=$((prepared + 1))
    done < <(LC_ALL=C paste <(printf '%s\n' "$uuids") \
                   <(printf '%s\n' "$rows" | _sqlite_sync_jq -c 'select(.reserved==null)') \
             | _sqlite_sync_jq -rR 'split("\t") as $pair | ($pair[1] | fromjson) as $row
                       | [$row.local_position, $row.local_id, $pair[0]] | @tsv')
    [ "$prepared" -eq "$pending" ] || { _sqlite_sync_why; return 13; }
    if [ -n "$key_id" ]; then q="'$(_sqlite_lit "$key_id")'"; else q="NULL"; fi
    cipher_lit="$(_sqlite_lit "$cipher")"

    # The whole page is sealed by one helper invocation, which fans the work out
    # over worker threads when the page is large enough to be worth it. Results
    # arrive in COMPLETION order (each carries its request index) and are
    # committed in groups as they land, so an interrupted run keeps every group
    # it had already committed and the next prepare re-seals only what is left.
    # \x1f (unit separator), not a tab: IFS whitespace characters (space, tab,
    # newline) collapse RUNS of themselves into one delimiter, so a tab-joined
    # row with an empty field next to a non-empty one -- exactly the failure
    # row below, where blob is empty and reason is not -- loses the empty
    # field and reads its neighbor's content into the wrong variable instead
    # (review, #1487). \x1f collapses nothing; the reason column is sanitized
    # of control characters below for the same reason (a literal \x1f or
    # newline inside it would misalign or truncate this read).
    while IFS=$'\x1f' read -r idx status blob rowlocal reason; do
      case "$idx" in ''|*[!0-9]*) continue ;; esac
      [ "$idx" -lt "$prepared" ] || continue
      if [ "$status" != ok ] || [ -z "$blob" ]; then
        if [ -n "$reason" ]; then
          printf 'agmsg: cipher helper did not seal message %s (%s: %s)\n' "$idx" "$status" "$reason" >&2
        else
          printf 'agmsg: cipher helper did not seal message %s (%s)\n' "$idx" "$status" >&2
        fi
        # Left out of this page and reported (below) rather than failing it, but
        # ONLY when the helper says the fault is this row's own data or size: a
        # row the wire cannot carry must not stop every row behind it. Anything
        # else (no age binary, a cipher this build lacks, a recipient manifest,
        # a dead worker) is true of every row, stays unsealed, and fails the call
        # below as it always did. A skipped row has no reservation, so push_cursor
        # stays under it and a later prepare offers it again once it can be sealed.
        if [ "$rowlocal" = true ]; then
          skip_lines[$skipped]="${seal_pos[$idx]}"$'\x1f'"${seal_local[$idx]}"$'\x1f'"$status"$'\x1f'"$reason"
          skipped=$((skipped + 1))
          skipped_csv="${skipped_csv}${seal_pos[$idx]},"
        fi
        continue
      fi
      if [ "${AGMSG_SYNC_TEST_ABORT_AFTER_SEAL:-}" = 1 ]; then
        return 75
      fi
      pos="${seal_pos[$idx]}"; wire="${seal_wire[$idx]}"
      _sqlite_sync_lit_into "${seal_local[$idx]}"; local_id="$_SQLITE_SYNC_LIT"
      _sqlite_sync_lit_into "$blob"; blob="$_SQLITE_SYNC_LIT"
      # INSERT OR IGNORE makes concurrent prepare calls converge on one winner;
      # the final SELECT below always emits the committed winner's bytes. The row is
      # written only while the store's cursor is still at or above the server sequence
      # the caller named (WHERE below): the check and the write are one statement inside
      # the BEGIN IMMEDIATE of the commit, so a cursor put back after the row SELECT
      # leaves no reservation. The sealed bytes are then simply dropped.
      chunk_sql="$chunk_sql
        INSERT OR IGNORE INTO sync_messages
          (local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,local_position,local_id,wire_id,envelope_v,cipher,
           key_id,blob,direction)
        SELECT '$tl','$server','$remote',$protocol,'$generation',$pos,
               '$local_id','$wire',1,'$cipher_lit',$q,'$blob','push'
         WHERE $behind_cond;
        INSERT OR IGNORE INTO sync_read_aliases
          (local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,agent,local_id,wire_id,server_seq)
        SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
               m.driver_generation,e.to_agent,m.local_id,m.wire_id,m.server_seq
          FROM sync_messages m JOIN events e ON e.seq=m.local_position
         WHERE m.local_team='$tl' AND m.server_instance_id='$server'
           AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
           AND m.driver_generation='$generation' AND m.local_position=$pos
           AND EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
             AND r.team=e.team AND r.agent=e.to_agent AND r.msg_id=e.id);"
      chunk_count=$((chunk_count + 1))
      if [ "$chunk_count" -ge "$_SQLITE_SYNC_COMMIT_CHUNK" ] ||
         [ "${#chunk_sql}" -ge "$_SQLITE_SYNC_COMMIT_BYTES" ]; then
        _sqlite_sync_commit_chunk "$db" "$chunk_sql" || { _sqlite_sync_why; return 13; }
        sealed=$((sealed + chunk_count)); chunk_sql=""; chunk_count=0
      fi
    done < <(LC_ALL=C paste <(printf '%s\n' "$uuids") \
                   <(printf '%s\n' "$rows" | _sqlite_sync_jq -c 'select(.reserved==null)') \
      | _sqlite_sync_jq -cR \
        --arg cipher "$cipher" --arg key "$key_id" --arg team_id "$remote" \
        --argjson version "$version" --argjson protocol "$protocol" \
        --argjson max_blob "$max_blob" --argjson recipients "$recipients" '
        split("\t") as $pair | ($pair[1] | fromjson) as $row
        | (if (($row.at // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
             then ($row.at | .[0:19] + ".000000Z") else $row.at end) as $created
        | {type:"sync_seal",envelope_v:$version,cipher:$cipher,
           key_id:(if $key=="" then null else $key end),max_blob_bytes:$max_blob,
           wire_id:$pair[0],team_id:$team_id,protocol_version:$protocol,
           recipients:$recipients,
           projection:{body_hex:$row.body_hex,created_at:$created,
                       from_agent:$row.from_agent,to_agent:$row.to_agent}}' \
      | "$node_bin" "$cipher_helper" seal-batch "$pending" \
      | _sqlite_sync_jq -r --unbuffered --arg cipher "$cipher" --argjson key "$key_json" '
          select(.type=="sync_seal_result")
          | [(.index|tostring),
             (if .status=="ok" and .envelope.v==1 and .envelope.cipher==$cipher
                 and .envelope.key_id==$key and (.envelope.blob|type)=="string"
                 and (.envelope.blob|length)>0
               then "ok" else (.state // .status // "invalid") end),
             (.envelope.blob // ""),
             (if .row == true then "true" else "false" end),
             # Folded to one line and stripped of anything that could be
             # mistaken for the \x1f join below: a multi-line or control-
             # character-bearing message would otherwise truncate or misalign
             # the bash read on the other end (#1487 review).
             (.message // "" | gsub("[\u0000-\u001f\u007f]"; " "))] | join("\u001f")')
    # The loop body runs in THIS shell (process substitution, not a pipeline),
    # so the trailing partial chunk is still here to commit.
    if [ "$chunk_count" -gt 0 ]; then
      _sqlite_sync_commit_chunk "$db" "$chunk_sql" || { _sqlite_sync_why; return 13; }
      sealed=$((sealed + chunk_count))
    fi
    # Every request is either sealed or reported as skipped; anything else (a
    # helper that died, a result lost) fails the call and is retried whole.
    [ $((sealed + skipped)) -eq "$pending" ] || { _sqlite_sync_why; return 13; }
  fi

  # db_path: the store THIS call actually opened, reported back rather than
  # re-derived by the caller (#1836 review) -- this is the one place that
  # already knows the team's chosen partition driver, so a caller watching
  # for the next local change does not need its own copy of that
  # resolution. Escaped at the point of use, like every other value
  # interpolated into this SQL text that was not already escaped at
  # assignment.
  _sqlite_data "$team" "SELECT json_object('type','sync_state','driver_generation',
      '$generation','transport_cursor',transport_cursor,'db_path','$(_sqlite_lit "$db")',
      'behind',CASE WHEN $behind_cond THEN json('false') ELSE json('true') END,
      'queued_messages',CASE WHEN $behind_cond THEN NULL ELSE
        (SELECT COUNT(*) FROM events e
          JOIN sync_bindings b ON b.local_team='$tl' AND b.server_instance_id='$server'
           AND b.remote_team_id='$remote' AND b.protocol_version=$protocol
           AND b.driver_generation='$generation'
          LEFT JOIN sync_messages m ON m.local_team=b.local_team
           AND m.server_instance_id=b.server_instance_id AND m.remote_team_id=b.remote_team_id
           AND m.protocol_version=b.protocol_version AND m.driver_generation=b.driver_generation
           AND m.local_position=e.seq
          WHERE e.type='message_sent' AND e.team='$tl'
            AND e.seq>b.push_cursor AND m.server_seq IS NULL) END)
    FROM sync_bindings WHERE local_team='$tl' AND server_instance_id='$server'
      AND remote_team_id='$remote' AND protocol_version=$protocol
      AND driver_generation='$generation';
    SELECT json_object('type','sync_push_candidate','local_position',
      CAST(m.local_position AS TEXT),'local_id',m.local_id,'id',m.wire_id,
      'envelope',json_object('v',m.envelope_v,'cipher',m.cipher,
                             'key_id',m.key_id,'blob',m.blob))
    FROM sync_messages m JOIN sync_bindings b
      ON b.local_team=m.local_team AND b.server_instance_id=m.server_instance_id
     AND b.remote_team_id=m.remote_team_id AND b.protocol_version=m.protocol_version
     AND b.driver_generation=m.driver_generation
    WHERE m.local_team='$tl' AND m.server_instance_id='$server'
      AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
      AND m.driver_generation='$generation' AND m.local_position>b.push_cursor
      AND m.server_seq IS NULL AND $behind_cond ORDER BY m.local_position LIMIT $limit;" || return $?
  # One record per row left out, from ONE jq however many there are. No body: the
  # position, the local id and the helper's own (fixed-text) reason.
  # A position the engine asked to look at again is RESOLVED when this call
  # actually examined it (sends are allowed, so every such row was in the page)
  # and did not skip it: it was sealed, already reserved, acknowledged or gone.
  # With sends not allowed nothing is examined, so nothing is claimed.
  if [ "$allow_new" = 1 ] && [ -n "$recheck_positions" ]; then
    local resolved_position
    for resolved_position in ${recheck_positions//,/ }; do
      case "$skipped_csv" in *",$resolved_position,"*) continue ;; esac
      printf '{"type":"sync_resolved","local_position":"%s"}\n' "$resolved_position"
    done
  fi
  if [ "$skipped" -gt 0 ]; then
    printf '%s\n' "${skip_lines[@]}" | _sqlite_sync_jq -cR 'split("\u001f")
      | {type:"sync_skipped",local_position:.[0],id:.[1],
         reason:(.[2] + (if (.[3] // "") != "" then ": " + .[3] else "" end))}' \
      || { _sqlite_sync_why; return 13; }
  fi
}

# Reads complete server acknowledgements and advances only the contiguous prefix.
storage_sync_reconcile_push() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl line values="" type pos wire seq disposition jq_ok count=0
  generation=$(_sqlite_sync_generation "$team"); db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    # One `jq` per line, not one per field -- the same read `storage_sync_apply_pull`
    # already does (#780), for the same reason. Five field reads plus a `grep` cost
    # six forks per acknowledgement, and a fork is 6.3 ms on the machine this was
    # measured on, which is nearly all of the 37.8 ms an acknowledgement took.
    #
    # `-s` with a length check, because one LINE is not one JSON value to jq: two
    # values on a line would otherwise each emit a full set of assignments and the
    # second would overwrite the first, `jq_ok` included, so a page could hide
    # anything in the tail of a line (#780).
    #
    # `tostring` before `@sh` on every field, which is not decoration. `@sh`
    # emits one quoted word per element of an ARRAY, and a line carrying several
    # words is not an assignment to the shell -- it is an assignment PREFIXED TO
    # A COMMAND. Three things follow at once: the field is not assigned, so the
    # variable keeps the PREVIOUS line's value, and `$pos` is interpolated into
    # SQL below; `jq_ok` is on a later line and is still reached, so the line is
    # ACCEPTED; and the shell resolves and runs a word taken from the input.
    # This input arrives from the sync server, so all three are server-chosen.
    #
    # `tostring` makes an array or object arrive as a single quoted value
    # carrying its JSON text, which the whitelist below refuses, and leaves
    # strings and numbers exactly as they were.
    #
    # `@sh` is jq's shell-quoting filter, so every value arrives verbatim through
    # `eval` with nothing for this side to get wrong. `jq_ok` is emitted LAST: a
    # line jq cannot parse produces no assignments at all, so the sentinel stays 0
    # and this fails closed rather than proceeding on stale values from the
    # previous iteration.
    jq_ok=0
    eval "$(printf '%s\n' "$line" | _sqlite_sync_jq -r -s '
      if length != 1 then error("one JSON value per line") else .[0] end
      | "type=\(.type // "" | tostring | @sh)",
      "pos=\(.local_position // "" | tostring | @sh)",
      "wire=\(.id // "" | tostring | @sh)",
      "seq=\(.server_seq // "" | tostring | @sh)",
      "disposition=\(.disposition // "" | tostring | @sh)",
      "jq_ok=1"' 2>/dev/null)"
    [ "$jq_ok" = 1 ] || { _sqlite_sync_why; return 13; }
    [ "$type" = sync_push_ack ] || { _sqlite_sync_why; return 13; }
    # $pos and $seq are interpolated into SQL below, so these stay whitelists.
    # A local position may be negative (projected legacy history sits under the
    # live space); a server sequence is assigned by the server and never is.
    case "$pos" in
      '' | '-') _sqlite_sync_why; return 13 ;;
      -*) case "${pos#-}" in
            '' | *[!0-9]*) _sqlite_sync_why; return 13 ;;
          esac ;;
      *[!0-9]*) _sqlite_sync_why; return 13 ;;
    esac
    case "$seq" in
      '' | *[!0-9]*) _sqlite_sync_why; return 13 ;;
    esac
    case "$disposition" in stored|duplicate) ;; *) _sqlite_sync_why; return 13 ;; esac
    # The sixth fork, removed. `case` is a builtin and these two patterns are
    # exactly `^[0-9a-f-]{36}$`: a length of 36, and not one character outside
    # the class. Kept as a whitelist because `$wire` is interpolated into SQL.
    # (`storage_sync_apply_pull` still greps, but its pattern is the strict
    # UUIDv4 shape, which does not reduce to a glob this cleanly.)
    case "${#wire}" in 36) ;; *) _sqlite_sync_why; return 13 ;; esac
    case "$wire" in *[!0-9a-f-]*) _sqlite_sync_why; return 13 ;; esac
    values="${values}${values:+,}($pos,'$wire','$seq')"; count=$((count + 1))
  done
  [ "$count" -gt 0 ] || { _sqlite_sync_why; return 13; }

  # Stdin, for the same reason as the pull outcomes (#882): `$values` gains an
  # entry per acked message and a full catch-up push carries a thousand.
  _sqlite_exec_stdin "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE incoming_sync_acks(
      local_position INTEGER UNIQUE,wire_id TEXT UNIQUE,server_seq TEXT UNIQUE);
    INSERT INTO incoming_sync_acks VALUES $values;
    CREATE TEMP TABLE sync_assert(ok INTEGER CHECK(ok=1));
    INSERT INTO sync_assert SELECT CASE WHEN COUNT(*)=$count THEN 1 ELSE 0 END
      FROM incoming_sync_acks a JOIN sync_messages m
        ON m.local_team='$tl' AND m.server_instance_id='$server'
       AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
       AND m.driver_generation='$generation' AND m.local_position=a.local_position
       AND m.wire_id=a.wire_id
       AND (m.server_seq IS NULL OR m.server_seq=a.server_seq);
    UPDATE sync_messages SET server_seq=(SELECT a.server_seq FROM incoming_sync_acks a
      WHERE a.local_position=sync_messages.local_position AND a.wire_id=sync_messages.wire_id)
      WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
        AND protocol_version=$protocol AND driver_generation='$generation'
        AND EXISTS(SELECT 1 FROM incoming_sync_acks a
          WHERE a.local_position=sync_messages.local_position AND a.wire_id=sync_messages.wire_id);
    UPDATE sync_read_aliases AS x SET server_seq=(
      SELECT m.server_seq FROM sync_messages m
       WHERE m.local_team=x.local_team AND m.server_instance_id=x.server_instance_id
         AND m.remote_team_id=x.remote_team_id AND m.protocol_version=x.protocol_version
         AND m.driver_generation=x.driver_generation AND m.local_id=x.local_id
         AND m.wire_id=x.wire_id)
     WHERE x.local_team='$tl' AND x.server_instance_id='$server'
       AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
       AND x.driver_generation='$generation';
    -- The cursor advances to the end of the CONTIGUOUS acknowledged run, which
    -- is what it always did. What changed is how the run's end is found.
    --
    -- It used to ask, for each candidate e, whether any gap existed in
    -- (push_cursor, e.seq]. That inner test named e.seq, so it was correlated:
    -- one scan of the gap set per candidate, and the work grew with the SQUARE
    -- of the number of candidates. On a first connect, where every message is a
    -- candidate, that is the whole history squared (#912).
    --
    -- The gap set does not depend on e. The FIRST gap after the cursor bounds
    -- every contiguous run that starts there, so the answer is the largest
    -- candidate below it. Same answer: a candidate below the first gap has no
    -- gap beneath it, and one at or above it has that gap.
    --
    -- A TEMP TABLE rather than a subquery, for two reasons that both had to be
    -- measured rather than assumed. Written inline as a derived table, SQLite
    -- re-evaluated it per candidate and the quadratic came straight back (3.3 s
    -- against 27 ms at 2,000 rows). Written twice as an uncorrelated scalar
    -- subquery it is fast, but then the gap query exists in two places that can
    -- drift apart. A temp table is built once because of how it is built, not
    -- because a planner chose to.
    --
    -- No sentinel. An earlier revision bounded with 9223372036854775807 as
    -- though it were infinity; it is the largest value events.seq can hold, so
    -- a candidate sitting exactly there was accepted by the old query and
    -- refused by the new one. 'IS NULL OR <' says what was meant and has no
    -- boundary to collide with.
    --
    -- Single quotes on purpose. This whole statement is one double-quoted bash
    -- string, so the shell sees every character here before SQLite does: a
    -- backtick becomes command substitution, and a double quote ends the string
    -- early. Either one breaks the push with an error naming the line the string
    -- opens on, dozens of lines above this comment, which is why such a message
    -- never points at the comment that caused it.
    CREATE TEMP TABLE sync_first_gap AS
      SELECT MIN(gap.seq) AS seq FROM events gap LEFT JOIN sync_messages gm
        ON gm.local_team='$tl' AND gm.server_instance_id='$server'
       AND gm.remote_team_id='$remote' AND gm.protocol_version=$protocol
       AND gm.driver_generation='$generation' AND gm.local_position=gap.seq
      WHERE gap.type='message_sent' AND gap.team='$tl' AND gm.server_seq IS NULL
        AND gap.seq>(SELECT push_cursor FROM sync_bindings
                      WHERE local_team='$tl' AND server_instance_id='$server'
                        AND remote_team_id='$remote' AND protocol_version=$protocol
                        AND driver_generation='$generation');
    UPDATE sync_bindings AS b SET push_cursor=COALESCE((
      SELECT MAX(e.seq) FROM events e
      WHERE e.type='message_sent' AND e.team='$tl' AND e.seq>b.push_cursor
        AND ((SELECT seq FROM sync_first_gap) IS NULL
             OR e.seq<(SELECT seq FROM sync_first_gap))),b.push_cursor)
    WHERE b.local_team='$tl' AND b.server_instance_id='$server'
      AND b.remote_team_id='$remote' AND b.protocol_version=$protocol
      AND b.driver_generation='$generation';
    COMMIT;" >/dev/null 2>&1 || return 12

  _sqlite_data "$team" "SELECT json_object('type','sync_reconcile_result','push_cursor',
    CAST(push_cursor AS TEXT)) FROM sync_bindings WHERE local_team='$tl'
    AND server_instance_id='$server' AND remote_team_id='$remote'
    AND protocol_version=$protocol AND driver_generation='$generation';"
}

# Reads a validated pull page, durably quarantines/reconciles/imports it, then
# advances the transport cursor in the same transaction.
storage_sync_apply_pull() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  local queued_column=""
  if [ "${5:-}" = report-queued ]; then
    queued_column=",'queued_messages',(SELECT COUNT(*) FROM events e
      JOIN sync_bindings b ON b.local_team='$(_sqlite_lit "$team")'
       AND b.server_instance_id='$server' AND b.remote_team_id='$remote'
       AND b.protocol_version=$protocol AND b.driver_generation=sync_bindings.driver_generation
      LEFT JOIN sync_messages m ON m.local_team=b.local_team
       AND m.server_instance_id=b.server_instance_id AND m.remote_team_id=b.remote_team_id
       AND m.protocol_version=b.protocol_version AND m.driver_generation=b.driver_generation
       AND m.local_position=e.seq
      WHERE e.type='message_sent' AND e.team=b.local_team
       AND e.seq>b.push_cursor AND m.server_seq IS NULL)"
  fi
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  # Warmed here for the same reason as the jq probe just above: every call
  # site below is a `$( )`, so resolving it lazily inside the per-message loop
  # would re-fork node once per roster-kind message instead of once per page.
  _sqlite_sync_roster_kinds >/dev/null || {
    echo "agmsg: storage sync apply could not resolve the accepted roster kinds" >&2
    _sqlite_sync_why; return 13
  }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl sql_file line type final_cursor="" corrupt=0 outcome_ids=""
  local seq wire received v cipher key_id blob status policy local_rev reason kind
  local from to body at body_hex local_id q line_next_after jq_ok history_low final_history_low=""
  local cipher_q blob_q key_id_q received_q policy_q local_rev_q reason_q
  local from_q to_q body_q at_q body_sql
  generation=$(_sqlite_sync_generation "$team"); db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  sql_file=$(mktemp "${TMPDIR:-/tmp}/agmsg-sync-sql.XXXXXX") || { _sqlite_sync_why; return 13; }
  _AGMSG_SYNC_SQL_FILE="$sql_file"
  _AGMSG_SYNC_JQ_ERR=""
  trap 'case "${_AGMSG_SYNC_SQL_FILE:-}" in "${TMPDIR:-/tmp}"/agmsg-sync-sql.*) rm -f "$_AGMSG_SYNC_SQL_FILE" ;; esac
        case "${_AGMSG_SYNC_JQ_ERR:-}" in "${TMPDIR:-/tmp}"/agmsg-sync-jq.*) rm -f "$_AGMSG_SYNC_JQ_ERR" ;; esac' EXIT INT TERM HUP
  printf '%s\n' 'BEGIN IMMEDIATE;
    CREATE TEMP TABLE sync_apply_envelope(blob TEXT);
    INSERT INTO temp.sync_apply_envelope VALUES(NULL);' > "$sql_file"

  # ONE jq FOR THE WHOLE PAGE, AND NO eval AT ALL (#908 item 3, #940).
  #
  # Each message used to pay a printf and a jq, and the jq's output was a list
  # of shell assignments fed to eval -- which is why every field had to travel
  # through `tostring | @sh` (#930): the only thing standing between a
  # server-chosen string and the shell was quoting discipline. Both costs go
  # together. The page is parsed by a single jq that emits, after a leading
  # record count, every record's eighteen fields as raw values separated by
  # NUL bytes; the loop below reads them with `read -d ''` into plain
  # variables. Nothing server-chosen is ever parsed as shell again -- the
  # class #930 had to defend is gone, not guarded.
  #
  # The framing is sound because a NUL can never appear inside a value: jq
  # refuses any record whose field contains U+0000, naming the record and the
  # field (#940 -- the old pipeline silently stored such a body MANGLED, the
  # NUL becoming other bytes on the way through `jq -r` and the shell's own
  # NUL-stripping, and reported success; a value the store cannot hold
  # verbatim is refused now, not rewritten).
  #
  # --raw-input keeps the old "one JSON value per line" refusal: each line is
  # fromjson'd on its own, so a line smuggling two values fails exactly as it
  # did when the per-line jq slurped it (the error names the line). `-s` holds
  # the page in jq's memory once -- the same order of memory the old
  # per-message `-s` peaked at for its largest message, page-wide, and a page
  # is bounded at 1000 records.
  local jq_err page_count record_index field_name
  jq_err=$(mktemp "${TMPDIR:-/tmp}/agmsg-sync-jq.XXXXXX") || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
  _AGMSG_SYNC_JQ_ERR="$jq_err"
  exec 3< <(_sqlite_sync_jq -j -R -s '
    def fields: ["type","next_after","server_seq","id","server_received_at",
                 "envelope.v","envelope.cipher","envelope.key_id","envelope.blob",
                 "status","policy_revision","local_security_revision","reason",
                 "projection.kind","projection.from_agent","projection.to_agent",
                 "projection.body","projection.created_at","projection.body_hex",
                 "history_low"];
    # envelope.blob and envelope.cipher have NO `// ""` default, unlike the twelve
    # fields that do, and the value is `tostring`-ed below -- so on a message a
    # JSON null, an absent key, or a number was silently stored as the plausible-
    # looking text "null"/"12345", rc=0 (#1042). A `// ""` default (like the other
    # twelve) would only trade "null" for "" -- still a silent non-ciphertext -- so
    # instead REJECT a non-string, the way the two other unguarded fields already
    # are: status against a whitelist, envelope.v against a numeric gate, both
    # rc=13. A sentinel value was the alternative but it would add a thing four
    # places (read/store/projection/migration) must recognise. The type is only
    # known HERE, before `tostring` erases it (a real ciphertext and a former null
    # both read as strings downstream), so the guard has to live in the pick. Only
    # a sync_pull_message carries an envelope; a sync_pull_cursor legitimately has
    # none, so the check is scoped to messages (a cursor reads blob/cipher but never
    # uses them). An empty string is a present string and stays out of scope here.
    def pick($n; $r; $name):
      (if   $name == "type"                    then $r.type // ""
       elif $name == "next_after"              then $r.next_after // ""
       elif $name == "server_seq"              then $r.server_seq // ""
       elif $name == "id"                      then $r.id // ""
       elif $name == "server_received_at"      then $r.server_received_at // ""
       elif $name == "envelope.v"              then $r.envelope.v
       elif $name == "envelope.cipher"         then
             (if $r.type == "sync_pull_message"
              then ($r.envelope.cipher | if type == "string" then . else error("record \($n): envelope.cipher is \(type), not a string") end)
              else $r.envelope.cipher end)
       elif $name == "envelope.key_id"         then $r.envelope.key_id // ""
       elif $name == "envelope.blob"           then
             (if $r.type == "sync_pull_message"
              then ($r.envelope.blob | if type == "string" then . else error("record \($n): envelope.blob is \(type), not a string") end)
              else $r.envelope.blob end)
       elif $name == "status"                  then $r.status
       elif $name == "policy_revision"         then $r.policy_revision // ""
       elif $name == "local_security_revision" then $r.local_security_revision // ""
       elif $name == "reason"                  then $r.reason // ""
       elif $name == "projection.kind"         then $r.projection.kind // ""
       elif $name == "projection.from_agent"   then $r.projection.from_agent // ""
       elif $name == "projection.to_agent"     then $r.projection.to_agent // ""
       elif $name == "projection.body"         then $r.projection.body // ""
       elif $name == "projection.body_hex"     then $r.projection.body_hex // ""
       elif $name == "history_low"             then $r.history_low // ""
       else                                         $r.projection.created_at // ""
       end) | tostring;
    [ split("\n")[] | select(length > 0) ] as $lines
    | ($lines | length | tostring) + "\u0000"
    , ( $lines | to_entries[]
        | (.key + 1) as $n
        | (try (.value | fromjson) catch error("record \($n): not one JSON value on its line")) as $r
        | fields[] as $name
        | pick($n; $r; $name) as $v
        | (if ($v | contains("\u0000"))
           then error("record \($n): field \($name) contains U+0000")
           else $v end) + "\u0000" )
  ' 2>"$jq_err")
  # ONE cleanup for EVERY failure after the stream opened: the file descriptor,
  # both temp files, the globals the trap reads, and the trap itself. The bats
  # suite calls this function directly in a long-lived shell, so a site that
  # returns without coming through here leaks an fd and a temp file into that
  # shell -- exactly what the first review of this change found at the sites
  # that predate the stream and still only removed the SQL file.
  _sqlite_sync_apply_fail() {  # [message]
    if [ "$#" -gt 0 ]; then
      [ -s "$jq_err" ] && LC_ALL=C sed 's/^/agmsg: sqlite-sync: /' "$jq_err" >&2
      printf 'agmsg: sqlite-sync: %s\n' "$1" >&2
    fi
    { exec 3<&-; } 2>/dev/null || true
    rm -f "$sql_file" "$jq_err"
    _AGMSG_SYNC_SQL_FILE=""; _AGMSG_SYNC_JQ_ERR=""
    trap - EXIT INT TERM HUP
  }
  if ! IFS= read -r -d '' page_count <&3 || ! [[ "$page_count" =~ ^[0-9]+$ ]]; then
    _sqlite_sync_apply_fail "the page produced no readable record count"
    _sqlite_sync_why; return 13
  fi
  # The local event ids of the whole page at once: a `$(compat_uuid7)` per
  # imported message was a subshell plus date, head, od and tr each time, the
  # largest per-message cost left in this loop (measured: ~9 process launches
  # per message). One call makes them all; the loop below takes the next one.
  local uuid7s
  uuid7s=$(compat_uuid7_bulk "$page_count") || { _sqlite_sync_apply_fail; _sqlite_sync_why; return 13; }
  record_index=0
  while [ "$record_index" -lt "$page_count" ]; do
    record_index=$((record_index + 1))
    for field_name in type line_next_after seq wire received v cipher key_id blob \
                      status policy local_rev reason kind from to body at body_hex history_low; do
      if ! IFS= read -r -d '' "$field_name" <&3; then
        _sqlite_sync_apply_fail "record $record_index ended mid-frame at field $field_name"
        _sqlite_sync_why; return 13
      fi
    done
    if [ "$type" = sync_pull_cursor ]; then
      # Held in its own variable and copied only here. Every line now carries
      # a next_after, so assigning the cursor directly would let a message
      # line after the cursor line blank it.
      final_cursor="$line_next_after"
      case "$final_cursor" in ''|*[!0-9]*) _sqlite_sync_apply_fail; _sqlite_sync_why; return 13 ;; esac
      # A page of older history says how far down it reached; it is recorded in
      # this same transaction, so a page and its marker are written together or
      # not at all.
      case "$history_low" in
        '') ;;
        *[!0-9]*) _sqlite_sync_apply_fail; _sqlite_sync_why; return 13 ;;
        *) final_history_low="$history_low" ;;
      esac
      continue
    fi
    [ "$type" = sync_pull_message ] || { _sqlite_sync_apply_fail; _sqlite_sync_why; return 13; }
    [[ "$wire" =~ $_SQLITE_SYNC_WIRE_RE ]] \
      || { _sqlite_sync_apply_fail; _sqlite_sync_why; return 13; }
    outcome_ids="${outcome_ids}${outcome_ids:+,}'$wire'"
    case "$seq:$v" in *[!0-9:]*) _sqlite_sync_apply_fail; _sqlite_sync_why; return 13 ;; esac
    case "$status" in importable|unsupported_cipher|pending_key|authentication_failed|malformed|policy_violation) ;; *) _sqlite_sync_apply_fail; _sqlite_sync_why; return 13 ;; esac
    # Quoted ONCE PER MESSAGE, here, in the shell: each of these fields used
    # to go through `$(_sqlite_lit ...)` -- a printf|sed fork -- at every use
    # site in the SQL below, 32 forks per message and most of the 34 processes
    # a pulled message cost (#908). _sqlite_sync_lit_into is the builtin form
    # the bulk seal loop already uses; the escaping rule lives there, not here.
    # Inside the per-message loop on purpose: every one of these changes with
    # the message, and hoisting them to the page would carry the previous
    # message's values into this one's rows.
    _sqlite_sync_lit_into "$cipher"; cipher_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$blob"; blob_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$key_id"; key_id_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$received"; received_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$policy"; policy_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$local_rev"; local_rev_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$reason"; reason_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$from"; from_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$to"; to_q="$_SQLITE_SYNC_LIT"
    _sqlite_sync_lit_into "$body"; body_q="$_SQLITE_SYNC_LIT"
    # A body that is not text arrives as hex and is stored as those exact bytes.
    # Only hex digits can reach the SQL, so there is nothing to quote.
    body_sql="'$body_q'"
    if [ -n "$body_hex" ]; then
      case "$body_hex" in
        *[!0-9a-f]*) _sqlite_sync_apply_fail "record $record_index has a body that is not hex"; _sqlite_sync_why; return 13 ;;
      esac
      [ $(( ${#body_hex} % 2 )) -eq 0 ] \
        || { _sqlite_sync_apply_fail "record $record_index has a body of odd hex length"; _sqlite_sync_why; return 13; }
      body_sql="CAST(x'$body_hex' AS TEXT)"
    fi
    _sqlite_sync_lit_into "$at"; at_q="$_SQLITE_SYNC_LIT"
    q="'$key_id_q'"; [ -n "$key_id" ] || q=NULL
    printf "%s\n" "
      UPDATE temp.sync_apply_envelope SET blob='$blob_q';
      INSERT OR IGNORE INTO sync_conflicts
        (local_team,server_instance_id,remote_team_id,protocol_version,
         driver_generation,server_seq,wire_id,envelope_v,cipher,key_id,blob,
         reason,observed_at)
      SELECT '$tl','$server','$remote',$protocol,'$generation','$seq','$wire',$v,
             '$cipher_q',$q,(SELECT blob FROM temp.sync_apply_envelope),
             'server sequence maps to another wire id',
             strftime('%Y-%m-%dT%H:%M:%fZ','now')
      WHERE EXISTS(SELECT 1 FROM sync_quarantine qx
        WHERE qx.server_instance_id='$server' AND qx.remote_team_id='$remote'
          AND qx.protocol_version=$protocol AND qx.server_seq='$seq'
          AND qx.wire_id<>'$wire')
         OR EXISTS(SELECT 1 FROM sync_messages mx
        WHERE mx.server_instance_id='$server' AND mx.remote_team_id='$remote'
          AND mx.protocol_version=$protocol AND mx.server_seq='$seq'
          AND mx.wire_id<>'$wire');
      INSERT OR IGNORE INTO sync_conflicts
        (local_team,server_instance_id,remote_team_id,protocol_version,
         driver_generation,server_seq,wire_id,envelope_v,cipher,key_id,blob,
         reason,observed_at)
      SELECT '$tl','$server','$remote',$protocol,'$generation','$seq','$wire',$v,
             '$cipher_q',$q,(SELECT blob FROM temp.sync_apply_envelope),
             'wire id maps to another sequence or envelope',
             strftime('%Y-%m-%dT%H:%M:%fZ','now')
      WHERE EXISTS(SELECT 1 FROM sync_quarantine qx
        WHERE qx.server_instance_id='$server' AND qx.remote_team_id='$remote'
          AND qx.protocol_version=$protocol AND qx.wire_id='$wire'
          AND (qx.server_seq<>'$seq' OR qx.envelope_v<>$v
            OR qx.cipher<>'$cipher_q'
            OR COALESCE(qx.key_id,'')<>'$key_id_q'
            OR qx.blob<>(SELECT blob FROM temp.sync_apply_envelope)))
         OR EXISTS(SELECT 1 FROM sync_messages mx
        WHERE mx.server_instance_id='$server' AND mx.remote_team_id='$remote'
          AND mx.protocol_version=$protocol AND mx.wire_id='$wire'
          AND (mx.server_seq IS NOT NULL AND mx.server_seq<>'$seq'
            OR mx.envelope_v<>$v OR mx.cipher<>'$cipher_q'
            OR COALESCE(mx.key_id,'')<>'$key_id_q'
            OR mx.blob<>(SELECT blob FROM temp.sync_apply_envelope)));
      INSERT OR IGNORE INTO sync_quarantine
        (local_team,server_instance_id,remote_team_id,protocol_version,
         driver_generation,server_seq,wire_id,server_received_at,envelope_v,
         cipher,key_id,blob,status,policy_revision,local_security_revision,reason)
      VALUES('$tl','$server','$remote',$protocol,'$generation','$seq','$wire',
        '$received_q',$v,'$cipher_q',$q,
        (SELECT blob FROM temp.sync_apply_envelope),'$status','$policy_q',
        '$local_rev_q','$reason_q');
      UPDATE sync_quarantine SET status='$status',
          policy_revision='$policy_q',
          local_security_revision='$local_rev_q',
          reason='$reason_q'
       WHERE server_instance_id='$server' AND remote_team_id='$remote'
         AND protocol_version=$protocol AND wire_id='$wire'
         AND server_seq='$seq' AND envelope_v=$v
         AND cipher='$cipher_q'
         AND COALESCE(key_id,'')='$key_id_q'
         AND blob=(SELECT blob FROM temp.sync_apply_envelope)
         AND status NOT IN ('corrupt_state','imported','reconciled');
      UPDATE sync_quarantine SET status='corrupt_state',reason='wire envelope mismatch'
       WHERE server_instance_id='$server' AND remote_team_id='$remote'
         AND protocol_version=$protocol AND wire_id='$wire'
         AND (server_seq<>'$seq' OR envelope_v<>$v OR cipher<>'$cipher_q'
              OR COALESCE(key_id,'')<>'$key_id_q'
              OR blob<>(SELECT blob FROM temp.sync_apply_envelope));
      UPDATE sync_quarantine SET status='corrupt_state',reason='binding sequence conflict'
       WHERE server_instance_id='$server' AND remote_team_id='$remote'
         AND protocol_version=$protocol AND wire_id='$wire'
         AND EXISTS(SELECT 1 FROM sync_conflicts cx
           WHERE cx.server_instance_id='$server' AND cx.remote_team_id='$remote'
             AND cx.protocol_version=$protocol AND cx.wire_id='$wire');
      UPDATE sync_quarantine SET status='corrupt_state',reason='mapped envelope mismatch'
       WHERE server_instance_id='$server' AND remote_team_id='$remote'
         AND protocol_version=$protocol AND wire_id='$wire' AND EXISTS(
           SELECT 1 FROM sync_messages m WHERE m.server_instance_id='$server'
             AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
             AND m.wire_id='$wire' AND (m.envelope_v<>$v OR m.cipher<>'$cipher_q'
               OR COALESCE(m.key_id,'')<>'$key_id_q'
               OR m.blob<>(SELECT blob FROM temp.sync_apply_envelope)
               OR (m.server_seq IS NOT NULL AND m.server_seq<>'$seq')));
      UPDATE sync_messages SET server_seq='$seq' WHERE server_instance_id='$server'
        AND remote_team_id='$remote' AND protocol_version=$protocol AND wire_id='$wire'
        AND envelope_v=$v AND cipher='$cipher_q'
        AND COALESCE(key_id,'')='$key_id_q'
        AND blob=(SELECT blob FROM temp.sync_apply_envelope) AND (server_seq IS NULL OR server_seq='$seq')
        AND EXISTS(SELECT 1 FROM sync_quarantine qx
          WHERE qx.server_instance_id='$server' AND qx.remote_team_id='$remote'
            AND qx.protocol_version=$protocol AND qx.wire_id='$wire'
            AND qx.status='importable');
      UPDATE sync_quarantine SET status='reconciled' WHERE server_instance_id='$server'
        AND remote_team_id='$remote' AND protocol_version=$protocol AND wire_id='$wire'
        AND status='importable' AND EXISTS(SELECT 1 FROM sync_messages m
          WHERE m.server_instance_id='$server' AND m.remote_team_id='$remote'
            AND m.protocol_version=$protocol AND m.wire_id='$wire' AND m.server_seq='$seq');" >> "$sql_file"

    if [ "$status" = importable ]; then
      if [ -n "$kind" ]; then
        case " $_AGMSG_ROSTER_KINDS " in
          *" $kind "*) ;;
          *)
            echo "agmsg: storage sync apply cannot acknowledge projection kind '$kind'" >&2
            _sqlite_sync_apply_fail; _sqlite_sync_why; return 13 ;;
        esac
        # The roster driver has already durably applied this mutation. Storage
        # owns the quarantine and transport cursor, so it records the matching
        # terminal outcome without projecting a roster event into messages.
        printf "%s\n" "
          UPDATE sync_quarantine SET status='imported'
           WHERE server_instance_id='$server' AND remote_team_id='$remote'
             AND protocol_version=$protocol AND wire_id='$wire'
             AND server_seq='$seq' AND status='importable';" >> "$sql_file"
        continue
      fi
      [ -n "$from" ] && [ -n "$to" ] && { [ -n "$body" ] || [ -n "$body_hex" ]; } && [ -n "$at" ] || {
        echo "agmsg: storage sync apply received an importable message without its projection" >&2
        _sqlite_sync_apply_fail; _sqlite_sync_why; return 13;
      }
      local_id="${uuid7s%%$'\n'*}"
      [ -n "$local_id" ] || { _sqlite_sync_apply_fail; _sqlite_sync_why; return 13; }
      uuid7s="${uuid7s#*$'\n'}"
      printf "%s\n" "
        INSERT INTO events(type,id,team,from_agent,to_agent,body,at)
        SELECT 'message_sent','$local_id','$tl','$from_q',
               '$to_q',$body_sql,'$at_q'
        WHERE NOT EXISTS(SELECT 1 FROM sync_messages m
          WHERE m.server_instance_id='$server' AND m.remote_team_id='$remote'
            AND m.protocol_version=$protocol AND m.wire_id='$wire')
          AND NOT EXISTS(SELECT 1 FROM sync_quarantine qx
          WHERE qx.server_instance_id='$server' AND qx.remote_team_id='$remote'
            AND qx.protocol_version=$protocol AND qx.wire_id='$wire'
            AND qx.status='corrupt_state')
          AND NOT EXISTS(SELECT 1 FROM sync_conflicts cx
          WHERE cx.server_instance_id='$server' AND cx.remote_team_id='$remote'
            AND cx.protocol_version=$protocol AND cx.wire_id='$wire');
        -- Mirror into the legacy table, which other software still reads
        -- (#689). This is the arrival path for anything sent from another
        -- machine: mirroring only local sends would leave those readers seeing
        -- one side of a conversation, and that is the side this exists for.
        --
        -- Keyed off the event actually having been inserted rather than
        -- repeating the three-part duplicate guard above. If the event was
        -- skipped there is no row with this id, so neither statement fires and
        -- last_insert_rowid() is never read.
        INSERT INTO messages(team,from_agent,to_agent,body,created_at)
        SELECT '$tl','$from_q','$to_q',
               $body_sql,'$at_q'
         WHERE EXISTS(SELECT 1 FROM events e
                       WHERE e.id='$local_id' AND e.legacy_id IS NULL);
        UPDATE events SET legacy_id=last_insert_rowid()
         WHERE id='$local_id' AND legacy_id IS NULL;
        INSERT OR IGNORE INTO sync_messages
          (local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,local_position,local_id,wire_id,envelope_v,cipher,
           key_id,blob,server_seq,direction)
        SELECT '$tl','$server','$remote',$protocol,'$generation',seq,id,'$wire',$v,
               '$cipher_q',$q,(SELECT blob FROM temp.sync_apply_envelope),'$seq','pull'
          FROM events WHERE id='$local_id';
        UPDATE sync_quarantine SET status='imported' WHERE server_instance_id='$server'
          AND remote_team_id='$remote' AND protocol_version=$protocol AND wire_id='$wire'
          AND status<>'corrupt_state' AND EXISTS(SELECT 1 FROM sync_messages m
            WHERE m.server_instance_id='$server' AND m.remote_team_id='$remote'
              AND m.protocol_version=$protocol AND m.wire_id='$wire'
              AND m.direction='pull');" >> "$sql_file"
    fi
  done
  # The stream must end exactly where the count said. One more read must fail
  # AND deliver nothing: read -d '' returns non-zero at EOF while still
  # filling the variable with any bytes that arrived before it, so surplus
  # without a final NUL passes the status check alone (review finding).
  field_name=""
  if IFS= read -r -d '' field_name <&3 || [ -n "$field_name" ]; then
    _sqlite_sync_apply_fail "the page carried bytes past its declared $page_count records"
    _sqlite_sync_why; return 13
  fi
  exec 3<&-
  rm -f "$jq_err"; _AGMSG_SYNC_JQ_ERR=""
  [ -n "$final_cursor" ] || { _sqlite_sync_apply_fail; _sqlite_sync_why; return 13; }
  printf "%s\n" "UPDATE sync_bindings SET transport_cursor=CAST(
      MAX(CAST(transport_cursor AS INTEGER),CAST('$final_cursor' AS INTEGER)) AS TEXT)
    WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation';" >> "$sql_file"
  if [ -n "$final_history_low" ]; then
    printf "%s\n" "INSERT INTO storage_metadata(key,value)
        VALUES('sync_history_low:$server:$remote:$protocol','$final_history_low')
      ON CONFLICT(key) DO UPDATE SET value=CAST(
        MIN(CAST(value AS INTEGER),CAST(excluded.value AS INTEGER)) AS TEXT);" >> "$sql_file"
  fi
  printf "%s\n" "COMMIT;" >> "$sql_file"
  # -bail, for the reason the local write path already carries it: the CLI
  # reports a statement error and keeps going, so a failure partway through this
  # batch would still reach the sync mapping, the transport cursor and the
  # COMMIT. A non-zero exit afterwards does not undo what was committed. The
  # batch now spans the event, its legacy mirror and the mapping, so a partial
  # commit is exactly the asymmetry the mirror exists to prevent — an event with
  # no copy, or a copy nothing points at (#689). Found in the local path while
  # building this and not carried across; a reviewer caught that.
  if ! agmsg_sqlite -bail "$db" < "$sql_file" >/dev/null 2>&1; then
    _sqlite_sync_apply_fail; _sqlite_sync_why; return 13
  fi
  rm -f "$sql_file"
  trap - EXIT INT TERM HUP
  _AGMSG_SYNC_SQL_FILE=""
  corrupt=$(agmsg_sqlite "$db" "SELECT
    (SELECT COUNT(*) FROM sync_quarantine WHERE
    server_instance_id='$server' AND remote_team_id='$remote' AND protocol_version=$protocol
    AND status='corrupt_state') +
    (SELECT COUNT(*) FROM sync_conflicts WHERE server_instance_id='$server'
     AND remote_team_id='$remote' AND protocol_version=$protocol);" | LC_ALL=C tr -d '\r')
  # STDIN, BECAUSE THIS ONE GROWS WITH THE PAGE (#882). `outcome_ids` gains an
  # entry per pulled message and is embedded TWICE below, so the command line
  # this used to be would pass about 400 messages on Windows and refuse the
  # next one. Nothing else about the query changed.
  _sqlite_data_stdin "$team" "SELECT json_object('type','sync_apply_result','transport_cursor',
    transport_cursor,'corrupt_count',$corrupt$queued_column) FROM sync_bindings
    WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation';
    SELECT json_object('type','sync_apply_outcome','id',wire_id,
                       'server_seq',server_seq,'status',status)
      FROM sync_quarantine WHERE server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND wire_id IN (${outcome_ids:-''})
    UNION ALL
    SELECT json_object('type','sync_apply_outcome','id',c.wire_id,
                       'server_seq',c.server_seq,'status','corrupt_state')
      FROM sync_conflicts c WHERE c.server_instance_id='$server'
       AND c.remote_team_id='$remote' AND c.protocol_version=$protocol
       AND c.wire_id IN (${outcome_ids:-''})
       AND NOT EXISTS(SELECT 1 FROM sync_quarantine qx
         WHERE qx.server_instance_id=c.server_instance_id
           AND qx.remote_team_id=c.remote_team_id
           AND qx.protocol_version=c.protocol_version AND qx.wire_id=c.wire_id);" || return $?
  # After the outcomes above are read: they report the rows of this page.
  _sqlite_sync_quarantine_sweep "$db" || true
}

# Removes quarantine rows that only repeat a stored message (#1966): status
# imported or reconciled, no reason, and a sync_messages row with the same
# wire id, server sequence and envelope. Everything a later pull asks of such a
# row (is this sequence mapped to another wire id, does this wire id carry
# another envelope) the sync_messages row answers identically, and the read
# frontier holds the sequence through that row too, so nothing else needs it.
# A row with a reason, any other status, or no matching mapping is kept.
#
# One sqlite3 process runs the batches as separate statements, so the writer
# lock is taken once per batch of 100 rows and released between them, never held
# for the backlog. The process takes the lock again the moment it lets go, so
# another writer is not let in between the batches: it waits for the whole call,
# however many batches there are. What bounds that wait is the time the call may
# run: before each batch a guard statement checks that less than 200 ms have
# passed since the call began, and past that it fails a CHECK on a temp table,
# which `.bail on` turns into the end of the script. Nothing after it runs, so a
# call past its deadline scans nothing (a test inside the DELETE would not do:
# SQLite visits every candidate row and tests it per row). 100 batches are the
# outer limit and the rest is taken on the next pull. On a store with a
# 43,000-row backlog one call of 100 batches took up to 2.1 s here; the cause of
# the failed writes that led to this is not established (they were not
# reproduced), so this bounds what the cleanup can add rather than removing a
# known cause. A failure is reported and retried on the next pull, never fatal:
# the page it follows has already been applied.
_sqlite_sync_quarantine_sweep_sql() {   # <deadline-ms>
  local batch n=0
  batch="DELETE FROM sync_quarantine WHERE rowid IN (
    SELECT q.rowid FROM sync_quarantine q
     WHERE q.status IN ('imported','reconciled') AND COALESCE(q.reason,'')=''
       AND EXISTS(SELECT 1 FROM sync_messages m
         WHERE m.server_instance_id=q.server_instance_id
           AND m.remote_team_id=q.remote_team_id
           AND m.protocol_version=q.protocol_version AND m.wire_id=q.wire_id
           AND m.server_seq=q.server_seq AND m.envelope_v=q.envelope_v
           AND m.cipher=q.cipher AND COALESCE(m.key_id,'')=COALESCE(q.key_id,'')
           AND m.blob=q.blob)
     LIMIT 100);"
  # The clock and the guard live in sqlite's temp database, so they take no lock
  # on the store.
  printf '.bail on\nCREATE TEMP TABLE sweep_clock AS SELECT julianday('"'"'now'"'"') AS t0;\n'
  printf 'CREATE TEMP TABLE sweep_guard(sweep_deadline_ok INTEGER CHECK(sweep_deadline_ok=1));\n'
  while [ "$n" -lt 100 ]; do
    printf "INSERT INTO temp.sweep_guard SELECT CASE WHEN (julianday('now')-(SELECT t0 FROM temp.sweep_clock))*86400000 < %s THEN 1 ELSE 0 END;\n%s\n" "$1" "$batch"
    n=$((n + 1))
  done
}

_sqlite_sync_quarantine_sweep() {
  local db="$1" deadline_ms="${AGMSG_SYNC_SWEEP_MS:-200}" err rc=0
  case "$deadline_ms" in ''|*[!0-9]*) deadline_ms=200 ;; esac
  agmsg_sqlite_warm
  err="$(_sqlite_sync_quarantine_sweep_sql "$deadline_ms" | agmsg_sqlite "$db" 2>&1 >/dev/null)" || rc=$?
  # Running out of time is the guard's CHECK failing: the intended end of a call.
  if [ "$rc" -ne 0 ]; then
    case "$err" in
      *sweep_deadline_ok*) return 0 ;;
    esac
    echo "agmsg: storage sync could not clean up imported quarantine rows (#1966); it is retried on the next pull" >&2
    return 1
  fi
}

# Emits durable blocking envelopes for explicit decrypt/import reprocessing.
# This never changes the transport cursor; apply performs any resulting state
# transition atomically against that already-advanced cursor.
storage_sync_reprocess() {
  local team="$1" server="$2" remote="$3" protocol="$4" limit="$5" after="${6:-}" scope="${7:-}"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  case "$limit" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac
  [ "$limit" -ge 1 ] && [ "$limit" -le 1000 ] || { _sqlite_sync_why; return 13; }
  # Default (empty scope): every status a caller may recover by supplying new
  # key material, as cmd_unlock's reprocess always has. 'malformed': only rows
  # the receiver itself failed to understand (#1284) -- a newer parser can
  # revisit those; authentication_failed, corrupt_state and policy_violation
  # cannot be fixed by a parser, and pending_key stays on the unlock path.
  # A row refused because its key is OLDER than the one in force at its place is
  # final: no key will make it readable here, so it is not a candidate and does
  # not count as blocking. A row whose epoch is merely NOT IN FORCE here yet, and a
  # row stored before the two reasons were told apart, stay candidates; the
  # re-evaluation reprocess does gives the old ones their reason by comparing epochs.
  local status_sql final_sql=""
  case "$scope" in
    '') status_sql="'unsupported_cipher','pending_key','authentication_failed','malformed','policy_violation'"
        final_sql="AND NOT (status='policy_violation' AND COALESCE(reason,'')='key-older-than-in-force')" ;;
    malformed) status_sql="'malformed'" ;;
    # Rows a pull stored while the sync was not yet set up: the one reason nothing else reads again.
    unconfigured) status_sql="'unsupported_cipher'"
        final_sql="AND COALESCE(reason,'')='age-v1 is not configured'" ;;
    *) _sqlite_sync_why; return 13 ;;
  esac
  _sqlite_sync_schema "$team" || return $?
  local generation tl after_seq after_wire after_sql=""
  if [ -n "$after" ]; then
    case "$after" in *:*) ;; *) _sqlite_sync_why; return 13 ;; esac
    after_seq="${after%%:*}"; after_wire="${after#*:}"
    case "$after_seq" in ''|*[!0-9]*) _sqlite_sync_why; return 13 ;; esac
    [ "$after_seq" = 0 ] || [ "${after_seq#0}" = "$after_seq" ] || { _sqlite_sync_why; return 13; }
    [ "$after_seq" -le 9223372036854775807 ] 2>/dev/null || { _sqlite_sync_why; return 13; }
    printf '%s' "$after_wire" | grep -Eq '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' || { _sqlite_sync_why; return 13; }
    after_sql="AND (CAST(server_seq AS INTEGER)>$after_seq OR
      (CAST(server_seq AS INTEGER)=$after_seq AND wire_id>'$after_wire'))"
  fi
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  tl=$(_sqlite_lit "$team")
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  _sqlite_data "$team" "SELECT json_object('type','sync_state','driver_generation',
      '$generation','transport_cursor',transport_cursor)
    FROM sync_bindings WHERE local_team='$tl' AND server_instance_id='$server'
      AND remote_team_id='$remote' AND protocol_version=$protocol
      AND driver_generation='$generation';
    WITH candidates AS (
      SELECT server_seq,wire_id,server_received_at,envelope_v,cipher,key_id,blob,status
        FROM sync_quarantine
       WHERE local_team='$tl' AND server_instance_id='$server'
         AND remote_team_id='$remote' AND protocol_version=$protocol
         AND driver_generation='$generation'
         AND status IN ($status_sql)
         $final_sql
         $after_sql
       ORDER BY CAST(server_seq AS INTEGER),wire_id LIMIT $((limit + 1))
    ), output AS (
      SELECT 0 AS trailer,CAST(server_seq AS INTEGER) AS sequence_order,wire_id,
        json_object('type','sync_reprocess_candidate','server_seq',server_seq,
          'id',wire_id,'server_received_at',server_received_at,
          'envelope',json_object('v',envelope_v,'cipher',cipher,'key_id',key_id,'blob',blob),
          'prior_status',status) AS record
      FROM candidates ORDER BY CAST(server_seq AS INTEGER),wire_id LIMIT $limit
    ), trailer AS (
      SELECT 1 AS trailer,NULL AS sequence_order,NULL AS wire_id,
        json_object('type','sync_reprocess_page','next_after',
          CASE WHEN COUNT(*)>$limit THEN (
            SELECT server_seq||':'||wire_id FROM candidates
             ORDER BY CAST(server_seq AS INTEGER),wire_id LIMIT 1 OFFSET $((limit - 1)))
            ELSE NULL END,
          'has_more',CASE WHEN COUNT(*)>$limit THEN json('true') ELSE json('false') END
        ) AS record
      FROM candidates
    )
    SELECT record FROM (SELECT * FROM output UNION ALL SELECT * FROM trailer)
     ORDER BY trailer,sequence_order,wire_id;"
}

# The three answers of the read-state step, read from what is stored: each member's frontier, the
# reads the server has not seen yet, and the members that are blocked. Run after every cycle,
# whether it worked the answer out or found it unchanged.
_sqlite_sync_read_state_output() {
  local team="$1" server="$2" remote="$3" protocol="$4" generation="$5" tl="$6"
  _sqlite_data "$team" "SELECT json_object('type','sync_read_frontier','member_id',f.member_id,
      'server_seq',f.server_seq) FROM sync_read_prepared f JOIN sync_read_members rm
      ON rm.local_team=f.local_team AND rm.server_instance_id=f.server_instance_id
     AND rm.remote_team_id=f.remote_team_id AND rm.protocol_version=f.protocol_version
     AND rm.driver_generation=f.driver_generation AND rm.member_id=f.member_id
     WHERE f.local_team='$tl' AND f.server_instance_id='$server' AND f.remote_team_id='$remote'
      AND f.protocol_version=$protocol AND f.driver_generation='$generation'
      AND rm.blocked_reason IS NULL ORDER BY f.member_id;
    SELECT json_object('type','sync_read_exact','member_id',rm.member_id,'wire_id',x.wire_id)
      FROM sync_read_aliases x JOIN sync_read_members rm
        ON rm.local_team=x.local_team AND rm.server_instance_id=x.server_instance_id
       AND rm.remote_team_id=x.remote_team_id AND rm.protocol_version=x.protocol_version
       AND rm.driver_generation=x.driver_generation AND rm.agent=x.agent AND rm.active=1
       AND rm.blocked_reason IS NULL
      JOIN sync_read_prepared f ON f.local_team=rm.local_team
       AND f.server_instance_id=rm.server_instance_id AND f.remote_team_id=rm.remote_team_id
       AND f.protocol_version=rm.protocol_version AND f.driver_generation=rm.driver_generation
       AND f.member_id=rm.member_id
     WHERE x.local_team='$tl' AND x.server_instance_id='$server'
       AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
       AND x.driver_generation='$generation' AND x.server_seq IS NOT NULL
       AND CAST(x.server_seq AS INTEGER)>f.server_seq
     ORDER BY rm.member_id,x.wire_id;"
  _sqlite_data "$team" "SELECT json_object('type','sync_read_blocked','member_id',member_id,
      'reason',CASE WHEN name_mismatch=1 THEN 'member-name-mismatch' ELSE blocked_reason END)
      FROM sync_read_members WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation' AND active=1
       AND (name_mismatch=1 OR blocked_reason IS NOT NULL) ORDER BY member_id;"
}

# Derive the remote read frontier and exact wire exceptions from durable local
# outcomes. The authenticated member roster/floor is supplied by the engine.
# Checks a sync_read_context record (the engine's view of the team for one read
# cycle) and sets, for the caller: _RC_FLOOR, _RC_CURRENT, _RC_VALUES (the
# members as a VALUES list), _RC_LOCAL_VALUES, _RC_ROSTER_VALUES, and the INSERT
# statements _RC_INSERT_MEMBERS, _RC_INSERT_LOCAL_AGENTS, _RC_INSERT_ROSTER_SEQS
# for the temp tables incoming_read_members, local_read_agents and
# roster_read_seqs. Returns 13 on any malformed context, as the callers always did.
_sqlite_sync_parse_read_context() {   # <context>
  local context="$1" floor current members local_agents count values="" local_values=""
  local agent insert_members="" insert_local_agents=""
  local ctx_jq ctx_out ctx_rest roster_values roster_seq roster_list=""
  ctx_jq='if (type=="object" and .type=="sync_read_context" and (.min_available_seq|type)=="string" and
      (.current_seq|type)=="string" and (.members|type)=="array" and
      (.local_agents|type)=="array" and (.local_agents|length)<=1000 and
      ((.local_agents|unique|length)==(.local_agents|length)) and all(.local_agents[];
        (type=="string") and length>0) and
      (.members|length)<=1000 and all(.members[];
        ((.member_id|type)=="string") and ((.name|type)=="string") and (.name|length)>0)) then
    if ((.roster_seqs|type)=="null" or ((.roster_seqs|type)=="array" and
      (.roster_seqs|length)<=10000 and all(.roster_seqs[];
        (type=="string") and test("\\A(0|[1-9][0-9]{0,18})\\z")))) then
      "ok", (.min_available_seq|sub("\\n+\\z";"")|@json), (.current_seq|sub("\\n+\\z";"")|@json),
      ([.roster_seqs // [] | .[] | "(" + . + ")"] | join(",")),
      (.roster_seqs // [] | .[]), "end"
    else "badroster" end
  else "bad" end'
  ctx_out=$(printf '%s\n' "$context" | _sqlite_sync_jq -r "$ctx_jq" 2>/dev/null) || ctx_out=bad
  case "$ctx_out" in
    ok$'\n'*) ;;
    badroster)
      echo "agmsg: sqlite-sync: roster_seqs is not a list of at most 10000 canonical sequences (#968)" >&2
      _sqlite_sync_why; return 13 ;;
    *) _sqlite_sync_why; return 13 ;;
  esac
  ctx_rest="${ctx_out#ok$'\n'}"
  floor="${ctx_rest%%$'\n'*}"; ctx_rest="${ctx_rest#*$'\n'}"
  current="${ctx_rest%%$'\n'*}"; ctx_rest="${ctx_rest#*$'\n'}"
  roster_values="${ctx_rest%%$'\n'*}"; ctx_rest="${ctx_rest#*$'\n'}"
  # The list ends at the first "end" line, and nothing may follow it.
  case "$ctx_rest" in
    end) ;;
    *$'\n'end) roster_list="${ctx_rest%$'\n'end}" ;;
    *) _sqlite_sync_why; return 13 ;;
  esac
  case "$roster_list" in *end*) _sqlite_sync_why; return 13 ;; esac
  while IFS= read -r roster_seq; do
    [ -n "$roster_seq" ] || continue
    _sqlite_sync_sequence "$roster_seq" || {
      echo "agmsg: sqlite-sync: roster_seqs carries '$roster_seq', which is not a canonical sequence (#968)" >&2
      _sqlite_sync_why; return 13
    }
  done <<EOF
$roster_list
EOF
  # The two sequences came as JSON strings, trailing newlines dropped as the command substitution
  # that read them one call each used to drop them: only plain digits are left once the quotes are
  # taken off.
  floor="${floor#\"}"; floor="${floor%\"}"
  current="${current#\"}"; current="${current%\"}"
  case "$floor:$current" in *[!0-9:]*|:*|*:) _sqlite_sync_why; return 13 ;; esac
  _sqlite_sync_decimal_le "$floor" "$current" &&
    _sqlite_sync_decimal_le "$current" 9223372036854775807 || { _sqlite_sync_why; return 13; }
  # One jq call builds the whole VALUES list (it used to start two jq and a grep per member, every
  # cycle). A member id that is not a UUIDv7 yields a marker no valid list contains. The program is
  # in a variable for the bash 3.2 reason given above; a quote in a name is doubled as _sqlite_lit does.
  local members_jq
  members_jq='[.members[] | if (.member_id | test("\\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\\z"))
      then "(\u0027" + .member_id + "\u0027,\u0027" + (.name | gsub("\u0027"; "\u0027\u0027")) + "\u0027)"
      else "\u0000INVALID" end] | (length | tostring) + "\u001f" + join(",")'
  members=$(printf '%s\n' "$context" | _sqlite_sync_jq -r "$members_jq") || { _sqlite_sync_why; return 13; }
  case "$members" in *INVALID*) _sqlite_sync_why; return 13 ;; esac
  count="${members%%$'\x1f'*}"
  values="${members#*$'\x1f'}"
  local_agents=$(printf '%s\n' "$context" | _sqlite_sync_jq -r '.local_agents[]')
  while IFS= read -r agent; do
    [ -n "$agent" ] || continue
    local_values="${local_values}${local_values:+,}('$(_sqlite_lit "$agent")')"
  done <<EOF
$local_agents
EOF
  if [ "$count" -gt 0 ]; then
    insert_members="INSERT INTO incoming_read_members VALUES $values;"
  fi
  # Sequences the engine knows to be roster mutations (#968). They occupy
  # server sequence numbers but are, by design, not messages: the engine routes
  # them to the roster driver, so they never gain a sync_messages mapping and
  # (on the engine pull path) never enter sync_quarantine at all. Without this
  # list the contiguity check below reads every one of them as a hole and pins
  # the frontier at the first -- which is seq 1, the founding member_joined, on
  # every team ever created. Validated above as decimal strings, so they are
  # emitted as integers here without further quoting. Absent list => empty
  # table => today's behavior (a frontier that cannot advance), never a
  # frontier advanced on evidence that was not supplied.
  local insert_roster_seqs=""
  if [ -n "$roster_values" ]; then
    insert_roster_seqs="INSERT OR IGNORE INTO roster_read_seqs VALUES $roster_values;"
  fi
  if [ -n "$local_values" ]; then
    insert_local_agents="INSERT INTO local_read_agents VALUES $local_values;"
  fi
  _RC_FLOOR="$floor"; _RC_CURRENT="$current"; _RC_VALUES="$values"
  _RC_LOCAL_VALUES="$local_values"; _RC_ROSTER_VALUES="$roster_values"
  _RC_INSERT_MEMBERS="$insert_members"; _RC_INSERT_LOCAL_AGENTS="$insert_local_agents"
  _RC_INSERT_ROSTER_SEQS="$insert_roster_seqs"
}

storage_sync_prepare_read_state() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl context floor current members local_agents count values="" local_values=""
  local member id name agent insert_members="" insert_local_agents=""
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  context=$(cat)
  # The same context as the one a stored answer was worked out for, and nothing changed in the
  # store since: that context was checked then, so none of the per-member checks below need to run
  # again (they start a process or two per member, every cycle).
  local raw_lit pre
  _sqlite_sync_lit_into "$context"; raw_lit="$_SQLITE_SYNC_LIT"
  pre=$(_sqlite_data_stdin "$team" "SELECT 1 FROM sync_read_mark m
    WHERE m.local_team='$tl' AND m.server_instance_id='$server' AND m.remote_team_id='$remote'
      AND m.protocol_version=$protocol AND m.driver_generation='$generation' AND m.algo='read-v3'
      AND m.ctx_raw='$raw_lit'
      AND m.n=COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0);" 2>/dev/null) || pre=""
  if [ "$pre" = 1 ]; then
    _sqlite_sync_read_state_output "$team" "$server" "$remote" "$protocol" "$generation" "$tl"
    return $?
  fi
  # One jq call checks the context and prints the fields the rest of this step needs, one per line
  # (it used to be six calls, every changed cycle). Line 1 is "ok", "bad" (the shape) or
  # "badroster" (the roster list); then min_available_seq and current_seq as JSON strings, the
  # roster VALUES list, each roster sequence, and "end". Anything else -- a second JSON value in the
  # context, a jq error, a field that is not a plain string -- is refused as the shape was.
  # The roster list is checked after the shape, and a refusal of it is told
  # apart from the eight context checks by its own message (#968, #911). The bound is the
  # size the contract test actually passes through this path (10,000): the
  # list is one entry per roster mutation the team ever applied, so a team
  # past it has had ten thousand joins, leaves or renames, which is a signal
  # to look at the design, not a size to wave through. Over the bound is
  # refused (13), which leaves the frontier where it was -- the safe side.
  # Shape and size in jq, then the DOMAIN per entry through
  # _sqlite_sync_sequence -- the same bound (9223372036854775807) this
  # function already holds current_seq to, a hundred lines above. Two review
  # findings shaped this:
  #   - Shape alone let 9223372036854775808..9999999999999999999 through. The
  #     temp table's INTEGER PRIMARY KEY (a rowid alias) refuses such a value
  #     outright, so the whole read-prepare transaction died with a datatype
  #     mismatch -- neither a 13 nor "no evidence", a way of failing the
  #     contract does not name. Hence the domain check.
  #   - The shape test is anchored \A..\z, not ^..$: in jq's regex engine $
  #     also matches before one trailing newline, so "1\n" passed as a
  #     sequence; the per-entry loop below then read "1", skipped the empty
  #     line, and the SQL got (1\n), which SQLite accepts as 1 -- a malformed
  #     entry exempting a real sequence, the one direction this must never
  #     take. With absolute anchors no accepted entry can carry a newline, so
  #     the line-framed loop sees exactly the entries jq accepted.
  # Pure bash per entry, no fork; at most 10,000 entries.
  # The jq program lives in a variable: bash 3.2 misparses the backslashes of
  # \A and \z when they sit in a quoted string inside $( ), and the check
  # then fails closed for every list (macOS CI, and the same 3.2 divergence
  # #928 met with a quote). The same reason _SQLITE_SYNC_WIRE_RE is a variable.
  _sqlite_sync_parse_read_context "$context" || return $?
  floor="$_RC_FLOOR"; current="$_RC_CURRENT"; values="$_RC_VALUES"
  local_values="$_RC_LOCAL_VALUES"; roster_values="$_RC_ROSTER_VALUES"
  insert_members="$_RC_INSERT_MEMBERS"; insert_local_agents="$_RC_INSERT_LOCAL_AGENTS"
  local insert_roster_seqs="$_RC_INSERT_ROSTER_SEQS"

  # What this step reads and writes, and why it is split in two (the store-lock fix).
  #
  # It used to be ONE BEGIN IMMEDIATE ... COMMIT that rebuilt every member's frontier from the whole
  # message history on every cycle, whether or not anything had changed: on a 500 MB store that held
  # the writer lock for seconds and made every send wait out its busy timeout. Now:
  #   1. Nothing changed since the mark was written (same context, same change counter, same
  #      generation): the stored result is returned. No scan, no writer lock, no write.
  #   2. Something changed: the frontiers are worked out in a READ transaction (a snapshot; sends and
  #      pulls go on in parallel), and only the small result is written in a short BEGIN IMMEDIATE
  #      that first checks that the change counter is still the one the snapshot saw.
  #   3. A frontier is MAX(base, ...) where base is what the server already confirmed for that
  #      member, and every condition that stops it is looked for only above base. So nothing at or
  #      below the lowest base can change an answer, and the held set is built only above it: the
  #      cost follows the span above the slowest member, not the length of the history.
  # A lost check is worked out again once from a fresh snapshot; after a second loss the result of
  # the third snapshot is written if nothing that could LOWER an answer changed in between (a
  # change that can only raise one cannot make a stored frontier too high, and marks only rise);
  # otherwise the cycle is skipped and said so. The long lock is never taken.
  local algo="read-v3" skip="" attempt=1 mode=full errf="" cond="" rc=0 stamp
  _sqlite_sync_lit_into "$floor|$current|$values|$local_values|$roster_values"
  local ctx_lit="$_SQLITE_SYNC_LIT"
  _sqlite_sync_lit_into "$roster_values"
  local roster_lit="$_SQLITE_SYNC_LIT"
  # Whether the stored answer still holds, and how many cycles in a row were skipped, in one
  # sqlite3 call (two before): "<1 or 0>|<skips>".
  local skips read_begin read_mid
  skip=$(_sqlite_data_stdin "$team" "SELECT EXISTS(SELECT 1 FROM sync_read_mark m
    WHERE m.local_team='$tl' AND m.server_instance_id='$server' AND m.remote_team_id='$remote'
      AND m.protocol_version=$protocol AND m.driver_generation='$generation' AND m.algo='$algo'
      AND m.ctx='$ctx_lit'
      AND m.n=COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0))
    || '|' || COALESCE((SELECT skips FROM sync_read_dirty WHERE local_team='$tl'),0);") ||
    { _sqlite_sync_why; return 13; }
  skips="${skip#*|}"; skip="${skip%%|*}"
  case "$skip" in 0|1) ;; *) _sqlite_sync_why; return 13 ;; esac
  if [ "$skip" != 1 ]; then
    errf=$(mktemp "${TMPDIR:-/tmp}/agmsg-read-prepare-err.XXXXXX") || { _sqlite_sync_why; return 13; }
    # A cycle that was skipped three times running is worked out once under the writer lock, like
    # the step always did: a store whose changes never stop must still get an answer. The count is
    # reset by any cycle that writes.
    case "$skips" in ''|*[!0-9]*) skips=0 ;; esac
    [ "$skips" -lt 3 ] || mode=locked
    while :; do
      if [ "$mode" = locked ]; then
        read_begin="BEGIN IMMEDIATE;"; read_mid=""
      else
        read_begin="BEGIN;"
        read_mid="COMMIT;
${AGMSG_TEST_READ_PREPARE_BETWEEN:-}
    -- The short write.
    BEGIN IMMEDIATE;"
      fi
      # The check in the short write: the counter the snapshot saw, and the generation. The last
      # attempt checks only the counter of changes that could lower an answer.
      if [ "$mode" = low ]; then
        cond="COALESCE((SELECT d.n_low FROM sync_read_dirty d WHERE d.local_team='$tl'),0)=wm.n_low"
      else
        cond="COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0)=wm.n"
      fi
      : > "$errf"
      _sqlite_exec_stdin "$db" "$read_begin
    CREATE TEMP TABLE incoming_read_members(member_id TEXT UNIQUE,agent TEXT UNIQUE);
    CREATE TEMP TABLE local_read_agents(agent TEXT PRIMARY KEY);
    CREATE TEMP TABLE roster_read_seqs(server_seq INTEGER PRIMARY KEY);
    $insert_members
    $insert_local_agents
    $insert_roster_seqs
    -- The snapshot starts at the next statement and ends at the COMMIT below.
    CREATE TEMP TABLE wm AS SELECT
      COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0) AS n,
      COALESCE((SELECT d.n_low FROM sync_read_dirty d WHERE d.local_team='$tl'),0) AS n_low,
      (SELECT generation FROM sync_store_metadata WHERE singleton=1) AS gen;
    -- Each member as it will stand after this call: the name it keeps, whether it still matches a
    -- local agent, and the base the server already confirmed (never below the floor).
    CREATE TEMP TABLE calc_members AS
      SELECT i.member_id AS member_id, COALESCE(rm.agent,i.agent) AS agent,
             CASE WHEN rm.member_id IS NOT NULL AND rm.agent<>i.agent THEN 1
                  WHEN EXISTS(SELECT 1 FROM local_read_agents l WHERE l.agent=i.agent) THEN 0
                  ELSE 1 END AS name_mismatch,
             MAX(CAST(COALESCE(rm.remote_server_seq,'0') AS INTEGER),$floor) AS base
        FROM incoming_read_members i LEFT JOIN sync_read_members rm
          ON rm.local_team='$tl' AND rm.server_instance_id='$server' AND rm.remote_team_id='$remote'
         AND rm.protocol_version=$protocol AND rm.driver_generation='$generation'
         AND rm.member_id=i.member_id;
    -- Pins that still stand. A pin is the first bad sequence of a member that cannot advance past it;
    -- it is used only if (1) the mark of the write that stored it is still current for everything that
    -- could add, move or remove a bad sequence at or below the tip (n_low, the same context roster),
    -- (2) the member's confirmed base is still below it, (3) it is still at or below the tip and the
    -- current sequence, and (4) for a member's own unread message, that message is still unread.
    -- A row above the tip cannot change a bad sequence at or below it, a read can only remove one of
    -- the own-unread kind, and (4) looks at exactly that.
    CREATE TEMP TABLE pin_ok AS
      SELECT p.member_id AS member_id,cm.agent AS agent,cm.base AS base,p.bad AS bad,p.kind AS kind,
             p.msg_id AS msg_id,p.local_position AS local_position
        FROM sync_read_pin p
        JOIN calc_members cm ON cm.member_id=p.member_id AND cm.agent=p.agent AND cm.name_mismatch=0
        JOIN sync_bindings b ON b.local_team=p.local_team AND b.server_instance_id=p.server_instance_id
         AND b.remote_team_id=p.remote_team_id AND b.protocol_version=p.protocol_version
         AND b.driver_generation=p.driver_generation
       WHERE p.local_team='$tl' AND p.server_instance_id='$server' AND p.remote_team_id='$remote'
         AND p.protocol_version=$protocol AND p.driver_generation='$generation'
         AND EXISTS(SELECT 1 FROM sync_read_mark k WHERE k.local_team='$tl'
               AND k.server_instance_id='$server' AND k.remote_team_id='$remote'
               AND k.protocol_version=$protocol AND k.driver_generation='$generation'
               AND k.algo='$algo' AND k.roster='$roster_lit'
               AND k.n_low=(SELECT w.n_low FROM wm w))
         AND p.bad>cm.base AND p.bad<=MIN(CAST(b.transport_cursor AS INTEGER),$current)
         AND (p.kind='global' OR (
               p.local_position>COALESCE((SELECT c.local_position FROM read_cursors c
                  WHERE c.team='$tl' AND c.agent=cm.agent),0)
               AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
                  AND r.team='$tl' AND r.agent=cm.agent AND r.msg_id=p.msg_id)));
    -- The lowest base of a member that has to be walked. Nothing at or below it is read.
    CREATE TEMP TABLE mb AS SELECT MIN(base) AS v FROM calc_members
     WHERE name_mismatch=0 AND member_id NOT IN (SELECT member_id FROM pin_ok);
    DELETE FROM roster_read_seqs WHERE server_seq <= COALESCE((SELECT v FROM mb),9223372036854775807);
    -- Every held sequence above that base once, with what the frontier walk needs from it. The
    -- comparisons on server_seq go through the expression indexes (see the schema above), so
    -- the range is read from the index and the rest of the history is not touched.
    CREATE TEMP TABLE read_held(seq INTEGER NOT NULL,viol INTEGER NOT NULL,
      to_agent TEXT,local_position INTEGER,msg_id TEXT);
    INSERT INTO read_held(seq,viol,to_agent,local_position,msg_id)
    WITH held AS (
      SELECT q.local_team,q.server_instance_id,q.remote_team_id,q.protocol_version,
             q.driver_generation,CAST(q.server_seq AS INTEGER) AS seq,q.status,q.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(q.server_seq AS INTEGER)) AS roster
        FROM sync_quarantine q
       WHERE q.local_team='$tl' AND q.server_instance_id='$server'
         AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
         AND q.driver_generation='$generation'
         AND CAST(q.server_seq AS INTEGER) > (SELECT v FROM mb)
      UNION ALL
      SELECT '$tl','$server','$remote',$protocol,'$generation',r.server_seq,'imported',NULL,1
        FROM roster_read_seqs r
       WHERE NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.local_team='$tl' AND q.server_instance_id='$server'
                           AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
                           AND q.driver_generation='$generation'
                           AND q.server_seq=CAST(r.server_seq AS TEXT))
      UNION ALL
      -- A message whose quarantine row the cleanup removed (#1966) is held by its mapping.
      SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
             m.driver_generation,CAST(m.server_seq AS INTEGER),
             CASE WHEN m.direction='pull' THEN 'imported' ELSE 'reconciled' END,m.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(m.server_seq AS INTEGER))
        FROM sync_messages m
       WHERE m.local_team='$tl' AND m.server_instance_id='$server'
         AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
         AND m.driver_generation='$generation' AND m.server_seq IS NOT NULL
         AND CAST(m.server_seq AS INTEGER) > (SELECT v FROM mb)
         AND NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.local_team='$tl' AND q.server_instance_id='$server'
                           AND q.remote_team_id='$remote' AND q.protocol_version=$protocol
                           AND q.driver_generation='$generation'
                           AND q.server_seq=m.server_seq)
    ), joined AS (
      SELECT h.seq,
             CASE WHEN h.status NOT IN ('imported','reconciled')
                    OR (m.local_position IS NULL AND h.roster=0) THEN 1 ELSE 0 END AS viol,
             e.to_agent,m.local_position,e.id AS msg_id
        FROM held h
        LEFT JOIN sync_messages m ON m.server_instance_id=h.server_instance_id
         AND m.remote_team_id=h.remote_team_id AND m.protocol_version=h.protocol_version
         AND m.wire_id=h.wire_id
        LEFT JOIN events e ON e.seq=m.local_position
    )
    SELECT seq,viol,to_agent,local_position,msg_id FROM joined;
    CREATE INDEX temp.read_held_agent ON read_held(to_agent,seq);
    CREATE TEMP TABLE read_seq(seq INTEGER PRIMARY KEY,viol INTEGER NOT NULL,dup INTEGER NOT NULL);
    INSERT INTO read_seq SELECT seq,MAX(viol),COUNT(*)>1 FROM read_held GROUP BY seq;
    CREATE TEMP TABLE read_gap(seq INTEGER PRIMARY KEY);
    INSERT INTO read_gap SELECT s.seq+1 FROM read_seq s
     WHERE s.seq<9223372036854775807
       AND NOT EXISTS(SELECT 1 FROM read_seq n WHERE n.seq=s.seq+1);
    CREATE TEMP TABLE calc_prepared(member_id TEXT PRIMARY KEY,server_seq TEXT NOT NULL);
    CREATE TEMP TABLE calc_runs AS
      SELECT cm.member_id AS member_id,cm.agent AS agent,cm.base AS base,
             CAST(b.transport_cursor AS INTEGER) AS tip,
             MIN(CAST(b.transport_cursor AS INTEGER),$current) AS top,
             CASE WHEN NOT EXISTS(SELECT 1 FROM read_seq s WHERE s.seq=cm.base+1)
                  THEN cm.base+1
                  ELSE (SELECT MIN(g.seq) FROM read_gap g WHERE g.seq>cm.base+1) END AS hole
        FROM calc_members cm JOIN sync_bindings b
          ON b.local_team='$tl' AND b.server_instance_id='$server' AND b.remote_team_id='$remote'
         AND b.protocol_version=$protocol AND b.driver_generation='$generation'
       WHERE cm.name_mismatch=0 AND cm.member_id NOT IN (SELECT member_id FROM pin_ok);
    CREATE TEMP TABLE calc_bad AS
      SELECT runs.member_id AS member_id,(SELECT MIN(v) FROM (
          SELECT runs.base+1 AS v
           WHERE NOT EXISTS(SELECT 1 FROM read_seq s
                             WHERE s.seq>runs.base AND s.seq<=runs.top)
          UNION ALL
          SELECT runs.hole
           WHERE EXISTS(SELECT 1 FROM read_seq s
                         WHERE s.seq>runs.hole AND s.seq<=runs.top)
          UNION ALL
          SELECT MIN(s.seq) FROM read_seq s
           WHERE s.seq>runs.base AND s.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top)) AND s.viol=1
          UNION ALL
          SELECT MIN(s.seq)+1 FROM read_seq s
           WHERE s.seq>runs.base AND s.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top)) AND s.dup=1
          UNION ALL
          SELECT MIN(h.seq) FROM read_held h
           WHERE h.to_agent=runs.agent
             AND h.seq>runs.base AND h.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top))
             AND h.local_position>COALESCE((SELECT local_position FROM read_cursors c
                   WHERE c.team='$tl' AND c.agent=runs.agent),0)
             AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
                   AND r.team='$tl' AND r.agent=runs.agent AND r.msg_id=h.msg_id))) AS seq,
             (SELECT MIN(h.seq) FROM read_held h
               WHERE h.to_agent=runs.agent
                 AND h.seq>runs.base AND h.seq<=MIN(runs.top,COALESCE(runs.hole-1,runs.top))
                 AND h.local_position>COALESCE((SELECT local_position FROM read_cursors c
                       WHERE c.team='$tl' AND c.agent=runs.agent),0)
                 AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
                       AND r.team='$tl' AND r.agent=runs.agent AND r.msg_id=h.msg_id)) AS own,
             NOT EXISTS(SELECT 1 FROM read_seq s WHERE s.seq>runs.base AND s.seq<=runs.top) AS norows
        FROM calc_runs runs;
    INSERT INTO calc_prepared
      SELECT runs.member_id,
             CAST(MAX(runs.base,MIN(runs.tip,$current,COALESCE(bad.seq-1,$current))) AS TEXT)
        FROM calc_runs runs JOIN calc_bad bad ON bad.member_id=runs.member_id;
    -- A pinned member stands at the sequence before its pin: the pin is above its base and at or
    -- below the tip and the current sequence, so that is the value the walk would give.
    INSERT INTO calc_prepared SELECT member_id,CAST(bad-1 AS TEXT) FROM pin_ok;
    -- What to keep for the next cycle: members whose walk stopped at a bad sequence that counts
    -- (not the case of nothing above the base yet, which a new row above the tip would end).
    CREATE TEMP TABLE calc_pins AS
      SELECT r.member_id AS member_id,r.agent AS agent,b.seq AS bad,
             CASE WHEN b.seq=b.own THEN 'own' ELSE 'global' END AS kind,
             MIN(h.msg_id) AS msg_id,MIN(h.local_position) AS local_position
        FROM calc_runs r JOIN calc_bad b ON b.member_id=r.member_id
        LEFT JOIN read_held h ON b.seq=b.own AND h.to_agent=r.agent AND h.seq=b.seq
       WHERE b.seq IS NOT NULL AND b.norows=0 AND b.seq>r.base AND b.seq<=r.top
       GROUP BY r.member_id
      HAVING b.own IS NULL OR b.seq<>b.own OR MIN(h.msg_id) IS NOT NULL;
    -- The reads this machine made of messages above that base, as the aliases the server is told
    -- about; only those can ever be sent (a frontier is never below a base).
    CREATE TEMP TABLE calc_aliases AS
      SELECT m.local_team AS local_team,m.server_instance_id AS server_instance_id,
             m.remote_team_id AS remote_team_id,m.protocol_version AS protocol_version,
             m.driver_generation AS driver_generation,e.to_agent AS agent,m.local_id AS local_id,
             m.wire_id AS wire_id,m.server_seq AS server_seq
        FROM sync_messages m JOIN events e ON e.seq=m.local_position
       WHERE m.local_team='$tl' AND m.server_instance_id='$server'
         AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
         AND m.driver_generation='$generation' AND m.server_seq IS NOT NULL
         AND CAST(m.server_seq AS INTEGER) > COALESCE((SELECT v FROM mb),9223372036854775807)
         AND EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
           AND r.team=e.team AND r.agent=e.to_agent AND r.msg_id=e.id)
         AND NOT EXISTS(SELECT 1 FROM sync_read_aliases a
           WHERE a.local_team=m.local_team AND a.server_instance_id=m.server_instance_id
             AND a.remote_team_id=m.remote_team_id AND a.protocol_version=m.protocol_version
             AND a.driver_generation=m.driver_generation AND a.agent=e.to_agent
             AND a.local_id=m.local_id);
    -- A pinned member is left out of the lowest base, but its own reads above ITS base are still told
    -- to the server: they come from that agent's read events (an index lookup per read), not from
    -- a walk of the messages above its base. A member that never reads has none.
    -- CROSS JOIN fixes that order (pin, its reads, the read message, its mapping). Left to the
    -- planner, it can walk every mapped message of the team and, for each, every read of the
    -- team: about eleven minutes for 48,500 messages and their reads.
    INSERT INTO calc_aliases
      SELECT m.local_team,m.server_instance_id,m.remote_team_id,m.protocol_version,
             m.driver_generation,po.agent,m.local_id,m.wire_id,m.server_seq
        FROM pin_ok po
        CROSS JOIN events r ON r.type='message_read' AND r.team='$tl' AND r.agent=po.agent
        CROSS JOIN events e ON e.id=r.msg_id AND e.team=r.team AND e.to_agent=po.agent
        CROSS JOIN sync_messages m ON m.local_team='$tl' AND m.server_instance_id='$server'
         AND m.remote_team_id='$remote' AND m.protocol_version=$protocol
         AND m.driver_generation='$generation' AND m.local_position=e.seq
       WHERE m.server_seq IS NOT NULL AND CAST(m.server_seq AS INTEGER)>po.base
         AND NOT EXISTS(SELECT 1 FROM sync_read_aliases a
           WHERE a.local_team=m.local_team AND a.server_instance_id=m.server_instance_id
             AND a.remote_team_id=m.remote_team_id AND a.protocol_version=m.protocol_version
             AND a.driver_generation=m.driver_generation AND a.agent=po.agent
             AND a.local_id=m.local_id);
${AGMSG_TEST_READ_PREPARE_DURING:-}
    $read_mid
    CREATE TEMP TABLE sync_read_own AS SELECT
      COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0) AS n,
      COALESCE((SELECT d.n_low FROM sync_read_dirty d WHERE d.local_team='$tl'),0) AS n_low;
    CREATE TEMP TABLE sync_read_recheck(ok INTEGER CONSTRAINT sync_read_recheck CHECK(ok=1));
    INSERT INTO sync_read_recheck SELECT CASE WHEN $cond
      AND (SELECT generation FROM sync_store_metadata WHERE singleton=1)=wm.gen THEN 1 ELSE 0 END FROM wm;
    UPDATE sync_read_members SET active=0 WHERE local_team='$tl'
      AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation' AND active=1
      AND member_id NOT IN (SELECT member_id FROM incoming_read_members);
    INSERT INTO sync_read_members
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,member_id,agent,remote_agent,active,name_mismatch,
       remote_server_seq,min_available_seq)
    SELECT '$tl','$server','$remote',$protocol,'$generation',i.member_id,i.agent,i.agent,1,
           cm.name_mismatch,'$floor','$floor'
      FROM incoming_read_members i JOIN calc_members cm ON cm.member_id=i.member_id
     WHERE NOT EXISTS(SELECT 1 FROM sync_read_members x
        WHERE x.local_team='$tl' AND x.server_instance_id='$server' AND x.remote_team_id='$remote'
          AND x.protocol_version=$protocol AND x.driver_generation='$generation'
          AND x.member_id=i.member_id AND x.active=1 AND x.remote_agent=i.agent
          AND x.name_mismatch=cm.name_mismatch
          AND CAST(x.remote_server_seq AS INTEGER)>=$floor
          AND CAST(x.min_available_seq AS INTEGER)>=$floor)
    ON CONFLICT(local_team,server_instance_id,remote_team_id,protocol_version,
                driver_generation,member_id) DO UPDATE SET
      remote_agent=excluded.agent,active=1,
      name_mismatch=CASE WHEN sync_read_members.agent=excluded.agent
        AND EXISTS(SELECT 1 FROM local_read_agents l WHERE l.agent=excluded.agent)
        THEN 0 ELSE 1 END,
      remote_server_seq=CAST(MAX(CAST(sync_read_members.remote_server_seq AS INTEGER),$floor) AS TEXT),
      min_available_seq=CAST(MAX(CAST(sync_read_members.min_available_seq AS INTEGER),$floor) AS TEXT);
    INSERT OR IGNORE INTO sync_read_aliases
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,agent,local_id,wire_id,server_seq)
    SELECT local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,agent,local_id,wire_id,server_seq FROM calc_aliases;
    UPDATE sync_read_aliases AS x SET server_seq=(
      SELECT m.server_seq FROM sync_messages m
       WHERE m.local_team=x.local_team AND m.server_instance_id=x.server_instance_id
         AND m.remote_team_id=x.remote_team_id AND m.protocol_version=x.protocol_version
         AND m.driver_generation=x.driver_generation AND m.local_id=x.local_id
         AND m.wire_id=x.wire_id)
     WHERE x.local_team='$tl' AND x.server_instance_id='$server'
       AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
       AND x.driver_generation='$generation' AND x.server_seq IS NULL;
    DELETE FROM sync_read_prepared WHERE local_team='$tl'
      AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation';
    INSERT INTO sync_read_prepared
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,member_id,server_seq)
    SELECT '$tl','$server','$remote',$protocol,'$generation',c.member_id,
           CAST(MAX(CAST(c.server_seq AS INTEGER),COALESCE((SELECT CAST(x.remote_server_seq AS INTEGER)
             FROM sync_read_members x WHERE x.local_team='$tl' AND x.server_instance_id='$server'
              AND x.remote_team_id='$remote' AND x.protocol_version=$protocol
              AND x.driver_generation='$generation' AND x.member_id=c.member_id),0)) AS TEXT)
      FROM calc_prepared c;
    -- A member the server refused for too many exact reads (#2467) is tried again by itself once
    -- the cause can have gone: its frontier moved past the one that was refused (the message that
    -- held it back was read), or the refusal came from a build that did not keep that frontier,
    -- AND the exact reads it would send now are within the limit the server named (the server
    -- accepts up to and including it). Refused again,
    -- it is blocked again with the new frontier, so the same refusal cannot repeat every cycle.
    UPDATE sync_read_members AS rm SET blocked_reason=NULL,blocked_frontier=NULL,blocked_limit=NULL
     WHERE rm.local_team='$tl' AND rm.server_instance_id='$server'
       AND rm.remote_team_id='$remote' AND rm.protocol_version=$protocol
       AND rm.driver_generation='$generation' AND rm.active=1
       AND rm.blocked_reason='read-state-limit-exceeded'
       AND EXISTS(SELECT 1 FROM sync_read_prepared f
         WHERE f.local_team=rm.local_team AND f.server_instance_id=rm.server_instance_id
           AND f.remote_team_id=rm.remote_team_id AND f.protocol_version=rm.protocol_version
           AND f.driver_generation=rm.driver_generation AND f.member_id=rm.member_id
           AND (rm.blocked_frontier IS NULL
                OR CAST(f.server_seq AS INTEGER)>CAST(rm.blocked_frontier AS INTEGER))
           AND (SELECT COUNT(*) FROM sync_read_aliases x
                 WHERE x.local_team=rm.local_team AND x.server_instance_id=rm.server_instance_id
                   AND x.remote_team_id=rm.remote_team_id AND x.protocol_version=rm.protocol_version
                   AND x.driver_generation=rm.driver_generation AND x.agent=rm.agent
                   AND x.server_seq IS NOT NULL
                   AND CAST(x.server_seq AS INTEGER)>CAST(f.server_seq AS INTEGER))
               <=COALESCE(rm.blocked_limit,4096));
    DELETE FROM sync_read_pin WHERE local_team='$tl' AND server_instance_id='$server'
      AND remote_team_id='$remote' AND protocol_version=$protocol AND driver_generation='$generation';
    INSERT INTO sync_read_pin
      (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
       member_id,agent,bad,kind,msg_id,local_position)
    SELECT '$tl','$server','$remote',$protocol,'$generation',member_id,agent,bad,kind,msg_id,local_position
      FROM calc_pins;
    INSERT INTO sync_read_pin
      (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
       member_id,agent,bad,kind,msg_id,local_position)
    SELECT '$tl','$server','$remote',$protocol,'$generation',member_id,agent,bad,kind,msg_id,local_position
      FROM pin_ok;
    INSERT OR REPLACE INTO sync_read_mark
      (local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,
       algo,n,n_low,ctx,ctx_raw,roster,runs)
    SELECT '$tl','$server','$remote',$protocol,'$generation','$algo',
           wm.n+(COALESCE((SELECT d.n FROM sync_read_dirty d WHERE d.local_team='$tl'),0)-o.n),
           wm.n_low+(COALESCE((SELECT d.n_low FROM sync_read_dirty d WHERE d.local_team='$tl'),0)-o.n_low),
           '$ctx_lit','$raw_lit','$roster_lit',
           COALESCE((SELECT x.runs FROM sync_read_mark x WHERE x.local_team='$tl'
             AND x.server_instance_id='$server' AND x.remote_team_id='$remote'
             AND x.protocol_version=$protocol AND x.driver_generation='$generation'),0)+1 FROM wm, sync_read_own o;
    UPDATE sync_read_dirty SET skips=0 WHERE local_team='$tl' AND skips<>0;
    COMMIT;" >/dev/null 2>"$errf" && rc=0 || rc=$?
      if [ "$rc" -eq 0 ]; then break; fi
      if grep -q 'sync_read_recheck' "$errf" 2>/dev/null; then
        # The check failed: the transaction wrote nothing. Work it out again from a fresh snapshot.
        if [ "$attempt" -lt 3 ]; then
          attempt=$((attempt + 1))
          [ "$attempt" -lt 3 ] || mode=low
          continue
        fi
        rm -f "$errf"
        # Counted in its own tiny write (no scan), so a run of skipped cycles ends in a locked one.
        _sqlite_data_stdin "$team" "INSERT INTO sync_read_dirty(local_team,n,n_low,skips) VALUES('$tl',0,0,1)
          ON CONFLICT(local_team) DO UPDATE SET skips=skips+1;" >/dev/null 2>&1 || true
        printf '{"type":"sync_read_skipped","reason":"changed-while-preparing"}\n'
        return 0
      fi
      cat "$errf" >&2
      rm -f "$errf"
      _sqlite_sync_why; return 13
    done
    rm -f "$errf"
  fi

  _sqlite_sync_read_state_output "$team" "$server" "$remote" "$protocol" "$generation" "$tl"
}

# Persist a server-declared exact-set limit for one member. Prepared local facts
# remain untouched and can be retried after operator remediation.
storage_sync_block_read_state() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl input member reason limit fields
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"; input=$(cat)
  # One jq call: member, reason, and the per-member limit the server named (absent from an older
  # engine, which leaves the default the protocol states).
  fields=$(printf '%s\n' "$input" | _sqlite_sync_jq -r 'select(.type=="sync_read_block")
    | [(.member_id // ""), (.reason // ""), ((.limit // 4096) | tostring)] | join(" ")')
  member="${fields%% *}"; fields="${fields#* }"; reason="${fields%% *}"; limit="${fields#* }"
  printf '%s\n' "$member" | grep -Eq \
    '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' || { _sqlite_sync_why; return 13; }
  [ "$reason" = read-state-limit-exceeded ] || { _sqlite_sync_why; return 13; }
  case "$limit" in ''|*[!0-9]*|0*) _sqlite_sync_why; return 13 ;; esac
  [ "${#limit}" -le 9 ] || { _sqlite_sync_why; return 13; }
  # The frontier this refusal was for is kept with it: the member is tried again only once its
  # frontier has moved past it (see storage_sync_prepare_read_state), so the same refusal cannot
  # come back every cycle.
  agmsg_sqlite "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE sync_read_block_assert(ok INTEGER CHECK(ok=1));
    UPDATE sync_read_members SET blocked_reason='$reason',blocked_limit=$limit,
      blocked_frontier=(SELECT f.server_seq FROM sync_read_prepared f
        WHERE f.local_team=sync_read_members.local_team
          AND f.server_instance_id=sync_read_members.server_instance_id
          AND f.remote_team_id=sync_read_members.remote_team_id
          AND f.protocol_version=sync_read_members.protocol_version
          AND f.driver_generation=sync_read_members.driver_generation
          AND f.member_id=sync_read_members.member_id)
     WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation' AND member_id='$member' AND active=1;
    INSERT INTO sync_read_block_assert VALUES(changes());
    COMMIT;" >/dev/null || { _sqlite_sync_why; return 13; }
  printf '{"type":"sync_read_blocked","member_id":"%s","reason":"%s"}\n' "$member" "$reason"
}

storage_sync_unblock_read_state() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl input member
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"; input=$(cat)
  member=$(printf '%s\n' "$input" | _sqlite_sync_jq -r 'select(.type=="sync_read_unblock")|.member_id // empty')
  printf '%s\n' "$member" | grep -Eq \
    '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' || { _sqlite_sync_why; return 13; }
  agmsg_sqlite "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE sync_read_unblock_assert(ok INTEGER CHECK(ok=1));
    INSERT INTO sync_read_unblock_assert SELECT COUNT(*) FROM sync_read_members
     WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation' AND member_id='$member' AND active=1;
    UPDATE sync_read_members SET blocked_reason=NULL,blocked_frontier=NULL,blocked_limit=NULL
     WHERE local_team='$tl' AND server_instance_id='$server'
       AND remote_team_id='$remote' AND protocol_version=$protocol
       AND driver_generation='$generation' AND member_id='$member' AND active=1
       AND blocked_reason='read-state-limit-exceeded';
    COMMIT;" >/dev/null || { _sqlite_sync_why; return 13; }
  printf '{"type":"sync_read_unblocked","member_id":"%s"}\n' "$member"
}

# Merge one authenticated server read-state page and project coverage only onto
# already imported/reconciled local messages. Transport/decrypt cursors are not
# touched by this operation.
storage_sync_apply_read_state() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  # Resolve the jq capability ONCE per entry, in this function's own shell.
  # The wrapper caches in `_AGMSG_JQ_BINARY_OK`, but nearly every call site here
  # is a `$( )` or a pipeline, so the probe ran in a subshell and the cached
  # answer died with it -- measured: 10 probes for one
  # `storage_sync_prepare_read_state`, against 1 for `storage_sync_prepare_push`,
  # which already resolved it at function scope. Warming it here makes the
  # subshells inherit `yes` and collapses that to 1.
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl sql_file line type floor="" current="" member seq wire
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  sql_file=$(mktemp "${TMPDIR:-/tmp}/agmsg-read-sync-sql.XXXXXX") || { _sqlite_sync_why; return 13; }
  _AGMSG_READ_SYNC_SQL_FILE="$sql_file"
  trap 'case "${_AGMSG_READ_SYNC_SQL_FILE:-}" in "${TMPDIR:-/tmp}"/agmsg-read-sync-sql.*) rm -f "$_AGMSG_READ_SYNC_SQL_FILE" ;; esac' EXIT INT TERM HUP
  printf '%s\n' 'BEGIN IMMEDIATE; CREATE TEMP TABLE sync_read_assert(ok INTEGER CHECK(ok=1));' > "$sql_file"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    type=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.type // empty')
    case "$type" in
      sync_read_snapshot)
        [ -z "$floor" ] || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        floor=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.min_available_seq // empty')
        current=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.current_seq // empty')
        case "$floor:$current" in *[!0-9:]*) rm -f "$sql_file"; _sqlite_sync_why; return 13 ;; esac
        _sqlite_sync_decimal_le "$floor" "$current" &&
          _sqlite_sync_decimal_le "$current" 9223372036854775807 || {
            rm -f "$sql_file"; _sqlite_sync_why; return 13;
          }
        ;;
      sync_read_frontier)
        [ -n "$current" ] || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        member=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.member_id // empty')
        seq=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.server_seq // empty')
        case "$seq" in ''|*[!0-9]*) rm -f "$sql_file"; _sqlite_sync_why; return 13 ;; esac
        printf '%s\n' "$member" | grep -Eq \
          '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' \
          || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        _sqlite_sync_decimal_le "$seq" "$current" || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        printf "%s\n" "INSERT INTO sync_read_assert SELECT CASE WHEN EXISTS(
          SELECT 1 FROM sync_read_members WHERE local_team='$tl'
            AND server_instance_id='$server' AND remote_team_id='$remote'
            AND protocol_version=$protocol AND driver_generation='$generation'
            AND member_id='$member' AND active=1) THEN 1 ELSE 0 END;
        UPDATE sync_read_members SET remote_server_seq=
          CAST(MAX(CAST(remote_server_seq AS INTEGER),$seq) AS TEXT)
          WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
            AND protocol_version=$protocol AND driver_generation='$generation'
            AND member_id='$member' AND active=1 AND CAST(remote_server_seq AS INTEGER)<$seq;
        -- A base that really moved changes what the frontier step starts from: it can only rise.
        INSERT INTO sync_read_dirty(local_team,n,n_low) SELECT '$tl',1,0 WHERE changes()>0
          ON CONFLICT(local_team) DO UPDATE SET n=n+1;" >> "$sql_file"
        ;;
      sync_read_exact)
        [ -n "$current" ] || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        member=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.member_id // empty')
        wire=$(printf '%s\n' "$line" | _sqlite_sync_jq -r '.wire_id // empty')
        printf '%s\n' "$member" | grep -Eq \
          '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' \
          || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        printf '%s\n' "$wire" | grep -Eq \
          '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$' \
          || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
        printf "%s\n" "INSERT INTO sync_read_assert SELECT CASE WHEN EXISTS(
          SELECT 1 FROM sync_read_members WHERE local_team='$tl'
            AND server_instance_id='$server' AND remote_team_id='$remote'
            AND protocol_version=$protocol AND driver_generation='$generation'
            AND member_id='$member' AND active=1) THEN 1 ELSE 0 END;
        INSERT OR IGNORE INTO sync_read_remote_exact
          (local_team,server_instance_id,remote_team_id,protocol_version,
           driver_generation,member_id,wire_id)
          SELECT '$tl','$server','$remote',$protocol,'$generation','$member','$wire'
           WHERE EXISTS(SELECT 1 FROM sync_read_members rm WHERE rm.local_team='$tl'
             AND rm.server_instance_id='$server' AND rm.remote_team_id='$remote'
             AND rm.protocol_version=$protocol AND rm.driver_generation='$generation'
             AND rm.member_id='$member' AND rm.active=1);" >> "$sql_file"
        ;;
      *) rm -f "$sql_file"; _sqlite_sync_why; return 13 ;;
    esac
  done
  [ -n "$floor" ] && [ -n "$current" ] || { rm -f "$sql_file"; _sqlite_sync_why; return 13; }
  printf "%s\n" "
    UPDATE sync_read_members SET
      min_available_seq=CAST(MAX(CAST(min_available_seq AS INTEGER),$floor) AS TEXT),
      remote_server_seq=CAST(MAX(CAST(remote_server_seq AS INTEGER),$floor) AS TEXT)
     WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
       AND protocol_version=$protocol AND driver_generation='$generation' AND active=1
       AND (CAST(min_available_seq AS INTEGER)<$floor OR CAST(remote_server_seq AS INTEGER)<$floor);
    INSERT INTO sync_read_dirty(local_team,n,n_low) SELECT '$tl',1,0 WHERE changes()>0
      ON CONFLICT(local_team) DO UPDATE SET n=n+1;
    INSERT INTO events(type,id,team,agent,msg_id,at)
    SELECT 'message_read',lower(hex(randomblob(4)))||'-'||lower(hex(randomblob(2)))||
           '-7'||substr(lower(hex(randomblob(2))),2)||'-8'||substr(lower(hex(randomblob(2))),2)||
           '-'||lower(hex(randomblob(6))),e.team,rm.agent,e.id,
           strftime('%Y-%m-%dT%H:%M:%SZ','now')
      FROM sync_read_members rm JOIN sync_messages m
        ON m.local_team=rm.local_team AND m.server_instance_id=rm.server_instance_id
       AND m.remote_team_id=rm.remote_team_id AND m.protocol_version=rm.protocol_version
       AND m.driver_generation=rm.driver_generation AND m.server_seq IS NOT NULL
      JOIN events e ON e.seq=m.local_position
      LEFT JOIN sync_quarantine q ON q.server_instance_id=m.server_instance_id
       AND q.remote_team_id=m.remote_team_id AND q.protocol_version=m.protocol_version
       AND q.wire_id=m.wire_id
     WHERE rm.local_team='$tl' AND rm.server_instance_id='$server'
       AND rm.remote_team_id='$remote' AND rm.protocol_version=$protocol
       AND rm.driver_generation='$generation' AND rm.active=1 AND e.to_agent=rm.agent
       AND (m.direction='push' OR q.status IN ('imported','reconciled')
            OR q.wire_id IS NULL)
       AND (CAST(m.server_seq AS INTEGER)<=CAST(rm.remote_server_seq AS INTEGER)
         OR EXISTS(SELECT 1 FROM sync_read_remote_exact x
           WHERE x.local_team=rm.local_team AND x.server_instance_id=rm.server_instance_id
             AND x.remote_team_id=rm.remote_team_id AND x.protocol_version=rm.protocol_version
             AND x.driver_generation=rm.driver_generation AND x.member_id=rm.member_id
             AND x.wire_id=m.wire_id))
       AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
         AND r.team=e.team AND r.agent=rm.agent AND r.msg_id=e.id);
    INSERT OR IGNORE INTO read_cursors(team,agent,local_position)
      SELECT '$tl',agent,0 FROM sync_read_members WHERE local_team='$tl'
       AND server_instance_id='$server' AND remote_team_id='$remote'
       AND protocol_version=$protocol AND driver_generation='$generation' AND active=1;
    UPDATE read_cursors SET local_position=MAX(local_position,COALESCE((
      SELECT MIN(e.seq)-1 FROM events e WHERE e.type='message_sent' AND e.team='$tl'
       AND e.to_agent=read_cursors.agent AND e.seq>read_cursors.local_position
       AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
         AND r.team=e.team AND r.agent=read_cursors.agent AND r.msg_id=e.id)
    ),$(_sqlite_highwater))) WHERE team='$tl' AND agent IN (
      SELECT agent FROM sync_read_members WHERE local_team='$tl'
       AND server_instance_id='$server' AND remote_team_id='$remote'
       AND protocol_version=$protocol AND driver_generation='$generation' AND active=1);
    DELETE FROM sync_read_remote_exact AS x WHERE x.local_team='$tl'
      AND x.server_instance_id='$server' AND x.remote_team_id='$remote'
      AND x.protocol_version=$protocol AND x.driver_generation='$generation'
      AND EXISTS(SELECT 1 FROM sync_messages m JOIN sync_read_members rm
        ON rm.local_team=x.local_team AND rm.server_instance_id=x.server_instance_id
       AND rm.remote_team_id=x.remote_team_id AND rm.protocol_version=x.protocol_version
       AND rm.driver_generation=x.driver_generation AND rm.member_id=x.member_id
       WHERE m.server_instance_id=x.server_instance_id AND m.remote_team_id=x.remote_team_id
         AND m.protocol_version=x.protocol_version AND m.wire_id=x.wire_id
         AND m.server_seq IS NOT NULL
         AND CAST(m.server_seq AS INTEGER)<=CAST(rm.remote_server_seq AS INTEGER));
    DELETE FROM sync_read_aliases AS x WHERE x.local_team='$tl'
      AND x.server_instance_id='$server' AND x.remote_team_id='$remote'
      AND x.protocol_version=$protocol AND x.driver_generation='$generation'
      AND x.server_seq IS NOT NULL AND EXISTS(SELECT 1 FROM sync_read_members rm
        WHERE rm.local_team=x.local_team AND rm.server_instance_id=x.server_instance_id
          AND rm.remote_team_id=x.remote_team_id AND rm.protocol_version=x.protocol_version
          AND rm.driver_generation=x.driver_generation AND rm.agent=x.agent
          AND CAST(x.server_seq AS INTEGER)<=CAST(rm.remote_server_seq AS INTEGER));
    COMMIT;" >> "$sql_file"
  if ! agmsg_sqlite -bail "$db" < "$sql_file" >/dev/null 2>&1; then
    rm -f "$sql_file"; trap - EXIT INT TERM HUP; _sqlite_sync_why; return 13
  fi
  rm -f "$sql_file"; trap - EXIT INT TERM HUP; _AGMSG_READ_SYNC_SQL_FILE=""
  _sqlite_data "$team" "SELECT json_object('type','sync_read_apply_result','min_available_seq',
      MAX(min_available_seq),'member_count',COUNT(*)) FROM sync_read_members
    WHERE local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
      AND protocol_version=$protocol AND driver_generation='$generation' AND active=1;"
}

# READ STATE AS COVERED RANGES (feature read-state-ranges).
#
# read-ranges-prepare works out, for each member the engine names, the ranges of server_seq this
# store can vouch for: every sequence in a range has a known outcome here (imported, reconciled, or a
# roster event) and is either not addressed to the member or read by the member. Everything at or
# below the floor is covered. It is the frontier's own rule, applied above each hole too, so the
# answer grows with the member's unread messages, not with the reads.
#
# One sqlite3 call. The work is done in a read transaction (sends and pulls go on meanwhile) into
# temp tables; only the member rows are written, in a short write after it. Nothing here can mark a
# message read: the answer only goes to the server, and what comes back is applied by
# read-ranges-apply.
#
# Output, one JSON line per member: {"type":"sync_read_ranges","member_id","ranges":[[lo,hi],...],
# "clipped_above"} with lo and hi as decimal strings, the floor range first, at most 4,096 ranges
# above it ("clipped_above" is the last sequence sent when more were held back, else null); or
# {"type":"sync_read_blocked","member_id","reason":"member-name-mismatch"} for a member whose name
# does not match a local agent, which is sent nothing.
_SQLITE_SYNC_RANGES_ABOVE_FLOOR=4096
storage_sync_prepare_read_ranges() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_require_jq_binary || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl context floor current limit=$((_SQLITE_SYNC_RANGES_ABOVE_FLOOR + 1))
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  _sqlite_sync_ensure_binding "$team" "$server" "$remote" "$protocol" "$generation" || { _sqlite_sync_why; return 13; }
  context=$(cat)
  _sqlite_sync_parse_read_context "$context" || return $?
  floor="$_RC_FLOOR"; current="$_RC_CURRENT"
  local b="local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
       AND protocol_version=$protocol AND driver_generation='$generation'"
  _sqlite_exec_stdin "$db" "BEGIN;
    CREATE TEMP TABLE incoming_read_members(member_id TEXT UNIQUE,agent TEXT UNIQUE);
    CREATE TEMP TABLE local_read_agents(agent TEXT PRIMARY KEY);
    CREATE TEMP TABLE roster_read_seqs(server_seq INTEGER PRIMARY KEY);
    $_RC_INSERT_MEMBERS
    $_RC_INSERT_LOCAL_AGENTS
    $_RC_INSERT_ROSTER_SEQS
    -- Each member as it stands: the name it keeps and whether it still matches a local agent.
    CREATE TEMP TABLE rr_members AS
      SELECT i.member_id AS member_id, COALESCE(rm.agent,i.agent) AS agent, i.agent AS remote_agent,
             CASE WHEN rm.member_id IS NOT NULL AND rm.agent<>i.agent THEN 1
                  WHEN EXISTS(SELECT 1 FROM local_read_agents l WHERE l.agent=i.agent) THEN 0
                  ELSE 1 END AS name_mismatch
        FROM incoming_read_members i LEFT JOIN sync_read_members rm
          ON rm.${b// AND / AND rm.} AND rm.member_id=i.member_id;
    -- The highest sequence this store can speak for: what it has pulled up to, and never past the
    -- server's current sequence.
    CREATE TEMP TABLE rr_top AS SELECT MIN(CAST(transport_cursor AS INTEGER),$current) AS v
      FROM sync_bindings WHERE $b;
    DELETE FROM roster_read_seqs WHERE server_seq<=$floor OR server_seq>(SELECT v FROM rr_top);
    -- Every held sequence above the floor once, with its recipient and position: the same
    -- classification the frontier step uses (a quarantine row, a roster sequence, or a mapping
    -- whose quarantine row the cleanup removed).
    CREATE TEMP TABLE rr_held(seq INTEGER NOT NULL,viol INTEGER NOT NULL,
      to_agent TEXT,local_position INTEGER,msg_id TEXT);
    INSERT INTO rr_held
    WITH held AS (
      SELECT CAST(q.server_seq AS INTEGER) AS seq,q.status,q.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(q.server_seq AS INTEGER)) AS roster
        FROM sync_quarantine q
       WHERE q.${b// AND / AND q.}
         AND CAST(q.server_seq AS INTEGER)>$floor
         AND CAST(q.server_seq AS INTEGER)<=(SELECT v FROM rr_top)
      UNION ALL
      SELECT r.server_seq,'imported',NULL,1 FROM roster_read_seqs r
       WHERE NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.${b// AND / AND q.}
                           AND q.server_seq=CAST(r.server_seq AS TEXT))
      UNION ALL
      SELECT CAST(m.server_seq AS INTEGER),
             CASE WHEN m.direction='pull' THEN 'imported' ELSE 'reconciled' END,m.wire_id,
             EXISTS(SELECT 1 FROM roster_read_seqs r
                     WHERE r.server_seq=CAST(m.server_seq AS INTEGER))
        FROM sync_messages m
       WHERE m.${b// AND / AND m.} AND m.server_seq IS NOT NULL
         AND CAST(m.server_seq AS INTEGER)>$floor
         AND CAST(m.server_seq AS INTEGER)<=(SELECT v FROM rr_top)
         AND NOT EXISTS(SELECT 1 FROM sync_quarantine q
                         WHERE q.${b// AND / AND q.}
                           AND q.server_seq=m.server_seq)
    )
    -- A mapping whose message is gone (purged above the floor) has no known recipient: it is not
    -- vouched for, so it is a hole for every member rather than covered for all of them.
    SELECT h.seq,
           CASE WHEN h.status NOT IN ('imported','reconciled')
                  OR (e.id IS NULL AND h.roster=0) THEN 1 ELSE 0 END,
           e.to_agent,m.local_position,e.id
      FROM held h
      LEFT JOIN sync_messages m ON m.server_instance_id='$server' AND m.remote_team_id='$remote'
       AND m.protocol_version=$protocol AND m.wire_id=h.wire_id
      LEFT JOIN events e ON e.seq=m.local_position AND e.type='message_sent';
    -- Known sequences: held once, with a known outcome. A sequence held twice is not vouched for.
    CREATE TEMP TABLE rr_known(seq INTEGER PRIMARY KEY);
    INSERT INTO rr_known SELECT seq FROM rr_held GROUP BY seq HAVING MAX(viol)=0 AND COUNT(*)=1;
    -- Runs of consecutive known sequences.
    CREATE TEMP TABLE rr_islands AS SELECT MIN(seq) AS lo,MAX(seq) AS hi
      FROM (SELECT seq,seq-ROW_NUMBER() OVER (ORDER BY seq) AS g FROM rr_known) GROUP BY g;
    -- Each member's own unread messages among the known sequences: the holes that split a run.
    CREATE TEMP TABLE rr_unread AS
      SELECT cm.member_id AS member_id,h.seq AS seq FROM rr_members cm
        JOIN rr_held h ON h.to_agent=cm.agent
       WHERE cm.name_mismatch=0
         AND EXISTS(SELECT 1 FROM rr_known k WHERE k.seq=h.seq)
         AND h.local_position>COALESCE((SELECT c.local_position FROM read_cursors c
               WHERE c.team='$tl' AND c.agent=cm.agent),0)
         AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
               AND r.team='$tl' AND r.agent=cm.agent AND r.msg_id=h.msg_id);
    -- Cut points per member and run: just below and above the run, and each hole in it. A piece is
    -- what lies strictly between two neighbouring cut points.
    CREATE TEMP TABLE rr_pieces AS
      WITH cuts AS (
        SELECT cm.member_id AS member_id,i.lo AS run,i.lo-1 AS p FROM rr_members cm, rr_islands i
         WHERE cm.name_mismatch=0
        UNION ALL
        SELECT cm.member_id,i.lo,i.hi+1 FROM rr_members cm, rr_islands i WHERE cm.name_mismatch=0
        UNION ALL
        SELECT u.member_id,i.lo,u.seq FROM rr_unread u JOIN rr_islands i ON u.seq BETWEEN i.lo AND i.hi
      ), spans AS (
        SELECT member_id,p+1 AS lo,LEAD(p) OVER (PARTITION BY member_id,run ORDER BY p)-1 AS hi FROM cuts
      )
      SELECT member_id,lo,hi FROM spans WHERE hi IS NOT NULL AND hi>=lo
      UNION ALL
      SELECT member_id,0,$floor FROM rr_members WHERE name_mismatch=0;
    -- Coalesce touching pieces (only the floor range can touch the run above it), then number them.
    CREATE TEMP TABLE rr_ranges AS
      WITH flagged AS (
        SELECT member_id,lo,hi,CASE WHEN lo<=COALESCE(MAX(hi) OVER (PARTITION BY member_id ORDER BY lo,hi
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),-2)+1 THEN 0 ELSE 1 END AS start
          FROM rr_pieces
      ), grouped AS (
        SELECT member_id,lo,hi,SUM(start) OVER (PARTITION BY member_id ORDER BY lo,hi
               ROWS UNBOUNDED PRECEDING) AS g FROM flagged
      ), merged AS (SELECT member_id,MIN(lo) AS lo,MAX(hi) AS hi FROM grouped GROUP BY member_id,g)
      SELECT member_id,lo,hi,ROW_NUMBER() OVER (PARTITION BY member_id ORDER BY lo) AS n FROM merged;
    COMMIT;
    -- The short write: the member rows the apply step and the agent names hang on.
    BEGIN IMMEDIATE;
    UPDATE sync_read_members SET active=0 WHERE $b AND active=1
      AND member_id NOT IN (SELECT member_id FROM incoming_read_members);
    INSERT INTO sync_read_members
      (local_team,server_instance_id,remote_team_id,protocol_version,
       driver_generation,member_id,agent,remote_agent,active,name_mismatch,
       remote_server_seq,min_available_seq)
    SELECT '$tl','$server','$remote',$protocol,'$generation',member_id,agent,remote_agent,1,
           name_mismatch,'$floor','$floor' FROM rr_members WHERE true
    ON CONFLICT(local_team,server_instance_id,remote_team_id,protocol_version,
                driver_generation,member_id) DO UPDATE SET
      remote_agent=excluded.remote_agent,active=1,name_mismatch=excluded.name_mismatch
     WHERE sync_read_members.active<>1 OR sync_read_members.remote_agent<>excluded.remote_agent
        OR sync_read_members.name_mismatch<>excluded.name_mismatch;
    COMMIT;
    SELECT json_object('type','sync_read_ranges','member_id',cm.member_id,
      'ranges',json((SELECT json_group_array(json_array(CAST(r.lo AS TEXT),CAST(r.hi AS TEXT)))
        FROM (SELECT lo,hi FROM rr_ranges r WHERE r.member_id=cm.member_id AND r.n<=$limit
              ORDER BY lo) r)),
      'clipped_above',(SELECT CAST(r.hi AS TEXT) FROM rr_ranges r
        WHERE r.member_id=cm.member_id AND r.n=$limit
          AND EXISTS(SELECT 1 FROM rr_ranges x WHERE x.member_id=cm.member_id AND x.n>$limit)))
      FROM rr_members cm WHERE cm.name_mismatch=0 ORDER BY cm.member_id;
    SELECT json_object('type','sync_read_blocked','member_id',member_id,'reason','member-name-mismatch')
      FROM rr_members WHERE name_mismatch=1 ORDER BY member_id;" || { _sqlite_sync_why; return 13; }
}

# read-ranges-apply takes one page of the server's answer, a single JSON line
# {"type":"sync_read_ranges_page","min_available_seq","current_seq","items":[{"member_id","lo","hi"}]},
# and in one transaction: checks every field (a page that fails any check changes nothing, exit 13),
# unions the items and the floor range into each active member's stored ranges and coalesces them,
# then marks read every message addressed to a member that a stored range covers and that has a
# known outcome here, and moves the read cursors past what is now read. Pages are only transport
# chunks: each one is a union, so any prefix of the pages applied leaves a state the server
# confirmed. A message imported later under a covered range is marked read by the next apply.
# The page is read by SQLite itself (json_each), so the cost does not include a process per item.
storage_sync_apply_read_ranges() {
  local team="$1" server="$2" remote="$3" protocol="$4"
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  _sqlite_sync_schema "$team" || return $?
  local generation db tl page lit h8 h4 h3 h12 uuid7 dec
  generation=$(_sqlite_sync_generation "$team") || { _sqlite_sync_why; return 13; }
  db="$(_sqlite_db "$team")"; tl="$(_sqlite_lit "$team")"
  page=$(cat)
  case "$page" in *$'\n'*) _sqlite_sync_why; return 13 ;; esac
  _sqlite_sync_lit_into "$page"; lit="$_SQLITE_SYNC_LIT"
  h4='[0-9a-f][0-9a-f][0-9a-f][0-9a-f]'; h3='[0-9a-f][0-9a-f][0-9a-f]'; h8="$h4$h4"; h12="$h4$h4$h4"
  uuid7="$h8-$h4-7$h3-[89ab]$h3-$h12"
  # A canonical sequence: a JSON string of digits only, no leading zero, within the signed 64-bit
  # bound. Built with printf -v: no subshell.
  local d_f d_c d_lo d_hi hw dfmt
  dfmt="(%s='text' AND %s<>'' AND %s NOT GLOB '*[^0-9]*' AND (%s='0' OR %s NOT GLOB '0*')
    AND (length(%s)<19 OR (length(%s)=19 AND %s<='9223372036854775807')))"
  # shellcheck disable=SC2059
  printf -v d_f "$dfmt" ft f f f f f f f
  # shellcheck disable=SC2059
  printf -v d_c "$dfmt" ct c c c c c c c
  # shellcheck disable=SC2059
  printf -v d_lo "$dfmt" lot lo lo lo lo lo lo lo
  # shellcheck disable=SC2059
  printf -v d_hi "$dfmt" hit hi hi hi hi hi hi hi
  hw="COALESCE((SELECT seq FROM sqlite_sequence WHERE name='events'),0)"
  local b="local_team='$tl' AND server_instance_id='$server' AND remote_team_id='$remote'
       AND protocol_version=$protocol AND driver_generation='$generation'"
  _sqlite_exec_stdin "$db" "BEGIN IMMEDIATE;
    CREATE TEMP TABLE rr_assert(ok INTEGER CHECK(ok=1));
    INSERT INTO rr_assert SELECT CASE WHEN json_valid('$lit')
      AND json_extract('$lit','\$.type')='sync_read_ranges_page'
      AND json_type('$lit','\$.items')='array' THEN 1 ELSE 0 END;
    CREATE TEMP TABLE rr_page AS SELECT json_extract('$lit','\$.min_available_seq') AS f,
      json_extract('$lit','\$.current_seq') AS c,
      json_type('$lit','\$.min_available_seq') AS ft,json_type('$lit','\$.current_seq') AS ct;
    INSERT INTO rr_assert SELECT CASE WHEN $d_f AND $d_c
      AND CAST(f AS INTEGER)<=CAST(c AS INTEGER) THEN 1 ELSE 0 END FROM rr_page;
    CREATE TEMP TABLE rr_in AS SELECT json_extract(value,'\$.member_id') AS m,
      json_extract(value,'\$.lo') AS lo,json_extract(value,'\$.hi') AS hi,
      json_type(value,'\$.member_id') AS mt,json_type(value,'\$.lo') AS lot,
      json_type(value,'\$.hi') AS hit,json_type(value) AS t
      FROM json_each('$lit','\$.items');
    INSERT INTO rr_assert SELECT CASE WHEN NOT EXISTS(SELECT 1 FROM rr_in WHERE NOT(
        t='object' AND mt='text' AND m GLOB '$uuid7' AND length(m)=36
        AND $d_lo AND $d_hi
        AND CAST(lo AS INTEGER)<=CAST(hi AS INTEGER)
        AND CAST(hi AS INTEGER)<=(SELECT CAST(c AS INTEGER) FROM rr_page)
        AND EXISTS(SELECT 1 FROM sync_read_members rm WHERE rm.${b// AND / AND rm.}
          AND rm.member_id=rr_in.m AND rm.active=1))) THEN 1 ELSE 0 END;
    -- The union: what is stored, what came, and the floor range for every active member.
    CREATE TEMP TABLE rr_union AS
      SELECT member_id,lo,hi FROM sync_read_ranges WHERE $b AND member_id IN (
        SELECT member_id FROM sync_read_members WHERE $b AND active=1)
      UNION ALL SELECT m,CAST(lo AS INTEGER),CAST(hi AS INTEGER) FROM rr_in
      UNION ALL SELECT member_id,0,(SELECT CAST(f AS INTEGER) FROM rr_page)
        FROM sync_read_members WHERE $b AND active=1;
    CREATE TEMP TABLE rr_merged AS
      WITH flagged AS (
        SELECT member_id,lo,hi,CASE WHEN lo<=COALESCE(MAX(hi) OVER (PARTITION BY member_id ORDER BY lo,hi
               ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING),-2)+1 THEN 0 ELSE 1 END AS start
          FROM rr_union
      ), grouped AS (
        SELECT member_id,lo,hi,SUM(start) OVER (PARTITION BY member_id ORDER BY lo,hi
               ROWS UNBOUNDED PRECEDING) AS g FROM flagged
      )
      SELECT member_id,MIN(lo) AS lo,MAX(hi) AS hi FROM grouped GROUP BY member_id,g;
    -- Write only what changed. The differences are taken as sorted sets (EXCEPT): a per-row
    -- NOT EXISTS against the merged table cost a scan per stored range (0.54 s at 4,598 ranges,
    -- against 6 ms this way).
    CREATE TEMP TABLE rr_gone AS
      SELECT member_id,lo,hi FROM sync_read_ranges WHERE $b
         AND member_id IN (SELECT member_id FROM rr_merged)
      EXCEPT SELECT member_id,lo,hi FROM rr_merged;
    CREATE INDEX temp.rr_gone_k ON rr_gone(member_id,lo);
    CREATE TEMP TABLE rr_new AS
      SELECT member_id,lo,hi FROM rr_merged
      EXCEPT SELECT member_id,lo,hi FROM sync_read_ranges WHERE $b;
    DELETE FROM sync_read_ranges WHERE $b AND EXISTS(SELECT 1 FROM rr_gone g
      WHERE g.member_id=sync_read_ranges.member_id AND g.lo=sync_read_ranges.lo);
    INSERT INTO sync_read_ranges(local_team,server_instance_id,remote_team_id,protocol_version,
        driver_generation,member_id,lo,hi)
      SELECT '$tl','$server','$remote',$protocol,'$generation',member_id,lo,hi FROM rr_new;
    -- Read for each member: its unread messages (above its cursor) that a stored range covers and
    -- whose outcome here is known.
    INSERT INTO events(type,id,team,agent,msg_id,at)
    SELECT 'message_read',lower(hex(randomblob(4)))||'-'||lower(hex(randomblob(2)))||
           '-7'||substr(lower(hex(randomblob(2))),2)||'-8'||substr(lower(hex(randomblob(2))),2)||
           '-'||lower(hex(randomblob(6))),e.team,rm.agent,e.id,
           strftime('%Y-%m-%dT%H:%M:%SZ','now')
      FROM sync_read_members rm
      JOIN events e ON e.type='message_sent' AND e.team='$tl' AND e.to_agent=rm.agent
       AND e.seq>COALESCE((SELECT c.local_position FROM read_cursors c
             WHERE c.team='$tl' AND c.agent=rm.agent),0)
      JOIN sync_messages m ON m.${b// AND / AND m.} AND m.local_position=e.seq
       AND m.server_seq IS NOT NULL
      LEFT JOIN sync_quarantine q ON q.server_instance_id=m.server_instance_id
       AND q.remote_team_id=m.remote_team_id AND q.protocol_version=m.protocol_version
       AND q.wire_id=m.wire_id
     WHERE rm.${b// AND / AND rm.} AND rm.active=1 AND rm.name_mismatch=0
       AND (m.direction='push' OR q.status IN ('imported','reconciled') OR q.wire_id IS NULL)
       AND COALESCE((SELECT r.hi FROM sync_read_ranges r WHERE r.${b// AND / AND r.}
             AND r.member_id=rm.member_id AND r.lo<=CAST(m.server_seq AS INTEGER)
             ORDER BY r.lo DESC LIMIT 1),-1)>=CAST(m.server_seq AS INTEGER)
       AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
         AND r.team=e.team AND r.agent=rm.agent AND r.msg_id=e.id);
    INSERT OR IGNORE INTO read_cursors(team,agent,local_position)
      SELECT '$tl',agent,0 FROM sync_read_members WHERE $b AND active=1;
    UPDATE read_cursors SET local_position=MAX(local_position,COALESCE((
      SELECT MIN(e.seq)-1 FROM events e WHERE e.type='message_sent' AND e.team='$tl'
       AND e.to_agent=read_cursors.agent AND e.seq>read_cursors.local_position
       AND NOT EXISTS(SELECT 1 FROM events r WHERE r.type='message_read'
         AND r.team=e.team AND r.agent=read_cursors.agent AND r.msg_id=e.id)
    ),$hw)) WHERE team='$tl' AND agent IN (
      SELECT agent FROM sync_read_members WHERE $b AND active=1);
    -- The result, fingerprint included, is read inside the write transaction: a change that lands
    -- after the commit must not be counted as applied. Printed only if the commit succeeds, since
    -- a failed commit fails the whole call.
    SELECT json_object('type','sync_read_ranges_apply_result',
      'fingerprint',json_array((SELECT generation FROM sync_store_metadata WHERE singleton=1),
        COALESCE((SELECT n FROM sync_read_dirty WHERE local_team='$tl'),0)),
      'min_available_seq',(SELECT f FROM rr_page),
      'member_count',(SELECT COUNT(*) FROM sync_read_members WHERE $b AND active=1),
      'range_count',(SELECT COUNT(*) FROM sync_read_ranges WHERE $b));
    COMMIT;" 2>/dev/null ||
    { _sqlite_sync_why; return 13; }
}

# read-ranges-fingerprint: one line that changes whenever read-ranges-prepare could give a different
# answer for the same context: the store generation and the read-state change counter, which the
# triggers above raise on every write to what the compute reads (quarantine rows, mappings, read
# events, read cursors, the pulled tip, member rows). One query, no write. The engine keeps it in
# memory and skips the compute while it and the context stay the same; read-ranges-apply returns the
# same value after its own writes.
#
# It runs every cycle, so it skips the schema step (several sqlite3 starts): a store without the
# tables yet answers a null fingerprint, which the engine reads as "unknown" and answers with a
# real compute.
storage_sync_read_ranges_fingerprint() {
  local team="$1" server="$2" remote="$3" protocol="$4" tl out
  _sqlite_sync_valid_binding "$server" "$remote" "$protocol" || { _sqlite_sync_why; return 13; }
  tl="$(_sqlite_lit "$team")"
  out=$(_sqlite_data "$team" "SELECT json_object('type','sync_read_ranges_fingerprint','fingerprint',
    json_array((SELECT generation FROM sync_store_metadata WHERE singleton=1),
      COALESCE((SELECT n FROM sync_read_dirty WHERE local_team='$tl'),0)));" 2>/dev/null) || out=""
  case "$out" in
    '{"type":"sync_read_ranges_fingerprint","fingerprint":['*) printf '%s\n' "$out" ;;
    *) printf '%s\n' '{"type":"sync_read_ranges_fingerprint","fingerprint":null}' ;;
  esac
}
