import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { Refusal, appsAnswer, fakeServer, limitsAnswer, usageAnswer } from "./fake-server.js";
import { PageStore } from "./store.svelte.js";

const wait = (ms: number) => vi.advanceTimersByTimeAsync(ms);

const REQUEST = { mac: "mac-1", app: "claudeApp", account_id: "claude:b" };
const LOST = "CrossBar didn't say how this ended. Check which account is in use.";

function unreachable(): never {
  throw new TypeError("Load failed");
}

let store: PageStore;

beforeEach(() => {
  vi.useFakeTimers();
  localStorage.clear();
  store = new PageStore("Asia/Seoul");
});

afterEach(() => {
  store.pause();
  vi.useRealTimers();
  vi.unstubAllGlobals();
});

/** Answers in the given order, then with the last one again. */
function inTurn<T>(...answers: T[]): () => T {
  return () => (answers.length > 1 ? answers.shift()! : answers[0]!);
}

describe("limits", () => {
  it("asks for everything at once and passes on the time zone", async () => {
    const { requests } = fakeServer();
    await store.open();
    expect(requests.slice(0, 4).map(({ name }) => name)).toEqual([
      "GET limits",
      "GET apps",
      "GET limits/burn-rate",
      "POST limits/refresh",
    ]);
    expect(requests[0]!.url.searchParams.get("timezone")).toBe("Asia/Seoul");
    expect(requests[3]!.url.searchParams.get("timezone")).toBe("Asia/Seoul");
  });

  it("reads every 2 seconds while a refresh runs, then the rest once more", async () => {
    const server = fakeServer({
      "GET limits": inTurn(
        limitsAnswer(),
        limitsAnswer({ refreshing: true }),
        limitsAnswer({ updated_at: "2026-12-27T03:10:00Z" }),
      ),
      "POST limits/refresh": () => limitsAnswer({ refreshing: true }),
    });
    await store.open();
    expect(store.refreshing).toBe(true);
    await wait(1_900);
    expect(server.count("GET limits")).toBe(1);
    await wait(200);
    expect(server.count("GET limits")).toBe(2);
    expect(store.refreshing).toBe(true);
    expect(server.count("GET apps")).toBe(1);
    await wait(2_000);
    expect(store.refreshing).toBe(false);
    expect(store.limits!.updated_at).toBe("2026-12-27T03:10:00Z");
    expect(server.count("GET apps")).toBe(2);
    expect(server.count("GET limits/burn-rate")).toBe(2);
    await wait(60_000);
    expect(server.count("GET limits")).toBe(3);
  });

  it("stops reading a refresh that never ends", async () => {
    const running = () => limitsAnswer({ refreshing: true });
    const server = fakeServer({ "GET limits": running, "POST limits/refresh": running });
    await store.open();
    await wait(165_000);
    expect(store.refreshing).toBe(false);
    const reads = server.count("GET limits");
    expect(reads).toBeLessThanOrEqual(82);
    await wait(60_000);
    expect(server.count("GET limits")).toBe(reads);
  });

  it("drops an older answer that arrives after a newer one", async () => {
    let answerOld = (_: unknown): void => {};
    fakeServer({
      "GET limits": () => new Promise((resolve) => (answerOld = resolve)),
      "POST limits/refresh": () => limitsAnswer({ updated_at: "2026-12-27T03:10:00Z" }),
    });
    const opened = store.open();
    await wait(0);
    expect(store.limits!.updated_at).toBe("2026-12-27T03:10:00Z");
    answerOld(limitsAnswer({ updated_at: "2026-12-27T02:00:00Z" }));
    await opened;
    expect(store.limits!.updated_at).toBe("2026-12-27T03:10:00Z");
  });

  it("keeps stored limits that arrive after the refresh failed, and says that it did", async () => {
    let answerOld = (_: unknown): void => {};
    fakeServer({
      "GET limits": () => new Promise((resolve) => (answerOld = resolve)),
      "POST limits/refresh": () => new Refusal(500, "internal", "Something went wrong."),
    });
    const opened = store.open();
    await wait(0);
    answerOld(limitsAnswer());
    await opened;
    expect(store.limits!.accounts).toHaveLength(2);
    expect(store.limitsError).toBe("Something went wrong.");
  });

  it("does nothing while hidden, and refreshes on return but not twice", async () => {
    const server = fakeServer({
      "POST limits/refresh": () => limitsAnswer({ refreshing: true }),
    });
    await store.open();
    store.pause();
    const before = server.requests.length;
    await wait(60_000);
    expect(server.requests).toHaveLength(before);
    await store.resume();
    await store.resume();
    expect(server.count("POST limits/refresh")).toBe(2);
  });

  it("goes on reading a refresh after a short absence", async () => {
    const server = fakeServer({
      "POST limits/refresh": () => limitsAnswer({ refreshing: true }),
    });
    await store.open();
    store.pause();
    await wait(5_000);
    expect(server.count("GET limits")).toBe(1);
    await store.resume();
    await wait(2_000);
    expect(server.count("GET limits")).toBe(2);
    expect(server.count("POST limits/refresh")).toBe(1);
  });

  it("says that the Mac doesn't answer as long as any part of the page lacks its answer", async () => {
    fakeServer({ "GET apps": unreachable });
    await store.open();
    expect(store).toMatchObject({ unreachable: true, appsError: null });
    fakeServer();
    await store.resume();
    expect(store.unreachable).toBe(false);
  });

  it("tells no answer, an updated server and an unpaired phone apart", async () => {
    fakeServer({ "GET limits": unreachable });
    await store.loadLimits();
    expect(store).toMatchObject({ unreachable: true, limitsError: null });

    fakeServer({ "GET limits": () => new Refusal(404, "unknown_path", "Not found.") });
    await store.loadLimits();
    expect(store).toMatchObject({ unreachable: false, outdated: true, limitsError: null });

    fakeServer({ "GET limits": () => new Refusal(401, "not_paired", "Not connected.") });
    await store.loadLimits();
    expect(store).toMatchObject({ needsPairing: true, limitsError: null });
  });
});

