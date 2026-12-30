// The install anchor and the one /v1/device/code body builder (device-token.mjs).
//
// Every install here is given its anchor seed up front (run/device/anchor-seed), which
// makes the host id the same on every machine that runs the suite; the host-id
// sources themselves (ioreg, /etc/machine-id, MachineGuid) are never read. The
// always-on tests use the recorded muse terminal and JARVIS_HATCHLING_ID, the
// only host-id source a test can set without a seam.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHmac } from "node:crypto";
import {
  copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import test from "node:test";
import { fileURLToPath, pathToFileURL } from "node:url";
import {
  anchorPreimage, anchorRealm, envMarkers, fullCodeBody, installAnchor,
} from "../scripts/internal/device-token.mjs";

const HERE = dirname(fileURLToPath(import.meta.url));
const SEED = "0123456789abcdef0123456789abcdef";
const posix = process.platform !== "win32";

const roots = [];
function tmp(prefix = "agmsg-anchor-") {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  roots.push(dir);
  return dir;
}
test.after(() => { for (const r of roots) rmSync(r, { recursive: true, force: true }); });

function withEnv(vars, fn) {
  const saved = {};
  for (const k of Object.keys(vars)) saved[k] = process.env[k];
  for (const [k, v] of Object.entries(vars)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; }
  const restore = () => { for (const [k, v] of Object.entries(saved)) { if (v === undefined) delete process.env[k]; else process.env[k] = v; } };
  try {
    const r = fn();
    if (r && typeof r.then === "function") return r.finally(restore);
    restore();
    return r;
  } catch (e) { restore(); throw e; }
}

// An install directory with its seed already written, so the host id is known.
function seededInstall(dir = tmp(), seed = SEED) {
  mkdirSync(join(dir, "run", "device"), { recursive: true, mode: 0o700 });
  writeFileSync(join(dir, "run", "device", "anchor-seed"), `${seed}\n`, { mode: 0o600 });
  return dir;
}

function recordTerminal(dir, name) {
  mkdirSync(join(dir, "run"), { recursive: true });
  writeFileSync(join(dir, "run", "install-terminal"), `${name}\n`);
}

const CLOUD = "https://api.agmsg.cloud";

// -- the anchor itself -------------------------------------------------------------

test("anchor: HMAC-SHA256 over the JSON pre-image, keyed by the realm, as the design states", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  assert.equal(pre.length, 6);
  assert.equal(pre[0], "agmsg-install-anchor");
  assert.equal(pre[1], 1);
  assert.equal(pre[3], SEED);
  const expected = createHmac("sha256", "agmsg-install-anchor-v1|agmsg.cloud").update(JSON.stringify(pre)).digest("hex");
  assert.equal(installAnchor(dir, CLOUD), expected);
  assert.match(installAnchor(dir, CLOUD), /^[0-9a-f]{64}$/);
});

test("anchor: the raw host id appears nowhere in the code body", async () => {
  const dir = seededInstall();
  const r = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor", "env-markers"] });
  assert.equal(r.status, "ok");
  assert.equal(JSON.stringify(r.body).includes(SEED), false);
});

test("team kind on the request: unrecorded says nothing, own names the id, default sends the empty list; with the feature own_key_team_ids, with the older flag e2ee_team_ids, with neither no field", async () => {
  const dir = seededInstall();
  const TEAM = "01a2a9b5-2230-7029-815d-68e70ff0ab09";
  const base = { now: () => 1_800_000_000_000, teamIds: [TEAM] };
  const one = ["device-key-proof", "one-team-kind"];
  const flag = ["device-key-proof", "e2ee-team-flag"];
  const both = ["device-key-proof", "e2ee-team-flag", "one-team-kind"];
  // a server that lists one-team-kind: own_key_team_ids, never e2ee_team_ids
  for (const features of [one, both]) {
    const own = (await fullCodeBody(dir, CLOUD, { ...base, features, e2ee: true })).body;
    const def = (await fullCodeBody(dir, CLOUD, { ...base, features })).body;
    const unrecorded = (await fullCodeBody(dir, CLOUD, { ...base, features, e2eeUnset: true })).body;
    assert.deepEqual(own.own_key_team_ids, [TEAM]);
    assert.deepEqual(def.own_key_team_ids, [], "a team recorded as ordinary says the empty list");
    assert.equal("own_key_team_ids" in unrecorded, false, "a team whose kind is not recorded says nothing: an empty list would say it is an ordinary team");
    for (const b of [own, def, unrecorded]) assert.equal("e2ee_team_ids" in b, false);
    assert.deepEqual(unrecorded.team_ids, [TEAM]);
  }
  // a server that lists only the older flag: e2ee_team_ids, and nothing for an unrecorded team
  const oldOwn = (await fullCodeBody(dir, CLOUD, { ...base, features: flag, e2ee: true })).body;
  const oldUnrecorded = (await fullCodeBody(dir, CLOUD, { ...base, features: flag, e2eeUnset: true })).body;
  assert.deepEqual(oldOwn.e2ee_team_ids, [TEAM]);
  assert.equal("e2ee_team_ids" in oldUnrecorded, false);
  assert.equal("own_key_team_ids" in oldOwn, false);
  // a server that lists neither: no field of either kind, whatever the team
  for (const extra of [{ e2ee: true }, {}, { e2eeUnset: true }]) {
    const none = (await fullCodeBody(dir, CLOUD, { ...base, features: ["device-key-proof"], ...extra })).body;
    assert.equal("e2ee_team_ids" in none, false);
    assert.equal("own_key_team_ids" in none, false);
  }
});

