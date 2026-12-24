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
# Prints one command line on stdout; with --newest and nothing newer it prints the repair
# command and says so on stderr. One npm process with --newest on a prerelease; none otherwise.
set -u
SCRIPT_DIR="$(cd "${BASH_SOURCE[0]%/*}" && pwd)"
SKILL_DIR="${SCRIPT_DIR%/*}"
# shellcheck source=lib/update-command.sh
. "$SCRIPT_DIR/lib/update-command.sh"
# shellcheck source=lib/duet-backup.sh
. "$SCRIPT_DIR/lib/duet-backup.sh"

case "${1:-}" in
  "") agmsg_update_command "$SKILL_DIR"; echo; exit 0 ;;
  --newest) ;;
  *) echo "usage: update-command.sh [--newest]" >&2; exit 2 ;;
esac

repair="$(agmsg_update_command "$SKILL_DIR")"
case "$repair" in
  *agmsg@latest*) printf '%s\n' "$repair"; exit 0 ;;
esac
current=""
[ -f "$SKILL_DIR/VERSION" ] && IFS= read -r current < "$SKILL_DIR/VERSION"
current="${current%$'\r'}"; current="${current#v}"
case "$current" in *-[0-9]*-g[0-9a-f]*) current="${current%-[0-9]*-g[0-9a-f]*}" ;; esac
current="${current%-dirty}"
next="$(npm view agmsg@next version 2>/dev/null)" || next=""
next="${next%$'\r'}"
if [ -n "$next" ] && agmsg_version_newer "$next" "$current"; then
  printf '%s\n' "${repair/agmsg@$current /agmsg@$next }"
else
  [ -n "$next" ] || echo "agmsg: could not read the newest prerelease from npm; this is the command for the version installed now." >&2
  [ -z "$next" ] || echo "agmsg: $current is the newest on its line." >&2
  printf '%s\n' "$repair"
fi
