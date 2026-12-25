import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, cpSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const REPO = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const TOKEN = 'tok_NOT_A_REAL_TOKEN_0123456789';

function install(t, { approved = true } = {}) {
  const root = mkdtempSync(path.join(tmpdir(), 'agmsg-cred-status-'));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  cpSync(path.join(REPO, 'scripts'), path.join(root, 'scripts'), { recursive: true });
  chmodSync(path.join(root, 'scripts', 'remote.sh'), 0o755);
  mkdirSync(path.join(root, 'run'), { recursive: true });
  mkdirSync(path.join(root, 'teams', 'alpha'), { recursive: true });
  writeFileSync(path.join(root, 'teams', 'alpha', 'config.json'), JSON.stringify({
    name: 'alpha', remote_binding: { endpoint: 'https://cloud.example', connected_at: '2026-11-30T00:00:00Z', disconnected_at: null },
  }));
  writeFileSync(path.join(root, 'run', 'sync-mode'), 'standalone\n');
  // An install that was approved somewhere holds its device metadata; one that never was has
  // nothing at that path, and the lookups then start no process at all.
  if (approved) {
    mkdirSync(path.join(root, 'run', 'device'), { recursive: true, mode: 0o700 });
    writeFileSync(path.join(root, 'run', 'device', 'device.json'),
      JSON.stringify({ devices: { 'https://cloud.example': 'dev_123' } }), { mode: 0o600 });
  }
  // Stands in for the shared token module: prints what FAKE_INFO holds, plus a token field
  // that status must never pass on.
  writeFileSync(path.join(root, 'fake-device-token.mjs'),
    `import { writeFileSync } from 'node:fs';
writeFileSync(${JSON.stringify(path.join(root, 'module-was-run'))}, 'yes');
process.stdout.write(JSON.stringify({ ...JSON.parse(process.env.FAKE_INFO || '{}'), access_token: '${TOKEN}' }));\n`);
  return root;
}
function env(root, info) {
  const e = { ...process.env, AGMSG_DEVICE_TOKEN_MODULE: path.join(root, 'fake-device-token.mjs'), FAKE_INFO: JSON.stringify(info) };
  for (const key of ['AGMSG_HOME', 'AGMSG_INSTALL_HOME']) delete e[key];
  return e;
}
const remote = (root, info, ...args) => spawnSync('bash', [path.join(root, 'scripts', 'remote.sh'), ...args], { env: env(root, info), encoding: 'utf8' });

test('status shows the device id and when the token is valid until, and never the token', (t) => {
  const root = install(t);
  const info = { device_id: 'dev_123', token_valid_until: '2026-12-02T10:15:00Z', state: 'ok' };
  const text = remote(root, info, 'status', 'alpha');
  assert.match(text.stdout, /credential: device dev_123, token valid until \d\d:\d\d/);
  const json = JSON.parse(remote(root, info, 'status', '--json', 'alpha').stdout);
  assert.deepEqual([json.device_id, json.token_valid_until, json.credential_state], ['dev_123', '2026-12-02T10:15:00Z', 'ok']);
  for (const out of [text, remote(root, info, 'status', '--json', 'alpha'), remote(root, info, 'status')]) {
    assert.ok(!`${out.stdout}${out.stderr}`.includes(TOKEN), 'the token was printed');
  }
});

test('a refused exchange is stated with the one step to take', (t) => {
  const root = install(t);
  const say = state => remote(root, { device_id: 'dev_123', state, origin: 'https://other.example' }, 'status', 'alpha').stdout;
  assert.match(say('device_revoked'), /removed from the team.*stays stopped for good/);
  assert.doesNotMatch(say('device_revoked'), /reapprove/);
  assert.match(say('device_expired'), /remote\.sh reapprove alpha/);
  assert.match(say('device_replaced'), /signed in again elsewhere or reinstalled.*remote\.sh reapprove alpha/);
  assert.match(say('grant_missing'), /remote\.sh grant-add alpha/);
  assert.match(say('audience_mismatch'), /answers to https:\/\/other\.example/);
});

test('an install with no device credential shows no credential row and no extra keys, and starts no module', (t) => {
  const root = install(t, { approved: false });
  const text = remote(root, {}, 'status', 'alpha');
  assert.doesNotMatch(text.stdout, /credential:/);
  const json = JSON.parse(remote(root, {}, 'status', '--json', 'alpha').stdout);
  assert.ok(!('device_id' in json));
  assert.ok(!existsSync(path.join(root, 'module-was-run')), 'the token module was started for an install never approved');
});
