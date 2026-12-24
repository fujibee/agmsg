import assert from "node:assert/strict";
import test from "node:test";
import { createWaitRegistry, PENDING, MAX_WAIT_MS } from "../scripts/daemon/agent-wait.mjs";

// A fake connection context with the shape the control server hands a handler:
// onClose(fn), closed, respond(obj). The registry never touches a socket.
function fakeCtx() {
  const answers = [];
  const closers = [];
  const ctx = {
    closed: false,
    respond(obj) { answers.push(obj); },
    onClose(fn) { closers.push(fn); return () => { const at = closers.indexOf(fn); if (at !== -1) closers.splice(at, 1); }; },
    close() { ctx.closed = true; for (const fn of closers) fn(); },
  };
  return { ctx, answers, closers };
}

// A manual clock: sleep(ms) advances it, so a test never waits real time.
function clock() {
  let t = 1_000_000;
  return {
    now: () => t,
    isoNow: () => new Date(t).toISOString(),
    sleep: async (ms) => { t += ms; await Promise.resolve(); },
  };
}

const NOTHING = (at) => ({ type: "nothing", checked_at: at });
const MESSAGES = { type: "messages", checked_at: "2026-12-24T10:00:00Z", more: false, delivery: "d1", messages: [{ id: "m1" }] };
const settle = () => new Promise((r) => setImmediate(r));

async function until(fn, label = "condition") {
  for (let i = 0; i < 200; i += 1) {
    if (fn()) return;
    await settle();
  }
  assert.fail(`never became true: ${label}`);
}

test("wait: checks again until something comes, then answers with that check verbatim", async () => {
  const c = clock();
  let calls = 0;
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: async () => (++calls < 3 ? NOTHING("t" + calls) : MESSAGES),
  });
  const { ctx, answers } = fakeCtx();
  assert.equal(await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, ctx), PENDING);
  await until(() => answers.length === 1, "answer");
  assert.deepEqual(answers[0], MESSAGES);
  assert.equal(calls, 3);
  assert.equal(reg.size(), 0, "a finished wait leaves nothing behind");
});

test("wait: the end of the time is the last check's nothing, never one invented", async () => {
  const c = clock();
  let calls = 0;
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => NOTHING("t" + ++calls) });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 3500 }, ctx);
  await until(() => answers.length === 1, "answer");
  assert.equal(answers[0].type, "nothing");
  assert.equal(answers[0].checked_at, "t" + calls, "the answer is the latest finished check");
  assert.ok(calls >= 2, "it asked more than once during the wait");
});

test("wait: a check that never finished in time answers could_not_check, not nothing", async () => {
  const c = clock();
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    // The only check returns could_not_check-free nothing late: model "no check finished"
    // by a check that throws after the time is up.
    check: async () => { throw new Error("fetch did not finish"); },
  });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 2000 }, ctx);
  await until(() => answers.length === 1, "answer");
  assert.equal(answers[0].type, "could_not_check");
  assert.match(answers[0].reason, /did not finish/);
});

test("wait: could_not_check from the check ends the wait and is forwarded verbatim", async () => {
  const c = clock();
  const owed = { type: "could_not_check", reason: "the older catch-up is still owed", last_checked_at: null };
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => owed });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 5000 }, ctx);
  await until(() => answers.length === 1, "answer");
  assert.deepEqual(answers[0], owed);
});

test("wait: a shape the wait does not know is could_not_check, never nothing", async () => {
  const c = clock();
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => ({ type: "weird" }) });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 5000 }, ctx);
  await until(() => answers.length === 1, "answer");
  assert.equal(answers[0].type, "could_not_check");
});

test("wait: a second wait for the same member ends the first, without touching other members", async () => {
  const c = clock();
  const gate = { release: null };
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) =>
      new Promise((resolve) => {
        signal.addEventListener("abort", () => resolve(NOTHING("aborted")), { once: true });
        if (member === "other") gate.release = () => resolve(MESSAGES);
      }),
  });
  const first = fakeCtx();
  const other = fakeCtx();
  const second = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, first.ctx);
  await reg.onWait({ team: "t", member: "other", timeout_ms: 60_000 }, other.ctx);
  assert.equal(reg.size(), 2);
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000, session: "S2" }, second.ctx);
  assert.deepEqual(first.answers, [{ type: "ended", reason: "superseded" }]);
  assert.deepEqual(other.answers, [], "another member's wait is not touched");
  assert.equal(reg.size(), 2, "the new wait replaced the old one");
  // The same member in another team is another wait.
  const otherTeam = fakeCtx();
  await reg.onWait({ team: "u", member: "m", timeout_ms: 60_000 }, otherTeam.ctx);
  assert.deepEqual(second.answers, []);
  gate.release?.();
  await until(() => other.answers.length === 1, "other answer");
  second.ctx.close();
  otherTeam.ctx.close();
});

