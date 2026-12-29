// A made-up CrossBar for working on the page: `npm run dev:mock`. With PAIR=1
// the page starts unpaired; its code is 7K3M-Q9TD and gives a phone that can
// only view. How a change ends depends on the account, see `OUTCOMES`.

import type { IncomingMessage, ServerResponse } from "node:http";
import type { Plugin } from "vite";
import type {
  Apps,
  Change,
  ChangeRequest,
  LimitBurnRate,
  LimitHistory,
  LimitHistorySlot,
  LimitHistoryWindow,
  Limits,
  LimitsAccount,
  LimitResource,
  UsageSeries,
} from "../src/api.js";

const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;
const FIVE_HOURS = 18_000;
const WEEK = 604_800;
const MAC = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10";
const CODE = "7K3MQ9TD";

const CLAUDE_WORK = "claude:0123456789abcdef";
const CLAUDE_PERSONAL = "claude:fedcba9876543210";
const CODEX_TEAM = "codex:00112233445566aa";
const CODEX_HOME = "codex:99aabbccddeeff00";
const CODEX_EXPIRES = "codex:1111111111111111";
const CODEX_UNKNOWN = "codex:2222222222222222";
const ANTIGRAVITY = "antigravity:0a0b0c0d0e0f1011";

function utc(time: number): string {
  return new Date(time).toISOString().replace(/\.\d+Z$/, "Z");
}

/** Minutes the zone is ahead of UTC now; the mock ignores that it changes. */
function zoneOffset(timezone: string): number {
  const name = new Intl.DateTimeFormat("en-US", { timeZone: timezone, timeZoneName: "longOffset" })
    .formatToParts(Date.now())
    .find((part) => part.type === "timeZoneName")!.value;
  const [, sign, hours, minutes] = /([+-])(\d+):(\d+)/.exec(name) ?? [];
  return sign ? Number(`${sign}1`) * (Number(hours) * 60 + Number(minutes)) : 0;
}

function local(time: number, offset: number): string {
  const pad = (value: number) => String(value).padStart(2, "0");
  const minutes = Math.abs(offset);
  const text = new Date(time + offset * MINUTE).toISOString().slice(0, 19);
  return `${text}${offset < 0 ? "-" : "+"}${pad(Math.floor(minutes / 60))}:${pad(minutes % 60)}`;
}

function percent(
  used: number,
  windowSeconds: number,
  resetsIn: number,
  today?: number,
): LimitResource {
  return {
    kind: "consumption",
    unit: "percent",
    used,
    limit: 100,
    remaining: 100 - used,
    utilization: used / 100,
    resetsAt: new Date(Date.now() + resetsIn).toISOString(),
    windowSeconds,
    ...(today === undefined ? {} : { today_delta: today }),
  };
}

/** The accounts; every refresh adds a little to the first one. */
export function mockLimits(refreshes: number): Limits {
  const account = (
    account_id: string,
    provider_name: string,
    display_name: string,
    resources: LimitsAccount["resources"],
    extra: Partial<LimitsAccount> = {},
  ): LimitsAccount => ({
    account_id,
    provider_kind: account_id.split(":")[0]!,
    provider_name,
    display_name,
    fetched_at: utc(Date.now() - MINUTE),
    stale: false,
    resources,
    ...extra,
  });
  return {
    refreshing: false,
    updated_at: utc(Date.now()),
    accounts: [
      account(
        CLAUDE_WORK,
        "Claude",
        "Work",
        {
          session: percent(Math.min(100, 42 + 3 * refreshes), FIVE_HOURS, 1.2 * HOUR),
          weekly: percent(76, WEEK, 3.3 * DAY, 6),
        },
        { plan: "Max" },
      ),
      account(
        CLAUDE_PERSONAL,
        "Claude",
        "Personal",
        { session: percent(7, FIVE_HOURS, 4.1 * HOUR), weekly: percent(31, WEEK, 5.5 * DAY, 2) },
        { plan: "Pro" },
      ),
      account(
        CODEX_TEAM,
        "ChatGPT",
        "Team",
        {
          session: percent(93, FIVE_HOURS, 0.6 * HOUR),
          weekly: percent(58, WEEK, 2.2 * DAY, 11),
          credits: { kind: "balance", unit: "credits", available: 821 },
        },
        { plan: "Business" },
      ),
      account(
        CODEX_HOME,
        "ChatGPT",
        "Home",
        { session: percent(12, FIVE_HOURS, 3.4 * HOUR), weekly: percent(20, WEEK, 6.1 * DAY, 4) },
        { plan: "Plus", stale: true },
      ),
      account(ANTIGRAVITY, "Antigravity", "Studio", {
        geminiSession: percent(24, FIVE_HOURS, 2 * HOUR),
        geminiWeekly: percent(44, WEEK, 4 * DAY, 9),
        nonGeminiWeekly: percent(9, WEEK, 4 * DAY),
      }),
      account("openrouter:local-1", "OpenRouter", "OpenRouter", {
        balance: { kind: "balance", unit: "usd", available: 12.5 },
      }),
      account(
        "cursor:3344556677889900",
        "Cursor",
        "Old laptop",
        {},
        { fetched_at: undefined, problem: "Sign in again to read usage." },
      ),
    ],
  };
}

