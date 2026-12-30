import test from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { chmodSync, cpSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const RECIPIENT = `age1${'q'.repeat(58)}`;
const SIGN_KEY = 'A'.repeat(43);

// A server that answers the device approval of the accounts contract and records what it was sent.
async function approvalServer(t, { codeStatus = 200, codeBody, features = ['device-approval', 'env-markers'] } = {}) {
  const seen = { code: [], poll: 0 };
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString()) : {};
      const send = (status, doc) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(doc)); };
      if (req.url === '/v1/health') return send(200, { status: 'ok', protocol_version: 1, features });
      if (req.url === '/v1/device/code') {
        seen.code.push(body);
        if (codeStatus !== 200) return send(codeStatus, codeBody);
        return send(200, { device_code: 'dc-1', user_code: 'ABCD-1234', verification_uri: `http://127.0.0.1:${server.address().port}/approve`, expires_in: 900, interval: 1 });
      }
      if (req.url === '/v1/device/token') {
        seen.poll += 1;
        if (seen.poll === 1) return send(400, { error: 'authorization_pending' });
        return send(200, { device_id: 'dev-new', nonce: 'nonce-1' });
      }
      // The team's member list, which reapprove reads after an approval to see the team is there.
      if (req.url === '/v1/members') return send(200, { members: [] });
      return send(404, { error: 'not_found' });
    });
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  t.after(() => new Promise(r => server.close(r)));
  return { seen, origin: `http://127.0.0.1:${server.address().port}` };
}

function install(t, origin, endpoint = origin) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-reapprove-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
  chmodSync(path.join(root, 'scripts', 'remote.sh'), 0o755);
  mkdirSync(path.join(root, 'run'), { recursive: true });
  mkdirSync(path.join(root, 'teams', 'alpha'), { recursive: true });
  const config = { name: 'alpha', remote_binding: { endpoint, remote_team_id: 'team-1', connected_at: '2026-11-30T00:00:00Z', disconnected_at: null, cursor: 42 } };
  writeFileSync(path.join(root, 'teams', 'alpha', 'config.json'), JSON.stringify(config));
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'standalone\n');
  // Stands in for the shared token module: logs how it was called, answers like it.
  writeFileSync(path.join(root, 'fake-device-token.mjs'), `
import { appendFileSync } from 'node:fs';
const [cmd, ...args] = process.argv.slice(2);
appendFileSync(process.env.FAKE_LOG, JSON.stringify([cmd, ...args]) + '\\n');
if (cmd === 'keys') process.stdout.write(JSON.stringify({ device_recipient: '${RECIPIENT}', device_sign_key: '${SIGN_KEY}' }));
else if (cmd === 'code-body') {
  // The one device-code body builder (device-token.mjs code-body): keys, machine,
  // team, and env_markers only when the server lists env-markers.
  const opt = (f) => { const i = args.indexOf(f); return i >= 0 ? args[i + 1] : undefined; };
  const features = (opt('--features') ?? '').split(/\\s+/).filter(Boolean);
  const body = { client_id: 'agmsg-cli', machine_name: opt('--machine') ?? 'machine', device_recipient: '${RECIPIENT}', device_sign_key: '${SIGN_KEY}' };
  if (opt('--team')) body.team_ids = [opt('--team')];
  if (features.includes('env-markers')) body.env_markers = [];
  process.stdout.write(JSON.stringify(body));
}
else if (cmd === 'adopt') { if (process.env.FAKE_ADOPT) { process.stdout.write(process.env.FAKE_ADOPT); process.exit(1); } }
else if (cmd === 'sign-grant') process.stdout.write(JSON.stringify({ status: 'ok', body: { client_id: 'agmsg-cli', device_id: 'dev-old', nonce: 'n-9', audience: args[0], team_ids: args.slice(1), sig: 'SIG' } }));
else process.exit(2);
`);
  return { root, config: path.join(root, 'teams', 'alpha', 'config.json'), log: path.join(root, 'fake.log') };
}
function run(box, args, extra = {}) {
  const env = { ...process.env, AGMSG_DEVICE_TOKEN_MODULE: path.join(box.root, 'fake-device-token.mjs'), FAKE_LOG: box.log, ...extra };
  for (const key of ['AGMSG_HOME', 'AGMSG_INSTALL_HOME']) delete env[key];
  return new Promise((resolve) => {
    const child = spawn('bash', [path.join(box.root, 'scripts', 'remote.sh'), ...args], { env });
    let stdout = ''; let stderr = '';
    child.stdout.on('data', d => { stdout += d; });
    child.stderr.on('data', d => { stderr += d; });
    child.on('close', status => resolve({ status, stdout, stderr }));
  });
}
const calls = box => (existsSync(box.log) ? readFileSync(box.log, 'utf8').trim().split('\n').map(l => JSON.parse(l)) : []);

