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
    const result = await check(team, member, opts);
    if (!isServerBound(team)) return result;
    if (result?.type !== "messages" && result?.type !== "nothing") return result;
    const since = Date.parse(opts.startedAfter ?? "");
    const supervisor = sync();
    const covered = supervisor && Number.isFinite(since)
      ? supervisor.roundSince(team, since)
      : { ok: false, reason: "agmsgd is not syncing this team" };
    if (result.type === "messages") return covered.ok ? result : { ...result, stale: true };
    return covered.ok ? result : { type: "pending", reason: covered.reason };
  }

  function hold(team) {
    if (!isServerBound(team)) return null;
    const supervisor = sync();
    return supervisor ? supervisor.holdEngine(team) : null;
  }

  return { check: waitCheck, hold };
}
