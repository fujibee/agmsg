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

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="${SKILL_DIR:-$(cd "$SCRIPT_DIR/.." && pwd)}"
export SKILL_DIR
D="$SKILL_DIR/run/dots"
WAKE="bash $SKILL_DIR/scripts/dots-wake.sh"
# shellcheck source=lib/duet-backup.sh
source "$SCRIPT_DIR/lib/duet-backup.sh"

STAGE=""
LOCKED=""
_tmp_base() { local b="${TMPDIR:-/tmp}"; printf '%s\n' "${b%/}"; }
_cleanup() {
  case "$STAGE" in "$(_tmp_base)"/agmsg-dots-stage.??*) rm -rf -- "$STAGE" ;; esac
  STAGE=""
  if [ -n "$LOCKED" ]; then
    rm -f "$SKILL_DIR/run/dots-wake.lock/pid" 2>/dev/null
    rmdir "$SKILL_DIR/run/dots-wake.lock" 2>/dev/null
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

_lock_take() {
  local l="$SKILL_DIR/run/dots-wake.lock" pid=""
  mkdir -p "$SKILL_DIR/run" 2>/dev/null
  if mkdir "$l" 2>/dev/null; then printf '%s\n' "$$" > "$l/pid"; LOCKED=1; return 0; fi
  { IFS= read -r pid < "$l/pid"; } 2>/dev/null || true
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  if kill -0 "$pid" 2>/dev/null; then return 1; fi
  rm -f "$l/pid" 2>/dev/null; rmdir "$l" 2>/dev/null
  if mkdir "$l" 2>/dev/null; then printf '%s\n' "$$" > "$l/pid"; LOCKED=1; return 0; fi
  return 1
}

_recorded_dots() {
  local rec=""
  { IFS= read -r rec < "$SKILL_DIR/run/install-terminal"; } 2>/dev/null || true
  [ "$rec" = dots ]
}

# --- what is in a bundle ----------------------------------------------------

# Local state newer than the last snapshot? One find, over what a bundle carries.
_changed() {
  local mark="$D/mark" p
  [ -f "$mark" ] || return 0
  local -a paths=()
  for p in teams run/device run/remote-credentials run/remote-trust run/install-terminal \
           run/device-machine-name run/device-grants run/sync-mode run/sync-mode-chosen \
           db/remote-sync db/config.yaml; do
    [ -e "$SKILL_DIR/$p" ] && paths+=("$p")
  done
  for p in "$SKILL_DIR"/run/remote-sync.*.mode "$SKILL_DIR"/run/remote-sync.*.ca.json "$SKILL_DIR"/run/remote-fetch.*; do
    [ -f "$p" ] || continue
    case "$p" in *.lock|*.pid) continue ;; esac
    paths+=("run/${p##*/}")
  done
  [ "${#paths[@]}" -gt 0 ] || return 1
  [ -n "$(cd "$SKILL_DIR" && find -L "${paths[@]}" -type f -newer "$mark" -print -quit 2>/dev/null)" ]
}

# Writes the payload directory <dir>: state.tgz and db-config.tgz, the same shape
# restore.sh reads. No message store is copied.
_payload() {   # <dir>
  local dir="$1" p
  local -a paths=()
  for p in teams run/device run/remote-credentials run/remote-trust run/install-terminal \
           run/device-machine-name run/device-grants run/sync-mode run/sync-mode-chosen; do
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
  : > "$D/mark.part" && mv -f "$D/mark.part" "$D/mark" || return 1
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
  command rm -f "$D/pending" "$D/dropped" "$D/chain" "$D/mark" 2>/dev/null
  # The key set is made now, so the first backup holds it and no approval exists before it is uploaded.
  AGMSG_INSTALL_DIR="$SKILL_DIR" node "$SCRIPT_DIR/internal/device-token.mjs" keys >/dev/null 2>&1 || { _stop "agmsg: could not create this machine's key set (is node installed?)"; return 1; }
  return 0
}

