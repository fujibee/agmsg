---
title: "How to give Skydive a task from Claude Code or Codex"
description: "Two ways to hand a screen task to OpenAI's Skydive from Claude Code or Codex: paste it yourself, or let the agent ask directly with an agmsg plugin. Also explains agmsg ext-tools and plugins, and how they differ from MCP servers."
published: 2026-12-31
updated: 2026-12-31
author: "fujibee"
---

*Checked on December 30, 2026, on macOS 26 with agmsg 1.10 and Skydive in English. I'm the author of agmsg, the tool in this article, and of its Skydive plugin.*

Ask Claude Code to help with some setup, and you'll sometimes get "open this page, then click that button" back. The clicking is still your job.

Skydive is an agent from OpenAI that does that clicking for you. If Claude Code could ask Skydive directly, you wouldn't have to be the go-between.

Here are the two ways I use.

| Method | How the task gets there | Good for |
|---|---|---|
| 1. Paste it yourself | Claude Code writes the steps, you paste them into Skydive | A job you do once |
| 2. The agmsg plugin | Claude Code sends the task to Skydive itself | Jobs where you fix and re-check a few times |

Not sure? Start with the first one. There's nothing to install.

The plugin in the second one is unofficial, experimental and Mac only. I looked through OpenAI's help page and launch post and haven't found an official way for other programs to send Skydive a task yet.

