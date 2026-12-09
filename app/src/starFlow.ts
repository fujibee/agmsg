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