# One step: the next required action, or ready. $1 = quiet: print nothing when ready.
_next() {   # [quiet]
  local want instr
  want="$(_want_state)"; instr="$(_get instr)"
  if [ -f "$D/pending" ]; then _say_backup && return 0; command rm -f "$D/pending"; fi
  if [ "$instr" != "$want" ] && [ "$want" != initializing -o -z "$instr" ]; then
    _put wantword "$want"
    _say "locator: put \"agmsg locator: $(_get locator) ($want)\" into your scheduled-check instruction, then run: $WAKE --locator-saved"
    return 0
  fi
  if [ -z "$(_get head)" ] || _changed; then
    _snapshot || return 1
    _say_backup
    return 0
  fi
  [ "${1:-}" = quiet ] || _say ready
  return 0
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

cmd_uploaded() {
  local id="$1" pid gen path n old names=""
  read -r pid gen path < "$D/pending" 2>/dev/null || { _stop "agmsg: no upload is waiting to be confirmed"; return 1; }
  [ "$id" = "$pid" ] || { _stop "agmsg: the upload waiting is $pid, not $id; upload that one first"; return 1; }
  _put head "$id"; _put gen "$gen"; _put uploaded "$id"; _put confirmed "$(_get snapword)"
  printf '%s %s %s\n' "$gen" "$id" "${path##*/}" >> "$D/chain"
  command rm -f "$D/pending" "$path"
  # Ancestors more than one behind the head, and bundles dropped by a fork, may be deleted from the Library.
  while read -r n old _; do
    [ "$n" -le $((gen - 2)) ] && names="$names ${old:+}$(_name_of "$n" "$old")"
  done < "$D/chain"
  if [ -f "$D/dropped" ]; then names="$names $(tr '\n' ' ' < "$D/dropped")"; command rm -f "$D/dropped"; fi
  names="${names# }"
  if [ -n "${names// /}" ]; then _say "delete from the Library (older generations): $names"; fi
  _next
}
_name_of() { local f g i n; while read -r g i n; do [ "$g" = "$1" ] && [ "$i" = "$2" ] && { printf '%s\n' "$n"; return; }; done < "$D/chain"; }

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
  local loc="$1" state="$2" best="" bgen=-1 bid="" n dropped="" others=0
  shift 2
  for n in "$@"; do
    _parse_name "$n" "$loc" || continue
    if [ "$NAME_GEN" -gt "$bgen" ] || { [ "$NAME_GEN" -eq "$bgen" ] && [[ "$NAME_ID" > "$bid" ]]; }; then
      [ -n "$best" ] && [ "$NAME_GEN" -eq "$bgen" ] && dropped="$dropped $best"
      best="$n"; bgen="$NAME_GEN"; bid="$NAME_ID"
    elif [ "$NAME_GEN" -eq "$bgen" ]; then
      dropped="$dropped $n"
    fi
  done
  if [ -z "$best" ]; then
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
  _put picked "$best"
  [ -z "${dropped// /}" ] || { _put dropped_pending "${dropped# }"; _say "a parallel change was merged: kept $best; the other bundle(s) are listed for deletion once the next backup is confirmed."; }
  _say "restore: download $best from the Library to a path of your choice, then run: $WAKE --locator $loc --state $state --restore <path> --newest-confirmed (first confirm that no file for this locator has a generation above g$bgen in the Library)"
}

