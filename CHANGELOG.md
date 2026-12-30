# Changelog

All notable changes to this project are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.10.2] - 2026-12-30

### Fixed
- install: a bare `npx agmsg`, the first command in the README, on agmsg.cc and in the guides, installs agmsg again on a machine where it is not installed. Since 1.6.0 it printed the usage, exited with status 2 and installed nothing. With an install already on the machine (the default one, one made with `--cmd`, or a damaged one) it prints the usage as before and changes nothing. The usage and the "not installed" lines now name `npx agmsg install` (#2525)
- sync: a member refused for too many exact reads is sent again by itself once the held message is read (#2470)
- sync: the engine lock no longer replaces a lock path that is gone; only the same unreadable file is removed (#2469)
- Codex: a seat that holds no actas lock, or whose command line carries flags, is found and its own pane is proven (#2476, #2480)

### Changed
- ext-tool: before the first send to an ext-tool member, the skill text says to read the tool's usage notes with `ext-tool.sh usage`, and `team.sh` shows that exact command under the member's row. Nothing is refused, and `--json` is unchanged (#2526)

### Documentation
- README, docs and site text brought in line with 1.10.1 (#2473)

### CI
- macOS test shards run daily, on the release pull request and with the macos label (#2471)

## [1.10.1] - 2026-12-29

### Fixed
- sync: sending no longer stalls on a team with a long history. In 1.10.0 the sync engine's read-state step slowed down as a team's history grew, whenever a member had an unread message of its own: about 5 s per cycle at 2,000 messages, and with tens of thousands of messages a cycle could run for minutes, during which nothing was sent (8 to 11 minutes on Windows and 4 minutes on a Mac at 48,500 messages). No message was lost; each one went out once the cycle finished. That step now takes about a second at 48,500 messages (#2457)
- install: an update no longer pauses for minutes on Windows. Before overwriting its scripts, the installer backed up each changed file by comparing every shipped file one at a time; on Windows those few hundred process starts took 559 of the 604 seconds of a measured update, with agmsg stopped. It now finds and copies the changed files in a handful of steps (about 10 s down to under half a second for that step on a Windows runner), and backs up the same files. The new installer runs this step, so the update to 1.10.1 itself is already fast (#2461)
- sync: fewer process starts in the read-state step of a cycle that has something to do (#2450)
- sync: a "sync is down" notice left by an engine that was stood down is cleared by the next cycle that completes, instead of staying until a restart (#2416)

## [1.10.0] - 2026-12-27

### Upgrade notes
- If you sync a team with a server, agmsgd now runs its sync engine. The update moves the engines that agmsg started itself under agmsgd and says so in one line, with the command to go back (`remote.sh sync mode standalone`). If agmsgd was not running, the update starts it for this and says so; it is not registered to start at login.
- A sync engine run by your own systemd user unit (`agmsg-remote-sync-<team>.service`) keeps its team: the update starts that unit again if it was running (it never enables, disables or edits it), and when agmsgd starts at login it waits up to a minute for the unit's engine before running the team itself. An engine you start some other way, such as from cron or a script, stops at the update as in 1.9; agmsgd then runs that team, and the update says so.
- `remote.sh sync start`, `stop`, `restart` and `status` work as before. With agmsgd they act on the engine agmsgd runs.
- While agmsgd runs a team, a sync engine started for that team some other way stops, with a line that names agmsgd and the command to switch back.

### Added
- agmsgd supervises the sync engines, one per connected team, and restarts one that stops (#2356, #2362)
- An update hands a running sync engine over to agmsgd (#2367)
- New installs start with agmsgd running the sync engines (#2394)

### Fixed
- An update no longer leaves agmsgd stopped: whatever it stopped, it starts again, and if agmsgd is still stopping it waits for it first. If the start fails, or the update cannot read whether agmsgd should run, the update, the next session and the next `send` say so, with the one command to run (#2376, #2394, #2400, #2427)
- After the computer restarts, opening a session brings agmsgd and the sync back without a word, as starting a session did in 1.9. A second session opened at the same moment does not start another one, and agmsgd that you turned off stays off (#2394, #2398, #2400)
- Sending while sync runs on a large message store is fast again: on a 600 MB store the slowest send went from 1.8 s to about 0.3 s. An idle team no longer holds the store each cycle, and members who never read no longer slow every cycle (#2395, #2397, #2403, #2406)
- sync: a legacy message that cannot be sent no longer stops later pushes for its team from the second cycle on (#2399)
- sync: when jq is missing, `remote.sh pull` refuses up front and names jq with the install line, and `connect` and `sync start` say the engine cannot sync without it (#2400)

[1.10.2]: https://github.com/fujibee/agmsg/compare/v1.10.1...v1.10.2
[1.10.1]: https://github.com/fujibee/agmsg/compare/v1.10.0...v1.10.1
[1.10.0]: https://github.com/fujibee/agmsg/compare/v1.9.6...v1.10.0

## [1.9.6] - 2026-12-24

### Upgrade notes
- Codex: the first Codex start in each project after the update rewrites the agmsg entries of that project's `.codex/hooks.json`. Other entries in the file are kept. This happens on every platform. On Windows it is what puts the byte-copy fix below into effect.
- agmsgd: a seat that agmsgd refuses now shows up where you look. After the update, doctor, the seat's own session start, `agmsg delivery status` and the `send` notice may name a seat that has been refused for a while without anyone seeing it. Each line says how to recover (usually `/agmsg actas <agent>` in that seat's session).

### Fixed
- agmsgd: a seat that agmsgd refuses is never silent. Every refusal reason in the Claude Code and Codex queues now writes the same down record a missing destination already wrote, after the same 10 minutes. Doctor, the seat's own session start, `agmsg delivery status` and senders read that record, and each record names its fix. A session whose recorded project is a subdirectory of the registered project is accepted instead of refused, and the Claude Code session start corrects a record that names another project (#2319)
- agmsgd: a seat removed from the roster takes its down record with it, so doctor and senders stop naming a seat that no longer exists. A seat of a team whose roster cannot be read keeps its record (#2326)
- Codex (Windows): the hook copies its output as bytes, so non-ASCII text, such as an agent name or a message in Japanese, reaches Codex intact on a console that uses code page 932 (#2322)
- grok: on Linux with grok 1.0.100, a session whose recorded start time is in clock ticks is recognized as the same process, so its pane is recorded again instead of `unknown` (#2225, contributed by @joelmitz)
- session start and the skill: the hints name the doctor script by its path (`bash <install>/scripts/doctor.sh`) instead of `agmsg doctor`, which the CLI does not accept (#2323)
- sync: an idle sync engine skips the push preparation again. The check now uses a fingerprint of what the push reads, and that fingerprint does not change between cycles when nothing new is waiting (#2183)
- remote: `status --json` shows a team's endpoint as scheme, host and port, like the text `status` (#2171)

### CI
- a push to `main` runs no tests; the pull request and the daily full run cover it (#2172)
- the daily full run is re-run once when a job never got a runner (#2222)

[1.9.6]: https://github.com/fujibee/agmsg/compare/v1.9.5...v1.9.6

## [1.9.5] - 2026-12-02

### Fixed
- sync: a store first synced with 1.7.2 or earlier and upgraded to 1.7.3 through 1.9.4 could hold the store's write lock for minutes on every sync cycle, so sends failed with `database is locked`. Preparing read state now looks up the store's held messages through their sequence index, and takes well under a second on such a store (#2148)
- actas: an `actas` typed in a seat's own pane takes that pane over again. An older placement record for the pane, including the same seat's record from another team, is replaced and reported as `placement=replaced` instead of leaving the pane unrecorded (#2139)
- sync: the sync engine logs `roster.incomplete` once when the set of missing members appears or changes, and one `roster.caught-up` line when it clears, instead of repeating it every cycle (#2157)

[1.9.5]: https://github.com/fujibee/agmsg/compare/v1.9.4...v1.9.5

## [1.9.4] - 2026-12-01

### Fixed
- remote: an encrypted (age-v1) team on an `http://` endpoint syncs again, whatever the address. Its message bodies are sealed before they leave the machine, so `connect --e2ee`, the sync engine and `set-endpoint` accept any `http://` address for it; plaintext teams keep the address rule, including the Tailscale addresses. `install --update` starts again the sync engine of an encrypted team that stopped for its `http://` address, so nothing has to be typed (#2133)

### Added
- remote: `pull --e2ee` pulls an encrypted team from an internet `http://` address. The pull stops after the team snapshot, before any message is fetched, if the server declares the team unencrypted (#2133)

[1.9.4]: https://github.com/fujibee/agmsg/compare/v1.9.3...v1.9.4

## [1.9.3] - 2026-11-30

### Changed
- remote: the plaintext-address rule is decided by the address alone, before any request, for `connect`, `pull`, `set-endpoint` and every sync cycle, and for every team, encrypted or not. `http://` is accepted to a local, LAN or Tailscale address (loopback, 10/8, 172.16/12, 192.168/16, link-local, `fc00::/7`, `100.64/10`, `*.ts.net`); any other `http://` address is refused with the reason. **Upgrade note:** an encrypted (age-v1) team that an earlier version connected to an internet `http://` address stops syncing; `remote status` shows `last fatal: connected team endpoint is refused`. Move it with `remote.sh set-endpoint --endpoint <url> <team>` to an `https://` address or a local or tailnet one (#2111)
- remote: plaintext `http://` to a Tailscale address (`100.64/10`) or MagicDNS name (`*.ts.net`) is accepted (#2112)

### Fixed
- remote: on a team with many members and a large history, the sync engine no longer holds the message store long enough to make `send` fail with "the message store is busy". Each cycle's read-frontier step took members x messages (about 8 s at 64 members and 48,766 messages) and now takes a fraction of a second, with the same frontiers (#2119)
- seats: a seat that proves it is itself puts its own registration, project hook and delivery state right (#2102)
- agmsgd: one record decides whether a Claude Code seat can be reached, and a seat with none repairs itself (#2097)
- where: `where <team> <member>` is refused instead of answering with this session's own placement (#2100)
- uninstall: asks before removing anything, and changes nothing without a yes (#2057); after a full removal the emptied state directory is removed too (#2077)
- install: a relocated install stays off the real Codex config (#2071)
- Codex: a sandboxed seat's pane is recorded from agmsgd, and slow-launch TUIs are found (#2052)
- the agent is told to show the locate token, and waits for a session rename to land (#2068)
- grok: a session's leader connection is found on Linux hosts that hide socket addresses (#2107)
- antigravity: the idle placeholder is recognized in 24-bit gray (#2104)
- server: the build replaces dist/migrations instead of copying into it (#2094)
- tests: a fixture never inherits the developer's terminal or agent session (#2103); remote_sync_engine.test.mjs says why it ended when it ends early (#2101); the #1941 launcher is signalled only after `sync start` has returned (#2073); the #2030/#2035 connect tests stop the sync engine before rewriting the roster journal it appends to (#2122)

[1.9.3]: https://github.com/fujibee/agmsg/compare/v1.9.2...v1.9.3

## [1.9.2] - 2026-11-27

### Fixed
- install: the install manifest records its file list as a JSON array on every SQLite version, so agmsgd starts again with sqlite3 3.54.1 or newer (on Windows, what `winget install SQLite.SQLite` installs today), where it crashed with `manifest.files.find is not a function` (#2017)

[1.9.2]: https://github.com/fujibee/agmsg/compare/v1.9.1...v1.9.2

## [1.9.1] - 2026-11-26

### Fixed
- agmsgd (Windows): when a running Claude Code session has moved to a new messaging pipe, agmsgd finds the current pipe from the session's file and delivers there, instead of retrying the old one on every poll (#2042)
- team list (Windows): native Windows Python can open the team config paths, so `agmsg team list` no longer skips every team with "could not read config" (#2040)
- agmsgd (Windows): a reused pid no longer reads as the running agmsgd; the pid's start time is checked against the owner's claim time, so `agmsg daemon start` starts a new one after the node was killed (#2045)
- agmsgd: a heartbeat left by a killed executor no longer reads as running, so `agmsg daemon start` starts a new one (#2038)
- agmsgd: `daemon start` reports running only for an owner that started after it; on Windows it says when no one is signed in (#2026)
- agmsgd: the socket and the owner's heartbeat are checked before a restart, so a second agmsgd is not started next to a live one (#2023)
- remote: connect reports roster, name and server-instance drift and continues; members are matched by id (#2036)
- remote: connect adopts its own registration after the roster changed, on the journal's evidence (#2031)
- Codex bridge: workspace roots are passed as physical paths, so a symlinked state directory no longer breaks the seat's shell (#2021)
- antigravity: turn delivery rules carry the always-on trigger (#2019)
- install: the install.db meta read has a busy timeout (#2020)
- tests: the busy-timeout tests hold the sqlite3 lock through a coprocess so they run on Windows (#2041); the rotation look-ahead test pins its decrypt concurrency (#2032)
- CI: the full suite runs on the release pull request and daily; pull requests run only what their changes reach (#2027)

[1.9.1]: https://github.com/fujibee/agmsg/compare/v1.9.0...v1.9.1

## [1.9.0] - 2026-11-24

### Added
- Desktop apps: Claude Code in the Claude desktop app's Code tab (Local sessions) and Codex in the Codex desktop app join a team as seats. agmsgd delivers to them even while the conversation is idle: Claude Code through the session's cross-session socket, Codex through the Codex queue with the thread and profile recorded by actas. Verified on macOS (#2016, #2025)

### Changed
- actas: in a desktop app, running actas in a new chat takes the role over and delivery moves to that chat; without it, delivery stays with the old chat. A terminal seat still refuses a role held by another live session (#2016)

### Fixed
- delivery: `agmsg delivery agmsgd` for Codex and the other types prints only the agmsgd result, not the monitor-mode setup and shim advice (#2016)
- team: a Codex desktop app seat shows identity, CLI session and reach as n/a, the same as a Claude Code desktop seat (#2016)
- remote: unlock reprocessing decrypts a few messages at once and reads a page's local ids in one call (#2022)
- input-box: a labeled Claude Code top rule is paired with the full-width bottom rule (#2005)
- scripts: grep -q input is read without a pipe, so a skipped match cannot change a result (#2011)
- tests: AGMSG_HOME and AGMSG_INSTALL_HOME are cleared, and a test that changes the real state directory fails (#2008)
- CI: a rerun runs only the tests the earlier attempt did not pass (#2010)

[1.9.0]: https://github.com/fujibee/agmsg/compare/v1.8.2...v1.9.0

## [1.8.2] - 2026-11-21

### Fixed
- grok-build: agmsgd reaches every grok opened with use_leader, not only the first one; a grok attached to an earlier grok's leader is reached through that leader's socket, and status describes leader mode correctly (#1998)
- grok-build: a grok opened with --resume or --continue is reached as soon as it opens; a grok opened plainly is reached after its first turn, because its welcome screen does not show a received turn, and status says so until then (#1999)
- grok-build: the pane of a grok attached to an earlier grok's leader is taken from that grok's own TUI; when it cannot be determined, no pane is recorded and status gives the reason and how to recover (reopen it and run actas, or open it with spawn) (#2002)
- terminal-poke: an agent opened by hand (without spawn or actas) is reached when agmsgd finds exactly one pane running that agent's CLI in the project; with more than one, nothing is delivered and status lists the candidates. Status on a fresh install no longer looks like a failure before the first message (#2000)
- delivery: a seat records one delivery mode, the one chosen with `agmsg delivery` (agmsgd when none was chosen and agmsgd is on), and status and the team listing show it for every type. On an agmsgd seat, watch.sh starts no Monitor and says why in one line, and the Antigravity and Grok skills no longer start one (#2001)
- tests: the terminal driver ABI test accounts for the new pane-enumeration op, which takes no pane id and which tmux does not have by design (#2003)

[1.8.2]: https://github.com/fujibee/agmsg/compare/v1.8.1...v1.8.2

## [1.8.1] - 2026-11-17

### Fixed
- agmsgd: an agmsgd started by launchd finds herdr and tmux, so terminal-poke reaches the panes (#1988)
- grok-build: a seat with more than one registration names the reason in status, and agmsgd is offered to grok-build and terminal-poke types (#1989)
- grok-build: a TUI running with use_leader is reached through the leader socket of its own child (#1991)

[1.8.1]: https://github.com/fujibee/agmsg/compare/v1.8.0...v1.8.1

## [1.8.0] - 2026-11-17

### Added
- agmsgd: a grok-queue native delivery channel for grok-build (#1979)
- agmsgd: a terminal-poke delivery channel for types with no native channel (#1973)

### Changed
- install: the Antigravity TUI shim is no longer placed (#1967)

### Fixed
- actas: a seat that proves its own pane replaces a stale record there; otherwise it says why the pane was not recorded (#1980)
- Terminal: when tmux and herdr are nested, the innermost one names the pane (#1982)
- remote.sh: the sync engine starts in its own session, so it outlives the command that started it (#1964)

[1.8.0]: https://github.com/fujibee/agmsg/compare/v1.7.4...v1.8.0

## [1.7.4] - 2026-11-15

### Fixed
- send: a failed write says why and exits non-zero instead of failing silently; the quarantine cleanup is bounded by time so it no longer holds off other writers (#1975)

[1.7.4]: https://github.com/fujibee/agmsg/compare/v1.7.3...v1.7.4

## [1.7.3] - 2026-11-14

### Added
- install.sh / uninstall.sh: AGMSG_INSTALL_HOME relocates per-agent writes off $HOME (#1951)

### Fixed
- Remove sync_quarantine rows that only repeat a stored message (#1968)
- install.sh / uninstall.sh: name the real location when AGMSG_INSTALL_HOME is set (#1958)
- Daemon state: do not offer an old start refusal as the reason, and name the evidence (#1972)

[1.7.3]: https://github.com/fujibee/agmsg/compare/v1.7.2...v1.7.3

## [1.7.2] - 2026-11-10

### Added
- Add a shared record for a component that is down or degraded (#1893)

### Fixed
- CR strip only where sqlite3 emits CRLF (config/roster readers); keep and show a body with a NUL byte (#1944)
- Make an enabled intent recoverable beyond the installer's one restart attempt (#1904)
- Fix #774 sync-autostart (and down_notice) going dead under agmsgd/Codex (#1946)
- One row the wire cannot carry no longer stops the rest of the push (#1943)
- Carry a message body to the other machine as the same bytes (#1940)
- Delivery paths: a message body with invalid UTF-8 no longer stops anything; CR strip only on Windows (#1938)
- JSON-escape backslash and double quote instead of rewriting them (#1929)
- Codex bridge launcher: stop starting a bridge that only ever ends at once, and say so (#1924)
- Keep delivering when an update leaves the watcher on older code (#1901)
- Stop agmsgd's restart burst cap from giving up permanently (#1896)
- Keep the watcher up when a store read fails or a cursor is stuck (#1895)
- An unreadable pid check is unknown, not an ended Claude Code session (#1931)
- Never publish a bare unix:// app-server address; stop a bridge launch that cannot work (#1920)
- Codex SessionStart: do not start the direct bridge while agmsgd delivers (#1927)
- Find a live Claude Code seat again when its recorded socket is gone (#1916)
- Do not report a never-bound local team as connected but not syncing (#1914)
- Install --update: stop a running agmsgd and confirm it is gone before replacing any script (#1878)

### Changed
- Keep an install's runtime state outside the directory Codex watches (#1928)
- Keep seat state in memory, not in install.db (#1911)
- Codex bridge: date every log record, stop copying the agent's reply into it, keep the log to about a megabyte (#1925)

[1.7.2]: https://github.com/fujibee/agmsg/compare/v1.7.1...v1.7.2

## [1.7.1] - 2026-11-03

This release keeps agmsgd running through changes it used to stop for. A file added, edited or removed under the installed `scripts/` no longer stops agmsgd or the remote sync engine; they leave only when an update replaces the install record, and `agmsg daemon status` shows what differs while they keep running. On Linux, agmsgd identifies the boot by the kernel's boot id, so a clock step (WSL2 after the host sleeps) no longer makes a running agmsgd read as stopped. Update to get both; nothing else is needed.

### Fixed
- agmsgd and the remote sync engine no longer stop when a file under the installed `scripts/` is added, edited or removed; they step aside only when an update replaces the install record. `agmsg daemon status` lists the files that differ from the record and says agmsgd keeps running. A watcher re-executes only after an install finishes (#1864, #1870)
- agmsgd starts even when `scripts/` differs from its install record, and says what differed (#1850)
- Linux: agmsgd uses the kernel boot id, so a clock step after a host sleep or time sync no longer reports a running agmsgd as stopped; on WSL the start-time check against pid reuse is skipped (#1853)
- Linux: the agmsgd systemd unit gets a PATH that reaches sqlite3 and Node (#1844)
- agmsgd finds Node from the path recorded at install first, then `AGMSG_NODE`, then `PATH` (#1818)
- A project on agmsgd never falls back to the Monitor, and `actas` no longer suggests it there (#1811, #1812, #1820)
- A Codex seat under the shared Codex app-server finds its own terminal pane from its thread instead of the pane named in the server's environment; when its pane cannot be proven, nothing is written to another seat's pane (#1862)
- A resumed session can take back its own seat lock (#1808)
- Process command lines are read with `ps -ww`, so a narrow terminal cannot truncate them (#1813)
- `check-inbox.sh` reports an unregistered agent type instead of exiting silently (#1832)
- `plugin remove` names the members still joined and says why they stop answering (#1834)
- A failing optional setup step no longer stops install or update (#1840)
- Install and update no longer announce the Codex shim on every run (#1816)
- Remote sync: the seal request is decoded once, not per chunk; idle cycles skip driver preparation and back off when quiet; a `jq -b` probe that cannot run is told apart from one that lacks `-b` (#1852, #1837, #1825)
- A stopping watch says so when agmsgd cannot yet address the session (#1854)
- A seat restored with `actas`, a spawned seat or a rejoin no longer asks about delivery again; the choice is offered only on a first human join, and a running agmsgd is kept (#1873)
- A resumed Claude Code session that cannot tell which seat it is shows the "pick your seat" list on every prompt until a seat is chosen, instead of once; no watcher is started and no message is read meanwhile. A project picks this up after its delivery mode is set again (#1869)
- Codex: `agmsg delivery turn` writes the PostToolUse hook even when the Codex version cannot be read. When agmsgd cannot tell whether the previous executor is still running, the refusal explains the risk and the recovery: `agmsg daemon stop`, confirm it stopped, then `agmsg daemon start` (#1866)

### Changed
- With agmsgd on and no Codex project on the Monitor, the `~/.agents/bin/codex` shim this install owns is removed, and Codex runs as the plain binary. `agmsg daemon disable`, or choosing the Monitor for a Codex project, puts it back. Windows keeps the shim, which adds `--no-daemon` on an elevated shell (#1865)

### Added
- The `app-addon` member type (data only), used by the desktop app's add-ons (#1860)

### Documentation
- SKILL.md says what an agmsgd notice asks the agent to do (#1831)

[1.7.1]: https://github.com/fujibee/agmsg/compare/v1.7.0...v1.7.1

## [1.7.0] - 2026-10-27

This release adds plugins from GitHub: `agmsg plugin install <owner>/<repo>` adds a third-party ext-tool, terminal or agent type after showing you every file it can run (and, in chat, offering to have the agent read them first), and keeps it pinned to the commit you approved. It also hardens remote sync against compressed responses from a sync server (CVE-2026-111497); if you use remote sync, update.

### Security
- Remote sync asks sync servers for uncompressed responses and refuses any other `Content-Encoding` before reading the body, so a compressed response never reaches Node's decoders (CVE-2026-111497, Brotli decoder out-of-bounds write). This protects only agmsg's own remote sync; update Node.js itself to 22.23.4, 24.22.1, 26.12.1 or later. CI and the release job use the newest Node 22 patch (#1774, #1766)

### Added
- Plugins from GitHub: `agmsg plugin install | update | remove <owner>/<repo>[@<ref>]`. Install shows the commit, the drivers it adds and every file that can run, and installs only after you confirm. Each install is pinned to its commit; `update` shows what changed and asks again, and nothing updates on its own. A plugin driver that replaces a built-in needs `--override` (#1702, #1703, #1713, #1783)
- Before you confirm an install or update in chat, the agent offers to read the files that will run, from a review copy of the exact commit shown, and reports what it finds. The confirmed install refuses to proceed if the fetched files differ from the copy that was read (#1794)
- `agmsg plugin` is a verb of the `agmsg` command, and `/agmsg plugin` walks through install and update in chat (#1746, #1703)
- One repository is one plugin: `name` in `agmsg-plugin.conf` is required, and `plugin install` ends with the next step for each new driver, including its `SETUP.md` and, for an ext-tool with setup, the save step before join (#1783, #1785, #1787, #1802)
- ext-tools resolve through the driver registry like the other plugin axes; the smallest ext-tool is `tool.conf` plus a `handle` script (#1700, #1784)
- Install and update warn when a new built-in is now replaced by a trusted plugin, and name the command that brings the built-in back (#1748)

### Fixed
- agmsgd: one unusable team no longer stops every team's notices (#1773)
- `agmsg daemon enable` keeps an agmsgd that is already running (#1776)
- agmsgd advises `install --update`, not `daemon start`, on a digest mismatch (#1769)
- Windows: agmsgd registers a per-user task that runs without a console window (#1771)
- Windows: UCRT64 and CLANG64 shells are recognized, and npm's extensionless Codex shim is accepted (#1772, #1768)
- A reused bridge PID is treated as a stopped bridge (#1767)
- Reading another agent's `history` no longer moves that agent's pane record to the reader's pane (#1770)
- `inbox` and `history` show a multi-line body as lines instead of a literal `\n` (#1786)
- Hints for an install with a different `--cmd` name use that install's own command (#1779)
- `install --update --cmd <name>` no longer takes over the shared Codex shim from another install on its own (#1790)
- Plugin and driver names with uppercase letters are refused on macOS too, where bash 3.2 under a UTF-8 locale let them through (#1793)

### Documentation
- `docs/plugins.md` and `docs/plugins.ja.md` describe installing plugins from GitHub (#1703)

## [1.6.1] - 2026-10-25

This release fixes agmsgd notices that could stop and never resume. If you turned agmsgd on in 1.6.0, update; nothing else is needed, and agmsgd restarts on the new code by itself. If agmsgd is off, it stays off, and the recommended setting is unchanged: agmsgd, chosen with `/agmsg delivery`.

### Fixed
- agmsgd treats a notice as delivered once it is sent: a successful `codex queue` call for Codex, or a successful socket write for Claude Code. It no longer reads either tool's internal session files to confirm the notice was seen, and no longer withholds later notices while such a check is unanswered. The next notice goes out when new unread messages arrive; a failed send records its reason in `agmsg daemon status` and is retried (#1743, #1744)
- One stuck check can no longer stop agmsgd notices for every session. Each poll, channel and session has a time limit; work that exceeds it is abandoned with its reason shown in status, and the poll moves on. `agmsg daemon stop` and SIGTERM finish even while a poll is stuck (#1754, #1762)
- agmsgd.log records delivery events (notices sent, failures, expired attempts, session state changes and overrun polls), never message bodies, and is size-bounded (#1755, #1762)
- Windows: Codex sessions keep receiving notices when the start time of the `codex queue` child process cannot be read, for example when PowerShell is blocked or `pwsh` is not installed (#1731, #1734)
- Install, update and uninstall write to the Codex profile selected by `CODEX_HOME` instead of always `~/.codex/config.toml`, and use native `C:/` paths on Windows (#1718, #1738)
- A closed Claude Code session is no longer reported as addressable; `agmsg daemon status --all` lists sessions that cannot be reached (#1732, #1737)
- `actas` says why a Claude Code session stayed on the Monitor instead of agmsgd (#1733, #1740)
- `inbox` and `history` refuse an unknown team instead of reporting an empty inbox (#1714, #1739)
- herdr: existing agent names are kept when a pane is named (#1676)

### Changed
- `install --update` copies CHANGELOG.md into the install directory and ends with one line asking the running agent to re-read the skill and tell you what changed in this version and which settings it recommends (#1741, #1742)

[1.7.0]: https://github.com/fujibee/agmsg/compare/v1.6.1...v1.7.0
[1.6.1]: https://github.com/fujibee/agmsg/compare/v1.6.0...v1.6.1

## [1.6.0] - 2026-10-23

### Added
- agmsgd beta: an opt-in, per-machine resident service that delivers new-message notices to Claude Code and Codex sessions, controlled with `agmsg daemon start | stop | status | enable | disable`. It registers with launchd on macOS, `systemd --user` on Linux and Task Scheduler on Windows (Claude Code 2.1.302 or later on Windows). Nothing changes until you turn it on (#1529)
- The delivery choice after joining a team, and `/agmsg delivery` (`/agmsg mode` keeps working as an alias), offer agmsgd first as the recommended option, then `monitor (legacy)`, `turn`, `both` and `off`, for Claude Code and Codex alike. Where agmsgd cannot run on a machine, it is not offered and the reason is shown. Choosing `monitor (legacy)` keeps agmsgd away from that project (#1529)
- Install and update never ask and never enable agmsgd. They end with one line on how to turn it on, and the first session after an update shows a one-time notice. An update steps a running agmsgd aside and restarts it on the new code (#1529)

### Fixed
- Windows remote sync survives SSH disconnects and power loss, and the setup temp directory no longer leaks into the sync engine (#1529)
- Lock directories work on systems whose `mkdir` reports success for an existing directory, such as Ubuntu 26.04 (#1529)
- Refresh vulnerable dependencies, keeping @types/node on Node 22 (#1673)
- Avoid renaming the caller during proxy registration (#1672)
- Keep JSON arrays as arrays when a subquery result is written with json_set (#1661)
- SQLite 3.53.4/3.54.0 CLI compatibility for init rollback and busy diagnostics (#1654)
- Accept Codex's typing-state footer as a live widget (#1629)
- Raise the ext-tool timeout to 30s (#1628)
- Carry a member's placement record to the new name (#1625)
- Preserve the caller's Codex profile (#1624)
- Use CLAUDE_PID as the Claude Code agent pid (#1622)
- Remove the two temp files once the slow child finishes (#1580)
- Leave no window between taking a registry lock and recording its holder (#1592)
- Read the owner start time with LC_ALL=C so non-English locales can spawn (#1593)

### Performance
- Skip unchanged idle cursor consumption (#1652)
- Start a handful of processes per call instead of about 40 (#1630)
- Skip needless delivery status and set monitor at launch (#1627)

### Documentation
- README (English and Japanese) and the reference docs describe agmsgd and the `monitor (legacy)` naming (#1529)
- Add recovery steps to 1.5.3 for machines already affected by the temp-file leak (#1581)

[1.6.0]: https://github.com/fujibee/agmsg/compare/v1.5.3...v1.6.0

## [1.5.3] - 2026-10-05

### Added
- Sessions in the Claude desktop app (Code tab) and the Codex desktop app are recognized as desktop seats: team status shows them as such, and they are never recorded against a terminal pane. Message delivery is unchanged. (#1563, #1565)

### Fixed
- Remote sync no longer leaves a small temp file behind for every message it applies; on a long-running synced team these filled the temp directory (on Linux tmpfs, until it ran out of inodes) (#1572)
- `install --update` removes the temp files leaked before this fix, and `doctor` reports them (`doctor --fix` removes them) (#1575)
- Stop treating a missing TaskList entry as a failed watch (#1571)
- Drop the previous name's placement record for this pane on a switch (#1568)
- End the Claude Code watch at 1750 seconds, not 1790 (#1561)
- Break a registry lock only when its recorded holder is gone (#1556)

### Documentation
- Ask before creating a team when remote is in use; point at delete and update (#1574)

### If you use remote sync and are already affected
Check whether you use remote sync: `~/.agents/skills/agmsg/scripts/remote.sh status` lists each team, and only teams shown as `connected` are affected.

If your temp directory is already full (on Linux, commands fail with "No space left on device" even though the disk has room), free it before updating. This removes only files that match the leaked files exactly: directly in the temp directory, named `tmp.` plus 10 characters, exactly 3 bytes containing the line `ok`, and older than 10 minutes:

```sh
find "${TMPDIR:-/tmp}" -maxdepth 1 -type f -name 'tmp.??????????' -size 3c -mmin +10 -print0 | xargs -0 grep -lx --null ok | xargs -0 rm -f
```

Then update with `npx agmsg@latest install --update`, which removes the rest. Afterwards, `doctor` reports any that remain and `doctor --fix` removes them.

[1.5.3]: https://github.com/fujibee/agmsg/compare/v1.5.2...v1.5.3

## [1.5.2] - 2026-10-02

### Added
- Report run/ records of a team that no longer exists; remove them with --fix (#1532)

### Fixed
- The Claude Code watcher renews or stops by itself shortly before the Monitor 30-minute cap (#1553)
- Record the Codex profile (CODEX_HOME) of a seat as optional metadata without changing delivery (#1549)
- Pass the launcher flag to the app-server so SessionStart sees it (#1524)
- Pass the seat key to app-server tool commands under a restricted shell environment policy (#1541)
- Reclaim a role held by the same live process after /clear (#1540)
- Restart the sync engine when set-endpoint is refused by the adopt check (#1539)
- Normalize the project path before hashing the Windows bridge lease (#1522)
- Start Codex with --no-daemon when a plain launch runs in an elevated Windows shell (#1534)
- Ship a rendered repo-root SKILL.md with a first-run bootstrap (#1286) (#1516)

### Documentation
- State the privacy policy as principles that match current behavior (#1546)

[1.5.2]: https://github.com/fujibee/agmsg/compare/v1.5.1...v1.5.2

## [1.5.1] - 2026-09-28

### Added
- Add --delete and --purge-messages to team.sh (#1475) (#1482)
- Add --force to team.sh --delete for teams with members (#1493) (#1494)
- Report when a Codex config is missing this install's writable_roots, with the command that fixes it (#1477) (#1483)

### Fixed
- Let a live seat take a pane a dead session's record still claims (#1485) (#1486)
- Name a missing age binary, and surface the last fatal on status (#1487) (#1488)

### Documentation
- Update the RFC to the approved design and add the architecture design (#1492)

[1.5.1]: https://github.com/fujibee/agmsg/compare/v1.5.0...v1.5.1

## [1.5.0] - 2026-09-25

### Added
- Orca terminal driver (1.5.0) (#1453)

### Fixed
- Re-bind a codex seat stranded on its pre-/clear thread (#1470)
- Clean the CODEX_HOME Codex config and the OpenCode/Hermes/Grok files (#1471)
- Don't retype the shared SKILL.md for a type with its own file (#1464)
- Find a seat's actas lock from its registration, and name a sandbox refusal (#1461)

[1.5.0]: https://github.com/fujibee/agmsg/compare/v1.4.2...v1.5.0

## [1.4.2] - 2026-09-24

### Added
- One line per question in a batch, tolerate a malformed row, name max_tokens_exceeded (#1454)

### Fixed
- Recognize OpenRouter's wrapped max_tokens_exceeded 400 (#1460)
- Stage the holder before rmdir so a release cannot delete the next owner's (#1445)
- Skip a no-op hooks_file rewrite, preserve format and mode (#1442)
- Remove only the install being uninstalled, add --all for every install (#1438)
- Read the session name from session_index.jsonl (#1437)
- Restore <team> <name> in the actas record step, and say so when they are missing (#1398)
- Detect a type's agent process from its manifest, not a fixed list (#631)

[1.4.2]: https://github.com/fujibee/agmsg/compare/v1.4.1...v1.4.2

## [1.4.1] - 2026-09-23

### Added
- Add terminal_peek_styled so poke's real-draft check covers tmux (#1393)
- poke on herdr: use pane focus to deliver past an abandoned draft, not just refuse (#1384) (#1395)
- Add SECURITY.md and Dependabot configuration (#1404)

### Fixed
- install: add ext-tools/ to Codex sandbox writable_roots (#1380)
- Arm the bridge request on resume when the thread has an exact role match (#1401) (#1405)
- Stop guessing a seat's type into its placement record (#1402)
- Distinguish a failed ps observation from proof of death (#970)
- Fail loudly when a hooks_file write is refused (#1396)
- Split the emit-and-observe fallback across two calls (#1386) (#1397)
- Protect a real, stalled draft the two-snapshot check let through (#1378)
- Use sqlite batch mode for redirected queries (#1343)
- Refuse only when the input box actually changes (#1322) (#1376)
- Let an e2ee team use an address the plaintext check refuses (#1019)
- Bound the sync readiness wait by wall clock, not attempts alone (#839)

### Changed
- install: prune scripts/ files a prior release no longer ships (#1375)

### Documentation
- The JA preview page said the send waits for the adapter; it does not (#1377)

[1.4.1]: https://github.com/fujibee/agmsg/compare/v1.4.0...v1.4.1

## [1.4.0] - 2026-09-21

### Added
- Add TypeSafe as a second provider alongside OpenRouter (#1364)
- Accept only the strict JSON-with-questions shape, and document how to ask (#1358)
- Jev adapter — route a task to a model and effort (#1339)
- Show ext-tool members as ext-tool (<tool>) without error-looking cells (#1337)
- Slack adapter (#1336)
- An external program as a team member, foundation (#1331)
- Re-arm the Claude Code Monitor by default when its expiry notice shows it delivered something (#1328)
- Reprocess quarantine rows a newer parser can now understand (#1323)

### Fixed
- Report each question's own confidence, not one joint figure (#1369)
- Skip pane placement for ext-tool members (#1340)
- Forward setup args and read the secret from the clipboard (#1335)
- Bound the scoped reprocess pending-count walk (#1332)
- Refuse to type over a live draft, and drop rearm.sh for a template procedure (#1322)
- Restart on the new code when the installation changes (#1320)
- Release the team config lock on SIGTERM/SIGINT (#1325)

### Performance
- Defer the renderable-types scan out of source time (#1366)
- Cache a team's storage driver per cycle and the storage dir per process (#1333)
- Cache lock-path invariants and skip idle-cycle reformatting (#1329)

### Changed
- Drop the request= key nothing reads (#1362)
- Move join, delivery and row rendering behind per-type hooks (#1359)

### Documentation
- Preview page — what it is, what it does not do yet, where invocation goes (#1355)
- Jev, ext-tool README: state that handle is not a direct entry point (#1368)
- Promote batching multiple questions into one call in USAGE.md (#1367)
- Fix tool.conf comments that still named only OpenRouter (#1365)
- Add USAGE.md for the sending seat, declare request=loose (#1356)
- Point the three stale source comments at #983 (#989)
- Document the terminal axis and the terminal driver interface (#1357)

[1.4.0]: https://github.com/fujibee/agmsg/compare/v1.3.1...v1.4.0

## [1.3.1] - 2026-09-17

Teams that use remote sync should update every machine to 1.3.1 or later. From this release the client reports its version to the server, so older clients can be told apart.

The Antigravity monitor remains experimental: it is usable only on a dedicated seat that no person types into, started with `agy-tui ... -- --dangerously-skip-permissions`. For interactive Antigravity use, keep the default turn delivery. It runs on macOS and Linux only; on other systems the monitor refuses to start. This release's live check covered macOS only.

### Added
- The client sends its version to the server in an `Agmsg-Client-Version` header on every request; a request without it comes from a client older than 1.3.1 (#1290)
- `peek` and `poke` have an agent-native substitute on terminals with no addressable pane (#1256)
- `agy-tui` passes everything after `--` to `agy`, and rejects any other unknown option (#1291)
- Devin is supported as an agent type (#898)

### Fixed
- Codex: each seat runs its own app-server, and its bridge dispatcher starts only the role recorded for that seat instead of every role in the project (#1273, #1285)
- Codex: a stale app-server URL left in a request file no longer overrides the live endpoint (#1293, #1305)
- `install --update` restarts a sync engine that was running, on the new code, instead of leaving it stale (#1288)
- Receiving tolerates unknown fields in a message, so a newer sender does not get its messages rejected (#1282)
- Claude Code Monitor directives set a 30-minute timeout (#1287). The instruction to re-arm silently on expiry is now opt-in, behind `AGMSG_CC_MONITOR_KEEP_ALIVE` (unset by default) — most seats do not need a watch kept alive across its own natural expiry, and `rearm.sh` covers the ones that do by poking every claude-code seat in a team whose delivery mode is monitor or both (#1315)
- Antigravity monitor delivery, which is experimental, now also runs on macOS (#1253); switching an existing 1.3.0 project to monitor delivery is accepted (#1289, #1303); user-facing messages are in English (#1281); a refused claim names the process that holds the role and how to release it (#1301); the driver's messages and comments are all in English (#1313). See docs/antigravity-monitor-beta.md for its limitations before enabling it.
- Sync engines supervised by systemd are detected (#1006)
- Windows: every jq call in the sqlite driver forces binary output, so values read back from the server no longer carry a stray carriage return and fail the sequence check (#1277, #1278)
- A backtick in a SQL comment no longer runs as a command substitution (#1276)
- herdr instance names containing a backslash survive percent-decoding (#1275)

### Changed
- Antigravity's read-reservation guard lives in the Antigravity driver (#1271)

### Documentation
- `mode: monitor` means the mode is configured, and the docs say how to confirm the watcher is actually running (#270)
- Antigravity permission guidance covers the exact invocation shapes `agy` prompts for, including `bash -lc` (#1289)
- The design RFC describes tag subscriptions, session-start identity, and delivery through the driver (#1251, #1267)

## [1.3.0] - 2026-09-14

### Added
- Terminal drivers for tmux, herdr, and plain OS terminal windows: `peek`, `poke`, and `arrange` work through whichever terminal a member runs in (#1014, #1060, #1078, #1163, #1207)
- `peek` with no member name summarizes the screens of the whole local team (#1194)
- `where` reports this session's terminal, its pane, and the operations that terminal supports; Claude Code sessions are told their terminal at start (#1082, #1173, #1224)
- `team` shows, for each teammate, whether `peek`, `poke`, and `arrange` can reach it, and why not when they cannot (#1232)
- `fix`: a session proves which pane it is running in and repairs only its own name and placement records (#1152, #1157, #1188, #1191, #1227)
- A session names its own pane when it acts, and `spawn` names the pane it created and sets its agent key (#1065, #1080, #1099)
- `send` accepts `--body-file <path>` and `--body -` (stdin) like `poke`, and refuses a body that looks like a flag (#1101)
- Antigravity (`agy`): the skill is installed where `agy` discovers skills, and monitor delivery with safe automatic resume is available on Linux (#1090, #1223)
- Report a mark-read that lost to a concurrent writer (#1011) (#1013)
- Deliver the inbox mid-turn via a PostToolUse hook, not only at Stop (#1003) (#1004)

### Changed
- `team` is read-only: the leader-side repair options `--fix`, `--fix-pane-names`, and `--rename-sessions` are removed; each session repairs itself with `fix` (#1152, #1211, #1213)
- actas lock, readiness, and spawn records are keyed by team and member id, so team or member names containing `__` no longer collide (#1023)
- Agent type detection follows an explicit priority, and `GEMINI_API_KEY` on its own is only a last resort (#1247)
- Per-driver notes live at `scripts/drivers/terminals/<driver>/README.md`; `install --update` removes the old `SKILL.md` copies (#1248)

### Fixed
- Codex seats that hold an actas lock no longer drop out of their own bridge's delivery, and spawned seats do not inherit it (#1239, #1245)
- Claude Code's `actas` and `drop` instructions again start the watcher through the Monitor tool and confirm it attached (#1237)
- `spawn` skips the readiness wait only when delivery is explicitly off or turn (#647)
- A graceful `despawn` waits for the pane to close, not only for the lock (#1097)
- herdr socket paths containing `:` round-trip through placement records (#1166)
- `watch` and `inbox` deliver a backlog past the argument-length limit instead of failing silently (#777, #1045)
- `check-inbox` consumes rows only after the payload is written (#1026)
- The Windows hook payload stays off the login shell's stdout (#1015)
- Antigravity's delivery plug parses under bash 3.2 (#1244)
- Pass non-remote subcommands through (#590)
- The remaining argv-to-stdin sites, plus a Windows CRLF row-separator bug (#991)
- Give the identity lease a start token on Windows (#978)
- One wake, one turn — attribute mid-start turn-end signals by turn id (#889)
- Discover a ws:// app-server in the SessionStart plug (#1057)
- Refuse a non-string envelope.blob/cipher instead of storing "null" (#1042) (#1048)
- Count roster mutations as held so the read frontier can advance (#968) (#986)
- A store at the current schema revision skips init's write batch (#1001) (#1010)
- Probe before the pipe, not inside it (#462) (#904)
- Widen _wait_pidfile's window and name what it saw (#595) (#797)
- Stand down instead of an unfiltered watcher when a resumed seat is unidentified (#982) (#993)
- Refuse to guess between multiple installs on --update with no --cmd (#659)
- Write Codex writable_roots through a symlinked config.toml instead of replacing the link (#747) (#995)
- Stop the apply failure path from discarding the shell's stderr (#974)
- Stand down when the installation is updated underneath (#963) (#965)

### Performance
- Batch the rollout mtime scan (#1035) (#1037)

## [1.2.3] - 2026-08-22

### Added
- Emit push.posted when the POST is over, before the acks are written (#918)

### Fixed
- Name the sync engine in the update warning, not just watch.sh (#964)
- Reap a same-(project,role) orphan before spawning (#906 link 2) (#943)
- Preserve exact identity pairs in check-inbox (#721)
- Exit when another writer owns the thread (#906 link 1) (#935)
- Make the failure cap reach and bound the re-arm rate (#906 link 3) (#941)
- Retry a busy apply that races EPIPE, keeping the hung-driver bound (#931)
- A pulled field that is an array must not become shell words (#930)
- Report a busy store as busy, not as a failed check, and wait for it (#920)
- Say which check returned 13 (#911)

### Performance
- Index the two lookups that made import scale with the store (#956)
- Quote SQL literals with a bash expansion, not a fork (#948)
- A release PR is a version bump, not a third full matrix (#945)
- Parse a pull page with one jq, framed by NUL, with no eval (#908, #940) (#942)
- Check a pulled wire id without a process (#939)
- Find the first gap once, not once per candidate (#932)
- One jq per acknowledgement, not six forks (#927)
- Quote each pulled message's fields once, not at 42 fork sites (#908) (#925)
- Index events.legacy_id, looked up by value everywhere (#926)

## [1.2.2] - 2026-08-20

### Fixed
- Keep curl's stderr on the GET path, in the shape the POST side ended up with (#850) (#854)
- Correct a binding an older release left writable, and say what to run if you do not upgrade (#902)
- Keep curl's stderr, and hold the temporaries in one condemned directory (#850) (#903)
- Pass the history and unread-marker SQL on stdin (#777) (#899)
- Pull a team larger than a command line, and say what it is doing (#882) (#895)
- Keep the binding a re-point replaces instead of destroying it (#884)
- Pin count-invisible heavy test files apart, raise the shard timeout with real margin (#885)
- Derive --update's type re-detection from the same list as TPL_TYPE (#846) (#880)
- Take the basename of the whole ps comm path (#770) (#771)
- Map grok-build to grok in the pid walk (#860)
- Fold sentinel '-' into the empty session-id path (#857)

### Documentation
- Say that main takes squash commits only (#845)

## [1.2.1] - 2026-08-18

### Added
- Windows can use the hosted service: connect reaches the server, the fingerprint is real, and doctor names a wedged lock (#868)

### Fixed
- Bound the wait on the local child without spawning anything to do it (#821)
- Record provenance when git answers in another path space (#830) (#842)
- Stop telling every agent that key rotate is unavailable (#841)
- The guard was on the wrong job's step, and it silenced a real one

## [1.2.0] - 2026-08-15

### Fixed
- The probe must not own a name two callers can share
- The probe needs jq's status too, and a cached refusal must still speak
- Require -b where sending needs it, and control the two values
- Ask jq for binary output, and refuse a jq that cannot give it
- Compare a command line and a path in one alphabet
- Control the retake, and correct what the field report actually was
- The cleanup after the wait must not speak for another engine
- Let go of the registry lock before waiting for readiness
- One cleanup path for the staged input, not two
- Stage the input only for the driver that holds the lock
- Hand the driver its input as a file, not down a pipe
- Take the name out of the test, and check the call not its spelling
- Check a pid we minted with the probe that can see it
- Cleanup does not get to speak for the write
- Write into a directory this call created, not a name it tested
- Create and fill the private temp in one redirection
- Create the private temp with builtins, not with mktemp
- Publish the new contents only if all of them were written
- Create the temp narrow instead of narrowing it after the write
- Write the team binding with a mode, not with the umask's leftovers
- An error page is not a protocol mismatch (#814)
- A start that never began is a failed start, not a silent return (#810)

### Documentation
- State the reason, not who gave it
- A pushed head is not a shipped one
- The header said builtins while calling three commands

## [1.2.0-rc.6] - 2026-08-15

### Added
- Do not start a team whose server has refused (#773)
- Start a connected team's engine when an agent turns up
- Keep the engine up when the server refuses, and let the reason be read
- Default to the whole installation, narrow with --project/--type/--team (#654)
- Say when another watcher is receiving for the same roles

### Fixed
- Close fd 3 and 4 on the spawn line, where the repo-wide check reads
- Give both sides of the probe the same remaining seconds
- Let the probe bound itself, and reap it before removing its files
- Reap a timed-out refusal probe instead of leaving it to the machine
- Put the refusal lookup under the same budget as the start
- Close every inherited descriptor in the background start, not just 0/1/2
- Stop asking whether the child is alive, and let go of the caller's streams
- Enforce the negative, keep the remedy runnable, and reap the deliberate children
- Cross each trigger, bound the wait, and make the assertions enforceable
- Delete the dead restore, and make degraded entropy refuse rather than guess
- Keep the holder beside the lock, and tidy it when the lock goes
- Keep the phrase callers already match on
- One token per lock, a holder that survives, and real entropy
- Prove the lock is ours before releasing it, and quote the remedy
- Budget the registry-lock wait in seconds, not in attempts (#779)
- Let a leaked registry lock say who left it, and that it is stuck
- Claim the pidfile before displacing the previous holder (#595)
- The child's stderr reaches the log undecoded
- A diagnostic never continues someone else's half-line
- Every log line names the process that wrote it
- Refuse a line carrying more than one JSON value (#780)
- Carry the detected type to the scripts that WRITE with it (#801)
- Validate the type the caller asked for, and stop dispatch guessing one (#783)
- Carry the reason when the binding path cannot be resolved
- Correct what the previous commit claimed about the identity catch
- Say which condition failed, and which field an exit came from
- Do not report a refusal older than the last successful cycle
- Make main's collapse reachable, and keep the path when it fires
- Deliver with exit 0 when the poll failed part-way (#658) (#745)
- Decide liveness with the EPERM-aware check, not a bare kill -0
- Let the filter file carry its own owner, so a predecessor cannot delete it
- Scope the sharing warning to one project, and describe before appearing
- Print a command per team, not a template with a hole in it
- Say the engine is not running, in both places that can say it

### Performance
- Read a pulled message with one jq, not eighteen (#780)

### Documentation
- Let the reversal record say one thing about why the start fails
- Narrow a claim I disproved myself two commits later
- Delete a comment describing the control this one replaced
- Point key.sh at the current design, and stop asserting the move has happened
- Make the promise about this document weak enough to be true
- Label what stands behind each claim, instead of asserting they all cite
- Add a Japanese translation, and consolidate the derivation it mirrors
- Make the printed command cover the sentence it supports
- Widen the evidence to the tree, then widen the claim back to match it
- Say which path was measured, instead of calling it "the supported path"
- Trace the second route to age-v1 instead of leaving it open
- Name which half of the policy check protects you, and close the open question
- Audit the profile this document cites, and correct two claims it got wrong
- State what remote sync protects, and what it does not
- Say "documented, and measured otherwise" in all three places, not one
- Carry main's correction — the discard is documented, not measured
- Narrow the deletion rationale -- the subject was removed, not moved
- Remove two superseded designs, and stop citing one as normative
- Derive where the old ownership claim appears, instead of fixing the reported line
- The two files are removed by their owners, and those are not the same owner
- Make the comments say what the code now does

### Reverted
- Drop the refusal lookup; the loop it prevented no longer exists

## [1.2.0-rc.5] - 2026-08-12

### Added
- Status can say whether anything has actually synced

### Fixed
- Restore all three traps the acquire takes, not just EXIT
- Chain the caller's EXIT trap around the lock, and drop two tests that could not fail
- Prove lock ownership in-process, and release only the lock taken
- The team lock covers the engine spawn
- Judge the cycle record before signalling, and keep its cleanup out of stop's verdict
- A cycle record that cannot be cleared stops the start
- Clear the cycle record where a new engine begins, and narrow what its absence claims

## [1.2.0-rc.4] - 2026-08-11

### Added
- Set-endpoint moves a connected team's address, identity-checked

### Fixed
- The manual path, and a guard that never ran on an rc
- Cut a release from the branch you are on
- Do not name a cause this path did not establish (#731)
- Say a live engine was left behind, not that a pidfile was kept (#731)
- Say when a machine cannot name its own team
- A failing cycle names the cause it already had
- One CA setting for both clients, and a cycle error that names the cause
- Treat NODE_EXTRA_CA_CERTS presence, not truthiness, as "explicitly set"
- Bridge CURL_CA_BUNDLE into NODE_EXTRA_CA_CERTS
- Bring set-endpoint's engine restart under the same rule (#730)
- Say "start requested", and test the callers that say it (#730)
- The failure note names a stream, not a position (#730)
- A sync engine that cannot start says so (#730)
- Self must count as a candidate before its own marker exists (review)
- Let a provably-sole install migrate its own legacy shim (review)
- Fail closed on legacy/unowned shims; scope --update forcing (review)
- Stop evaling shim-derived content; state the consequence of forcing (review)
- Refuse to clobber a Codex shim owned by a different install (#553)
- Snapshot the binding for update atomically, under one lock
- Give legacy bindings a revision before the CAS snapshots it
- Gate the stored-config write on the binding it verified
- Make set-endpoint's remedy reachable and its write CAS-guarded
- One shape predicate for both status forms, not two (review)
- Distinguish an unreadable team config from never-connected (#650)
- Stop asserting bare off was deliberate (review)
- Treat an unreadable/malformed settings file as unrecognized too (review)
- Distinguish an unrecognized project from a deliberate off (#687)
- Key the install stamp per process, not per session (#684)
- Stop a watcher that is running code its installation no longer has (#684)
- Collapse out-of-shape server error codes in send()'s message
- Derive contracts_needed for tests/test_remote*.bats instead of naming exceptions (review)
- Stop tests/test_remote_setup_doc.bats from forcing the age-v1/jsonl contracts (#706)
- Stop a malformed JSON body from also reaching the terminal raw (review)
- Sanitize the untrusted error code and pin the real transport error (review)
- Stop discarding resolve-team's stderr and its actual cause (#726)
- Use one endpoint validator

### Changed
- Split candidate listing out of agmsg_only_one_install (review)

### Documentation
- A red run does not mean nothing shipped
- Remove a publish path that cannot exist
- Document pull-bootstrap coverage and the restart gap
- Describe the five callers that exist, not the four that did (#730)

## [1.2.0-rc.3] - 2026-08-10

### Fixed
- Carry every events column through the per-team move (#710)
- Validate the host on the https path too (#717)
- Validate the port, and make the agreement check mean what it says (#717)
- The refusal names the zone, and the list names what is allowed (#717)
- Refuse an IPv6 zone index on both sides (#717)
- An octet with a leading zero is not an address as written (#717)
- Same input, same answer, and bind the call site (#717)
- Allow plaintext http to a private IP, not just loopback (#717)
- Narrow /v1/health's catch to actual DB unreachability (#705)
- Stop the bound failing open, and give the cap a contract
- The cap is bytes, so count the record in bytes
- The log's ceiling was claimed, not delivered
- Let the watcher say what it is doing, and stop the fallback standing down
- Fix(ci): stop age-v1/jsonl contracts from running on a

### Documentation
- Scope the Compose check to the Compose path (review)
- Make "Docker with Compose" a checkable requirement (#704)
- The comment still carried the mechanism I had already retracted
- Narrow the overview to what the walk establishes (#702)
- Leave the main path to the main path (#702)
- Make the bundle a step, and say the local address is the endpoint
- The join step named an install the walkthrough never made

## [1.2.0-rc.2] - 2026-08-08

### Fixed
- Prove the count, assert all three states, require exactly one (#689)
- Ask whether the column is there before naming it (#689)
- The reader set was derived too narrowly (#689)
- Write every message to the legacy table again (#689)
- Refuse to migrate a team whose source read cursor is not an integer
- Advance the per-team store's event sequence floor past any copied cursor (#695)
- "has ever connected" is not "is connected"
- The first way out reproduced the command that had just failed
- Name the way out, on the two screens that only named the problem
- Compare held pairs as strings, not as patterns (#683)
- Step aside while a pair is held, and say when it comes back (#683)
- Release a pair another session has claimed (#683)
- Stop classifying "required, no local key" as either encrypted or not
- Scope the status-output description to a connected team, name the third value

### Documentation
- Repair a sentence the attribution removal cut in half
- Explain what e2ee actually changes, so readable history isn't read as plaintext (#682)

## [1.2.0-rc.1] - 2026-08-08

### Added
- Show who holds which lock, watcher, and bridge for a project (#640)
- Name the lock and its cc-instance when an exclusion empties the set (#618)

### Fixed
- A printed command carries the path it has to be run from
- Say what the check established, not what it suspects (#669)
- Refuse to project from a file sqlite could not read (#669)
- One path converter, and a readfile failure that says so (#669)
- Derive npm's dist-tag from the version, so an rc is not `latest`
- Narrow the ps fakes to the one question they stand in for
- Drop a watermark wait this branch can never satisfy
- Stop losing earlier teams' messages when a later team's query fails (#653)
- Probe watcher pidfiles with the local pid probe (#613)
- Drop a hardcoded pid and wait for a killed child in the bats suite (#606)
- Don't let a failed mkdir -p abort the seat write (#602)

### Documentation
- Make joining from machine B a step, and translate (#672)
- Retract the premise of the previous commit message (#669)
- The port IS copied from compose, so pin it instead
- Put the short way to start a server in the walkthrough

## [1.1.13] - 2026-08-01

### Fixed
- Resolve the app-server from the port file when the variable is absent (#591)
- Route every shell-minted pid through the local probe (#567) (#584)
- Seat a role from the app-server's loaded threads, not rollout files (#583)
- Probe the app-server with the local-pid helper, not the tasklist one (#567) (#582)

## [1.1.12] - 2026-07-31

### Added
- Monitor delivery via opencode-sentinel plugin
- Size a push batch in bytes and split it on 413 (re-land #609)
- Size a push batch in bytes and split it when the server says 413
- Answer /v1/health with the team the caller asked about
- Add an authenticated-bundle ingress for disaster restore
- Add `agmsg export` — dump a team's message history as JSONL (#597)
- One file to hand over — handoff bundles the chain and its identities (#573)
- Pull a team by name
- Look a team up by name
- Start a background sync engine on connect, stop it on disconnect
- Stop taking a roster from the server (#530)
- Add pull, the command a second machine runs
- Let the engine pull a team it has never seen
- Answer a pull with one consistent team snapshot
- Let a second machine read a team it does not have
- Upload the history a legacy store already has
- Make the store layout a per-team driver choice
- Register a client-owned team with POST /v1/connect
- Migrate existing history into the per-team stores
- Give each team its own message store
- Thread a team selector through store resolution

### Fixed
- Quote the project path into the generated monitor commands
- Harden monitor rule + docs per Copilot review
- Add cmd_prefix=$ so spawned actas uses $agmsg, not /agmsg
- Keep opencode worker resident via TUI --prompt instead of run --interactive
- Bound watch-once by its lifetime, not by its polling (#558) (#560)
- Parse the app-server port through ANSI color sequences (#512)
- Compare status metadata project as canonical normalized paths (#511)
- Validate project_path in set instead of mkdir-ing whatever it is given (#508)
- A process you cannot signal is not a process that is gone (#505)
- Balance the case pattern paren for bash 3.2
- Deliver before reporting, and take the boundary out of `||`
- Never mark a message read that the run then throws away
- Decide from the declaration, and ask the driver about history
- Run the engine when this machine can read, not when the team is plain
- The locked team keeps its state, the caller keeps the route
- Say why mkdir failed instead of calling everything a timeout
- The caller can own the "what to do next" lines (#639)
- Print an unlock command the operator can actually run
- Keep the capability out of the terminal (#635)
- Shell-quote the recovery command, and run it in the test
- Make the refusals' recovery instructions actually work
- Check the server's identity and declaration before adopting
- A connect that already registered resumes instead of dead-ending
- Enforce the team's declared cipher on write, fail-closed
- Settle only from a batch that agrees, and name a remedy that works
- Settle an undeclared team from a message it stores, never from connect
- Let a repeat connect fill a declaration the team never had
- Carry the team's declared cipher instead of inferring it from arrivals
- Keep the per-line fd guard the repo already requires
- Close the fds around the sourced plug's spawn too
- The monitor leaks the same way, and it starts a daemon
- Close inherited descriptors by range, not by name
- Connect no longer calls the server's team name an org
- Keep the acks a failed split already earned (#623)
- Check the script on disk, not the directory it would sit in
- Pin every mapped script, and answer before anything is installed
- An unknown verb names the command to run instead
- A cursor that is not a number is not proof of containment
- Hand the roster driver its file, so a second machine can find it (#610)
- Route the oversized event's detail through errorCode too
- Read the error code from either shape a server sends
- Name the local row when a single message is too large
- A cursor that moved on is not a cursor that went missing (#607)
- Prove the destination has the rows before deleting them (#604)
- Answer health from the team row, not from the request header
- A partial binding claim is refused, a plain 401 is not
- Stop reporting every server error as a binding mismatch
- The captured bundle is 0600, not whatever the umask was
- Keep the current epoch until the rotation is confirmed (#585)
- Validate a name lookup answer and bound its size
- Order the registered_at backfill after messages exists
- A pulled team starts the sync engine
- Close fd 3 and 4 when spawning the sync engine
- Page and compare team_seq numerically, not as text
- List members that have no local registration (#540)
- Resolve the migration's team config from the connection dir
- Report age as optional, because it is
- Run main when invoked through a symlinked path
- Make the api.sh fallback actually deliver live messages (#525)
- The sync harness teams are on the shared layout
- Stop calling the migration that installing must not run
- Move a store only when the team owns one
- Ask agmsg where the store is instead of guessing
- Read the event log, and stop dropping non-numeric ids
- Read the team's store, not the store root
- Pass the team to storage_init in the sync-client harness
- Repair the readers the per-team split broke
- Restore the FIFO path the merge dropped
- Pass the team through the last selector-less callers
- Move the team's store with the team
- Escape tombstone updates directly
- Keep platform checks portable
- Stream large SQLite messages on stdin

### Changed
- Name the flag what it holds
- Rename the layout axis to partition (#580)

### Documentation
- Add agmsg-bubblelog and agmsg-tui to the showcase and README (#571)
- Describe the monitor fallback as instructed, not enforced
- Document monitor mode via opencode-sentinel plugin
- Mark spawn as supported via --prompt
- Document safe Git Bash quoting from PowerShell
- Document the permission allowlist agmsg needs on Claude Code (#551)
- State the reason instead of naming the author
- Put the SKILL.md paragraph after step 5, as in the templates
- Machine B needs its own install, not just its own env vars
- Five files read the connection dir, not four
- A second machine is a separate install, not three env vars
- Say that nothing checks the cursor storage class
- Mark the string error shape as a bridge, not a second contract
- The health comment still described the 404 that was replaced
- State what protects the capture and what does not
- The disaster route does put plaintext on disk — say so
- User-facing remote setup guide; dogfood doc to ref (#554)
- Handoff map for the test_remote.bats rewrite (not for merge)
- Two machines rotating at once
- Say which key seals the rotation record
- How a key gets replaced
- Say that run/ is left alone on purpose
- Take 0003 back out of reference
- Separate minting ids from rewriting history
- File superseded work as reference, and start the remote-sync design
- Put everything unpublished under draft/
- Mark the authorization seam as unadopted (#510)
- Hand a host one authentication result to authorize against (#509)
- Specify device pairing end to end (#506)

## [1.1.11] - 2026-07-27

### Added
- Offer monitor as the default delivery mode, drop the beta framing (#497)
- Support spawning into herdr panes (#495)
- Drag files onto a pane to insert their path (#481)
- Adaptive catch-up so a backlog doesn't crawl at 100/5s
- Add team-list.sh (agmsg team list --json)
- Add status --json and pending list/abort (ADR 0007 addendum)
- Consume connected team credentials
- Add scripts/remote.sh (connect/status/disconnect/doctor) per ADR 0007
- Add scripts/key.sh (generate/show/import/rotate) per ADR 0007
- Add JSONL Stage-1 synchronization
- Configure reference server retention
- Add explicit retention gap recovery
- Synchronize composite read state
- Add Stage 2 read-state server API
- Unify local read cursors across delivery paths
- Driver-level store-existence check, not a messages.db file gate (#207)
- Jsonl storage driver (jq default + duckdb opt-in) (#207)
- Flip send + mark + watch to the event log (#206 step 3)
- Route inbox/check-inbox/history reads through the facade (#206 phase 1)
- Formalize event-log schema v1 + compaction contract (#205)
- Driver facade + sqlite driver + contract test suite (#204)
- Render terminals via WebGL, attached only to the active pane (#446)

### Fixed
- Stop the bridge launcher duplicating children and burning a core (#496)
- Make the turn watchdog an idle timeout, not a fixed ceiling (#443)
- Mark read_at on live delivery so a later inbox.sh does not replay it (#439)
- Memoize the sqlite3 -escape probe instead of re-running it (#494)
- Treat kill -0 EPERM as alive under the command sandbox (#447)
- Fail loudly on shifted args instead of running with zero subscriptions (#477)
- Add -g to macOS Terminal/iTerm launch so it doesn't steal focus (#470)
- Make record-session project arg optional, reject poison records (#473)
- Avoid two-line grep -c count breaking record-session integer test (#484)
- Bound the self-clean race in the watcher re-invocation test (#440)
- Shell-quote delivery hook command paths (F14) (#487)
- Close #87-class SQLi/path-hazard gaps in rename/leave/reset/rename-team/team/api (#482)
- Resolve symlinks before trampoline compare; doctor checks node
- Detect the macOS CLT python3 trampoline, not just PATH presence
- Close the python3 dependency-tiering gap on the remote path
- Close the integer-overflow bypass in AGMSG_TEAM_LIST_MAX_TEAMS validation
- Validate AGMSG_TEAM_LIST_MAX_TEAMS as a positive integer
- Fail closed on incompleteness; shrink v1 schema
- Wire 'agmsg team list' into actual dispatch entry points
- Stop binding config JSON via .param set (#87-class tokenizer bug)
- Hide imported identity at TTY
- Separate token input from E2EE prompts
- Preserve unverified exchange recovery state
- Bound onboarding HTTP responses
- Validate connected authentication authorities
- Distinguish persisted cipher configuration
- Align onboarding with protocol binding
- Validate env-var name before shell use; drop advanced path for key import
- Sharpen encryption-bootstrap wording for first-time setup (B3)
- Never let the agent construct or run token/identity commands
- Wire remote/key slash-command dispatch into all per-type templates
- Add EXIT/INT/TERM cleanup traps to remaining secret-bearing temp files (nonblocking follow-up)
- Address E1-E3 delta review findings (local-disconnect CAS, strict 200-only revoke, JSON-serializer credential write)
- Address D1-D5 delta review findings (force-CAS bypass, orphaned-revoke recovery, credential-file atomicity, duplicate-key/unknown-field rejection, docs)
- Address delta review findings R1-R5 (pending-file argv leak, URL-parse HTTPS bypasses, post-commit idempotency, force+omitted-team gap, UUIDv7 validation)
- Address adversarial review findings B1/B3/B5/B6 (secret-argv leaks, unsafe auto-generate default, force-revoke ordering, resumable pending commit, strict response validation)
- Address adversarial review findings B2/B4/B7
- Reject active age stanza namespaces
- Confine age GREASE handling
- Accept bounded age GREASE stanzas
- Bound reprocess pagination
- Make JSONL sync transitions atomic
- Harden JSONL synchronization state
- Honor resolved Node runtime for resync
- Enforce strict resync input framing
- Bind read state to authoritative identities
- Make Stage 2 recovery converge
- Close Stage 2 synchronization edge cases
- Preserve read state across renames
- Enforce safe read cursor coverage
- Read messages from the event log too, not just the legacy table
- Assert against the event log, not the legacy messages table
- Escape interpolated names in rename/rename-team SQL (#223, #87)
- Jsonl compact keys reads by tuple, not a space-join (#221)
- Make the jsonl driver parse under macOS bash 3.2 (#207, #221 CI)
- Jsonl mark aborts on a failed existing-reads scan (#207)
- Jsonl driver must not swallow failures as ok (#207)
- Watch-once stale-wake token = unread-set digest, not a max id (#207)
- Document --limit semantics + make storage_history agent truly optional (#206)
- Export skips unknown event types; pin high-water with a tail-duplicate test (#205)
- Describe is a metadata op; surface backend errors; chronological reads (#204)
- Legacy read, pipefail framing, §1.4 control ops (#204)

### Performance
- Seal a bulk push page in parallel (#502)

### Changed
- Extract the v1 data plane as a registerable Fastify plugin

### Documentation
- State how to pronounce agmsg (#498)
- Preserve identity migration and denial gates
- Consolidate pre-merge remote decisions
- Pin clean-device connect entrypoint
- Enforce manifest-first backfill writes
- Prove promoted read-state mapping
- Bound onboarding promotion recovery
- Unify local-first onboarding activation
- Define local-first onboarding
- Correct the dependency model to 5 tiers, not 3
- Add ADR 0007 (remote connect onboarding UX)
- Document remote.sh/key.sh commands and slash-command mapping
- Pin resync JSONL framing
- Close resync retry and status gaps
- Define retention gap resynchronization
- Clarify local read-state identity
- Close Stage 2 frontier edge cases
- Define Stage 2 read-state synchronization
- Note rename.sh/rename-team.sh/api.sh as sqlite-coupled known gaps
- Correct the ctrl:despawn cursor-advance comment
- Clarify stdout framing, cursor token, watch tip (#203)
- Storage contract §2 — messages-only, opaque cursor, recipient-scoped read (#203)
- Draft ADR 0003 — storage axis driver ABI, contract, scope (proposed)

## [1.1.10] - 2026-07-19

### Fixed
- Allow launcher-reserved bridge PID (#444)

## [1.1.9] - 2026-07-19

### Added
- Isolate Codex monitor bridges by role (#425)
- Free shell tab, unattached to any agent (#431)
- Add session-only dismiss to outdated-CLI banner (#430)
- Extend join/actas prompts with roster-aware name suggestions (#421)
- Remember the last active tab per team (#417)

### Fixed
- Tombstone renamed-away names so join/actas can't silently revive them (#427)
- Don't let co-located app-v* tags pollute the recorded core VERSION (#432)
- Resolve shim through symlinks, warn when monitor mode isn't actually reached (#429)
- Skip Monitor directive for .claude/worktrees sub-sessions (#428)
- Grace fallback for thread/resume failure on Codex 0.142+ (rebase of #276) (#426)
- Stop Claude Code 2.1.x daemon from hijacking pid resolution (#424)
- Mark only the displayed messages as read (#361)
- Replace flaky ls -t rollout lookup with find + portable mtime sort (#423)
- Bound the stdin read so a never-closed pipe cannot freeze the agent pane (#422)
- Convert team config paths for readfile() via agmsg_sql_readfile_path (#396)
- Fix Codex monitor multi-identity delivery (#419)
- Auto-decline approval requests, arm the turn watchdog on externally-active turns (#420)
- Add Shell requirement to all type templates (#345)
- Validate team name before resolving roster config path (#418)
- Give team-status-rail its own gray for zero-pane teams (#413)

### Documentation
- Clarify sandbox and storage guidance (#362)
- Fix leftover OpenCode references in cursor template (#398)

## [1.1.8] - 2026-07-15

### Added
- Sidebar per-section + buttons, replacing the New dropdown (#407)
- Green status-unknown default, roomier team-status-rail rows (#406)
- Phase-lock agent-status and monitor pulse dots to wall clock (#403)
- Detect grok/grok-build agent status (#395)
- Persist UI settings across restarts (#391)
- Snap pane dividers to terminal cell units, herdr-style gaps (#390)
- Show agent and team status (#385)

### Fixed
- Filter non-numeric characters out of the font-size draft (#405)
- Reject unregistered from/to agents (#409)
- Resolve Codex leftovers and delivery_modes mismatch (#408)
- Forward args on a flags-only monitored launch (#404)
- Clean up the Settings font-size input (#401)
- Display chat timestamps in local time, not raw UTC (#394)
- Normalise Windows backslash paths before handing to bash/curl (#392)

### Performance
- Batch pty-output writes to one term.write() per animation frame (#402)

## [app-v0.1.5] - 2026-07-13

### Added
- 0.1.5 UI polish — sidebar collapse, chat pane min/max, Team Room toggle, About version, lucide icons (#377)

### Fixed
- Authenticode-sign Windows binaries during tauri build (#354)

## [1.1.7] - 2026-07-13

### Added
- Role-to-session affinity: named sessions, resume-by-role boot, tmux-resurrect (#339) (#344)

### Fixed
- Wrap boot script with bash -l for psmux on Windows (#335) (#363)
- Guard '/'-prefixed boot prompt against MSYS path conversion on Git Bash (#358)
- Stop ancestor project resolution from over-reaching to $HOME / other teams (#357) (#359)
- Bind the bridge to the role's recorded thread, not "loaded" (#350) (#353)
- Detect the real GEMINI_CLI env var, not GOOGLE_GEMINI_CLI (#351)

## [1.1.6] - 2026-07-05

### Added
- Aligned-grid seam-segment dragging + lazy transpose (issue #317, part 3) (#327)
- Wire pane split tree into rendering + drag-drop (issue #317, part 2) (#324)
- Pane split tree — pure data model + tests (issue #317, part 1) (#321)
- Expose pane layout in the View menu (#316)

### Fixed
- Correct boot script for Windows-tmux launch and per-type prefix (#282, #283) (#329)
- Strip inherited same-type session-identity env vars (#294) (#326)
- Match project registrations across Windows path forms (#268) (#328)
- Launch agents via cmd.exe on Windows so PATHEXT/aliases resolve (#314, #313) (#325)
- Resolve MSYS project paths to native on Windows spawn (#315) (#319)
- Normalize Windows drive-letter project path to POSIX before identity resolution (#275)

## [app-v0.1.3] - 2026-07-04

### Fixed
- Explicit PATH propagation to spawned processes, dscl shell fallback, diagnostic log (#312)
- V0.1.3 — import login shell PATH so agent spawn works from Finder (#311)

## [app-v0.1.2] - 2026-07-04

### Fixed
- Suppress bash's console window and profile-loading delay (#310)
- Fall back to USERPROFILE when HOME is unset (#309)
- Resolve Git Bash explicitly + bump version to 0.1.2 (#308)
- V0.1.2 — Windows bash path bug, banner overlap, update feedback (#306)

## [app-v0.1.1] - 2026-07-04

### Added
- Add update-cask.sh — automate the Homebrew tap bump (#304)

### Fixed
- V0.1.1 — agmsg-app pin fix, updater artifacts, outdated-CLI warning (#303)

### Documentation
- Add brew trust step to macOS install instructions (#301)

## [app-v0.1.0] - 2026-07-03

### Added
- Official agmsg desktop app (#298)

## [1.1.4] - 2026-07-03

### Added
- Add scripts/api.sh — read-only JSON entry point for non-bash consumers (#289)
- Enable spawn for antigravity, copilot, cursor, gemini, opencode (#278)
- Per-type spawn options via a configurable YAML file (#274)

### Fixed
- Fall back to a tarball download when git is unavailable (#296)
- Gate actas/drop's fresh Monitor on delivery mode (#280) (#281)
- Escape team/agent SQL values in history/inbox/check-inbox (#87) (#272)

### Documentation
- Add Japanese translations for Tier 1 contributor-facing docs (#291)
- AGMSG_HOME data-root override, env-var naming convention (#284)

## [1.1.3] - 2026-06-30

### Added
- Use brand logo mark + favicon set (#257)
- Redesign agmsg.cc landing with Astro + Tailwind (#213) (#249)
- Allow passing an initial prompt to the spawned agent (#212)

### Fixed
- Run watch-once.sh via bash so the codex bridge arms on Windows
- Prefer shell function monitor shim; skip agmsg wrapper when resolving real codex (#193)
- Drop monitor/both — Gemini has no Monitor tool (#258)
- Skip Monitor directive when watcher already alive (#246)
- Escape interpolated values as SQL string literals (#223)
- Add CIM fallback for /proc-less cmdline/comm (#225) (#234)
- Robust monitor — session-bind, orphan reaper, foolproof launch (#245)
- Report bridge liveness in delivery status (#232)
- Reject agent names that break JSON paths
- Pipe SQL via stdin to avoid ARG_MAX on large bodies

### Documentation
- Add agmsg logo asset kit (#255)

## [1.1.2] - 2026-06-27

### Added
- Add opt-in explicit-launch monitor delivery (#236)
- Add MSYS2 compat shim (#88) (#211)

### Fixed
- Start the watcher when GROK_SESSION_ID is empty (#236 follow-up) (#238)
- Keep Codex working across 0.142 upgrades (fail-open + stale app-server reuse) (#237)
- Serialize team config writes behind a per-team lock (#141) (#227)
- Open the message DB via a Windows-acceptable path (#197) (#226)
- Handle whoami suggest= identity and anchor agent= match (#224)
- Bound bridge app-server stalls (#209)

## [1.1.1] - 2026-06-25

### Added
- Add --model to launch a spawned agent on a chosen model (#220)
- Add grok-build agent type (xAI Grok Build CLI) (#216)

### Fixed
- Scope watcher teardown to (project, type), not project (#219)
- Exit on originating-session death so a quiet watcher can't hang (#67, #388) (#215)
- Quote Monitor command args so space-in-path survives (#188) (#200)
- Use tasklist for native pid liveness in agmsg_instance_alive (#134)

## [1.1.0] - 2026-06-22

### Added
- Add Cursor agent type (#189)
- Add Hermes Agent as a beta agent type
- Axis-generic driver discovery + external-plugin opt-in
- Drop the aliases= auto-redirect; explicit type selection only
- Pluggable agent-type registry

### Fixed
- Warn to re-register delivery hooks on --update (#190)
- Re-point an existing Codex monitor shim on --update
- Follow init-db move to internal/ in the Windows PowerShell smoke
- Readfile() config binding for single-quote-safe registry (#185)
- Strip CR from sqlite3 output so Windows Git Bash works (#180)
- Git Bash compatibility for the Codex bridge (#179)
- Cut-release.sh stops at the PR (no auto-merge / auto-publish) (#177)

### Changed
- Drop the Windows PowerShell launcher in favor of Git Bash
- Relocate types/ under scripts/drivers/types/
- Consolidate mode support into delivery_modes manifest
- Data-drive Windows hook wrapping via manifest
- Status as a Template Method plug
- Fold the codex runtime into types/codex/
- Move enable/disable side effects into type plugs
- Wire SKILL templates to type-dir manifests
- Extract codex bridge handoff into a type plug
- Drive Stop-hook status output from manifest stop_output=
- Per-type delivery as a Template Method plug
- Extract hook JSON primitives into lib/hooks-json.sh
- Move init-db to internal/, dispatch to windows/, drop hook.sh
- Move the codex subsystem into scripts/codex/

### Documentation
- Add supported-agents logo strip
- List hermes in the --agent-type help
- Add docs/plugins.md + README section + plugins/ drop-in dir
- Refresh manifest table + paths for the 1.1.0 layout
- Lead Quick Start with npx, the zero-clone install path

## [1.0.6] - 2026-06-21

### Added
- Codex monitor bridge (beta) — app-server bridge + re-arm + fresh-session launch (#41) (#148)
- Add OpenCode as a supported agent type (#136)

### Fixed
- Pin install to the bootstrapper's version, not main (#173)
- Engage the monitor bridge on codex 0.141 (ws transport + loaded-thread discovery) (#174)
- Escape hook command values via json_object (#175)
- Stop orphaned watch.sh from advancing the shared watermark past undelivered messages (#145)
- Resolve Codex thread by physical path so symlinked project paths match (#160) (#164)
- Validate writefile() byte count, not just sqlite3 exit code (#166)
- Pass sqlite3 -escape off so the char(31) separator stays raw (#165)
- Write hook files with writefile() to avoid sqlite3 caret-escaping (#158)
- Validate team names to prevent teams/ path traversal (#147)

### Documentation
- Worker guardrails + empty-poll OOM case study (#163) (#167)
- Add llms.txt for AI-agent orientation (#155)

## [1.0.5] - 2026-06-17

### Added
- Add thin Windows PowerShell launcher (#128)
- Tear down spawned crew members (#109) (#129)

### Fixed
- Isolate parallel --continue/--resume sessions sharing a session_id (#132)

## [1.0.4] - 2026-06-15

### Added
- Record git-describe provenance version (/agmsg version) (#122)
- Add native Windows agmsg helpers (#103)
- Readiness handshake by default (status=ready / --no-wait / --ready-timeout) (#113)
- Launch a new agent into tmux/terminal and auto-actas (#105)

### Fixed
- Busy_timeout on all DB connections — concurrent writes no longer drop (SQLITE_BUSY) (#115)
- Make the `monitor` mode and `delivery.sh set` work under Claude Code's sandboxed Bash tool (#106)
- Persist per-session watermark so restarts don't drop messages (#107) (#111)
- Resolve session's real project from subdir/worktree (#92) (#110)

### Documentation
- Show all four install paths (#90)

## [1.0.3] - 2026-06-11

### Fixed
- Download setup.sh to a tempfile instead of piping curl into bash (#98) (#100)
- Refuse interactive prompt when stdin is not a tty (#98) (#99)
- Avoid E2BIG on large settings.local.json (#95) (#97)

### Documentation
- README + agmsg.cc rework for PH-launch traffic conversion (#94)

## [1.0.2] - 2026-06-08

### Added
- Add CLI type auto-detection (#69)
- Add .claude-plugin/ manifests for Claude Code plugin marketplace (#81)
- Add GitHub Copilot CLI support (turn mode) (#74)
- Actas exclusivity lock — fix same-team multi-identity message leakage (#62) (#65)
- Override message store path via AGMSG_STORAGE_PATH (#59)
- Add support for gemini and antigravity (agy) agents (#45)

### Fixed
- Unblock npm Trusted Publisher OIDC + bin path
- Support native Windows (Git Bash + Codex hooks) (#73)
- Scope set turn/off watcher kill to the target project (#86)
- SKILL.md self-bootstrap and substitute name placeholder (#83) (#85)

### Documentation
- Add PRIVACY.md (required by Anthropic community marketplace submission) (#82)
- Handle empty TaskList explicitly to stop fresh-session loop (#71)
- Storage driver pluginization design (epic #51) (#52)

[1.3.0]: https://github.com/fujibee/agmsg/compare/v1.2.3...v1.3.0
[1.2.3]: https://github.com/fujibee/agmsg/compare/v1.2.2...v1.2.3
[1.2.2]: https://github.com/fujibee/agmsg/compare/v1.2.1...v1.2.2
[1.2.1]: https://github.com/fujibee/agmsg/compare/v1.2.0...v1.2.1
[1.2.0]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.6...v1.2.0
[1.2.0-rc.6]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.5...v1.2.0-rc.6
[1.2.0-rc.5]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.4...v1.2.0-rc.5
[1.2.0-rc.4]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.3...v1.2.0-rc.4
[1.2.0-rc.3]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.2...v1.2.0-rc.3
[1.2.0-rc.2]: https://github.com/fujibee/agmsg/compare/v1.2.0-rc.1...v1.2.0-rc.2
[1.2.0-rc.1]: https://github.com/fujibee/agmsg/compare/v1.1.13...v1.2.0-rc.1
[1.1.13]: https://github.com/fujibee/agmsg/compare/app-v0.4.0...v1.1.13
[1.1.12]: https://github.com/fujibee/agmsg/compare/v1.1.11...v1.1.12
[1.1.11]: https://github.com/fujibee/agmsg/compare/v1.1.10...v1.1.11
[1.1.10]: https://github.com/fujibee/agmsg/compare/app-v0.3.0...v1.1.10
[1.1.9]: https://github.com/fujibee/agmsg/compare/app-v0.2.0...v1.1.9
[1.1.8]: https://github.com/fujibee/agmsg/compare/app-v0.1.5...v1.1.8
[app-v0.1.5]: https://github.com/fujibee/agmsg/compare/v1.1.7...app-v0.1.5
[1.1.7]: https://github.com/fujibee/agmsg/compare/app-v0.1.4...v1.1.7
[1.1.6]: https://github.com/fujibee/agmsg/compare/app-v0.1.3...v1.1.6
[app-v0.1.3]: https://github.com/fujibee/agmsg/compare/app-v0.1.2...app-v0.1.3
[app-v0.1.2]: https://github.com/fujibee/agmsg/compare/app-v0.1.1...app-v0.1.2
[app-v0.1.1]: https://github.com/fujibee/agmsg/compare/v1.1.5...app-v0.1.1
[app-v0.1.0]: https://github.com/fujibee/agmsg/compare/v1.1.4...app-v0.1.0
[1.1.4]: https://github.com/fujibee/agmsg/compare/v1.1.3...v1.1.4
[1.1.3]: https://github.com/fujibee/agmsg/compare/v1.1.2...v1.1.3
[1.1.2]: https://github.com/fujibee/agmsg/compare/v1.1.1...v1.1.2
[1.1.1]: https://github.com/fujibee/agmsg/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/fujibee/agmsg/compare/v1.0.6...v1.1.0
[1.0.6]: https://github.com/fujibee/agmsg/compare/v1.0.5...v1.0.6
[1.0.5]: https://github.com/fujibee/agmsg/compare/v1.0.4...v1.0.5
[1.0.4]: https://github.com/fujibee/agmsg/compare/v1.0.3...v1.0.4
[1.0.3]: https://github.com/fujibee/agmsg/compare/v1.0.2...v1.0.3
[1.0.2]: https://github.com/fujibee/agmsg/releases/tag/v1.0.2