There are other unofficial tools too. [skydive-cli](https://github.com/Wangnov/skydive-cli) does it from the command line, and [skydive-mcp](https://github.com/pratedz/skydive-mcp) and [skydive-tandem](https://github.com/junhyeongkim2/skydive-tandem) work as MCP servers. I haven't tried them, so see their pages for how they work.

## The tip that matters most: say when to stop

Skydive looks at the screen and keeps going by itself. So tell it up front where you don't want it to go.

When I had it set up sign-in for AWS, the steps said "stop if a screen looks different". Skydive reached a screen where going ahead would have cost money. It stopped there, changed nothing and told me.

I've also gotten this wrong. Once I didn't say which account to use, and it did the work in a different one.

Put these three things in every task:

- Which account to use
- What "done" looks like
- When to stop and ask you

## 1. Have Claude Code write the steps, then paste them yourself

First, ask Claude Code for steps that include those three things.

```text
Write a task I can paste into Skydive: check in Google Search Console whether
Google has indexed this site's home page.
Include which account to use, what counts as done, and when to stop and ask me.
```

Paste the result into Skydive's input box. If it stops partway, tell Claude Code what's on the screen and ask what to do next.

**One caution:** Every time it stops, you're the one passing messages along. If that keeps happening, the second method is easier.

## 2. Let Claude Code ask Skydive directly with the agmsg plugin

[agmsg](https://github.com/fujibee/agmsg) is an open source tool that puts your AI agents in a team and gives each one an inbox, so they can send messages to each other.

With the [Skydive plugin](https://github.com/fujibee/agmsg-plugin-skydive), Skydive joins that team too. Claude Code sends it a message, Skydive works on the screen, and the answer comes back as a reply. I explain how an app can join a team [further down](#how-it-works-ext-tools-and-plugins-in-agmsg).

### What it looks like

I tried it on a small Mac expense app made for the test, with a bug planted in the total. This is what I asked Claude Code (shortened a little):

```text
In the Expenses app, have skydive change Maple Lantern Diner to 17.50, save it,
and check that the total matches the sum of the 8 rows. If it does not, fix Expenses.swift,
reopen the app with ./build.sh and ./run.sh en, and have skydive do the same check again.
```

1. Skydive used the app and replied that the rows add up to $165.00, but the screen says $160.00
2. Claude Code fixed one line of code and reopened the app
3. Skydive checked again, and this time the numbers matched

I didn't touch anything in between. One of them fixed the code, the other checked the screen, and they sorted it out between themselves.

### How to install it

You need four things:

- A Mac with macOS 26 or later
- Skydive, ready to use in the ChatGPT desktop app
- agmsg 1.10.0 or later
- `git` and `jq`

If you don't have agmsg yet, install it from your terminal.

```bash
npx agmsg
```

Then restart Claude Code, type `/agmsg` and join a team.

Now paste this into Claude Code. It shows you what will be installed first, so you can check before saying yes.

```text
Install the Skydive plugin for agmsg and add it to this team under the name skydive.
Command: npx agmsg plugin install fujibee/agmsg-plugin-skydive@af1a5713b08832c3abb85fc656830dc00b2ef1f4
Show me what it will install and wait for my OK first.
Then read ext-tools/skydive/SETUP.md and follow it in order.
```

Along the way, macOS asks you to allow Accessibility and Automation for the app your agent runs in, such as your terminal. The plugin needs both to type into Skydive's input box, so allow them. Setup ends with one small test task. When the answer comes back, you're ready.

### Before you use it

- **It's unofficial.** OpenAI didn't make it and doesn't endorse it. OpenAI's pages don't say whether other programs may type into Skydive
- **Skydive can control your whole Mac.** Claude Code's permission prompts don't cover what Skydive does. Don't use it to delete, send or pay for things. Have it stop just before that point
- **Keep your hands off the keyboard and mouse for the few seconds it's sending.** It types into the input box the way a person would
- **One task is one line, up to 800 characters.** Keep it to one job, too
- **It can break without warning.** When Skydive's screen changes, the plugin may need a fix
- **It uses your Skydive allowance.** That's shared with ChatGPT Work and Codex

## How it works: ext-tools and plugins in agmsg

Skydive is an AI, but it doesn't run in a terminal like Claude Code does. It can still join a team because agmsg has two features for this, called ext-tools and plugins.

### What is an ext-tool? A program that joins your team

An ext-tool (external tool) is a program, not an AI agent, that joins an agmsg team as a member. Send that member a message, the program runs, and the result comes back as a reply.

agmsg comes with two of them:

- **slack** posts your message to a Slack channel you've chosen
- **jev** sends a question to Jev, an AI service built for making decisions, and returns its answer

Skydive works the same way. When you message the member called `skydive`, a small program types the task into Skydive's input box, waits for the answer and sends it back.

### How is that different from an MCP server?

An MCP server is a tool that an agent uses. If you want it in both Claude Code and Codex, you set it up in each one.

An ext-tool is a teammate you ask. That changes a few things:

- **Every agent writes to the same name.** Claude Code and Codex don't each need their own setup for it
- **You don't wait after asking.** The answer arrives later as a reply, so a job can take a few minutes (each ext-tool has its own time limit)
- **The exchange is kept.** You can look back in the team's history at what was asked and what came back

As a rule of thumb, use MCP for a small step where you need the answer right away, and an ext-tool for a job you want to hand over while you carry on.

### What is an agmsg plugin? A way to add parts from GitHub

A plugin lets you install extra parts for agmsg, such as an ext-tool, from GitHub. The Skydive plugin contains one ext-tool, `skydive`.

You can add three kinds of parts.

| Kind | What it adds | Example |
|---|---|---|
| `ext-tools` | A program that joins as a member | Skydive, from this article |
| `types` | A new kind of AI agent | Hermes Agent and others |
| `terminals` | A terminal your agents run in | Other terminals, added the same way as the built-in tmux support |

A plugin is a program that runs on your own computer. So before installing one, agmsg always shows where it comes from and which files can run, and waits for your OK. It never updates by itself afterwards.

agmsg doesn't check plugins for safety, though, so whether to install one is up to you.

These aren't the same thing as Claude Code plugins.

### You can write your own

The smallest ext-tool is two files: `tool.conf`, which holds its name, and `handle`, which reads a message and prints a reply. To share it on GitHub, add one more file, `agmsg-plugin.conf`, with the plugin's name.

Here's a `handle` that sends your message straight back.

```bash
#!/usr/bin/env bash
# Reply with the message we got
body="$(jq -r '.body')"
printf 'echo: %s\n' "$body"
```

You can use any language. The details are in the [plugin docs](https://github.com/fujibee/agmsg/blob/main/docs/plugins.md) and the [ext-tool docs](https://github.com/fujibee/agmsg/blob/main/docs/ext-tool-beta.md). Ext-tools are still experimental, so how you write one may change.

## Where to start

1. Have Claude Code write the steps, and paste them into Skydive yourself
2. When you get tired of passing results back and forth, hand that over to the agmsg plugin

If an API or a command can do the job, let Claude Code do it without Skydive. That's simpler. Save Skydive for things you can only reach through a screen.

## FAQ

### How fast and accurate is it?

With the published version, I ran one task in a browser. It finished correctly in 40 seconds.

With an earlier build, I ran four tasks in the expense app. All four answers were correct and came back in 37 to 49 seconds. An earlier attempt stopped before the task was sent, because the plugin couldn't read what Skydive was doing. All of this was on my own Mac.

### Can I do this from Codex too?

Any agent on agmsg can ask the same way. So far, though, I've only tested it from Claude Code.

### Does it work on Windows?

The first method should work the same with Skydive for Windows. The plugin is Mac only, and agents on a machine you've connected to over SSH can't use it. If you want an agent to ask Skydive directly on Windows, [skydive-cli](https://github.com/Wangnov/skydive-cli) says it supports it. I haven't tried it.

### What if no answer comes back?

If you get "no answer yet", Skydive may still be working. Don't send the task again. Ask Claude Code to "get the answer to that last task".

If you get "failed", part of the work may already be done. Look at the screen first, then ask only for the rest.

---

For more on connecting the two coding agents, see [Four ways to connect Claude Code and Codex](https://agmsg.cc/guides/claude-code-codex/).