# Verifies a bundle into $STAGE/ok; prints the stated reason and returns 1 when it does not hold.
_verify_bundle() {   # <file> <locator>
  local f="$1" loc="$2" m k v want got line sum rel items=0 gen bver
  STAGE="${STAGE:-$(mktemp -d "$(_tmp_base)/agmsg-dots-stage.XXXXXX")}" || return 1
  mkdir -p "$STAGE/ok" || return 1
  [ -f "$f" ] || { VWHY="the file $f does not exist"; return 1; }
  tar -xzf "$f" -C "$STAGE/ok" 2>/dev/null || { VWHY="the bundle cannot be unpacked"; return 1; }
  m="$STAGE/ok/manifest"
  [ -f "$m" ] && [ -f "$STAGE/ok/payload.tgz" ] || { VWHY="the bundle is missing its manifest or payload"; return 1; }
  _mf() { local kk vv; while IFS='=' read -r kk vv; do [ "$kk" = "$1" ] && { printf '%s\n' "$vv"; return 0; }; done < "$m"; return 1; }
  [ "$(_mf format || true)" = 1 ] || { VWHY="the manifest is unreadable"; return 1; }
  [ "$(_mf locator || true)" = "$loc" ] || { VWHY="the bundle belongs to another locator"; return 1; }
  gen="$(_mf generation || true)"; case "$gen" in ''|*[!0-9]*) VWHY="the manifest has no generation"; return 1 ;; esac
  BUNDLE_GEN="$gen"; BUNDLE_ID="$(_mf snapshot || true)"; BUNDLE_PARENT="$(_mf parent || true)"
  bver="$(_mf agmsg_version || true)"
  if [ -n "$bver" ] && agmsg_version_newer "$bver" "$(_installed_version)"; then BUNDLE_NEWER="$bver"; return 2; fi
  want="$(_mf payload_sha256 || true)"; got="$(_sha256 "$STAGE/ok/payload.tgz")"
  [ -n "$want" ] && [ "$want" = "$got" ] || { VWHY="the bundle is damaged (checksum differs)"; return 1; }
  mkdir -p "$STAGE/payload" && tar -xzf "$STAGE/ok/payload.tgz" -C "$STAGE/payload" 2>/dev/null || { VWHY="the payload cannot be unpacked"; return 1; }
  while IFS= read -r line; do
    case "$line" in
      item=*)
        line="${line#item=}"; sum="${line%% *}"; rel="${line#* }"
        case "$rel" in ''|/*|*..*) VWHY="the manifest lists a bad path"; return 1 ;; esac
        [ -f "$STAGE/payload/$rel" ] && [ "$(_sha256 "$STAGE/payload/$rel")" = "$sum" ] || { VWHY="the bundle is damaged ($rel)"; return 1; }
        items=$((items + 1)) ;;
    esac
  done < "$m"
  [ "$items" -gt 0 ] || { VWHY="the bundle lists no items"; return 1; }
  tar -tzf "$STAGE/payload/state.tgz" 2>/dev/null | grep -q '^run/device/' || { VWHY="the bundle holds no device keys"; return 1; }
  return 0
}

cmd_restore() {   # <loc> <state> <path> <confirmed>
  local loc="$1" state="$2" path="$3" confirmed="$4" rc=0 localgen
  [ -n "$loc" ] || { _stop "agmsg: --restore needs --locator <loc>"; return 1; }
  if [ "$confirmed" != 1 ]; then
    _say "restore: confirm that no file for locator $loc has a generation above this one in the Library, then run again with --newest-confirmed. Nothing was changed."
    return 0
  fi
  VWHY=""; BUNDLE_NEWER=""
  _verify_bundle "$path" "$loc" || rc=$?
  if [ "$rc" -eq 2 ]; then
    _stop "agmsg: this backup was written by agmsg $BUNDLE_NEWER; install that version or newer, then run the check again. Nothing was changed."
    return 1
  elif [ "$rc" -ne 0 ]; then
    _stop "agmsg: the agmsg backup could not be restored: $VWHY. Nothing was changed; this is tried again at the next check."
    return 1
  fi
  localgen="$(_get gen)"
  if [ -n "$localgen" ] && [ "$localgen" -gt "$BUNDLE_GEN" ] 2>/dev/null; then
    _say "this computer already holds newer state (generation $localgen) than the bundle offered (generation $BUNDLE_GEN); nothing was restored, continuing with the local state."
    _next; return $?
  fi
  local out
  if ! out="$(bash "$SCRIPT_DIR/drivers/terminals/claude-code-remote/restore.sh" "$STAGE/payload" 2>&1 >/dev/null)"; then
    _stop "agmsg: the agmsg backup could not be restored: $(printf '%s' "$out" | tail -n 1). Part of it may have been applied; do not join or connect. This is tried again at the next check."
    return 1
  fi
  _put locator "$loc"; _put gen "$BUNDLE_GEN"; _put head "$BUNDLE_ID"; _put uploaded "$BUNDLE_ID"; _put instr "$state"; _put confirmed "$state"
  command rm -f "$D/pending" "$D/wantword"
  printf '%s %s %s\n' "$BUNDLE_GEN" "$BUNDLE_ID" "agmsg-state-$loc-g$BUNDLE_GEN-$BUNDLE_ID.tgz" > "$D/chain"
  [ -f "$D/dropped_pending" ] && { mv -f "$D/dropped_pending" "$D/dropped" 2>/dev/null; true; }
  : > "$D/mark"
  _say "restored generation $BUNDLE_GEN; this computer is the same machine as before (same device keys, teams, no new approval)"
  _next
}

# --- entry -------------------------------------------------------------------

MODE=wake; ARG_LOC=""; ARG_STATE=""; ARG_ID=""; ARG_PATH=""; CONFIRMED=0; NAMES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --locator) ARG_LOC="${2:-}"; shift 2 ;;
    --state) ARG_STATE="${2:-}"; shift 2 ;;
    --uploaded) MODE=uploaded; ARG_ID="${2:-}"; shift 2 ;;
    --locator-saved) MODE=saved; shift ;;
    --restore) MODE=restore; ARG_PATH="${2:-}"; shift 2 ;;
    --newest-confirmed) CONFIRMED=1; shift ;;
    --after-change) MODE=after; shift ;;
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
  after) [ -n "$(_get locator)" ] || exit 0; _next quiet ;;
  saved) cmd_locator_saved ;;
  uploaded) cmd_uploaded "$ARG_ID" ;;
  listing) cmd_listing "$ARG_LOC" "${ARG_STATE:-initializing}" "${NAMES[@]+"${NAMES[@]}"}" ;;
  failed) _say "the agmsg backup could not be listed or fetched from the Library; nothing was changed; this is tried again at the next check." ;;
  restore) cmd_restore "$ARG_LOC" "${ARG_STATE:-ready}" "$ARG_PATH" "$CONFIRMED" ;;
esac
