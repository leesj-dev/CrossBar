import { vi } from "vitest";
import type { Limits, UsageSeries } from "./api.js";

type Answer = (request: { url: URL; body: unknown }) => unknown;

/** An answer that isn't 200. */
export class Refusal {
  constructor(
    readonly status: number,
    readonly code: string,
    readonly error = "",
  ) {}
}

export const limitsAnswer = (extra: Partial<Limits> = {}): Limits => ({
  refreshing: false,
  updated_at: "2026-12-27T03:00:01Z",
  accounts: [
    {
      account_id: "claude:a",
      provider_kind: "claude",
      provider_name: "Claude",
      display_name: "Work",
      fetched_at: "2026-12-27T03:00:00Z",
      stale: false,
      resources: {
        session: { kind: "consumption", unit: "percent", used: 42, limit: 100 },
        weekly: { kind: "consumption", unit: "percent", used: 31, limit: 100 },
      },
    },
    {
      account_id: "claude:b",
      provider_kind: "claude",
      provider_name: "Claude",
      display_name: "Personal",
      stale: false,
      problem: "Sign in again to read usage.",
      resources: {},
    },
  ],
  ...extra,
});

const opus = { name: "Opus 5.5", tokens: 12_000_000, cost: 17 };
const gpt = { name: "GPT-6.1 Sol", tokens: 7_200_000, cost: 3.6 };

/**
 * Usage on 2026-12-27 in Seoul: every hour of it, or the seven days that end
 * with it, with the same use in the last two.
 */
export function usageAnswer(bucket: "hour" | "day" = "hour"): UsageSeries {
  const at = (day: number, hour: number) =>
    new Date(Date.UTC(2026, 11, day, hour)).toISOString().slice(0, 19) + "+09:00";
  const count = bucket === "hour" ? 24 : 7;
  return {
    bucket,
    buckets: Array.from({ length: count }, (_, i) => ({
      start: bucket === "hour" ? at(27, i) : at(21 + i, 0),
      end: bucket === "hour" ? at(27, i + 1) : at(22 + i, 0),
      models: (bucket === "hour" ? i === 14 || i === 15 : i >= 5) ? [opus, gpt] : [],
    })),
    models: [
      { name: "GPT-6.1 Sol", color: "oklch(0.49 0.18 261)", tokens: 14_400_000, cost: 7.2 },
      { name: "Opus 5.5", color: "oklch(0.52 0.22 306)", tokens: 24_000_000, cost: 34 },
    ],
    tools: [
      { id: "claude", name: "Claude Code", tokens: 24_000_000, cost: 34 },
      { id: "codex", name: "Codex", tokens: 14_400_000, cost: 7.2 },
      { id: "antigravity", name: "Antigravity", tokens: 0, cost: 0 },
    ],
  };
}

export const appsAnswer = (canChange = true, extra: object = {}) => ({
  can_change: canChange,
  macs: [
    {
      id: "mac-1",
      name: "Test Mac",
      online: true,
      apps: [
        {
          app: "claudeApp",
          name: "Claude Desktop",
          presence: "inUse",
          effect: "restartsApp",
          accounts: [
            { account_id: "claude:a", name: "Work", in_use: true, state: "ready" },
            { account_id: "claude:b", name: "Personal", in_use: false, state: "ready" },
            { account_id: "claude:c", name: "Old", in_use: false, state: "ended" },
            { account_id: "claude:d", name: "New", in_use: false, state: "not_signed_in" },
          ],
          ...extra,
        },
        {
          app: "claudeCode",
          name: "Claude CLI",
          presence: "inUse",
          effect: "immediate",
          accounts: [
            { account_id: "claude:a", name: "Work", in_use: true, state: "ready" },
            { account_id: "claude:b", name: "Personal", in_use: false, state: "ready" },
          ],
        },
        {
          app: "antigravity",
          name: "Antigravity",
          presence: "unused",
          effect: "immediate",
          accounts: [],
        },
      ],
    },
  ],
});

/**
 * Answers fetch by "METHOD path", where changes/{id} counts as "changes", and
 * returns the requests. An answer that throws stands for a Mac that can't be
 * reached.
 */
export function fakeServer(answers: Record<string, Answer> = {}) {
  const requests: { name: string; url: URL; body: unknown }[] = [];
  const all: Record<string, Answer> = {
    "GET limits": () => limitsAnswer(),
    "POST limits/refresh": () => limitsAnswer(),
    "GET limits/burn-rate": () => ({ providers: [] }),
    "GET apps": () => appsAnswer(),
    "GET usage": ({ url: { searchParams } }) =>
      usageAnswer(
        searchParams.get("period")?.endsWith("d") && !searchParams.has("bucket") ? "day" : "hour",
      ),
    ...answers,
  };
  vi.stubGlobal("fetch", async (input: string, init: RequestInit) => {
    const url = new URL(input, "http://localhost");
    const path = url.pathname.replace("/api/v1/", "").replace(/^changes\/.*/, "changes");
    const name = `${init.method} ${path}`;
    const body: unknown = init.body ? JSON.parse(init.body as string) : undefined;
    requests.push({ name, url, body });
    const answer = await all[name]!({ url, body });
    return answer instanceof Refusal
      ? Response.json({ code: answer.code, error: answer.error }, { status: answer.status })
      : Response.json(answer);
  });
  return {
    requests,
    count: (name: string) => requests.filter((request) => request.name === name).length,
  };
}
