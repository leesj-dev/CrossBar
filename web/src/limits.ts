// Pure view logic for the Limits tab: turns the limits answer into the rows the
// cards draw. A figure the provider didn't report is left out, never read as zero.

import type { LimitResource, LimitsAccount } from "./api.js";

/** Number of ticks in a usage bar. */
export const TICK_COUNT = 30;

export type Severity = "ok" | "warn" | "hot";

/** Whether limits read as the share already used or the share still left. */
export type LimitView = "used" | "left";

/** A used percent as the view shows it; usage past the limit leaves 0. */
export function viewPercent(used: number, view: LimitView): number {
  return view === "left" ? Math.max(0, 100 - used) : used;
}

/** Percent used at which a bar turns the warning color. */
export const WARN_PERCENT = 70;
/** Percent used at which a bar turns the alert color. */
export const HOT_PERCENT = 90;

export function severity(percent: number): Severity {
  // The app rounds the remaining share before comparing it with the thresholds.
  percent = 100 - Math.round(100 - percent);
  if (percent >= HOT_PERCENT) return "hot";
  if (percent >= WARN_PERCENT) return "warn";
  return "ok";
}

/**
 * A resource key as a row label: "session" and "weekly" read as Session and
 * Weekly, other keys are title-cased word by word ("gemini_5h" becomes
 * "Gemini 5h", "opusWeekly" becomes "Opus Weekly").
 */
export function resourceLabel(key: string): string {
  if (key === "nonGeminiSession") return "Other Session";
  if (key === "nonGeminiWeekly") return "Other Weekly";
  return key
    .replace(/([a-z])([A-Z])/g, "$1 $2")
    .split(/[\s_.-]+/)
    .filter((word) => word !== "")
    .map((word) => word.charAt(0).toUpperCase() + word.slice(1))
    .join(" ");
}

/** The app's name for a limit, else one made from its key. */
export function limitName(titles: LimitsAccount["titles"], key: string): string {
  return titles?.[key] ?? resourceLabel(key);
}

/**
 * Percent of a consumption resource used, from used and limit when both are
 * reported, else from a percent-unit used. Undefined when the provider reported
 * neither.
 */
export function consumptionPercent({ used, limit, unit }: LimitResource): number | undefined {
  if (used !== undefined && limit !== undefined && limit > 0) return (used / limit) * 100;
  return unit === "percent" ? used : undefined;
}

/**
 * How far through its window the resource is, as a percent: the share of
 * windowSeconds elapsed before resetsAt. Undefined without both fields, or
 * when the reset time has already passed (the reading predates it).
 */
export function elapsedPercent(
  resetsAt: string | undefined,
  windowSeconds: number | undefined,
  now: number,
): number | undefined {
  if (resetsAt === undefined || windowSeconds === undefined || windowSeconds <= 0) {
    return undefined;
  }
  const reset = Date.parse(resetsAt);
  if (Number.isNaN(reset) || now > reset) return undefined;
  const windowMs = windowSeconds * 1000;
  const elapsed = ((now - (reset - windowMs)) / windowMs) * 100;
  return Math.min(100, Math.max(0, elapsed));
}

/**
 * Time left until a reset as "3d 6h", "1h 12m" or "42m". Undefined when the
 * time is missing, unparsable or already past.
 */
export function formatReset(resetsAt: string | undefined, now: number): string | undefined {
  if (resetsAt === undefined) return undefined;
  const reset = Date.parse(resetsAt);
  if (Number.isNaN(reset)) return undefined;
  const ms = reset - now;
  if (ms <= 0) return undefined;
  const minutes = Math.floor(ms / 60_000);
  if (minutes < 1) return "<1m";
  const days = Math.floor(minutes / 1440);
  const hours = Math.floor((minutes % 1440) / 60);
  if (days >= 1) return `${days}d ${hours}h`;
  if (hours >= 1) return `${hours}h ${minutes % 60}m`;
  return `${minutes}m`;
}

/** How many of the 30 ticks are filled for a percent. */
export function filledTicks(percent: number): number {
  return Math.min(TICK_COUNT, Math.max(0, Math.round((percent / 100) * TICK_COUNT)));
}

export interface MeterRow {
  kind: "meter";
  key: string;
  label: string;
  /** Percent used, whichever view shows it. */
  percent: number;
  severity: Severity;
  /** Percent of the window elapsed; undefined when not reported. */
  pace?: number;
  /** Time to reset; undefined when not reported or already past. */
  reset?: string;
  /** Percentage points of the current window used today; weekly windows only. */
  todayDelta?: number;
  windowSeconds?: number;
}

export interface ValueRow {
  kind: "value";
  key: string;
  label: string;
  value: string;
}

export type LimitRow = MeterRow | ValueRow;

function formatAmount(value: number): string {
  return Number.isInteger(value)
    ? value.toLocaleString("en-US")
    : value.toLocaleString("en-US", { maximumFractionDigits: 2 });
}

