# Skydive ext-tool setup

Read this when `join <team> <name> ext-tool --tool skydive` stops because no
member config exists yet. This is a guide for YOU (the seat LLM) to follow
while talking to the user. `setup` itself talks to no one: you run it, read its
JSON, and decide what to say next. Derive `<skill-root>` from the real path of
this file (`<skill-root>/scripts/drivers/ext-tools/skydive/SETUP.md`) and never
type the member config path yourself: `ext-tool.sh` resolves it.

## What to tell the user first

- The `skydive` command line tool is a **separate, unofficial project**
  (Wangnov/skydive-cli). It is not made or endorsed by OpenAI, and a Skydive
  update can break it.
- Skydive can see and control the whole desktop, and a task uses the account's
  Skydive allowance. Keep sensitive windows closed while it works.
- Answers are what the model says. Anything important should be checked at the
  source.

## Steps

1. **Check the CLI.**
   ```
   bash <skill-root>/scripts/drivers/ext-tools/skydive/setup check cli
   ```
   - `{"ok":true,...}`: continue.
   - `"error":"skydive CLI not found on PATH"`: ask the user whether to install
     version `install_version` (shown in the JSON, currently 0.3.1) of
     Wangnov/skydive-cli. Only after a clear yes, install exactly that version
     from the project's release archive (its INSTALL.md), CLI only: choose
     host `none` so the installer does not also add a Skydive skill to an agent
     host, which would give that agent a direct route to Skydive that skips
     `allowed_senders`. Do not use the npm or uv packages: they may start the
     real program as a second process that this adapter's time limit cannot
     stop. Then run the check again. The adapter never installs anything itself.
   - `"error":"skydive CLI version is X ..."`: this adapter is written for the
     pinned version only. Offer to install the pinned one, the same way; do not
     use another version.
2. **Accessibility.** Ask the user to allow Accessibility for the terminal or
   agent app that runs agmsg (System Settings, Privacy and Security,
   Accessibility), to open Skydive in the ChatGPT desktop app, and to leave the
   Mac unlocked. This is the user's step; do not change system settings.
3. **Save the member config.** The first sender is the member who is running
   this setup (you, as the seat the user talks to). Add more only when the user
   names them.
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive save <your-member-name> [more-members...]
   ```
4. **Check Skydive is readable** (this submits no task):
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive test
   ```
   `"ok":true` means Skydive is open, idle, and its task store is readable.
   If `ok` is false: `state` `closed` or `accessibility` false means open
   Skydive or allow Accessibility; `result_store` false means the CLI cannot
   read Skydive's task store (an app update may have changed it; stop and say
   so); `draft` true means someone left text in Skydive's input box, which this
   adapter never touches.

Then show the user USAGE.md (`ext-tool.sh usage <team> <name>`). Do not send a
real task to try it unless the user asks you to.
