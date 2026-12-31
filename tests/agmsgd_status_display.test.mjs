// A fixture never inherits the developer's terminal or agent session (#2046):
// every child of this file starts outside any pane, with self-naming off.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from 'node:assert/strict';
import { chmodSync, cpSync, mkdirSync, mkdtempSync, existsSync, readFileSync, realpathSync, rmSync, unlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { basename, join } from 'node:path';
import { execFileSync, spawn, spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import test from 'node:test';
import { openInstallDb } from '../scripts/daemon/db.mjs';
import { ensureCodexChannelSchema } from '../scripts/daemon/channels/codex-queue-store.mjs';
import { bootId } from '../scripts/daemon/executor.mjs';

const repo = fileURLToPath(new URL('../', import.meta.url));
const thread = '01a101a5-3599-7d62-a149-4c8182bcf007';
function fixture(t) {
  const root = mkdtempSync(join(tmpdir(), 'daemon-status-display-'));
  cpSync(join(repo, 'scripts'), join(root, 'scripts'), { recursive: true });
  mkdirSync(join(root, 'run'));
  mkdirSync(join(root, 'teams/test'), { recursive: true });
  const db = openInstallDb(join(root, 'run/install.db'));
  ensureCodexChannelSchema(db);
  t.after(() => db.close());
  const config = { name: 'test', agents: { alice: { registrations: [
    { type: 'codex', project: '/first' }, { type: 'codex', project: '/second' },
  ] } } };
  writeFileSync(join(root, 'teams/test/config.json'), JSON.stringify(config));
  writeFileSync(join(root, 'run/role-session.test__alice'), `type=codex\nsession=${thread}\ncodex_home=${root}\nupdated_at=${new Date().toISOString()}\n`);
  // Read-only liveness evidence points at this test process, never a real seat.
  writeFileSync(join(root, 'run/codex-bridge.test.alice.pid'), `${process.pid}\n`);
  writeFileSync(join(root, 'run/codex-bridge.test.alice.meta'), `pid=${process.pid}\ntype=codex\nproject=/second\n`);
  const status = (...flags) => execFileSync('bash', [join(root, 'scripts/daemon.sh'), 'status', ...flags], {
    encoding: 'utf8', env: { ...process.env, AGMSG_CONFIG: join(root, 'config.json') },
  });
  return { root, db, config, status };
}

// A stand-in for a running agmsgd, in its own process (the status commands
// block this one while they run): answers hello, then status, or seats with
// the rows given, or never answers seats when `mode` is "silent". The install
// record is set to point at it, as a running daemon's would.
async function fakeDaemon(t, { root, db }, { codex = [], terminalPoke = [], grokQueue = [], mode = 'answer' } = {}) {
  const socket = join(root, 'run/d.sock');
  const child = spawn(process.execPath, ['-e', `
    const net = require('node:net');
    const [socket, mode, rows, tpRows, gqRows] = process.argv.slice(1);
    net.createServer((c) => { let b = '', n = 0;
      c.on('data', (d) => { b += d; let i;
        while ((i = b.indexOf('\\n')) >= 0) { const msg = JSON.parse(b.slice(0, i)); b = b.slice(i + 1); n += 1;
          if (msg.type === 'hello') c.write(JSON.stringify({ type: 'hello_ok' }) + '\\n');
          else if (msg.type === 'status') { c.write(JSON.stringify({ type: 'status', ok: true, gen: 1 }) + '\\n'); c.end(); }
          else if (msg.type === 'seats' && mode !== 'silent') {
            c.write(JSON.stringify({ type: 'seats', codex: { polled: true, seats: JSON.parse(rows) }, claude_code: { polled: true, seats: [] }, terminal_poke: { polled: true, seats: JSON.parse(tpRows) }, grok_queue: { polled: true, seats: JSON.parse(gqRows) } }) + '\\n'); c.end(); } } });
    }).listen(socket, () => console.log('up'));
  `, socket, mode, JSON.stringify(codex), JSON.stringify(terminalPoke), JSON.stringify(grokQueue)], { stdio: ['ignore', 'pipe', 'inherit'] });
  t.after(() => child.kill());
  await new Promise((resolve) => child.stdout.once('data', resolve));
  db.prepare("UPDATE daemon_owner SET gen=1, state='ready', socket=?, executor_pid=?, executor_boot_id=?").run(socket, child.pid, bootId());
  db.prepare("UPDATE daemon_intent SET desired='on'").run();
  db.prepare("UPDATE meta SET node_path=?").run(process.execPath);
  return child;
}

const runAsync = (root, flags = []) => new Promise((resolve, reject) => {
  const child = spawn('bash', [join(root, 'scripts/daemon.sh'), 'status', ...flags], { env: { ...process.env, AGMSG_CONFIG: join(root, 'config.json') } });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  child.on('error', reject);
  child.on('close', () => resolve(out));
});

function codexStartupFixture(t, names) {
  const setup = fixture(t);
  const { root, config } = setup;
  const profile = join(root, 'profile');
  mkdirSync(profile);
  config.agents = Object.fromEntries(names.map(name => [name, { registrations: [{ type: 'codex', project: root }] }]));
  writeFileSync(join(root, 'teams/test/config.json'), JSON.stringify(config));
  unlinkSync(join(root, 'run/codex-bridge.test.alice.pid'));
  const old = name => `team=test\nagent=${name}\ntype=codex\nproject=${root}\nsession=${thread}\ncodex_home=${root}\n`;
  for (const name of names) writeFileSync(join(root, `run/role-session.test__${name}`), old(name));
  const env = { ...process.env, CODEX_HOME: profile, AGMSG_SELF_NAME: 'off', AGMSG_AGENT_PID: String(process.pid),
    AGMSG_CONFIG: join(root, 'config.json'), AGMSG_STORAGE_PATH: root,
    AGMSG_CODEX_BRIDGE_LAUNCHER: '1', AGMSG_CODEX_SEAT_KEY: 'invalid!', AGMSG_CODEX_BRIDGE_APP_SERVER: '' };
  for (const key of ['CODEX_THREAD_ID', 'CODEX_SESSION_ID', 'HERDR_ENV', 'HERDR_PANE_ID', 'HERDR_SOCKET_PATH', 'TMUX', 'TMUX_PANE', 'TERM_PROGRAM', 'ORCA_TERMINAL_HANDLE', 'AGMSG_TERMINAL_DRIVER']) delete env[key];
  const start = (id, extra = {}) => execFileSync(process.platform === 'darwin' ? '/bin/bash' : 'bash', [join(root, 'scripts/session-start.sh'), 'codex', root], {
    encoding: 'utf8', input: JSON.stringify({ session_id: id }), env: { ...env, ...extra },
  });
  const startAsync = (id, extra = {}) => {
    const child = spawn(process.platform === 'darwin' ? '/bin/bash' : 'bash', [join(root, 'scripts/session-start.sh'), 'codex', root], { env: { ...env, ...extra } });
    child.stdin.end(JSON.stringify({ session_id: id }));
    let output = '';
    child.stdout.on('data', data => { output += data; });
    child.stderr.on('data', data => { output += data; });
    const timer = setTimeout(() => child.kill(), 10000);
    const done = new Promise(resolve => child.on('close', code => { clearTimeout(timer); resolve({ code, output }); }));
    t.after(() => child.kill());
    return { done };
  };
  return { ...setup, profile, old, start, startAsync, record: name => readFileSync(join(root, `run/role-session.test__${name}`), 'utf8') };
}

async function waitForFile(path) {
  const deadline = Date.now() + 5000;
  while (!existsSync(path) && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 10));
  assert.ok(existsSync(path), `timed out waiting for ${path}`);
}

test('Codex startup refreshes the sole destination from the current hook thread without replacing a live owner', async t => {
  const { root, db, profile, start, startAsync, record, old, status } = codexStartupFixture(t, ['alice']);
  const current = '01a13352-3599-7d62-a149-4c8182bcf008';
  start(current);
  assert.match(record('alice'), new RegExp(`session=${current}\\n`));
  assert.ok(record('alice').includes(`codex_home=${realpathSync(profile)}\n`));
  const add = (state, id) => db.prepare("INSERT INTO beta_codex_queue(seat, codex_home, thread, up_to, nonce, state, children, created_at) VALUES (json_array('test','alice'), ?, ?, '1', 'n', ?, '{}', datetime('now'))").run(root, id, state);
  assert.match(status(), /alice: destination recorded\n/);
  add('expired', '01a13352-3599-7d62-a149-4c8182bcf0ff');
  add('confirmed', current);
  assert.doesNotMatch(status(), /actas <name>/);
  add('expired', current);
  assert.ok(status().includes(`$${basename(root)} actas <name>`));
  const live = `${old('alice')}owner=${thread}.${process.pid}\n`;
  writeFileSync(join(root, 'run/role-session.test__alice'), live);
  assert.match(start(current), /not connected to a seat yet.*\$.* actas <name>/);
  assert.equal(record('alice'), live);

  // Gate both writers after the owner decision, but signal lock attempts before
  // acquisition. With no shared lock, B passes the old decision and overwrites A.
  const library = join(root, 'scripts/lib/role-session.sh');
  let source = readFileSync(library, 'utf8');
  source = source.replace('  agmsg_lock_acquire "$dir" || return 1', '  : > "$AGMSG_TEST_WRITE_GATE.attempt.$SESSION_ID"\n  agmsg_lock_acquire "$dir" || return 1');
  source = source.replace('  # The naming mark', '  : > "$AGMSG_TEST_WRITE_GATE.ready.$bare_sid"\n  for gate_tick in {1..500}; do [ -f "$AGMSG_TEST_WRITE_GATE.go.$bare_sid" ] && break; sleep 0.01; done\n  # The naming mark');
  writeFileSync(library, source);
  writeFileSync(join(root, 'run/role-session.test__alice'), old('alice'));
  const second = '01a13352-3599-7d62-a149-4c8182bcf010';
  const gate = join(root, 'writer-gate');
  const first = startAsync(current, { AGMSG_TEST_WRITE_GATE: gate });
  await waitForFile(`${gate}.ready.${current}`);
  const next = startAsync(second, { AGMSG_TEST_WRITE_GATE: gate });
  await waitForFile(`${gate}.attempt.${second}`);
  writeFileSync(`${gate}.go.${current}`, '');
  assert.equal((await first.done).code, 0);
  writeFileSync(`${gate}.go.${second}`, '');
  const result = await next.done;
  assert.equal(result.code, 0);
  assert.match(result.output, /not connected to a seat yet/);
  assert.match(record('alice'), new RegExp(`session=${current}\\n`));
});

test('Codex startup with two seats never picks one by pane and epoch, and changes neither record', t => {
  const { root, start, record, old } = codexStartupFixture(t, ['alice', 'bob']);
  const current = '01a13352-3599-7d62-a149-4c8182bcf009';
  const ref = 'tmux:/tmp/agmsg-hook-tmux:%4';
  const pane = { TMUX: '/tmp/agmsg-hook-tmux,321,0', TMUX_PANE: '%4' };
  const mark = name => `${old(name)}named_ref=${ref}\nnamed_epoch=pid=321\n`;
  writeFileSync(join(root, 'run/spawn.test__bob'), `${ref}\t${root}\tcodex\n`);
  writeFileSync(join(root, 'run/role-session.test__bob'), mark('bob'));
  // The pane comes from Codex's shared app-server, so it cannot tell the seats apart.
  assert.match(start(current, pane), /not connected to a seat yet.*\$.* actas <name>/);
  assert.equal(record('bob'), mark('bob'));
  assert.equal(record('alice'), old('alice'));
  writeFileSync(join(root, 'run/spawn.test__alice'), `${ref}\t${root}\tcodex\n`);
  writeFileSync(join(root, 'run/role-session.test__alice'), mark('alice'));
  assert.match(start(current, pane), /not connected to a seat yet.*\$.* actas <name>/);
  assert.equal(record('alice'), mark('alice'));
  assert.equal(record('bob'), mark('bob'));
  assert.match(start(current), /not connected to a seat yet.*\$.* actas <name>/);
});

test('daemon status defaults to readable text and emits only JSON with --json', t => {
  const { status } = fixture(t);
  const text = status();
  assert.match(text, /agmsgd has never been started/);
  assert.doesNotMatch(text, /"exitCode"|"codex_seats"/);
  const json = JSON.parse(status('--json'));
  assert.equal(json.exitCode, 0);
  // Seat state is only in the running agmsgd's memory; with none running there
  // is nothing to show, and it says so.
  assert.equal(json.codex_seats.state, 'daemon_not_running');
  assert.deepEqual(json.codex_seats.seats, []);
});

test('with agmsgd not running, status says so instead of showing an empty seat list', t => {
  const { status } = fixture(t);
  assert.match(status(), /agmsgd is not running; there is no seat state to show/);
});

// A caller in its own pid namespace (a Linux sandbox) sees neither the
// executor's pid nor its socket; only the heartbeat says agmsgd is running.
function unseenExecutor({ root, db }, at) {
  db.prepare("UPDATE daemon_owner SET gen=1, state='ready', socket=?, executor_pid=?, executor_boot_id=?").run(join(root, 'run/no.sock'), spawnSync(process.execPath, ['-e', '']).pid, bootId());
  db.prepare("UPDATE daemon_intent SET desired='on'").run();
  db.prepare("UPDATE meta SET install_id='display-test', node_path=?").run(process.execPath);
  writeFileSync(join(root, 'run/agmsgd-heartbeat.json'), JSON.stringify({ install_id: 'display-test', gen: 1, sequence: 1, at: at.toISOString(), pid_ns: 'pid:[0]' }));
}

test('a fresh heartbeat from an unseen executor: the seat lines do not say agmsgd is not running', { skip: process.platform !== 'linux' }, t => {
  const f = fixture(t);
  unseenExecutor(f, new Date());
  const text = f.status();
  assert.match(text, /agmsgd is running .*recent heartbeat/);
  assert.match(text, /Codex seats: agmsgd is running but did not answer in time/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test('a stale heartbeat from an unseen executor: the seat lines still say agmsgd is not running', { skip: process.platform !== 'linux' }, async t => {
  const f = fixture(t);
  unseenExecutor(f, new Date(Date.now() - 60000));
  const text = await runAsync(f.root);
  assert.match(text, /^Seats: agmsgd is not running; there is no seat state/m);
  assert.match(text, /^Codex seats: agmsgd is not running; there is no seat state/m);
});

test('with agmsgd running but silent on seats, status says it did not answer', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, { mode: 'silent' });
  const text = await runAsync(f.root);
  assert.match(text, /agmsgd is running but did not answer in time/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test('multiple project registrations produce one seat line', t => {
  const { status } = fixture(t);
  assert.equal(status().split('\n').filter(line => line.startsWith('Codex test/alice:')).length, 1);
});

test('terminal-poke seats are shown with the channel\'s own status vocabulary', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    terminalPoke: [
      { seat: JSON.stringify(['test', 'agy1']), state: 'notified', reason: '' },
      { seat: JSON.stringify(['test', 'g1']), state: 'pending', reason: 'not_ready:agent_status_blocked' },
      { seat: JSON.stringify(['test', 'g2']), state: 'unaddressable', reason: 'no_pane' },
      { seat: JSON.stringify(['test', 'g3']), state: 'unaddressable', reason: 'pane_gone' },
      { seat: JSON.stringify(['test', 'g4']), state: 'unaddressable', reason: 'no_verified_input_box:gemini' },
      { seat: JSON.stringify(['test', 'g5']), state: 'pending', reason: 'unknown:herdr_not_on_path' },
    ],
  });
  const text = await runAsync(f.root);
  assert.match(text, /Terminal poke test\/agy1: notified via terminal poke/);
  assert.match(text, /Terminal poke test\/g1: pending: seat is not ready \(agent_status_blocked\)/);
  assert.match(text, /Terminal poke test\/g2: agmsgd cannot reach this seat \(no native channel, no pane\)/);
  assert.match(text, /Terminal poke test\/g3: pane gone/);
  // scope decision (2026-11-14): a type with no real-pane-verified
  // input-box marker is shown, never silently hidden, even without --all.
  assert.match(text, /Terminal poke test\/g4: agmsgd cannot reach this seat yet: no verified input-box check for type gemini/);
  // A resident agmsgd whose PATH lacks the pane's terminal CLI says which
  // CLI and what to do, not a generic "could not be checked".
  assert.match(text, /Terminal poke test\/g5: pending: agmsgd cannot find herdr on its PATH \(from a shell where herdr works, run agmsg daemon stop, then agmsg daemon start\)/);
});

test('terminal poke: an ambiguous seat names its candidate panes', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    terminalPoke: [{ seat: JSON.stringify(['test', 'agy1']), state: 'unaddressable', reason: 'ambiguous:herdr:/s:w1:p1 herdr:/s:w1:p2' },
      { seat: JSON.stringify(['test', 'agy3']), state: 'unaddressable', reason: 'ambiguous:seats_without_pane:test/agy4 pane:herdr:/s:w1:p9' }],
  });
  const text = await runAsync(f.root);
  assert.match(text, /Terminal poke test\/agy1: agmsgd cannot reach this seat: more than one pane runs this seat's agent in its project \(herdr:\/s:w1:p1 herdr:\/s:w1:p2\)/);
  assert.match(text, /test\/agy3: .*herdr:\/s:w1:p9 runs this seat's agent, but test\/agy4 \(same type and project, no pane recorded\) could be the one in it/);
});

test('grok queue seats are shown with the channel\'s own status vocabulary', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    grokQueue: [
      { seat: JSON.stringify(['test', 'ga1']), state: 'notified', reason: '' },
      { seat: JSON.stringify(['test', 'ga2']), state: 'notified', reason: 'socket_dir_perms_lax' },
      { seat: JSON.stringify(['test', 'ga3']), state: 'unaddressable', reason: 'process_gone' },
      { seat: JSON.stringify(['test', 'ga4']), state: 'unaddressable', reason: 'first_turn_pending' },
      { seat: JSON.stringify(['test', 'ga5']), state: 'pending', reason: 'nudge_timeout' },
      { seat: JSON.stringify(['test', 'ga6']), state: 'unaddressable', reason: "leader_socket_unknown:could not list processes to find grok's leader (ps exit 1: denied)" },
    ],
  });
  const text = await runAsync(f.root);
  assert.match(text, /Grok queue test\/ga1: notified via grok queue$/m);
  assert.match(text, /Grok queue test\/ga2: notified via grok queue \(warning: the leader socket's directory is readable\/writable by group or other/);
  assert.match(text, /Grok queue test\/ga3: session process gone/);
  assert.match(text, /Grok queue test\/ga4: pending: on the welcome screen, delivered after its first turn ends/);
  assert.match(text, /Grok queue test\/ga5: pending: nudge_timeout/);
  // An empty socket the hooks could not vouch for shows why, not "not in leader mode".
  assert.match(text, /Grok queue test\/ga6: agmsgd cannot reach this seat: could not list processes to find grok's leader \(ps exit 1: denied\)/);
});

test('grok queue: an empty leader socket says use_leader on, off, in another table, or unreadable apart', async t => {
  const f = fixture(t);
  const home = join(f.root, 'grokhome');
  mkdirSync(home);
  const prior = process.env.GROK_HOME;
  process.env.GROK_HOME = home;
  t.after(() => { if (prior === undefined) delete process.env.GROK_HOME; else process.env.GROK_HOME = prior; });
  await fakeDaemon(t, f, {
    grokQueue: [{ seat: JSON.stringify(['test', 'gl1']), state: 'unaddressable', reason: 'leader_socket_unknown' }],
  });
  const say = async cfg => {
    if (cfg === null) rmSync(join(home, 'config.toml'), { force: true });
    else writeFileSync(join(home, 'config.toml'), cfg);
    return runAsync(f.root);
  };
  assert.match(await say('[cli]\nuse_leader = true\n'), /gl1: agmsgd cannot reach this seat: use_leader is on in .* but no grok leader was found/);
  assert.match(await say('[cli]\nuse_leader = false\n'), /gl1: agmsgd cannot reach this seat: grok is not running in leader mode/);
  // use_leader in some other table is not the [cli] one.
  assert.match(await say('[cli]\nuse_leader = false\n[other]\nuse_leader = true\n'), /gl1: .*not running in leader mode/);
  // No file: nothing was read, so neither on nor off is claimed.
  const unread = await say(null);
  assert.match(unread, /gl1: .*could not be read to tell whether use_leader is on/);
  assert.doesNotMatch(unread, /not running in leader mode/);
});

test('grok queue seats not yet on agmsgd delivery are hidden without --all, shown with it', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    grokQueue: [
      { seat: JSON.stringify(['test', 'ga1']), state: 'unaddressable', reason: 'not_registered_for_agmsgd' },
    ],
  });
  const plain = await runAsync(f.root);
  assert.doesNotMatch(plain, /Grok queue test\/ga1/);
  const withAll = await runAsync(f.root, ['--all']);
  assert.match(withAll, /Grok queue test\/ga1: agmsgd cannot reach this seat yet \(not on agmsgd delivery, or no SessionStart has run\)/);
});

