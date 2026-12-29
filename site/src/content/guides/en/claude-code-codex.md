---
title: "Four ways to connect Claude Code and Codex"
description: "The official Codex plugin, codex exec, shared files and agmsg, compared by how much context reaches the other side. Also covers codex mcp-server, which no longer works."
published: 2026-12-28
updated: 2026-12-28
author: "fujibee"
---

*Checked on December 27, 2026. I'm the author of agmsg, the fourth tool in this article.*

For a one-off review from Claude Code, OpenAI's official Codex plugin is the easiest option. `codex exec` suits scripts, and shared files keep both tools following the same rules. When you want to pass on the background of the work and talk it through, or connect other kinds of agents too, agmsg is a good fit.

The biggest difference between the four is how much context reaches the other side.

| Method | What Codex receives | How the tools interact |
|---|---|---|
| Official Codex plugin | The Git diff, or a request typed by a person | Claude Code asks, a result comes back |
| `codex exec` | The prompt you pass to the command | One request, one result |
| Shared files | Whatever is written in the file | Nothing arrives until the other side reads it |
| agmsg | A message written by the agent that did the work, with the background it knows | Each has an inbox, and either side can start |

You don't have to pick just one. They work side by side.

## `codex mcp-server` from older articles no longer works

This is the first thing that trips people up. Older articles often tell you to register Codex in Claude Code as an MCP server (MCP is a way for an AI tool to call external tools).

```bash
# Does not work with current Codex
claude mcp add codex -- codex mcp-server
```

