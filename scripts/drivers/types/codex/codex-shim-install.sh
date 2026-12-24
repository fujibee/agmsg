#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# AGMSG_AGENTS_BIN stands in for ~/.agents/bin (a side install, a test).
AGENTS_BIN="${AGMSG_AGENTS_BIN:-$HOME/.agents/bin}"
TARGET="$AGENTS_BIN/codex"

usage() {
  cat <<EOF
Usage: codex-shim-install.sh [function|install|remove|status|sync]

Prints the recommended shell function for agmsg Codex monitor mode.
With no subcommand, prints the function.

The optional global PATH shim can still be installed at:
  $TARGET

The function and PATH shim both route only interactive Codex launches through
agmsg's monitor bridge when the current project is in Codex monitor mode.

sync   Keeps the PATH shim in step with who delivers Codex notices: while agmsgd
       is turned on and no project chose the monitor, the shim is not needed
       (Codex runs as the plain binary) and an agmsg shim owned by this install
       is removed; when that stops being true it is put back. Never touches a
       file that is not an agmsg shim, a shim owned by another install, or a
       shim on Windows. Prints one line saying what it did.
EOF
}

is_agmsg_shim() {
  [ -f "$TARGET" ] && grep -q "Optional Codex entrypoint shim for agmsg monitor mode" "$TARGET" 2>/dev/null
}

shell_quote() {
  printf '%q' "$1"
}