test("e2ee: e2ee_team_ids names the team ids with --e2ee and is an empty list without it, only for a server that lists e2ee-team-flag; every other value and the key proof are the same", async () => {
  const dir = seededInstall();
  const TEAM = "01a2a9b5-2230-7029-815d-68e70ff0ab09";
  const opts = (extra) => ({ features: ["device-key-proof", "e2ee-team-flag"], now: () => 1_800_000_000_000, teamIds: [TEAM], ...extra });
  const plain = await fullCodeBody(dir, CLOUD, opts({}));
  const flagged = await fullCodeBody(dir, CLOUD, opts({ e2ee: true }));
  assert.deepEqual(plain.body.e2ee_team_ids, [], "an ordinary connect says none, so it is not read as one from before the flag");
  assert.deepEqual(flagged.body.e2ee_team_ids, [TEAM]);
  assert.deepEqual(flagged.body.team_ids, [TEAM]);
  const { e2ee_team_ids: _flag, ...rest } = flagged.body;
  const { e2ee_team_ids: _none, ...plainRest } = plain.body;
  assert.deepEqual(rest, plainRest, "every other value, the issued_at and the key proof are identical");
  // A server that does not list the feature gets nothing.
  const old = await fullCodeBody(dir, CLOUD, { features: ["device-key-proof"], now: () => 1_800_000_000_000, teamIds: [TEAM], e2ee: true });
  assert.equal("e2ee_team_ids" in old.body, false);
  const oldPlain = await fullCodeBody(dir, CLOUD, { features: ["device-key-proof"], now: () => 1_800_000_000_000, teamIds: [TEAM] });
  assert.equal("e2ee_team_ids" in oldPlain.body, false);
  assert.equal("e2ee" in flagged.body, false);
});

test("anchor: the same install gives the same value on every call", async () => {
  const dir = seededInstall();
  const a = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] });
  const b = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] });
  assert.equal(a.body.machine_anchor, b.body.machine_anchor);
});

test("anchor: another host id gives another value, the same host id a reinstall of the same scope the same", () => {
  const a = seededInstall(tmp(), SEED);
  const b = seededInstall(tmp(), "ffeeddccbbaa99887766554433221100");
  assert.notEqual(installAnchor(a, CLOUD, ["x", 1, "linux", SEED, "uid:1", "default"]),
    installAnchor(b, CLOUD, ["x", 1, "linux", "ffeeddccbbaa99887766554433221100", "uid:1", "default"]));
  // A reinstall that keeps run/device keeps the seed and so the anchor; one that
  // loses it but lands on the same host id does too (the pre-image is the same).
  assert.equal(installAnchor(a, CLOUD, ["x", 1, "linux", SEED, "uid:1", "default"]),
    installAnchor(b, CLOUD, ["x", 1, "linux", SEED, "uid:1", "default"]));
});

test("anchor: the os user is part of the pre-image", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  const other = [...pre]; other[4] = "uid:424242";
  assert.notEqual(installAnchor(dir, CLOUD, pre), installAnchor(dir, CLOUD, other));
  assert.match(pre[4], posix ? /^uid:\d+$/ : /^user:/);
});

// -- realm -------------------------------------------------------------------------

test("realm: production, staging and an unrelated origin differ for one install", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  const prod = installAnchor(dir, "https://api.agmsg.cloud", pre);
  const stg = installAnchor(dir, "https://api.stg.agmsg.cloud", pre);
  const other = installAnchor(dir, "https://sync.example.org", pre);
  assert.equal(new Set([prod, stg, other]).size, 3);
});

test("realm: the trusted origins map to fixed realm strings", () => {
  assert.equal(anchorRealm("https://api.agmsg.cloud"), "agmsg.cloud");
  assert.equal(anchorRealm("https://api.stg.agmsg.cloud"), "stg.agmsg.cloud");
});

test("realm: spelling variants of a trusted origin (case, default port, path, trailing slash) give the same value", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  const base = installAnchor(dir, "https://api.agmsg.cloud", pre);
  for (const spelling of [
    "https://API.AGMSG.CLOUD", "https://api.agmsg.cloud:443", "https://api.agmsg.cloud/",
    "https://Api.Agmsg.Cloud:443/", "https://api.agmsg.cloud/v1/device/code", "https://api.agmsg.cloud?x=1",
  ]) {
    assert.equal(installAnchor(dir, spelling, pre), base, spelling);
  }
});

test("realm: a lookalike is not the cloud (other scheme, other port, a suffix host, a subdomain)", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  const base = installAnchor(dir, "https://api.agmsg.cloud", pre);
  for (const lookalike of [
    "http://api.agmsg.cloud", "https://api.agmsg.cloud:8443", "https://api.agmsg.cloud.evil.example",
    "https://x.api.agmsg.cloud", "https://agmsg.cloud", "https://api.agmsg.cloud.",
  ]) {
    assert.notEqual(installAnchor(dir, lookalike, pre), base, lookalike);
  }
});

test("realm: an unrelated origin derives from its own canonical origin, so a server cannot borrow the cloud's value", () => {
  const dir = seededInstall();
  const pre = anchorPreimage(dir);
  assert.equal(anchorRealm("https://Sync.Example.org:443/path"), "https://sync.example.org");
  assert.equal(installAnchor(dir, "https://sync.example.org", pre), installAnchor(dir, "https://SYNC.example.org:443/", pre));
  assert.notEqual(installAnchor(dir, "https://sync.example.org", pre), installAnchor(dir, "https://other.example.org", pre));
  assert.notEqual(installAnchor(dir, "http://127.0.0.1:8080", pre), installAnchor(dir, "http://127.0.0.1:8081", pre));
});

// -- features gating ---------------------------------------------------------------

const has = (o, k) => Object.prototype.hasOwnProperty.call(o, k);

test("body: no machine-anchor feature -> no machine_anchor and no platform", async () => {
  const dir = seededInstall();
  for (const features of [[], ["device-approval"], ["device-approval", "env-markers"]]) {
    const r = await fullCodeBody(dir, CLOUD, { features });
    assert.equal(r.status, "ok");
    assert.equal(has(r.body, "machine_anchor"), false, features.join());
    assert.equal(has(r.body, "platform"), false, features.join());
  }
});

test("body: no env-markers feature -> no env_markers; the feature present -> an array, even when empty", async () => {
  const dir = seededInstall();
  const without = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] });
  assert.equal(has(without.body, "env_markers"), false);
  const withIt = await fullCodeBody(dir, CLOUD, { features: ["env-markers"] });
  assert.ok(Array.isArray(withIt.body.env_markers));
});

