#!/usr/bin/env bash
# update-command.sh -- print the command that updates THIS install, moving it forward on
# its own release line only.
#
#   update-command.sh          the repair command (lib/update-command.sh): a stable install
#                              names @latest, a prerelease names its own exact version.
#   update-command.sh --newest the command to move forward: a stable install names @latest;
#                              a prerelease names the version npm's "next" tag points at,
#                              when that is newer than this install. A prerelease is never
#                              pointed at @latest: a later stable release can carry fewer
#                              features than a prerelease line (a cloud prerelease against a
#                              stable release without the cloud parts).
#
#   update-command.sh --newer-only
#                              as --newest, but prints a command only when npm really has a
#                              newer version for this install (a stable install too: latest
#                              must be newer than it); otherwise prints nothing and exits 3,
#                              so a caller never reinstalls the version it already has.
#
# Prints one command line on stdout; with --newest and nothing newer it prints the repair
# command and says so on stderr. One npm process with --newest on a prerelease and with
# --newer-only; none otherwise.
set -u
SCRIPT_DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
SKILL_DIR="${SCRIPT_DIR%/*}"
# shellcheck source=lib/update-command.sh
. "$SCRIPT_DIR/lib/update-command.sh"
# shellcheck source=lib/duet-backup.sh
. "$SCRIPT_DIR/lib/duet-backup.sh"

case "${1:-}" in
  "") agmsg_update_command "$SKILL_DIR"; echo; exit 0 ;;
  --newest) newer_only=0 ;;
  --newer-only) newer_only=1 ;;
  *) echo "usage: update-command.sh [--newest|--newer-only]" >&2; exit 2 ;;
esac

repair="$(agmsg_update_command "$SKILL_DIR")"
case "$repair" in
  *agmsg@latest*) [ "$newer_only" -eq 1 ] || { printf '%s\n' "$repair"; exit 0; } ;;
esac
current=""
[ -f "$SKILL_DIR/VERSION" ] && IFS= read -r current < "$SKILL_DIR/VERSION"
current="${current%$'\r'}"; current="${current#v}"
case "$current" in *-[0-9]*-g[0-9a-f]*) current="${current%-[0-9]*-g[0-9a-f]*}" ;; esac
current="${current%-dirty}"
# One bounded registry read gives both tags. A prerelease moves to the newest of next and latest
# that is newer than itself: after a GA (1.11.0 beside 1.11.0-rc.N) that is latest; a release on
# an older line (1.10.x beside 1.11.0-rc.N) is never newer, so it is never taken.
tags="$(npm view agmsg dist-tags --json --fetch-timeout=5000 --fetch-retries=0 2>/dev/null)" || tags=""
_tag() { printf '%s\n' "$tags" | tr -d '\r' | sed -n "s/^[[:space:]]*\"$1\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1; }
next="$(_tag next)"; latest="$(_tag latest)"
case "$repair" in
  *agmsg@latest*)
    # --newer-only on a stable install: @latest only when it is newer than this one.
    if [ -n "$latest" ] && agmsg_version_newer "$latest" "$current"; then
      printf '%s\n' "$repair"; exit 0
    fi
    exit 3 ;;
esac
if [ -n "$latest" ] && agmsg_version_newer "$latest" "$current" &&
   { [ -z "$next" ] || ! agmsg_version_newer "$next" "$latest"; }; then
  next="$latest"
fi
if [ -n "$next" ] && agmsg_version_newer "$next" "$current"; then
  printf '%s\n' "${repair/agmsg@$current /agmsg@$next }"
else
  [ "$newer_only" -eq 0 ] || exit 3
  [ -n "$next" ] || echo "agmsg: could not read the newest prerelease from npm; this is the command for the version installed now." >&2
  [ -z "$next" ] || echo "agmsg: $current is the newest on its line." >&2
  printf '%s\n' "$repair"
fi