test('grok queue: a recorded pending reason (SessionStart/Stop both could not find the session) is shown unconditionally, never behind --all (Linux real-machine round)', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    grokQueue: [
      { seat: JSON.stringify(['test', 'ga1']), state: 'unaddressable', reason: 'not_registered_for_agmsgd:SessionStart could not find session sess-1 in /home/x/.grok/active_sessions.json' },
    ],
  });
  const plain = await runAsync(f.root);
  assert.match(plain, /Grok queue test\/ga1: agmsgd cannot reach this seat: SessionStart could not find session sess-1 in \/home\/x\/\.grok\/active_sessions\.json/);
});

test('grok queue: a recorded pending reason alongside process_gone is shown too, not only the missing-witness case (review on #1979, finding 1)', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, {
    grokQueue: [
      { seat: JSON.stringify(['test', 'ga1']), state: 'unaddressable', reason: 'process_gone:Stop could not find session sess-2 in /home/x/.grok/active_sessions.json either' },
    ],
  });
  const plain = await runAsync(f.root);
  assert.match(plain, /Grok queue test\/ga1: agmsgd cannot reach this seat: Stop could not find session sess-2 in \/home\/x\/\.grok\/active_sessions\.json either/);
});

test('a recorded Node that is gone does not turn a running agmsgd into "not running": the seat state is still fetched', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, { codex: [{ seat: JSON.stringify(['test', 'alice']), thread, codex_home: '/profile', state: 'blocked', reason: 'codex_executable_unavailable:run_agmsg_daemon_enable', since: new Date().toISOString() }] });
  f.db.prepare('UPDATE meta SET node_path=?').run(join(f.root, 'no-such-node'));
  rmSync(join(f.root, 'run/codex-bridge.test.alice.pid'));
  const text = await runAsync(f.root);
  assert.match(text, /Codex executable unavailable/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test('a seat-state helper that cannot run is reported with its real error, never as "not running"', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f);
  rmSync(join(f.root, 'scripts/daemon/seat-query.mjs'));
  const text = await runAsync(f.root);
  assert.match(text, /Codex seats: the seat state of agmsgd could not be read: .*seat-query/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test("the helper's own failure (state=unreadable then its error) is shown with that error", async t => {
  const f = fixture(t);
  await fakeDaemon(t, f);
  writeFileSync(join(f.root, 'scripts/daemon/seat-query.mjs'),
    "process.stdout.write('state=unreadable\\n'); process.stderr.write('seat-query: review-db-read-error\\n'); process.exit(0);\n");
  const text = await runAsync(f.root);
  assert.match(text, /Codex seats: the seat state of agmsgd could not be read: .*review-db-read-error/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test('a helper answer with an unknown state is an error with that state named, never "not running"', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f);
  writeFileSync(join(f.root, 'scripts/daemon/seat-query.mjs'), "process.stdout.write('state=garbled\\n');\n");
  const text = await runAsync(f.root);
  assert.match(text, /could not be read: unexpected seat state 'garbled'/);
  assert.doesNotMatch(text, /agmsgd is not running/);
});

test('a running agmsgd whose process cannot be confirmed alive and that does not answer is reported as unconfirmed, not stopped', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, { mode: 'silent' });
  // An old-format boot record: a live pid cannot be told from another boot.
  // No socket either, or the status answer alone would prove it is running.
  f.db.prepare("UPDATE daemon_owner SET executor_boot_id='12345', socket=?").run(join(f.root, 'run/no.sock'));
  const text = await runAsync(f.root);
  assert.match(text, /could not be confirmed to be running/);
  assert.doesNotMatch(text, /agmsgd is not running; there is no seat state/);
});

test('bridge display uses every registered project and does not repeat a contradictory cached verdict', async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, { codex: [{ seat: JSON.stringify(['test', 'alice']), thread, codex_home: '/profile', state: 'blocked', reason: 'bridge_state_unknown', since: new Date().toISOString() }] });
  const text = await runAsync(f.root);
  assert.match(text, /bridge process running/);
  assert.doesNotMatch(text, /bridge.*unknown|bridge could not be verified/);
});