test('reapprove sends the device keys, shows the address and code, adopts the answer, and leaves the binding as it was', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const before = readFileSync(box.config, 'utf8');
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop']);
  assert.equal(result.status, 0, result.stderr);
  const [request] = server.seen.code;
  assert.deepEqual(Object.keys(request).sort(), ['client_id', 'device_recipient', 'device_sign_key', 'env_markers', 'machine_name', 'team_ids']);
  assert.equal(request.device_recipient, RECIPIENT);
  assert.equal(request.device_sign_key, SIGN_KEY);
  assert.equal(request.machine_name, 'laptop');
  assert.deepEqual(request.team_ids, ['team-1']);
  assert.match(result.stderr, /code: ABCD-1234/);
  assert.ok(!/approve\?/.test(result.stderr), 'no link that carries the code');
  assert.deepEqual(calls(box).filter(c => c[0] === 'adopt'), [['adopt', server.origin, 'dev-new', 'nonce-1', '--api-origin', server.origin]]);
  assert.equal(readFileSync(box.config, 'utf8'), before, 'the binding is untouched');
  assert.match(result.stdout, /approved again/);
});

// A team bound by an agmsg 1.9 cloud address (https://sync.<domain>/t/<secret>) names only the
// sync host, which does not serve the device routes. reapprove finds the approval origin instead
// of asking the sync host: from the agmsg cloud CLI's own record of that address, or as given.
async function syncHostOnly(t) {
  const seen = [];
  const server = createServer((req, res) => { seen.push(req.url); res.writeHead(404, { 'content-type': 'application/json' }); res.end('{"error":{"code":"not_found"}}'); });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  t.after(() => new Promise(r => server.close(r)));
  return { seen, origin: `http://127.0.0.1:${server.address().port}` };
}

test('reapprove of a 1.9 cloud address approves at the origin the agmsg cloud CLI recorded for it, never at the sync host', async (t) => {
  const server = await approvalServer(t);
  const sync = await syncHostOnly(t);
  const cap = `${sync.origin}/t/agsy_00000000_secretsecretsecret`;
  const box = install(t, server.origin, cap);
  const cloudHome = path.join(box.root, 'cloud-home');
  mkdirSync(cloudHome, { recursive: true });
  writeFileSync(path.join(cloudHome, 'credentials.json'), JSON.stringify({ version: 1, credentials: {
    [`${server.origin} org-1`]: { endpoint: server.origin, org: 'org-1', capabilityUrl: cap, machineName: 'm' } } }));
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop'], { AGMSG_CLOUD_HOME: cloudHome });
  assert.equal(server.seen.code.length, 1, `the approval went to the recorded origin: ${result.stderr}`);
  assert.deepEqual(server.seen.code[0].team_ids, ['team-1'], 'the same team');
  assert.ok(!sync.seen.some(u => u.startsWith('/v1/device') || u.includes('/device/')), `the sync host was not asked to approve: ${sync.seen}`);
  assert.ok(!/agsy_|secretsecret/.test(result.stdout + result.stderr), 'the address secret is never printed');
});

test('reapprove --device-endpoint approves at the address given for a 1.9 cloud binding', async (t) => {
  const server = await approvalServer(t);
  const sync = await syncHostOnly(t);
  const box = install(t, server.origin, `${sync.origin}/t/agsy_00000000_secretsecretsecret`);
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop', '--device-endpoint', server.origin],
    { AGMSG_CLOUD_HOME: path.join(box.root, 'none') });
  assert.equal(server.seen.code.length, 1, result.stderr);
  assert.ok(!sync.seen.some(u => u.includes('device')), `the sync host was not asked: ${sync.seen}`);
});

test('reapprove of a 1.9 cloud address with no known approval origin names --device-endpoint', async (t) => {
  const sync = await syncHostOnly(t);
  const box = install(t, sync.origin, `${sync.origin}/t/agsy_00000000_secretsecretsecret`);
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop'], { AGMSG_CLOUD_HOME: path.join(box.root, 'none') });
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /reapprove 'alpha' --device-endpoint <the server's approval address>/);
  assert.ok(!/agsy_|secretsecret/.test(result.stdout + result.stderr), 'the address secret is never printed');
});

