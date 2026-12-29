import { render, screen, within } from "@testing-library/svelte";
import type { ComponentProps } from "svelte";
import { describe, expect, it } from "vitest";
import type { LimitsAccount } from "./api.js";
import { buildProviders } from "./limits.js";
import LimitsCard from "./LimitsCard.svelte";

const NOW = Date.parse("2026-12-11T00:00:00Z");
const iso = (hours: number) => new Date(NOW + hours * 3_600_000).toISOString();

/** The card as the page shows it, with a history that never arrives. */
const show = (
  props: Pick<ComponentProps<typeof LimitsCard>, "provider"> &
    Partial<ComponentProps<typeof LimitsCard>>,
) =>
  render(LimitsCard, {
    timezone: "UTC",
    loadHistory: () => new Promise<never>(() => {}),
    ...props,
  });

function account(
  id: string,
  displayName: string,
  resources: LimitsAccount["resources"],
  extra: Partial<LimitsAccount> = {},
): LimitsAccount {
  return {
    account_id: id,
    provider_kind: id.split(":")[0]!,
    provider_name: id.startsWith("codex") ? "ChatGPT" : "Claude",
    display_name: displayName,
    fetched_at: iso(-0.1),
    stale: false,
    resources,
    ...extra,
  };
}

const session = (used: number, resetsInHours?: number) => ({
  kind: "consumption",
  unit: "percent",
  used,
  limit: 100,
  windowSeconds: 18000,
  ...(resetsInHours === undefined ? {} : { resetsAt: iso(resetsInHours) }),
});

const weekly = (used: number, todayDelta?: number) => ({
  kind: "consumption",
  unit: "percent",
  used,
  limit: 100,
  windowSeconds: 604800,
  resetsAt: iso(78),
  ...(todayDelta === undefined ? {} : { today_delta: todayDelta }),
});

function cardFor(accounts: LimitsAccount[]) {
  const [provider] = buildProviders(accounts, NOW);
  return provider!;
}

