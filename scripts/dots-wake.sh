#!/usr/bin/env bash
# dots-wake.sh — what a Dot runs at every scheduled check.
#
# A Dot is an agent on its own cloud computer that wakes on a schedule. The
# computer keeps its files between checks but can be reset, and the Library
# (the owner's ChatGPT storage, moved by path with no bytes in the model) is
# the one place state can outlive a reset. This script keeps what a reset must
# not lose in one bundle file, tells the agent when to upload it, and brings it
# back on a fresh computer. It prints ONE action line and the agent does what
# it says, then runs the confirmation the line names:
#
#   ready
#   backup: upload <path> to the Library as <name>, then run: dots-wake.sh --uploaded <id>
#   locator: put "agmsg locator: <loc> (<state>)" into your scheduled-check instruction, then run: dots-wake.sh --locator-saved
#   list: list the Library files named agmsg-state-<loc>-*, then run: dots-wake.sh --locator <loc> --state <state> --listing <names> ...
#   restore: download <name> from the Library to <path>, then run: dots-wake.sh --locator <loc> --state <state> --restore <path> --newest-confirmed
#
# Other forms: --after-change (a command that changed state asks for the backup
# line at once), --listing-failed (the Library could not be listed or read).
# One lock (run/dots-wake.lock) covers a whole run. Bundles are never opened by
# the agent. Message bodies are not in a bundle: they stay on the server.
set -u
# The bundle holds device private keys: every file this writes (the bundle and its .part, run/dots/*,
# the slim store copies) is private to this user.
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="$(cd "${SKILL_DIR:-$SCRIPT_DIR/..}" && pwd)"
export SKILL_DIR
D="$SKILL_DIR/run/dots"
WAKE="bash $SKILL_DIR/scripts/dots-wake.sh"
# shellcheck source=lib/duet-backup.sh
source "$SCRIPT_DIR/lib/duet-backup.sh"
# shellcheck source=lib/instance-id.sh
source "$SCRIPT_DIR/lib/instance-id.sh"
# shellcheck source=lib/registry-lock.sh
source "$SCRIPT_DIR/lib/registry-lock.sh"

STAGE=""
LOCKED=""
_tmp_base() { local b="${TMPDIR:-/tmp}"; printf '%s\n' "${b%/}"; }
_cleanup() {
  [ -z "$STAGE" ] || agmsg_scrub_dir "$STAGE"
  STAGE=""
  if [ -n "$LOCKED" ]; then
    local cur=""; { IFS= read -r cur < "$SKILL_DIR/run/dots-wake.lock/owner"; } 2>/dev/null || true
    if [ "$cur" = "$MY_TOKEN" ]; then
      rm -f "$SKILL_DIR/run/dots-wake.lock/owner" 2>/dev/null
      _agmsg_dir_drop "$SKILL_DIR/run/dots-wake.lock" 2>/dev/null
    fi
    LOCKED=""
  fi
}
trap '_cleanup' EXIT
trap '_cleanup; exit 143' INT TERM

_get() { local v=""; { IFS= read -r v < "$D/$1"; } 2>/dev/null || true; printf '%s\n' "$v"; }
_put() { mkdir -p "$D" 2>/dev/null && printf '%s\n' "$2" > "$D/$1.part" 2>/dev/null && mv -f "$D/$1.part" "$D/$1" 2>/dev/null; }
_hex() { od -An -N"$1" -tx1 /dev/urandom 2>/dev/null | tr -d ' \n'; }
_sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | { read -r h _; printf '%s\n' "$h"; }
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | { read -r h _; printf '%s\n' "$h"; }
  else openssl dgst -sha256 "$1" | { read -r _ h; printf '%s\n' "$h"; }
  fi
}
_installed_version() { local v=""; { IFS= read -r v < "$SKILL_DIR/VERSION"; } 2>/dev/null || true; printf '%s\n' "${v:-unknown}"; }
_say() { printf '%s\n' "$*"; }
_stop() { printf '%s\n' "$*" >&2; }

# The lock covers one dots-wake.sh run, not the agent's whole check: the Library upload and
# download between two runs are the agent's, ordered by the confirmation step (--uploaded
# names the one snapshot waiting). Two checks that overlap across runs make two snapshots of
# one head: a fork, which the next restore resolves. <run>/dots-wake.lock/owner holds
#   <host id> <pid> <nonce> <epoch>
# A lock from this host whose pid is gone is stale; one from another host is stale only when
# older than AGMSG_DOTS_LOCK_STALE seconds (600); an owner-less lock is stale once the
# directory is a minute old (a holder that died between mkdir and the write). Taking one over
# is serialised by dots-wake.lock.takeover, and the owner is read again under it: a lock whose
# token changed is never removed. A holder removes only a lock that still carries its token.
_host_id() {
  local boot=""
  { IFS= read -r boot < /proc/sys/kernel/random/boot_id; } 2>/dev/null || true
  printf '%s/%s\n' "${HOSTNAME:-host}" "${boot:-noboot}"
}
MY_TOKEN=""
_lock_take() {
  local l="$SKILL_DIR/run/dots-wake.lock" tok="" host pid nonce epoch now judged=0 again tn stale="${AGMSG_DOTS_LOCK_STALE:-600}"
  mkdir -p "$SKILL_DIR/run" 2>/dev/null
  MY_TOKEN="$(_host_id) $$ $RANDOM$RANDOM $(date +%s)"
  local attempt
  for attempt in 1 2; do
    if _agmsg_dir_take "$l" 2>/dev/null; then printf '%s\n' "$MY_TOKEN" > "$l/owner"; LOCKED=1; return 0; fi
    tok=""; { IFS= read -r tok < "$l/owner"; } 2>/dev/null || true
    judged=0
    if [ -z "$tok" ]; then
      tn="$(find "$l" -maxdepth 0 -mmin +1 2>/dev/null)"
      [ -z "$tn" ] || judged=1
    else
      read -r host pid nonce epoch <<<"$tok"
      now="$(date +%s)"
      if [ "$host" = "$(_host_id)" ]; then
        case "$pid" in ''|*[!0-9]*) ;; *) _agmsg_pid_alive_local "$pid" || judged=1 ;; esac
      else
        case "$epoch" in ''|*[!0-9]*) ;; *) [ $((now - epoch)) -gt "$stale" ] && judged=1 ;; esac
      fi
    fi
    [ "$judged" -eq 1 ] || return 1
    _agmsg_dir_take "$l.takeover" 2>/dev/null || {
      tn="$(find "$l.takeover" -maxdepth 0 -mmin +1 2>/dev/null)"
      [ -z "$tn" ] || _agmsg_dir_drop "$l.takeover" 2>/dev/null
      return 1
    }
    again=""; { IFS= read -r again < "$l/owner"; } 2>/dev/null || true
    if [ "$again" = "$tok" ]; then rm -f "$l/owner" 2>/dev/null; _agmsg_dir_drop "$l" 2>/dev/null; fi
    _agmsg_dir_drop "$l.takeover" 2>/dev/null
  done
  return 1
}