/**
 * Readings that rise through each window, with a day without any. Tokens and
 * cost only for the one provider with a single account, and only when asked.
 */
export function mockHistory(
  accountId: string,
  resource: string,
  timezone: string,
  withUsage: boolean,
): LimitHistory {
  const offset = zoneOffset(timezone);
  const now = Date.now();
  const weekly = /weekly/i.test(resource);
  if (!weekly && !/session/i.test(resource)) {
    return { window_seconds: 0, usage: "unsupported", slots: [], windows: [] };
  }
  const windowMs = (weekly ? WEEK : FIVE_HOURS) * 1000;
  const step = weekly ? 12 * HOUR : HOUR;
  const localDay = Math.floor((now + offset * MINUTE) / DAY) * DAY - offset * MINUTE;
  const first = weekly ? localDay - 27 * DAY : Math.floor(now / HOUR) * HOUR - 47 * HOUR;
  const nextReset = Math.ceil(now / HOUR) * HOUR + (weekly ? 3 * DAY : 2 * HOUR);

  const used = (time: number) => {
    const reset = nextReset - Math.floor((nextReset - time) / windowMs) * windowMs;
    const share = 1 - (reset - time) / windowMs;
    const height = 45 + ((reset / windowMs) % 5) * 11;
    return Math.round(height * share ** 0.8);
  };
  const slots: LimitHistorySlot[] = [];
  for (let start = first; start <= now; start += step) {
    const end = start + step;
    const slot: LimitHistorySlot = { start: local(start, offset), end: local(end, offset) };
    const at = (start - first) / step;
    if (at < 17 || at > 18) slot.percent = used(Math.min(end - MINUTE, now));
    slots.push(slot);
  }
  const windows: LimitHistoryWindow[] = [];
  for (let reset = nextReset; reset > first; reset -= windowMs) {
    const read = Math.min(reset - MINUTE, now);
    windows.unshift({
      start: local(reset - windowMs, offset),
      resets_at: local(reset, offset),
      read_at: local(read, offset),
      percent: used(read),
      current: reset === nextReset,
    });
  }
  const history = { window_seconds: windowMs / 1000, slots, windows };
  if (accountId !== ANTIGRAVITY) return { ...history, usage: "unsupported" };
  if (!withUsage) return { ...history, usage: "available" };
  const amount = (used: number) => ({ tokens: used * 900_000, cost: used * 1.3 });
  for (const item of [...slots, ...windows]) {
    if (item.percent !== undefined) item.usage = amount(item.percent);
  }
  return { ...history, usage: "included" };
}

const MODELS = [
  { name: "Opus 5.5", color: "oklch(0.52 0.22 306)", tool: "claude", share: 9 },
  { name: "Sonnet 5.6", color: "oklch(0.62 0.17 45)", tool: "claude", share: 4 },
  { name: "GPT-6.1 Sol", color: "oklch(0.49 0.18 261)", tool: "codex", share: 5 },
  { name: "Gemini 4 Pro", color: "oklch(0.62 0.15 170)", tool: "antigravity", share: 2 },
];

const TOOLS = [
  { id: "claude", name: "Claude Code" },
  { id: "codex", name: "Codex" },
  { id: "antigravity", name: "Antigravity" },
];

/** The same made-up use for an hour or a day each time; none at night or in the future. */
function mockUse(start: number, hours: number, offset: number) {
  const hour = new Date(start + offset * MINUTE).getUTCHours();
  if (start > Date.now() || (hours === 1 && hour < 8)) return [];
  return MODELS.map((model, i) => {
    const wave = Math.abs(Math.sin(start / HOUR / 7 + i * 2));
    const tokens = Math.round(model.share * wave * hours * 60_000);
    return { ...model, tokens, cost: tokens * model.share * 3e-7 };
  }).filter((model) => model.tokens > 0);
}

