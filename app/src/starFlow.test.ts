import { describe, expect, it, vi } from "vitest";
import { REPO_URL, startStarWatch, starClick } from "./starFlow";
import en from "./i18n/locales/en.json";
import ja from "./i18n/locales/ja.json";

describe("star toast click", () => {
  it("a successful star shows the thanks and does not open the browser", async () => {
    const openUrl = vi.fn(async () => {});
    expect(await starClick({ star: async () => true, openUrl })).toBe("thanks");
    expect(openUrl).not.toHaveBeenCalled();
  });

  it("a refused PUT opens the repository page and shows nothing", async () => {
    const openUrl = vi.fn(async () => {});
    expect(await starClick({ star: async () => false, openUrl })).toBe("closed");
    expect(openUrl).toHaveBeenCalledWith(REPO_URL);
  });

  it("a throwing star call is the same as a refusal, and a throwing opener stays silent", async () => {
    const openUrl = vi.fn(async () => {
      throw new Error("no browser");
    });
    expect(
      await starClick({
        star: async () => {
          throw new Error("ipc");
        },
        openUrl,
      }),
    ).toBe("closed");
    expect(openUrl).toHaveBeenCalledTimes(1);
  });

  it("the repository is the one the backend stars", () => {
    expect(REPO_URL).toBe("https://github.com/fujibee/agmsg");
  });

  it("every string the toast uses exists in English and Japanese", () => {
    for (const k of ["ask", "notNow", "star", "thanks"] as const) {
      expect(en.star[k]).toBeTruthy();
      expect(ja.star[k]).toBeTruthy();
    }
    expect(en.star.ask).toBe("Enjoying agmsg? Give us a star on GitHub to let us know!");
    expect(en.star.thanks).toBe("Thanks for the star! 🎉");
    expect(ja.star.thanks).toBe("スターありがとうございます！");
  });
});

describe("star toast hand-off", () => {
  // The backend side: a flag that only an acknowledgement clears. Deferred promises stand in for listen() and invoke().
  function backend(ready: boolean) {
    let flag = ready;
    const peeks: Array<() => void> = [];
    return {
      peekPending: () => {
        const v = flag;
        return new Promise<boolean>((res) => peeks.push(() => res(v)));
      },
      ack: () => {
        flag = false;
      },
      get flag() {
        return flag;
      },
      listen: () => Promise.resolve(() => {}),
      flush: async () => {
        for (let i = 0; i < 4; i++) await Promise.resolve();
        for (const t of peeks.splice(0)) t();
        for (let i = 0; i < 4; i++) await Promise.resolve();
      },
    };
  }

  it("a toast that was ready before the listener existed is shown", async () => {
    const b = backend(true);
    const show = vi.fn();
    startStarWatch({ listen: b.listen, peekPending: b.peekPending, show });
    await b.flush();
    expect(show).toHaveBeenCalledTimes(1);
  });

  it("StrictMode: run, clean up, run again; the toast shows and the flag is still there until acknowledged", async () => {
    const b = backend(true);
    const show = vi.fn();
    const stop1 = startStarWatch({ listen: b.listen, peekPending: b.peekPending, show });
    stop1();
    startStarWatch({ listen: b.listen, peekPending: b.peekPending, show });
    await b.flush();
    expect(show).toHaveBeenCalled();
    expect(b.flag).toBe(true);
  });

  it("a window that goes away before the toast is on screen leaves it for the next window", async () => {
    const b = backend(true);
    const firstShow = vi.fn();
    const stop = startStarWatch({ listen: b.listen, peekPending: b.peekPending, show: firstShow });
    stop(); // unmounted: its show goes nowhere and it never acknowledges
    await b.flush();
    expect(b.flag).toBe(true);
    // the next instance finds it and shows it, then acknowledges
    const nextShow = vi.fn(() => b.ack());
    startStarWatch({ listen: b.listen, peekPending: b.peekPending, show: nextShow });
    await b.flush();
    expect(nextShow).toHaveBeenCalledTimes(1);
    expect(b.flag).toBe(false);
  });

  it("nothing ready: nothing shows", async () => {
    const b = backend(false);
    const show = vi.fn();
    startStarWatch({ listen: b.listen, peekPending: b.peekPending, show });
    await b.flush();
    expect(show).not.toHaveBeenCalled();
  });

  it("an event after the listener is up shows", async () => {
    let onShow = () => {};
    const show = vi.fn();
    startStarWatch({
      listen: async (cb) => {
        onShow = cb;
        return () => {};
      },
      peekPending: async () => false,
      show,
    });
    for (let i = 0; i < 4; i++) await Promise.resolve();
    onShow();
    expect(show).toHaveBeenCalledTimes(1);
  });
});
