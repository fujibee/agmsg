# jq checks for the remote sync tier. The sync engine's storage driver reads
# and writes every message through jq, so without it a pull cannot apply a
# single message and an engine cannot send or receive. The driver says so too,
# but only once it is already part way through; these say it up front, in the
# same words, with how to install it.

# The install lines, shared by the refusal and the notice below.
agmsg_jq_install_lines() {
  echo "Install it, then retry:" >&2
  echo "  macOS (Homebrew):      brew install jq" >&2
  echo "  Debian/Ubuntu:         sudo apt install jq" >&2
  echo "  Windows (winget):      winget install jqlang.jq" >&2
}

# agmsg_require_jq <feature> -- for a command that cannot do any of its work
# without jq (remote pull). Returns 1 after saying why.
agmsg_require_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  echo "agmsg: jq is not installed; $1 needs it to apply messages." >&2
  agmsg_jq_install_lines
  return 1
}

# agmsg_note_jq <team> -- for a command that completes without jq but leaves
# a team that cannot sync until jq is installed (connect, sync start). Says so
# and returns 0; nothing is refused.
agmsg_note_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  echo "agmsg: jq is not installed, so the sync engine cannot send or receive messages for '$1' until it is." >&2
  agmsg_jq_install_lines
  return 0
}
