import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { openUrl } from "@tauri-apps/plugin-opener";
import { prefersReducedMotion, starClick, type StarPhase } from "./starFlow";

const PIECES = 18;

/** The backend decides when (20 messages or 7 days, gh logged in, not starred yet) and sends one event. */
export function StarToast() {
  const { t } = useTranslation();
  const [phase, setPhase] = useState<StarPhase | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    const show = () => {
      setPhase((cur) => cur ?? "ask");
      // the backend keeps a ready toast until the window takes it
      void invoke("star_prompt_take_pending").catch(() => {});
    };
    const p = listen("star-prompt-show", show);
    // A toast that became ready at app start, before this listener existed, is waiting on the backend:
    // ask once the listener is registered (an event after this point reaches the listener itself). The answer
    // is not dropped on cleanup: under StrictMode the first mount's ask would otherwise consume it for nothing.
    void p
      .then(() => invoke<boolean>("star_prompt_take_pending"))
      .then((ready) => {
        if (ready) setPhase((cur) => cur ?? "ask");
      })
      .catch(() => {});
    return () => {
      void p.then((unlisten) => unlisten());
    };
  }, []);

  useEffect(() => {
    if (phase !== "thanks") return;
    const timer = window.setTimeout(() => setPhase(null), 4000);
    return () => window.clearTimeout(timer);
  }, [phase]);

  if (!phase) return null;

  const onStar = async () => {
    if (busy) return;
    setBusy(true);
    const next = await starClick({ star: () => invoke<boolean>("star_prompt_star"), openUrl });
    setBusy(false);
    setPhase(next === "closed" ? null : next);
  };

  return (
    <div className="star-toast" role="status" data-phase={phase}>
      {phase === "ask" ? (
        <>
          <span>{t("star.ask")}</span>
          <div className="star-toast-buttons">
            <button onClick={() => setPhase(null)} disabled={busy}>{t("star.notNow")}</button>
            <button className="primary" onClick={() => void onStar()} aria-busy={busy}>{t("star.star")}</button>
          </div>
        </>
      ) : (
        <>
          <span>{t("star.thanks")}</span>
          {!prefersReducedMotion() && (
            <span className="star-confetti" aria-hidden="true">
              {Array.from({ length: PIECES }, (_, i) => (
                <i key={i} style={{ ["--i" as string]: i }} />
              ))}
            </span>
          )}
        </>
      )}
    </div>
  );
}