_recorded_dots() {
  local rec=""
  { IFS= read -r rec < "$SKILL_DIR/run/install-terminal"; } 2>/dev/null || true
  [ "$rec" = dots ]
}

# --- what is in a bundle ----------------------------------------------------

# A logical fingerprint of every message store: the newest event, the number of events (a read
# is an event), the read cursors, what is acknowledged, and the sync cursors. It is read through
# sqlite, so a commit that sits only in a WAL file is seen; file times are not used for stores.
_store_fp() {
  local store have q parts rel out
  [ -d "$SKILL_DIR/db" ] || return 0
  while IFS= read -r -d '' store; do
    case "$store" in *-wal|*-shm) continue ;; esac
    rel="${store#"$SKILL_DIR/db/"}"
    if ! have="$(sqlite3 -cmd ".timeout 5000" "$store" "SELECT group_concat(name) FROM sqlite_master WHERE type='table' AND name IN ('events','read_cursors','sync_messages','sync_bindings','messages');" 2>&1)"; then
      _stop "agmsg: could not check whether the message store $rel changed (${have%%$'\n'*}); so whether the backup is current is not known. This is tried again at the next check."
      return 1
    fi
    parts=""
    case ",$have," in *,events,*) parts="$parts || '|e' || COALESCE((SELECT MAX(seq) FROM events),0) || '/' || (SELECT COUNT(*) FROM events)" ;; esac
    case ",$have," in *,read_cursors,*) parts="$parts || '|r' || COALESCE((SELECT SUM(local_position) FROM read_cursors),0)" ;; esac
    case ",$have," in *,sync_messages,*) parts="$parts || '|s' || (SELECT COUNT(*) FROM sync_messages) || '/' || COALESCE((SELECT SUM(server_seq IS NOT NULL) FROM sync_messages),0)" ;; esac
    case ",$have," in *,sync_bindings,*) parts="$parts || '|b' || COALESCE((SELECT group_concat(push_cursor || ':' || transport_cursor) FROM sync_bindings),'')" ;; esac
    case ",$have," in *,messages,*) parts="$parts || '|m' || (SELECT COUNT(*) FROM messages) || '/' || COALESCE((SELECT SUM(read_at IS NOT NULL) FROM messages),0)" ;; esac
    if [ -n "$parts" ]; then
      q="SELECT ''${parts};"
      if ! out="$(sqlite3 -cmd ".timeout 5000" "$store" "$q" 2>&1)"; then
        _stop "agmsg: could not check whether the message store $rel changed (${out%%$'\n'*}); so whether the backup is current is not known. This is tried again at the next check."
        return 1
      fi
      printf '%s %s\n' "$rel" "$out"
    else printf '%s -\n' "$rel"; fi
  done < <(find -L "$SKILL_DIR/db" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0 | LC_ALL=C sort -z)
}

# Local state newer than the last snapshot? Files by one find against the last good snapshot's
# mark, stores by their logical fingerprint.
_changed() {
  local mark="$D/mark" p
  [ -f "$mark" ] || return 0
  local -a paths=()
  for p in teams run/device run/remote-credentials run/remote-trust run/install-terminal run/install-terminal-origin \
           run/device-machine-name run/device-grants run/sync-mode run/sync-mode-chosen \
           run/dots/resend-status db/remote-sync db/config.yaml; do
    [ -e "$SKILL_DIR/$p" ] && paths+=("$p")
  done
  for p in "$SKILL_DIR"/run/remote-sync.*.mode "$SKILL_DIR"/run/remote-sync.*.ca.json "$SKILL_DIR"/run/remote-fetch.*; do
    [ -f "$p" ] || continue
    case "$p" in *.lock|*.pid) continue ;; esac
    paths+=("run/${p##*/}")
  done
  if [ "${#paths[@]}" -gt 0 ] && [ -n "$(cd "$SKILL_DIR" && find -L "${paths[@]}" -type f -newer "$mark" -print -quit 2>/dev/null)" ]; then return 0; fi
  local fp
  fp="$(_store_fp)" || return 2
  [ "$fp" = "$(cat "$D/fp" 2>/dev/null)" ] || return 0
  return 1
}

# A slim copy of one message store: what a reset must not lose, without the history
# the server holds. Unsent messages (no server sequence yet) and unread ones keep
# their bodies; every cursor, binding and wire id stays; the body of a message that
# is both read and on the server is blanked (events and the legacy copy), and so is
# the encrypted envelope of such a message. One consistent sqlite file, so a restore
# is a plain copy.
_slim_store() {   # <source> <dest>
  local src="$1" dest="$2" have sql
  sqlite3 "$src" ".backup '$dest'" || return 1
  have="$(sqlite3 "$dest" "SELECT group_concat(name) FROM sqlite_master WHERE type='table' AND name IN ('events','read_cursors','sync_messages','messages');")" || return 1
  case ",$have," in *,events,*) ;; *) return 0 ;; esac
  sql=""
  case ",$have," in
    *,sync_messages,*)
      sql="$sql
UPDATE events SET body='' WHERE type='message_sent' AND body IS NOT NULL AND body<>''
  AND EXISTS(SELECT 1 FROM sync_messages m WHERE m.local_team=events.team AND m.local_position=events.seq AND m.server_seq IS NOT NULL)
  AND (events.seq <= COALESCE((SELECT local_position FROM read_cursors rc WHERE rc.team=events.team AND rc.agent=events.to_agent),0)
       OR EXISTS(SELECT 1 FROM events r WHERE r.type='message_read' AND r.team=events.team AND r.agent=events.to_agent AND r.msg_id=events.id));
UPDATE sync_messages SET blob='' WHERE server_seq IS NOT NULL AND blob<>''
  AND EXISTS(SELECT 1 FROM events e WHERE e.seq=sync_messages.local_position AND e.type='message_sent' AND e.body='');"
      case ",$have," in *,messages,*) sql="$sql
UPDATE messages SET body='' WHERE body<>'' AND id IN (SELECT legacy_id FROM events WHERE type='message_sent' AND body='' AND legacy_id IS NOT NULL);" ;; esac ;;
  esac
  [ -n "$sql" ] && { sqlite3 "$dest" "$sql" || return 1; }
  sqlite3 "$dest" "VACUUM;" || return 1
  return 0
}