test("the daemon's recorded reason for a seat is shown, fetched from the running agmsgd", async t => {
  const f = fixture(t);
  await fakeDaemon(t, f, { codex: [{ seat: JSON.stringify(['test', 'alice']), thread, codex_home: '/profile', state: 'blocked', reason: 'codex_executable_unavailable:run_agmsg_daemon_enable', since: new Date().toISOString() }] });
  rmSync(join(f.root, 'run/codex-bridge.test.alice.pid'));
  const text = await runAsync(f.root);
  assert.match(text, /Codex executable unavailable/);
});


test('old destinations are counted by default and available with --all after current seats', t => {
  const { root, db, config, status } = fixture(t);
  config.agents.ancient = { registrations: [{ type: 'codex', project: '/old' }] };
  writeFileSync(join(root, 'teams/test/config.json'), JSON.stringify(config));
  writeFileSync(join(root, 'run/role-session.test__ancient'), 'updated_at=2020-01-01T00:00:00Z\n');
  const text = status();
  assert.doesNotMatch(text, /Codex test\/ancient:/);
  assert.match(text, /1 older destination records hidden.*--all/);
  const all = status('--all');
  assert.match(all, /Codex test\/ancient:/);
  assert.ok(all.indexOf('Codex test/alice:') < all.indexOf('Codex test/ancient:'));
  db.prepare("INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at) VALUES (?, ?, ?, '{}', 'old-pending', 'pending', 'incomplete', '2020-01-01T00:00:00Z')")
    .run(JSON.stringify(['test', 'ancient']), root, thread);
  assert.match(status(), /Codex test\/ancient:.*waiting for delivery confirmation/);
});

