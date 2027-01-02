// A 429 is weather of the class that retries on its own: nothing is dropped, the next cycle asks again
// no sooner than the server said, and status names it. One test per gap the client had.
import assert from "node:assert/strict";
import http from "node:http";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import {
  adopt, ensureDevice, fullCodeBody, infoFor, retryAfterOf, tokenFor,
} from "../scripts/internal/device-token.mjs";
import {
  ESCROW_SYNC_INSTALLED, cycle, isRetryable, request, runLoop,
} from "../scripts/internal/remote-sync.mjs";
import { classifyRefusal, safeInstant } from "../scripts/daemon/sync-supervisor.mjs";

const binding = {
  local_team: "fixture",
  remote_team_id: "018f3f7e-0000-7000-8000-000000000001",
  server_instance_id: "018f3f7e-0000-7000-8000-000000000000",
  protocol_version: 1,
};

async function localServer(t, handler) {
  const server = http.createServer(handler);
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(async () => {
    server.closeAllConnections();
    await new Promise((resolve) => server.close(resolve));
  });
  return `http://127.0.0.1:${server.address().port}`;
}

const limited = (headers, body) => (req, res) => {
  res.writeHead(429, headers);
  res.end(body);
};

// ---- gap 1: Retry-After is read ----------------------------------------------------------------

test("retryAfterOf: the header, an HTTP date, the body, a ceiling, and nothing", () => {
  const h = (value) => new Headers(value === undefined ? {} : { "Retry-After": value });
  assert.equal(retryAfterOf(h("7")), 7);
  assert.equal(retryAfterOf(h("0")), 1, "a zero is still a pause");
  const now = Date.parse("2026-12-05T00:00:00Z");
  assert.equal(retryAfterOf(h("Sat, 05 Dec 2026 00:00:30 GMT"), null, now), 30);
  assert.equal(retryAfterOf(h(), { error: "rate_limited", retry_after_s: 12 }), 12);
  assert.equal(retryAfterOf(h(), { error: { details: { retry_after_s: "9" } } }), 9);
  assert.equal(retryAfterOf(h("999999"), null), 3600, "a server cannot park this machine for days");
  assert.equal(retryAfterOf(h("soon"), null), null);
  assert.equal(retryAfterOf(h(), {}), null);
  assert.equal(retryAfterOf(undefined, null), null);
  // The header wins when both are there.
  assert.equal(retryAfterOf(h("4"), { retry_after_s: 40 }), 4);
});

test("engine request: a 429 with the protocol header carries Retry-After, as a retryable status", async (t) => {
  const url = await localServer(t, limited({
    "Agmsg-Protocol-Version": "1", "Content-Type": "application/json", "Retry-After": "7",
  }, JSON.stringify({ error: "rate_limited", retry_after_s: 7 })));
  await assert.rejects(request({ ...binding, server_url: url }, "/v1/messages"), (error) => {
    assert.equal(error.status, 429);
    assert.equal(error.retryAfterS, 7);
    assert.equal(isRetryable(error), true);
    return true;
  });
});

test("engine request: the body's retry_after_s is used when there is no header", async (t) => {
  const url = await localServer(t, limited({
    "Agmsg-Protocol-Version": "1", "Content-Type": "application/json",
  }, JSON.stringify({ error: "rate_limited", retry_after_s: 9 })));
  await assert.rejects(request({ ...binding, server_url: url }, "/v1/messages"),
    (error) => error.status === 429 && error.retryAfterS === 9 && isRetryable(error));
});

// ---- gap 2: an edge 429 never ends the engine --------------------------------------------------

test("engine request: a bare 429 (text body, no protocol header) is weather, not invalid JSON", async (t) => {
  const url = await localServer(t, limited({ "Content-Type": "text/plain", "Retry-After": "3" }, "slow down"));
  await assert.rejects(request({ ...binding, server_url: url }, "/v1/messages"), (error) => {
    assert.equal(error.status, 429);
    assert.equal(error.retryable, true);
    assert.equal(error.retryAfterS, 3);
    assert.doesNotMatch(error.message, /invalid JSON|protocol version mismatch/u);
    return true;
  });
});

