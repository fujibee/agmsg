<!-- Grok Build overlay. -->
<!-- agmsg:slot delivery -->
<!-- agmsg:render-overlay __AGENT_TYPE__ -->
  5. **REQUIRED — Do NOT skip this step.** Choose `turn`, `monitor`, or `off` delivery (empty input means `turn`), then run `delivery.sh set <mode> __AGENT_TYPE__ "$(pwd)"`.
<!-- /agmsg:slot delivery -->
<!-- agmsg:slot execute-extra -->
Grok Build has no SessionStart monitor handshake; monitor delivery attaches when the agent loads its rule. Turn delivery remains the fallback.

Check `delivery.sh status __AGENT_TYPE__ "$(pwd)"`'s first line before starting or re-arming the `monitor` tool. `mode: agmsgd` means agmsgd's own grok-queue channel already delivers to this seat directly — do not call the `monitor` tool at all, including after a "monitors were killed" resume reminder or once the prior watch hits its runtime cap; a watch started for a seat in this mode reports it is stopping and exits right away on its own. Only `mode: turn`/`mode: monitor`/`mode: off` calls for the behavior above.
<!-- /agmsg:slot execute-extra -->
<!-- agmsg:slot mode -->
If argument is "mode", run `delivery.sh status __AGENT_TYPE__ "$(pwd)"`.
For `mode turn|monitor|off`, run `delivery.sh set <mode> __AGENT_TYPE__ "$(pwd)"`; reject `both`.
<!-- /agmsg:slot mode -->

<!-- agmsg:slot always-on -->
On the Grok Bot host (`where.sh` says `terminal=grokbot`): the member name is the agent's own name (`grokbot`) and delivery stays `off` (nothing can push into a Grok Bot session), so the wake and the keep-alive are one routine that you register yourself with whatever scheduler this host offers, every 5 minutes, one entry per team: `~/.agents/skills/agmsg/scripts/agmsg daemon start` first (agmsgd has no service manager here and comes back only through this), then `~/.agents/skills/agmsg/scripts/unread-count.sh <team> <member>`, and `~/.agents/skills/agmsg/scripts/inbox.sh <team> <member>` only when you will answer in the same run. Run the routine with your shell every time; never turn it into a saved script, because a saved script can read a message but cannot answer it. Each run checks first with `unread-count.sh <team> <member>` (it marks nothing read) and runs `inbox.sh` only in a run that will answer in the same run, so a run that cannot reply leaves the message unread for the next one. Register it as part of the first start, check once that it is listed (and ran if the host shows runs), and say plainly in one sentence if the host offers no way to register it: then messages are read only when the user opens a session. When you join another team later, add its line to the same routine. No delivery choice is put to the user there.

Grok Build on another always-on host: wake through agmsgd, whose grok channel delivers into the session (`agmsg delivery agmsgd --type grok-build --project "$(pwd)"`, no question to the user). Keep-alive: `agmsg daemon enable` picks the way (an existing unit, then a system unit when root with systemd, then the user manager, then a printed scheduler line). Delivery stays as the type allows; do not ask.
<!-- /agmsg:slot always-on -->
