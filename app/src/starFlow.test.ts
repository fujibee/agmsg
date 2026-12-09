import { describe, expect, it, vi } from "vitest";
import { REPO_URL, starClick } from "./starFlow";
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
    expect(ja.star.thanks).toBe("スターありがとうございます!");
  });
});