export function mockUsage(
  timezone: string,
  period: string | null,
  day: string | null,
  byHour: boolean,
): UsageSeries {
  const offset = zoneOffset(timezone);
  const midnight = (time: number) =>
    Math.floor((time + offset * MINUTE) / DAY) * DAY - offset * MINUTE;
  const bucket = day !== null || period === "24h" || byHour ? "hour" : "day";
  const step = bucket === "hour" ? HOUR : DAY;
  const count = byHour ? 7 * 24 : period === "7d" ? 7 : period === "30d" ? 30 : 24;
  const first =
    day !== null
      ? Date.parse(`${day}T00:00:00Z`) - offset * MINUTE
      : bucket === "hour"
        ? Math.floor(Date.now() / HOUR) * HOUR - (count - 1) * HOUR
        : midnight(Date.now()) - (count - 1) * DAY;
  const used = Array.from({ length: count }, (_, i) =>
    mockUse(first + i * step, step / HOUR, offset),
  );
  const sum = (rows: (typeof used)[number]) => ({
    tokens: rows.reduce((total, row) => total + row.tokens, 0),
    cost: rows.reduce((total, row) => total + row.cost, 0),
  });
  const all = used.flat();
  return {
    bucket,
    buckets: used.map((rows, i) => ({
      start: local(first + i * step, offset),
      end: local(first + (i + 1) * step, offset),
      models: rows.map(({ name, tokens, cost }) => ({ name, tokens, cost })),
    })),
    models: MODELS.map(({ name, color }) => ({
      name,
      color,
      ...sum(all.filter((row) => row.name === name)),
    })),
    tools: TOOLS.map((tool) => ({ ...tool, ...sum(all.filter((row) => row.tool === tool.id)) })),
  };
}

export function mockBurnRates(timezone: string): LimitBurnRate[] {
  const offset = zoneOffset(timezone);
  const to = Math.ceil(Date.now() / HOUR) * HOUR;
  const from = to - 3 * DAY;
  const points = (level: number) => {
    const list: LimitBurnRate["points"] = [];
    for (let time = from; time < to - HOUR; time += 10 * MINUTE) {
      const hours = (time - from) / HOUR;
      if (hours % 24 > 14 && hours % 24 < 21) continue;
      const percent = level + 22 * Math.sin(hours / 5) + 9 * Math.sin(hours / 1.7);
      list.push({ time: local(time + 5 * MINUTE, offset), percent });
    }
    return list;
  };
  return [
    {
      provider_kind: "claude",
      from: local(from, offset),
      to: local(to, offset),
      points: points(150),
      promotions: [
        { start: local(from + DAY, offset), end: local(to + 5 * DAY, offset), factor: 2 },
      ],
    },
    {
      provider_kind: "codex",
      from: local(from, offset),
      to: local(to, offset),
      points: points(95),
      promotions: [],
    },
  ];
}

const inUse: Record<string, string> = {
  claudeApp: CLAUDE_WORK,
  claudeCode: CLAUDE_WORK,
  codex: CODEX_TEAM,
};

function mockApps(canChange: boolean): Apps {
  const account = (app: string, account_id: string, name: string, state = "ready") => ({
    account_id,
    name,
    in_use: inUse[app] === account_id,
    state: state as "ready",
  });
  return {
    can_change: canChange,
    macs: [
      {
        id: MAC,
        name: "Test Mac",
        online: true,
        apps: [
          {
            app: "claudeApp",
            name: "Claude Desktop",
            presence: "inUse",
            effect: "restartsApp",
            accounts: [
              account("claudeApp", CLAUDE_WORK, "Work"),
              account("claudeApp", CLAUDE_PERSONAL, "Personal"),
            ],
          },
          {
            app: "claudeCode",
            name: "Claude CLI",
            presence: "inUse",
            effect: "immediate",
            accounts: [
              account("claudeCode", CLAUDE_WORK, "Work"),
              account("claudeCode", CLAUDE_PERSONAL, "Personal"),
              account("claudeCode", "claude:3333333333333333", "Account 33333333", "ended"),
            ],
          },
          {
            app: "codex",
            name: "Codex",
            presence: "inUse",
            effect: "restartsApp",
            problem: "The last account change didn't finish.",
            accounts: [
              account("codex", CODEX_TEAM, "Team"),
              account("codex", CODEX_HOME, "Home"),
              account("codex", CODEX_EXPIRES, "Account 11111111"),
              account("codex", CODEX_UNKNOWN, "Account 22222222"),
            ],
          },
          {
            app: "antigravity",
            name: "Antigravity",
            presence: "unused",
            effect: "immediate",
            accounts: [account("antigravity", ANTIGRAVITY, "Studio", "not_signed_in")],
          },
        ],
      },
    ],
  };
}

type Without<T> = T extends unknown ? Omit<T, keyof ChangeRequest | "id"> : never;
type Outcome = Without<Change>;