test("body: machine-anchor listed -> a 64-hex anchor and the platform for display", async () => {
  const dir = seededInstall();
  const r = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor", "env-markers"] });
  assert.match(r.body.machine_anchor, /^[0-9a-f]{64}$/);
  assert.equal(r.body.platform, anchorPreimage(dir)[2]);
  assert.equal(r.body.client_id, "agmsg-cli");
  assert.match(r.body.device_recipient, /^age1/);
  assert.ok(r.body.device_sign_key);
});

test("body: the machine name and team ids pass through", async () => {
  const dir = seededInstall();
  const r = await fullCodeBody(dir, CLOUD, { features: [], machineName: "My \"laptop\"", teamIds: ["t-1"] });
  assert.equal(r.body.machine_name, "My \"laptop\"");
  assert.deepEqual(r.body.team_ids, ["t-1"]);
});

test("body: features read from the server's /v1/health when the caller gives none", async () => {
  const dir = seededInstall();
  const seen = [];
  const fetch = async (url) => { seen.push(url); return { status: 200, json: async () => ({ features: ["machine-anchor", 7, "env-markers"] }) }; };
  const r = await fullCodeBody(dir, `${CLOUD}/`, { fetch });
  assert.deepEqual(seen, ["https://api.agmsg.cloud/v1/health"]);
  assert.ok(r.body.machine_anchor);
  assert.ok(Array.isArray(r.body.env_markers));
});

// A health that cannot be read gives a body with neither field and no stop, the way remote.sh
// behaves (an empty feature list), also when the module reads the health itself.
for (const [name, fetch] of [
  ["a refused connection", async () => { throw new Error("ECONNREFUSED"); }],
  ["a 503", async () => ({ status: 503, json: async () => ({}) })],
  ["a 404 (a server with no /v1/health)", async () => ({ status: 404, json: async () => ({}) })],
  ["a body that is not JSON", async () => ({ status: 200, json: async () => { throw new Error("bad json"); } })],
  ["a body with no features array", async () => ({ status: 200, json: async () => ({ status: "ok" }) })],
]) {
  test(`body: unreadable health (${name}) -> a body with neither field, and no stop`, async () => {
    const dir = seededInstall();
    const r = await fullCodeBody(dir, "https://sync.example.org", { fetch });
    assert.equal(r.status, "ok");
    assert.equal(has(r.body, "machine_anchor"), false);
    assert.equal(has(r.body, "env_markers"), false);
  });
}

test("body: an empty feature list given by the caller (what remote.sh passes for an unreadable health) is a body with neither field", async () => {
  const dir = seededInstall();
  const r = await fullCodeBody(dir, "https://sync.example.org", { features: [] });
  assert.equal(r.status, "ok");
  assert.equal(has(r.body, "machine_anchor"), false);
  assert.equal(has(r.body, "env_markers"), false);
});

// -- the seed ----------------------------------------------------------------------

const HATCH = "hatch-0123456789ab";

test("seed: a host that gives no usable id mints run/device/anchor-seed (0600), and it is the host id", () => {
  const dir = tmp();
  recordTerminal(dir, "muse");
  withEnv({ JARVIS_HATCHLING_ID: undefined }, () => {
    const pre = anchorPreimage(dir);
    const file = join(dir, "run", "device", "anchor-seed");
    assert.ok(existsSync(file));
    assert.match(readFileSync(file, "utf8"), /^[0-9a-f]{32}\n$/);
    assert.equal(pre[3], readFileSync(file, "utf8").trim());
    if (posix) {
      assert.equal(statSync(file).mode & 0o777, 0o600);
      assert.equal(statSync(join(dir, "run", "device")).mode & 0o777, 0o700);
    }
  });
});

test("seed: a degenerate host id (empty, all zero, all f, the nil uuid, too short) is treated as missing", () => {
  for (const bad of ["", "0".repeat(32), "f".repeat(32), "00000000-0000-0000-0000-000000000000",
    "ffffffff-ffff-ffff-ffff-ffffffffffff", "abc"]) {
    const dir = tmp();
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: bad }, () => {
      const pre = anchorPreimage(dir);
      assert.match(pre[3], /^[0-9a-f]{32}$/, `host id for ${JSON.stringify(bad)}`);
      assert.ok(existsSync(join(dir, "run", "device", "anchor-seed")), JSON.stringify(bad));
    });
  }
});

test("seed: a placeholder id that is not all one digit or letter is treated as missing too", () => {
  for (const bad of ["0000-0000-0000", "unknown-host", "undefined", "not-set-yet", "default-string", "null-null"]) {
    const dir = tmp();
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: bad }, () => {
      anchorPreimage(dir);
      assert.ok(existsSync(join(dir, "run", "device", "anchor-seed")), `${bad} should have been treated as missing`);
    });
  }
});

test("seed: once it exists it wins, even when a real host id appears afterwards", () => {
  const dir = tmp();
  recordTerminal(dir, "muse");
  const before = withEnv({ JARVIS_HATCHLING_ID: undefined }, () => ({ pre: anchorPreimage(dir), a: installAnchor(dir, CLOUD) }));
  const after = withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => ({ pre: anchorPreimage(dir), a: installAnchor(dir, CLOUD) }));
  assert.equal(after.pre[3], before.pre[3]);
  assert.notEqual(after.pre[3], HATCH);
  assert.equal(after.a, before.a);
});

test("seed: an existing seed beats a real host id from the first call", () => {
  const dir = seededInstall();
  recordTerminal(dir, "muse");
  withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => assert.equal(anchorPreimage(dir)[3], SEED));
});

test("seed: a usable host id writes no seed file", () => {
  const dir = tmp();
  recordTerminal(dir, "muse");
  withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => {
    assert.equal(anchorPreimage(dir)[3], HATCH);
    assert.equal(existsSync(join(dir, "run", "device", "anchor-seed")), false);
  });
});

