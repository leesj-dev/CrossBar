import { fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Refusal, appsAnswer, fakeServer, limitsAnswer } from "./fake-server.js";
import Page from "./Page.svelte";
import { PageStore } from "./store.svelte.js";

beforeEach(() => localStorage.clear());

afterEach(() => {
  vi.unstubAllGlobals();
  window.history.replaceState(null, "", "/");
});

function stubWideScreen(): void {
  vi.stubGlobal("matchMedia", (query: string) => ({
    matches: true,
    media: query,
    addEventListener() {},
    removeEventListener() {},
  }));
}

const card = () => screen.findByRole("region", { name: "Test Mac" });

describe("Page", () => {
  it("shows the limits first and the accounts on their tab", async () => {
    fakeServer();
    render(Page);
    expect(await screen.findByRole("region", { name: "Claude limits" })).toBeTruthy();
    expect(
      await screen.findByRole("img", { name: "Used by Claude Desktop and Claude CLI" }),
    ).toBeTruthy();
    expect(screen.queryByRole("region", { name: "Test Mac" })).toBeNull();
    await fireEvent.keyDown(screen.getByRole("tab", { name: "Limits" }), { key: "ArrowRight" });
    expect(await card()).toBeTruthy();
    expect(screen.queryByRole("region", { name: "Claude limits" })).toBeNull();
    expect(screen.queryByRole("button", { name: "Left" })).toBeNull();
  });

  it("opens Accounts from the address", async () => {
    window.history.replaceState(null, "", "/?tab=accounts");
    fakeServer();
    render(Page);
    expect(await card()).toBeTruthy();
  });

  it("shows both side by side without tabs on a wide screen", async () => {
    stubWideScreen();
    fakeServer();
    render(Page);
    expect(await card()).toBeTruthy();
    expect(await screen.findByRole("region", { name: "Claude limits" })).toBeTruthy();
    expect(screen.queryByRole("tablist")).toBeNull();
  });

  it("switches between used and left and remembers it", async () => {
    fakeServer();
    render(Page);
    expect(await screen.findByText("42%")).toBeTruthy();
    await fireEvent.click(screen.getByRole("button", { name: "Left" }));
    expect(screen.getByText("58%")).toBeTruthy();
    expect(new PageStore().limitView).toBe("left");
  });

  it("refreshes from the button, and once when the window is focused again", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    const server = fakeServer();
    const store = new PageStore();
    render(Page, { store });
    const refreshed = async (times: number) => {
      await waitFor(() => expect(store.refreshing).toBe(false));
      expect(server.count("POST limits/refresh")).toBe(times);
    };
    await screen.findByRole("region", { name: "Claude limits" });
    await refreshed(1);
    await fireEvent.click(screen.getByRole("button", { name: "Refresh all" }));
    await refreshed(2);
    vi.setSystemTime(Date.now() + 11_000);
    await fireEvent.focus(window);
    await fireEvent(document, new Event("visibilitychange"));
    await refreshed(3);
    vi.useRealTimers();
  });

  it("draws the burn rate only for a provider that has one", async () => {
    const rate = {
      provider_kind: "claude",
      from: "2026-12-24T13:00:00+09:00",
      to: "2026-12-27T13:00:00+09:00",
      points: [{ time: "2026-12-27T10:05:00+09:00", percent: 106.28 }],
      promotions: [],
    };
    let providers: unknown[] = [];
    fakeServer({ "GET limits/burn-rate": () => ({ providers }) });
    const store = new PageStore();
    render(Page, { store });
    await screen.findByRole("region", { name: "Claude limits" });
    expect(screen.queryByRole("group", { name: "Burn rate" })).toBeNull();
    providers = [rate];
    await store.loadBurnRates();
    expect(await screen.findByRole("group", { name: "Burn rate" })).toBeTruthy();
  });

  it("draws a burn rate for each of the limits of Antigravity", async () => {
    const rate = {
      provider_kind: "antigravity",
      from: "2026-12-24T13:00:00+09:00",
      to: "2026-12-27T13:00:00+09:00",
      points: [{ time: "2026-12-27T10:05:00+09:00", percent: 106.28 }],
      promotions: [],
    };
    const providers = ["gemini", "other"].map((models) => ({ ...rate, models }));
    const limits = limitsAnswer({
      accounts: [
        {
          ...limitsAnswer().accounts[0]!,
          account_id: "antigravity:a",
          provider_kind: "antigravity",
          provider_name: "Antigravity",
        },
      ],
    });
    fakeServer({
      "GET limits": () => limits,
      "POST limits/refresh": () => limits,
      "GET limits/burn-rate": () => ({ providers }),
    });
    const store = new PageStore();
    render(Page, { store });
    expect(await screen.findByRole("group", { name: "Gemini burn rate" })).toBeTruthy();
    expect(screen.getByRole("group", { name: "Other burn rate" })).toBeTruthy();
    expect(screen.getByRole("slider", { name: "Other burn rate over time" })).toBeTruthy();
  });

  it("says how to begin without accounts, but not before CrossBar has sent them", async () => {
    const text = "No accounts yet. Add one in CrossBar on your Mac.";
    let limits: object = { refreshing: false, accounts: [] };
    fakeServer({ "GET limits": () => limits, "POST limits/refresh": () => limits });
    const store = new PageStore();
    render(Page, { store });
    await waitFor(() => expect(store.refreshing).toBe(false));
    expect(screen.queryByText(text)).toBeNull();
    limits = limitsAnswer({ accounts: [] });
    await store.loadLimits();
    expect(await screen.findByText(text)).toBeTruthy();
  });

  it("offers Retry when the Mac doesn't answer, and Reload after an update", async () => {
    const down = () => {
      throw new TypeError("Load failed");
    };
    fakeServer({
      "GET limits": down,
      "POST limits/refresh": down,
      "GET apps": down,
      "GET limits/burn-rate": down,
    });
    render(Page);
    const notice = await screen.findByRole("alert");
    expect(notice.textContent).toContain(
      "Can't reach your Mac. It may be asleep, or CrossBar isn't open.",
    );
    const gone = () => new Refusal(404, "unknown_path", "Not found.");
    fakeServer({ "GET limits": gone, "POST limits/refresh": gone });
    await fireEvent.click(within(notice).getByRole("button", { name: "Retry" }));
    expect(await screen.findByText("CrossBar was updated. Reload this page.")).toBeTruthy();
    expect(screen.getByRole("button", { name: "Reload" })).toBeTruthy();
  });
});