describe("LimitsCard", () => {
  const chatgpt = cardFor([
    account(
      "codex:personal",
      "Personal",
      {
        session: session(12, 4),
        weekly: weekly(92, 21),
        credits: { kind: "balance", unit: "credits", available: 821 },
      },
      { plan: "Pro" },
    ),
    account("codex:work", "Business work", { session: session(4, 4.8) }, { plan: "Business" }),
  ]);

  it("shows the provider by its product name with each account and plan", () => {
    show({ provider: chatgpt });
    const card = screen.getByRole("region", { name: "ChatGPT limits" });
    expect(within(card).getByRole("heading", { name: "ChatGPT" })).toBeTruthy();
    expect(within(card).getByText("Personal")).toBeTruthy();
    expect(within(card).getByText("Pro")).toBeTruthy();
    expect(within(card).getByText("Business work")).toBeTruthy();
    expect(within(card).getByText("Business")).toBeTruthy();
  });

  it("keeps the reported order of the accounts", () => {
    show({ provider: chatgpt });
    const names = screen.getAllByText(/^(Personal|Business work)$/).map((el) => el.textContent);
    expect(names).toEqual(["Personal", "Business work"]);
  });

  it("draws percent, reset time, today's change and the balance of each row", () => {
    show({ provider: chatgpt });
    expect(screen.getByText("92%")).toBeTruthy();
    expect(screen.getByText("12%")).toBeTruthy();
    expect(screen.getByText("+21% today")).toBeTruthy();
    expect(screen.getByText("3d 6h")).toBeTruthy();
    expect(screen.getByText("Credits")).toBeTruthy();
    expect(screen.getByText("821")).toBeTruthy();
  });

  it("colors a row's filled ticks by severity", () => {
    const { container } = show({ provider: chatgpt });
    const bars = [...container.querySelectorAll<HTMLElement>(".bar")];
    // Rows in order: personal session 12%, weekly 92%, work session 4%.
    expect(bars[0]!.style.getPropertyValue("--tick-color")).toBe("var(--am-tick-on)");
    expect(bars[1]!.style.getPropertyValue("--tick-color")).toBe("var(--am-hot)");
  });

  it("fills 28 of 30 ticks for 92% and marks how far the window has run", () => {
    const { container } = show({ provider: chatgpt });
    const weeklyBar = container.querySelectorAll<HTMLElement>(".bar")[1]!;
    expect(weeklyBar.querySelectorAll(".tick")).toHaveLength(30);
    expect(weeklyBar.querySelectorAll(".tick.on")).toHaveLength(28);
    // 78 of 168 hours remain, so 53.6% of the week has passed.
    const left = weeklyBar.querySelector<HTMLElement>(".pace")!.style.left;
    expect(left).toMatch(/^calc\(53\.5\d*% - 1px\)$/);
  });

  it("shows what is left, with severity still judged by what is used", () => {
    const { container } = show({ provider: chatgpt, view: "left" });
    expect(screen.getByText("8%")).toBeTruthy();
    expect(screen.getByText("−21% today")).toBeTruthy();
    const weeklyBar = container.querySelectorAll<HTMLElement>(".bar")[1]!;
    expect(weeklyBar.querySelectorAll(".tick.on")).toHaveLength(2);
    expect(weeklyBar.style.getPropertyValue("--tick-color")).toBe("var(--am-hot)");
    expect(weeklyBar.querySelector<HTMLElement>(".pace")!.style.left).toMatch(
      /^calc\(46\.4\d*% - 1px\)$/,
    );
  });

  describe("fields the provider did not report", () => {
    const sparse = cardFor([
      account("claude:a", "Solo", { session: session(10), weekly: weekly(30) }),
    ]);

    it("draws no pace marker, countdown or plan badge instead of zeros", () => {
      const { container } = show({ provider: sparse });
      const sessionBar = container.querySelectorAll<HTMLElement>(".bar")[0]!;
      expect(sessionBar.querySelector(".pace")).toBeNull();
      const sessionRow = sessionBar.parentElement!;
      expect(within(sessionRow).getByText("10%")).toBeTruthy();
      expect(sessionRow.querySelector(".reset")!.textContent!.trim()).toBe("–");
      expect(container.querySelector(".today")).toBeNull();
      expect(container.querySelectorAll(".badge")).toHaveLength(0);
    });
  });

  it("marks a stale account quietly and drops its today line", () => {
    const stale = cardFor([
      account("claude:a", "Old", { weekly: weekly(47, 12) }, { stale: true }),
    ]);
    const { container } = show({ provider: stale });
    expect(screen.getByText("stale")).toBeTruthy();
    expect(container.querySelector(".today")).toBeNull();
    const bar = container.querySelector<HTMLElement>(".bar")!;
    expect(bar.style.getPropertyValue("--tick-color")).toBe("var(--am-tick-off)");
  });

  describe("refresh status", () => {
    const antigravity = cardFor([
      account("antigravity:1", "Studio", {
        gemini_5h: session(40, 1.1),
        weekly: weekly(18, 9),
      }),
    ]);

    it("has no refresh button of its own", () => {
      show({ provider: antigravity, refreshing: true });
      expect(screen.queryByRole("button", { name: /refresh/i })).toBeNull();
    });

    it("keeps the stored readings and says an update is running", () => {
      const { container } = show({ provider: antigravity, refreshing: true });
      expect(screen.getByText("Updating")).toBeTruthy();
      const rows = [...container.querySelectorAll(".row")];
      expect(rows).toHaveLength(2);
      for (const row of rows) {
        expect(row.querySelector(".reset")!.textContent!.trim()).not.toBe("–");
        expect(row.querySelector(".pace")).not.toBeNull();
      }
    });

    it("shows no status while idle", () => {
      show({ provider: chatgpt });
      expect(screen.queryByText("Updating")).toBeNull();
    });
  });

  it("says why an account has no new readings", () => {
    show({
      provider: cardFor([
        account("claude:a", "Work", {}, { problem: "Sign in again to read usage." }),
      ]),
    });
    expect(screen.getByText("Sign in again to read usage.")).toBeTruthy();
  });

  describe("the account an app uses", () => {
    const usedBy = new Map([["claude:a", "Claude Desktop and Claude CLI"]]);
    const work = account("claude:a", "Work", { session: session(95, 1) });
    const home = account("claude:b", "Home", { session: session(10, 3) });
    const marks = () =>
      screen.queryAllByRole("img", { name: "Used by Claude Desktop and Claude CLI" });

    it("is marked where the provider has several", () => {
      show({ provider: cardFor([work, home]), usedBy });
      expect(marks()).toHaveLength(1);
    });

    it("isn't marked where it is the only one", () => {
      show({ provider: cardFor([work]), usedBy });
      expect(marks()).toHaveLength(0);
    });
  });
});