test("supersede() from a check request ends an open wait the same way", async () => {
  const c = clock();
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => new Promise((resolve) => signal.addEventListener("abort", () => resolve(NOTHING("x")), { once: true })),
  });
  const w = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, w.ctx);
  reg.supersede("t", "m", { session: "S2" });
  assert.deepEqual(w.answers, [{ type: "ended", reason: "superseded" }]);
  assert.equal(reg.size(), 0);
  reg.supersede("t", "m", { session: "S2" }); // nothing open: no throw, no answer
});

test("a scheduled check (no session) never ends the waiting conversation, and nothing is marked", async () => {
  const c = clock();
  const marked = [];
  let call = 0;
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    // The check can answer messages to a scheduled run and to the wait; marking is `shown`'s job
    // and is not reachable from the registry at all.
    check: async () => (++call < 4 ? NOTHING("n" + call) : MESSAGES),
  });
  const conversation = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000, session: "S1" }, conversation.ctx);
  // The scheduled run asks without a session, once before and once during the wait.
  reg.supersede("t", "m", {});
  reg.supersede("t", "m", { session: undefined });
  reg.supersede("t", "m", { session: "" });
  assert.equal(reg.size(), 1, "the waiting conversation is still there");
  assert.equal(reg.isWaiting("t", "m"), true, "a session-less check can see that a wait is open, to answer busy");
  assert.equal(reg.isWaiting("t", "other"), false);
  assert.equal(reg.isWaiting("u", "m"), false);
  assert.deepEqual(conversation.answers, [], "it was not ended unseen");
  await until(() => conversation.answers.length === 1, "answer");
  assert.deepEqual(conversation.answers[0], MESSAGES, "it still gets the message when it comes");
  assert.equal(reg.isWaiting("t", "m"), false, "and nothing is open after it answered");
  assert.deepEqual(marked, [], "the wait itself marks nothing read");
  // And the person typing again (a session) does end an open wait.
  const blocking = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => new Promise((resolve) => signal.addEventListener("abort", () => resolve(NOTHING("x")), { once: true })),
  });
  const next = fakeCtx();
  await blocking.onWait({ team: "t", member: "m", timeout_ms: 60_000, session: "S1" }, next.ctx);
  blocking.supersede("t", "m", { session: "S1" });
  assert.deepEqual(next.answers, [{ type: "ended", reason: "superseded" }]);
});

test("wait: a closed connection ends the wait, answers nothing, and stops asking", async () => {
  const c = clock();
  let calls = 0;
  let aborted = false;
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => {
      calls += 1;
      return new Promise((resolve) => signal.addEventListener("abort", () => { aborted = true; resolve(NOTHING("x")); }, { once: true }));
    },
  });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, ctx);
  await until(() => calls === 1, "first check");
  ctx.close();
  await until(() => aborted, "check aborted");
  await settle();
  assert.deepEqual(answers, [], "nobody is left to answer, and nothing is marked");
  assert.equal(reg.size(), 0);
  assert.equal(calls, 1, "no check after the close");
});

test("wait on a connection that is already closed registers nothing", async () => {
  const c = clock();
  let calls = 0;
  const reg = createWaitRegistry({ ...c, check: async () => { calls += 1; return NOTHING("x"); } });
  const { ctx } = fakeCtx();
  ctx.closed = true;
  await reg.onWait({ team: "t", member: "m", timeout_ms: 1000 }, ctx);
  assert.equal(reg.size(), 0);
  assert.equal(calls, 0);
});

test("closeAll (agmsgd stopping) answers every open wait could_not_check, once", async () => {
  const c = clock();
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => new Promise((resolve) => signal.addEventListener("abort", () => resolve(NOTHING("x")), { once: true })),
  });
  const a = fakeCtx();
  const b = fakeCtx();
  await reg.onWait({ team: "t", member: "a", timeout_ms: 60_000 }, a.ctx);
  await reg.onWait({ team: "t", member: "b", timeout_ms: 60_000 }, b.ctx);
  reg.closeAll();
  for (const w of [a, b]) {
    assert.equal(w.answers.length, 1);
    assert.equal(w.answers[0].type, "could_not_check");
    assert.match(w.answers[0].reason, /stopping/);
  }
  assert.equal(reg.size(), 0);
  reg.closeAll();
  assert.equal(a.answers.length, 1, "a second closeAll adds nothing");
});