# Writes the payload directory <dir>: state.tgz, db-config.tgz and db/ (slim copies of
# the message stores), the same shape restore.sh reads.
_payload() {   # <dir>
  local dir="$1" p store rel
  local -a paths=()
  for p in teams run/device run/remote-credentials run/remote-trust run/install-terminal run/install-terminal-origin \
           run/device-machine-name run/device-grants run/sync-mode run/sync-mode-chosen \
           run/dots/resend-status; do
    [ -e "$SKILL_DIR/$p" ] && paths+=("$p")
  done
  for p in "$SKILL_DIR"/run/remote-sync.*.mode "$SKILL_DIR"/run/remote-sync.*.ca.json "$SKILL_DIR"/run/remote-fetch.*; do
    [ -f "$p" ] || continue
    case "$p" in *.lock|*.pid) continue ;; esac
    paths+=("run/${p##*/}")
  done
  if [ "${#paths[@]}" -gt 0 ]; then
    ( cd "$SKILL_DIR" && tar -czphf "$dir/state.tgz" "${paths[@]}" ) || return 1
  fi
  paths=()
  for p in db/remote-sync db/config.yaml; do [ -e "$SKILL_DIR/$p" ] && paths+=("$p"); done
  if [ "${#paths[@]}" -gt 0 ]; then
    ( cd "$SKILL_DIR" && tar -czphf "$dir/db-config.tgz" "${paths[@]}" ) || return 1
  fi
  if [ -d "$SKILL_DIR/db" ]; then
    while IFS= read -r -d '' store; do
      case "$store" in *-wal|*-shm) continue ;; esac
      rel="${store#"$SKILL_DIR/db/"}"
      mkdir -p "$dir/db/$(dirname "$rel")" || return 1
      _slim_store "$store" "$dir/db/$rel" || { _stop "agmsg: could not copy the message store $rel for the backup"; return 1; }
    done < <(find -L "$SKILL_DIR/db" -type f \( -name '*.db' -o -name '*.sqlite' -o -name '*.sqlite3' \) -print0)
  fi
  return 0
}

# Builds the next snapshot as a single file under $TMPDIR; sets SNAP_ID, SNAP_GEN,
# SNAP_PATH, SNAP_NAME. The change mark is touched first, so a change made while
# this runs is seen by the next wake.
_snapshot() {
  local loc gen parent id payload sum f rel stamp
  loc="$(_get locator)"; gen=$(( $(_get gen) + 1 )); parent="$(_get head)"; id="$(_hex 4)"
  [ -n "$loc" ] && [ "${#id}" -eq 8 ] || return 1
  STAGE="$(mktemp -d "$(_tmp_base)/agmsg-dots-stage.XXXXXX")" || { STAGE=""; return 1; }
  payload="$STAGE/payload"
  mkdir "$payload" || return 1
  # The attempt gets its own mark and fingerprint; they replace the last good ones only once the
  # snapshot is published, so a failure leaves the change visible and the next check tries again.
  : > "$D/mark.new" || return 1
  _store_fp > "$D/fp.new" || return 1
  _payload "$payload" || { _stop "agmsg: could not collect this install's state for the backup"; return 1; }
  mkdir "$STAGE/bundle" || return 1
  tar -czf "$STAGE/bundle/payload.tgz" -C "$payload" . || return 1
  stamp="$(date +%s)"
  {
    printf 'format=1\n'
    printf 'locator=%s\n' "$loc"
    printf 'generation=%s\n' "$gen"
    printf 'snapshot=%s\n' "$id"
    printf 'parent=%s\n' "${parent:--}"
    printf 'agmsg_version=%s\n' "$(_installed_version)"
    printf 'created=%s\n' "$stamp"
    printf 'resolved=%s\n' "$([ -f "$D/resolved" ] && tr '\n' ' ' < "$D/resolved" | sed 's/ *$//')"
    printf 'ancestors=%s\n' "$([ -f "$D/chain" ] && tail -n 4000 "$D/chain" | { while read -r cg ci _; do printf '%s:%s ' "$cg" "$ci"; done; } | sed 's/ *$//')"
    printf 'payload_sha256=%s\n' "$(_sha256 "$STAGE/bundle/payload.tgz")"
    while IFS= read -r -d '' f; do
      rel="${f#"$payload"/}"
      printf 'item=%s %s\n' "$(_sha256 "$f")" "$rel"
    done < <(find "$payload" -type f -print0 | LC_ALL=C sort -z)
  } > "$STAGE/bundle/manifest" || return 1
  SNAP_ID="$id"; SNAP_GEN="$gen"
  SNAP_NAME="agmsg-state-$loc-g$gen-$id.tgz"
  SNAP_PATH="$(_tmp_base)/$SNAP_NAME"
  tar -czf "$SNAP_PATH.part" -C "$STAGE/bundle" manifest payload.tgz || return 1
  mv -f "$SNAP_PATH.part" "$SNAP_PATH" || return 1
  # The word the instruction carries once this snapshot is confirmed: ready when it already holds a joined team.
  if ls "$SKILL_DIR"/teams/*/config.json >/dev/null 2>&1; then _put snapword ready; else _put snapword active; fi
  _put pending "$id $gen $SNAP_PATH"
  # What this snapshot holds: the resolutions and dropped bundles it records are frozen here, and only
  # these are promoted when its upload is confirmed. One merged later is not in this snapshot.
  { [ -f "$D/resolved" ] && cat "$D/resolved"; true; } > "$D/pending.resolved" 2>/dev/null
  { [ -f "$D/dropped" ] && cat "$D/dropped"; true; } > "$D/pending.dropped" 2>/dev/null
  mv -f "$D/mark.new" "$D/mark" && mv -f "$D/fp.new" "$D/fp" || return 1
  return 0
}

_say_backup() {   # prints the backup line for the pending snapshot
  local id gen path
  read -r id gen path < "$D/pending" 2>/dev/null || return 1
  [ -f "$path" ] || return 1
  _say "backup: upload $path to the Library as ${path##*/}, then run: $WAKE --uploaded $id"
}

# The word the scheduled-check instruction should carry now.
_want_state() {
  local c; c="$(_get confirmed)"
  echo "${c:-initializing}"
}

_new_machine() {   # [<locator>]  start the first start with this locator
  local loc="${1:-$(_hex 8)}"
  [ "${#loc}" -eq 16 ] || { _stop "agmsg: could not make a locator"; return 1; }
  mkdir -p "$D" || return 1
  _put locator "$loc" && _put gen 0 && _put head "" && _put uploaded "" && _put instr "" && _put confirmed "" || return 1
  command rm -f "$D/pending" "$D/pending.resolved" "$D/pending.dropped" "$D/dropped" "$D/resolved_confirmed" "$D/chain" "$D/mark" "$D/fp" "$D/resolved" "$D/resend_todo" 2>/dev/null
  # The key set is made now, so the first backup holds it and no approval exists before it is uploaded.
  AGMSG_INSTALL_DIR="$SKILL_DIR" node "$SCRIPT_DIR/internal/device-token.mjs" keys >/dev/null 2>&1 || { _stop "agmsg: could not create this machine's key set (is node installed?)"; return 1; }
  return 0
}