# Lists this machine's agmsg install candidates, one per line: every
# directory under ~/.agents/skills carrying a `.agmsg` marker file. Derives
# the set directly from this machine's actual state -- not from whether
# #599's fail-closed multi-install handling (PR #659) happens to be merged
# on whatever branch calls this, which it may not be (review finding:
# measure the base, don't assume another PR landed).
#
# Kept separate from agmsg_only_one_install below so #659's own bare-
# `--update` candidate enumeration -- not written yet, #659 is still open
# against `main` and unmerged -- has something to consume instead of
# re-scanning ~/.agents/skills a second time, once the two share a base.
# Until #659 lands, this duplicates (rather than shares) that logic; this
# is the known, accepted overlap flagged in review.
agmsg_install_candidates() {
  local skills_dir d
  skills_dir="$(dirname "$AGENTS_BIN")/skills"
  [ -d "$skills_dir" ] || return 0
  for d in "$skills_dir"/*/; do
    [ -f "${d}.agmsg" ] || continue
    printf '%s\n' "${d%/}"
  done
}

# True iff no agmsg install OTHER THAN this one (SCRIPT_DIR) is among
# agmsg_install_candidates.
#
# What this buys: a legacy shim (agmsg's, but predating ownership tracking,
# #553) has no recorded owner to compare against -- but if this is
# PROVABLY the only agmsg install on the machine, nothing else could have
# written it, so claiming it needs no --cmd/--force to be safe. With two or
# more installs present, this returns false and the caller falls back to
# fail-closed, same as an unrecorded owner always has since #553.
#
# Counts "other than me" rather than a plain candidate-count check for
# exactly one, and treats myself as a candidate whether or not my own
# .agmsg marker is on disk yet (review finding): install.sh's fresh --cmd
# path checks/refreshes the shim BEFORE it touches this install's own
# marker, so during a fresh install this install's marker genuinely does
# not exist yet. A plain candidate count would then see only the FIRST
# install's marker, conclude "only one install exists", and let a second,
# distinctly different install silently claim a legacy shim without --force
# -- the very bug this file exists to prevent.
#
# agmsg_install_candidates lists skill-root directories (one level under
# ~/.agents/skills), but SCRIPT_DIR is the nested .../scripts/drivers/types/
# codex directory beneath one -- comparing SCRIPT_DIR itself against those
# entries would never match, so strip the fixed suffix install.sh always
# lays this script out under to recover my own skill root first.
#
# The implicit "I count as a candidate" exception is granted ONLY when that
# recovered self_root actually sits directly under ~/.agents/skills -- i.e.
# SCRIPT_DIR really has the shape install.sh lays this script out under.
# Without that check, running this script directly against some unrelated
# location (as several of this file's own tests do, standing in for "an
# install" without a real ~/.agents/skills tree at all) would trivially
# satisfy "zero others" the moment ~/.agents/skills is empty or absent --
# self can't be trusted as a real, soon-to-register install just because it
# also doesn't show up as an "other". In that fallback case this reverts to
# the plain, pre-self-aware question: is there exactly one REAL marked
# candidate on disk, full stop.
#
# awk (not `grep -v | wc -l`) because it always exits 0, so a count of zero
# others never trips this script's `set -o pipefail` the way a no-match
# grep would.
agmsg_only_one_install() {
  local skills_dir self_root
  skills_dir="$(dirname "$AGENTS_BIN")/skills"
  self_root="${SCRIPT_DIR%/scripts/drivers/types/codex}"
  if [ "$SCRIPT_DIR" != "$self_root" ] && [ "$(dirname "$self_root")" = "$skills_dir" ]; then
    local other_count
    other_count="$(agmsg_install_candidates | awk -v self="$self_root" '$0 != self {c++} END {print c + 0}')"
    [ "$other_count" -eq 0 ]
  else
    local count
    count="$(agmsg_install_candidates | wc -l | tr -d ' ')"
    [ "$count" -eq 1 ]
  fi
}

# True iff the shim's recorded owner (the %q-quoted codex-dir string
# shim_owner_script_dir returns) is NOT a live, runnable install: either no
# directory at that install's location exists at all (uninstalled), or one
# does but its own codex-shim.sh -- the file the shim actually execs into --
# is missing (installed but broken/partially removed). This is the #553
# recovery case: claiming a shim nothing can still dispatch through needs
# neither --force nor a live owner to steal it from.
#
# Deliberately does NOT go through agmsg_install_candidates (which requires
# each candidate's OWN .agmsg marker to be readable): that filtering, applied
# here, silently dropped a candidate whose root directory had simply become
# unreadable from the list entirely, before this function ever got a chance
# to compare it against owner -- falling through to "no candidate matched",
# i.e. "gone", for an install that was merely inaccessible right now, not
# actually uninstalled (review finding, reproduced with an install root
# chmod'd to 000). Scanning skills_dir's immediate children directly, by
# directory name, still only needs x on skills_dir itself (already checked
# below) to see that a same-named entry exists at all, independent of
# whether anything inside it -- the .agmsg marker included -- can be read.
#
# Every ambiguous read at any layer (skills_dir, the matched root, or its
# codex dir) fails CLOSED (not gone) rather than guessing in either
# direction; only a readable codex dir that is confirmed missing
# codex-shim.sh counts as positively gone.
#
# Never decodes/evals $1: every candidate's OWN codex dir is re-quoted with
# shell_quote and compared as a string against the given (already-quoted)
# owner, the same way install's self_owner check does -- so this needs no
# unquoting of untrusted content at all (see shim_owner_script_dir's own
# comment on why eval'ing that value is refused).
owner_install_is_gone() {
  local owner="$1" skills_dir d root cand_codex_dir
  [ -n "$owner" ] || return 1
  # Readable AND searchable, not just present: a skills dir that exists but
  # cannot be listed (permissions, a transient mount issue) is otherwise
  # indistinguishable from "genuinely no installs" -- the same ambiguity this
  # whole guard exists to refuse (review finding, reproduced with the
  # directory chmod'd to 000).
  skills_dir="$(dirname "$AGENTS_BIN")/skills"
  [ -d "$skills_dir" ] && [ -r "$skills_dir" ] && [ -x "$skills_dir" ] || return 1
  for d in "$skills_dir"/*/; do
    [ -d "$d" ] || continue  # an unmatched glob (empty dir) stays literal
    root="${d%/}"
    cand_codex_dir="$root/scripts/drivers/types/codex"
    [ "$(shell_quote "$cand_codex_dir")" = "$owner" ] || continue
    # Matched by directory NAME alone (stat via skills_dir's own x bit, no
    # read needed on $root itself) -- an install root that physically exists
    # but cannot currently be read into is "unknown", never "gone".
    [ -r "$root" ] && [ -x "$root" ] || return 1
    [ -r "$cand_codex_dir" ] && [ -x "$cand_codex_dir" ] || return 1
    [ -f "$cand_codex_dir/codex-shim.sh" ] && return 1
    return 0
  done
  # No directory entry matched at all: the owner install's location no
  # longer exists on this machine.
  return 0
}

