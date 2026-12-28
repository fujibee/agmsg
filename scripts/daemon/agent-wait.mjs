// The agent `wait` request: "the same as check, but stay until something comes".
//
// A wait is a held connection. It asks the same question `check` asks, over and
// over, and answers with the first thing that is not "nothing". It owns no
// answer logic of its own: every response comes from `check`, which already
// knows what a covering check is (a server check that began after the question
// and covered every page; a fetch that ended 13 never answers "nothing").
//
// What a wait adds, and nothing else:
//   - one wait per member (team + member), in memory. A new wait that carries a session, or a
//     check that carries one, for the same member ends the older one that has not answered yet with
//     {"type":"ended","reason":"superseded"}. A check WITHOUT a session (a scheduled run)
//     never ends a wait.
//   - it ends when its connection closes, with nothing marked read and nothing
//     written. A wait never marks anything: only `shown` does.
//   - it ends when agmsgd stops (closeAll), with could_not_check.
//   - the length comes from the caller (`timeout_ms`); there is no default here.
//   - "nothing" at the end of the wait is the answer of a check that began after
//     the question. If no such check has finished when the time is up, the
//     answer is could_not_check, never "nothing".
//
// `check` is injected: check(team, member, {startedAfter, signal}) resolves to
// the full typed response object (messages | nothing | could_not_check) that
// would be sent as is.

// The same value control.mjs hands a handler that will answer later through
// ctx.respond(). Symbol.for keeps the two files agreeing without an import cycle.
export const PENDING = Symbol.for("agmsgd.pending");

export const WAIT_POLL_MS = 15_000;
export const MAX_WAIT_MS = 3_600_000;

function keyOf(team, member) {
  return `${team}\u0000${member}`;
}

function bad(reason) {
  return { type: "error", reason };
}

export function createWaitRegistry({
  check,
  now = () => Date.now(),
  isoNow = () => new Date().toISOString(),
  sleep = (ms, signal) =>
    new Promise((resolve) => {
      const t = setTimeout(resolve, ms);
      signal?.addEventListener("abort", () => { clearTimeout(t); resolve(); }, { once: true });
    }),
  pollMs = WAIT_POLL_MS,
  // hold(team, member) is called when a wait opens and returns a function that is called once when
  // it ends (or nothing). agmsgd uses it to keep a server-bound team's engine running meanwhile.
  hold = null,
}) {
  const waits = new Map(); // key -> { end(responseObj|null) }

  function endOpen(team, member) {
    const open = waits.get(keyOf(team, member));
    if (open) open.end({ type: "ended", reason: "superseded" });
  }

  // Called by the `check` request. Only a check that carries a session (the person's own
  // conversation asking again) ends an open wait. A check without one is a scheduled run: it
  // answers and ends, and must not end the waiting conversation unseen (pm, 12-24).
  function supersede(team, member, { session } = {}) {
    if (typeof session === "string" && session !== "") endOpen(team, member);
  }

  // agmsgd is stopping: every open wait answers once and is gone.
  function closeAll(reason = "agmsgd stopping") {
    for (const open of [...waits.values()]) open.end({ type: "could_not_check", reason, last_checked_at: open.lastCheckedAt() });
  }

  function size() {
    return waits.size;
  }

  // Is a wait open for this member right now? A check without a session that finds one open does
  // not run: it gets {"type":"busy"}, prints nothing and marks nothing (the waiting conversation
  // shows and marks the message).
  function isWaiting(team, member) {
    return waits.has(keyOf(team, member));
  }

  async function onWait(msg, ctx) {
    const { team, member, timeout_ms: timeoutMs } = msg;
    if (typeof team !== "string" || team === "" || typeof member !== "string" || member === "") {
      return bad("wait needs a team and a member");
    }
    if (!Number.isInteger(timeoutMs) || timeoutMs <= 0 || timeoutMs > MAX_WAIT_MS) {
      return bad("wait needs timeout_ms, a whole number of milliseconds above 0 and at most " + MAX_WAIT_MS);
    }
    if (ctx.closed) return PENDING;

    // A wait WITH a session (the person's conversation) replaces an older one. A wait without a
    // session while another is open does not take its place: it gets busy, as a check would.
    if (waits.has(keyOf(team, member))) {
      if (typeof msg.session !== "string" || msg.session === "") return { type: "busy" };
      endOpen(team, member);
    }

    const key = keyOf(team, member);
    const startedAfter = isoNow();
    const startedMs = now();
    const deadline = startedMs + timeoutMs;
    const abort = new AbortController();
    let lastNothing = null;
    let staleNothing = false;
    let lastChecked = null;
    let notCovered = null;
    let releaseHold = null;
    let done = false;

    let dropOnClose = null;

    function end(responseObj) {
      if (done) return;
      done = true;
      // The connection outlives this wait; do not leave the close callback on it.
      if (typeof dropOnClose === "function") dropOnClose();
      if (typeof releaseHold === "function") { try { releaseHold(); } catch { /* the wait is over either way */ } }
      if (waits.get(key) === entry) waits.delete(key);
      abort.abort();
      // A closed connection has no one to answer.
      if (responseObj && !ctx.closed) ctx.respond(responseObj);
    }
    const entry = { end, lastCheckedAt: () => lastChecked };
    waits.set(key, entry);
    dropOnClose = ctx.onClose(() => end(null));
    if (typeof hold === "function") releaseHold = hold(team, member) ?? null;

    (async () => {
      try {
        for (;;) {
          if (done) return;
          const result = await check(team, member, { startedAfter, signal: abort.signal });
          if (done) return;
          if (result?.type === "messages") return end(result);
          if (result?.type === "could_not_check") return end(result);
          if (result?.type === "nothing") {
            lastNothing = result;
            staleNothing = false;
            lastChecked = result.checked_at ?? lastChecked;
          } else if (result?.type === "pending") {
            // The check ran but cannot yet answer "nothing" (a server-bound team whose engine has not
            // finished a round that began after the question). Not an answer: ask again; at the
            // deadline with no covering answer this ends as could_not_check with this reason.
            notCovered = result.reason ?? "no covering check finished yet";
            // An earlier covered nothing stays true, but a later round could not be made: it is
            // answered at the deadline marked stale, with its own covering time.
            staleNothing = true;
          } else {
            // A shape this wait does not know is not an answer about messages.
            return end({ type: "could_not_check", reason: "the check gave an answer this wait does not know", last_checked_at: lastChecked });
          }
          const left = deadline - now();
          if (left <= 0) {
            return end(lastNothing ? (staleNothing ? { ...lastNothing, stale: true } : lastNothing) : { type: "could_not_check", reason: notCovered ?? "no check finished within the wait", last_checked_at: lastChecked });
          }
          await sleep(Math.min(pollMs, left), abort.signal);
        }
      } catch (error) {
        end({ type: "could_not_check", reason: String(error?.message ?? error), last_checked_at: lastChecked });
      }
    })();

    return PENDING;
  }

  return { onWait, supersede, isWaiting, closeAll, size };
}