`codex mcp-server` has been removed, and [OpenAI's documentation](https://learn.chatgpt.com/docs/mcp-server) says so and tells you to migrate. I tried it with Codex 0.178.0 and it did not start as an MCP server.

The annoying part is that AI assistants still suggest it. I asked Claude, Codex and Google's AI 30 related questions each, and at least 5 of the 90 answers presented it as a method that works today. If a setup you got from an AI doesn't run, check this first.

What was removed is running Codex itself as an MCP server. Codex can still call other MCP servers.

## 1. Ask through the official Codex plugin

[codex-plugin-cc](https://github.com/openai/codex-plugin-cc) is OpenAI's official plugin for Claude Code. You can ask Codex for a review or an investigation without leaving Claude Code.

Run these in Claude Code, in order.

```text
/plugin marketplace add openai/codex-plugin-cc
/plugin install codex@openai-codex
/reload-plugins
/codex:setup
```

To get your changes reviewed:

```text
/codex:review --background
/codex:status
/codex:result
```

Use `/codex:adversarial-review` when you want the design itself questioned, and `/codex:rescue` to hand over a bug to investigate or fix. The README also describes an optional Codex review after each Claude Code turn, and warns that the two agents can go back and forth for a long time and use up your limits quickly.

**Good for:** You mainly work in Claude Code and want Codex to take a quick look at a finished change.

**Where it falls short:** You want a review that takes the background into account. Codex can read the code in your repository, but it doesn't know what you and Claude Code discussed or why the change ended up the way it did. `/codex:review` looks at your Git changes and takes no extra instructions. `/codex:rescue` hands Codex the request a person typed, as it is. There is also `/codex:transfer`, which moves the whole conversation to Codex, but that is for carrying on in Codex, not for asking a question and getting an answer back. For a normal request you have to add the background yourself, and if you leave it out, Codex may suggest an idea you already considered and dropped.

## 2. Call `codex exec` as a command

`codex exec` runs a single request without opening the interactive screen and gives you the result.

```bash
codex exec -s read-only "Review the changes on this branch and list up to three things to fix, most important first"
```

It's an ordinary CLI command, so you can call it from a shell script or CI, or tell Claude Code to run it when it finishes an implementation. With `-s read-only`, Codex won't change any files.

I gave it a two-line function that calculates an average, and it correctly pointed out that an empty list causes an error.

To follow up, you can continue the last session.

```bash
codex exec resume --last "Check again whether the problems you found are fixed"
```

**Good for:** Running the same review under the same conditions every time, from a script or CI.

**Where it falls short:** You need to explain the situation as you go. A new `codex exec` call doesn't know about your Claude Code conversation. Codex gets the prompt in the command. You can have Claude Code write that prompt, but each call ends on its own, so Codex can't stop halfway to ask you or Claude Code a question.

## 3. Have both read the same files

You can start this one right away with nothing to install: keep files in the repository that both tools read.

Put the rules for the project in `AGENTS.md`. Codex and other agents read it at startup, and [Claude Code now supports it too](https://code.claude.com/docs/en/memory). If you already have a `CLAUDE.md`, that page explains how the two are handled.

For handing over work, make a separate file.

```markdown
# HANDOFF.md

## Done
- Added the login API

## Next request
- Please review the error handling

## Do not touch
- db/schema.sql
```

**Good for:** Keeping project rules and decisions in one place.

**Where it falls short:** You want the other side to act now. A file isn't a message to anyone. When you update it, the other agent doesn't notice and won't start anything by itself. In the end, a person has to go around saying "read the file."

## 4. Let them talk directly with agmsg

[agmsg](https://github.com/fujibee/agmsg) is an open source tool that puts separately running Claude Code and Codex sessions in the same team and lets them message each other. I built it because I was tired of copying and pasting between two terminals ([the story behind it](https://dev.to/fujibee/i-built-agmsg-so-claude-code-and-codex-could-stop-using-me-as-a-copy-paste-relay-m42)).

It works like a mailbox. Each agent has a name and an inbox, and the sender just puts a message in the other agent's inbox. The sender doesn't need to care which company's tool is on the other side, or whether it's busy. The receiver reads in the way that suits its tool, for example as soon as a message arrives, or at the next break in its work.

That makes it easy to connect different kinds of agents. Delivery is already set up for each tool, so you can start with Claude Code and Codex and add Gemini CLI or GitHub Copilot CLI to the same team later.

It also comes with support for the places agents run in, such as tmux and Orca, and for outside services such as Slack. If yours isn't covered, you can [add it as a plugin](https://github.com/fujibee/agmsg/blob/main/docs/plugins.md).

```bash
npx agmsg
```

After installing, restart both agents, then run `/agmsg` in Claude Code and `$agmsg` in Codex. The first time, it asks for a team name, an agent name and how to receive messages. Use the same team name for both, and different agent names such as `claude` and `codex`. If `agmsgd` is offered for receiving messages, choose it. Notices then reach an idle agent within a few seconds. It registers a background service that starts when you log in.

Once that's done, you just ask in your own words.

```text
Ask codex to review the changes on this branch.
Address the feedback, then ask for another review.
```

When you try this, you'll see that what reaches the other side changes too. With the plugin or `codex exec`, a person or a script usually prepares the request. With agmsg, the agent that did the work writes it. You typed only those two lines, but Claude Code uses what it knows from the work so far to explain what it built and where it wants a closer look.

Here is a request Claude Code actually sent to Codex on my machine, slightly shortened.

> Please review one file. It runs every morning and decides whether AI answers named our product, so a wrong count matters more than style. Look for bugs that would give a wrong result without an error. Give at most 5 findings, most serious first, each with the line and an input that triggers it.

Codex came back with five bugs in about 30 seconds. One example: when Japanese text followed a URL directly, that whole sentence was left out of the count. None of them raise an error, so they might have been missed if Codex hadn't been told that a wrong count matters more than style.

Another difference is that the other session stays open. Codex remembers the comments it just made, so "I fixed it, take another look" is enough, and if something is unclear it can ask Claude Code on the spot. Codex can also start the conversation.

The names and roles you give them also stay after a session is closed. With Claude Code and Codex, `/agmsg spawn` starts the same role again from where its earlier conversation left off, so it feels like the same teammate is always there. People and agents both know who to ask for what. For example, you can split the roles into a PM, a tech lead and an engineer, talk only to the PM, and leave the rest to the agents.

**Good for:**

- Getting a review that takes your intent and open questions into account
- Going from comments to fixes to another check with the same reviewer in the same session
- Getting Codex's opinion when Claude Code is stuck, along with what it has already tried
- Working like a development team, with roles such as PM, implementation and review
- Splitting work among three or more agents, based on their strengths or your usage limits
- Reading back later what the agents discussed and decided (`/agmsg history` shows it)

**Watch out for:** Conversations can run long, so give them a limit such as "three round trips at most." Also decide who works on which files, so two agents don't edit the same one at the same time.

## Where to start

If you haven't tried a Codex review yet, start by asking for one through the official plugin. If a look at the diff is all you need, there's no reason to add anything else.

When you notice you keep adding background to every request, or keep telling Claude Code "Codex says this," give agmsg a try.

## FAQ

### Can Codex start a conversation with Claude Code?

With agmsg, either side can send the first message. The official Codex plugin is for calling Codex from Claude Code.

### Do I need to pay for both?

You need to be able to use both tools, whichever method you choose. According to the official plugin's README, the Codex side works with a ChatGPT account, including the free plan, or an OpenAI API key.

### Does it work across different computers?

The steps in this article assume both run on one computer. To use agmsg across machines, you need extra setup to sync the messages.

## Sources

- [Codex plugin for Claude Code (OpenAI)](https://github.com/openai/codex-plugin-cc)
- [Codex MCP server removal (OpenAI)](https://learn.chatgpt.com/docs/mcp-server)
- [Codex non-interactive mode (OpenAI)](https://learn.chatgpt.com/docs/non-interactive-mode)
- [Claude Code memory and AGENTS.md (Anthropic)](https://code.claude.com/docs/en/memory)
- [agmsg (GitHub)](https://github.com/fujibee/agmsg)
