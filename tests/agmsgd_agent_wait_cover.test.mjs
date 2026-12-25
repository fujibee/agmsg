import assert from "node:assert/strict";
import test from "node:test";
import { createServerAwareWait } from "../scripts/daemon/agent-wait-cover.mjs";
import { createWaitRegistry, PENDING } from "../scripts/daemon/agent-wait.mjs";

const NOTHING = { type: "nothing", checked_at: "2026-12-24T10:00:00Z" };
const MESSAGES = { type: "messages", messages: [{ id: "m1", body: "x" }] };

function fakeSync({ rounds = () => ({ ok: false, reason: "no completed sync round on record yet" }) } = {}) {
  const holds = [];
  return { holds, holdEngine: (team) => { holds.push(`hold ${team}`); return () => holds.push(`release ${team}`); }, roundSince: (team, sinceMs) => rounds(team, sinceMs) };
}

test("a team with no server binding is answered exactly as the plain check does, and holds nothing", async () => {
  const sync = fakeSync();
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => false, sync: () => sync });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), NOTHING);
  assert.equal(w.hold("t", "m"), null);
  assert.deepEqual(sync.holds, []);
});

test("a server-bound team: nothing is pending until a round that began after the question has completed", async () => {
  let covered = false;
  const sync = fakeSync({ rounds: (_t, since) => (covered ? { ok: true, since } : { ok: false, reason: "no completed sync round on record yet" }) });
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), { type: "pending", reason: "no completed sync round on record yet" });
  covered = true;
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), NOTHING);
});

test("the round is asked about from the time of the question", async () => {
  let asked = null;
  const sync = fakeSync({ rounds: (_t, since) => { asked = since; return { ok: true }; } });
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00.000Z" });
  assert.equal(asked, Date.parse("2026-12-24T10:00:00.000Z"));
});

test("a server-bound team: cached messages are answered at once but marked stale until a round has covered them", async () => {
  let covered = false;
  const sync = fakeSync({ rounds: () => (covered ? { ok: true } : { ok: false, reason: "r" }) });
  const w = createServerAwareWait({ check: async () => MESSAGES, isServerBound: () => true, sync: () => sync });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), { ...MESSAGES, stale: true });
  covered = true;
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), MESSAGES);
});

test("a check that could not run is passed through, never turned into nothing or pending", async () => {
  const failed = { type: "could_not_check", reason: "storage is jsonl" };
  const w = createServerAwareWait({ check: async () => failed, isServerBound: () => true, sync: () => fakeSync() });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), failed);
});

test("no sync supervisor at all means no covering round: pending, never nothing", async () => {
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => null });
  const r = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.equal(r.type, "pending");
  assert.equal(w.hold("t", "m"), null);
});

test("hold keeps the engine of a server-bound team for as long as the wait is open", () => {
  const sync = fakeSync();
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  const release = w.hold("t", "m");
  release();
  assert.deepEqual(sync.holds, ["hold t", "release t"]);
});

// The whole chain through the real registry: an engine that never completes a round ends the wait
// with could_not_check; a round that began before the wait and ended after it does not count.
function clock() {
  let t = 1_000_000;
  return { now: () => t, isoNow: () => new Date(t).toISOString(), sleep: async (ms) => { t += ms; await Promise.resolve(); }, at: () => t };
}
function fakeCtx() {
  const answers = [];
  const ctx = { closed: false, respond: (o) => answers.push(o), onClose() { return () => {}; } };
  return { ctx, answers };
}
const until = async (fn) => { for (let i = 0; i < 400 && !fn(); i += 1) await new Promise((r) => setImmediate(r)); assert.ok(fn(), "condition"); };

test("through the registry: an engine that never completes a round ends the wait with could_not_check, not nothing", async () => {
  const c = clock();
  const sync = fakeSync();
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: w.check, hold: w.hold });
  const { ctx, answers } = fakeCtx();
  assert.equal(await reg.onWait({ team: "t", member: "m", timeout_ms: 20_000 }, ctx), PENDING);
  await until(() => answers.length === 1);
  assert.equal(answers[0].type, "could_not_check");
  assert.match(answers[0].reason, /no completed sync round/);
  assert.deepEqual(sync.holds, ["hold t", "release t"]);
});

test("through the registry: a round that began before the wait and ended after it gives could_not_check", async () => {
  const c = clock();
  // The only round on record began 3 s before the question and ended 1 s after it.
  const askedAt = c.at();
  const sync = fakeSync({ rounds: (_t, since) => (askedAt - 3000 >= since ? { ok: true } : { ok: false, reason: "the last completed round began before the question" }) });
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: w.check, hold: w.hold });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 10_000 }, ctx);
  await until(() => answers.length === 1);
  assert.equal(answers[0].type, "could_not_check");
  assert.match(answers[0].reason, /began before the question/);
});

test("through the registry: a round that begins after the question and completes lets the wait say nothing", async () => {
  const c = clock();
  let completedAfter = false;
  let calls = 0;
  const sync = fakeSync({ rounds: () => (++calls > 3 || completedAfter ? { ok: true } : { ok: false, reason: "no completed sync round on record yet" }) });
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: w.check, hold: w.hold });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 10_000 }, ctx);
  await until(() => answers.length === 1);
  assert.equal(answers[0].type, "nothing");
});

