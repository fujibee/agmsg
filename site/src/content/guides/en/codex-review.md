---
title: "How to get Codex to review Claude Code's work automatically"
description: "Three ways to get Codex to review the code Claude Code writes: the official plugin, a script, and agmsg. With a small test where three lines about the rules changed which bugs were found."
published: 2026-12-30
updated: 2026-12-30
author: "fujibee"
---

*Checked on December 30, 2026, with Codex 0.178.0 and agmsg 1.10. I'm the author of agmsg, the tool in the last part of this article.*

It's hard to spot the mistakes in your own writing. AI has the same problem, so when Claude Code writes your code, it helps to have a different AI, Codex, take a look.

There are three ways to make that happen automatically. The main difference is who asks Codex, and when.

| Method | When Codex gets asked | Good for |
|---|---|---|
| 1. Official plugin | Every time Claude Code finishes, automatically | Trying it out |
| 2. A script | At a point you choose, such as before a commit | Making sure the check always runs |
| 3. agmsg | When Claude Code decides to ask | Leaving the fixes and the re-review to them too |

Not sure? Start with the first one. It takes four commands.

Whichever you pick, there's one tip to know first.

## The tip that matters most: say what the change is for

Codex can read your code, but it can't read your conversation with Claude Code. If you agreed on a rule in that chat and nowhere else, Codex doesn't know about it.

I ran a small test to see how much this matters. I took a discount coupon feature and put two bugs in it on purpose.

- **Bug A, a math mistake.** The "10" in "10% off" is used without dividing it by 100
- **Bug B, a broken rule.** Free shipping should depend on the total *after* the discount, but the code uses the total *before* it

Then I showed it to Codex and changed only how I asked.

| How I asked | Found A | Found B |
|---|---|---|
| "Focus on mistakes in the amounts" | 4 of 4 | 0 of 4 |
| The same, plus the rules in three lines | 4 of 4 | 4 of 4 |

You can see bug A just by reading the code. Bug B only looks wrong if you know the shipping rule, and that rule wasn't written anywhere in the code.

It's a small example with only a few runs, but the difference was clear. When you ask for a review, add one line for each of these:

- What the change is for
- The rules it has to follow
- Where to look most closely

If you don't feel like writing that, ask Claude Code to "sum up the purpose and rules of this change in three lines". It can do it from your conversation so far.

## 1. The official plugin: a review every time Claude Code finishes

