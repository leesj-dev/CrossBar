<!--
  One provider's card on the Limits tab: its mark and name, then every
  account with a row per plan limit. Rows draw only what the provider
  reported; a field that is missing is left out, never shown as zero.
-->
<script lang="ts">
  import { api, type HistoryQuery, type LimitBurnRate, type LimitHistory } from "./api.js";
  import BurnRate from "./BurnRate.svelte";
  import Icon from "./Icon.svelte";
  import {
    TICK_COUNT,
    filledTicks,
    viewPercent,
    type LimitView,
    type MeterRow,
    type ProviderView,
  } from "./limits.js";
  import History from "./LimitHistory.svelte";
  import ProviderMark from "./ProviderMark.svelte";
  import { m } from "./strings.js";

  interface Props {
    provider: ProviderView;
    /** Whether percents and bars show what is used or what is left. */
    view?: LimitView;
    /**
     * New readings are being fetched. The stored readings stay on the card;
     * the header only says that an update is running.
     */
    refreshing?: boolean;
    /** The apps that use an account, as one text by account. */
    usedBy?: ReadonlyMap<string, string>;
    /** IANA timezone the history's slots align to. */
    timezone?: string;
    /** How fast recorded cost uses the provider's limits, for those where it can be told. */
    burnRates?: LimitBurnRate[];
    loadHistory?: (query: HistoryQuery) => Promise<LimitHistory>;
  }

  let {
    provider,
    view = "used",
    refreshing = false,
    usedBy = new Map(),
    timezone = "UTC",
    burnRates = [],
    loadHistory = api.history,
  }: Props = $props();

  // One history is open per card, so the card stays short on a phone.
  let openHistory: string | null = $state(null);

  const ticks = Array.from({ length: TICK_COUNT }, (_, i) => i);

  function tickColor(row: MeterRow, stale: boolean): string {
    if (stale) return "var(--am-tick-off)";
    if (row.severity === "hot") return "var(--am-hot)";
    if (row.severity === "warn") return "var(--am-warn)";
    return "var(--am-tick-on)";
  }

  function percentColor(row: MeterRow, stale: boolean): string {
    if (stale) return "var(--am-muted)";
    if (row.severity === "hot") return "var(--am-hot)";
    if (row.severity === "warn") return "var(--am-warn)";
    return "var(--am-ink)";
  }
</script>