test("seed: a seed file that is not 32 lower-case hex digits is replaced atomically, never read as a null host id", () => {
  // No usable host id and an unreadable seed: the anchor must not collapse to a value shared by every such install.
  for (const junk of ["garbage", "", "0123456789ABCDEF0123456789ABCDEF", "0123", "0123456789abcdef0123456789abcdef0"]) {
    const dir = seededInstall(tmp(), junk);
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: undefined }, () => {
      const pre = anchorPreimage(dir);
      const file = join(dir, "run", "device", "anchor-seed");
      assert.match(pre[3], /^[0-9a-f]{32}$/, `host id for seed ${JSON.stringify(junk)}`);
      assert.notEqual(pre[3], junk);
      assert.equal(readFileSync(file, "utf8"), `${pre[3]}\n`);
      if (posix) assert.equal(statSync(file).mode & 0o777, 0o600);
      // The replacement is the seed from then on.
      assert.equal(anchorPreimage(dir)[3], pre[3]);
    });
  }
});

test("seed: two installs with the same broken seed file get different seeds", () => {
  const seeds = [];
  for (let i = 0; i < 2; i += 1) {
    const dir = seededInstall(tmp(), "garbage");
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: undefined }, () => seeds.push(anchorPreimage(dir)[3]));
  }
  assert.notEqual(seeds[0], seeds[1]);
});

test("seed: a seed that cannot be stored is an error, never a null host id", () => {
  const dir = tmp();
  recordTerminal(dir, "muse");
  // A directory where the seed file belongs: it cannot be read as a seed and cannot be replaced.
  mkdirSync(join(dir, "run", "device", "anchor-seed", "x"), { recursive: true });
  withEnv({ JARVIS_HATCHLING_ID: undefined }, () => assert.throws(() => anchorPreimage(dir)));
});

test("seed: instance ids that are real are kept (short words that only start like a placeholder are not placeholders)", () => {
  for (const good of ["hatch-0123456789ab", "defaults-7f3a", "nonexistent-12ab", "unknownish123", "abcd", "n0ne-1234"]) {
    const dir = tmp();
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: good }, () => assert.equal(anchorPreimage(dir)[3], good, good));
  }
});

test("seed: instance placeholders are missing (short, all 0, all f, dashes only, null/undefined/unknown/none/not-set/default words)", () => {
  for (const bad of ["abc", "0000", "ffff", "----", "0-0-0-0", "null", "NULL", "undefined", "unknown", "none", "not-set", "not_set", "not set", "default", "default-id", "unknown-host"]) {
    const dir = tmp();
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: bad }, () => {
      assert.match(anchorPreimage(dir)[3], /^[0-9a-f]{32}$/, bad);
    });
  }
});

test("seed: two installs that each mint a seed do not share an anchor", () => {
  const anchors = [];
  for (let i = 0; i < 2; i += 1) {
    const dir = tmp();
    recordTerminal(dir, "muse");
    withEnv({ JARVIS_HATCHLING_ID: undefined }, () => anchors.push(installAnchor(dir, CLOUD)));
  }
  assert.notEqual(anchors[0], anchors[1]);
});

test("seed: a Linux container (the container variable) takes the seed, not /etc/machine-id", { skip: process.platform !== "linux" || process.env.WSL_DISTRO_NAME }, () => {
  const dir = tmp();
  withEnv({ container: "podman", WSL_DISTRO_NAME: undefined }, () => {
    const pre = anchorPreimage(dir);
    assert.equal(pre[2], "linux");
    const seed = readFileSync(join(dir, "run", "device", "anchor-seed"), "utf8").trim();
    assert.equal(pre[3], seed);
  });
});

test("seed: two containers from one image never share an anchor", { skip: process.platform !== "linux" || process.env.WSL_DISTRO_NAME }, () => {
  const out = [];
  for (let i = 0; i < 3; i += 1) {
    const dir = tmp();
    withEnv({ container: "docker", WSL_DISTRO_NAME: undefined }, () => out.push(installAnchor(dir, CLOUD)));
  }
  assert.equal(new Set(out).size, 3);
});

// -- Linux host files, through the test seam (AGMSG_TEST_HOST_ROOT / AGMSG_TEST_PLATFORM) ----------

const MACHINE_ID = "0f1e2d3c4b5a69788796a5b4c3d2e1f0";

// A directory standing in for the host's own files: { "/etc/machine-id": "...", "/.dockerenv": "" }.
function hostRoot(files) {
  const root = tmp("agmsg-host-");
  for (const [path, body] of Object.entries(files)) {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(join(root, path), body);
  }
  return root;
}

function onLinuxHost(files, vars, fn) {
  return withEnv({
    AGMSG_TEST_HOST_ROOT: hostRoot(files), AGMSG_TEST_PLATFORM: "linux", container: undefined, WSL_DISTRO_NAME: undefined, ...vars,
  }, fn);
}

test("linux host: /etc/machine-id is the host id, with no seed file written", () => {
  const dir = tmp();
  onLinuxHost({ "/etc/machine-id": `${MACHINE_ID}\n` }, {}, () => {
    const pre = anchorPreimage(dir);
    assert.equal(pre[2], "linux");
    assert.equal(pre[3], MACHINE_ID);
    assert.equal(existsSync(join(dir, "run", "device", "anchor-seed")), false);
  });
});

test("linux host: a uuid-shaped or upper-case machine id is a real id", () => {
  for (const id of ["0F1E2D3C4B5A69788796A5B4C3D2E1F0", "0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0"]) {
    const dir = tmp();
    onLinuxHost({ "/etc/machine-id": id }, {}, () => assert.equal(anchorPreimage(dir)[3], id));
  }
});

test("linux host: a machine id that is a placeholder (empty, all 0, all f, short, not hex, missing) means the seed", () => {
  for (const [name, files] of [
    ["empty", { "/etc/machine-id": "\n" }],
    ["all zero", { "/etc/machine-id": "0".repeat(32) }],
    ["nil uuid", { "/etc/machine-id": "00000000-0000-0000-0000-000000000000" }],
    ["all f", { "/etc/machine-id": "f".repeat(32) }],
    ["short", { "/etc/machine-id": "abcdef0123" }],
    ["not hex", { "/etc/machine-id": "uninitialized-machine-id-value" }],
    ["unknown", { "/etc/machine-id": "unknown" }],
    ["missing", {}],
  ]) {
    const dir = tmp();
    onLinuxHost(files, {}, () => {
      const pre = anchorPreimage(dir);
      assert.match(pre[3], /^[0-9a-f]{32}$/, name);
      assert.equal(readFileSync(join(dir, "run", "device", "anchor-seed"), "utf8").trim(), pre[3], name);
      assert.notEqual(pre[3], MACHINE_ID, name);
    });
  }
});