test('never-recorded seats are not counted as older destinations, but pending evidence stays visible', t => {
  const { root, db, config, status } = fixture(t);
  config.agents = { fresh: { registrations: [{ type: 'codex', project: '/fresh' }] } };
  writeFileSync(join(root, 'teams/test/config.json'), JSON.stringify(config));
  for (const flags of [[], ['--all']]) {
    const text = status(...flags);
    assert.doesNotMatch(text, /older destination|Older destination|Codex test\/fresh:/);
    assert.match(text, /agmsgd has never been started/);
  }
  db.prepare("INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at) VALUES (?, ?, ?, '{}', 'fresh-pending', 'pending', 'incomplete', '2020-01-01T00:00:00Z')")
    .run(JSON.stringify(['test', 'fresh']), root, thread);
  assert.match(status(), /Codex test\/fresh: no destination record;.*waiting for delivery confirmation/);
});

test('installer restart guidance tells users to resume, refresh their destination, and check status', () => {
  const source = readFileSync(join(repo, 'install.sh'), 'utf8');
  const fn = source.match(/agmsg_install_restart_guidance\(\) \{[\s\S]*?\n\}/)[0];
  const output = execFileSync('bash', ['-c', `${fn}\nSKILL_DIR=/tmp/isolated-install\nagmsg_install_restart_guidance`], { encoding: 'utf8' });
  assert.match(output, /close and reopen/);
  assert.match(output, /Resume the same conversation.*actas/);
  assert.match(output, /\/tmp\/isolated-install\/scripts\/agmsg daemon status/);
  assert.match(output, /does not register agmsgd to start at login/);
  assert.equal((source.match(/^  agmsg_install_restart_guidance$/gm) ?? []).length, 1);
  assert.equal((source.match(/^agmsg_install_restart_guidance$/gm) ?? []).length, 1);
});

