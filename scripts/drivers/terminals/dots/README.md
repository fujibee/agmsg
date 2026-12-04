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
decides how to count the machine. An update keeps the record; an uninstall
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

## What the bundle holds, plainly

The bundle holds this machine's device private keys, the team keys and the
server credentials, in one file in the owner's Library. Anything that can read
the owner's Library can act as this machine. Who can read a Library beyond the
owner (workspace administrators, sharing) and how long deleted files are kept are
set by the Library's provider, not by agmsg. Removing the machine in the
console revokes its keys' access to the server; it cannot recall what was already
copied: team keys already fetched and plaintext already read stay wherever they
were copied.

Message bodies are not in the bundle: they stay on the server. After a restore,
older messages are not in the local store; they are on the server. The bundle
carries what cannot be fetched again: `run/device/` (keys, `anchor-seed`,
`anchor-user`), the credentials and trust records, `run/install-terminal`, the
team configs and roster journal, `db/remote-sync/<team>.json`, and the per-team
fetch records under `run/`.

## Delivery and its limits

Messages arrive at the next scheduled check. agmsgd is not started on a Dot.
A message reported "sent" is on the server. A message reported "queued" may be
lost if the computer resets before the next check uploads the bundle.

A lost or deleted Library bundle is a key loss: a new machine and a new member
(the check says so). A reset computer restores the same key set, the same
machine and the same member, with no new approval. A bundle written by a newer
agmsg is refused with "install that version or newer, then run the check again".
A computer that already holds newer state than the bundle offered keeps its own
and says so.
