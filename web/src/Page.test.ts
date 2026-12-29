import { fireEvent, render, screen, waitFor, within } from "@testing-library/svelte";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Refusal, appsAnswer, fakeServer, limitsAnswer, usageAnswer } from "./fake-server.js";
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
    await fireEvent.keyDown(screen.getByRole("tab", { name: "Limits" }), { key: "ArrowLeft" });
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

  it("shows all of it without tabs on a wide screen, Tokens above the accounts", async () => {
    stubWideScreen();
    const server = fakeServer();
    render(Page);
    const accounts = await card();
    const tokens = await screen.findByRole("region", { name: "Tokens" });
    expect(tokens.compareDocumentPosition(accounts)).toBe(Node.DOCUMENT_POSITION_FOLLOWING);
    expect(await screen.findByRole("region", { name: "Claude limits" })).toBeTruthy();
    expect(screen.queryByRole("tablist")).toBeNull();
    expect(server.count("GET usage")).toBe(1);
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
    const text = "No accounts to show. Add or enable one in CrossBar on your Mac.";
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

describe("tokens", () => {
  const tokens = () => screen.getByRole("region", { name: "Tokens" });
  const open = async () => fireEvent.click(await screen.findByRole("tab", { name: "Tokens" }));
  const bars = (chart: string) =>
    within(screen.getByRole("group", { name: chart })).getAllByRole("button");

  it("reads the usage only when its tab shows, and again on Refresh all", async () => {
    const server = fakeServer();
    const store = new PageStore("Asia/Seoul");
    render(Page, { store });
    await waitFor(() => expect(store.refreshing).toBe(false));
    await screen.findByRole("region", { name: "Claude limits" });
    expect(server.count("GET usage")).toBe(0);
    await open();
    expect(await screen.findByText("38.4")).toBeTruthy();
    expect(server.count("GET usage")).toBe(1);
    expect(screen.queryByRole("button", { name: "Left" })).toBeNull();
    await fireEvent.click(screen.getByRole("button", { name: "Refresh all" }));
    await waitFor(() => expect(server.count("GET usage")).toBe(2));
  });

  it("opens from the address with a chip per tool used and the models ranked", async () => {
    window.history.replaceState(null, "", "/?tab=tokens");
    const server = fakeServer();
    render(Page, { store: new PageStore("Asia/Seoul") });
    expect(await screen.findByText("38.4")).toBeTruthy();
    expect(server.count("GET usage")).toBe(1);
    expect(
      Object.fromEntries(server.requests.find((r) => r.name === "GET usage")!.url.searchParams),
    ).toEqual({ timezone: "Asia/Seoul", period: "24h" });
    expect(tokens().querySelector(".small")!.textContent).toBe("$41.20");
    const chips = [...tokens().querySelectorAll(".chip-name")].map((chip) =>
      chip.textContent!.trim(),
    );
    expect(chips).toEqual(["Claude Code", "Codex"]);
    const models = within(screen.getByRole("region", { name: "By model" })).getAllByRole(
      "listitem",
    );
    expect(models.map((item) => item.textContent!.replace(/\s+/g, " ").trim())).toEqual([
      "Opus 5.5 62.5% 24.0M",
      "GPT-6.1 Sol 37.5% 14.4M",
    ]);

    await fireEvent.click(screen.getByRole("button", { name: "Cost" }));
    expect(screen.getByText("$34.00", { selector: ".value" })).toBeTruthy();
    expect(server.count("GET usage")).toBe(1);
  });

  it("selects an hour from its bar and moves with the arrow keys", async () => {
    fakeServer();
    render(Page);
    await open();
    await screen.findByText("38.4");
    const hour = screen.getByRole("button", { name: "14:00 – 15:00, 19.2M" });
    await fireEvent.click(hour);
    expect(screen.getByRole("status").textContent).toContain("Opus 5.5");
    expect(screen.getByRole("button", { name: "15:00 – 16:00, 19.2M" }).className).toContain(
      "faded",
    );
    await fireEvent.keyDown(hour, { key: "ArrowRight" });
    expect(screen.getByRole("status").textContent).toContain("15:00 – 16:00");
    await fireEvent.keyDown(hour, { key: "End" });
    expect(screen.queryByRole("status")).toBeNull();
    expect(bars("Usage by hour").at(-1)!.getAttribute("aria-label")).toBe(
      "23:00 – 24:00, no usage",
    );
  });

  it("goes into a day from 7 days, steps between days and back", async () => {
    vi.useFakeTimers({ toFake: ["Date"] });
    vi.setSystemTime(new Date("2026-12-27T03:00:00Z"));
    const server = fakeServer();
    const store = new PageStore("Asia/Seoul");
    render(Page, { store });
    await open();
    await fireEvent.click(screen.getByRole("button", { name: "7d" }));
    await screen.findByRole("group", { name: "Usage by day" });
    await fireEvent.click(bars("Usage by day")[6]!);
    expect(await screen.findByText("Today")).toBeTruthy();
    await screen.findByRole("group", { name: "Usage by hour" });
    // The keyboard goes on from the way back, and from the day after it.
    const back = screen.getByRole("button", { name: "Back to days" });
    expect(document.activeElement).toBe(back);
    const bar = bars("Usage by hour")[0];
    expect(screen.getByRole("button", { name: "Next day" })).toHaveProperty("disabled", true);
    await fireEvent.click(screen.getByRole("button", { name: "Previous day" }));
    expect(screen.getByText("Yesterday")).toBeTruthy();
    await fireEvent.click(screen.getByRole("button", { name: "Previous day" }));
    expect(screen.getByText("2026/12/25 Fri")).toBeTruthy();
    await waitFor(() => expect(store.usageIsOld).toBe(false));
    expect(bars("Usage by hour")[0]).toBe(bar);
    await fireEvent.click(back);
    expect(screen.queryByRole("button", { name: "Previous day" })).toBeNull();
    await screen.findByRole("group", { name: "Usage by day" });
    await waitFor(() => expect(document.activeElement).toBe(bars("Usage by day")[4]));
    const asked = server.requests
      .filter((r) => r.name === "GET usage" && !r.url.searchParams.has("bucket"))
      .map((r) => r.url.searchParams.get("day") ?? r.url.searchParams.get("period"));
    expect(asked).toEqual(["24h", "7d", "2026-12-27", "2026-12-26", "2026-12-25", "7d"]);
    vi.useRealTimers();
  });

  it("dims what it showed before until the answer arrives, and opens no day of it", async () => {
    let answer = (_: unknown): void => {};
    const last24Hours = new Promise((resolve) => (answer = resolve));
    const server = fakeServer({
      "GET usage": ({ url }) =>
        url.searchParams.get("period") === "24h" && server.count("GET usage") > 1
          ? last24Hours
          : usageAnswer("day"),
    });
    const { container } = render(Page);
    const dimmed = () => [...container.querySelectorAll(".old")].map((e) => e.classList[0]);
    await open();
    await fireEvent.click(await screen.findByRole("button", { name: "7d" }));
    await waitFor(() => expect(dimmed()).toEqual([]));
    await fireEvent.click(screen.getByRole("button", { name: "24h" }));
    expect(dimmed()).toHaveLength(4);
    await fireEvent.click(bars("Usage by day")[6]!);
    expect(screen.queryByRole("button", { name: "Back to days" })).toBeNull();
    answer(usageAnswer());
    await screen.findByRole("group", { name: "Usage by hour" });
    expect(dimmed()).toEqual([]);
  });

  it("draws every day on the scale of the week, and leaves the focus where it went", async () => {
    let answer = (_: unknown): void => {};
    let days: unknown = usageAnswer("day");
    const quiet = usageAnswer();
    for (const bucket of quiet.buckets) {
      bucket.models = bucket.models.map((model) => ({ ...model, tokens: model.tokens / 2 }));
    }
    fakeServer({
      "GET usage": ({ url: { searchParams } }) =>
        searchParams.has("day") ? quiet : searchParams.has("bucket") ? usageAnswer() : days,
    });
    const store = new PageStore();
    const { container } = render(Page, { store });
    const axis = () => container.querySelector(".y span")!.textContent;
    await open();
    await fireEvent.click(await screen.findByRole("button", { name: "7d" }));
    await waitFor(() => expect(store.usage?.query).toMatchObject({ period: "7d" }));
    await fireEvent.click(bars("Usage by day")[5]!);
    await screen.findByRole("group", { name: "Usage by hour" });
    await waitFor(() => expect(axis()).toBe("20M"));

    days = new Promise((resolve) => (answer = resolve));
    await fireEvent.click(screen.getByRole("button", { name: "Back to days" }));
    expect(axis()).toBe("20M");
    const cost = screen.getByRole("button", { name: "Cost" });
    cost.focus();
    answer(usageAnswer("day"));
    await screen.findByRole("group", { name: "Usage by day" });
    await new Promise((resolve) => setTimeout(resolve));
    expect(document.activeElement).toBe(cost);
  });

  it.each([23, 25])("draws a day of %i hours", async (hours) => {
    const day = usageAnswer();
    const buckets = Array.from({ length: hours }, (_, i) => day.buckets[i % 24]!);
    fakeServer({ "GET usage": () => ({ ...day, buckets }) });
    render(Page);
    await open();
    await screen.findByText("38.4");
    expect(bars("Usage by hour")).toHaveLength(hours);
  });

  it("keeps the limits when the usage can't be read, and tries again", async () => {
    let answer: unknown = new Refusal(500, "internal", "Something went wrong.");
    fakeServer({ "GET usage": () => answer });
    render(Page);
    await open();
    const notice = await screen.findByRole("alert");
    expect(notice.textContent).toContain("Couldn't load token usage. Something went wrong.");
    answer = usageAnswer();
    await fireEvent.click(within(notice).getByRole("button", { name: "Retry" }));
    expect(await screen.findByText("38.4")).toBeTruthy();
    expect(screen.queryByRole("alert")).toBeNull();
    await fireEvent.click(screen.getByRole("tab", { name: "Limits" }));
    expect(screen.getByRole("region", { name: "Claude limits" })).toBeTruthy();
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
