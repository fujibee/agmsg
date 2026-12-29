# Read the existing engine stamp only when one exists. No server call.
agmsg_read_before_send() { # <team> <text|json> [expected running pid]
  local root="${AGMSG_SYNC_CONNECTION_DIR:-${SKILL_DIR:-}}" scripts_dir="${SCRIPT_DIR:-}"
  [ -n "$root" ] && [ -n "$scripts_dir" ] || return 0
  local stamp="$root/run/remote-sync.$1.cycles.json" line="" has_progress=0
  [ -f "$stamp" ] || return 0
  # The engine writes compact JSON. This builtin-only presence check is merely
  # a cheap gate: the reader below still validates the complete fact and owner.
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in *\"read_before_send\"*) has_progress=1; break ;; esac
  done < "$stamp"
  [ "$has_progress" -eq 1 ] || return 0
  # shellcheck source=scripts/lib/node.sh
  . "$scripts_dir/lib/node.sh"
  "$(agmsg_resolve_node)" "$scripts_dir/internal/read-before-send.mjs" "$root" "$@" 2>/dev/null || true
}
