# Read the existing engine stamp only when one exists. No server call.
agmsg_read_before_send() { # <team> <text|json> [expected running pid]
  local root="${AGMSG_SYNC_CONNECTION_DIR:-${SKILL_DIR:-}}" scripts_dir="${SCRIPT_DIR:-}"
  [ -n "$root" ] && [ -n "$scripts_dir" ] || return 0
  [ -f "$root/run/remote-sync.$1.cycles.json" ] || return 0
  # shellcheck source=scripts/lib/node.sh
  . "$scripts_dir/lib/node.sh"
  "$(agmsg_resolve_node)" "$scripts_dir/internal/read-before-send.mjs" "$root" "$@" 2>/dev/null || true
}