test('reapprove clears the refusal the engine recorded before the approval', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const refusal = path.join(box.root, 'run', 'remote-sync.alpha.refusal.json');
  writeFileSync(refusal, JSON.stringify({ type: 'sync_refusal', status: 404, code: 'unknown-error', at: '2026-12-02T00:00:00Z', endpoint_host: '127.0.0.1' }));
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop']);
  assert.equal(result.status, 0, result.stderr);
  assert.ok(!existsSync(refusal), 'the old refusal is gone once the machine is approved again');
});

test('reapprove keeps the machine name this install was approved under, and an explicit name replaces it', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  writeFileSync(path.join(box.root, 'run', 'device-machine-name'), 'work-two\n');
  const first = await run(box, ['reapprove', 'alpha']);
  assert.equal(first.status, 0, first.stderr);
  assert.equal(server.seen.code[0].machine_name, 'work-two');
  const second = await run(box, ['reapprove', 'alpha', '--machine-name', 'renamed']);
  assert.equal(second.status, 0, second.stderr);
  assert.equal(server.seen.code[1].machine_name, 'renamed');
  assert.equal(readFileSync(path.join(box.root, 'run', 'device-machine-name'), 'utf8'), 'renamed\n');
  const third = await run(box, ['reapprove', 'alpha']);
  assert.equal(third.status, 0, third.stderr);
  assert.equal(server.seen.code[2].machine_name, 'renamed');
});

test('a kept machine name that cannot be used is said, and a name that cannot be saved is said without failing the approval', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const kept = path.join(box.root, 'run', 'device-machine-name');
  writeFileSync(kept, '   \n');
  const broken = await run(box, ['reapprove', 'alpha']);
  assert.equal(broken.status, 0, broken.stderr);
  assert.match(broken.stderr, /saved machine name .* cannot be used; the host name is taken instead/);
  rmSync(kept, { force: true });
  mkdirSync(kept);
  const blocked = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop']);
  assert.equal(blocked.status, 0, blocked.stderr);
  assert.match(blocked.stderr, /approved, but its name could not be saved/);
  assert.match(blocked.stderr, /--machine-name 'laptop'/);
  assert.ok(!existsSync(path.join(kept, `device-machine-name.tmp`)), 'nothing was moved into the directory');
  assert.deepEqual(readdirSync(kept), [], 'the directory is left as it was');
});

test('grant-add allows a team this machine does not hold yet, from the server address and the team id', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const id = '018f3f7e-1111-7000-8000-000000000001';
  const result = await run(box, ['grant-add', '--endpoint', server.origin, '--team-id', id, 'beta']);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(server.seen.code[0].team_ids, [id]);
  assert.ok(!calls(box).some(c => c[0] === 'keys' || c[0] === 'adopt'));
  assert.match(result.stdout, /Now pull it: .*pull --endpoint .*--team-id .*beta/);
  assert.ok(!existsSync(path.join(box.root, 'teams', 'beta')), 'no local team is made by granting');
});

test('grant-add for a team that is not here and no address says how to name it', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const result = await run(box, ['grant-add', 'beta']);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /grant-add --endpoint <url> --team-id <id> beta/);
  const half = await run(box, ['grant-add', '--endpoint', server.origin, 'beta']);
  assert.notEqual(half.status, 0);
  assert.match(half.stderr, /go together/);
});

test('reapprove omits env_markers when the server does not list the feature', async (t) => {
  const server = await approvalServer(t, { features: ['device-approval'] });
  const box = install(t, server.origin);
  const result = await run(box, ['reapprove', 'alpha', '--machine-name', 'laptop']);
  assert.equal(result.status, 0, result.stderr);
  const [request] = server.seen.code;
  assert.deepEqual(Object.keys(request).sort(), ['client_id', 'device_recipient', 'device_sign_key', 'machine_name', 'team_ids']);
});

