// `history --before`: one older page of a synced team, fetched on request.
import { isolateTerminalEnv } from "./fixture-env.mjs";
isolateTerminalEnv();

import assert from "node:assert/strict";
import { chmod, mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { driver, historyPage, shellQuote, STORAGE_BUSY_EXIT } from "../scripts/internal/remote-sync.mjs";

const SERVER = "018f3f7e-0000-7000-8000-000000000001";
const TEAM = "018f3f7e-0000-7000-8000-000000000002";
const config = { local_team: "t", server_url: "https://sync.test", server_instance_id: SERVER,
  remote_team_id: TEAM, protocol_version: 1 };

const wire = (seq) => `550e8400-e29b-41d4-a716-${String(seq).padStart(12, "0")}`;
const message = (seq) => ({ server_seq: String(seq), id: wire(seq),
  server_received_at: "2026-07-20T13:00:00.000000Z", envelope: { v: 1, cipher: "none", key_id: null, blob: "x" } });

// A fake server and store: `held` is the lowest sequence this machine holds, the
// cursor is where the engine's pull stands, the floor is the server's retention.
function world({ cursor, held = null, marker = null, floor = 0, kinds = {}, shortBy = 0 }) {
  const state = { cursor: String(cursor), held, marker, applied: [], requests: [] };
  const deps = {
    healthCall: async () => ({ server_instance_id: SERVER, team_id: TEAM }),
    requestCall: async (_cfg, path) => {
      state.requests.push(path);
      if (path === "/v1/capabilities") {
        return { server_instance_id: SERVER, team_id: TEAM, protocol_version: 1, team_name: "n",
          min_available_seq: String(floor), current_seq: "1000", next_sequence_boundary: "1001",
          accepted_envelope_versions: [1], write_allowed_ciphers: ["none"], policy_revision: "0",
          effective_from_seq: "1", max_blob_bytes: "1048576",
          policy_history: [{ policy_revision: "0", effective_from_seq: "1",
            accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }] };
      }
      const [, after, limit] = path.match(/after=(\d+)&limit=(\d+)/);
      const messages = [];
      for (let seq = Number(after) + 1; messages.length < Number(limit) - shortBy; seq += 1) messages.push(message(seq));
      return { next_after: messages.at(-1).server_seq, has_more: true, messages };
    },
    evaluateCall: async (_cfg, _caps, m) => ({ status: "importable", policy_revision: "0",
      local_security_revision: "0", projection: kinds[m.server_seq] ?
        { kind: kinds[m.server_seq] } : { body: `b${m.server_seq}`, from_agent: "a", to_agent: "b",
          created_at: "2026-07-01T00:00:00.000000Z" } }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    driverCall: async (operation, _cfg, input, extra) => {
      if (operation === "history-bound") {
        return [{ type: "sync_history_bound", transport_cursor: state.cursor,
          held_low: state.held === null ? null : String(state.held),
          held_low_at: "2026-07-05T08:00:00.000000Z", marker: state.marker === null ? null : String(state.marker) }];
      }
      if (operation === "apply") {
        state.applied.push(input);
        // what the storage driver does with the marker: record it, only ever lowering it
        const low = input.at(-1).history_low;
        if (low !== undefined) state.marker = Math.min(state.marker ?? Infinity, Number(low));
        return [{ type: "sync_apply_result" }];
      }
      throw new Error(`unexpected ${operation}`);
    },
  };
  return { state, deps };
}

test("one older page lands: below what is held, through the same apply, cursor handed back unchanged", async () => {
  const { state, deps } = world({ cursor: 500, held: 400 });
  const result = await historyPage(config, { pageLimit: 100 }, deps);
  assert.deepEqual([result.outcome, result.fetched, result.from, result.through, result.more],
    ["fetched", 100, "300", "399", true]);
  assert.ok(state.requests.includes("/v1/messages?after=299&limit=100"));
  const [records] = state.applied;
  assert.equal(records.filter((r) => r.type === "sync_pull_message").length, 100);
  // the cursor held, and the lowest sequence reached in the same apply
  assert.deepEqual(records.at(-1), { type: "sync_pull_cursor", next_after: "500", history_low: "300" });
});

test("repeating walks back page by page, never asking for the same page twice", async () => {
  const { state, deps } = world({ cursor: 500, held: 400 });
  const seen = [];
  for (let step = 0; step < 3; step += 1) {
    const result = await historyPage(config, { pageLimit: 100 }, deps);
    seen.push([result.from, result.through]);
  }
  assert.deepEqual(seen, [["300", "399"], ["200", "299"], ["100", "199"]]);
});

test("a page of only roster events still moves the walk back, and applies none of them", async () => {
  const kinds = Object.fromEntries(Array.from({ length: 10 }, (_, i) => [String(390 + i), "member_joined"]));
  const { state, deps } = world({ cursor: 500, held: 400, kinds });
  const first = await historyPage(config, { pageLimit: 10 }, deps);
  assert.equal(first.fetched, 0);
  assert.equal(state.applied[0].filter((r) => r.type === "sync_pull_message").length, 0);
  // the lowest held message did not change, but the marker did
  const second = await historyPage(config, { pageLimit: 10 }, deps);
  assert.deepEqual([second.from, second.through], ["380", "389"]);
});

test("a page below the retention floor is stated with the date of the oldest message held", async () => {
  const { state, deps } = world({ cursor: 500, held: 400, floor: 399 });
  const result = await historyPage(config, { pageLimit: 100 }, deps);
  assert.deepEqual(result, { outcome: "floor", floor: "399", since: "2026-07-05T08:00:00.000000Z" });
  assert.equal(state.applied.length, 0);
  assert.equal(state.requests.filter((p) => p.startsWith("/v1/messages")).length, 0);
});

test("a short remainder above the floor is fetched whole, and then the floor is reached", async () => {
  const { state, deps } = world({ cursor: 500, held: 400, floor: 350 });
  const first = await historyPage(config, { pageLimit: 100 }, deps);
  assert.deepEqual([first.from, first.through, first.more], ["351", "399", false]);
  const second = await historyPage(config, { pageLimit: 100 }, deps);
  assert.equal(second.outcome, "floor");
});

test("a machine that holds the team from its first message has nothing older", async () => {
  const { deps } = world({ cursor: 500, held: 1, floor: 0 });
  assert.deepEqual(await historyPage(config, { pageLimit: 100 }, deps), { outcome: "complete" });
});

test("with nothing held, the page ends at the cursor", async () => {
  const { state, deps } = world({ cursor: 50, held: null });
  const result = await historyPage(config, { pageLimit: 20 }, deps);
  assert.deepEqual([result.from, result.through], ["31", "50"]);
});

test("a server page that skips a sequence is refused and nothing is written", async () => {
  const { state, deps } = world({ cursor: 500, held: 400 });
  const request = deps.requestCall;
  deps.requestCall = async (cfg, path) => {
    const page = await request(cfg, path);
    if (page.messages) { page.messages.splice(3, 1); }
    return page;
  };
  await assert.rejects(() => historyPage(config, { pageLimit: 10 }, deps), /invalid|not contiguous/u);
  assert.equal(state.applied.length, 0);
});

test("a short but contiguous page is refused, so the marker never moves past rows it did not get", async () => {
  const { state, deps } = world({ cursor: 500, held: 400, shortBy: 5 });
  await assert.rejects(() => historyPage(config, { pageLimit: 10 }, deps), /history page is invalid/u);
  assert.equal(state.applied.length, 0);
  assert.equal(state.marker, null);
});

test("sequences above 2^53 stay exact", async () => {
  const big = 9007199254740993n;
  const requests = [];
  const applied = [];
  const caps = { server_instance_id: SERVER, team_id: TEAM, protocol_version: 1, team_name: "n",
    min_available_seq: "0", current_seq: (big + 10n).toString(), next_sequence_boundary: (big + 11n).toString(),
    accepted_envelope_versions: [1], write_allowed_ciphers: ["none"], policy_revision: "0",
    effective_from_seq: "1", max_blob_bytes: "1048576",
    policy_history: [{ policy_revision: "0", effective_from_seq: "1",
      accepted_envelope_versions: [1], write_allowed_ciphers: ["none"] }] };
  const deps = {
    healthCall: async () => ({ server_instance_id: SERVER, team_id: TEAM }),
    requestCall: async (_cfg, path) => {
      requests.push(path);
      if (path === "/v1/capabilities") return caps;
      const [, after, limit] = path.match(/after=(\d+)&limit=(\d+)/);
      const messages = Array.from({ length: Number(limit) }, (_, i) =>
        message((BigInt(after) + 1n + BigInt(i)).toString()));
      return { next_after: messages.at(-1).server_seq, has_more: true, messages };
    },
    evaluateCall: async (_cfg, _caps, m) => ({ status: "importable", policy_revision: "0",
      local_security_revision: "0", projection: { body: m.server_seq, from_agent: "a", to_agent: "b", created_at: "x" } }),
    logApplyCall: async () => {},
    eventCall: async () => {},
    driverCall: async (operation, _cfg, input) => {
      if (operation === "history-bound") {
        return [{ type: "sync_history_bound", transport_cursor: (big + 2n).toString(),
          held_low: big.toString(), held_low_at: null, marker: null }];
      }
      applied.push(input);
      return [];
    },
  };
  const result = await historyPage(config, { pageLimit: 3 }, deps);
  assert.ok(requests.includes(`/v1/messages?after=${big - 4n}&limit=3`));
  assert.deepEqual([result.from, result.through], [(big - 3n).toString(), (big - 1n).toString()]);
  assert.equal(applied[0].at(-1).history_low, (big - 3n).toString());
  assert.equal(applied[0].at(-1).next_after, (big + 2n).toString());
});

test("every storage call shares one deadline, so a busy store gives up when it passes", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-history-deadline-"));
  const previous = process.env.AGMSG_SYNC_DRIVER;
  t.after(async () => {
    if (previous === undefined) delete process.env.AGMSG_SYNC_DRIVER; else process.env.AGMSG_SYNC_DRIVER = previous;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  const script = join(root, "busy.sh");
  await writeFile(script, `#!/usr/bin/env bash\ncat > /dev/null\necho 'store is busy' >&2\nexit ${STORAGE_BUSY_EXIT}\n`);
  await chmod(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  const { deps } = world({ cursor: 500, held: 400 });
  delete deps.driverCall;                       // the real driver() path, with its budget
  const started = Date.now();
  await assert.rejects(() => historyPage(config, { pageLimit: 10, deadlineAt: Date.now() }, deps),
    (error) => error.code === "storage-busy" && /deadline/u.test(error.message));
  assert.ok(Date.now() - started < 3000, "an expired deadline does not wait");
});

test("a busy store is waited for seconds, not minutes, when a deadline is given", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-history-busy-"));
  const previous = process.env.AGMSG_SYNC_DRIVER;
  t.after(async () => {
    if (previous === undefined) delete process.env.AGMSG_SYNC_DRIVER; else process.env.AGMSG_SYNC_DRIVER = previous;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  const script = join(root, "busy.sh");
  await writeFile(script, `#!/usr/bin/env bash\ncat > /dev/null\necho 'store is busy' >&2\nexit ${STORAGE_BUSY_EXIT}\n`);
  await chmod(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  const started = Date.now();
  await assert.rejects(() => driver("history-bound", { ...config }, [], [], {
    deadlineAt: started + 1500, eventCall: async () => {},
  }), (error) => error.code === "storage-busy" && /deadline/u.test(error.message));
  // real time, not summed waits: one 1 s retry fits, the 2 s one does not
  assert.ok(Date.now() - started < 2500, `took ${Date.now() - started} ms`);
});

test("the deadline is wall-clock: a call's own store wait is capped at what is left, and no retry runs past it", async (t) => {
  const root = await mkdtemp(join(tmpdir(), "agmsg-history-wall-"));
  const previous = process.env.AGMSG_SYNC_DRIVER;
  t.after(async () => {
    if (previous === undefined) delete process.env.AGMSG_SYNC_DRIVER; else process.env.AGMSG_SYNC_DRIVER = previous;
    if (!root.startsWith(tmpdir())) throw new Error("unsafe test root");
    await rm(root, { recursive: true, force: true });
  });
  // A store that stays locked for as long as the caller lets the call wait, as
  // sqlite does with AGMSG_BUSY_TIMEOUT, and then reports busy.
  const script = join(root, "waits-then-busy.sh");
  await writeFile(script, [
    "#!/usr/bin/env bash",
    "cat > /dev/null",
    'sleep "$(awk "BEGIN{print ${AGMSG_BUSY_TIMEOUT:-5000}/1000}")"',
    "echo 'store is busy' >&2",
    `exit ${STORAGE_BUSY_EXIT}`, ""].join("\n"));
  await chmod(script, 0o755);
  process.env.AGMSG_SYNC_DRIVER = script;
  const started = Date.now();
  await assert.rejects(() => driver("history-bound", { ...config }, [], [], {
    deadlineAt: started + 600, eventCall: async () => {},
  }), (error) => error.code === "storage-busy");
  // uncapped, one call alone would have waited the default 5 s
  assert.ok(Date.now() - started < 2500, `took ${Date.now() - started} ms`);
});