# Prints the shell-QUOTED (%q) skill script dir baked into the currently-
# installed shim -- empty if there is none, the shim is not an agmsg shim, or
# it predates ownership tracking (#553; see below). This is the install that
# "owns" the shim: the one whose codex-shim.sh it execs into and whose
# storage/drivers every Codex launch through it will resolve.
#
# Reads a DEDICATED comment line (`# agmsg-shim-owner: <%q-quoted dir>`,
# written by `install` below) via plain string extraction -- never eval, and
# never the executable `export AGMSG_CODEX_SHIM_SCRIPT_DIR=...` line the shim
# itself needs at runtime. is_agmsg_shim matching only proves the marker
# STRING is present; it says nothing about the rest of the file's contents,
# which on a local, single-user path like this one could have been hand-
# edited after the fact. Evaling anything sourced from it -- as an earlier
# version of this function did -- turns a read-only `status` call into an
# arbitrary-code-execution path for whoever can write $TARGET (security
# review finding). Plain text extraction has no such path regardless of what
# the line contains.
#
# Quoted, not raw, on this side too (every caller compares/prints this value
# against another %q-quoted value, never an unquoted path) -- a path
# containing a literal newline would otherwise let its OWN content forge a
# second, fake comment line (security review, non-blocking but cheap to
# close). Neither side ever needs the literal path back, only equality and
# display, both of which a consistently-quoted value still gives correctly.
shim_owner_script_dir() {
  is_agmsg_shim || return 0
  sed -n 's/^# agmsg-shim-owner: //p' "$TARGET" 2>/dev/null | head -1
}

cmd="${1:-function}"
case "$cmd" in
  -h|--help)
    usage
    ;;
  function|print-function|shell-function)
    cat <<EOF