<section class="card" aria-label={m.limits_section_label({ provider: provider.name })}>
  <div class="head">
    <ProviderMark kind={provider.kind} label={provider.name} />
    <h2>{provider.name}</h2>
    {#if refreshing}
      <span class="updating">
        <span class="spin" aria-hidden="true"><Icon name="refresh" size={12} /></span>
        {m.updating()}
      </span>
    {/if}
  </div>

  {#each provider.accounts as account (account.id)}
    <div class="account">
      <div class="account-head">
        <span class="account-label">
          {#if provider.accounts.length > 1 && usedBy.has(account.id)}
            {@const label = m.used_by({ apps: usedBy.get(account.id)! })}
            <span class="here" role="img" aria-label={label} title={label}>
              <Icon name="laptop" size={14} />
            </span>
          {/if}
          <span class="account-name">{account.name}</span>
        </span>
        <span class="badges">
          {#if account.stale}<span class="badge stale">{m.stale()}</span>{/if}
          {#if account.plan}<span class="badge">{account.plan}</span>{/if}
        </span>
      </div>
      {#if account.problem}<p class="problem">{account.problem}</p>{/if}
      {#each account.rows as row (row.key)}
        {#if row.kind === "meter"}
          {@const historyKey = `${account.id}/${row.key}`}
          {@const open = openHistory === historyKey}
          {@const percent = viewPercent(row.percent, view)}
          {@const filled = filledTicks(percent)}
          <div class="row">
            <button
              type="button"
              class="history-toggle"
              aria-expanded={open}
              aria-label={m.history_toggle({ limit: row.label })}
              onclick={() => (openHistory = open ? null : historyKey)}
            ></button>
            <span class="label">
              {row.label}
              <span class="chevron" class:open aria-hidden="true">
                <Icon name="chevron" size={11} />
              </span>
            </span>
            <span class="bar" aria-hidden="true" style:--tick-color={tickColor(row, account.stale)}>
              {#each ticks as tick (tick)}
                <span class="tick" class:on={tick < filled}></span>
              {/each}
              {#if row.pace !== undefined}
                <span
                  class="pace"
                  style:left={`calc(${viewPercent(row.pace, view)}% - 1px)`}
                ></span>
              {/if}
            </span>
            <span class="pct num" style:color={percentColor(row, account.stale)}>
              {Math.round(percent)}%
            </span>
            <span class="reset num">
              {#if row.reset !== undefined}
                <span class="sr-only">{m.resets_in()}</span>{row.reset}
              {:else}
                <span aria-hidden="true">–</span>
              {/if}
            </span>
            {#if row.todayDelta !== undefined && !account.stale}
              <span class="today num">
                {m.today_delta({
                  delta: `${view === "left" ? "−" : "+"}${Math.round(row.todayDelta)}`,
                })}
              </span>
            {/if}
          </div>
          {#if open}
            <History
              accountId={account.id}
              resource={row.key}
              label={row.label}
              fetchedAt={account.fetchedAt}
              {timezone}
              {view}
              load={loadHistory}
            />
          {/if}
        {:else}
          <div class="row kv">
            <span class="label">{row.label}</span>
            <span class="amount num">{row.value}</span>
          </div>
        {/if}
      {/each}
    </div>
  {/each}
  {#each burnRates as rate (rate.models)}<BurnRate {rate} />{/each}
</section>

<style>
  .card {
    position: relative;
    overflow: hidden;
    border-radius: 28px;
    padding: 16px 18px 8px;
    background: var(--am-surface);
    box-shadow: var(--am-card-shadow);
    backdrop-filter: blur(18px) saturate(140%);
    -webkit-backdrop-filter: blur(18px) saturate(140%);
  }

  .head {
    position: relative;
    display: flex;
    align-items: center;
    gap: 8px;
    min-height: 30px;
    margin-bottom: 2px;
  }

  h2 {
    margin: 0;
    font-size: 20px;
    font-weight: 500;
    letter-spacing: -0.02em;
    line-height: 1.2;
  }

  .updating {
    margin-left: auto;
    display: inline-flex;
    align-items: center;
    gap: 5px;
    padding: 3px 9px 3px 7px;
    border-radius: 999px;
    background: var(--am-inset);
    color: var(--am-muted);
    font-size: 11px;
    font-weight: 500;
    white-space: nowrap;
    animation: am-fade-in 0.2s ease;
  }

  @keyframes am-fade-in {
    from {
      opacity: 0;
    }
  }

  .account {
    position: relative;
    padding: 10px 0 8px;
    display: flex;
    flex-direction: column;
    border-top: 1px solid var(--am-hair);
  }

  .head + .account {
    border-top: 0;
  }

  .account-head {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 8px;
    min-height: 30px;
  }

  .account-label {
    display: flex;
    align-items: center;
    gap: 6px;
    min-width: 0;
  }

  .account-name {
    font-size: 13px;
    color: var(--am-muted);
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .here {
    flex: none;
    display: flex;
    color: var(--am-ink);
  }

  .problem {
    margin: 2px 0 4px;
    font-size: 12px;
    color: var(--am-warn);
  }

  .badges {
    flex: none;
    display: flex;
    align-items: center;
    gap: 6px;
  }

  .badge {
    font-size: 11px;
    font-weight: 600;
    padding: 3px 8px;
    border-radius: 999px;
    background: var(--am-inset);
    color: var(--am-muted);
  }

  .badge.stale {
    font-weight: 500;
    background: transparent;
    box-shadow: inset 0 0 0 1px var(--am-hair);
  }

  .row {
    position: relative;
    display: grid;
    grid-template-columns: minmax(108px, auto) minmax(0, 1fr) 46px auto;
    grid-template-rows: auto auto;
    column-gap: 10px;
    align-items: center;
    padding: 5px 0;
  }

  .row.kv {
    display: flex;
    justify-content: space-between;
    align-items: center;
    gap: 12px;
  }

  .label {
    font-size: 14px;
    white-space: nowrap;
  }

  /* The whole row opens its history. */
  .history-toggle {
    position: absolute;
    inset: 0 -8px;
    z-index: 1;
    border: 0;
    border-radius: 10px;
    background: transparent;
    cursor: pointer;
    -webkit-tap-highlight-color: transparent;
  }

  .chevron {
    display: inline-block;
    vertical-align: -1px;
    color: var(--am-muted);
    transition: transform 0.18s ease;
  }

  .chevron.open {
    transform: rotate(90deg);
  }

  .bar {
    position: relative;
    height: 14px;
    display: flex;
    align-items: flex-end;
    justify-content: space-between;
  }

  .tick {
    display: block;
    border-radius: 1px;
    width: 1px;
    height: 10px;
    background: var(--am-tick-off);
  }

  .tick.on {
    width: 2px;
    height: 14px;
    background: var(--tick-color);
  }

  .pace {
    position: absolute;
    bottom: -2px;
    height: 18px;
    width: 2px;
    border-radius: 1px;
    background: var(--am-pace);
  }

  .num {
    font-variant-numeric: tabular-nums;
    letter-spacing: -0.03em;
  }

  .pct {
    font-size: 20px;
    font-weight: 300;
    text-align: right;
  }

  .reset {
    font-size: 13px;
    text-align: right;
    color: var(--am-muted);
    white-space: nowrap;
    min-width: 50px;
  }

  .today {
    grid-column: 2;
    grid-row: 2;
    font-size: 11px;
    color: var(--am-muted);
    padding-top: 3px;
  }

  .amount {
    font-size: 20px;
    font-weight: 300;
    text-align: right;
    white-space: nowrap;
  }

  .sr-only {
    position: absolute;
    width: 1px;
    height: 1px;
    margin: -1px;
    padding: 0;
    overflow: hidden;
    clip: rect(0, 0, 0, 0);
    white-space: nowrap;
    border: 0;
  }

  .spin {
    display: flex;
    animation: am-spin 0.9s linear infinite;
  }

  @keyframes am-spin {
    to {
      transform: rotate(360deg);
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .spin,
    .updating {
      animation: none;
    }

    .chevron {
      transition: none;
    }
  }

  @media (min-width: 1280px) {
    .card {
      padding: 16px 20px 8px;
    }

    .row {
      grid-template-columns: 116px minmax(0, 1fr) 48px 54px;
      column-gap: 12px;
    }
  }
</style>