test('installer points at agmsgd only while it is off, and never turns it on', t => {
  const source = readFileSync(join(repo, 'install.sh'), 'utf8');
  const fn = source.match(/agmsg_install_daemon_hint\(\) \{[\s\S]*?\n\}/)[0];
  const skill = mkdtempSync(join(tmpdir(), 'agmsg-install-hint-'));
  t.after(() => rmSync(skill, { recursive: true, force: true }));
  const intentLib = join(repo, 'scripts', 'lib', 'daemon-intent.sh');
  const hint = () => execFileSync('bash', ['-c', `. "$2"\n${fn}\nagmsg_install_daemon_hint "$1"`, 'bash', skill, intentLib], { encoding: 'utf8' });
  // No install record yet (a fresh install): off.
  assert.match(hint(), /agmsgd \(beta\) delivers notices.*Turn it on with: bash .*\/scripts\/agmsg daemon enable/);
  mkdirSync(join(skill, 'run'));
  const setIntent = (desired) => execFileSync('sqlite3', [join(skill, 'run', 'install.db'),
    `DROP TABLE IF EXISTS daemon_intent; CREATE TABLE daemon_intent (desired TEXT); INSERT INTO daemon_intent VALUES ('${desired}');`]);
  setIntent('off');
  assert.match(hint(), /daemon enable/);
  setIntent('on');
  assert.equal(hint(), '');
  // A record that is there but cannot be read is not "off": no hint.
  writeFileSync(join(skill, 'run', 'install.db'), 'not a database');
  assert.equal(hint(), '');
  assert.equal((source.match(/^  agmsg_install_daemon_hint "\$SKILL_DIR"$/gm) ?? []).length, 1);
  assert.equal((source.match(/^agmsg_install_daemon_hint "\$SKILL_DIR"$/gm) ?? []).length, 1);
});

