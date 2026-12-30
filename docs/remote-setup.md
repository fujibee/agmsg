# Remote setup

*[日本語](remote-setup.ja.md)*

Paste one line into your agent, approve once in the browser, done.

## The short path

On agmsg.cloud the line is a prompt the agent runs for you; the cloud's own page
gives it. For your own reference server (the rest of this page) the line is the
request you give the agent:

| You want | Tell the agent | Then |
|---|---|---|
| A new team on the server | `Connect my agmsg team <team> to https://<server-url>.` | The agent prints an approval link and a code. Open the link, type the code, approve. |
| A team that already exists on the server | `Bring in the agmsg team <team> from https://<server-url>.` | Same: approve once. |

That is the whole main path. After a pull, the agent joins you to the team with
the ordinary `/agmsg` first run ([step 4](#4-join-from-machine-b)). No flags,
no sync choice and no key to carry are part of it: the machine chooses.

- **Sync mode** comes from the terminal recorded for the install. An always-on host (the muse and claude-code-remote terminals) syncs on demand; every other install keeps the engine.
- **Encryption** is on when the server offers key escrow: `connect` seals a new team and `pull` takes the key from the server. The server's operator can read such a team; see [When the server keeps a copy of the team key](#when-the-server-keeps-a-copy-of-the-team-key).
- **Machine name** is kept: the name an install was approved under is used by its next approval.
- **A team this machine is not yet allowed to reach**: `pull` asks for that grant itself (one more address and code to approve) and then pulls again.
- **Updating** an install hands it over to agmsgd by itself and says so on one line; see [Who runs sync](#who-runs-sync).
- **Keeping agmsgd alive** is one command, `agmsg daemon enable`; see [Keeping agmsgd up on an always-on host](#keeping-agmsgd-up-on-an-always-on-host). Everything else is an
override, listed in [Overrides](#overrides) and described where it belongs
below.

When you start from an always-on agent (Muse, a Claude Code session on a hosted container, or any agent that runs on a host that stays up), the agent does all of this in the chat: it installs agmsg, picks a team name and a member name, connects, shows you one approval link, waits for your approval, joins, keeps agmsgd up and sends a hello. You make no choices; the approval is your only step. To add another machine or agent, paste the same one line into it.

The longer walkthrough that follows starts the server, connects the team on
machine A, pulls it on machine B and checks that a message arrives.

## What you are about to do

| Where | What |
|---|---|
| **Server host** | Start the reference server — step 1 |
| **Machine A** | Connect the team you already have — step 2 |
| **Machine B** | Install agmsg, pull the team, join it — steps 3 and 4 |
| **Finished when** | A message sent on one machine arrives on the other — step 5 |

The machines do not need a direct connection to each other for sync: both reach
the same server URL. That URL is the only network endpoint they share. On the
encrypted path they also agree on the key bundle and its digest — handed over
and checked outside this connection, not through the server.

```mermaid
flowchart LR
  A["machine A<br/>agmsg install"]
  B["machine B<br/>agmsg install"]
  subgraph host["server host"]
    S["reference server<br/>&lt;server-url&gt;"]
    P[("postgres")]
    S --- P
  end
  A -->|connect, then sync| S
  B -->|pull, then sync| S
  A -.->|"handoff bundle: by hand, never through the server"| B
```

The dotted line is only for the encrypted path, and it is dotted for a reason:
the key bundle is carried between the machines by you. If it went through the
server, the server could read the messages.

## Requirements

- Docker with Compose — or PostgreSQL 17, if you bring your own database.
  If you use the Compose path, confirm it before starting:
  `docker compose version` should print a version, not an error. On the
  setup this was reported from, a missing Compose plugin surfaced only as
  `docker compose up -d --build` failing with `unknown shorthand flag: 'd'
  in -d` — an error that never mentioned "compose" — so this is worth
  checking up front rather than debugging later.
- Node.js 22 or later
- Bash, SQLite, and curl
- An agmsg checkout on the server host
- A server URL that both machines can reach

Use HTTPS when the server is not on localhost.

## 1. Start the reference server

The Compose stack brings up PostgreSQL and the server together. Run it from the
`server` directory:

```sh
cd server
docker compose up -d --build
```

Nothing to fill in: the database name, user and password are in
`server/compose.yaml`. They are development defaults — read
[Network boundary](#network-boundary) before this server is reachable by
anyone else.

Confirm the server and database are ready. On the machine running Compose:

```sh
curl -fsS http://127.0.0.1:8787/v1/health
```

The response should contain `"status":"ok"` and `"database":"ok"`. If the
containers are still starting, retry until it succeeds.

**That address is the endpoint** for every command below — write
`http://127.0.0.1:8787` wherever this document says `<server-url>`, as long as
both machines can reach it. Two accounts on one host can; so can two machines on
a network you control, using the host's address rather than `127.0.0.1`.

The address is not permanent: a connected team can be moved to a new address of
the **same** server later — a port-forward replaced by the LAN address, a tunnel
replaced by a stable name — with `remote.sh set-endpoint --endpoint <new-url>
<team>`. It verifies the new address answers as the same server instance before
anything changes, and refuses (naming both ids) when it does not. Only the
address can move this way; pointing a team at a *different* server is
deliberately not possible without disconnecting first.

Only when the second machine reaches the server over a network you do not
control does it need a public HTTPS URL. An encrypted team (see
[Extra: end-to-end encryption](#extra-end-to-end-encryption)) is the exception:
its message bodies are sealed before they leave the machine, so it may use an
`http://` address on the internet too, with `--e2ee` on both `connect` and
`pull`. Otherwise, check the HTTPS URL from there too:

```sh
curl -fsS https://<server-url>/v1/health
```

This server belongs on a network you control: it has no authentication, so
reaching it is the permission. Before it is reachable by anyone else, read
[Network boundary](#network-boundary).

Already running PostgreSQL? See [Using your own database
instead](#using-your-own-database-instead).

## 2. Connect the existing team on machine A

Open your usual local agent on machine A and ask:

> Connect my existing agmsg team `<team>` to `https://<server-url>`.

The agent will connect the local team and report the result. It will finish by
showing a copy-paste `remote.sh pull` command with your server URL and team
name already filled in.

Connect moves this team from the shared database into a per-team store. If an
external tool reads the database file directly, resolve the team's new path
instead of continuing to use the shared database path. Ask the agent for the
team's store path, or use the command in [Reference](#reference).

A team already connected somewhere else — say you are trying this server with a
team you use against the hosted one — can be pointed here with the same
command. The binding it had is not lost: it is kept under `previous_bindings`
in the team's `config.json`, and `remote status` lists each replaced server
(host only, with the time it was replaced). 1.10 servers use device approval,
and the address of a team is the plain server origin. An address saved in
`previous_bindings` before 1.10 may still contain the old secret in its path.
It no longer works on a 1.10 server, and it stays on disk until that binding is
removed. The local sync state and keys for the old server also stay on disk.

**If you connected with `--e2ee`, export the handoff bundle now**, while you are
still on the machine that holds the key:

```sh
bash ~/.agents/skills/agmsg/scripts/key.sh handoff <team> --out <bundle-file>
```

It prints a snapshot digest. Keep it — machine B has to be given it separately
from the bundle, and comparing the two is the check.

Do this here rather than later. Machine B's `pull` will tell you the team is
locked and to unlock it "with the bundle you were given", as though one exists;
nothing on either machine says to create it. Details of what the bundle is and
how to carry it are in
[Extra: end-to-end encryption](#extra-end-to-end-encryption).

## 3. Install and pull on machine B

Install agmsg normally on machine B. Open your usual local agent and ask:

> Bring in the existing agmsg team `<team>` from `https://<server-url>`.

The agent will use remote pull to import the team that already exists on the
server. It must not create or join a same-named local team. If it finds an
unconnected local team with that name, it will stop and ask you how to proceed
instead of overwriting or combining the two teams.

After pull succeeds, the team exists on machine B. That is not the same as
machine B being *in* it — the team arrived with machine A's roster, and the
agents here still have no name in it. One more step, below.

If this team is encrypted, `pull` stops and reports the team as locked. Go to
[Extra: end-to-end encryption](#extra-end-to-end-encryption), unlock it, and
come back here.

## 4. Join from machine B

In the agent you want to put in the team, invoke the install's own command
**with no arguments**:

```text
/agmsg
```

`npx agmsg` installs as `agmsg`, so `/agmsg` is the one to type. The command is
named after the install, so if you gave `install.sh` a `--cmd` of your own, use
that name instead — see [Use a separate install for
testing](#use-a-separate-install-for-testing).

Bare, with nothing after it, the command notices this agent belongs to no team
yet and lists the teams it can see — the pulled one among them. Choose it. The
team already exists, so it reads the roster, sees which names machine A is
already using, and offers unused ones that follow the same convention. Then it
asks for a [delivery mode](../README.md#delivery-modes).

**Take a new name.** A name is one identity in one team; two machines answering
to the same one is what this step exists to prevent. The suggestions are
generated against the live roster, so any of them is safe.

Nothing here is remote-specific — it is the ordinary first-run join, and after
it the team behaves like any other local team.

## 5. Send and verify

On machine A, ask your local agent:

> Send `hello from machine A` from `<from>` to `<to>` in team `<team>`.

Connect and pull already started the sync engines. Wait a few seconds, then
use the [history command](#client-commands-send-and-verify) on machine B.

On 1.10 and later, agmsgd runs the sync engine of every connected team (a new
install starts that way, and an update moves the engines agmsg started itself
under agmsgd). It restarts an engine that stops, and after a restart of the
machine, opening a session brings it back. `remote.sh status <team>` says who
runs the engine. To run the engines yourself instead, run
`remote.sh sync mode standalone` (and `remote.sh sync mode agmsgd` to go back).
A sync engine you run with your own systemd user unit
(`agmsg-remote-sync-<team>.service`) stays with that unit: an update starts the
unit again if it was running, and agmsgd waits up to a minute at login for its
engine before running the team itself.

The history should contain:

```text
<from> → <to>: hello from machine A
```

## Overrides

The main path above needs none of these. Each one changes a default; use it
only when you have the reason it names.

| Override | Where | What it changes |
|---|---|---|
| `--sync fetch\|engine`, `remote.sh sync-mode <team> fetch\|engine` | `connect`, `pull`, existing team | Choose the sync mode yourself instead of the one the recorded terminal gives (on demand for an always-on host, the engine otherwise). For a container or recycled VM. See [Syncing on demand](#syncing-on-demand). |
| `remote.sh sync mode standalone` | the install | Keep running the engines yourself: an update leaves a mode you chose this way alone. `remote.sh sync mode agmsgd` ends the choice. See [Who runs sync](#who-runs-sync). |
| `--plain` | `connect` | Stay unencrypted even if the server offers key escrow. See [When the server keeps a copy of the team key](#when-the-server-keeps-a-copy-of-the-team-key). |
| `--e2ee` | `connect` | End-to-end encryption with a hand-carried key, even if the server would otherwise escrow one. For an open-source server only: a server that takes one kind of team (`one-team-kind` in its `features`) stops it before anything is sent. See [Extra: end-to-end encryption](#extra-end-to-end-encryption). |
| `key.sh handoff`, `unlock --bundle` | machine A, machine B | Carry and open that key by hand. Same section. |
| `--machine-name` | `connect`, `pull` | The name the approval page shows for this machine, replacing the kept one. See [connecting by device approval](#extra-connecting-by-device-approval). |
| `remote.sh grant-add <team>` | an approved machine | Ask approval to reach one more team by hand (`pull` does it itself, and prints this line only if that fails); works for a team not yet held here. Same section. |
| `remote.sh reapprove <team>` | an approved machine | Approve this machine again. Same section. |
| `remote.sh reapprove --all` | an approved machine | Approve again every team of this install that needs it, with at most one approval per server. Same section. |
| `--team-id`, `--with-history` | `pull`, `connect` | Name the team by id; upload existing messages. See [Reference](#reference). |

## Extra: connecting by device approval

Some servers let a machine join by approval instead of by a hand-carried
address. A server says so in the `features` array of its unauthenticated
`GET /v1/health`; the client reads that and nothing else (never the host name).
When `device-approval` is listed, `connect` and `pull` do this and the rest of
the command is unchanged:

1. The client makes this machine's own keys (one for opening what is sealed to it, one for signing) and asks the server to open an approval. It prints a web address and a short code.
2. Open the address and type the code. The approval page shows what you are about to allow: the machine's name, where the request came from (address and rough location), the time, the environment the machine reported, and the fingerprints of the two keys the machine sent. Check that they are the machine in front of you, then approve. The code is not carried in the address, so approving always means typing it.
3. The server records the machine together with its keys and hands the client nothing secret. From then on the client proves it is this machine by signing a one-time challenge with its signing key, and gets a short-lived access token (about 15 minutes) for the requests it makes. The token is kept in a file only you can read, renewed on its own, and never printed. A copied token is useless once it expires, and the signing key never leaves the machine.
4. `connect` registers the team as usual, with its whole roster.
5. `pull` needs no `--team-id`: when the approval is bound to one team, the server names it (id and name together) in its answer and `pull` uses that id. A server that does not name a team gets the usual look-up by name, and `--team-id` given on the command line always wins.

The client sends a credential only to a server this machine is approved at. To a server with no approval (an open self-hosted server) it sends none; an accounts server answers that with a request to approve.

There is one approved machine per agmsg install (per `--cmd` name), shared by every team that install syncs; a second install on the same computer is a separate machine and is approved on its own. Connecting or pulling another team on an approved machine asks for approval to add that team, and does not make new keys.

### What an approved machine can reach

A machine reaches the teams it was approved for, and only through its access token. Today a server grants all of the account's teams to every approved machine. Its sealed key bundles open only with its own device key. The tokens of one machine do not cancel each other: the sync engine, `send`, `inbox`, `fetch` and `status` can all hold one at the same time.

### Approving again

Machines connected by an earlier release hold a credential this release no longer accepts. After the upgrade each of them stops with a line that says so, and is approved again with `remote.sh reapprove <team>` (the same approval as above). Only the credential is replaced: the team's binding, cursors, queued messages, read state and installed keys stay as they are, and nothing needs to be pulled again.

A machine that used agmsg cloud before 1.10 is bound to an address of the form `https://sync.agmsg.cloud/t/...`. `reapprove` approves it at agmsg cloud's own approval address (it reads it from the agmsg cloud CLI's record, or derives it from the sync address), then rewrites the binding to the new form. If it cannot tell where to approve, it says so; name the address yourself with `remote.sh reapprove <team> --device-endpoint <approval address>`.

One machine needs one approval per server. When this machine already holds a live approval on that server and the team answers to it, `reapprove` moves the team onto that approval with no new link. After an upgrade, `remote.sh reapprove --all` handles every team that needs it in one command: the first team of a server asks for the approval, and the rest reuse it. The update itself names that command when a team is still bound to an agmsg cloud address from before 1.10. Once a team is approved again, its sync starts again (its engine, or agmsgd when this install uses it).

An agmsg cloud sign-in cannot replace a live device serving this computer's connected teams with a device from another account. The client checks the server's device identities before adopting an approval or resuming a device, including a device held only at the sync address. A refused replacement keeps the local credential, keys, messages and running sync. If the server cannot confirm the identities, nothing is changed and the same command can be retried. Ordinary `connect` and `pull` continue to reuse an existing approval.

The check uses the existing device's sync token to read the cloud account's device list, which includes an approved device before its first token and older devices that cannot be resumed by key proof. The token stays in memory and goes only to an API address already recorded for that service, or the same origin. A missing API relationship produces an inconclusive check rather than sending the token to a newly supplied address. Self-hosted servers without the existing cloud `machine-anchor` feature retain their approval behavior.

To keep the existing account, approve with the sign-in used before. To use another account on this computer, run `agmsg-cloud logout`, then `agmsg-cloud` again. Its existing teams stop syncing, stay with their original account, and are not deleted or moved to the new account. Use a CLI version that signs out the core at both the approval and sync addresses. An approval already confirmed in the browser can remain on the other account's Computers page; that account's owner can revoke it there.

A machine that has not been used for about 90 days is treated the same way and is approved again; there is no other expiry.

### Removing a machine

An owner removes a machine from the approval page or the server's device list. A removed machine stops for good: its token stops working and it cannot ask for a new one, and the client says so and does not retry. Removing a machine does not rotate the team's key. Keys the machine already fetched stay with it, so whatever it could read before it can still read. If you want later messages to be unreadable to it, rotating the key is your own choice (`key.sh rotate <team>`); nothing rotates it for you.

### When the server keeps a copy of the team key

A server that lists `key-escrow` in its `features` keeps a wrapped copy of a team's key, so a second machine can join without a hand-carried key. The operator of such a server can read the team's messages: say so to whoever uses it.

- `connect` of a team that has no key of its own makes the team encrypted (`age-v1`) by default, with a wrapped copy of the key on the server (so this is not end-to-end encryption: the server's operator can open that copy): it makes the first key, registers this machine's own device key with the server, and sends the first epoch's key and snapshot. It says so on one line. The team's existing messages are still not sent unless `--with-history` is given. Nothing has to be installed for this: the `age` and `age-keygen` programs are used when they are on `PATH`, and the age bundled with agmsg does the same work when they are not (the files are the same format, so a team keyed either way opens on any machine). A team that already has its own key stays on that key. `--e2ee` always takes the manual path instead (a hand-carried key, never escrowed); `--plain` stays unencrypted even though the server offers escrow. Pass at most one of `--e2ee`/`--plain`.
- `pull` of an encrypted team asks the server for the key bundle, which comes sealed to this machine's device key. The machine opens it and imports it through the same check as `unlock --authenticated-bundle-stdin`: the snapshot chain, each identity against its key id, and the digest recomputed from the snapshots (the server's own digest is only compared). Nothing is installed unless every check passes. If it fails, `remote.sh escrow-install <team>` tries again.
- If the key could not be sent after `connect`, `remote.sh escrow-publish <team>` sends it and starts syncing. Both commands are safe to repeat. A team recorded as keeping its own key never publishes one, regardless of the server's answer. For an older connection with no recorded kind, publishing requires either that connection's matching unfinished-connect record or a server snapshot matching this computer's confirmed history; otherwise nothing is sent.
- Rotating the key is always your own command: `key.sh rotate <team>`. Nothing in agmsg rotates a key on its own, and removing a device does not rotate it. Once the rotation is confirmed, the sync engine sends the new epoch's key and snapshot to the server (`remote.sh escrow-sync <team>` does the same by hand and is safe to repeat). A machine whose engine finds that another machine rotated the key, and that does not hold the new key yet, fetches it from the server the same way `pull` does, loads it, and goes on; messages waiting to be sent are kept meanwhile. If it cannot get the key after a few tries it says so and names `remote.sh escrow-install <team>` and `remote.sh sync start <team>`. A team connected with its own key sends nothing to the server, and `key.sh rotate` then still prints the command that shows the new key to carry by hand.
- If the engine cannot confirm the server's copy after a known key change, status says `could not confirm that the server has this machine's newest team key` and names its next retry time. A failed confirmation is not proof that the server lacks the key; queued messages are kept. A successful confirmation removes the entry, a new engine discards its predecessor's entry, and stopped engines or entries more than five minutes past their retry time show no line. `status --json` includes a current `escrow_publish_pending` entry with a bounded reason and, when available, HTTP status/error code; response bodies and credentials are never stored in it.


If anything fails after you approved and before the binding is recorded, the
local team is untouched and still works, the approval is kept, and
running the same command again does not ask you to approve again. A denied or
expired approval changes nothing.

`connect` through approval does not upload the messages the team already holds;
only messages written from the moment you run the command are sent. That
includes one you write while you are still approving. Pass `--with-history` to
upload the existing history as the manual connect does. If the storage driver in
use cannot start from now (only the SQLite driver can today), `connect` stops
before anything is sent and says so; pass `--with-history` or use the manual
connect. A server that does not list `device-approval` gets the manual connect,
exactly as before, including the upload of the existing history. A team that is
already connected stays as it is.

## Syncing on demand

A connected team runs a resident sync engine unless the install's recorded terminal is an always-on host (`host=1`: the muse and claude-code-remote terminals), where `connect` and `pull` choose on-demand sync themselves; `--sync fetch|engine` overrides either. The engine is a process that keeps this machine and the server in step all day. A machine that cannot keep one running (a container, a VM that is recycled, a host that sleeps) can sync on demand instead. Nothing runs in the background for that team; the machine does one round trip (send what is queued, pull what the server holds after its cursor) when something asks for it.

Use it for an always-on or short-lived host. Keep the default engine on a desktop that stays up.

### Choosing it

- New machine: `remote.sh pull --sync fetch --endpoint <url> <team>`. It starts from now: the roster comes from the server's roster snapshot and no old message is pulled. A server that lists no `roster-snapshot`, or holds none yet, gets a stated line and a full pull instead.
- First machine: `remote.sh connect --sync fetch --endpoint <url> <team>`.
- A team that already syncs: `remote.sh sync-mode <team> fetch`. Its cursor and binding are kept, and a running engine is stopped first. `remote.sh sync-mode <team> engine` goes back, and `remote.sh sync-mode <team>` shows the current mode.

### What runs when

- `remote.sh fetch <team>` is one round trip, then it exits. It takes one lock per team: when two run at once, one does the round trip and the other says it is busy (exit 75). It exits 3 when something is still queued, and 14 when `--bound <seconds>` ran out.
- `send.sh` on such a team runs one bounded round trip (10 seconds). It says `on the server` only when the server acknowledged the message; otherwise it says `queued on this machine, not sent yet: <reason>`, and the message goes out with the next round trip.
- `inbox.sh` fetches first (5 seconds). When the server cannot be reached, it shows what this machine already has and says so in one line.
- With agmsgd running and the sync mode set to `agmsgd` (see [Who runs sync](#who-runs-sync)), agmsgd runs one round trip per team when it starts and then about once a minute. Without that, run `remote.sh fetch <team>` from whatever wakes the host, for example a scheduler entry every few minutes. Sending and reading fetch for themselves either way, so a send is never a tick late. The scheduler never reads the inbox.

### Older messages

A team that started from now holds no history from before. `history.sh <team> --before` fetches one older page (up to 100 messages) from the server and lists it; run it again for the next page. It says `nothing older` once this machine holds the team's history from its first message, and says so when the rest is no longer on the server (the server's retention). It never moves the cursor, so new messages are not affected. Only the SQLite storage driver supports it today; another driver says so and changes nothing.

### Status

`remote.sh status` and `remote.sh sync status <team>` show, for such a team: that it syncs on demand, whether it started from now, the time of the last successful round trip (or `none recorded yet`), and how many messages are waiting to be sent (`nothing waiting to be sent`, or `not known yet` before the first round trip). `status --json` carries the same as `sync_mode` and `fetch`. When this machine cannot read that state, the line says why.

### Limits

- "From now" is as fresh as the roster snapshot. The machine that connected writes the first snapshot, and a fetch round trip rewrites it once the server is more than 100 messages ahead of it. Until then a new machine replays the messages since the snapshot, not an empty history.
- A server may cap the number of teams or devices (see the server's own limits); a request over a cap is refused and nothing changes.
- A message queued on this machine is sent by the next round trip from this machine. A machine that is off sends nothing.

## Who runs sync

Every connected team is synced by something. When agmsgd is running **and** the sync mode is `agmsgd`, agmsgd owns the round trip for every team, in either team mode. Otherwise a command run by the host does. agmsgd running alone is not enough: an install whose sync mode is `standalone` can still run agmsgd for notices, and agmsgd then neither runs engines nor ticks fetch teams. Delivery (waking the agent) is separate and stays with each agent's own channel.

| Host | agmsgd running, sync mode `agmsgd` | Team mode | Who runs the round trip |
|---|---|---|---|
| Mac or Linux desktop, Windows | yes (the default on a new install; an update hands an existing install over) | engine (default) | agmsgd keeps one engine per team |
| same | yes | on demand | agmsgd runs one round trip per team about every minute; send and inbox fetch for themselves |
| A machine without a service manager (minimal Linux, WSL2 without systemd), or you chose standalone | no | engine | the standalone engine, started with the session |
| same | no | on demand | `remote.sh fetch`, run by send, inbox and the host's own scheduler if any |
| Always-on host, as a system service | yes (`agmsg daemon enable`, and sync mode `agmsgd`) | on demand | agmsgd's tick; send and inbox |

### The mode

`remote.sh sync mode` prints it: `agmsgd` or `standalone`.

- A new install is set to `agmsgd`. An update hands an install that was on `standalone` over to `agmsgd` by itself and prints one line saying so. If agmsgd is not running yet, the update still finishes, the mode stays `standalone`, and the line says what is left (`remote.sh sync mode agmsgd` once it is up); the engines that run now keep running until then. A standalone that you chose with `remote.sh sync mode standalone` is kept by updates (the update says so and how to change it); to keep running the engines yourself, run that command once. `remote.sh sync mode agmsgd` ends that choice.
- `remote.sh sync mode agmsgd` hands the engines over. It stops each running engine and disables a launcher it owns, in a safe order, and prints what is left if a step cannot finish; run it again to finish. Under agmsgd mode an engine started any other way exits.
- `remote.sh sync mode standalone` goes back: agmsgd ends the engines it started, and you start them with `remote.sh sync start <team>`. The hand-over names any launcher it disabled, so you can re-enable it.
- `remote.sh sync status|start|stop|restart <team>` under agmsgd mode read agmsgd's state or leave it a request; they never start an engine themselves.

### A host with no user service manager

`agmsg daemon enable` chooses how agmsgd stays alive on its own: a system unit that runs as your user on Linux with a reachable systemd and root or passwordless sudo; otherwise `systemd --user`, launchd or the Windows task scheduler where they exist; otherwise it turns agmsgd on, starts it now, and prints the one line to put in the host's scheduler (a host with no scheduler either is restarted by the next session start, and the command says so). `--system` and `--user` force the first two and are not needed. Where the unit directory cannot be written even with sudo, it records Node and turns agmsgd on for this install, writes the unit it would use under the install's `run/` directory, and prints the commands an administrator runs to install it; the unit is not registered until then. `agmsg daemon disable` turns agmsgd off and removes a unit you can remove. If the unit is root-owned, it changes nothing and prints what an administrator runs to disable and remove the unit; run `agmsg daemon disable` again afterwards.

### Keeping agmsgd up on an always-on host

`agmsg daemon enable` chooses how agmsgd stays alive, in this order:

1. A unit that is already registered, of either kind, is kept as it is.
2. Otherwise, on Linux with a reachable systemd system manager and root or passwordless sudo (`sudo -n true`, never a prompt): a system unit.
3. Otherwise `systemd --user`, launchd or the Windows task scheduler, where they exist.
4. Anywhere else (a container with no service manager): agmsgd is turned on and started now, and the command prints the one line to put in the host's scheduler. The line runs at least every 5 minutes, starts agmsgd if it is dead and never reads the inbox. A host with no scheduler that can reach the machine (a container that is rebuilt and has no job runner) is told that the next session start restarts it: the agent runs `agmsg daemon start` first in every session. Messages arrive at once while the container and agmsgd are up, and otherwise at the next session that runs it.

The scheduler job runs with its own, often minimal, `PATH` (cron's default does not find `node` or `sqlite3` on many hosts), so the printed line sets it, with the directories of `node` and `sqlite3`. It looks like this for cron (the paths are quoted, so it runs as printed):

```
*/5 * * * * PATH='/usr/local/bin:/usr/bin:/bin:/home/you/.local/bin' '/home/you/.agents/skills/agmsg/scripts/agmsg' daemon start
```

On a host with the muse wake hook, the hook only wakes members registered with type `muse` on that host, so join the host's member with type `muse` (`join.sh <team> <name> muse "$(pwd)"`).

Either way, do not start a sync engine by hand on such a host; an on-demand team needs none.

When an older recovery copy has a team key, `pull` asks whether the server holds a newer confirmed copy. A newer copy is first fetched with this computer's existing device approval. If the server cannot be checked, an existing usable key and engine are kept; no approval page opens just because the server could not be reached. When the engine finds that it needs a newer key, text and JSON `remote.sh status` keep that state after it exits. Only an explicit key refusal asks for another approval. Run this installation's `remote.sh escrow-install <team>`: it asks once if needed, installs the authenticated bundle and reprocesses retained messages. Continuous sync resumes; an on-demand team keeps its next-fetch workflow. Existing keys and messages are kept.

## Extra: end-to-end encryption

The remote team's encryption choice is fixed by its first connect and cannot
be changed later. If you need an encrypted team, connect it with `--e2ee`:

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh connect \
  --endpoint https://<server-url> \
  --e2ee \
  <team>
```

If the team has no key yet, connect creates one and prints the mandatory backup
notice. On machine A, export one secret handoff bundle containing the confirmed
snapshot chain and every epoch identity:

```sh
bash ~/.agents/skills/agmsg/scripts/key.sh handoff <team> --out <bundle-file>
```

If a key rotation is still pending on machine A, handoff warns that the file carries the earlier confirmed key history. It does not include the pending key. Wait until the rotation is confirmed on that computer and export a new handoff before trying to read messages that use the newer key.

Transfer that bundle to machine B through a separate trusted channel. The
message server never distributes key material. Compare the displayed snapshot
digest over a separate live channel.

On machine B, pull with `--e2ee` as well when the server's address is an
internet `http://` one: a team being pulled has no binding yet, so the flag is
what says it is encrypted. The pull stops before fetching any message if the
server declares the team unencrypted.

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh pull \
  --endpoint http://<server-url> \
  --e2ee \
  <team>
```

After `pull` reports that the team is locked, machine B runs:

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh unlock <team> \
  --bundle <bundle-file> \
  --confirm-digest <verified-sha256>
```

`unlock` imports the identity, records the trust anchor, reprocesses quarantined
envelopes, and starts the encrypted sync engine. It is safe to repeat with the
same confirmed bundle. The bundle contains private keys: keep it secret and
delete the transferred copy when it is no longer needed.

Unlock finishes the key work, not the membership. Machine B still has no name in
the team, so return to [4. Join from machine B](#4-join-from-machine-b) and
carry on from there.

### Verifying a team's encryption state

Local behavior looks identical either way — `history`, `inbox`, and `send`
read and write exactly the same regardless of whether a team is encrypted.
**A readable local message history is not evidence that a team is
unencrypted.** Only the server side differs: an encrypted team's server rows
carry `cipher: age-v1` and hold sealed ciphertext, so `from`, `to`, and `body`
are not readable there.

To find out whether a given team is e2ee, ask the program rather than
inferring it from what you can read:

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh status <team>
```

For a connected team, the output includes an `encryption:` line reflecting
the binding's declared cipher, the server's write policy, and whether a
local key is present — possible values include `age-v1, ...`, `none` (in
either of its forms), or `required, no local key`. Read the line itself
rather than assuming a two-way encrypted / not-encrypted split. A
disconnected team's status has no `encryption:` line at all; reconnect
first.


When an encrypted team's engine is more than one pull page behind and messages are waiting to be sent, status shows its progress, for example: `reading earlier messages before sending: 12,000 of 30,000 read, 1 message waiting to be sent`. With no known total it says `12,000 read so far`. These entry counts start where this read began; entries also count joins and key changes. They are progress indicators, not a count of readable messages. The waiting count is only messages. A queued send shows the same reason while that engine is reading, without a completion-time promise.

`status --json` includes `read_before_send` with decimal-string `entries_read`, decimal-string or null `entries_total`, and integer `messages_waiting`. The engine updates its existing cycle stamp once per applied page and removes the progress before sending. No line is shown with zero waiting, for a one-page-or-smaller gap, for a plain team, for a stopped or replaced engine, or when the progress stamp is over five minutes old. Storage drivers without an exact queued count (currently JSONL) omit the progress rather than estimate it.

## Reference

### Network boundary

The reference profile has no authentication: reaching the server is the
permission. Anyone who can reach it and name a team can read that team's
remote stream. Keep it on a network you control, and use HTTPS for anything
leaving localhost. Encrypting with `age-v1`
([above](#extra-end-to-end-encryption)) keeps envelope contents from the
server; it does not replace the boundary.

The Compose stack publishes its port and ships a development password in
`compose.yaml`. Change that password and terminate TLS in front of the service
before this reaches a network you do not control — see
[`server/README.md` → Compose configuration](../server/README.md#compose-configuration).

### Terminating TLS with a private CA

If the reverse proxy in front of the server carries a certificate from a CA
that is not publicly trusted (a self-signed cert, or a CA of your own),
point every `remote.sh` invocation at it with `CURL_CA_BUNDLE=<path-to-ca.pem>`.
`connect`'s own request goes through curl, which reads that variable
directly; the persistent sync engine, `pull`'s team lookup, and pull's own
message-page fetching are all Node processes started through
`remote-sync.sh`, which passes the same `CURL_CA_BUNDLE` value on to Node
as `NODE_EXTRA_CA_CERTS` when Node's own variable is not already set.
Setting `CURL_CA_BUNDLE` is enough for all of these; set
`NODE_EXTRA_CA_CERTS` yourself only if Node needs to trust something curl
does not.

This is per-invocation, not remembered by the team's remote binding:
`CURL_CA_BUNDLE` needs to be set in whatever shell runs `remote.sh`,
including a later `remote.sh sync start <team>` after the engine crashes or
the machine reboots — not only the shell that ran the original `connect`.
When agmsgd runs the engine (1.10 and later), it uses the CA file paths that
`connect` or `sync start` recorded for the team, so an engine it restarts, or
starts again after a reboot, trusts the same CA without the variable being set.

### Using your own database instead

If you already run PostgreSQL, start the server from source against it. The
commands live in [`server/README.md` → Run from
source](../server/README.md#run-from-source), which is the one place they are
written down.

Either way the server applies its own migrations at startup, so there is no
schema step to run first.

### Install on machine B

Use the standard installation entry point:

```sh
npx agmsg
```

### Connect machine A

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh connect \
  --endpoint https://<server-url> \
  <team>
```

### Resolve the team store

```sh
bash ~/.agents/skills/agmsg/scripts/api.sh get teams <team> store
```

### Pull on machine B

```sh
bash ~/.agents/skills/agmsg/scripts/remote.sh pull \
  --endpoint https://<server-url> \
  <team>
```

### Client commands: send and verify

```sh
bash ~/.agents/skills/agmsg/scripts/send.sh \
  <team> <from> <to> "hello from machine A"

bash ~/.agents/skills/agmsg/scripts/history.sh <team> <to>
```

### Use a separate install for testing

To keep a test separate from an existing install, clone the repository and run
this from the checkout root:

```sh
bash install.sh --cmd agmsg-test
```

That install's commands are under `~/.agents/skills/agmsg-test/scripts/`.

For the single-machine, two-install rehearsal, see
[Try it on one machine](design/remote-sync.md#try-it-on-one-machine).

**Separate the install, not just the environment.** It is tempting to fake a
second machine with `AGMSG_SYNC_CONNECTION_DIR`, `AGMSG_STORAGE_PATH` and
friends, pointed at one install. That separates less than it looks like it
does, and the part it misses fails quietly:

- Five files under `scripts/` read `AGMSG_SYNC_CONNECTION_DIR`: `remote.sh`,
  `remote-sync.sh`, `key.sh`, `internal/migrate-team-store.sh` and
  `internal/remote-sync.mjs`. Connection state does move.
- `send.sh`, `history.sh`, `team.sh` and `inbox.sh` do not. They resolve the
  team config from the install directory — `team.sh` reads
  `$SCRIPT_DIR/../teams/$TEAM/config.json` — so both "machines" share it.

The result is a second machine that writes into its own store and can read its
own history, while the config the sync engine works from belongs to the first
one. Symptoms seen: `team.sh` answering `Team not found`, the roster driver
failing on a path under the first install, and a sync engine reporting
`push.prepared count:0` forever while local sends land in the local store.

A real second machine is a separate install, so test one that way: run
`install.sh --cmd agmsg-test` (or copy the checkout) and give each machine its
own directory. #610 fixed one instance of this — the roster driver was not
handed its file — but it was one instance, not the class.

### Back up before connecting

If you want a rollback copy, do this before step 2:

Here `<storage>` is the install root, normally `~/.agents/skills/agmsg`.

1. Back up `<storage>/db/messages.db` and the entire `<storage>/teams/` directory.
2. To restore, run `bash <storage>/scripts/delivery.sh stop`, then
   `bash <storage>/scripts/remote.sh disconnect <team>`.
3. Copy both backups back to their original paths.
4. Delete `<storage>/db/teams/<team>/`, then restart your normal delivery mode.

### Known limitations

- **Read state for members who joined after the first connect.** The server's
  member list is the roster sent when the team was first connected; later joins
  and leaves travel encrypted, so the server never learns them. Read positions
  are synchronized only for members on that first roster. A member who joined
  later and reads on more than one machine sees messages it already read
  elsewhere as unread; on a single machine it is not affected. Tracked in #2136.
