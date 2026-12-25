// What makes a wait on a server-bound team honest.
//
// agmsgd's `check` reads this machine's store. For a team that syncs with a server, "nothing" from
// that read is only the truth if a sync round that BEGAN after the question has since completed
// (design section 4, rule 1). This wraps the plain check for the wait registry:
//
//   - a team without a server binding: the check as it is.
//   - a server-bound team: `messages` are answered at once, marked stale:true until a qualifying round
//     has completed; `nothing` is answered only after one has, else the check says `pending`, which the
//     wait treats as "ask again" and, at the deadline, as could_not_check with the reason.
//
// It also holds the team's engine for as long as a wait is open (`hold`), so the rounds exist.
// `sync()` is the sync supervisor (holdEngine, roundSince) or null when there is none.

export function createServerAwareWait({ check, isServerBound, sync }) {
  async function waitCheck(team, member, opts = {}) {
    // The covering round is asked about BEFORE the local read, never after: a read taken before the
    // round committed cannot be certified by the round finishing a moment later (the read may have
    // missed what the round brought). If the round was already complete when the read began, the read
    // saw everything it brought; if not, this read is at best cached, and the next poll reads again.
    const since = Date.parse(opts.startedAfter ?? "");
    const supervisor = isServerBound(team) ? sync() : null;
    const covered = isServerBound(team)
      ? (supervisor && Number.isFinite(since)
        ? supervisor.roundSince(team, since)
        : { ok: false, reason: "agmsgd is not syncing this team" })
      : { ok: true };
    const result = await check(team, member, opts);
    if (!isServerBound(team)) return result;
    if (result?.type !== "messages" && result?.type !== "nothing") return result;
    // checked_at is when the covering round BEGAN: the server was read from then on, not when the local
    // store was read. A cached answer carries the start of the last round this engine finished, if any.
    const began = covered.began_at ?? covered.last_began_at;
    if (result.type === "messages") {
      // The local read time is not a server time: without a round start there is no checked_at at all.
      const { checked_at: _localReadTime, ...rest } = result;
      if (covered.ok) return { ...rest, ...(began ? { checked_at: began } : {}) };
      return { ...rest, stale: true, ...(began ? { checked_at: began } : {}) };
    }
    return covered.ok ? { ...result, checked_at: began ?? result.checked_at } : { type: "pending", reason: covered.reason };
  }

  function hold(team) {
    if (!isServerBound(team)) return null;
    const supervisor = sync();
    return supervisor ? supervisor.holdEngine(team) : null;
  }

  return { check: waitCheck, hold };
}
