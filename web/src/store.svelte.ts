// State of the page: limits, burn rates, token usage, the Mac's apps and the one
// account change this page can have running. Stored limits show as soon as they arrive;
// a refresh runs beside them, and the limits are read again until it has ended.

import {
  type ApiError,
  NO_ANSWER,
  api,
  type Apps,
  type Change,
  type ChangeRequest,
  type HistoryQuery,
  type LimitBurnRate,
  type LimitHistory,
  type Limits,
  type Period,
  type UsageQuery,
  type UsageSeries,
} from "./api.js";
import { addDays, type Metric } from "./format.js";
import type { LimitView } from "./limits.js";
import { m } from "./strings.js";
import { dateInZone } from "./tokens.js";

/**
 * Returning to the page refreshes it, but not this soon after the last load:
 * one return can report both a visibility change and focus.
 */
const RETURN_REFRESH_MS = 10_000;
const REFRESH_POLL_MS = 2_000;
const REFRESH_POLL_LIMIT_MS = 160_000;
const CHANGE_POLL_MS = 1_000;
/** How long reading a change may go on failing. */
const CHANGE_LOST_MS = 210_000;
const RESEND_AFTER_MS = 2_000;
/** Sent again later than this, a change would come as a surprise. */
const RESEND_WITHIN_MS = 10_000;

const LIMIT_VIEW_KEY = "agentsmeter-limit-view";

function storedLimitView(): LimitView {
  try {
    return localStorage.getItem(LIMIT_VIEW_KEY) === "left" ? "left" : "used";
  } catch {
    return "used";
  }
}

export interface Question {
  title: string;
  message: string;
  confirm: string;
  request: ChangeRequest;
}

export class PageStore {
  limits: Limits | null = $state.raw(null);
  #limitsError: ApiError | null = $state.raw(null);
  /** Kept in this browser. */
  limitView: LimitView = $state(storedLimitView());
  burnRates: LimitBurnRate[] = $state.raw([]);
  refreshing = $state(false);

  period: Period = $state("24h");
  /** The one day shown by hour, chosen from a period's days. */
  day: string | null = $state(null);
  metric: Metric = $state("tokens");
  /** The usage last answered, and what had been asked. */
  usage: { query: UsageQuery; series: UsageSeries } | null = $state.raw(null);
  /** The hours of the last week, which set the scale of a single day. */
  weekUsage: UsageSeries | null = $state.raw(null);
  #usageError: ApiError | null = $state.raw(null);
  usageLoading = $state(false);

  apps: Apps | null = $state.raw(null);
  #appsError: ApiError | null = $state.raw(null);
  /** The change that is running, and no other can start meanwhile. */
  changing: ChangeRequest | null = $state.raw(null);
  /** A change that needs a yes first. */
  question: Question | null = $state.raw(null);
  /** Why the last change didn't happen. */
  changeError: { mac: string; app: string; message: string } | null = $state.raw(null);

  needsPairing = $state(false);
  /** The server no longer knows a path this page uses. */
  outdated = $state(false);

  readonly timezone: string;
  #lastLoadedAt = 0;
  #paused = false;

  #limitsRequest = 0;
  #shownLimits = 0;
  #failedLimits = 0;
  #posting = false;
  #pollUntil = 0;
  #pollTimer: ReturnType<typeof setTimeout> | undefined;

  #tokensShown = $state(false);
  #usageRequest = 0;
  #usageLoadedAt = 0;

  #appsRequest = 0;
  #shownApps = 0;
  #failedApps = 0;

  #changeId: string | null = null;
  /** Since when reading the change fails. */
  #changeLostSince: number | null = $state(null);
  #changeTimer: ReturnType<typeof setTimeout> | undefined;

  constructor(timezone = Intl.DateTimeFormat().resolvedOptions().timeZone || "UTC") {
    this.timezone = timezone;
  }

  /** The Mac didn't answer when it was last asked for what the page shows. */
  get unreachable(): boolean {
    return (
      this.#limitsError?.code === NO_ANSWER ||
      this.#appsError?.code === NO_ANSWER ||
      (this.#tokensShown && this.#usageError?.code === NO_ANSWER) ||
      this.#changeLostSince !== null
    );
  }

  get limitsError(): string | null {
    return this.#detail(this.#limitsError);
  }

  get appsError(): string | null {
    return this.#detail(this.#appsError);
  }

  get usageError(): string | null {
    return this.#detail(this.#usageError);
  }

  /** The error's text, unless the page as a whole says what is wrong. */
  #detail(error: ApiError | null): string | null {
    if (!error || error.status === 401) return null;
    return error.code === NO_ANSWER || error.code === "unknown_path" ? null : error.message;
  }

