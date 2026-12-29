import { describe, expect, it } from "vitest";
import { accountsLeft } from "./accounts.js";
import type { LimitsAccount } from "./api.js";
import {
  buildProviders,
  buildRows,
  consumptionPercent,
  distributeColumns,
  elapsedPercent,
  filledTicks,
  formatReset,
  resourceLabel,
  severity,
  type MeterRow,
} from "./limits.js";

const NOW = Date.parse("2026-12-11T00:00:00Z");
const HOUR = 3_600_000;
const iso = (offsetMs: number) => new Date(NOW + offsetMs).toISOString();

function account(
  id: string,
  displayName: string,
  resources: LimitsAccount["resources"],
  extra: Partial<LimitsAccount> = {},
): LimitsAccount {
  return {
    account_id: id,
    provider_kind: id.split(":")[0]!,
    provider_name: `The ${id.split(":")[0]}`,
    display_name: displayName,
    fetched_at: iso(-60_000),
    stale: false,
    resources,
    ...extra,
  };
}

describe("severity", () => {
  it.each([
    [0, "ok"],
    [69.5, "ok"],
    [69.6, "warn"],
    [70, "warn"],
    [89.5, "warn"],
    [89.9, "hot"],
    [90, "hot"],
    [120, "hot"],
  ] as const)("%s percent is %s", (percent, want) => {
    expect(severity(percent)).toBe(want);
  });
});

describe("accountsLeft", () => {
  it("summarizes Antigravity session and weekly limits", () => {
    const left = accountsLeft([
      account("antigravity:a", "Work", {
        geminiSession: { kind: "consumption", unit: "percent", used: 10 },
        geminiWeekly: { kind: "consumption", unit: "percent", used: 20 },
        nonGeminiSession: { kind: "consumption", unit: "percent", used: 30 },
        nonGeminiWeekly: { kind: "consumption", unit: "percent", used: 40 },
        argonWeekly: { kind: "consumption", unit: "percent", used: 50 },
      }),
    ]);
    expect(left.get("antigravity:a")).toBe(
      "Gemini Session 90% left · Gemini Weekly 80% left · Other Session 70% left · Other Weekly 60% left",
    );
  });
});

describe("resourceLabel", () => {
  it.each([
    ["session", "Session"],
    ["weekly", "Weekly"],
    ["gemini_5h", "Gemini 5h"],
    ["opusWeekly", "Opus Weekly"],
    ["nonGeminiSession", "Other Session"],
    ["nonGeminiWeekly", "Other Weekly"],
    ["extra-usage", "Extra Usage"],
  ])("%s reads %s", (key, want) => {
    expect(resourceLabel(key)).toBe(want);
  });
});

describe("consumptionPercent", () => {
  it("divides used by limit when both are reported", () => {
    expect(consumptionPercent({ kind: "consumption", unit: "usd", used: 30, limit: 120 })).toBe(25);
  });

  it("takes used as the percent for a percent unit without a limit", () => {
    expect(consumptionPercent({ kind: "consumption", unit: "percent", used: 42 })).toBe(42);
  });

  it("does not invent a value when nothing usable is reported", () => {
    expect(consumptionPercent({ kind: "consumption", unit: "tokens" })).toBeUndefined();
    expect(
      consumptionPercent({ kind: "consumption", used: 5, limit: 0, unit: "tokens" }),
    ).toBeUndefined();
  });
});

describe("elapsedPercent", () => {
  it("is the share of the window already past", () => {
    // A 5 hour window that resets in 1h12m is 76% through.
    expect(elapsedPercent(iso(1.2 * HOUR), 18000, NOW)).toBeCloseTo(76);
  });

  it("is undefined without a window or reset time", () => {
    expect(elapsedPercent(undefined, 18000, NOW)).toBeUndefined();
    expect(elapsedPercent(iso(HOUR), undefined, NOW)).toBeUndefined();
    expect(elapsedPercent(iso(HOUR), 0, NOW)).toBeUndefined();
  });

  it("is undefined once the reset time has passed", () => {
    expect(elapsedPercent(iso(-HOUR), 18000, NOW)).toBeUndefined();
  });

  it("stays at 0 when the window has not begun", () => {
    expect(elapsedPercent(iso(10 * HOUR), 18000, NOW)).toBe(0);
  });
});