describe("usage", () => {
  it("isn't read until it shows, then again after being hidden", async () => {
    const server = fakeServer();
    await store.open();
    expect(server.count("GET usage")).toBe(0);
    store.showTokens(true);
    store.showTokens(true);
    expect(server.count("GET usage")).toBe(1);
    store.showTokens(false);
    store.pause();
    await wait(11_000);
    await store.resume();
    expect(server.count("GET usage")).toBe(1);
    store.showTokens(true);
    store.pause();
    await wait(11_000);
    await store.resume();
    expect(server.count("GET usage")).toBe(3);
  });

  it("keeps the newest answer when an older one arrives after it", async () => {
    let answerOld = (_: unknown): void => {};
    const old = new Promise((resolve) => (answerOld = resolve));
    fakeServer({ "GET usage": inTurn<unknown>(old, usageAnswer("day")) });
    const first = store.loadUsage();
    await store.setPeriod("7d");
    answerOld(new Refusal(500, "internal", "Old error."));
    await first;
    expect(store.usage!.series.bucket).toBe("day");
    expect(store).toMatchObject({ usageError: null, usageLoading: false });
  });

  it("says that the Mac doesn't answer without touching the limits", async () => {
    fakeServer({ "GET usage": unreachable });
    await store.loadLimits();
    await store.loadUsage();
    expect(store).toMatchObject({ unreachable: false, usageError: null, limitsError: null });
    store.showTokens(true);
    expect(store.unreachable).toBe(true);
    expect(store.limits).not.toBeNull();
    store.showTokens(false);
    expect(store.unreachable).toBe(false);
  });

  it("isn't read again when its tab is back soon", async () => {
    const server = fakeServer();
    await store.open();
    store.showTokens(true);
    store.showTokens(false);
    store.showTokens(true);
    await wait(0);
    store.showTokens(false);
    store.showTokens(true);
    expect(server.count("GET usage")).toBe(1);
    store.showTokens(false);
    await wait(11_000);
    store.showTokens(true);
    expect(server.count("GET usage")).toBe(2);
  });

  it("tries again after a failure when its tab is back", async () => {
    const server = fakeServer({
      "GET usage": inTurn<unknown>(
        usageAnswer(),
        new Refusal(500, "internal", "Something went wrong."),
        usageAnswer("day"),
      ),
    });
    await store.open();
    store.showTokens(true);
    await wait(0);
    await store.setPeriod("30d");
    expect(store.usageError).not.toBeNull();
    store.showTokens(false);
    store.showTokens(true);
    await wait(0);
    expect(server.count("GET usage")).toBe(3);
    expect(store.usageError).toBeNull();
  });

  it("never leaves an answer under the name of what couldn't be read", async () => {
    fakeServer({
      "GET usage": ({ url }) =>
        url.searchParams.has("day")
          ? new Refusal(500, "internal", "Something went wrong.")
          : usageAnswer("day"),
    });
    await store.setPeriod("7d");
    const day = store.selectDay("2026-12-26");
    expect(store.usageIsOld).toBe(true);
    await day;
    expect(store).toMatchObject({ usage: null, usageError: "Something went wrong." });
    await store.selectDay(null);
    expect(store.usage!.series.bucket).toBe("day");
    await store.loadUsage();
    expect(store.usageIsOld).toBe(false);
  });

  it("reads a week's hours for the scale when a day opens, not at each step", async () => {
    const server = fakeServer();
    await store.setPeriod("30d");
    await store.selectDay("2026-12-25");
    await store.stepDay(-1);
    const weeks = server.requests.filter(({ url }) => url.searchParams.has("bucket"));
    expect(weeks.map(({ url }) => url.searchParams.get("period"))).toEqual(["7d"]);
    expect(store.weekUsage!.bucket).toBe("hour");
  });
});

