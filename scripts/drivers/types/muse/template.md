<!-- Muse overlay. -->
<!-- agmsg:slot delivery -->
<!-- agmsg:render-overlay __AGENT_TYPE__ -->
  5. Muse has no agmsg delivery hook, so the delivery mode stays `off`. New mail reaches you through the host's inbox hook when one is installed; otherwise check `__CMD_PREFIX____SKILL_NAME__` manually.
<!-- /agmsg:slot delivery -->
<!-- agmsg:slot execute-extra -->
muse is not spawnable: Muse runs in its own hosted VM and agmsg cannot start a session in it, so `spawn` is refused.
<!-- /agmsg:slot execute-extra -->
<!-- agmsg:slot mode -->
If argument is "mode", run `delivery.sh status __AGENT_TYPE__ "$(pwd)"`.
Only `off` is supported for Muse; reject `monitor`, `turn`, and `both`.
<!-- /agmsg:slot mode -->

<!-- agmsg:slot always-on -->
Muse: join as type `muse` (`join.sh <team> <member> muse "$(pwd)"`). Wake: install the runtime hook with `scripts/muse-hook.sh install` (no `--surface` or `--to`; the default is the main surface, and never show the user a chat id) as the muse terminal README (`scripts/drivers/terminals/muse/README.md`) says; only a member of type `muse` is woken by it. Keep-alive: the Muse VM has no scheduler of its own, so `agmsg daemon enable` ends by printing the one scheduler line for the host; give it to the host scheduler if there is one, and otherwise `agmsg daemon start` runs at the start of each session.
<!-- /agmsg:slot always-on -->