# One step: the next required action, or ready. $1 = quiet: print nothing when ready.
_next() {   # [quiet]
  local want instr
  want="$(_want_state)"; instr="$(_get instr)"
  if [ -s "$D/resend_todo" ] && [ "${1:-}" != quiet ]; then
    local rn; IFS= read -r rn < "$D/resend_todo"
    _say "resend: download $rn from the Library to a path of your choice, then run: $WAKE --locator $(_get locator) --resend <path> (it holds messages the winning computer never sent; they are sent again with their own ids)"
    return 0
  fi
  if [ -f "$D/pending" ]; then
    # A snapshot not yet confirmed is out of date when state moved after it was built: replace it, so the
    # file the agent uploads holds what is on this computer now.
    local crc=0; _changed || crc=$?
    if [ "$crc" -eq 2 ]; then return 1
    elif [ "$crc" -eq 0 ]; then
      local oid ogen opath; read -r oid ogen opath < "$D/pending"
      command rm -f "$D/pending" "$D/pending.resolved" "$D/pending.dropped" "$opath"
    else
      _say_backup && return 0
      command rm -f "$D/pending" "$D/pending.resolved" "$D/pending.dropped"
    fi
  fi
  if [ "$instr" != "$want" ] && [ "$want" != initializing -o -z "$instr" ]; then
    _put wantword "$want"
    _say "locator: put \"agmsg locator: $(_get locator) ($want)\" into your scheduled-check instruction, then run: $WAKE --locator-saved"
    return 0
  fi
  local crc2=0
  if [ -n "$(_get head)" ]; then _changed || crc2=$?; fi
  [ "$crc2" -ne 2 ] || return 1
  if [ -z "$(_get head)" ] || [ "$crc2" -eq 0 ]; then
    _snapshot || return 1
    _say_backup
    return 0
  fi
  # An approval an earlier run opened and left waiting (the owner may have approved it since): one
  # line names the command that finishes it. Expired records are ignored.
  if [ "${1:-}" != quiet ]; then
    local g tag exp_at rest rerun now_t; now_t="$(date +%s)"
    for g in "$SKILL_DIR"/run/remote-credentials/device-grant.*; do
      [ -f "$g" ] || continue
      case "$g" in *.tmp.*) continue ;; esac
      { IFS= read -r tag; IFS= read -r exp_at; } < "$g" 2>/dev/null || continue
      [ "$tag" = device-grant-v1 ] || continue
      case "$exp_at" in ''|*[!0-9]*) continue ;; esac
      [ $(( exp_at + 86400 )) -gt "$now_t" ] || continue
      rerun="$(sed -n 9p "$g")"
      _say "an approval is pending: run ${rerun:-the same connect or pull line again} to finish"
      return 0
    done
    _warm_fetch
    _say ready
  fi
  return 0
}

# The first round trip after a restore is slower than the 5 s an inbox allows itself, so a check
# makes one fetch per team that syncs on demand, with a longer bound, before it says ready. A fetch
# that did not finish is said (and tried again at the next check); ready still follows, with the
# mail that is local.
_warm_fetch() {
  local bound="${AGMSG_DOTS_FETCH_SECONDS:-120}" mf team mode err reason line fetch_rc
  case "$bound" in ''|*[!0-9]*) bound=120 ;; esac
  for mf in "$SKILL_DIR"/run/remote-sync.*.mode; do
    [ -f "$mf" ] || continue
    mode=""; { IFS= read -r mode < "$mf"; } 2>/dev/null || true
    [ "${mode%$'\r'}" = fetch ] || continue
    team="${mf##*/remote-sync.}"; team="${team%.mode}"
    [ -d "$SKILL_DIR/teams/$team" ] || continue
    err="$(mktemp "$(_tmp_base)/agmsg-dots-fetch.XXXXXX")" || continue
    fetch_rc=0
    bash "$SCRIPT_DIR/remote.sh" fetch "$team" --bound "$bound" >/dev/null 2>"$err" || fetch_rc=$?
    if [ "$fetch_rc" -ne 0 ]; then
      reason=""
      while IFS= read -r line || [ -n "$line" ]; do [ -z "$line" ] || reason="$line"; done < "$err"
      if [ "$fetch_rc" -eq 13 ] || [ "$fetch_rc" -eq 4 ]; then
        # The round trip itself finished (delivered whatever was new); only a
        # roster/read-position gap owed since unlock is still open. Not the
        # same claim as a fetch that did not run at all -- say that, not
        # "not fetched yet" (#2350 review).
        _say "fetched, still catching up: team $team: ${reason#agmsg: } (retried automatically; what is local is shown)"
      else
        _say "not fetched yet: team $team: ${reason#agmsg: } (this is tried again at the next check; what is local is shown)"
      fi
    fi
    rm -f "$err"
  done
}

cmd_wake() {
  local arg_loc="$1" arg_state="$2" loc
  loc="$(_get locator)"
  if [ -z "$loc" ]; then
    if [ -n "$arg_loc" ]; then
      _say "list: list the Library files named agmsg-state-$arg_loc-*, then run: $WAKE --locator $arg_loc --state ${arg_state:-initializing} --listing <the names> (no names if there are none), or --listing-failed if the listing or a download failed"
      return 0
    fi
    _new_machine || return 1
  elif [ -n "$arg_loc" ] && [ "$arg_loc" != "$loc" ]; then
    _stop "agmsg: this computer's agmsg state belongs to locator $loc, but the instruction carries $arg_loc. Nothing was changed. Fix the instruction, or remove run/dots to start over as a new machine."
    return 1
  fi
  _next
}

cmd_locator_saved() {
  local w; w="$(_get wantword)"
  [ -n "$w" ] || { _stop "agmsg: no locator line is waiting to be confirmed"; return 1; }
  _put instr "$w"; command rm -f "$D/wantword"
  _next
}

# A bundle resolved by a resend whose resolution is now in a confirmed upload may be collected from the
# Library; that is kept in run/dots/resolved_confirmed, so it is named every time it is still listed.
_confirm_resolved() {
  [ -s "$D/pending.resolved" ] || return 0
  { cat "$D/pending.resolved" 2>/dev/null; [ -f "$D/resolved_confirmed" ] && cat "$D/resolved_confirmed"; } | LC_ALL=C sort -u > "$D/resolved_confirmed.new" \
    && mv -f "$D/resolved_confirmed.new" "$D/resolved_confirmed"
}