[OpenAI's official Codex plugin](https://github.com/openai/codex-plugin-cc) has a feature called the review gate. It works like a checkpoint on the way out. When Claude Code is about to finish, Codex checks the work. If it finds a problem, the gate stays shut and Claude Code goes back to fix it.

If you've never used Codex, install it first by running `npm install -g @openai/codex` in your terminal, then sign in with `codex login`. A ChatGPT account is enough, even on the free plan.

Then run these four commands in Claude Code, in order.

```text
/plugin marketplace add openai/codex-plugin-cc
/plugin install codex@openai-codex
/reload-plugins
/codex:setup --enable-review-gate
```

That turns the review gate on. To turn it off, run `/codex:setup --disable-review-gate`.

**One caution:** The README warns that the two AIs can go back and forth for a long time and use up your quota quickly. Turn the gate off when you step away.

If you don't need a review every time, you can ask for one by hand. This command also lets you pass along the rules from the tip above.

```text
/codex:adversarial-review --base main Free shipping depends on the total after the discount. Focus on how the amounts are calculated
```

## 2. A script: a check that always runs at the same point

Maybe you want a rule like "nothing gets committed without a review". For that, use a short script. It does three things:

1. Ask Codex for a review
2. Print the problems it found
3. Stop if there is at least one

You don't have to write it yourself. Give Claude Code a prompt like this.

```text
Write a review.sh that reviews the changes from main with codex exec.
Read the purpose and rules of the change from review-notes.md and include them in the request to Codex.
If Codex finds problems, print them and stop with exit code 1. If not, finish with 0.
```

An exit code tells whatever ran the script how it went: 0 means OK, 1 means stop. So if you run `bash review.sh && git commit`, a review that finds a problem blocks the commit.

The finished script I used is at the end of this article. I ran it on the coupon code from the test above. With both bugs in, it printed both and stopped. With both fixed, it passed. The two runs took 22 and 15 seconds.

**One caution:** This is still an AI review, so you won't get exactly the same findings every time. I'd only print the results at first, see what comes back, and switch to blocking later.

If all you want is reviews on GitHub pull requests, you don't even need a script. With [Codex's GitHub integration](https://learn.chatgpt.com/docs/third-party/github), you write `@codex review` in a comment.

## 3. agmsg: let them handle the fixes and the re-review too

The first two are mostly one-off checks. A review between people usually goes back and forth: "I fixed it, can you look again?" or "I did that part on purpose."

[agmsg](https://github.com/fujibee/agmsg) is an open source tool that lets AI agents do the same. Claude Code and Codex each get an inbox, and they can send messages to each other. The Claude Code that wrote the code does the asking, so it can explain the purpose and the rules itself, based on your conversation.

To install it, run this in your terminal.

```bash
npx agmsg
```

Restart both Claude Code and Codex. Then type `/agmsg` in Claude Code and `$agmsg` in Codex, and join the same team in both, so they can message each other. After that, you only have to tell Claude Code this.

```text
When you finish, ask codex for a review and tell it the purpose and the rules.
Fix what it finds and ask it to look again. Three rounds at most.
```

Here's what happened when I tried it for real. I had Claude Code write a script that collects some numbers every morning, and left the review to the two of them.

- **Round 1:** Codex found five problems, and Claude Code fixed them
- **Round 2:** Three of the five were solved. Codex said the other two weren't fully fixed yet, and found two new ones

So the fixes still had holes in them. With a single review, I don't think I would have noticed.

**One caution:** Without a stopping point, the nitpicks can keep coming. Add "three rounds at most" or "stop when there are no serious problems left".

## Where to start

1. Install the official plugin and try `/codex:adversarial-review` with one sentence about your rules
2. When you want the check to run every time, make it a script
3. When you get tired of carrying fixes back and forth yourself, hand that over to agmsg

For more on connecting the two in general, see [Four ways to connect Claude Code and Codex](https://agmsg.cc/guides/claude-code-codex/).

## FAQ

### Will Codex change my code?

Reviews in the official plugin only read your code. The script does the same with `-s read-only`. With agmsg, the settings of your running Codex apply, so add "don't edit any files" to the request.

### Should I fix everything Codex finds?

No. Some findings come from not knowing the background. Ask Claude Code to "check that each one is a real problem before fixing it".

### Can Claude Code review code that Codex wrote?

Yes. With agmsg either side can send a message, so you just swap the roles.

## Extra: the finished review script

This is the script from part 2. Put these three files in the root of your repository and run `bash review.sh` from there. You also need a command called `jq`, which reads the JSON that Codex sends back.

**review-schema.json** (makes Codex answer as "file, line, problem", so the script can count and print the findings)

```json
{
  "type": "object",
  "properties": {
    "findings": {
      "type": "array",
      "items": {
        "type": "object",
        "properties": {
          "file": { "type": "string" },
          "line": { "type": "integer" },
          "problem": { "type": "string" }
        },
        "required": ["file", "line", "problem"],
        "additionalProperties": false
      }
    }
  },
  "required": ["findings"],
  "additionalProperties": false
}
```

**review-notes.md** (the rules behind the change)

```markdown
- coupon percent arrives as an integer from 0 to 100
- free shipping depends on the amount paid after the discount
```

**review.sh** (the script itself)

```bash
#!/usr/bin/env bash
set -euo pipefail
out=$(mktemp)
codex exec -s read-only \
  --output-schema review-schema.json -o "$out" \
  "Review the changes from main. List only problems that must be fixed. Background: $(cat review-notes.md)" < /dev/null > /dev/null
jq -r '.findings[] | "\(.file):\(.line) \(.problem)"' "$out"
jq -e '.findings | length == 0' "$out" > /dev/null
```

Codex also has a `codex review` command. When I tried it, the exit code was `0` even when it found a problem, so it couldn't stop the next step. That's why this uses `codex exec`.

Don't remove `< /dev/null`. Without it, Codex keeps waiting for input and the script hangs.

## Sources

- [Codex plugin for Claude Code (OpenAI)](https://github.com/openai/codex-plugin-cc)
- [Codex non-interactive mode (OpenAI)](https://learn.chatgpt.com/docs/non-interactive-mode)
- [Reviewing GitHub pull requests with Codex (OpenAI)](https://learn.chatgpt.com/docs/third-party/github)
- [agmsg (GitHub)](https://github.com/fujibee/agmsg)