describe("formatReset", () => {
  it.each([
    [1.2 * HOUR, "1h 12m"],
    [3 * 24 * HOUR + 6.5 * HOUR, "3d 6h"],
    [5 * 24 * HOUR, "5d 0h"],
    [42 * 60_000, "42m"],
    [30_000, "<1m"],
  ])("%s ms ahead reads %s", (offset, want) => {
    expect(formatReset(iso(offset), NOW)).toBe(want);
  });

  it("has nothing to show for a past, missing or malformed time", () => {
    expect(formatReset(iso(-1000), NOW)).toBeUndefined();
    expect(formatReset(undefined, NOW)).toBeUndefined();
    expect(formatReset("soon", NOW)).toBeUndefined();
  });
});

describe("filledTicks", () => {
  it.each([
    [0, 0],
    [47, 14],
    [82, 25],
    [100, 30],
    [150, 30],
    [-5, 0],
  ])("%s percent fills %s of 30 ticks", (percent, want) => {
    expect(filledTicks(percent)).toBe(want);
  });
});

describe("buildRows", () => {
  it.each([
    [1, "1 reset"],
    [2, "2 resets"],
  ])("%s available reads %s", (available, want) => {
    const [row] = buildRows(
      { rateLimitResets: { kind: "balance", unit: "resets", available } },
      NOW,
    );
    expect(row).toMatchObject({ label: "Rate Limit Resets", value: want });
  });

  it("takes the app's name for a limit and makes one from the key without it", () => {
    const rows = buildRows(
      {
        autoUsage: { kind: "consumption", unit: "percent", used: 10, limit: 100 },
        apiUsage: { kind: "consumption", unit: "percent", used: 20, limit: 100 },
        credits: { kind: "balance", unit: "credits", available: 821 },
      },
      NOW,
      { autoUsage: "Build Models", credits: "Extra Usage" },
    );
    expect(rows.map((row) => row.label)).toEqual(["Api Usage", "Build Models", "Extra Usage"]);
    // Under another name the unit still says what the number counts.
    expect(rows.at(-1)).toMatchObject({ value: "821 credits" });
  });

  const resources = {
    credits: { kind: "balance", unit: "credits", available: 1821 },
    weekly: {
      kind: "consumption",
      unit: "percent",
      used: 47,
      limit: 100,
      resetsAt: iso(78 * HOUR),
      windowSeconds: 604800,
      today_delta: 12,
    },
    session: {
      kind: "consumption",
      unit: "percent",
      used: 82,
      limit: 100,
      resetsAt: iso(1.2 * HOUR),
      windowSeconds: 18000,
    },
    empty: { kind: "consumption", unit: "percent" },
  };

  it("lists meters shortest window first, then values, and drops resources with nothing reported", () => {
    const rows = buildRows(resources, NOW);
    expect(rows.map((row) => row.label)).toEqual(["Session", "Weekly", "Credits"]);
  });

  it("fills a meter from what the provider reported", () => {
    const [session, weekly] = buildRows(resources, NOW) as MeterRow[];
    expect(session).toMatchObject({
      percent: 82,
      severity: "warn",
      reset: "1h 12m",
      todayDelta: undefined,
    });
    expect(session!.pace).toBeCloseTo(76);
    expect(weekly).toMatchObject({ percent: 47, severity: "ok", reset: "3d 6h", todayDelta: 12 });
  });

  it("shows a balance as a formatted value", () => {
    const rows = buildRows(resources, NOW);
    expect(rows[2]).toEqual({ kind: "value", key: "credits", label: "Credits", value: "1,821" });
  });

  it("shows dollars as an amount of money", () => {
    const [row] = buildRows({ balance: { kind: "balance", unit: "usd", available: 1012.5 } }, NOW);
    expect(row).toMatchObject({ kind: "value", value: "$1,012.50" });
  });

  it.each([
    ["eur", 12.5, "€12.50"],
    ["count", 12, "12"],
    ["count", 0, "0"],
    ["hours", 2, "2 hours"],
  ] as const)("formats extra usage in %s for %s", (unit, used, value) => {
    const [row] = buildRows({ extraUsage: { kind: "consumption", unit, used } }, NOW);
    expect(row).toMatchObject({ kind: "value", value });
  });

  it("hides zero reset and credit balances while keeping other zero values", () => {
    const rows = buildRows(
      {
        rateLimitResets: { kind: "balance", unit: "resets", available: 0 },
        credits: { kind: "balance", unit: "credits", available: 0 },
        purchasedCredits: { kind: "balance", unit: "usd", available: 0 },
        session: { kind: "consumption", unit: "percent", used: 0 },
        requests: { kind: "balance", unit: "calls", available: 0 },
      },
      NOW,
    );
    expect(rows.map((row) => row.key)).toEqual(["session", "requests"]);

    const nonzero = buildRows(
      {
        rateLimitResets: { kind: "balance", unit: "resets", available: 1 },
        credits: { kind: "balance", unit: "credits", available: 2 },
      },
      NOW,
    );
    expect(nonzero.map((row) => row.key)).toEqual(["credits", "rateLimitResets"]);

    const usedUp = buildRows(
      { reviewCredits: { kind: "balance", unit: "credits", available: 0, limit: 100 } },
      NOW,
    );
    expect(usedUp).toMatchObject([{ value: "0 credits" }]);
  });

  it("leaves out the reset and pace a provider did not report instead of zeroing them", () => {
    const [row] = buildRows(
      { session: { kind: "consumption", unit: "percent", used: 10 } },
      NOW,
    ) as MeterRow[];
    expect(row!.percent).toBe(10);
    expect(row!.reset).toBeUndefined();
    expect(row!.pace).toBeUndefined();
    expect(row!.todayDelta).toBeUndefined();
  });

  it("appends a unit that the label does not already say", () => {
    const [row] = buildRows({ requests: { kind: "balance", unit: "calls", available: 12 } }, NOW);
    expect(row).toMatchObject({ kind: "value", value: "12 calls" });
  });
});