test("a wait without a session does not take the place of an open wait: it gets busy", async () => {
  const c = clock();
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => new Promise((resolve) => signal.addEventListener("abort", () => resolve(NOTHING("x")), { once: true })),
  });
  const first = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000, session: "S1" }, first.ctx);
  const r = await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, fakeCtx().ctx);
  assert.deepEqual(r, { type: "busy" });
  assert.deepEqual(first.answers, [], "the open wait was not touched");
  assert.equal(reg.size(), 1);
  // With no wait open, a session-less wait simply starts.
  reg.closeAll();
  const lone = await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, fakeCtx().ctx);
  assert.equal(lone, PENDING);
  reg.closeAll();
});

test("when the command ends, its connection closes and the wait is gone at once, so the next check works", async () => {
  const c = clock();
  const reg = createWaitRegistry({
    ...c,
    pollMs: 1000,
    check: (team, member, { signal }) => new Promise((resolve) => signal.addEventListener("abort", () => resolve(NOTHING("x")), { once: true })),
  });
  const w = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 600_000, session: "S1" }, w.ctx);
  assert.equal(reg.isWaiting("t", "m"), true);
  w.ctx.close();
  assert.equal(reg.isWaiting("t", "m"), false, "a scheduled check no longer gets busy");
});

test("wait: the length comes from the caller only; a missing or silly one is an error, no default", async () => {
  const c = clock();
  const reg = createWaitRegistry({ ...c, check: async () => NOTHING("x") });
  for (const bad of [undefined, 0, -5, 1.5, "120", MAX_WAIT_MS + 1, null]) {
    const { ctx } = fakeCtx();
    const r = await reg.onWait({ team: "t", member: "m", timeout_ms: bad }, ctx);
    assert.equal(r.type, "error", `timeout_ms ${String(bad)}`);
  }
  for (const msg of [{ member: "m", timeout_ms: 1000 }, { team: "t", timeout_ms: 1000 }, { team: "", member: "m", timeout_ms: 1000 }]) {
    const { ctx } = fakeCtx();
    assert.equal((await reg.onWait(msg, ctx)).type, "error");
  }
  assert.equal(reg.size(), 0);
});

test("wait: when a wait ends, its close callback is taken off the connection", async () => {
  const c = clock();
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => MESSAGES });
  const { ctx, answers, closers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, ctx);
  await until(() => answers.length === 1, "answered");
  assert.equal(closers.length, 0);
});

test("wait: hold is called when a wait opens and its release exactly once when it ends", async () => {
  const c = clock();
  const events = [];
  const reg = createWaitRegistry({
    ...c, pollMs: 1000,
    check: async () => MESSAGES,
    hold: (team, member) => { events.push(`hold ${team}/${member}`); return () => events.push("release"); },
  });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 60_000 }, ctx);
  await until(() => answers.length === 1, "answered");
  assert.deepEqual(events, ["hold t/m", "release"]);
});

test("wait: a closed connection releases the hold too", async () => {
  const c = clock();
  const events = [];
  const reg = createWaitRegistry({
    ...c, pollMs: 1000,
    check: async () => NOTHING("t1"),
    hold: () => () => events.push("release"),
  });
  const { ctx } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 600_000 }, ctx);
  ctx.close();
  assert.deepEqual(events, ["release"]);
});

test("wait: a check that is not covered yet never becomes nothing; at the deadline it is could_not_check with the reason", async () => {
  const c = clock();
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => ({ type: "pending", reason: "no completed sync round on record yet" }) });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 5000 }, ctx);
  await until(() => answers.length === 1, "answered");
  assert.equal(answers[0].type, "could_not_check");
  assert.equal(answers[0].reason, "no completed sync round on record yet");
});

test("wait: once a covering check says nothing, that nothing is the deadline answer", async () => {
  const c = clock();
  let calls = 0;
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => (++calls < 3 ? { type: "pending", reason: "not yet" } : NOTHING("covered")) });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 8000 }, ctx);
  await until(() => answers.length === 1, "answered");
  assert.deepEqual(answers[0], NOTHING("covered"));
});

test("wait: a covered nothing followed by lost coverage stays the deadline answer, marked stale, with its own covering time", async () => {
  const c = clock();
  let calls = 0;
  const covered = { type: "nothing", checked_at: "2026-12-24T09:59:50.000Z" };
  const reg = createWaitRegistry({ ...c, pollMs: 1000, check: async () => (++calls < 3 ? covered : { type: "pending", reason: "the last completed round was not written by this engine process" }) });
  const { ctx, answers } = fakeCtx();
  await reg.onWait({ team: "t", member: "m", timeout_ms: 8000 }, ctx);
  await until(() => answers.length === 1, "answered");
  assert.deepEqual(answers[0], { ...covered, stale: true });
});