test("engine request: a 429 with a JSON body and no protocol header is weather too", async (t) => {
  const url = await localServer(t, limited({ "Content-Type": "application/json" },
    JSON.stringify({ message: "limited", retry_after_s: 5 })));
  await assert.rejects(request({ ...binding, server_url: url }, "/v1/messages"),
    (error) => error.status === 429 && error.retryable === true && error.retryAfterS === 5);
});

test("engine request: other non-JSON errors keep their old reading (a 400 is still invalid JSON)", async (t) => {
  const url = await localServer(t, (req, res) => { res.writeHead(400, { "Content-Type": "text/plain" }); res.end("bad"); });
  await assert.rejects(request({ ...binding, server_url: url }, "/v1/messages"),
    (error) => /invalid JSON/u.test(error.message) && error.status === undefined);
});

for (const [name, headers, body] of [
  ["bare", { "Content-Type": "text/plain", "Retry-After": "2" }, "slow down"],
  ["agmsg JSON", { "Agmsg-Protocol-Version": "1", "Content-Type": "application/json", "Retry-After": "2" },
    JSON.stringify({ error: "rate_limited", retry_after_s: 2 })],
]) {
  test(`health (every cycle): a ${name} 429 is retryable and carries the wait`, async (t) => {
    const url = await localServer(t, limited(headers, body));
    await assert.rejects(cycle({ ...binding, server_url: url }, { pushLimit: 1, pullLimit: 1 }), (error) => {
      assert.equal(error.status, 429);
      assert.equal(isRetryable(error), true);
      assert.equal(error.retryAfterS, 2);
      assert.doesNotMatch(error.message, /protocol version mismatch/u);
      return true;
    });
  });
}

// ---- gap 1 + 3: the loop waits at least that long, and writes it down --------------------------

const loopConfig = { ...binding, server_url: "https://sync.example.test", age_v1_runtime_history: [] };

async function loopOver(errors, extra = {}) {
  const sleeps = [];
  const recorded = [];
  const events = [];
  let i = 0;
  await assert.rejects(() => runLoop({ ...loopConfig }, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      i += 1;
      if (i <= errors.length) throw errors[i - 1];
      const stop = new Error("stop"); stop.retryable = false; throw stop;
    },
    recordRefusalCall: async (team, fact) => { recorded.push({ team, ...fact }); },
    nowCall: () => "2026-12-05T00:00:00.000Z",
    sleepCall: async (ms) => { sleeps.push(ms); },
    eventCall: async (name, detail) => { events.push([name, detail]); },
    ...extra,
  }), /stop/);
  return { sleeps, recorded, events, cycles: i };
}

const rateLimit = (retryAfterS) => {
  const error = new Error("HTTP 429 rate limited");
  error.status = 429; error.retryable = true;
  if (retryAfterS !== undefined) error.retryAfterS = retryAfterS;
  return error;
};

test("runLoop: Retry-After is a minimum wait, above the exponential step", async () => {
  const { sleeps, cycles } = await loopOver([rateLimit(30), rateLimit(1)]);
  assert.equal(cycles, 3, "the loop came back for the next cycle after each 429; nothing ended it");
  // 30 s asked (above the 1 s step); then 1 s asked, below the 2 s step and the 5 s floor.
  assert.deepEqual(sleeps, [30_000, 5_000]);
});

test("runLoop: a 429 with no Retry-After never waits less than the floor (no tight loop)", async () => {
  const { sleeps } = await loopOver([rateLimit(), rateLimit(), rateLimit()]);
  assert.deepEqual(sleeps, [5_000, 5_000, 5_000]);
});