describe("buildProviders", () => {
  const session = (used: number) => ({
    session: { kind: "consumption", unit: "percent", used, limit: 100 },
  });

  it("orders providers Claude, ChatGPT, Antigravity, then the rest by kind", () => {
    const providers = buildProviders(
      ["zai:1", "antigravity:1", "codex:1", "amp:1", "claude:1"].map((id) =>
        account(id, "Work", session(1)),
      ),
      NOW,
    );
    expect(providers.map((p) => p.name)).toEqual([
      "The claude",
      "The codex",
      "The antigravity",
      "The amp",
      "The zai",
    ]);
  });

  it("preserves the reported account order and keeps plan and stale flags", () => {
    const [claude] = buildProviders(
      [
        account("claude:low", "Low", session(23), { plan: "Team" }),
        account("claude:high", "High", session(82), { stale: true }),
      ],
      NOW,
    );
    expect(claude!.accounts.map((a) => a.name)).toEqual(["Low", "High"]);
    expect(claude!.accounts[0]).toMatchObject({ stale: false, plan: "Team" });
    expect(claude!.accounts[1]).toMatchObject({ stale: true, plan: undefined });
  });

  it("drops an account with nothing to show, but keeps one that says why", () => {
    const providers = buildProviders(
      [
        account("claude:1", "Empty", {}),
        account("codex:1", "Signed out", {}, { problem: "Sign in again to read usage." }),
      ],
      NOW,
    );
    expect(providers.map((p) => p.kind)).toEqual(["codex"]);
    expect(providers[0]!.accounts[0]).toMatchObject({
      rows: [],
      problem: "Sign in again to read usage.",
    });
  });
});

describe("distributeColumns", () => {
  const rows = (n: number) =>
    Object.fromEntries(
      Array.from({ length: n }, (_, i) => [
        `window${i}`,
        { kind: "consumption", unit: "percent", used: 1, limit: 100 },
      ]),
    );

  it("puts each card in the shortest column so both stay balanced", () => {
    const providers = buildProviders(
      [
        account("claude:1", "Work", rows(2)),
        account("claude:2", "Work", rows(2)),
        account("codex:1", "Work", rows(3)),
        account("codex:2", "Work", rows(2)),
        account("antigravity:1", "Work", rows(2)),
      ],
      NOW,
    );
    const columns = distributeColumns(providers, 2);
    expect(columns.map((column) => column.map((p) => p.name))).toEqual([
      ["The claude", "The antigravity"],
      ["The codex"],
    ]);
  });

  it("keeps a single column in provider order", () => {
    const providers = buildProviders(
      [account("claude:1", "Work", rows(1)), account("codex:1", "Work", rows(1))],
      NOW,
    );
    expect(distributeColumns(providers, 1).map((c) => c.map((p) => p.name))).toEqual([
      ["The claude", "The codex"],
    ]);
  });
});