test('pending confirmations remain discoverable after a seat registration is removed', t => {
  const { db, root, status } = fixture(t);
  db.prepare("INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at) VALUES (?, ?, ?, '{}', 'removed-pending', 'pending', 'incomplete', '2020-01-01T00:00:00Z')")
    .run(JSON.stringify(['test', 'removed']), root, thread);
  const summary = status();
  assert.match(summary, /Pending confirmations for unregistered seats: 1.*--all/);
  assert.doesNotMatch(summary, /Codex test\/removed:/);
  assert.match(status('--all'), /Codex test\/removed: unregistered; past destination; confirmation pending since 2020-01-01T00:00:00Z/);
  assert.equal(JSON.parse(status('--json')).codex_pending.length, 1);
  assert.equal(db.prepare('SELECT state FROM beta_codex_queue').get().state, 'pending');
});

test('status suppresses managed SQLite experimental notices but retains ordinary warnings', t => {
  const { root } = fixture(t);
  const entry = join(root, 'scripts/daemon/status.mjs');
  writeFileSync(entry, readFileSync(entry, 'utf8') + '\nprocess.emitWarning("SQLite is an experimental feature", "ExperimentalWarning");\nprocess.emitWarning("fixture ordinary warning");\n');
  const result = spawnSync('bash', [join(root, 'scripts/daemon.sh'), 'status'], { encoding: 'utf8', env: { ...process.env, AGMSG_CONFIG: join(root, 'config.json') } });
  assert.equal(result.status, 0);
  assert.doesNotMatch(result.stderr, /ExperimentalWarning|SQLite is an experimental/);
  assert.match(result.stderr, /fixture ordinary warning/);
});

