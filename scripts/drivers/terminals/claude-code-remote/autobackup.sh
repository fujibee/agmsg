#!/usr/bin/env bash
# claude-code-remote automatic backup and restore of this install.
#
#   autobackup.sh backup  [<root>]   write a new generation under <root>
#   autobackup.sh restore [<root>]   restore the newest verified generation
#
# <root> defaults to the one function that names it (scripts/lib/duet-backup.sh).
# A generation is two files in <root>:
#   g<N>.tgz       one archive of what backup.sh copied, built in a fresh unique
#                  scratch directory, so nothing of an earlier generation can
#                  survive into it;
#   g<N>.manifest  written last: format, version, locator, generation, the
#                  archive's sha256 and a sha256 for every file inside it.
# One lock (<root>/lock.d) covers the whole create-and-publish, so a hook and
# agmsgd never write at once. The two newest generations are kept.
#
# restore exit codes: 0 restored, 10 nothing to restore, 11 the newest backup was
# written by a newer agmsg, 12 no generation could be verified and restored.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILL_DIR="${SKILL_DIR:-$(cd "$HERE/../../../.." && pwd)}"
export SKILL_DIR
# shellcheck source=../../../lib/duet-backup.sh
source "$SKILL_DIR/scripts/lib/duet-backup.sh"
# shellcheck source=../../../lib/instance-id.sh
source "$SKILL_DIR/scripts/lib/instance-id.sh"
# shellcheck source=../../../lib/registry-lock.sh
source "$SKILL_DIR/scripts/lib/registry-lock.sh"

STAGE=""
LOCK_ROOT=""

_cleanup() {
  [ -z "$STAGE" ] || agmsg_scrub_dir "$STAGE"
  STAGE=""
  if [ -n "$LOCK_ROOT" ]; then
    local cur=""; { IFS= read -r cur < "$LOCK_ROOT/lock.d/owner"; } 2>/dev/null || true
    if [ "$cur" = "$MY_TOKEN" ]; then
      rm -f "$LOCK_ROOT/lock.d/owner" 2>/dev/null
      _agmsg_dir_drop "$LOCK_ROOT/lock.d" 2>/dev/null
    fi
    LOCK_ROOT=""
  fi
}
trap '_cleanup' EXIT
trap '_cleanup; exit 143' INT TERM

_tmp_base() { local b="${TMPDIR:-/tmp}"; printf '%s\n' "${b%/}"; }

_new_stage() {
  STAGE="$(mktemp -d "$(_tmp_base)/agmsg-duet-stage.XXXXXX")" || { STAGE=""; return 1; }
}

_installed_version() {
  local v=""
  { IFS= read -r v < "$SKILL_DIR/VERSION"; } 2>/dev/null || true
  printf '%s\n' "${v:-unknown}"
}

_sha256() {   # <file> -> hex digest
  if command -v shasum >/dev/null 2>&1; then shasum -a 256 "$1" | { read -r h _; printf '%s\n' "$h"; }
  elif command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | { read -r h _; printf '%s\n' "$h"; }
  else openssl dgst -sha256 "$1" | { read -r _ h; printf '%s\n' "${h:-$_}"; }
  fi
}

# One lock for the whole create-and-publish. <root>/lock.d/owner holds a token:
#   <host id> <pid> <nonce> <epoch>
# A lock from this host whose pid is gone is stale. A lock from another host (the
# mount may be shared) is never judged by kill -0: it is stale only when older than
# AGMSG_DUET_LOCK_STALE seconds (default 600). Taking a stale lock over is itself
# serialised by <root>/lock.d.takeover, and the owner token is read again under it:
# a lock whose token changed is never removed.
_host_id() {
  local boot=""
  { IFS= read -r boot < /proc/sys/kernel/random/boot_id; } 2>/dev/null || true
  printf '%s/%s\n' "${HOSTNAME:-host}" "${boot:-noboot}"
}