test('reapprove refuses a team with no live binding, before anything is asked of the server', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const config = JSON.parse(readFileSync(box.config, 'utf8'));
  config.remote_binding.disconnected_at = '2026-12-01T00:00:00Z';
  writeFileSync(box.config, JSON.stringify(config));
  const result = await run(box, ['reapprove', 'alpha']);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /disconnected/);
  assert.equal(server.seen.code.length, 0);
  const missing = await run(box, ['reapprove', 'nope']);
  assert.notEqual(missing.status, 0);
  assert.match(missing.stderr, /not a local team/);
});

test('a server that asks for keys and a refused first token are stated, and nothing is changed', async (t) => {
  const old = await approvalServer(t, { codeStatus: 400, codeBody: { error: 'device_keys_required', message: 'update agmsg: this server needs device keys' } });
  const box = install(t, old.origin);
  const refused = await run(box, ['reapprove', 'alpha']);
  assert.notEqual(refused.status, 0);
  assert.match(refused.stderr, /update agmsg/);
  const server = await approvalServer(t);
  const second = install(t, server.origin);
  const revoked = await run(second, ['reapprove', 'alpha'], { FAKE_ADOPT: 'device_expired' });
  assert.notEqual(revoked.status, 0);
  assert.match(revoked.stderr, /remote\.sh reapprove alpha/);
});

test('grant-add sends the signed request the module made, with no new keys', async (t) => {
  const server = await approvalServer(t);
  const box = install(t, server.origin);
  const result = await run(box, ['grant-add', 'alpha']);
  assert.equal(result.status, 0, result.stderr);
  const [request] = server.seen.code;
  assert.deepEqual(Object.keys(request).sort(), ['audience', 'client_id', 'device_id', 'nonce', 'sig', 'team_ids']);
  assert.deepEqual(request.team_ids, ['team-1']);
  assert.ok(!calls(box).some(c => c[0] === 'keys' || c[0] === 'adopt'));
  assert.match(result.stderr, /code: ABCD-1234/);
});

test('an update names reapprove --all once when a team is still bound by an agmsg 1.9 cloud address, and says nothing otherwise', (t) => {
  const source = readFileSync(path.join(REPO, 'install.sh'), 'utf8');
  const fn = source.match(/agmsg_install_reapprove_hint\(\) \{[\s\S]*?\n\}/)[0];
  const skill = mkdtempSync(path.join(tmpdir(), 'agmsg-reapprove-hint-'));
  t.after(() => rmSync(skill, { recursive: true, force: true }));
  const hint = () => execFileSync('bash', ['-c', `${fn}\nagmsg_install_reapprove_hint "$1"`, 'bash', skill], { encoding: 'utf8' });
  assert.equal(hint(), '', 'no teams: nothing');
  mkdirSync(path.join(skill, 'teams', 'a'), { recursive: true });
  mkdirSync(path.join(skill, 'teams', 'b'), { recursive: true });
  writeFileSync(path.join(skill, 'teams', 'a', 'config.json'), JSON.stringify({ remote_binding: { endpoint: 'https://sync.agmsg.cloud', connected_at: 'x' } }));
  writeFileSync(path.join(skill, 'teams', 'b', 'config.json'), JSON.stringify({ remote_binding: { endpoint: 'https://lan.example:8787', connected_at: 'x' } }));
  assert.equal(hint(), '', '1.10 and self-hosted bindings: nothing');
  writeFileSync(path.join(skill, 'teams', 'b', 'config.json'), JSON.stringify({ remote_binding: { endpoint: 'https://sync.agmsg.cloud/t/agsy_0_secretsecret', connected_at: 'x' } }, null, 2));
  writeFileSync(path.join(skill, 'teams', 'a', 'config.json'), JSON.stringify({ remote_binding: { endpoint: 'https://sync.agmsg.cloud/t/agsy_1_secretsecret', connected_at: 'x', disconnected_at: '2026-12-01T00:00:00Z' } }));
  const line = hint();
  assert.match(line, /one command moves them all: bash .*\/scripts\/remote\.sh reapprove --all\n$/);
  assert.ok(!/secretsecret/.test(line), 'the address secret is never printed');
  writeFileSync(path.join(skill, 'teams', 'b', 'config.json'), JSON.stringify({ remote_binding: { endpoint: 'https://sync.agmsg.cloud/t/agsy_0_secretsecret', connected_at: 'x', disconnected_at: '2026-12-01T00:00:00Z' } }));
  assert.equal(hint(), '', 'a disconnected binding is not named');
  assert.equal((source.match(/^  agmsg_install_reapprove_hint "\$SKILL_DIR"$/gm) ?? []).length, 1);
});
