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
  // The backend side: a flag taken once. Deferred promises stand in for listen() and invoke().
  function backend(ready: boolean) {
    let flag = ready;
    const takes: Array<() => void> = [];
    return {
      takePending: () => {
        const v = flag;
        flag = false;
        return new Promise<boolean>((res) => takes.push(() => res(v)));
      },
      listen: () => Promise.resolve(() => {}),
      flush: async () => {
        for (const t of takes.splice(0)) t();
        await Promise.resolve();
        await Promise.resolve();
      },
    };
  }

  it("a toast that was ready before the listener existed is shown", async () => {
    const b = backend(true);
    const show = vi.fn();
    startStarWatch({ listen: b.listen, takePending: b.takePending, show });
    await Promise.resolve();
    await Promise.resolve();
    await b.flush();
    expect(show).toHaveBeenCalledTimes(1);
  });

  it("StrictMode: run, clean up, run again; the first run takes the flag and the toast still shows", async () => {
    const b = backend(true);
    const show = vi.fn();
    const stop1 = startStarWatch({ listen: b.listen, takePending: b.takePending, show });
    stop1();
    const stop2 = startStarWatch({ listen: b.listen, takePending: b.takePending, show });
    for (let i = 0; i < 4; i++) await Promise.resolve();
    await b.flush();
    // the second run found the flag already taken; the first run's answer was not dropped
    expect(show).toHaveBeenCalledTimes(1);
    stop2();
  });

  it("nothing ready: nothing shows", async () => {
    const b = backend(false);
    const show = vi.fn();
    startStarWatch({ listen: b.listen, takePending: b.takePending, show });
    for (let i = 0; i < 4; i++) await Promise.resolve();
    await b.flush();
    expect(show).not.toHaveBeenCalled();
  });

  it("an event after the listener is up shows and clears the backend flag", async () => {
    let onShow = () => {};
    const take = vi.fn(async () => false);
    const show = vi.fn();
    startStarWatch({
      listen: async (cb) => {
        onShow = cb;
        return () => {};
      },
      takePending: take,
      show,
    });
    for (let i = 0; i < 4; i++) await Promise.resolve();
    take.mockClear();
    onShow();
    expect(show).toHaveBeenCalledTimes(1);
    expect(take).toHaveBeenCalledTimes(1);
  });
});
