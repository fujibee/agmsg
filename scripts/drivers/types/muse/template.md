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
Muse: join as type `muse` (`join.sh <team> <member> muse "$(pwd)"`). Wake: install the runtime hook with `scripts/muse-hook.sh install` (no `--surface` or `--to`; the default is the main surface, and never show the user a chat id) as the muse terminal README (`scripts/drivers/terminals/muse/README.md`) says; only a member of type `muse` is woken by it. Keep-alive: run `~/.agents/skills/__SKILL_NAME__/scripts/agmsg daemon enable` from your own shell (it has the proxy environment agmsgd needs, which `daemon start` records). On Muse it starts agmsgd as the user from `$HOME`, never as a system unit (a VM recycle wipes `/etc`); the runtime hook then runs `agmsg daemon start` itself every 5 minutes while agmsgd is turned on, which brings it back after a recycle. Say plainly if `agmsg daemon status` reports it down.
<!-- /agmsg:slot always-on -->
