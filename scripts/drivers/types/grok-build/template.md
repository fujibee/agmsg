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
On the Grok Bot host (`where.sh` says `terminal=grokbot`): the member name is the agent's own name (`grokbot`) and delivery stays `off`; `host-setup.sh` in step 5 prints the routine to register.

Grok Build on another always-on host: wake through agmsgd, whose grok channel delivers into the session (`agmsg delivery agmsgd --type grok-build --project "$(pwd)"`, no question to the user). Keep-alive: `agmsg daemon enable` picks the way (an existing unit, then a system unit when root with systemd, then the user manager, then a printed scheduler line). Delivery stays as the type allows; do not ask.
<!-- /agmsg:slot always-on -->

In agmsgd mode, notices are deferred from tool start until Stop finishes checking
the inbox, for at most 240 seconds per hold period. Interrupted turns may wait
until that deadline. Reapply `agmsg delivery agmsgd --type grok-build --project "$(pwd)"` after upgrading to register the new hooks, then restart running Grok
sessions so they load them.
