import { vi } from "vitest";
import type { Limits } from "./api.js";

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