test("a round that completes after the local read began never certifies that read as nothing", async () => {
  // The local read returns nothing; while it runs, a qualifying round commits a message and stamps its
  // success. roundSince then says yes, but the read could not have seen the message.
  let completed = false;
  const sync = fakeSync({ rounds: () => (completed ? { ok: true } : { ok: false, reason: "no completed sync round on record yet" }) });
  const w = createServerAwareWait({
    check: async () => { const r = NOTHING; completed = true; return r; },
    isServerBound: () => true, sync: () => sync,
  });
  const first = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.equal(first.type, "pending", "an empty read that began before the round finished is not nothing");
  // The next poll reads after the round completed, so its nothing is certified.
  const second = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.deepEqual(second, NOTHING);
});

test("messages read before the covering round completed are stale, and certified once the round was complete first", async () => {
  let completed = false;
  const sync = fakeSync({ rounds: () => (completed ? { ok: true } : { ok: false, reason: "r" }) });
  const w = createServerAwareWait({
    check: async () => { completed = true; return MESSAGES; },
    isServerBound: () => true, sync: () => sync,
  });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), { ...MESSAGES, stale: true });
  assert.deepEqual(await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" }), MESSAGES);
});

test("a covered nothing carries the time the covering round began, not the local read time", async () => {
  const sync = fakeSync({ rounds: () => ({ ok: true, completed_at: "2026-12-24T10:05:00.000Z", began_at: "2026-12-24T10:04:58.000Z" }) });
  const w = createServerAwareWait({ check: async () => ({ type: "nothing", checked_at: "2026-12-24T10:06:00.000Z" }), isServerBound: () => true, sync: () => sync });
  const r = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.equal(r.checked_at, "2026-12-24T10:04:58.000Z");
});

test("cached messages carry the start of the last round this engine finished, and stay stale", async () => {
  const sync = fakeSync({ rounds: () => ({ ok: false, reason: "the last completed round began before the question", last_began_at: "2026-12-24T09:59:50.000Z" }) });
  const w = createServerAwareWait({ check: async () => ({ ...MESSAGES, checked_at: "2026-12-24T10:06:00.000Z" }), isServerBound: () => true, sync: () => sync });
  const r = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.equal(r.stale, true);
  assert.equal(r.checked_at, "2026-12-24T09:59:50.000Z");
});

test("a holder move while the same engine keeps running: the old holder's wait is superseded silently, the new holder's nothing needs a round that began after the new request", async () => {
  let clockMs = Date.parse("2026-12-24T10:00:00Z");
  let lastRoundBegan = clockMs - 5_000; // a round from before either request
  let sleeps = 0;
  const sync = fakeSync({ rounds: (_t, since) => (lastRoundBegan >= since
    ? { ok: true, completed_at: new Date(lastRoundBegan + 1000).toISOString(), began_at: new Date(lastRoundBegan).toISOString() }
    : { ok: false, reason: "the last completed round began before the question" }) });
  const w = createServerAwareWait({ check: async () => NOTHING, isServerBound: () => true, sync: () => sync });
  const reg = createWaitRegistry({
    now: () => clockMs, isoNow: () => new Date(clockMs).toISOString(), pollMs: 1000, check: w.check, hold: w.hold,
    // The engine's next round begins after the new holder's request, on the second wait of the poll loop.
    sleep: async () => { clockMs += 1000; sleeps += 1; if (sleeps === 2) lastRoundBegan = clockMs; },
  });
  const open = () => { const answers = []; return { answers, ctx: { respond: (a) => answers.push(a), onClose: () => () => {}, closed: false } }; };
  const oldHolder = open();
  const pending = [];
  pending.push(reg.onWait({ team: "t", member: "m", timeout_ms: 3000, session: "old" }, oldHolder.ctx));
  const newHolder = open();
  pending.push(reg.onWait({ team: "t", member: "m", timeout_ms: 3000, session: "new" }, newHolder.ctx));
  await new Promise((r) => setTimeout(r, 50));
  assert.deepEqual(oldHolder.answers, [{ type: "ended", reason: "superseded" }]);
  // The new holder's nothing is the one from the round that began after its request.
  assert.equal(newHolder.answers.length, 1);
  assert.equal(newHolder.answers[0].type, "nothing");
  assert.equal(newHolder.answers[0].checked_at, new Date(lastRoundBegan).toISOString());
  assert.ok(Date.parse(newHolder.answers[0].checked_at) >= Date.parse("2026-12-24T10:00:00Z"));
});

test("cached messages with no round on record carry no checked_at: the local read time is not a server time", async () => {
  const sync = fakeSync({ rounds: () => ({ ok: false, reason: "no completed sync round on record yet" }) });
  const w = createServerAwareWait({ check: async () => ({ ...MESSAGES, checked_at: "2026-12-24T10:06:00.000Z" }), isServerBound: () => true, sync: () => sync });
  const r = await w.check("t", "m", { startedAfter: "2026-12-24T10:00:00Z" });
  assert.equal(r.stale, true);
  assert.equal("checked_at" in r, false);
});