/** How a change ends, after 2 seconds; any other works. */
const OUTCOMES: Record<string, (confirmed: number | undefined) => Outcome> = {
  // A third session starts after the first question, so it asks twice.
  [`claudeApp ${CLAUDE_PERSONAL}`]: (confirmed) => {
    if (confirmed === 3) return { state: "done" };
    const sessions = confirmed === undefined ? 2 : 3;
    return {
      state: "needs_confirmation",
      sessions,
      title: "Change Claude Desktop to Personal?",
      message: `Claude Desktop will quit and reopen. ${sessions} Code sessions in it will stop.`,
      confirm: "Quit and Reopen",
    };
  },
  [`claudeCode ${CLAUDE_PERSONAL}`]: () => ({
    state: "failed",
    message: "Claude Code is running in a terminal. Quit it, then try again.",
  }),
  [`codex ${CODEX_EXPIRES}`]: () => ({
    state: "expired",
    message: "CrossBar didn't answer, so nothing was changed.",
  }),
  [`codex ${CODEX_UNKNOWN}`]: () => ({
    state: "unknown",
    message: "CrossBar didn't say how this ended. Check which account is in use.",
  }),
};

async function body<T>(request: IncomingMessage): Promise<T> {
  let text = "";
  for await (const chunk of request) text += String(chunk);
  return JSON.parse(text) as T;
}

export function mock(): Plugin {
  let paired = process.env.PAIR !== "1";
  let canChange = paired;
  let refreshes = 0;
  let refreshEnds = 0;
  const changes = new Map<string, Change>();

  const limits = (): Limits => {
    const refreshing = Date.now() < refreshEnds;
    return { ...mockLimits(refreshing ? refreshes - 1 : refreshes), refreshing };
  };

  async function answer(request: IncomingMessage): Promise<[number, unknown]> {
    const url = new URL(request.url!, "http://localhost");
    const path = url.pathname.replace("/api/v1/", "");
    const timezone = url.searchParams.get("timezone") ?? "UTC";
    if (path === "pair") {
      const { code } = await body<{ code: string }>(request);
      if (code.toUpperCase().replace(/[^0-9A-Z]/g, "") !== CODE) {
        const error = "That code isn't right. Check it on your Mac.";
        return [403, { code: "wrong_code", error }];
      }
      paired = true;
      return [200, { can_change: canChange }];
    }
    if (!paired) return [401, { code: "not_paired", error: "This phone isn't connected." }];
    if (path === "limits") return [200, limits()];
    if (path === "limits/refresh") {
      if (Date.now() >= refreshEnds) {
        refreshes++;
        refreshEnds = Date.now() + 3000;
      }
      return [202, limits()];
    }
    if (path === "limits/history") {
      const { account_id, resource, usage } = Object.fromEntries(url.searchParams);
      return [200, mockHistory(account_id ?? "", resource ?? "", timezone, usage === "true")];
    }
    if (path === "usage") {
      const period = url.searchParams.get("period");
      const day = url.searchParams.get("day");
      if ((period === null) === (day === null)) {
        return [400, { code: "bad_request", error: "Bad request." }];
      }
      return [200, mockUsage(timezone, period, day, url.searchParams.has("bucket"))];
    }
    if (path === "limits/burn-rate") return [200, { providers: mockBurnRates(timezone) }];
    if (path === "apps") return [200, mockApps(canChange)];

    const id = /^changes\/([0-9a-f-]{36})$/.exec(path)?.[1];
    if (id && request.method === "PUT") {
      if (!canChange) return [403, { code: "view_only", error: "This phone can only view." }];
      const known = changes.get(id);
      if (known) return [200, known];
      const wanted = await body<ChangeRequest>(request);
      const change: Change = { ...wanted, id, state: "running" };
      changes.set(id, change);
      setTimeout(() => {
        const outcome = OUTCOMES[`${change.app} ${change.account_id}`];
        Object.assign(change, outcome?.(change.confirmed_sessions) ?? { state: "done" });
        if (change.state === "done") inUse[change.app] = change.account_id;
      }, 2000);
      return [202, change];
    }
    if (id && changes.has(id)) return [200, changes.get(id)];
    return id
      ? [404, { code: "not_found", error: "Not found." }]
      : [404, { code: "unknown_path", error: "Not found." }];
  }

  return {
    name: "mock",
    configureServer(server) {
      server.middlewares.use("/api/", (request, response: ServerResponse) => {
        request.url = request.originalUrl;
        void answer(request).then(([status, value]) => {
          response.writeHead(status, { "Content-Type": "application/json" });
          response.end(JSON.stringify(value));
        });
      });
    },
  };
}