test("linux container: /.dockerenv, /run/.containerenv or the container variable make the machine id missing, so the seed is used", () => {
  for (const [name, files, vars] of [
    ["/.dockerenv", { "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}],
    ["/run/.containerenv", { "/etc/machine-id": MACHINE_ID, "/run/.containerenv": "" }, {}],
    ["container=podman", { "/etc/machine-id": MACHINE_ID }, { container: "podman" }],
  ]) {
    const dir = tmp();
    onLinuxHost(files, vars, () => {
      const pre = anchorPreimage(dir);
      assert.notEqual(pre[3], MACHINE_ID, name);
      assert.equal(readFileSync(join(dir, "run", "device", "anchor-seed"), "utf8").trim(), pre[3], name);
    });
  }
});

test("linux container: containers from one image (the same machine id) never share an anchor", () => {
  const files = { "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" };
  const anchors = new Set();
  for (let i = 0; i < 3; i += 1) onLinuxHost(files, {}, () => anchors.add(installAnchor(tmp(), CLOUD)));
  assert.equal(anchors.size, 3);
});

test("linux container: one that keeps run/device keeps its anchor across a restart, and a real id appearing later does not change it", () => {
  const dir = tmp();
  const first = onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}, () => installAnchor(dir, CLOUD));
  const again = onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}, () => installAnchor(dir, CLOUD));
  assert.equal(again, first);
  // The container check stops matching (or the id is repaired): the seed still wins.
  const later = onLinuxHost({ "/etc/machine-id": MACHINE_ID }, {}, () => installAnchor(dir, CLOUD));
  assert.equal(later, first);
});

test("linux host: a seed copied into another container makes that container the same machine (a copied install)", () => {
  const a = tmp();
  onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}, () => anchorPreimage(a));
  const b = seededInstall(tmp(), readFileSync(join(a, "run", "device", "anchor-seed"), "utf8").trim());
  const pa = onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}, () => anchorPreimage(a));
  const pb = onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/.dockerenv": "" }, {}, () => anchorPreimage(b));
  assert.equal(pa[3], pb[3]);
});

test("wsl: the osrelease or WSL_DISTRO_NAME says wsl, the distro's own machine-id is used, and a container check does not apply", () => {
  for (const [name, files, vars] of [
    ["osrelease", { "/etc/machine-id": MACHINE_ID, "/proc/sys/kernel/osrelease": "5.15.153.1-microsoft-standard-WSL2\n" }, {}],
    ["WSL_DISTRO_NAME", { "/etc/machine-id": MACHINE_ID }, { WSL_DISTRO_NAME: "Ubuntu" }],
  ]) {
    const dir = tmp();
    onLinuxHost(files, vars, () => {
      const pre = anchorPreimage(dir);
      assert.equal(pre[2], "wsl", name);
      assert.equal(pre[3], MACHINE_ID, name);
    });
  }
  const dir = tmp();
  onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/proc/sys/kernel/osrelease": "6.8.0-generic\n" }, {}, () => assert.equal(anchorPreimage(dir)[2], "linux"));
});

test("wsl and native linux on one machine id are different machines (the platform is in the pre-image)", () => {
  const wsl = onLinuxHost({ "/etc/machine-id": MACHINE_ID }, { WSL_DISTRO_NAME: "Ubuntu" }, () => installAnchor(seededInstall(tmp(), MACHINE_ID), CLOUD));
  const lin = onLinuxHost({ "/etc/machine-id": MACHINE_ID }, {}, () => installAnchor(seededInstall(tmp(), MACHINE_ID), CLOUD));
  assert.notEqual(wsl, lin);
});

test("seam: AGMSG_TEST_PLATFORM alone changes nothing", () => {
  const dir = seededInstall();
  const real = withEnv({ AGMSG_TEST_HOST_ROOT: undefined, AGMSG_TEST_PLATFORM: undefined, WSL_DISTRO_NAME: undefined }, () => anchorPreimage(dir)[2]);
  const named = withEnv({ AGMSG_TEST_HOST_ROOT: undefined, AGMSG_TEST_PLATFORM: "win32", WSL_DISTRO_NAME: undefined }, () => anchorPreimage(dir)[2]);
  assert.equal(named, real);
});

test("body: the platform sent is the host kind (linux, wsl) the anchor was derived for", async () => {
  const dir = tmp();
  const r = await onLinuxHost({ "/etc/machine-id": MACHINE_ID, "/proc/sys/kernel/osrelease": "x-microsoft-y" }, {},
    () => fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] }));
  assert.equal(r.body.platform, "wsl");
});

// -- scope -------------------------------------------------------------------------

function scopeOf(dir) { return anchorPreimage(dir)[5]; }

test("scope: the default install, a side install and a store override all differ", { skip: !posix }, () => {
  const home = realpathSync(tmp("agmsg-home-"));
  withEnv({ HOME: home, AGMSG_STORAGE_PATH: undefined }, () => {
    const std = seededInstall(join(home, ".agents", "skills", "agmsg"));
    const side = seededInstall(join(home, ".agents", "skills", "agmsg-second"));
    assert.equal(scopeOf(std), "default");
    assert.notEqual(scopeOf(side), "default");
    const a = installAnchor(std, CLOUD);
    const b = installAnchor(side, CLOUD);
    const store = join(home, "store");
    mkdirSync(store);
    const c = withEnv({ AGMSG_STORAGE_PATH: store }, () => installAnchor(std, CLOUD));
    assert.equal(new Set([a, b, c]).size, 3);
    withEnv({ AGMSG_STORAGE_PATH: store }, () => assert.match(scopeOf(std), /^default;store:/));
    // Two different store overrides differ from each other too.
    const store2 = join(home, "store2");
    mkdirSync(store2);
    const d = withEnv({ AGMSG_STORAGE_PATH: store2 }, () => installAnchor(std, CLOUD));
    assert.notEqual(c, d);
  });
});