describe("pairing", () => {
  const refuse = () => new Refusal(401, "not_paired", "Not connected.");
  const unpaired = {
    "GET limits": refuse,
    "POST limits/refresh": refuse,
    "GET apps": refuse,
    "GET limits/burn-rate": refuse,
  };

  it("takes the code out of the address and sends it only after Connect", async () => {
    window.history.replaceState(null, "", "/?tab=accounts#7K3M-Q9TD");
    const server = fakeServer(unpaired);
    render(Page);
    const field = (await screen.findByRole("textbox", { name: "Code" })) as HTMLInputElement;
    expect(field.value).toBe("7K3M-Q9TD");
    expect(window.location.href).toMatch(/\/\?tab=accounts$/);
    expect(server.count("POST pair")).toBe(0);
    expect(screen.queryByRole("region", { name: "Test Mac" })).toBeNull();
    // There is nothing to choose or to refresh yet.
    expect(screen.queryByRole("tab")).toBeNull();
    expect(screen.queryByRole("button", { name: "Refresh all" })).toBeNull();

    const paired = fakeServer({ "POST pair": () => ({ can_change: false }) });
    await fireEvent.click(screen.getByRole("button", { name: "Connect" }));
    expect(await card()).toBeTruthy();
    expect(screen.queryByRole("textbox")).toBeNull();
    expect(paired.requests[0]!.body).toEqual({ code: "7K3M-Q9TD" });

    // Removed on the Mac: the used code isn't filled in again.
    fakeServer(unpaired);
    await fireEvent.click(screen.getByRole("button", { name: "Refresh all" }));
    const again = (await screen.findByRole("textbox", { name: "Code" })) as HTMLInputElement;
    expect(again.value).toBe("");
  });

  it("shows the server's sentence for a wrong code", async () => {
    const error = "That code isn't right. Check it on your Mac.";
    fakeServer({ ...unpaired, "POST pair": () => new Refusal(403, "wrong_code", error) });
    render(Page);
    const field = await screen.findByRole("textbox", { name: "Code" });
    expect(screen.getByRole("button", { name: "Connect" })).toHaveProperty("disabled", true);
    await fireEvent.input(field, { target: { value: "AAAA-AAAA" } });
    await fireEvent.click(screen.getByRole("button", { name: "Connect" }));
    expect((await screen.findByRole("alert")).textContent).toBe(error);
  });

  it("explains the Home Screen only in Safari on iOS", async () => {
    const hint = /Want agentsmeter on your Home Screen/;
    fakeServer(unpaired);
    const { unmount } = render(Page);
    await screen.findByRole("textbox", { name: "Code" });
    expect(screen.queryByText(hint)).toBeNull();
    unmount();
    Object.assign(navigator, { standalone: false });
    render(Page);
    expect(await screen.findByText(hint)).toBeTruthy();
    delete (navigator as { standalone?: boolean }).standalone;
  });
});

