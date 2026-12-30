// The cloud CLI's no-team approval followed by its first core adoption. Only
// state words are printed; neither a nonce, a signature nor a token is logged.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [scripts, installDir, origin, teamId, mode] = process.argv.slice(2);
const device = await import(pathToFileURL(`${scripts}/internal/device-token.mjs`).href);
const old = device.ensureDevice(installDir, origin).device_id;
async function post(path, body) {
  const response = await fetch(`${origin}${path}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body), signal: AbortSignal.timeout(5000),
  });
  assert.equal(response.status, 200);
  return response.json();
}
const body = await device.fullCodeBody(installDir, origin, {
  machineName: 'another-machine', features: ['device-approval', 'machine-anchor'],
});
const opened = await post('/v1/device/code', body.body ?? body);
const issued = await post('/v1/device/token', { device_code: opened.device_code });
function snapshot(relative = '') {
  const root = join(installDir, relative), result = {};
  if (!existsSync(root)) return result;
  for (const entry of readdirSync(root, { withFileTypes: true })) {
    const file = join(relative, entry.name);
    if (entry.isDirectory()) Object.assign(result, snapshot(file));
    else result[file] = createHash('sha256').update(readFileSync(join(installDir, file))).digest('hex');
  }
  return result;
}
function protectedFiles() {
  const stable = snapshot('run/device');
  if (mode === 'engine') {
    stable['teams/testteam/config.json'] = createHash('sha256').update(readFileSync(join(installDir, 'teams/testteam/config.json'))).digest('hex');
    return stable;
  }
  return { ...stable, ...snapshot('teams'), ...snapshot('db') };
}
const before = protectedFiles();
const postsBefore = (await (await fetch(`${origin}/_test/account-state`)).json()).token_device_posts;
const adopted = await device.adopt(origin, installDir, issued.device_id, issued.nonce);
if (adopted.unchanged === true) {
  assert.deepEqual(protectedFiles(), before);
  const postsAfter = (await (await fetch(`${origin}/_test/account-state`)).json()).token_device_posts;
  assert.equal(postsAfter[issued.device_id] ?? 0, postsBefore[issued.device_id] ?? 0);
  assert.ok(postsAfter[old] > (postsBefore[old] ?? 0));
}
const retained = await (await fetch(`${origin}/_test/account-state`)).json();
assert.equal(retained.devices.length, 2);
assert.equal(new Set(retained.devices.map((row) => row.org_id)).size, 2);

// The fixture did not revoke or disable account one's device. It can still get
// a token and read its team; the local adoption alone caused the lost access.
const { nonce } = await post('/v1/token/nonce', { device_id: old });
const token = await post('/v1/token', {
  device_id: old, nonce, audience: origin,
  sig: device.signNonce(installDir, origin, old, nonce),
});
const members = await fetch(`${origin}/v1/members`, {
  headers: { Authorization: `Bearer ${token.access_token}`, 'Agmsg-Team-ID': teamId },
  signal: AbortSignal.timeout(5000),
});
assert.equal(members.status, 200);
console.log(`adopt=${adopted.status}; original-server-device=live`);