test("scope: two side installs with different --cmd names differ", { skip: !posix }, () => {
  const home = realpathSync(tmp("agmsg-home-"));
  withEnv({ HOME: home, AGMSG_STORAGE_PATH: undefined }, () => {
    const one = seededInstall(join(home, ".agents", "skills", "alpha"));
    const two = seededInstall(join(home, ".agents", "skills", "beta"));
    assert.notEqual(installAnchor(one, CLOUD), installAnchor(two, CLOUD));
  });
});

test("scope: a side install is named by its --cmd name (cmd:<name>), so the same install restored at another path is the same machine", { skip: !posix }, () => {
  const home = realpathSync(tmp("agmsg-home-"));
  withEnv({ HOME: home, AGMSG_STORAGE_PATH: undefined }, () => {
    const side = seededInstall(join(home, ".agents", "skills", "alpha"));
    assert.equal(scopeOf(side), "cmd:alpha");
  });
});

test("scope: a symlink to the standard install is that install", { skip: !posix }, () => {
  const home = realpathSync(tmp("agmsg-home-"));
  withEnv({ HOME: home, AGMSG_STORAGE_PATH: undefined }, () => {
    const std = seededInstall(join(home, ".agents", "skills", "agmsg"));
    const link = join(home, "link-to-agmsg");
    symlinkSync(std, link);
    assert.equal(scopeOf(link), "default");
  });
});

test("scope: the same default install under a different home directory is the same scope", { skip: !posix }, () => {
  const scopes = [];
  for (let i = 0; i < 2; i += 1) {
    const home = realpathSync(tmp("agmsg-home-"));
    withEnv({ HOME: home, AGMSG_STORAGE_PATH: undefined }, () => scopes.push(scopeOf(seededInstall(join(home, ".agents", "skills", "agmsg")))));
  }
  assert.deepEqual(scopes, ["default", "default"]);
});

// -- always-on ---------------------------------------------------------------------

test("always-on: the recorded muse terminal uses JARVIS_HATCHLING_ID as the host id and muse as the platform", async () => {
  const dir = tmp();
  recordTerminal(dir, "muse");
  await withEnv({ JARVIS_HATCHLING_ID: HATCH }, async () => {
    const pre = anchorPreimage(dir);
    assert.equal(pre[2], "muse");
    assert.equal(pre[3], HATCH);
    const r = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] });
    assert.equal(r.body.platform, "muse");
    assert.equal(r.body.machine_anchor, installAnchor(dir, CLOUD, pre));
  });
});

test("always-on: another hatchling id is another machine", () => {
  const a = tmp(); recordTerminal(a, "muse");
  const b = tmp(); recordTerminal(b, "muse");
  const x = withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => installAnchor(a, CLOUD));
  const y = withEnv({ JARVIS_HATCHLING_ID: "hatch-ba9876543210" }, () => installAnchor(b, CLOUD));
  assert.notEqual(x, y);
});

test("always-on: the same hatchling id in an install that lost its keys is the same anchor", () => {
  const a = tmp(); recordTerminal(a, "muse");
  const b = tmp(); recordTerminal(b, "muse");
  // Same scope string needed: both installs are side installs at different paths, so compare the pre-image apart from the scope.
  const pa = withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => anchorPreimage(a));
  const pb = withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => anchorPreimage(b));
  assert.deepEqual(pa.slice(0, 5), pb.slice(0, 5));
});

test("always-on: a recorded terminal that is not an always-on host is ignored", () => {
  for (const name of ["tmux", "herdr", "no-such-terminal", "../escape", "MUSE", ""]) {
    const dir = seededInstall();
    recordTerminal(dir, name);
    withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => {
      const pre = anchorPreimage(dir);
      assert.notEqual(pre[2], "muse", name);
      assert.equal(pre[3], SEED, name);
    });
  }
});

test("always-on: claude-code-remote is a host driver too, with no instance id of its own, so it uses the seed", () => {
  const dir = tmp();
  recordTerminal(dir, "claude-code-remote");
  withEnv({ JARVIS_HATCHLING_ID: HATCH }, () => {
    const pre = anchorPreimage(dir);
    assert.equal(pre[2], "claude-code-remote");
    assert.notEqual(pre[3], HATCH);
    assert.match(pre[3], /^[0-9a-f]{32}$/);
  });
});

// -- env markers: the same rules as lib/env-markers.sh ------------------------------

// A copy of the module beside its own drivers/ tree, so the marker list is the test's.
async function moduleWithMarkers(conf) {
  const root = tmp("agmsg-scripts-");
  mkdirSync(join(root, "internal"), { recursive: true });
  mkdirSync(join(root, "drivers", "terminals", "muse"), { recursive: true });
  copyFileSync(join(HERE, "..", "scripts", "internal", "device-token.mjs"), join(root, "internal", "device-token.mjs"));
  writeFileSync(join(root, "drivers", "env-markers.conf"), conf);
  writeFileSync(join(root, "drivers", "terminals", "muse", "terminal.conf"), "host=1\n");
  const mod = await import(`${pathToFileURL(join(root, "internal", "device-token.mjs")).href}?c=${Math.random()}`);
  return { mod, root };
}

async function bothMarkerReaders(conf) {
  const { mod, root } = await moduleWithMarkers(conf);
  mkdirSync(join(root, "lib"), { recursive: true });
  copyFileSync(join(HERE, "..", "scripts", "lib", "env-markers.sh"), join(root, "lib", "env-markers.sh"));
  const sh = execFileSync("bash", ["-c", `. "${join(root, "lib", "env-markers.sh")}"; agmsg_env_markers`], { encoding: "utf8" })
    .split("\n").filter(Boolean);
  return { mod, sh };
}

test("env markers: a matching directory is reported by id only, in file order, once", async () => {
  const d = tmp("agmsg-marker-");
  const conf = `# list\nhosted dir ${d}\nabsent dir ${join(d, "nope")}\nhosted dir ${d}\n\nsecond dir ${d}\n`;
  const { mod } = await moduleWithMarkers(conf);
  assert.deepEqual(mod.envMarkers(), ["hosted", "second"]);
});