function valueRow(key: string, label: string, resource: LimitResource): ValueRow | undefined {
  const amount = resource.available ?? resource.used;
  if (amount === undefined) return undefined;
  const isExtra =
    key === "rateLimitResets" || (/credits$/i.test(key) && resource.limit === undefined);
  if (amount === 0 && isExtra) return undefined;
  const { unit } = resource;
  if (/^[a-z]{3}$/.test(unit)) {
    const value = amount.toLocaleString("en-US", { style: "currency", currency: unit });
    return { kind: "value", key, label, value };
  }
  // A unit that is the row label already isn't repeated; others say what the number is.
  const showUnit = unit.toLowerCase() !== label.toLowerCase();
  // Units arrive as English plurals ("resets"), so one of them drops the s.
  const shown = amount === 1 ? unit.replace(/s$/i, "") : unit;
  const suffix = showUnit && unit !== "percent" && unit !== "count" ? ` ${shown}` : "";
  return { kind: "value", key, label, value: formatAmount(amount) + suffix };
}

/**
 * Rows for one account: consumption resources as meters (shortest window
 * first), then balances and other plain values. A resource the provider
 * reported nothing usable for is omitted.
 */
export function buildRows(
  resources: LimitsAccount["resources"],
  now: number,
  titles?: LimitsAccount["titles"],
): LimitRow[] {
  const meters: MeterRow[] = [];
  const values: ValueRow[] = [];
  for (const [key, resource] of Object.entries(resources)) {
    const label = limitName(titles, key);
    const percent = resource.kind === "balance" ? undefined : consumptionPercent(resource);
    if (percent !== undefined) {
      const { windowSeconds, resetsAt } = resource;
      meters.push({
        kind: "meter",
        key,
        label,
        percent,
        severity: severity(percent),
        pace: elapsedPercent(resetsAt, windowSeconds, now),
        reset: formatReset(resetsAt, now),
        todayDelta: resource.today_delta,
        windowSeconds,
      });
      continue;
    }
    const row = valueRow(key, label, resource);
    if (row) values.push(row);
  }
  meters.sort(
    (a, b) =>
      (a.windowSeconds ?? Number.POSITIVE_INFINITY) -
        (b.windowSeconds ?? Number.POSITIVE_INFINITY) || a.key.localeCompare(b.key),
  );
  values.sort((a, b) => a.key.localeCompare(b.key));
  return [...meters, ...values];
}

export interface AccountView {
  id: string;
  name: string;
  plan?: string;
  stale: boolean;
  fetchedAt?: string;
  problem?: string;
  rows: LimitRow[];
}

export interface ProviderView {
  kind: string;
  name: string;
  accounts: AccountView[];
}

const PROVIDER_ORDER = ["claude", "codex", "antigravity"];

/**
 * Cards for the Limits tab: one per provider kind, Claude, ChatGPT and
 * Antigravity first, then the rest by kind, keeping the order of the accounts.
 * Accounts with neither a limit nor a problem to show are dropped, and so are
 * providers left without accounts.
 */
export function buildProviders(accounts: LimitsAccount[], now: number): ProviderView[] {
  const byKind = new Map<string, ProviderView>();
  for (const account of accounts) {
    const rows = buildRows(account.resources, now, account.titles);
    if (rows.length === 0 && !account.problem) continue;
    const kind = account.provider_kind;
    let provider = byKind.get(kind);
    if (!provider) {
      provider = { kind, name: account.provider_name, accounts: [] };
      byKind.set(kind, provider);
    }
    provider.accounts.push({
      id: account.account_id,
      name: account.display_name,
      plan: account.plan,
      stale: account.stale,
      fetchedAt: account.fetched_at,
      problem: account.problem,
      rows,
    });
  }
  const rank = (kind: string): number => {
    const at = PROVIDER_ORDER.indexOf(kind);
    return at === -1 ? PROVIDER_ORDER.length : at;
  };
  return [...byKind.values()].sort(
    (a, b) => rank(a.kind) - rank(b.kind) || a.kind.localeCompare(b.kind),
  );
}

/** Rough card height in rows, for balancing the desktop columns. */
function cardWeight(provider: ProviderView): number {
  return 1 + provider.accounts.reduce((sum, account) => sum + 1 + account.rows.length, 0);
}

/**
 * Splits the cards over columns, each card going to the currently shortest
 * column, so the desktop layout stays balanced without reordering cards
 * within a column.
 */
export function distributeColumns(providers: ProviderView[], columns: number): ProviderView[][] {
  const result: ProviderView[][] = Array.from({ length: Math.max(1, columns) }, () => []);
  const heights = result.map(() => 0);
  for (const provider of providers) {
    let target = 0;
    for (let i = 1; i < heights.length; i++) {
      if (heights[i]! < heights[target]!) target = i;
    }
    result[target]!.push(provider);
    heights[target]! += cardWeight(provider);
  }
  return result;
}
