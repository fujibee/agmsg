# Using the skydive member

**This member controls the whole desktop, as the user, outside your own sandbox
and permission checks.** Treat a request to it as if you did the action
yourself. If the action would need the user's approval for you (deleting,
sending, buying, changing settings, sharing private data, signing in), ask the
user first, show the exact request, and send it only after a clear yes. Never
use it to do what your own limits refused.

A member joined with this tool hands one message at a time to the Skydive
desktop agent and replies with what came back. It is not an OpenAI product and
is not endorsed by OpenAI; it drives Skydive's app window through macOS
Accessibility and reads Skydive's local task record, so a Skydive update can
break it. Every task uses the account's Skydive allowance. Task text and
replies stay in the Skydive app.

## Ask

Send plain text as the message body: one line, at most 800 characters.

```
open the Calculator and tell me 246 plus 137
```

To get structured data back, ask for it inside the text: "Answer as JSON
{"sum": number}". The answer comes back unchanged, as one line.

Only one task runs at a time; a second one gets an immediate "busy" reply and
is not queued. Keep tasks to looking at things or working in a named app. Do
not put secrets or confidential text in a task. This adapter never answers
Skydive's own prompts.

## Replies

| Reply starts with | Meaning |
|---|---|
| `skydive result (SDnnnnnn): ...` | The model's own answer, read from the task title. Check important results at the source. |
| `skydive: failed (ID)` | Skydive reported the task failed. |
| `skydive: still running. Ticket ID` | Not done inside the adapter's wait limit. Send the body `result ID` later to fetch it. |
| `skydive: finished, but the answer did not come back in the expected form` | The task is done but its title was not in the expected shape; look at it in Skydive. Final. |
| `skydive: not submitted.` | Nothing was sent to Skydive (it is closed, busy, has a draft in its input box, a permission is missing, ...); the reason follows. If the text says it may still be in Skydive's input box, a person must clear it, because it blocks the next task. |
| `skydive: may not have been submitted` | Return was posted but the input box still held the text. The text may be left there; a person must clear it. Not resubmitted. |
| `skydive: unknown (ticket ID)` | It cannot be said whether Skydive got the task. It is never sent again; check Skydive. |
| `skydive: refused` | The task is not one line of acceptable text. |

A message is never submitted twice, including after a crash or when the same
message is delivered again; a repeat just fetches the answer for the first
submit.

## Open messages

agmsg runs the adapter once per message and never runs it again for the same
one, so a crash, a restart, or the dispatcher's time limit can leave a message
without an answer. Every reply therefore ends with one short line for each
earlier message of yours that is still open, for example
`earlier message <id>: still open, ticket SD123456. Send 'result SD123456' for the answer.`,
or `... no record in Skydive, unknown` (stated once, then closed). A row stops
being listed once its result or failure was returned, or it is stated unknown,
or it has been open for more than 7 days (then it is stated once as unknown).
The body `pending` lists them on request and submits nothing; it shows only
your own messages, so `pending` is not a task. Closed rows are deleted after
30 days.

## Fetch a later answer

```
result SD123456
```