test("env markers: the module and lib/env-markers.sh agree on odd lines", { skip: !posix }, async () => {
  const d = tmp("agmsg-marker-");
  const lines = [
    "# comment", "", `ok dir ${d}`, `UPPER dir ${d}`, `1num dir ${d}`, `has_underscore dir ${d}`,
    `${"a".repeat(32)} dir ${d}`, `${"a".repeat(33)} dir ${d}`, `extra dir ${d} extra`, "rel dir relative/path",
    `other file ${d}`, `tabbed\tdir\t${d}`, `dupe dir ${d}`, `dupe dir ${d}`, "noarg dir", `nocheck`,
  ];
  const { mod, sh } = await bothMarkerReaders(`${lines.join("\n")}\n`);
  assert.deepEqual(mod.envMarkers(), sh);
});

test("env markers: the module and lib/env-markers.sh agree on whitespace (trailing blank, leading blank, CRLF)", { skip: !posix }, async () => {
  const d = tmp("agmsg-marker-");
  const { mod, sh } = await bothMarkerReaders(`trailing dir ${d} \n  leading dir ${d}\ncrlf dir ${d}\r\n`);
  assert.deepEqual(mod.envMarkers(), sh);
});

// The "env" check: a variable that is set and not empty. Both readers see the same
// environment; bash is run as the system bash too (3.2 on macOS).
async function envMarkersBoth(conf, env) {
  const { mod, root } = await moduleWithMarkers(conf);
  mkdirSync(join(root, "lib"), { recursive: true });
  copyFileSync(join(HERE, "..", "scripts", "lib", "env-markers.sh"), join(root, "lib", "env-markers.sh"));
  const names = ["CLAUDE_CODE_REMOTE", "GROK_BOT_CLAIM_PRINCIPAL", "AGMSG_T_SET", "AGMSG_T_EMPTY", "AGMSG_T_UNSET", "lower_case"];
  const shells = ["bash", ...(existsSync("/bin/bash") ? ["/bin/bash"] : [])];
  const sh = shells.map((b) => execFileSync(b, ["-c", `. "${join(root, "lib", "env-markers.sh")}"; agmsg_env_markers`], {
    encoding: "utf8", env: { PATH: process.env.PATH, ...env },
  }).split("\n").filter(Boolean));
  const node = withEnv({ ...Object.fromEntries(names.map((n) => [n, undefined])), ...env }, () => mod.envMarkers());
  return { node, sh };
}

test("env markers: CLAUDE_CODE_REMOTE set -> claude-code-remote; unset or empty -> not; the shipped conf has the line", { skip: !posix }, async () => {
  const conf = readFileSync(join(HERE, "..", "scripts", "drivers", "env-markers.conf"), "utf8");
  assert.match(conf, /^claude-code-remote env CLAUDE_CODE_REMOTE$/m);
  const c = "claude-code-remote env CLAUDE_CODE_REMOTE\n";
  for (const [env, want] of [[{ CLAUDE_CODE_REMOTE: "true" }, ["claude-code-remote"]], [{ CLAUDE_CODE_REMOTE: "" }, []], [{}, []]]) {
    const { node, sh } = await envMarkersBoth(c, env);
    assert.deepEqual(node, want);
    for (const one of sh) assert.deepEqual(one, want);
  }
  // The shipped list itself, with the variable set, reports it through the real module.
  assert.ok(withEnv({ CLAUDE_CODE_REMOTE: "1" }, () => envMarkers()).includes("claude-code-remote"));
  assert.ok(!withEnv({ CLAUDE_CODE_REMOTE: undefined }, () => envMarkers()).includes("claude-code-remote"));
});

test("env markers: GROK_BOT_CLAIM_PRINCIPAL set -> grokbot; unset or empty -> not; the shipped conf has the line", { skip: !posix }, async () => {
  const conf = readFileSync(join(HERE, "..", "scripts", "drivers", "env-markers.conf"), "utf8");
  assert.match(conf, /^grokbot env GROK_BOT_CLAIM_PRINCIPAL$/m);
  const c = "grokbot env GROK_BOT_CLAIM_PRINCIPAL\n";
  for (const [env, want] of [[{ GROK_BOT_CLAIM_PRINCIPAL: "p" }, ["grokbot"]], [{ GROK_BOT_CLAIM_PRINCIPAL: "" }, []], [{}, []]]) {
    const { node, sh } = await envMarkersBoth(c, env);
    assert.deepEqual(node, want);
    for (const one of sh) assert.deepEqual(one, want);
  }
  assert.ok(withEnv({ GROK_BOT_CLAIM_PRINCIPAL: "p" }, () => envMarkers()).includes("grokbot"));
  assert.ok(!withEnv({ GROK_BOT_CLAIM_PRINCIPAL: undefined }, () => envMarkers()).includes("grokbot"));
});

test("env markers: invalid variable names are skipped by both readers, valid ones need a non-empty value", { skip: !posix }, async () => {
  const conf = [
    "good env AGMSG_T_SET", "empty env AGMSG_T_EMPTY", "unset env AGMSG_T_UNSET", "lower env lower_case",
    "digit env 1BAD", "dash env BAD-NAME", "noarg env", "dupe env AGMSG_T_SET", "good env AGMSG_T_SET",
  ].join("\n") + "\n";
  const { node, sh } = await envMarkersBoth(conf, { AGMSG_T_SET: "x", AGMSG_T_EMPTY: "", lower_case: "x", "1BAD": "x" });
  assert.deepEqual(node, ["good", "dupe"]);
  for (const one of sh) assert.deepEqual(one, node);
});

test("env markers: no list file -> none", async () => {
  const { mod, root } = await moduleWithMarkers("");
  rmSync(join(root, "drivers", "env-markers.conf"));
  assert.deepEqual(mod.envMarkers(), []);
});

test("env markers: the real shipped list never reports a path or value, ids only", () => {
  for (const id of envMarkers()) assert.match(id, /^[a-z][a-z0-9-]{0,31}$/);
});

// -- Windows OS user: the SID, so a renamed account stays the same machine --------------------------

const SID_A = "S-1-5-21-1004336348-1177238915-682003330-1001";
const SID_B = "S-1-5-21-1004336348-1177238915-682003330-1002";
const whoami = (name, sid) => `"desktop-1\\\\${name}","${sid}"\r\n`;
function onWindowsHost(files, fn) {
  return withEnv({ AGMSG_TEST_HOST_ROOT: hostRoot(files), AGMSG_TEST_PLATFORM: "win32", WSL_DISTRO_NAME: undefined }, fn);
}

