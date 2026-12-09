// The one-time "star agmsg on GitHub" toast (see src-tauri/src/star_prompt.rs for when it is offered and
// which gh calls exist). This file is the click flow only: the window never talks to gh itself.

export const REPO_URL = "https://github.com/fujibee/agmsg";

export type StarPhase = "ask" | "thanks";

export interface StarFlowDeps {
  /** The PUT through the backend's gh. `true` when gh accepted it. */
  star: () => Promise<boolean>;
  /** Open a page in the browser. */
  openUrl: (url: string) => Promise<unknown>;
}

/**
 * "Star on GitHub": a successful PUT moves to the thanks line (with the animation unless reduced motion is asked
 * for). Any failure (a missing scope, no network, a non-2xx, gh gone) opens the repository page instead, silently:
 * no error is shown either way. The toast is never offered again, whichever button was used, because the backend
 * records the prompt as done before the checks run.
 */
export async function starClick(deps: StarFlowDeps): Promise<StarPhase | "closed"> {
  let ok = false;
  try {
    ok = await deps.star();
  } catch {
    ok = false;
  }
  if (ok) return "thanks";
  try {
    await deps.openUrl(REPO_URL);
  } catch {
    // silent
  }
  return "closed";
}

export function prefersReducedMotion(): boolean {
  try {
    return typeof window !== "undefined" && window.matchMedia("(prefers-reduced-motion: reduce)").matches;
  } catch {
    return false;
  }
}

export interface StarWatchDeps {
  /** Register for the backend's "a toast is ready" event; resolves to the unlisten function. */
  listen: (onShow: () => void) => Promise<() => void>;
  /** Take (and clear) a toast that became ready before the listener existed. */
  takePending: () => Promise<boolean>;
  show: () => void;
}

/**
 * The window side of the hand-off. A ready toast is kept by the backend until it is taken, so the take must never
 * be thrown away: the answer is always forwarded to `show`, even when this watch was stopped meanwhile (React
 * StrictMode runs an effect, cleans it up and runs it again; the first run may be the one that takes the flag).
 * `show` is a state setter that survives the remount, so a late answer still shows the toast.
 */
export function startStarWatch(deps: StarWatchDeps): () => void {
  const un = deps.listen(() => {
    deps.show();
    void deps.takePending().catch(() => {});
  });
  void un
    .then(() => deps.takePending())
    .then((ready) => {
      if (ready) deps.show();
    })
    .catch(() => {});
  return () => void un.then((f) => f()).catch(() => {});
}
