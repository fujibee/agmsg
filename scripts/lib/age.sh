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