test('launcher ignores temporary npx PATH entries and still gives the permanent command check', () => {
  const root = mkdtempSync(join(tmpdir(), 'launcher-npx-status-'));
  const transient = join(root, '_npx/temporary/node_modules/.bin');
  mkdirSync(transient, { recursive: true });
  const entry = join(transient, 'agmsg');
  writeFileSync(entry, '#!/bin/sh\n# agmsg npm bootstrapper\n');
  chmodSync(entry, 0o755);
  const output = execFileSync('bash', ['-c', 'source "$1"; agmsg_launcher_install "$2"', '_', join(repo, 'scripts/lib/agmsg-launcher.sh'), join(root, 'install')], {
    encoding: 'utf8', env: { ...process.env, AGMSG_BIN_DIR: join(root, 'bin'), PATH: `${transient}:/usr/bin:/bin:/usr/sbin:/sbin` },
  });
  assert.doesNotMatch(output, /currently resolves to|_npx|older npm/);
  assert.match(output, /open a new terminal and run: command -v agmsg/);
});

test('JSON status exposes persisted child start-witness failure details', t => {
  const { db, root, status } = fixture(t);
  const children = { state: 'unreadable', reason: 'child_start_witness_unavailable', pgid: 4242,
    witness_failures: ['powershell.exe failed: code=ENOENT', 'pwsh.exe failed: code=ENOENT'] };
  db.prepare("INSERT INTO beta_codex_queue (seat,codex_home,thread,up_to,nonce,state,children,created_at) VALUES (?, ?, ?, '{}', 'witness-unavailable', 'pending', ?, '2020-01-01T00:00:00Z')")
    .run(JSON.stringify(['test', 'alice']), root, thread, JSON.stringify(children));
  const pending = JSON.parse(status('--json')).codex_pending;
  assert.equal(pending.length, 1);
  assert.deepEqual(JSON.parse(pending[0].children), children);
  assert.equal(db.prepare('SELECT state FROM beta_codex_queue').get().state, 'pending');
  children.expiration_reason = 'child_start_witness_timeout';
  db.prepare("UPDATE beta_codex_queue SET state='expired', children=?").run(JSON.stringify(children));
  const expired = JSON.parse(status('--json')).codex_expired;
  assert.equal(expired[0].state, 'expired');
  assert.deepEqual(JSON.parse(expired[0].children), children);
});

test('status exposes the last poll timeout with channel, seat and reason in text and JSON', (t) => {
  const { root } = fixture(t);
  writeFileSync(join(root, 'run/poll-timeout.json'), JSON.stringify({ at: '2026-10-25T00:00:00Z', channel: 'codex', seat: '["test","alice"]', reason: 'seat_poll_deadline' }));
  const script = join(root, 'scripts/daemon/status.mjs');
  const result = spawnSync(process.execPath, [script, root, '--json'], { encoding: 'utf8' });
  assert.equal(JSON.parse(result.stdout).poll_timeout.reason, 'seat_poll_deadline');
  const plain = spawnSync(process.execPath, [script, root], { encoding: 'utf8' });
  assert.match(plain.stdout, /Last poll timeout: codex.*alice.*seat_poll_deadline/);
});