test("runLoop: a 429 is recorded with its retry time, and the cycle error event still logs it", async () => {
  const { recorded, events } = await loopOver([rateLimit(30)]);
  assert.equal(recorded.length, 1);
  assert.equal(recorded[0].status, 429);
  assert.equal(recorded[0].code, "rate_limited");
  assert.equal(recorded[0].at, "2026-12-05T00:00:00.000Z");
  assert.equal(recorded[0].retry_at, "2026-12-05T00:00:30.000Z");
  assert.equal(recorded[0].endpoint_host, "sync.example.test");
  assert.ok(events.some(([name, detail]) => name === "cycle.rate_limited" && detail.retry_after_s === 30));
});

test("runLoop: a 5xx writes no rate-limit record, and a 429 is not read as a refusal", async () => {
  const outage = new Error("HTTP 503 intermediary failure"); outage.status = 503; outage.retryable = true;
  const { recorded, sleeps } = await loopOver([outage]);
  assert.deepEqual(recorded, []);
  assert.deepEqual(sleeps, [1_000]);
});

test("supervisor and status name a 429 record: rate limited, retrying at <time>", () => {
  const named = classifyRefusal({ status: 429, code: "rate_limited", retry_at: "2026-12-05T00:00:30.000Z" });
  assert.equal(named.state, "over_limit");
  assert.equal(named.reason, "rate limited by the server, retrying at 2026-12-05T00:00:30.000Z");
  assert.equal(classifyRefusal({ status: 429, code: "rate_limited" }).reason, "rate limited by the server, retrying shortly");
  // Only an instant the engine writes is shown; anything else is shown as nothing.
  assert.equal(classifyRefusal({ status: 429, retry_at: "https://example.test/?token=abc" }).reason,
    "rate limited by the server, retrying shortly");
  assert.equal(safeInstant("2026-12-05T00:00:30Z"), "2026-12-05T00:00:30Z");
  assert.equal(safeInstant("tomorrow"), "");
  // Other limits keep their reading.
  assert.equal(classifyRefusal({ status: 402, code: "payment_required" }).reason, "the server answered 402 payment_required");
});

// ---- gap 1 + 3 (token exchange) and gap 5 (feature probe) --------------------------------------

const resp = (status, json, headers = {}) => ({
  status, json: async () => json, headers: new Headers(headers),
});

function installDir() {
  return mkdtempSync(join(tmpdir(), "agmsg-rate-limit-"));
}

