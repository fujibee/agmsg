import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@tauri-apps/api/core";
import { listen } from "@tauri-apps/api/event";
import { openUrl } from "@tauri-apps/plugin-opener";
import { prefersReducedMotion, startStarWatch, starClick, type StarPhase } from "./starFlow";

const PIECES = 18;

/** The backend decides when (20 messages or 7 days, gh logged in, not starred yet) and sends one event. */
export function StarToast() {
  const { t } = useTranslation();
  const [phase, setPhase] = useState<StarPhase | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(
    () =>
      startStarWatch({
        listen: (onShow) => listen("star-prompt-show", onShow),
        peekPending: () => invoke<boolean>("star_prompt_peek_pending"),
        show: () => setPhase((cur) => cur ?? "ask"),
      }),
    [],
  );

  // On screen: the backend may forget the ready flag now (not before: a window that went away keeps it).
  useEffect(() => {
    if (phase === "ask") void invoke("star_prompt_ack").catch(() => {});
  }, [phase]);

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