test("windows user: the SID is the OS user, so a renamed account (same SID) keeps its anchor", () => {
  const dir = tmp();
  const before = onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) }, () => anchorPreimage(dir));
  const after = onWindowsHost({ "whoami-user.csv": whoami("alice-renamed", SID_A) }, () => anchorPreimage(dir));
  assert.equal(before[4], `sid:${SID_A}`);
  assert.deepEqual(after, before);
});

test("windows user: another account (another SID) on the same install path is another anchor", () => {
  const dir = tmp();
  const a = onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) }, () => installAnchor(dir, "https://api.agmsg.cloud"));
  // A fresh install at the same path under another account: no stored record yet.
  rmSync(join(dir, "run", "device", "anchor-user"));
  const b = onWindowsHost({ "whoami-user.csv": whoami("bob", SID_B) }, () => installAnchor(dir, "https://api.agmsg.cloud"));
  assert.notEqual(a, b);
});

test("windows user: success -> whoami unavailable -> success never changes the anchor (stored once)", () => {
  const dir = tmp();
  const first = onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) }, () => installAnchor(dir, "https://api.agmsg.cloud"));
  const failing = onWindowsHost({}, () => installAnchor(dir, "https://api.agmsg.cloud"));
  const again = onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) }, () => installAnchor(dir, "https://api.agmsg.cloud"));
  assert.equal(failing, first);
  assert.equal(again, first);
  assert.equal(readFileSync(join(dir, "run", "device", "anchor-user"), "utf8").trim(), `sid:${SID_A}`);
});

test("windows user: whoami unavailable on first use stores a random value, which stays after whoami works", () => {
  const dir = tmp();
  const pre = onWindowsHost({}, () => anchorPreimage(dir));
  assert.match(pre[4], /^seed:[0-9a-f]{32}$/);
  const later = onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) }, () => anchorPreimage(dir));
  assert.equal(later[4], pre[4]);
  const other = tmp();
  const otherPre = onWindowsHost({}, () => anchorPreimage(other));
  assert.notEqual(otherPre[4], pre[4]);
});

test("os user: the stored record is 0600 and a malformed one is replaced, never used", () => {
  const dir = tmp();
  const file = join(dir, "run", "device", "anchor-user");
  const pre = anchorPreimage(dir);
  assert.equal(readFileSync(file, "utf8").trim(), pre[4]);
  if (posix) assert.equal(statSync(file).mode & 0o777, 0o600);
  writeFileSync(file, "user:someone\n");
  const again = anchorPreimage(dir);
  assert.match(again[4], /^(uid:[0-9]+|sid:S-1-|seed:)/);
  assert.notEqual(again[4], "user:someone");
});

test("windows user: the SID never appears in the body", async () => {
  const dir = tmp();
  const r = await onWindowsHost({ "whoami-user.csv": whoami("alice", SID_A) },
    () => fullCodeBody(dir, "https://api.agmsg.cloud", { features: ["machine-anchor"] }));
  assert.equal(r.status, "ok");
  assert.ok(!JSON.stringify(r.body).includes(SID_A));
});

// Key proof on the code request (rc.11): proves this install holds the private half of the sign
// key it is registering, over 'agmsg-device-code-proof-v1\n<audience>\n<sign_key>\n<recipient>\n<issued_at>'.
import { createPublicKey, verify as cryptoVerify } from "node:crypto";
function verifyKeyProof(signKeyB64url, message, sigB64url) {
  const spki = Buffer.concat([Buffer.from("302a300506032b6570032100", "hex"), Buffer.from(signKeyB64url, "base64url")]);
  const pub = createPublicKey({ key: spki, format: "der", type: "spki" });
  return cryptoVerify(null, Buffer.from(message, "utf8"), pub, Buffer.from(sigB64url, "base64url"));
}

test("key proof: present and correct when the feature is listed, over the audience, both keys and issued_at", async () => {
  const dir = tmp();
  const r = await fullCodeBody(dir, CLOUD, { features: ["device-key-proof"], now: () => 1_700_000_000_000 });
  assert.equal(r.status, "ok");
  assert.equal(r.body.issued_at, 1_700_000_000);
  const message = `agmsg-device-code-proof-v1\n${CLOUD}\n${r.body.device_sign_key}\n${r.body.device_recipient}\n1700000000`;
  assert.equal(verifyKeyProof(r.body.device_sign_key, message, r.body.key_proof), true);
  // A changed field invalidates it: the message is bound to exactly these values.
  assert.equal(verifyKeyProof(r.body.device_sign_key, message.replace("1700000000", "1700000001"), r.body.key_proof), false);
});

test("key proof: absent when the feature is not listed", async () => {
  const dir = tmp();
  const r = await fullCodeBody(dir, CLOUD, { features: ["machine-anchor"] });
  assert.equal(r.status, "ok");
  assert.equal("key_proof" in r.body, false);
  assert.equal("issued_at" in r.body, false);
});

// rc.12: a re-sign after a 429 or a key_proof_reused must never reuse the clock's own
// second from the refused attempt -- the server digests on (sign key, issued_at), so the same
// second would be the same signature and the same digest, i.e. reused again.
test("key proof: issuedAtAfter forces issued_at strictly past it, even within the same clock second", async () => {
  const dir = tmp();
  const r = await fullCodeBody(dir, CLOUD, {
    features: ["device-key-proof"], now: () => 1_700_000_000_000, issuedAtAfter: 1_700_000_000,
  });
  assert.equal(r.status, "ok");
  assert.equal(r.body.issued_at, 1_700_000_001);
});

test("key proof: issuedAtAfter in the past does not push issued_at backward", async () => {
  const dir = tmp();
  const r = await fullCodeBody(dir, CLOUD, {
    features: ["device-key-proof"], now: () => 1_700_000_000_000, issuedAtAfter: 1_699_999_000,
  });
  assert.equal(r.status, "ok");
  assert.equal(r.body.issued_at, 1_700_000_000);
});
