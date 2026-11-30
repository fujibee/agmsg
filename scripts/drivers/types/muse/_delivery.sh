#!/usr/bin/env bash
# muse delivery plug — no agmsg-side hook; the host wakes it.
#
# Muse has no agmsg automatic delivery hook: there is no SessionStart / Stop
# equivalent to write, so the only valid mode is `off` (enforced by
# delivery_modes=off in the manifest, which the central gate in delivery.sh
# checks). These overrides keep apply / status / teardown from touching a hook
# file or another agent type's watchers. Sourced into delivery.sh's context.

# Nothing to write — manual-only, so no hooks_file is resolved or created.
agmsg_delivery_apply() { :; }

# No hook file to read; the mode is always off.
agmsg_delivery_status() { echo "mode: off"; }

# No watcher or bridge of our own. Do NOT fall through to the default teardown
# (which stops this project's watch.sh) — another agent type may hold a live
# watcher on the same project, and a muse `set off` must not disturb it.
agmsg_delivery_on_disable() {
  echo "Muse has no agmsg delivery hook; the host's inbox hook (if installed) wakes it for new mail, otherwise check the inbox manually."
}