MY_TOKEN=""
_lock_take() {   # <root>
  local root="$1" tries=0 max="${AGMSG_DUET_LOCK_WAIT:-90}" stale="${AGMSG_DUET_LOCK_STALE:-600}"
  local tok host pid nonce epoch now judged again tn
  MY_TOKEN="$(_host_id) $$ $RANDOM$RANDOM $(date +%s)"
  while [ "$tries" -lt "$max" ]; do
    if _agmsg_dir_take "$root/lock.d" 2>/dev/null; then
      printf '%s\n' "$MY_TOKEN" > "$root/lock.d/owner" 2>/dev/null
      LOCK_ROOT="$root"
      return 0
    fi
    tok=""; { IFS= read -r tok < "$root/lock.d/owner"; } 2>/dev/null || true
    judged=0
    if [ -z "$tok" ]; then
      # A holder that died between mkdir and writing its token leaves an empty lock:
      # judged stale once the directory is older than a minute (the write takes microseconds).
      tn="$(find "$root/lock.d" -maxdepth 0 -mmin +1 2>/dev/null)"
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
    if [ "$judged" -eq 1 ] && _agmsg_dir_take "$root/lock.d.takeover" 2>/dev/null; then
      again=""; { IFS= read -r again < "$root/lock.d/owner"; } 2>/dev/null || true
      if [ "$again" = "$tok" ]; then
        rm -f "$root/lock.d/owner" 2>/dev/null
        _agmsg_dir_drop "$root/lock.d" 2>/dev/null
      fi
      _agmsg_dir_drop "$root/lock.d.takeover" 2>/dev/null
      continue
    fi
    # a takeover directory left by a process that died is cleared after a minute
    if [ -d "$root/lock.d.takeover" ]; then
      tn="$(find "$root/lock.d.takeover" -maxdepth 0 -mmin +1 2>/dev/null)"
      [ -z "$tn" ] || _agmsg_dir_drop "$root/lock.d.takeover" 2>/dev/null
    fi
    tries=$((tries + 1))
    sleep 1
  done
  return 1
}

# The generation numbers present under <root> (a manifest or an archive; one without
# the other is still a generation, and verification says what is missing), highest first.
_generations() {
  local f n
  for f in "$root_for_gen"/g*.manifest "$root_for_gen"/g*.tgz; do
    [ -e "$f" ] || continue
    n="${f##*/g}"; n="${n%.manifest}"; n="${n%.tgz}"
    case "$n" in ''|*[!0-9]*) continue ;; esac
    printf '%s\n' "$((10#$n))"
  done | sort -rnu
}

_manifest_get() {   # <file> <key>
  local k v
  while IFS='=' read -r k v; do
    [ "$k" = "$2" ] && { printf '%s\n' "$v"; return 0; }
  done < "$1" 2>/dev/null
  return 1
}

# The locator this restore expects: the install's own record, else the folder's name.
_expected_locator() {   # <root>
  local l; l="$(agmsg_duet_locator "$SKILL_DIR" 2>/dev/null || true)"
  [ -n "$l" ] || { l="${1##*/}"; [ "${#l}" -eq 16 ] && [ -z "${l//[0123456789abcdef]/}" ] || l=""; }
  printf '%s\n' "$l"
}

cmd_backup() {
  local root="${1:-$(agmsg_duet_backup_root "$SKILL_DIR" create)}" n=0 g payload stamp part f rel
  mkdir -p "$root" 2>/dev/null || { echo "cannot create $root" >&2; return 1; }
  chmod 700 "$root" 2>/dev/null || true
  _lock_take "$root" || { echo "another backup has held $root for ${AGMSG_DUET_LOCK_WAIT:-90} s" >&2; return 1; }
  root_for_gen="$root"
  g="$(_generations | head -n 1)"
  n=$(( ${g:-0} + 1 ))
  _new_stage || { echo "cannot make a scratch directory under $(_tmp_base)" >&2; return 1; }
  payload="$STAGE/payload"
  mkdir "$payload" || return 1
  local out
  if ! out="$(bash "$HERE/backup.sh" "$payload" 2>&1 >/dev/null)"; then
    echo "$(printf '%s' "$out" | tail -n 1)" >&2
    return 1
  fi
  stamp="$(date +%s)"
  part="$root/g$n.tgz.part"
  tar -czf "$part" -C "$payload" . 2>/dev/null || { echo "cannot write $part" >&2; return 1; }
  {
    printf 'format=1\n'
    printf 'agmsg_version=%s\n' "$(_installed_version)"
    printf 'locator=%s\n' "$(agmsg_duet_locator "$SKILL_DIR")"
    printf 'generation=%s\n' "$n"
    printf 'written=%s\n' "$stamp"
    printf 'bundle_sha256=%s\n' "$(_sha256 "$part")"
    # Every file inside, with its checksum: a restore verifies all of them.
    while IFS= read -r -d '' f; do
      rel="${f#"$payload"/}"
      printf 'file=%s %s\n' "$(_sha256 "$f")" "$rel"
    done < <(find "$payload" -type f -print0 | LC_ALL=C sort -z)
    if [ -f "$payload/state.tgz" ] && tar -tzf "$payload/state.tgz" 2>/dev/null | grep -q '^run/device/'; then
      printf 'requires=state.tgz:run/device/\n'
    fi
  } > "$root/g$n.manifest.part" 2>/dev/null || { echo "cannot write the manifest for generation $n" >&2; return 1; }
  mv -f "$part" "$root/g$n.tgz" || { echo "cannot publish generation $n" >&2; return 1; }
  mv -f "$root/g$n.manifest.part" "$root/g$n.manifest" || { echo "cannot publish the manifest for generation $n" >&2; return 1; }
  # Keep the two newest; older ones are single files, removed by name.
  local old
  for old in $(_generations | tail -n +3); do
    rm -f "$root/g$old.manifest" "$root/g$old.tgz"
  done
  { printf '%s\n' "$stamp" > "$SKILL_DIR/run/duet-backup-last"; } 2>/dev/null || true
  return 0
}