describe("apps", () => {
  it.each(["success", "failure"])("keeps the latest error after an older %s", async (result) => {
    let answerOld = (_: unknown): void => {};
    const old = new Promise((resolve) => (answerOld = resolve));
    fakeServer({
      "GET apps": inTurn<unknown>(old, new Refusal(500, "internal", "Latest error."), appsAnswer()),
    });
    const first = store.loadApps();
    await store.loadApps();
    answerOld(result === "success" ? appsAnswer() : new Refusal(500, "internal", "Old error."));
    await first;
    expect(store.apps).toEqual(result === "success" ? appsAnswer() : null);
    expect(store.appsError).toBe("Latest error.");
    await store.loadApps();
    expect(store.appsError).toBeNull();
  });
});

describe("changing an account", () => {
  it("reads the change every second and shows the apps as they are after it", async () => {
    let done = false;
    const server = fakeServer({
      "PUT changes": ({ body }) => ({ ...(body as object), state: "waiting" }),
      "GET changes": inTurn<object>(
        { ...REQUEST, state: "running" },
        { ...REQUEST, state: "running" },
        { ...REQUEST, state: "done" },
      ),
      "GET apps": () => {
        done = store.changing === null;
        return appsAnswer();
      },
    });
    await store.change(REQUEST);
    expect(store.changing).toEqual(REQUEST);
    expect(server.requests[0]!.url.pathname).toMatch(/\/changes\/[0-9a-f]{8}-[0-9a-f-]{27}$/);
    expect(server.requests[0]!.body).toEqual(REQUEST);
    await store.change({ ...REQUEST, app: "claudeCode" });
    expect(server.count("PUT changes")).toBe(1);
    await wait(2_500);
    expect(store.changing).toEqual(REQUEST);
    await wait(1_000);
    expect(server.count("GET changes")).toBe(3);
    expect(server.count("GET apps")).toBe(1);
    // The row said "Changing…" until the new account was known.
    expect(done).toBe(false);
    expect(store).toMatchObject({ changing: null, changeError: null });
  });

  it("asks again when more work would stop by then, with a new id each time", async () => {
    const question = (sessions: number) => ({
      ...REQUEST,
      state: "needs_confirmation",
      sessions,
      title: "Change Claude Desktop to Personal?",
      message: `${sessions} Code sessions in it will stop.`,
      confirm: "Quit and Reopen",
    });
    const server = fakeServer({
      "PUT changes": inTurn<object>(question(2), question(3), { ...REQUEST, state: "done" }),
    });
    await store.change(REQUEST);
    expect(store.question!.message).toBe("2 Code sessions in it will stop.");
    store.confirmChange();
    await wait(0);
    expect(store.question!.message).toBe("3 Code sessions in it will stop.");
    store.confirmChange();
    await wait(0);
    expect(store).toMatchObject({ question: null, changing: null, changeError: null });

    const sent = server.requests.filter(({ name }) => name === "PUT changes");
    expect(sent.map(({ body }) => body)).toEqual([
      REQUEST,
      { ...REQUEST, confirmed_sessions: 2 },
      { ...REQUEST, confirmed_sessions: 3 },
    ]);
    expect(new Set(sent.map(({ url }) => url.pathname)).size).toBe(3);
  });

  it.each(["failed", "expired", "unknown"])("shows why a change %s", async (state) => {
    fakeServer({ "PUT changes": () => ({ ...REQUEST, state, message: "Because." }) });
    await store.change(REQUEST);
    expect(store.changeError).toEqual({ mac: "mac-1", app: "claudeApp", message: "Because." });
    expect(store.changing).toBeNull();
  });

  it("shows the server's sentence when it refuses", async () => {
    fakeServer({ "PUT changes": () => new Refusal(409, "busy", "Already being changed.") });
    await store.change(REQUEST);
    expect(store.changeError!.message).toBe("Already being changed.");
  });

  it("sends the same id once more when the first got no answer", async () => {
    const answers = [unreachable, () => ({ ...REQUEST, state: "done" })];
    const server = fakeServer({ "PUT changes": () => answers.shift()!() });
    const changed = store.change(REQUEST);
    await wait(2_000);
    await changed;
    expect(server.count("PUT changes")).toBe(2);
    const [first, second] = server.requests;
    expect(second!.url.pathname).toBe(first!.url.pathname);
    expect(store).toMatchObject({ changing: null, changeError: null });
  });

  it("doesn't send it again after the phone was locked, but asks how it went", async () => {
    const server = fakeServer({
      "PUT changes": unreachable,
      "GET changes": () => ({ ...REQUEST, state: "done" }),
    });
    const changed = store.change(REQUEST);
    await wait(100);
    vi.setSystemTime(Date.now() + 60_000);
    await wait(2_000);
    await changed;
    await wait(0);
    expect(server.count("PUT changes")).toBe(1);
    expect(server.count("GET changes")).toBe(1);
    expect(store.changing).toBeNull();
  });

  it("takes a change the server doesn't know for unknown", async () => {
    fakeServer({
      "PUT changes": () => ({ ...REQUEST, state: "running" }),
      "GET changes": () => new Refusal(404, "not_found", "Not found."),
    });
    await store.change(REQUEST);
    await wait(1_000);
    expect(store.changeError!.message).toBe(LOST);
  });

  it("goes on for 3.5 minutes when reading it fails", async () => {
    const server = fakeServer({
      "PUT changes": () => ({ ...REQUEST, state: "running" }),
      "GET changes": unreachable,
    });
    await store.change(REQUEST);
    await wait(205_000);
    expect(store.changing).not.toBeNull();
    await wait(10_000);
    expect(store.changing).toBeNull();
    expect(store.changeError!.message).toBe(LOST);
    expect(server.count("PUT changes")).toBe(1);
  });

  it("goes on reading after the page was hidden", async () => {
    const server = fakeServer({
      "PUT changes": () => ({ ...REQUEST, state: "running" }),
      "GET changes": () => ({ ...REQUEST, state: "done" }),
    });
    await store.change(REQUEST);
    store.pause();
    await wait(30_000);
    expect(server.count("GET changes")).toBe(0);
    await store.resume();
    await wait(0);
    expect(server.count("GET changes")).toBe(1);
    expect(store.changing).toBeNull();
  });

  it("asks for a code when the phone was removed meanwhile", async () => {
    fakeServer({ "PUT changes": () => new Refusal(401, "not_paired", "Not connected.") });
    await store.change(REQUEST);
    expect(store).toMatchObject({ needsPairing: true, changing: null, changeError: null });
  });
});