  async #answer<T>(request: Promise<T>): Promise<T> {
    try {
      return await request;
    } catch (error) {
      const { status, code } = error as ApiError;
      if (status === 401) this.needsPairing = true;
      if (code === "unknown_path") this.outdated = true;
      throw error;
    }
  }

  /** Shows an answer with limits, unless a newer request was answered already. */
  async #showLimits(request: Promise<Limits>): Promise<void> {
    const at = ++this.#limitsRequest;
    try {
      const limits = await this.#answer(request);
      if (at < this.#shownLimits) return;
      this.#shownLimits = at;
      this.limits = limits;
      if (at > this.#failedLimits) this.#limitsError = null;
    } catch (error) {
      if (at < this.#shownLimits || at < this.#failedLimits) return;
      this.#failedLimits = at;
      this.#limitsError = error as ApiError;
    }
  }

  /** Reads the limits again while a refresh runs, and what depends on them after it. */
  #followRefresh(): void {
    clearTimeout(this.#pollTimer);
    if (this.#paused || this.#posting) return;
    if (this.limits?.refreshing && !this.needsPairing && Date.now() < this.#pollUntil) {
      this.refreshing = true;
      this.#pollTimer = setTimeout(() => void this.loadLimits(), REFRESH_POLL_MS);
    } else if (this.refreshing) {
      this.refreshing = false;
      if (this.needsPairing) return;
      void this.loadBurnRates();
      void this.loadApps();
    }
  }

  async loadLimits(): Promise<void> {
    await this.#showLimits(api.limits(this.timezone));
    this.#followRefresh();
  }

  /** Asks for new readings. */
  async refresh(): Promise<void> {
    this.#lastLoadedAt = Date.now();
    this.#pollUntil = Date.now() + REFRESH_POLL_LIMIT_MS;
    if (this.#tokensShown) void this.loadUsage();
    if (this.#posting) return;
    this.#posting = true;
    this.refreshing = true;
    await this.#showLimits(api.refresh(this.timezone));
    this.#posting = false;
    this.#followRefresh();
  }

  async loadBurnRates(): Promise<void> {
    try {
      this.burnRates = (await this.#answer(api.burnRate(this.timezone))).providers;
    } catch {
      // The limits read as well without it, so the last rates stay.
    }
  }

  /** Usage is read only while the page shows it. */
  showTokens(shown: boolean): void {
    // Before the page has opened, opening it reads the usage.
    const appeared = shown && !this.#tokensShown && this.#lastLoadedAt > 0;
    this.#tokensShown = shown;
    const isRecent =
      this.#usageError === null && Date.now() - this.#usageLoadedAt < RETURN_REFRESH_MS;
    if (appeared && !this.usageLoading && !isRecent) void this.loadUsage();
  }

  get #usageQuery(): UsageQuery {
    const { timezone, period, day } = this;
    return day === null ? { timezone, period } : { timezone, day };
  }

  /** What shows is still the answer to an earlier choice. */
  get usageIsOld(): boolean {
    return (
      this.usage !== null && JSON.stringify(this.usage.query) !== JSON.stringify(this.#usageQuery)
    );
  }

  async loadUsage(): Promise<void> {
    const at = ++this.#usageRequest;
    const query = this.#usageQuery;
    this.usageLoading = true;
    try {
      const series = await this.#answer(api.usage(query));
      // Only the newest answer is for what the page asks now.
      if (at !== this.#usageRequest) return;
      this.usage = { query, series };
      this.#usageLoadedAt = Date.now();
      this.#usageError = null;
    } catch (error) {
      if (at !== this.#usageRequest) return;
      this.#usageError = error as ApiError;
      // It would stand under the name of another day or period.
      if (this.usageIsOld) this.usage = null;
    }
    this.usageLoading = false;
  }

  async #loadWeekUsage(): Promise<void> {
    try {
      const { timezone } = this;
      this.weekUsage = await this.#answer(api.usage({ timezone, period: "7d", bucket: "hour" }));
    } catch {
      // Each day then has a scale of its own.
    }
  }

  async setPeriod(period: Period): Promise<void> {
    if (period === this.period && this.day === null) return;
    this.period = period;
    this.day = null;
    await this.loadUsage();
  }

  async selectDay(day: string | null): Promise<void> {
    if (day === this.day) return;
    if (this.day === null) void this.#loadWeekUsage();
    this.day = day;
    await this.loadUsage();
  }

  async stepDay(delta: number): Promise<void> {
    if (this.day === null) return;
    const next = addDays(this.day, delta);
    if (next <= dateInZone(new Date(), this.timezone)) await this.selectDay(next);
  }

  async loadApps(): Promise<void> {
    const at = ++this.#appsRequest;
    try {
      const apps = await this.#answer(api.apps());
      if (at < this.#shownApps) return;
      this.#shownApps = at;
      this.apps = apps;
      if (at > this.#failedApps) this.#appsError = null;
    } catch (error) {
      if (at < this.#shownApps || at < this.#failedApps) return;
      this.#failedApps = at;
      this.#appsError = error as ApiError;
    }
  }

  loadHistory = (query: HistoryQuery): Promise<LimitHistory> => this.#answer(api.history(query));

  async open(): Promise<void> {
    await Promise.all([this.loadLimits(), this.loadApps(), this.loadBurnRates(), this.refresh()]);
  }

  /** Throws the server's error if the code doesn't work. */
  async pair(code: string): Promise<void> {
    await this.#answer(api.pair(code));
    this.needsPairing = false;
    void this.open();
  }

  /** The page was hidden: nothing runs until it is back. */
  pause(): void {
    this.#paused = true;
    clearTimeout(this.#pollTimer);
    clearTimeout(this.#changeTimer);
  }

  /** The page or its window is in front again. */
  async resume(): Promise<void> {
    this.#paused = false;
    if (this.needsPairing) return;
    this.#changeLostSince = null;
    this.#followChange(0);
    if (Date.now() - this.#lastLoadedAt < RETURN_REFRESH_MS && !this.unreachable) {
      this.#followRefresh();
    } else {
      await (this.unreachable ? this.open() : this.refresh());
    }
  }

  setLimitView(view: LimitView): void {
    this.limitView = view;
    try {
      localStorage.setItem(LIMIT_VIEW_KEY, view);
    } catch {
      // Without storage the choice lasts until the page closes.
    }
  }

  /** Makes an app use another account. */
  async change(request: ChangeRequest): Promise<void> {
    if (this.changing) return;
    this.changing = request;
    this.question = null;
    this.changeError = null;
    // Sending the same id twice can't run the change twice.
    const id = crypto.randomUUID();
    const sentAt = Date.now();
    const send = async () => this.#show(id, await this.#answer(api.requestChange(id, request)));
    try {
      try {
        await send();
      } catch (error) {
        if ((error as ApiError).code !== NO_ANSWER) throw error;
        await new Promise((resolve) => setTimeout(resolve, RESEND_AFTER_MS));
        // A phone that was locked meanwhile comes back much later.
        if (Date.now() - sentAt > RESEND_WITHIN_MS) throw error;
        await send();
      }
    } catch (error) {
      const { status, code, message } = error as ApiError;
      if (code !== NO_ANSWER) return this.#end(status === 401 ? null : message);
      // It may have arrived all the same, so ask how it went.
      this.#changeId = id;
      this.#followChange(0);
    }
  }

  confirmChange(): void {
    if (this.question) void this.change(this.question.request);
  }

  dismissQuestion(): void {
    this.question = null;
  }

  #followChange(delay: number): void {
    clearTimeout(this.#changeTimer);
    if (this.#paused || this.#changeId === null) return;
    this.#changeTimer = setTimeout(() => void this.#readChange(this.#changeId!), delay);
  }

  async #readChange(id: string): Promise<void> {
    let change: Change;
    try {
      change = await this.#answer(api.change(id));
    } catch (error) {
      if (id !== this.#changeId) return;
      const { status } = error as ApiError;
      this.#changeLostSince ??= Date.now();
      // Not found: the server started again and knows nothing of it.
      if (status === 404 || Date.now() - this.#changeLostSince > CHANGE_LOST_MS) {
        await this.#end(m.change_unknown());
      } else if (status === 401) {
        await this.#end(null);
      } else {
        this.#followChange(CHANGE_POLL_MS);
      }
      return;
    }
    if (id === this.#changeId) await this.#show(id, change);
  }

  async #show(id: string, change: Change): Promise<void> {
    if (change.state === "waiting" || change.state === "running") {
      this.#changeId = id;
      this.#changeLostSince = null;
      this.#followChange(CHANGE_POLL_MS);
      return;
    }
    if (change.state === "needs_confirmation") {
      const { mac, app, account_id, sessions, title, message, confirm } = change;
      this.#changeId = null;
      this.changing = null;
      this.question = {
        title,
        message,
        confirm,
        request: { mac, app, account_id, confirmed_sessions: sessions },
      };
      return this.loadApps();
    }
    await this.#end(change.state === "done" ? null : (change.message ?? m.change_unknown()));
  }

  /** The apps are read before the row stops saying that it changes, so it never shows the old account. */
  async #end(problem: string | null): Promise<void> {
    this.#changeId = null;
    this.#changeLostSince = null;
    const { mac, app } = this.changing!;
    if (problem !== null) this.changeError = { mac, app, message: problem };
    if (!this.needsPairing) await this.loadApps();
    this.changing = null;
  }
}