test("token exchange: a 429 carries Retry-After, is recorded with its time, and is not asked again before it", async () => {
  const dir = installDir();
  try {
    ensureDevice(dir);
    const origin = "https://sync.example.test";
    await adopt(origin, dir, "dev-1", "n0", {
      fetch: async (url) => (url.endsWith("/nonce") ? resp(200, { nonce: "n" }) : resp(401, { error: "device_revoked" })),
    });
    let calls = 0;
    let clock = Date.parse("2026-12-05T00:00:00Z");
    const fetchImpl = async () => { calls += 1; return resp(429, { error: "rate_limited", retry_after_s: 20 }, { "Retry-After": "20" }); };
    const first = await tokenFor(origin, dir, { force: true, fetch: fetchImpl, now: () => clock });
    assert.equal(first.status, "rate_limited");
    assert.equal(first.retry_after_s, 20);
    assert.equal(calls, 1);
    const info = infoFor(dir, origin);
    assert.equal(info.state, "rate_limited");
    assert.equal(info.retry_at, "2026-12-05T00:00:20.000Z");
    // Inside the wait no request goes out, from this process or any other that reads the same file.
    clock += 5_000;
    const second = await tokenFor(origin, dir, { force: true, fetch: fetchImpl, now: () => clock });
    assert.equal(second.status, "rate_limited");
    assert.equal(second.retry_after_s, 15);
    assert.equal(calls, 1, "no request during the wait");
    // After it, the exchange is asked again, and a success clears the record.
    clock += 16_000;
    const ok = async (url) => (url.endsWith("/nonce") ? resp(200, { nonce: "n2" })
      : resp(200, { access_token: "tok", expires_at: new Date(clock + 600_000).toISOString() }));
    const third = await tokenFor(origin, dir, { force: true, fetch: ok, now: () => clock });
    assert.equal(third.status, "ok");
    assert.equal(infoFor(dir, origin).state, "ok");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("token exchange: a 429 with no Retry-After still waits a default, never zero", async () => {
  const dir = installDir();
  try {
    ensureDevice(dir);
    const origin = "https://sync.example.test";
    await adopt(origin, dir, "dev-1", "n0", {
      fetch: async (url) => (url.endsWith("/nonce") ? resp(200, { nonce: "n" }) : resp(401, { error: "device_revoked" })),
    });
    const clock = Date.parse("2026-12-05T00:00:00Z");
    const r = await tokenFor(origin, dir, { force: true, nonce: "n", fetch: async () => resp(429, {}), now: () => clock });
    assert.equal(r.status, "rate_limited");
    assert.equal(r.retry_after_s, null);
    assert.equal(infoFor(dir, origin).retry_at, "2026-12-05T00:00:30.000Z");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("feature probe: a 429 is a stated, retryable error and never 'no features'", async () => {
  const dir = installDir();
  try {
    const limitedFetch = async () => resp(429, { error: "rate_limited", retry_after_s: 11 }, { "Retry-After": "11" });
    const r = await fullCodeBody(dir, "https://sync.example.test", { fetch: limitedFetch });
    assert.equal(r.status, "rate_limited");
    assert.equal(r.retry_after_s, 11);
    assert.equal(r.body, undefined, "no approval body is built from a feature list that could not be read");
    assert.match(r.message, /feature list could not be read; nothing was sent/u);
    // The control: a server that answers builds the body with its markers.
    const listed = async () => resp(200, { features: ["env-markers", "machine-anchor"] });
    const ok = await fullCodeBody(dir, "https://sync.example.test", { fetch: listed });
    assert.equal(ok.status, "ok");
    assert.ok(Array.isArray(ok.body.env_markers) && ok.body.machine_anchor, "markers and anchor present");
    // Any other failure keeps its old reading (a body without them; the request itself says what is wrong).
    const down = await fullCodeBody(dir, "https://sync.example.test", { fetch: async () => resp(503, {}) });
    assert.equal(down.status, "ok");
    assert.equal(down.body.machine_anchor, undefined);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

// ---- gap 6: the post-rotation publish is retried, spaced, and bounded --------------------------

async function escrowRun(statuses, { cycles, advanceMs }) {
  let clock = 1_000_000;
  const calls = [];
  const writes = [];
  const origWrite = process.stderr.write;
  let i = 0;
  const config = { ...loopConfig, age_v1_runtime_history: [{ epoch: 1 }] };
  const stderr = [];
  const pending = [];
  process.stderr.write = (chunk) => { stderr.push(String(chunk)); return true; };
  try {
    await assert.rejects(() => runLoop(config, {}, {
      collectInstallBaselineCall: async () => null,
      cycleCall: async () => {
        i += 1;
        clock += advanceMs;
        if (i > cycles) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
        return { pushSaturated: false };
      },
      escrowSyncCall: async (team, fetchNewer) => {
        calls.push([clock, fetchNewer]);
        return statuses[Math.min(calls.length - 1, statuses.length - 1)];
      },
      clockMsCall: () => clock,
      escrowPendingCall: async (team, fact) => { pending.push(fact); },
      recordCycleCall: async () => {},
      clearRefusalCall: async () => {},
      nowCall: () => "2026-12-05T00:00:00.000Z",
      sleepCall: async () => {},
      eventCall: async (name, detail) => { writes.push([name, detail]); },
    }), /stop/);
  } finally { process.stderr.write = origWrite; }
  return { calls, writes, pending, stderr: stderr.join("") };
}

test("escrow publish: a failed publish is offered again later, spaced, and stops once it lands", async () => {
  // Every cycle is 10 s apart. Publish fails twice (60 s, then 120 s spacing), then lands.
  const { calls } = await escrowRun([1, 1, 0], { cycles: 40, advanceMs: 10_000 });
  assert.equal(calls.length, 3, "two failures and the landing; not one call per cycle");
  assert.ok(calls[1][0] - calls[0][0] >= 60_000, "the second try waits at least 60 s");
  assert.ok(calls[2][0] - calls[1][0] >= 120_000, "the third try waits at least 120 s");
});

test("escrow publish: a publish that lands first time is asked once", async () => {
  const { calls } = await escrowRun([0], { cycles: 10, advanceMs: 10_000 });
  assert.equal(calls.length, 1);
});

test("escrow publish: a failure that stays is never given up; the wait doubles to a 15 min cap and status is told", async () => {
  // 10 s cycles for 60 h of simulated time.
  const { calls, pending } = await escrowRun([1], { cycles: 21_600, advanceMs: 10_000 });
  assert.ok(calls.length > 100, "still asking long after ten tries");
  const gaps = calls.slice(1).map((c, i) => c[0] - calls[i][0]);
  assert.ok(gaps.every((g) => g <= 15 * 60_000 + 10_000), "never waits past the cap");
  assert.ok(gaps.at(-1) >= 15 * 60_000, "settled at the cap");
  assert.equal(pending.length, calls.length + 1, "startup clears the old record, then every failed try refreshes it");
  assert.equal(pending[0], null);
  assert.ok(pending.slice(1).every((f) => f && typeof f.retry_at === "string"));
});

test("escrow publish: the status record is removed when the publish lands", async () => {
  const { pending } = await escrowRun([1, 0], { cycles: 40, advanceMs: 10_000 });
  assert.equal(pending.at(-1), null);
  assert.equal(pending[0], null, "startup clears a predecessor record");
  assert.ok(pending.slice(1, -1).every((f) => f !== null));
});

test("escrow publish: an installed newer key counts as done", async () => {
  const { calls } = await escrowRun([ESCROW_SYNC_INSTALLED], { cycles: 10, advanceMs: 10_000 });
  assert.equal(calls.length, 1);
});

test("runLoop: a long Retry-After is honoured up to 15 minutes and no further", async () => {
  const { sleeps } = await loopOver([rateLimit(3600), rateLimit(120)]);
  assert.deepEqual(sleeps, [900_000, 120_000]);
});

test("health: a 429 that carries the protocol header with a text body is weather, not a parse error", async (t) => {
  const url = await localServer(t, limited({
    "Agmsg-Protocol-Version": "1", "Content-Type": "text/plain", "Retry-After": "6",
  }, "<html>slow down</html>"));
  await assert.rejects(cycle({ ...binding, server_url: url }, { pushLimit: 1, pullLimit: 1 }), (error) => {
    assert.equal(error.status, 429);
    assert.equal(isRetryable(error), true);
    assert.equal(error.retryAfterS, 6);
    return true;
  });
});

test("health: with no protocol header, a body-only wait is kept", async (t) => {
  const url = await localServer(t, limited({ "Content-Type": "application/json" },
    JSON.stringify({ error: "rate_limited", retry_after_s: 8 })));
  await assert.rejects(cycle({ ...binding, server_url: url }, { pushLimit: 1, pullLimit: 1 }),
    (error) => error.status === 429 && error.retryable === true && error.retryAfterS === 8);
});

test("escrow publish: the server's wait is a minimum for the next try, within the 15 min cap", async () => {
  let clock = 1_000_000;
  const calls = [];
  let i = 0;
  const wait = [600, 5000, undefined];
  await assert.rejects(() => runLoop({ ...loopConfig, age_v1_runtime_history: [{ epoch: 1 }] }, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => {
      i += 1; clock += 10_000;
      if (i > 400) { const stop = new Error("stop"); stop.retryable = false; throw stop; }
      return { pushSaturated: false };
    },
    escrowSyncCall: async (team, fetchNewer, asked) => {
      calls.push(clock);
      const w = wait[Math.min(calls.length - 1, wait.length - 1)];
      if (w !== undefined) asked.retryAfterS = w;
      return calls.length < 4 ? 1 : 0;
    },
    clockMsCall: () => clock,
    escrowPendingCall: async () => {},
    recordCycleCall: async () => {}, clearRefusalCall: async () => {},
    nowCall: () => "2026-12-05T00:00:00.000Z",
    sleepCall: async () => {}, eventCall: async () => {},
  }), /stop/);
  assert.ok(calls[1] - calls[0] >= 600_000, "600 s asked, not the 60 s step");
  assert.ok(calls[2] - calls[1] >= 15 * 60_000 && calls[2] - calls[1] < 15 * 60_000 + 20_000, "5000 s asked, held to the cap");
  assert.ok(calls[3] - calls[2] >= 4 * 60_000, "no wait named: the doubling step (240 s) applies");
});

test("runEscrowSync reports the wait from the retry-after line on stdout", async () => {
  const { EventEmitter } = await import("node:events");
  const child = new EventEmitter();
  child.stdout = new EventEmitter();
  const report = {};
  const run = (await import("../scripts/internal/remote-sync.mjs")).runEscrowSync("demo", "/skill/scripts", false,
    () => child, report);
  child.stdout.emit("data", Buffer.from("retry-after 600\n"));
  child.emit("close", 1);
  assert.equal(await run, 1);
  assert.equal(report.retryAfterS, 600);
});

test("only the engine's confirmation carries the conditional-wake marker; key fetch keeps the normal wake", async () => {
  const { EventEmitter } = await import("node:events");
  const { runEscrowSync } = await import("../scripts/internal/remote-sync.mjs");
  for (const fetchNewer of [false, true]) {
    const child = new EventEmitter();
    child.stdout = new EventEmitter();
    let environment;
    const pending = runEscrowSync("demo", "/skill/scripts", fetchNewer, (command, args, options) => {
      environment = options.env;
      return child;
    });
    child.emit("close", 0);
    assert.equal(await pending, 0);
    assert.equal(environment.AGMSG_ESCROW_ENGINE_CONFIRMATION, fetchNewer ? "0" : "1");
  }
});

test("key import wait: a --fetch that is told to wait 600 s is not asked again for 600 s", async () => {
  const sleeps = [];
  let cycles = 0;
  const importRequired = () => { const e = new Error("a newer key is needed"); e.code = "key-import-required"; return e; };
  await assert.rejects(() => runLoop({ ...loopConfig }, {}, {
    collectInstallBaselineCall: async () => null,
    cycleCall: async () => { cycles += 1; if (cycles <= 3) throw importRequired(); const s = new Error("stop"); s.retryable = false; throw s; },
    escrowSyncCall: async (team, fetchNewer, asked) => {
      assert.equal(fetchNewer, true);
      asked.retryAfterS = [600, 5000, undefined][cycles - 1];
      return 1;
    },
    recordRefusalCall: async () => {},
    sleepCall: async (ms) => { sleeps.push(ms); },
    eventCall: async () => {},
  }), /stop/);
  assert.deepEqual(sleeps, [600_000, 900_000, 3_000], "server wait is a minimum, held to 15 min; no wait named keeps the old 3 s");
});

test("startup key fetch: the same minimum applies", async () => {
  const { loadConfigFetchingNewerKey } = await import("../scripts/internal/remote-sync.mjs");
  const sleeps = [];
  let loads = 0;
  const error = Object.assign(new Error("needs key"), { code: "key-import-required" });
  const result = await loadConfigFetchingNewerKey("demo", "/skill/scripts", {
    loadConfigCall: async () => { loads += 1; if (loads < 3) throw error; return { ok: true }; },
    escrowSyncCall: async (team, fetchNewer, asked) => { asked.retryAfterS = loads === 1 ? 120 : undefined; return 1; },
    sleepCall: async (ms) => { sleeps.push(ms); },
  });
  assert.deepEqual(result, { ok: true });
  assert.deepEqual(sleeps, [120_000, 3_000]);
});
