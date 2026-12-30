import test from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { createPublicKey, verify, randomBytes } from 'node:crypto';
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const HAVE_MODULE = existsSync(path.join(REPO, 'scripts', 'internal', 'device-token.mjs'));
const skip = HAVE_MODULE ? false : 'the shared device token module is not in this tree yet';
const ED25519_SPKI_PREFIX = Buffer.from('302a300506032b6570032100', 'hex');
const rid = n => randomBytes(n).toString('base64url');

// The accounts contract's approval and token routes, verifying signatures the way a server does.
async function contractServer(t) {
  const state = { revoked: new Set(), devices: new Map(), grants: new Map(), nonces: new Set(), codes: [], tokens: 0 };
  const server = createServer((req, res) => {
    const chunks = [];
    req.on('data', c => chunks.push(c));
    req.on('end', () => {
      const body = chunks.length ? JSON.parse(Buffer.concat(chunks).toString()) : {};
      const send = (status, doc) => { res.writeHead(status, { 'content-type': 'application/json' }); res.end(JSON.stringify(doc)); };
      const audience = `http://127.0.0.1:${server.address().port}`;
      const issue = () => { const n = rid(18); state.nonces.add(n); return n; };
      const signedOk = (deviceId, bytes) => {
        const d = state.devices.get(deviceId);
        if (!d) return false;
        const key = createPublicKey({ key: Buffer.concat([ED25519_SPKI_PREFIX, Buffer.from(d.signKey, 'base64url')]), format: 'der', type: 'spki' });
        return verify(null, Buffer.from(bytes), key, Buffer.from(String(body.sig), 'base64url'));
      };
      if (req.url === '/v1/health') return send(200, { status: 'ok', protocol_version: 1, features: ['device-approval'] });
      if (req.url === '/v1/device/code') {
        state.codes.push(body);
        const known = ['client_id', 'machine_name', 'device_recipient', 'device_sign_key', 'team_ids', 'env_markers', 'device_id', 'nonce', 'audience', 'sig'];
        if (Object.keys(body).some(k => !known.includes(k))) return send(400, { error: 'bad_request' });
        if (body.device_id) {
          const bytes = `agmsg-grant-add-v1\n${audience}\n${body.device_id}\n${body.nonce}\n${[...body.team_ids].sort().join(',')}`;
          if (!state.nonces.delete(body.nonce) || body.audience !== audience || !signedOk(body.device_id, bytes)) return send(401, { error: 'unauthenticated' });
        } else if (!body.device_recipient || !body.device_sign_key) return send(400, { error: 'device_keys_required' });
        const g = { code: rid(8), pending: 1, deviceId: body.device_id ?? null, body };
        state.grants.set(g.code, g);
        return send(200, { device_code: g.code, user_code: 'ABCD-1234', verification_uri: `${audience}/approve`, expires_in: 900, interval: 1 });
      }
      if (req.url === '/v1/device/token') {
        const g = state.grants.get(body.device_code);
        if (!g) return send(400, { error: 'expired_token' });
        if (g.pending-- > 0) return send(400, { error: 'authorization_pending' });
        const id = g.deviceId ?? `dev-${rid(4)}`;
        if (!state.devices.has(id)) state.devices.set(id, { signKey: g.body.device_sign_key });
        return send(200, { device_id: id, nonce: issue() });
      }
      if (req.url === '/v1/token/nonce') return send(200, { nonce: issue(), expires_in: 60 });
      if (req.url === '/v1/token') {
        const bytes = `agmsg-token-v1\n${body.audience}\n${body.device_id}\n${body.nonce}`;
        if (body.audience !== audience) return send(401, { error: 'audience_mismatch', expected_audience: audience });
        if (!state.nonces.delete(body.nonce) || !signedOk(body.device_id, bytes)) return send(401, { error: 'unauthenticated' });
        if (state.revoked.has(body.device_id)) return send(401, { error: 'device_revoked' });
        state.tokens += 1;
        const token = `tok${rid(24)}`;
        (state.issued ??= new Map()).set(token, body.device_id);
        return send(200, { access_token: token, expires_in: 900, expires_at: new Date(Date.now() + 900_000).toISOString() });
      }
      // The team's member list, which reapprove reads after an approval to see the team is there.
      if (req.url === '/v1/members') {
        // A bearer route: a token this server issued to a device it has not revoked.
        const token = (req.headers.authorization ?? '').replace(/^Bearer /, '');
        const device = state.issued?.get(token);
        if (!device || state.revoked.has(device)) return send(401, { error: { code: 'unauthenticated' } });
        return send(200, { members: [] });
      }
      return send(404, { error: 'not_found' });
    });
  });
  await new Promise(r => server.listen(0, '127.0.0.1', r));
  t.after(() => new Promise(r => server.close(r)));
  return { state, origin: `http://127.0.0.1:${server.address().port}` };
}

