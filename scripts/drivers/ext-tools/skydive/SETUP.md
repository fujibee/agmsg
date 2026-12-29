# Skydive ext-tool setup

Read this when `join <team> <name> ext-tool --tool skydive` stops because no
member config exists yet. This is a guide for YOU (the seat LLM) to follow
while talking to the user, one numbered step at a time. `setup` itself asks
nothing: you run it, read its JSON, and decide what to say next.

**Do not hardcode any path in this file, including `~/.agents/skills/agmsg`.**
An install named anything other than `agmsg` puts everything under that other
name instead. You are reading this file from a real path already
(`<skill-root>/scripts/drivers/ext-tools/skydive/SETUP.md`), so derive
`<skill-root>` from it. `ext-tool.sh` (under `<skill-root>/scripts/`) resolves
and passes the member config path itself; you never compute or type it.

## What to tell the person first

- Skydive is OpenAI's desktop agent app (macOS 26 or newer). This member is not
  an OpenAI product and is not endorsed by OpenAI. It drives Skydive's window
  through macOS Accessibility and reads Skydive's local task record, so a
  Skydive update can break it.
- **It can control the whole desktop as the person, outside the sending
  agent's own sandbox and permission checks.** Anything an agent asks it to do
  counts as the person's own action.
- A task uses the account's Skydive allowance. Answers are what the model
  says; important ones should be checked at the source.
- The permissions belong to the **app that hosts the sending agent** (for
  example Terminal, or an agent's desktop app). If agents send from two apps,
  each app needs them. Run the checks below from the app that will really send.

There is nothing to install.

## Steps

1. **Skydive is open and signed in.** Ask the person to open Skydive in the
   ChatGPT desktop app and keep the Mac unlocked. Then:
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive check app
   ```
   `{"ok":true,...}` means macOS 26+, Skydive installed and running exactly
   once, one active profile, and a task store in the format this adapter knows.
2. **Allow Accessibility and Automation.** Run:
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive check accessibility
   ```
   It names `host_app`, the app macOS attributes the permissions to, and brings
   up the one-time prompt "<host_app> wants to control System Events" here
   rather than in the middle of a task. Tell the person to allow it, and to
   switch on that app under System Settings, Privacy and Security,
   Accessibility. Run the check again until `"ok":true`. Do not change system
   settings yourself.
3. **Save the member config** (only works after steps 1 and 2 pass):
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive save
   ```
4. **One real, harmless task.** Tell the person first: it takes the mouse and
   Skydive's window for a moment and uses a little Skydive allowance. Only after
   a clear yes:
   ```
   bash <skill-root>/scripts/ext-tool.sh setup <team> <name> skydive test
   ```
   It sends "Reply with exactly the word ready" through the same path real
   messages use and shows the answer. Then show the person USAGE.md
   (`ext-tool.sh usage <team> <name>`).

## Common failures, and what actually fixes them

| what `setup` or a reply says | what it means | fix |
|---|---|---|
| `ssh_session` / `no_host_app` | this agent runs under ssh (plain ssh, a remote tmux or herdr) or a service, with no desktop app above it, so the permission cannot be held there | run the agent from an app on the Mac itself (for example Terminal) and check again; Skydive cannot be driven from this session |
| `accessibility_denied` | the host app is not allowed under Accessibility | System Settings, Privacy and Security, Accessibility: switch on `host_app`, then check again |
| `automation_denied` | the host app may not control System Events | allow the "wants to control System Events" prompt, or System Settings, Privacy and Security, Automation; then check again |
| Skydive must be running exactly once | closed, or two copies | open it once in the ChatGPT desktop app |
| not the version this adapter knows | a Skydive update changed its task store | stop and say so; nothing was sent; the adapter has to be updated |
| `Skydive needs macOS 26` | Skydive itself needs it | nothing to fix here |
| `not submitted ... draft` | someone left text in Skydive's input box; it is never touched | the person clears it |
| `not submitted ... input box was not found` | Skydive's control screen is not showing | open Skydive's control screen, send again |
| `may not have been submitted` | Return was posted but the text stayed in the box | the person clears the box; the message is not resent |