cmd_uploaded() {
  local id="$1" pid gen path n old names=""
  read -r pid gen path < "$D/pending" 2>/dev/null || { _stop "agmsg: no upload is waiting to be confirmed"; return 1; }
  [ "$id" = "$pid" ] || { _stop "agmsg: the upload waiting is $pid, not $id; upload that one first"; return 1; }
  _put head "$id"; _put gen "$gen"; _put uploaded "$id"; _put confirmed "$(_get snapword)"
  printf '%s %s %s\n' "$gen" "$id" "${path##*/}" >> "$D/chain"
  _confirm_resolved
  local frozen_dropped=""
  [ -f "$D/pending.dropped" ] && frozen_dropped="$(cat "$D/pending.dropped")"
  command rm -f "$D/pending" "$D/pending.resolved" "$path"
  # Ancestors more than one behind the head, and bundles dropped by a fork, may be deleted from the Library.
  # Older generations (more than one behind the head) are named once; the chain keeps them so a
  # late listing does not mistake them for something new.
  local cg ci cn
  while read -r cg ci cn; do
    [ "$cg" -le $((gen - 2)) ] || continue
    grep -qsx "$ci" "$D/named" && continue
    names="$names $cn"
    printf '%s\n' "$ci" >> "$D/named"
  done < "$D/chain"
  if [ -n "$frozen_dropped" ]; then
    names="$names $(tr '\n' ' ' <<<"$frozen_dropped")"
    # only what this snapshot held is collected; a bundle dropped after it waits for the next upload
    if [ -f "$D/dropped" ]; then grep -vxF -f "$D/pending.dropped" "$D/dropped" > "$D/dropped.new" 2>/dev/null || true; [ -s "$D/dropped.new" ] && mv -f "$D/dropped.new" "$D/dropped" || command rm -f "$D/dropped" "$D/dropped.new"; fi
  fi
  command rm -f "$D/pending.dropped"
  names="${names# }"
  if [ -n "${names// /}" ]; then _say "delete from the Library (older generations): $names"; fi
  _next
}

# --- restore -----------------------------------------------------------------

_parse_name() {   # <name> -> NAME_GEN NAME_ID, 0 when it is agmsg-state-<loc>-g<gen>-<id>.tgz for $1
  local n="$1" loc="$2" rest
  case "$n" in "agmsg-state-$loc-g"*.tgz) ;; *) return 1 ;; esac
  rest="${n#"agmsg-state-$loc-g"}"; rest="${rest%.tgz}"
  NAME_GEN="${rest%%-*}"; NAME_ID="${rest#*-}"
  case "$NAME_GEN" in ''|*[!0-9]*) return 1 ;; esac
  case "$NAME_ID" in ''|*[!0123456789abcdef]*) return 1 ;; esac
  return 0
}

cmd_listing() {   # <loc> <state> <names...>
  local loc="$1" state="$2" bgen=-1 n tops=""
  shift 2
  for n in "$@"; do
    _parse_name "$n" "$loc" || continue
    [ "$NAME_GEN" -gt "$bgen" ] && bgen="$NAME_GEN"
  done
  if [ "$bgen" -lt 0 ]; then
    case "$state" in
      initializing)
        # The first start did not complete before the reset: no approval was made, so start again with this locator.
        _new_machine "$loc" || return 1
        _put instr "initializing"
        _next ;;
      *)
        _say "agmsg: the agmsg backup for this Dot is gone from the Library; this Dot comes back as a new machine and a new member; approve the link."
        _new_machine || return 1
        _next ;;
    esac
    return 0
  fi
  for n in "$@"; do
    _parse_name "$n" "$loc" || continue
    [ "$NAME_GEN" -eq "$bgen" ] && tops="$tops $n"
  done
  tops="${tops# }"
  if [ "$(wc -w <<<"$tops" | tr -d ' ')" -gt 1 ]; then
    _say "restore: two or more computers made generation $bgen. Download every one of: $tops (each to a path of your choice), then run: $WAKE --locator $loc --state $state --restore <path> <path> ... --newest-confirmed (first confirm that no file for this locator has a generation above g$bgen in the Library)"
  else
    _say "restore: download $tops from the Library to a path of your choice, then run: $WAKE --locator $loc --state $state --restore <path> --newest-confirmed (first confirm that no file for this locator has a generation above g$bgen in the Library)"
  fi
}