function install(t, endpoint, team = 'alpha') {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-reapprove-real-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
  chmodSync(path.join(root, 'scripts', 'remote.sh'), 0o755);
  mkdirSync(path.join(root, 'run'), { recursive: true });
  mkdirSync(path.join(root, 'teams', team), { recursive: true });
  writeFileSync(path.join(root, 'teams', team, 'config.json'), JSON.stringify({
    name: team, remote_binding: { endpoint, remote_team_id: 'team-1', connected_at: '2026-11-30T00:00:00Z', disconnected_at: null },
  }));
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'standalone\n');
  return root;
}
function run(root, args) {
  // A normal call: none of the install-root variables is set.
  const env = { ...process.env };
  for (const key of ['AGMSG_HOME', 'AGMSG_INSTALL_HOME', 'AGMSG_INSTALL_DIR', 'AGMSG_DEVICE_TOKEN_MODULE']) delete env[key];
  return new Promise((resolve) => {
    const child = spawn('bash', [path.join(root, 'scripts', 'remote.sh'), ...args], { env });
    let stdout = ''; let stderr = '';
    child.stdout.on('data', d => { stdout += d; });
    child.stderr.on('data', d => { stderr += d; });
    child.on('close', status => resolve({ status, stdout, stderr }));
  });
}

test('with the real module: reapprove stores the device and a first token, status shows it, grant-add is accepted', { skip }, async (t) => {
  const server = await contractServer(t);
  const root = install(t, server.origin);
  const result = await run(root, ['reapprove', 'alpha', '--machine-name', 'laptop']);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(server.state.tokens, 1, 'the first token was bought with the approval nonce');
  const status = JSON.parse((await run(root, ['status', '--json', 'alpha'])).stdout);
  assert.match(status.device_id, /^dev-/);
  assert.ok(Date.parse(status.token_valid_until) > Date.now());
  assert.match((await run(root, ['status', 'alpha'])).stdout, /credential: device dev-\S+, token valid until \d\d:\d\d/);
  const grant = await run(root, ['grant-add', 'alpha']);
  assert.equal(grant.status, 0, grant.stderr);
  const sent = server.state.codes.at(-1);
  assert.deepEqual(Object.keys(sent).sort(), ['audience', 'client_id', 'device_id', 'nonce', 'sig', 'team_ids']);
  // the token is on no output and in no file outside the cache
  const dump = `${result.stdout}${result.stderr}${grant.stdout}${grant.stderr}`;
  assert.ok(!/tok[A-Za-z0-9_-]{30,}/.test(dump));
});

test('with the real module: a team bound to another server does not show this server\'s device', { skip }, async (t) => {
  const a = await contractServer(t);
  const b = await contractServer(t);
  const root = install(t, a.origin);
  mkdirSync(path.join(root, 'teams', 'beta'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'beta', 'config.json'), JSON.stringify({
    name: 'beta', remote_binding: { endpoint: b.origin, remote_team_id: 'team-2', connected_at: '2026-11-30T00:00:00Z', disconnected_at: null },
  }));
  assert.equal((await run(root, ['reapprove', 'alpha'])).status, 0);
  assert.ok(JSON.parse((await run(root, ['status', '--json', 'alpha'])).stdout).device_id);
  assert.ok(!('device_id' in JSON.parse((await run(root, ['status', '--json', 'beta'])).stdout)) || JSON.parse((await run(root, ['status', '--json', 'beta'])).stdout).device_id === null);
});

test('with the real module: a normal call with no install-root variable still finds its keys', { skip }, async (t) => {
  const server = await contractServer(t);
  const root = install(t, server.origin);
  assert.equal((await run(root, ['reapprove', 'alpha'])).status, 0);
  assert.ok(existsSync(path.join(root, 'run', 'device')), 'the keys live under this install, not elsewhere');
  assert.ok(readdirSync(path.join(root, 'run', 'device')).length > 0);
});

test('with the real module: reapprove reaches the approval even when the old device was removed, and the new device works', { skip }, async (t) => {
  const server = await contractServer(t);
  const root = install(t, server.origin);
  assert.equal((await run(root, ['reapprove', 'alpha'])).status, 0);
  const first = JSON.parse((await run(root, ['status', '--json', 'alpha'])).stdout).device_id;
  server.state.revoked.add(first);
  // Without the exemption the approval request itself would first try to buy a token for the
  // removed device and stop with the removal line.
  const again = await run(root, ['reapprove', 'alpha']);
  assert.equal(again.status, 0, again.stderr);
  assert.doesNotMatch(again.stderr, /removed/);
  assert.equal(server.state.codes.length, 2, 'both approvals reached the server');
});
