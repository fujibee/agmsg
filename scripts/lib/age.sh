#!/usr/bin/env bash
# age-keygen with or without the program. When age-keygen is on PATH it is used exactly as before;
# when it is not, the vendored age does the same job (scripts/internal/age-tool.mjs). Source after
# lib/node.sh, with SCRIPT_DIR set. AGMSG_AGE_IMPL=js forces the vendored one (tests).
[ -n "${_AGMSG_AGE_SH:-}" ] && return 0
_AGMSG_AGE_SH=1

agmsg_age_keygen() {
  local node
  if [ "${AGMSG_AGE_IMPL:-}" != js ] && command -v age-keygen >/dev/null 2>&1; then
    command age-keygen "$@"
    return
  fi
  node="$(agmsg_resolve_node)" || {
    echo "agmsg: node was not found, and it is needed to make or read an age key here" >&2
    return 1
  }
  "$node" "${SCRIPT_DIR:?SCRIPT_DIR is not set}/internal/age-tool.mjs" keygen "$@"
}

# agmsg_age_new_identity <file> — make a NEW key. The teams' key format is the classic one (a public
# key of age1 and 58 more characters), and age-keygen 1.4.0 and later make a post-quantum key unless
# told otherwise. So a new key comes from the vendored age whenever node is there, whatever program is
# on PATH; only without it the program is used, asked for the classic kind when it knows the choice.
# The result is checked here: a key of another kind is removed and never reaches a team's configuration.
# A failure is stated on stderr and leaves no file; a file that was there before is never touched.
agmsg_age_new_identity() {
  local file="$1" node recipient rc=0
  if [ -e "$file" ] || [ -L "$file" ]; then
    echo "refusing to overwrite $file" >&2
    return 1
  fi
  # A node named by the caller counts as there: when it is wrong, that is said and not worked around.
  if [ "${AGMSG_AGE_IMPL:-}" != binary ] && { [ -n "${AGMSG_NODE:-}${AGMSG_CODEX_NODE:-}" ] || agmsg_node_usable; }; then
    node="$(agmsg_resolve_node)"
    "$node" "${SCRIPT_DIR:?SCRIPT_DIR is not set}/internal/age-tool.mjs" keygen -o "$file" || rc=$?
  elif [ "${AGMSG_AGE_IMPL:-}" = js ] || ! command -v age-keygen >/dev/null 2>&1; then
    echo "node was not found, and it is needed to make an age key here" >&2
    return 1
  else
    case "$(command age-keygen --help 2>&1)" in
      *-pq*) command age-keygen -pq=false -o "$file" || rc=$? ;;
      *) command age-keygen -o "$file" || rc=$? ;;
    esac
  fi
  if [ "$rc" -ne 0 ]; then
    rm -f "$file"
    return 1
  fi
  recipient="$(sed -n 's/^# public key: //p' "$file")"
  if [[ ! "$recipient" =~ ^age1[0-9a-z]{58}$ ]]; then
    rm -f "$file"
    echo "the new key is not of the kind agmsg uses (its public key begins with ${recipient:0:8}), so it was not kept" >&2
    return 1
  fi
}
