// What the page asks CrossBar's server, and the shape of its answers.

import { m } from "./strings.js";

/** A limit or balance as the provider reported it; every member may be missing. */
export type Resource = Record<string, unknown>;

export interface LimitsAccount {
  account_id: string;
  provider_kind: string;
  provider_name: string;
  display_name: string;
  plan?: string;
  /** Missing for an account that was never read. */
  fetched_at?: string;
  stale: boolean;
  /** Why there are no new readings, as a sentence. */
  problem?: string;
  resources: Record<string, Resource>;
}

export interface Limits {
  refreshing: boolean;
  /** Missing until CrossBar has sent its accounts. */
  updated_at?: string;
  accounts: LimitsAccount[];
}

export interface Usage {
  tokens: number;
  cost: number;
}

export interface LimitHistorySlot {
  start: string;
  end: string;
  percent?: number;
  usage?: Usage;
}

export interface LimitHistoryWindow {
  start?: string;
  resets_at?: string;
  read_at: string;
  percent: number;
  current: boolean;
  usage?: Usage;
}

export interface LimitHistory {
  window_seconds: number;
  /** Tokens and cost: in this answer, to be asked for, or not known. */
  usage: "included" | "available" | "unsupported";
  slots: LimitHistorySlot[];
  windows: LimitHistoryWindow[];
}

export interface HistoryQuery {
  account_id: string;
  resource: string;
  timezone: string;
  usage?: boolean;
}

export interface LimitBurnRate {
  provider_kind: string;
  /** Which of the provider's limits, when it has more than one of a kind. */
  models?: "gemini" | "other";
  from: string;
  to: string;
  points: { time: string; percent: number }[];
  promotions: { start: string; end: string; factor: number }[];
}

export interface AppAccount {
  account_id: string;
  name: string;
  in_use: boolean;
  state: "ready" | "ended" | "not_signed_in";
}

export interface MacApp {
  app: string;
  name: string;
  presence: "inUse" | "unused";
  effect: string;
  changing_to?: string;
  problem?: string;
  accounts: AppAccount[];
}

export interface Mac {
  id: string;
  name: string;
  /** Another Mac that isn't shows as it was, and can't be changed. */
  online: boolean;
  /** Only while it isn't online. */
  last_seen_at?: string;
  apps: MacApp[];
}

export interface Apps {
  /** Whether this phone may change accounts. */
  can_change: boolean;
  macs: Mac[];
}

export interface ChangeRequest {
  mac: string;
  app: string;
  account_id: string;
  confirmed_sessions?: number;
}

export interface Change extends ChangeRequest {
  id: string;
  state:
    | "waiting"
    | "running"
    | "done"
    | "needs_confirmation"
    | "failed"
    | "expired"
    | "unknown";
  message?: string;
  sessions?: number;
  title?: string;
  confirm?: string;
}

/** The code of an error that didn't come from CrossBar's server: no answer at all. */
export const NO_ANSWER = "no_answer";

export class ApiError extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
    message: string,
  ) {
    super(message);
  }
}

const TIMEOUT_MS = 15_000;

async function request<T>(method: string, path: string, body?: unknown): Promise<T> {
  let response: Response;
  let answer: unknown;
  try {
    response = await fetch(`/api/v1/${path}`, {
      method,
      signal: AbortSignal.timeout(TIMEOUT_MS),
      ...(body === undefined
        ? {}
        : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
    });
    answer = await response.json();
  } catch {
    // Tailscale answers with a page of its own while CrossBar is closed.
    throw new ApiError(0, NO_ANSWER, m.no_answer());
  }
  if (response.ok) return answer as T;
  const { code, error } = (answer ?? {}) as { code?: string; error?: string };
  if (!code) throw new ApiError(0, NO_ANSWER, m.no_answer());
  throw new ApiError(response.status, code, error ?? "");
}

function query(values: object): string {
  return new URLSearchParams(
    Object.entries(values).map(([key, value]) => [key, String(value)]),
  ).toString();
}

export const api = {
  pair: (code: string) => request<{ can_change: boolean }>("POST", "pair", { code }),
  limits: (timezone: string) => request<Limits>("GET", `limits?${query({ timezone })}`),
  refresh: (timezone: string) => request<Limits>("POST", `limits/refresh?${query({ timezone })}`),
  history: (values: HistoryQuery) =>
    request<LimitHistory>("GET", `limits/history?${query(values)}`),
  burnRate: (timezone: string) =>
    request<{ providers: LimitBurnRate[] }>("GET", `limits/burn-rate?${query({ timezone })}`),
  apps: () => request<Apps>("GET", "apps"),
  requestChange: (id: string, change: ChangeRequest) =>
    request<Change>("PUT", `changes/${id}`, change),
  change: (id: string) => request<Change>("GET", `changes/${id}`),
};