# 0 when generation <n> under <root> verifies: manifest schema, archive checksum,
# every inner file's checksum, and the required inventory. Leaves the reason in
# VERIFY_WHY and the extracted tree in $STAGE/payload-<n>.
VERIFY_WHY=""
EXPECTED_LOC=""
_verify() {   # <root> <n>
  local root="$1" n="$2" m="$1/g$2.manifest" t="$1/g$2.tgz" k v line sum rel dir want got req seen_format=0 files=0
  VERIFY_WHY=""
  [ -f "$m" ] && [ -f "$t" ] || { VERIFY_WHY="generation $n is missing a file"; return 1; }
  [ "$(_manifest_get "$m" format || true)" = 1 ] || { VERIFY_WHY="generation $n has an unreadable manifest"; return 1; }
  [ "$(_manifest_get "$m" generation || true)" = "$n" ] || { VERIFY_WHY="generation $n has a manifest for another generation"; return 1; }
  [ -n "$(_manifest_get "$m" agmsg_version || true)" ] || { VERIFY_WHY="generation $n has no version in its manifest"; return 1; }
  if [ -n "$EXPECTED_LOC" ] && [ "$(_manifest_get "$m" locator || true)" != "$EXPECTED_LOC" ]; then
    VERIFY_WHY="generation $n belongs to another locator"; return 1
  fi
  want="$(_manifest_get "$m" bundle_sha256 || true)"
  case "$want" in ''|*[!0123456789abcdef]*) VERIFY_WHY="generation $n has no archive checksum"; return 1 ;; esac
  got="$(_sha256 "$t")"
  [ "$got" = "$want" ] || { VERIFY_WHY="generation $n is damaged (checksum differs)"; return 1; }
  dir="$STAGE/payload-$n"
  mkdir "$dir" && tar -xzf "$t" -C "$dir" 2>/dev/null || { VERIFY_WHY="generation $n cannot be unpacked"; return 1; }
  while IFS= read -r line; do
    case "$line" in
      file=*)
        line="${line#file=}"; sum="${line%% *}"; rel="${line#* }"
        case "$sum" in ''|*[!0123456789abcdef]*) VERIFY_WHY="generation $n lists a bad checksum"; return 1 ;; esac
        case "$rel" in ''|/*|*..*) VERIFY_WHY="generation $n lists a bad path"; return 1 ;; esac
        [ -f "$dir/$rel" ] || { VERIFY_WHY="generation $n is missing $rel"; return 1; }
        [ "$(_sha256 "$dir/$rel")" = "$sum" ] || { VERIFY_WHY="generation $n has a damaged $rel"; return 1; }
        files=$((files + 1)) ;;
      requires=*)
        req="${line#requires=}"
        tar -tzf "$dir/${req%%:*}" 2>/dev/null | grep -q "^${req#*:}" || { VERIFY_WHY="generation $n is missing ${req#*:} in ${req%%:*}"; return 1; } ;;
    esac
  done < "$m"
  [ "$files" -gt 0 ] || { VERIFY_WHY="generation $n lists no files"; return 1; }
  return 0
}

cmd_restore() {
  local root="${1:-$(agmsg_duet_backup_root "$SKILL_DIR")}" n bv out reasons="" first=1 seen=0
  root_for_gen="$root"
  EXPECTED_LOC="$(_expected_locator "$root")"
  _new_stage || { echo "cannot make a scratch directory under $(_tmp_base)" >&2; return 12; }
  for n in $(_generations); do
    seen=1
    bv="$(_manifest_get "$root/g$n.manifest" agmsg_version || true)"
    if [ -n "$bv" ] && agmsg_version_newer "$bv" "$(_installed_version)"; then
      echo "this backup was written by agmsg $bv; install that version or newer" >&2
      return 11
    fi
    if _verify "$root" "$n"; then
      if ! out="$(bash "$HERE/restore.sh" "$STAGE/payload-$n" 2>&1 >/dev/null)"; then
        echo "$(printf '%s' "$out" | tail -n 1)" >&2
        return 12
      fi
      return 0
    fi
    reasons="${reasons:+$reasons; }$VERIFY_WHY"
  done
  if [ "$seen" -eq 0 ]; then return 10; fi
  echo "no generation under $root could be verified: $reasons" >&2
  return 12
}

case "${1:-}" in
  backup) shift; cmd_backup "$@" ;;
  restore) shift; cmd_restore "$@" ;;
  *) echo "usage: autobackup.sh <backup|restore> [<root>]" >&2; exit 2 ;;
esac