# Verifies a bundle into $STAGE/<slot>/ (ok = the unpacked bundle, payload = its payload); prints the stated reason and returns 1 when it does not hold.
_verify_bundle() {   # <file> <locator> [slot]
  local f="$1" loc="$2" slot="${3:-s0}" m k v want got line sum rel items=0 gen bver
  STAGE="${STAGE:-$(mktemp -d "$(_tmp_base)/agmsg-dots-stage.XXXXXX")}" || return 1
  mkdir -p "$STAGE/$slot/ok" || return 1
  [ -f "$f" ] || { VWHY="the file $f does not exist"; return 1; }
  tar -xzf "$f" -C "$STAGE/$slot/ok" 2>/dev/null || { VWHY="the bundle cannot be unpacked"; return 1; }
  m="$STAGE/$slot/ok/manifest"
  [ -f "$m" ] && [ -f "$STAGE/$slot/ok/payload.tgz" ] || { VWHY="the bundle is missing its manifest or payload"; return 1; }
  _mf() { local kk vv; while IFS='=' read -r kk vv; do [ "$kk" = "$1" ] && { printf '%s\n' "$vv"; return 0; }; done < "$m"; return 1; }
  [ "$(_mf format || true)" = 1 ] || { VWHY="the manifest is unreadable"; return 1; }
  [ "$(_mf locator || true)" = "$loc" ] || { VWHY="the bundle belongs to another locator"; return 1; }
  gen="$(_mf generation || true)"; case "$gen" in ''|*[!0-9]*) VWHY="the manifest has no generation"; return 1 ;; esac
  BUNDLE_GEN="$gen"; BUNDLE_ID="$(_mf snapshot || true)"; BUNDLE_PARENT="$(_mf parent || true)"; BUNDLE_CREATED="$(_mf created || true)"
  bver="$(_mf agmsg_version || true)"
  if [ -n "$bver" ] && agmsg_version_newer "$bver" "$(_installed_version)"; then BUNDLE_NEWER="$bver"; return 2; fi
  want="$(_mf payload_sha256 || true)"; got="$(_sha256 "$STAGE/$slot/ok/payload.tgz")"
  [ -n "$want" ] && [ "$want" = "$got" ] || { VWHY="the bundle is damaged (checksum differs)"; return 1; }
  mkdir -p "$STAGE/$slot/payload" && tar -xzf "$STAGE/$slot/ok/payload.tgz" -C "$STAGE/$slot/payload" 2>/dev/null || { VWHY="the payload cannot be unpacked"; return 1; }
  while IFS= read -r line; do
    case "$line" in
      item=*)
        line="${line#item=}"; sum="${line%% *}"; rel="${line#* }"
        case "$rel" in ''|/*|*..*) VWHY="the manifest lists a bad path"; return 1 ;; esac
        [ -f "$STAGE/$slot/payload/$rel" ] && [ "$(_sha256 "$STAGE/$slot/payload/$rel")" = "$sum" ] || { VWHY="the bundle is damaged ($rel)"; return 1; }
        items=$((items + 1)) ;;
    esac
  done < "$m"
  [ "$items" -gt 0 ] || { VWHY="the bundle lists no items"; return 1; }
  tar -tzf "$STAGE/$slot/payload/state.tgz" 2>/dev/null | grep -q '^run/device/' || { VWHY="the bundle holds no device keys"; return 1; }
  return 0
}

cmd_restore() {   # <loc> <state> <confirmed> <paths...>
  local loc="$1" state="$2" confirmed="$3" rc=0 localgen i=0 p
  shift 3
  [ -n "$loc" ] || { _stop "agmsg: --restore needs --locator <loc>"; return 1; }
  if [ "$confirmed" != 1 ]; then
    _say "restore: confirm that no file for locator $loc has a generation above this one in the Library, then run again with --newest-confirmed. Nothing was changed."
    return 0
  fi
  [ "$#" -gt 0 ] || { _stop "agmsg: --restore needs the path of the downloaded bundle"; return 1; }
  # Every candidate is verified in its own slot; the winner is the highest generation, then the
  # later creation time, then the larger snapshot id (the same on every computer).
  local -a okslots=() okgen=() okcreated=() okid=() okpath=()
  local newer=""
  for p in "$@"; do
    VWHY=""; BUNDLE_NEWER=""; BUNDLE_CREATED=""; rc=0
    _verify_bundle "$p" "$loc" "c$i" || rc=$?
    if [ "$rc" -eq 2 ]; then newer="$BUNDLE_NEWER"
    elif [ "$rc" -eq 0 ]; then okslots+=("c$i"); okgen+=("$BUNDLE_GEN"); okcreated+=("${BUNDLE_CREATED:-0}"); okid+=("$BUNDLE_ID"); okpath+=("$p")
    else LASTWHY="$VWHY"; fi
    i=$((i + 1))
  done
  if [ -n "$newer" ]; then
    _stop "agmsg: this backup was written by agmsg $newer; install that version or newer, then run the check again. Nothing was changed."
    return 1
  fi
  if [ "${#okslots[@]}" -eq 0 ]; then
    _stop "agmsg: the agmsg backup could not be restored: ${LASTWHY:-no bundle was given}. Nothing was changed; this is tried again at the next check."
    return 1
  fi
  local w=0 k
  for ((k = 1; k < ${#okslots[@]}; k++)); do
    if [ "${okgen[$k]}" -gt "${okgen[$w]}" ] ||
       { [ "${okgen[$k]}" -eq "${okgen[$w]}" ] && { [ "${okcreated[$k]}" -gt "${okcreated[$w]}" ] ||
         { [ "${okcreated[$k]}" -eq "${okcreated[$w]}" ] && [[ "${okid[$k]}" > "${okid[$w]}" ]]; }; }; }; then w=$k; fi
  done
  local wslot="${okslots[$w]}" wgen="${okgen[$w]}" wid="${okid[$w]}" dropped=""
  for ((k = 0; k < ${#okslots[@]}; k++)); do
    [ "$k" -eq "$w" ] && continue
    dropped="$dropped agmsg-state-$loc-g${okgen[$k]}-${okid[$k]}.tgz"
  done
  # A computer that has run before has its own state, confirmed or not (changes since its last upload,
  # a snapshot waiting): that is never overwritten. A restore is for a computer with no state, which is
  # what a reset leaves. What is offered is either this computer's own line (nothing to do), older than
  # it (said), or a parallel line: its unsent messages are resent into this computer's store instead.
  localgen="$(_get gen)"
  if [ -n "$(_get locator)" ]; then
    local lhead; lhead="$(_get head)"
    if [ "$wid" = "$lhead" ] || grep -qs " $wid " "$D/chain"; then
      _say "this computer already holds this state (generation ${localgen:-0}) or newer; nothing was restored, continuing with the local state."
    elif [ -n "$localgen" ] && [ "$localgen" -gt "$wgen" ] 2>/dev/null; then
      _say "this computer already holds newer state (generation $localgen) than the bundle offered (generation $wgen); nothing was restored, continuing with the local state."
    else
      local cand
      for cand in "agmsg-state-$loc-g$wgen-$wid.tgz"${dropped:+ $dropped}; do
        _parse_name "$cand" "$loc" || continue
        grep -qsx "$NAME_ID" "$D/resolved" && continue
        grep -qs " $NAME_ID " "$D/chain" && continue
        grep -qsx "$cand" "$D/resend_todo" && continue
        printf '%s\n' "$cand" >> "$D/resend_todo"
      done
      _say "this computer already has its own state (generation ${localgen:-0}), so the bundle offered (generation $wgen) was not applied over it; a parallel line is merged by resending its unsent messages."
    fi
    _next; return $?
  fi
  local out
  if ! out="$(bash "$SCRIPT_DIR/drivers/terminals/claude-code-remote/restore.sh" "$STAGE/$wslot/payload" 2>&1 >/dev/null)"; then
    _stop "agmsg: the agmsg backup could not be restored: $(printf '%s' "$out" | tail -n 1). Part of it may have been applied; do not join or connect. This is tried again at the next check."
    return 1
  fi
  _put locator "$loc"; _put gen "$wgen"; _put head "$wid"; _put uploaded "$wid"; _put instr "$state"; _put confirmed "$state"
  command rm -f "$D/pending" "$D/pending.resolved" "$D/pending.dropped" "$D/wantword" "$D/resend_todo"
  # The winner's own lineage and resolved list come back with it, so a reset after a resolved fork
  # does not make the same bundles look new again.
  local man="$STAGE/$wslot/ok/manifest" line anc="" res="" ag ai rid
  while IFS= read -r line; do
    case "$line" in ancestors=*) anc="${line#ancestors=}" ;; resolved=*) res="${line#resolved=}" ;; esac
  done < "$man"
  : > "$D/chain.new"
  for rid in $anc; do
    ag="${rid%%:*}"; ai="${rid#*:}"
    case "$ag" in ''|*[!0-9]*) continue ;; esac
    case "$ai" in ''|*[!0123456789abcdef]*) continue ;; esac
    printf '%s %s %s\n' "$ag" "$ai" "agmsg-state-$loc-g$ag-$ai.tgz" >> "$D/chain.new"
  done
  grep -qs " $wid " "$D/chain.new" || printf '%s %s %s\n' "$wgen" "$wid" "agmsg-state-$loc-g$wgen-$wid.tgz" >> "$D/chain.new"
  mv -f "$D/chain.new" "$D/chain"
  : > "$D/resolved.new"
  for rid in $res; do
    case "$rid" in ''|*[!0123456789abcdef]*) continue ;; esac
    printf '%s\n' "$rid" >> "$D/resolved.new"
  done
  [ -f "$D/resolved" ] && cat "$D/resolved" >> "$D/resolved.new"
  LC_ALL=C sort -u "$D/resolved.new" > "$D/resolved" && command rm -f "$D/resolved.new"
  # the winner's list is in a bundle that reached the Library, so it is a confirmed resolution
  : > "$D/resolved.res"
  for rid in $res; do case "$rid" in ''|*[!0123456789abcdef]*) continue ;; esac; printf '%s\n' "$rid" >> "$D/resolved.res"; done
  { cat "$D/resolved.res"; [ -f "$D/resolved_confirmed" ] && cat "$D/resolved_confirmed"; } | LC_ALL=C sort -u > "$D/resolved_confirmed.new" \
    && mv -f "$D/resolved_confirmed.new" "$D/resolved_confirmed"
  command rm -f "$D/resolved.res"
  if [ -n "${dropped// /}" ]; then
    tr ' ' '\n' <<<"${dropped# }" | sed '/^$/d' > "$D/resend_todo"
    _say "a parallel change was merged: kept agmsg-state-$loc-g$wgen-$wid.tgz (the later one, or on a tie the larger snapshot id)."
  fi
  : > "$D/mark"
  _store_fp > "$D/fp"
  _say "restored generation $wgen; this computer is the same machine as before (same device keys, teams, no new approval)"
  _next
}

# The agent lists the Library now and then and passes the names. A bundle that is not on this
# computer's line (not an ancestor already seen, not the head, not resolved) and is not newer than
# it is a late arrival from a parallel computer: a fork like any other. Its unsent messages are
# resent, it is recorded as resolved, and it is collected after the next confirmed upload.
cmd_library() {   # <names...>
  local loc head gen n added=0 id g del=""
  loc="$(_get locator)"; head="$(_get head)"; gen="$(_get gen)"
  [ -n "$loc" ] || { _stop "agmsg: nothing to compare with: this computer has no locator yet"; return 1; }
  # The chain's ids once, by builtins, so a long listing costs no process per bundle.
  local ids=" " cg ci
  if [ -f "$D/chain" ]; then while read -r cg ci _; do ids="$ids$ci "; done < "$D/chain"; fi
  local cids=" " rids=" "
  if [ -f "$D/resolved" ]; then while read -r ci; do rids="$rids$ci "; done < "$D/resolved"; fi
  if [ -f "$D/resolved_confirmed" ]; then while read -r ci; do cids="$cids$ci "; done < "$D/resolved_confirmed"; fi
  for n in "$@"; do
    _parse_name "$n" "$loc" || continue
    g="$NAME_GEN"; id="$NAME_ID"
    [ "$id" = "$head" ] && continue
    # Every older generation of this line that is still listed is named again, every time: the
    # listing decides, not a note of what was said before (the Dot may have missed that line).
    # Only a bundle whose id is a known ancestor (in the chain, which every backup carries up to 4000
    # entries of) or one resolved by a resend that a confirmed upload recorded is named. The head and the one before it never are. A generation number alone does not prove
    # the line: an unknown bundle, whatever its number, is a late arrival and goes through the
    # resend below first.
    if [ -n "$gen" ] && [ "$g" -le $((gen - 2)) ] && case "$ids$cids" in *" $id "*) true ;; *) false ;; esac; then
      del="$del $n"
      continue
    fi
    case "$ids" in *" $id "*) continue ;; esac
    case "$rids" in *" $id "*) continue ;; esac
    grep -qsx "$n" "$D/resend_todo" && continue
    [ "${g:-0}" -le "${gen:-0}" ] || continue
    printf '%s\n' "$n" >> "$D/resend_todo"
    added=$((added + 1))
  done
  [ -z "$del" ] || _say "delete from the Library (older generations):$del"
  [ "$added" -eq 0 ] || _say "a parallel change was merged: $added bundle(s) in the Library are not on this computer's line (a late arrival)."
  _next
}

# --- resend after a fork ---------------------------------------------------------

# Copies the unsent messages of a dropped store into the current one, keeping their wire
# ids, so the normal push sends them and the server de-duplicates. A message whose wire id
# is already in this store (sent or not) is skipped; a message that never got a wire id in
# the dropped store cannot be shown to be unsent elsewhere, so it is not copied and is
# listed. Prints "copied=N skipped=M unlisted=K".
_resend_store() {   # <dropped store> <local store> -> sets RS_COPIED RS_SKIPPED RS_UNSAFE (text)
  local dropped="$1" local_db="$2" have n0 n1 sent
  RS_COPIED=0; RS_SKIPPED=0; RS_UNSAFE=""
  have="$(sqlite3 "$local_db" "SELECT group_concat(name) FROM sqlite_master WHERE type='table' AND name IN ('events','sync_messages','sync_bindings');")" || return 1
  local commas="${have//[!,]/}"
  [ "${#commas}" -ge 2 ] || return 0
  n0="$(sqlite3 "$local_db" "SELECT COUNT(*) FROM events;")"
  sqlite3 "$local_db" ".timeout 8000" "ATTACH '$dropped' AS d;
BEGIN IMMEDIATE;
INSERT INTO events(type,id,team,from_agent,to_agent,body,msg_id,agent,at)
  SELECT de.type,de.id,de.team,de.from_agent,de.to_agent,de.body,de.msg_id,de.agent,de.at
    FROM d.events de JOIN d.sync_messages dm ON dm.local_position=de.seq AND dm.direction='push' AND dm.server_seq IS NULL
   WHERE de.type='message_sent'
     AND NOT EXISTS(SELECT 1 FROM events e WHERE e.id=de.id)
     AND NOT EXISTS(SELECT 1 FROM sync_messages s WHERE s.server_instance_id=dm.server_instance_id AND s.remote_team_id=dm.remote_team_id
                      AND s.protocol_version=dm.protocol_version AND s.wire_id=dm.wire_id)
   ORDER BY de.seq;
INSERT INTO sync_messages(local_team,server_instance_id,remote_team_id,protocol_version,driver_generation,local_position,local_id,wire_id,envelope_v,cipher,key_id,blob,server_seq,direction)
  SELECT b.local_team,b.server_instance_id,b.remote_team_id,b.protocol_version,b.driver_generation,e.seq,dm.local_id,dm.wire_id,dm.envelope_v,dm.cipher,dm.key_id,dm.blob,NULL,'push'
    FROM d.sync_messages dm
    JOIN d.events de ON de.seq=dm.local_position
    JOIN events e ON e.id=de.id AND e.type='message_sent'
    JOIN sync_bindings b ON b.local_team=dm.local_team AND b.server_instance_id=dm.server_instance_id
                        AND b.remote_team_id=dm.remote_team_id AND b.protocol_version=dm.protocol_version
   WHERE dm.direction='push' AND dm.server_seq IS NULL
     AND NOT EXISTS(SELECT 1 FROM sync_messages s WHERE s.server_instance_id=dm.server_instance_id AND s.remote_team_id=dm.remote_team_id
                      AND s.protocol_version=dm.protocol_version AND s.wire_id=dm.wire_id)
     AND NOT EXISTS(SELECT 1 FROM sync_messages s2 WHERE s2.local_team=b.local_team AND s2.server_instance_id=b.server_instance_id
                      AND s2.remote_team_id=b.remote_team_id AND s2.protocol_version=b.protocol_version
                      AND s2.driver_generation=b.driver_generation AND s2.local_position=e.seq);
COMMIT;" || return 1
  n1="$(sqlite3 "$local_db" "SELECT COUNT(*) FROM events;")"
  RS_COPIED=$((n1 - n0))
  sent="$(sqlite3 "$dropped" "SELECT COUNT(*) FROM sync_messages WHERE direction='push' AND server_seq IS NULL;")"
  RS_SKIPPED=$((sent - RS_COPIED))
  [ "$RS_SKIPPED" -ge 0 ] || RS_SKIPPED=0
  # Unsent in the dropped store, with no wire id at all: not copied, listed.
  RS_UNSAFE="$(sqlite3 "$dropped" "SELECT group_concat(e.id || ' to ' || COALESCE(e.to_agent,'?') || ' at ' || e.at, '; ') FROM events e
      WHERE e.type='message_sent' AND NOT EXISTS(SELECT 1 FROM sync_messages m WHERE m.local_position=e.seq AND m.direction IN ('push','pull'))
        AND e.seq > COALESCE((SELECT MAX(push_cursor) FROM sync_bindings),0);" 2>/dev/null)"
  return 0
}

cmd_resend() {   # <loc> <path>
  local loc="$1" path="$2" rc=0 store rel total_c=0 total_s=0 unsafe="" libname="" t tid asked=""
  [ -n "$loc" ] || { _stop "agmsg: --resend needs --locator <loc>"; return 1; }
  [ -s "$D/resend_todo" ] || { _say "nothing is waiting to be resent."; return 0; }
  VWHY=""; BUNDLE_NEWER=""
  _verify_bundle "$path" "$loc" r || rc=$?
  if [ "$rc" -eq 2 ]; then _stop "agmsg: that bundle was written by agmsg $BUNDLE_NEWER; install that version or newer, then run the check again. Nothing was changed."; return 1
  elif [ "$rc" -ne 0 ]; then _stop "agmsg: the bundle to resend could not be read: $VWHY. Nothing was changed; this is tried again at the next check."; return 1; fi
  # Only a bundle that was asked for, by its snapshot id, is taken; the others stay waiting.
  while IFS= read -r t; do
    asked="$asked $t"
    _parse_name "$t" "$loc" || continue
    [ "$NAME_ID" = "$BUNDLE_ID" ] && libname="$t"
  done < "$D/resend_todo"
  if [ -z "$libname" ]; then
    _stop "agmsg: that bundle (snapshot $BUNDLE_ID) is not one that was asked for. Waiting:${asked}. Nothing was changed."
    return 1
  fi
  if [ -d "$STAGE/r/payload/db" ]; then
    while IFS= read -r -d '' store; do
      rel="${store#"$STAGE/r/payload/db/"}"
      [ -f "$SKILL_DIR/db/$rel" ] || { unsafe="$unsafe; store $rel is not on this computer"; continue; }
      _resend_store "$store" "$SKILL_DIR/db/$rel" || { _stop "agmsg: could not copy the unsent messages of $rel; nothing was marked resolved; this is tried again at the next check."; return 1; }
      total_c=$((total_c + RS_COPIED)); total_s=$((total_s + RS_SKIPPED))
      [ -z "$RS_UNSAFE" ] || unsafe="$unsafe; $RS_UNSAFE"
    done < <(find "$STAGE/r/payload/db" -type f -name '*.db' -print0)
  fi
  printf '%s\n' "$BUNDLE_ID" >> "$D/resolved"
  printf '%s\n' "$libname" >> "$D/dropped"
  grep -vxF "$libname" "$D/resend_todo" > "$D/resend_todo.part"; mv -f "$D/resend_todo.part" "$D/resend_todo"
  printf '%s %s: resent %s message(s) with their own ids, %s already known here%s\n' "$(date -u '+%Y-%m-%dT%H:%MZ')" "$libname" "$total_c" "$total_s" "${unsafe:+; NOT resent: ${unsafe#; }}" >> "$D/resend-status"
  _say "resent $total_c message(s) from the merged bundle with their own ids ($total_s already known here)${unsafe:+; not resent, listed in dots-wake.sh --status: ${unsafe#; }}"
  # The next backup records the resolved bundle, whether or not anything was copied.
  command rm -f "$D/mark"
  _next
}

# --- entry -------------------------------------------------------------------

MODE=wake; ARG_LOC=""; ARG_STATE=""; ARG_ID=""; ARG_PATH=""; CONFIRMED=0; NAMES=(); PATHS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --locator) ARG_LOC="${2:-}"; shift 2 ;;
    --state) ARG_STATE="${2:-}"; shift 2 ;;
    --uploaded) MODE=uploaded; ARG_ID="${2:-}"; shift 2 ;;
    --locator-saved) MODE=saved; shift ;;
    --restore) MODE=restore; shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do PATHS+=("$1"); shift; done ;;
    --library) MODE=library; shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do NAMES+=("$1"); shift; done ;;
    --newest-confirmed) CONFIRMED=1; shift ;;
    --after-change) MODE=after; shift ;;
    --resend) MODE=resend; ARG_PATH="${2:-}"; shift 2 ;;
    --status) MODE=status; shift ;;
    --listing-failed) MODE=failed; shift ;;
    --listing) MODE=listing; shift; while [ $# -gt 0 ] && [ "${1#--}" = "$1" ]; do NAMES+=("$1"); shift; done ;;
    *) _stop "usage: dots-wake.sh [--locator <loc> --state <state>] [--uploaded <id> | --locator-saved | --restore <path> --newest-confirmed | --listing <names...> | --listing-failed | --after-change]"; exit 2 ;;
  esac
done

if ! _recorded_dots; then
  _stop "agmsg: this install is not recorded as a Dots install (install it with --terminal dots); nothing was done."
  exit 1
fi
if ! _lock_take; then
  if [ "$MODE" = after ]; then exit 0; fi
  _say "another check is running; this one does nothing and the next check tries again."
  exit 0
fi

case "$MODE" in
  wake) cmd_wake "$ARG_LOC" "$ARG_STATE" ;;
  after)
    # No locator yet means no first backup: nothing to add to, which is said, so the output never
    # looks like a backup was taken (only a bare run makes the locator).
    [ -n "$(_get locator)" ] || { _say "skipped: this Dot has no backup yet; run: $WAKE and do what it says"; exit 0; }
    _next quiet ;;
  saved) cmd_locator_saved ;;
  uploaded) cmd_uploaded "$ARG_ID" ;;
  listing) cmd_listing "$ARG_LOC" "${ARG_STATE:-initializing}" "${NAMES[@]+"${NAMES[@]}"}" ;;
  failed) _say "the agmsg backup could not be listed or fetched from the Library; nothing was changed; this is tried again at the next check." ;;
  restore) cmd_restore "$ARG_LOC" "${ARG_STATE:-ready}" "$CONFIRMED" "${PATHS[@]+"${PATHS[@]}"}" ;;
  library) cmd_library "${NAMES[@]+"${NAMES[@]}"}" ;;
  resend) cmd_resend "${ARG_LOC:-$(_get locator)}" "$ARG_PATH" ;;
  status) [ -f "$D/resend-status" ] && cat "$D/resend-status" || _say "nothing to report." ;;
esac
