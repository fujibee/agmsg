# Using the skydive member

A member joined with this tool hands one message at a time to the Skydive
desktop agent and replies with what came back.

**What this is.** It drives the `skydive` command line tool (Wangnov/skydive-cli),
a separate, unofficial project. It is not made or endorsed by OpenAI, and a
Skydive update can break it. Skydive can see and control the whole desktop, and
every task uses the account's Skydive allowance.

## Ask

Send plain text, one line, at most 800 characters, as the message body:

```
open the Calculator and tell me 246 plus 137
```

Optional JSON form, to get back a URL exactly as written: `{"task": "...", "reply": "url"}`
(`reply` is `text`, the default, or `url`).

Only the members named in the config's `allowed_senders` are served; everyone
else gets a one-line refusal. Only one task runs at a time; a second one gets an
immediate "busy" reply and is not queued.

Keep tasks to looking at things or working in a named app. Do not ask it to
send messages, buy, delete, or sign in to anything, and do not put secrets or
confidential text in a task: task text and replies stay in the Skydive app.
This adapter never answers Skydive's own prompts.

## Replies

| Reply starts with | Meaning |
|---|---|
| `skydive result (ZKnnnnnn): ...` | The model's own answer, read from the task title. Check important results at the source. |
| `skydive: failed (ID)` | Skydive reported the task failed. |
| `skydive: still running. Ticket ID` | Not done inside the adapter's wait limit. Send the body `result ID` later to fetch it. |
| `skydive: finished, but the answer did not come back in the expected form` | The task is done but its title was not in the expected shape; look at it in Skydive. Final. |
| `skydive: needs a person` | Paused or unconfirmed: someone has to look at Skydive on the Mac. Then send `result ID`. |
| `skydive: busy` / `not ready` | Nothing was sent: Skydive is busy, closed, or has a draft in its input box. |
| `skydive: not submitted` | The CLI refused the task and Return was not pressed (the reason follows). If it had already typed the text, the text may still be in Skydive's input box, which blocks the next task until a person clears it. |
| `skydive: unknown` | It cannot be said whether Skydive got the task. It is never sent again; check Skydive. |
| `skydive: refused` | Not an allowed sender, or the task is not one line of acceptable text. |

A message is never submitted twice, including after a crash or when the same
message is delivered again; a repeat just fetches the answer for the first
submit.

## Open messages

agmsg runs the adapter once per message and never runs it again for the same
one, so a crash, a restart, or the dispatcher's time limit can leave a message
without an answer. Every reply therefore ends with one short line for each
earlier message of yours that is still open, for example
`earlier message <id>: still open, ticket ZK123456. Send 'result ZK123456' for the answer.`,
or `... no ticket, unknown.` (stated once, then closed). A row stops being
listed once its result or failure was returned, or the CLI can say nothing more
about it, or it has been open for more than 7 days (then it is stated once as
unknown). The body `pending` lists them
on request and submits nothing; it shows only your own messages. `pending` is
therefore not a task. Closed rows are deleted after 30 days.

## Fetch a later answer

```
result ZK123456
```
