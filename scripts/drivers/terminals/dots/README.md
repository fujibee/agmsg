This driver's own capability notes — read only after `where.sh` names this
session's terminal as `dots`. Its manifest ceiling (`terminal.conf`) is `where`.
A Dot has no addressable pane: every pane verb exits 13 (unsupported).

A Dot is an agent on its own cloud computer that wakes on a schedule. Nothing
runs between checks. Its computer keeps its files between checks but can be
reset; the owner's Library (ChatGPT storage, moved by path, no bytes in the
model) is the one place state outlives a reset.

## Marker and record

A Dot shows no environment names, so it is never detected live. The start text
installs with `--terminal dots`, which records `dots` in `run/install-terminal`;
every later call reads that record. The device-approval login then sends the
marker id `dots` (both readers, `lib/env-markers.sh` and `device-token.mjs`,
read the same record line in `drivers/env-markers.conf`). It is a claim, like
every marker. A start text without the line records nothing, and the server
decides how to count the machine. An update keeps the record, and an update
with `--terminal dots` writes it on an install that has none; an uninstall
removes it; the record travels in the backup bundle, so a restored computer
keeps it.

## What a check runs

```
bash ~/.agents/skills/<cmd>/scripts/dots-wake.sh
```

It takes one lock for the whole check (`run/dots-wake.lock`; a second check
prints that another is running and the next one tries again) and prints one
action line. The agent does what the line says, then runs the confirmation the
line names. The agent never opens a bundle: its bytes only go through the
Library tools, by path.

- `ready`: state is present and the last backup is confirmed.
- `locator: put "agmsg locator: <id> (<state>)" into your scheduled-check instruction, then run: … --locator-saved`.
  The locator is 16 random hex characters (not a secret). The state word is
  `initializing`, then `active` (the first backup is uploaded), then `ready`
  (a team is joined and backed up).
- `backup: upload <path> to the Library as <name>, then run: … --uploaded <id>`.
  Printed again at every check until confirmed. Bundles are named
  `agmsg-state-<locator>-g<generation>-<id>.tgz`, one new file per backup, never
  overwritten. After a confirmation the line `delete from the Library (older
  generations): …` names what may be deleted (everything older than the newest
  two).
- `list: list the Library files named agmsg-state-<locator>-* …` on a fresh
  computer whose instruction carries a locator, then `--listing <names>`
  (`--listing-failed` if the Library could not be read), then `restore: download
  <name> …` and `--restore <path> --newest-confirmed` (the agent first confirms
  that no file for this locator has a higher generation).

Commands that change what a bundle holds (`join`, `connect`, `pull`, `rename`,
`leave`, key changes, a queued send) end by asking `dots-wake.sh --after-change`
for the backup line, so a reset between a change and the next check loses as
little as possible. A Dot may not ask a server for an approval before its first
backup is uploaded and the locator is saved as `active` (`remote.sh connect` and
`pull` refuse until then).

## Concurrency, plainly

The lock (`run/dots-wake.lock`) covers one `dots-wake.sh` run, not the agent's
whole check: the Library upload and download between two runs are the agent's,
and the confirmation step (`--uploaded <id>` names the one snapshot waiting)
orders them. A lock left by a dead process on this computer is taken over; a
lock from another host is kept until it is ten minutes old; taking one over is
serialised and never removes a lock whose owner changed. Two checks that
overlap across runs make two snapshots of one head, which is a fork: the next
restore keeps one by the rule above and resends the other's unsent messages.
Everything this writes, the bundle included, is readable by this user only.

## What the bundle holds, plainly

The bundle holds this machine's device private keys, the team keys and the
server credentials, in one file in the owner's Library. Anything that can read
the owner's Library can act as this machine. Who can read a Library beyond the
owner (workspace administrators, sharing) and how long deleted files are kept are
set by the Library's provider, not by agmsg. Removing the machine in the
console revokes its keys' access to the server; it cannot recall what was already
copied: team keys already fetched and plaintext already read stay wherever they
were copied.

The bundle also holds a slim copy of each message store: the body of a message
that is both read and on the server is blanked (and so is its encrypted
envelope), while unsent messages, unread ones, every cursor, binding and wire id
stay. A bundle therefore gives full access to this machine and to the unread and
unsent mail it holds, which is why the paragraph above is the one that matters.
After a restore, older messages are listed with an empty body; their text is on
the server. The bundle carries what cannot be fetched again: `run/device/`
(keys, `anchor-seed`, `anchor-user`), the credentials and trust records,
`run/install-terminal`, the team configs and roster journal,
`db/remote-sync/<team>.json`, the per-team fetch records under `run/`, and the
slim stores.

## Delivery and its limits

Messages arrive at the next scheduled check. agmsgd is not started on a Dot.
A message reported "sent" is on the server. A message reported "queued" is in
the bundle once the next backup is uploaded (a send asks for it at once); a
reset before that upload loses it.

If two computers of one locator each made the same generation (a fork), the
check asks for every one of them and keeps the later by its manifest's creation
time (a tie: the larger snapshot id), the same pick on every computer, and one
plain line says a parallel change was merged. Each other bundle is downloaded
once (`dots-wake.sh --resend <path>`): its unsent messages are copied with their
own ids, so the normal push sends them and the server de-duplicates; a message
whose id is already known here is skipped, and one that never got an id is
listed (`dots-wake.sh --status`). A bundle that turns up in the Library later,
off this computer's line, is a fork too: at every check the agent passes the
Library listing (`dots-wake.sh --library <names>`; nothing else runs between
checks) and the same steps follow. The
next backup records the resolved bundle, and only after that upload is
confirmed is the other bundle named for deletion.

A lost or deleted Library bundle is a key loss: a new machine and a new member
(the check says so). A reset computer restores the same key set, the same
machine and the same member, with no new approval. A bundle written by a newer
agmsg is refused with "install that version or newer, then run the check again".
A computer that already holds newer state than the bundle offered keeps its own
and says so.