# agmsg Codex monitor: put this in your interactive shell profile.
codex() {
  $(shell_quote "$SCRIPT_DIR/codex-shim.sh") "\$@"
}
EOF
    ;;
  install)
    mkdir -p "$AGENTS_BIN"
    if [ -e "$TARGET" ] && ! is_agmsg_shim; then
      echo "codex-shim-install: refusing to overwrite existing $TARGET" >&2
      echo "codex-shim-install: move it aside or remove it first" >&2
      exit 1
    fi
    # The shim path is one file shared by every install on the machine (#553):
    # whichever install's `install` ran last wins, and every Codex launch
    # through the shim then dispatches into ITS drivers/storage — silently,
    # since nothing here previously recorded whose the existing one was.
    #
    # A shim that IS ours (is_agmsg_shim, checked above) but carries no
    # `# agmsg-shim-owner:` line at all is not evidence of "unowned" — it is
    # every shim this tool ever wrote before this check existed. Treating
    # "no owner recorded" as "safe to take" would silently repeat #553's own
    # bug for exactly the migration moment it matters most: the first time a
    # second-named install runs an installer that HAS this fix, against a
    # production shim that does not (review finding). Both a foreign-owned
    # and an owner-unknown shim fail closed here; only a shim already
    # recording THIS install's own SCRIPT_DIR skips the guard.
    self_owner="$(shell_quote "$SCRIPT_DIR")"
    owner="$(shim_owner_script_dir)"
    # An owner-unknown (legacy) shim is claimable WITHOUT --force when this is
    # provably the only agmsg install on the machine: nothing else could have
    # written it, so there is no one to take it from. This is what keeps the
    # ordinary, single-install upgrade path working -- most real machines,
    # migrating from a shim written before ownership tracking existed --
    # without reopening the multi-install theft this whole guard exists to
    # close (review finding: the two fixes above, each correct alone, combined
    # to block the routine case they were never meant to touch).
    legacy_but_sole_install=false
    [ -z "$owner" ] && agmsg_only_one_install && legacy_but_sole_install=true
    # A NAMED owner that is itself gone (uninstalled) or broken (installed,
    # but its own dispatch script is missing) is the other #553 recovery
    # case: there is no live install left to steal the shim from, so
    # claiming it needs no --force either.
    owner_is_gone=false
    [ -n "$owner" ] && [ "$owner" != "$self_owner" ] && owner_install_is_gone "$owner" && owner_is_gone=true
    if [ -e "$TARGET" ] && [ "$owner" != "$self_owner" ] && [ "${AGMSG_CODEX_SHIM_FORCE:-}" != "1" ] \
        && [ "$legacy_but_sole_install" != true ] && [ "$owner_is_gone" != true ]; then
      if [ -n "$owner" ]; then
        echo "codex-shim-install: $TARGET is owned by a different install:" >&2
        echo "  $owner" >&2
      else
        echo "codex-shim-install: $TARGET is an agmsg shim from before ownership tracking (#553)," >&2
        echo "codex-shim-install: so which install actually owns it cannot be named." >&2
      fi
      echo "codex-shim-install: refusing to repoint it at $SCRIPT_DIR" >&2
      echo "codex-shim-install: to claim it for THIS install instead, re-run with AGMSG_CODEX_SHIM_FORCE=1 --" >&2
      echo "codex-shim-install: every Codex launch that goes through the shim will then dispatch into $SCRIPT_DIR" >&2
      exit 1
    fi
    {
      echo "#!/usr/bin/env bash"
      echo "set -euo pipefail"
      echo ""
      echo "# Optional Codex entrypoint shim for agmsg monitor mode."
      echo "# Generated by agmsg. Dispatches to the installed skill script."
      # Comment, never executed: the ownership marker shim_owner_script_dir
      # reads with plain text extraction, not eval. %q-quoted (not the raw
      # path) so a path containing a literal newline can't forge a second,
      # fake comment line of its own -- every reader compares/prints this
      # quoted, never unquotes it back to a real path.
      echo "# agmsg-shim-owner: $self_owner"
      echo ""
      echo "export AGMSG_CODEX_SHIM_WRAPPER=1"
      echo "export AGMSG_CODEX_SHIM_SCRIPT_DIR=$(shell_quote "$SCRIPT_DIR")"
      echo "export AGMSG_CODEX_SHIM_TARGET=$(shell_quote "$TARGET")"
      echo "exec $(shell_quote "$SCRIPT_DIR/codex-shim.sh") \"\$@\""
    } > "$TARGET"
    chmod +x "$TARGET"
    if [ "${AGMSG_CODEX_SHIM_INSTALL_QUIET:-}" != "1" ]; then
      echo "installed: $TARGET"
      case ":$PATH:" in
        *":$AGENTS_BIN:"*) ;;
        *)
          echo "note: this optional global shim needs $AGENTS_BIN before the real Codex binary on PATH"
          ;;
      esac
    fi
    ;;
  remove|uninstall)
    if is_agmsg_shim; then
      rm -f "$TARGET"
      echo "removed: $TARGET"
    elif [ -e "$TARGET" ]; then
      echo "codex-shim-install: $TARGET exists but is not the agmsg shim; leaving it untouched" >&2
      exit 1
    else
      echo "not installed: $TARGET"
    fi
    ;;
  status)
    if is_agmsg_shim; then
      echo "installed: $TARGET"
      # A second, separate line, not appended to the first. The "installed:"
      # prefix a caller matches on is unchanged either way, but a caller
      # piping this straight into `grep -q` (rather than capturing it first)
      # can still break under `pipefail` once there is a second line at all —
      # see install.sh's own callers for why, and capture before grep there.
      owner="$(shim_owner_script_dir)"
      if [ "$owner" = "$(shell_quote "$SCRIPT_DIR")" ]; then
        echo "owner: this install ($SCRIPT_DIR)"
      elif [ -n "$owner" ]; then
        echo "owner: a different install ($owner)"
      else
        echo "owner: unknown (predates ownership tracking, #553)"
      fi
    else
      echo "not installed: $TARGET"
    fi
    ;;
  sync)
    # What decides whether the PATH shim is wanted: agmsgd is turned on for this
    # install AND no Codex project chose monitor/both (those still enter the
    # bridge through the shim). Windows keeps the shim: on an elevated shell the
    # shim is what adds --no-daemon to a plain launch.
    skill_root="${SCRIPT_DIR%/scripts/drivers/types/codex}"
    retired_marker="$skill_root/run/codex-shim-retired"
    case "$(uname -s 2>/dev/null)" in
      MINGW*|MSYS*|CYGWIN*) echo "kept: $TARGET (Windows keeps the Codex shim)"; exit 0 ;;
    esac
    if [ "$skill_root" = "$SCRIPT_DIR" ]; then
      echo "kept: $TARGET (this is not a standard install layout)"; exit 0
    fi
    agmsgd_on=false
    if [ -f "$skill_root/run/install.db" ] && command -v sqlite3 >/dev/null 2>&1; then
      # shellcheck disable=SC1091
      . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../../lib/sqlite-output.sh"
      if intent="$(agmsg_sqlite_capture_ro -cmd '.timeout 100' "$skill_root/run/install.db" 'SELECT desired FROM daemon_intent;')"; then
        [ "$intent" = on ] && agmsgd_on=true
      else
        # A failed read is never taken as "off": removing the shim on a guess
        # would cut Codex off from the bridge while agmsgd might really be on.
        echo "agmsg: could not tell whether agmsgd is turned on (${AGMSG_SQLITE_RO_ERR:-install.db did not answer}); keeping the Codex shim as it is" >&2
        echo "kept: $TARGET (could not read agmsgd's state)"; exit 0
      fi
    fi
    needs_bridge=false
    if [ -r "$skill_root/run/delivery-choice" ]; then
      while IFS=$'\t' read -r c_type c_project c_value || [ -n "${c_type:-}" ]; do
        if [ "$c_type" = codex ]; then
          case "$c_value" in monitor|both) needs_bridge=true ;; esac
        fi
      done < "$skill_root/run/delivery-choice"
    fi
    if [ "$agmsgd_on" = true ] && [ "$needs_bridge" = false ]; then
      if ! is_agmsg_shim; then
        if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then echo "kept: $TARGET (not an agmsg shim)"; else echo "not installed: $TARGET"; fi
        exit 0
      fi
      owner="$(shim_owner_script_dir)"
      self_owner="$(shell_quote "$SCRIPT_DIR")"
      if [ "$owner" = "$self_owner" ] || { [ -z "$owner" ] && agmsg_only_one_install; }; then
        mkdir -p "$skill_root/run" 2>/dev/null || { echo "kept: $TARGET (could not record it for restoring)"; exit 0; }
        printf '%s\n' "$self_owner" > "$retired_marker" || { echo "kept: $TARGET (could not record it for restoring)"; exit 0; }
        rm -f "$TARGET"
        echo "removed: $TARGET (agmsgd delivers Codex notices; Codex runs as the plain binary. 'agmsg daemon disable' puts the shim back)"
      else
        echo "kept: $TARGET (owned by a different install)"
      fi
    else
      # Put back a shim this script removed, once it is wanted again. Only the
      # shim this install removed (the marker), and only into an empty place.
      if [ -f "$retired_marker" ]; then
        if [ -e "$TARGET" ] || [ -L "$TARGET" ]; then
          rm -f "$retired_marker"
          echo "kept: $TARGET (already present)"
        elif AGMSG_CODEX_SHIM_INSTALL_QUIET=1 "$0" install >/dev/null 2>&1; then
          rm -f "$retired_marker"
          echo "installed: $TARGET (restored: the Codex monitor needs it again)"
        else
          echo "codex-shim-install: could not restore $TARGET; run: $SCRIPT_DIR/codex-shim-install.sh install" >&2
          exit 1
        fi
      else
        echo "unchanged: $TARGET"
      fi
    fi
    ;;
  *)
    usage >&2
    exit 1
    ;;
esac