describe("accounts", () => {
  beforeEach(() => window.history.replaceState(null, "", "/?tab=accounts"));

  const row = async (name: string) => within(await card()).findByRole("button", { name });

  it("lists an app's accounts with what is left and what a change does", async () => {
    fakeServer();
    render(Page);
    const claude = await row("Claude Desktop Work");
    expect(claude.getAttribute("aria-expanded")).toBe("false");
    await fireEvent.click(claude);
    const items = within(await card()).getAllByRole("listitem");
    expect(items.map((item) => item.textContent!.trim().replace(/\s+/g, " "))).toEqual([
      "Work Session 58% left · Weekly 69% left",
      "Personal Reopens Claude Desktop",
      "Old Signed out. Sign in on your Mac.",
      "New Sign in on your Mac to use it here.",
    ]);
    expect(items.map((item) => item.getAttribute("aria-current"))).toEqual([
      "true",
      null,
      null,
      null,
    ]);
    expect(items.map((item) => within(item).queryByRole("button") !== null)).toEqual([
      false,
      true,
      false,
      false,
    ]);

    await fireEvent.click(await row("Claude CLI Work"));
    expect(claude.getAttribute("aria-expanded")).toBe("false");
    expect(screen.queryByText("Changes right away")).toBeNull();
  });

  it("only shows them on a phone that can't change them", async () => {
    fakeServer({ "GET apps": () => appsAnswer(false) });
    render(Page);
    await fireEvent.click(await row("Claude Desktop Work"));
    const items = within(await card()).getAllByRole("listitem");
    expect(items.every((item) => within(item).queryByRole("button") === null)).toBe(true);
    expect(screen.getByText(/^This device can only view\./)).toBeTruthy();
  });

  it("hides unused apps until asked", async () => {
    fakeServer();
    render(Page);
    await card();
    expect(screen.queryByRole("button", { name: /Antigravity/ })).toBeNull();
    await fireEvent.click(screen.getByRole("button", { name: "Show Unused Apps" }));
    expect(screen.getByRole("button", { name: "Antigravity Not signed in" })).toBeTruthy();
    expect(screen.getByRole("button", { name: "Hide Unused Apps" })).toBeTruthy();
  });

  it("shows a change begun on the Mac and a problem", async () => {
    fakeServer({
      "GET apps": () =>
        appsAnswer(true, { changing_to: "claude:b", problem: "The last change didn't finish." }),
    });
    render(Page);
    await fireEvent.click(await row("Claude Desktop Changing…"));
    expect(screen.getByText("The last change didn't finish.")).toBeTruthy();
    const [button] = within(await screen.findByRole("list")).getAllByRole("button");
    expect(button).toHaveProperty("disabled", true);
  });

  it("asks before it stops running work, and Cancel leaves everything as it was", async () => {
    const server = fakeServer({
      "PUT changes": ({ body }) => ({
        ...(body as object),
        state: "needs_confirmation",
        sessions: 2,
        title: "Change Claude Desktop to Personal?",
        message: "Claude Desktop will quit and reopen. 2 Code sessions in it will stop.",
        confirm: "Quit and Reopen",
      }),
    });
    render(Page);
    await fireEvent.click(await row("Claude Desktop Work"));
    const personal = () => screen.getByRole("button", { name: "Personal Reopens Claude Desktop" });
    await fireEvent.click(personal());
    const dialog = await screen.findByRole("dialog", {
      name: "Change Claude Desktop to Personal?",
    });
    await fireEvent.click(within(dialog).getByRole("button", { name: "Cancel" }));
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(server.count("PUT changes")).toBe(1);

    await fireEvent.click(personal());
    await fireEvent.click(await screen.findByRole("button", { name: "Quit and Reopen" }));
    await waitFor(() => expect(server.count("PUT changes")).toBe(3));
    expect(server.requests.findLast(({ name }) => name === "PUT changes")!.body).toEqual({
      mac: "mac-1",
      app: "claudeApp",
      account_id: "claude:b",
      confirmed_sessions: 2,
    });
  });

  it("shows why a change failed until the next one", async () => {
    const states = ["failed", "running"];
    fakeServer({
      "PUT changes": ({ body }) => ({
        ...(body as object),
        state: states.shift(),
        message: "Quit it, then try again.",
      }),
    });
    render(Page);
    await fireEvent.click(await row("Claude Desktop Work"));
    await fireEvent.click(screen.getByRole("button", { name: "Personal Reopens Claude Desktop" }));
    expect((await screen.findByRole("alert")).textContent).toBe("Quit it, then try again.");
    const again = screen.getByRole("button", { name: "Personal Reopens Claude Desktop" });
    await waitFor(() => expect(again).toHaveProperty("disabled", false));
    await fireEvent.click(again);
    expect(await row("Claude Desktop Changing…")).toBeTruthy();
    expect(screen.queryByRole("alert")).toBeNull();
    expect(screen.getByRole("button", { name: "Personal Reopens Claude Desktop" })).toHaveProperty(
      "disabled",
      true,
    );
  });

  describe("of several Macs", () => {
    const both = (extra: object = {}) => {
      const { can_change, macs } = appsAnswer();
      return {
        can_change,
        macs: [...macs, { ...macs[0]!, id: "mac-2", name: "Mac mini", ...extra }],
      };
    };
    const region = (name: string) => screen.findByRole("region", { name });

    it("changes the Mac whose card it is and says so", async () => {
      const server = fakeServer({
        "GET apps": () => both(),
        "PUT changes": ({ body }) => ({
          ...(body as object),
          state: "needs_confirmation",
          sessions: 0,
          title: "Change Claude Desktop to Personal?",
          message: "Claude Desktop will quit and reopen.",
          confirm: "Quit and Reopen",
        }),
      });
      render(Page);
      const mini = within(await region("Mac mini"));
      await fireEvent.click(mini.getByRole("button", { name: "Claude Desktop Work" }));
      await fireEvent.click(mini.getByRole("button", { name: "Personal Reopens Claude Desktop" }));
      expect(
        await screen.findByText("On Mac mini: Claude Desktop will quit and reopen."),
      ).toBeTruthy();
      expect(server.requests.findLast(({ name }) => name === "PUT changes")!.body).toMatchObject({
        mac: "mac-2",
      });
    });

    it("shows one that is off as it was, without changing it", async () => {
      const last_seen_at = new Date(Date.now() - 3 * 3_600_000).toISOString();
      fakeServer({ "GET apps": () => both({ online: false, last_seen_at }) });
      render(Page);
      const mini = within(await region("Mac mini"));
      expect(mini.getByText("Last seen 3 hours ago")).toBeTruthy();
      await fireEvent.click(mini.getByRole("button", { name: "Claude Desktop Work" }));
      const items = mini.getAllByRole("listitem");
      expect(items.every((item) => within(item).queryByRole("button") === null)).toBe(true);
    });

    it("says when one hasn't reported yet", async () => {
      fakeServer({ "GET apps": () => both({ apps: [] }) });
      render(Page);
      expect(within(await region("Mac mini")).getByText(/hasn't reported/)).toBeTruthy();
    });

    it("names the Macs of the apps that use an account", async () => {
      window.history.replaceState(null, "", "/");
      fakeServer({ "GET apps": () => both() });
      render(Page);
      expect(
        await screen.findByRole("img", {
          name: "Used by Claude Desktop and Claude CLI on Test Mac, Claude Desktop and Claude CLI on Mac mini",
        }),
      ).toBeTruthy();
    });
  });
});
