<!--
  agentsmeter: a phone-first page with the plan limits of every coding-agent
  account and the accounts the Mac's apps use. On a phone it has Limits and
  Accounts tabs; on a wide screen both show side by side.
-->
<script lang="ts">
  import { onMount } from "svelte";
  import AccountsCard from "./AccountsCard.svelte";
  import { accountsLeft, usedBy } from "./accounts.js";
  import ChangeDialog from "./ChangeDialog.svelte";
  import Icon from "./Icon.svelte";
  import LimitsCard from "./LimitsCard.svelte";
  import { buildProviders, distributeColumns, type LimitView } from "./limits.js";
  import Pairing from "./Pairing.svelte";
  import { takeCode } from "./pairing.js";
  import SegGroup from "./SegGroup.svelte";
  import { PageStore, type Question } from "./store.svelte.js";
  import { m } from "./strings.js";

  let { store = new PageStore() }: { store?: PageStore } = $props();

  const TABS = [
    { id: "limits", label: m.tab_limits() },
    { id: "accounts", label: m.tab_accounts() },
  ];
  // ?tab=accounts opens the Accounts tab, for a bookmark or shortcut.
  let tab = $state(
    new URLSearchParams(window.location.search).get("tab") === "accounts" ? "accounts" : "limits",
  );
  let tabIndex = $derived(TABS.findIndex(({ id }) => id === tab));

  let code = $state(takeCode());

  /** A code works once, so a phone that was removed doesn't get it filled in again. */
  async function connect(entered: string): Promise<void> {
    await store.pair(entered);
    code = "";
  }

  const WIDE_QUERY = "(min-width: 1280px)";
  let desktop = $state(false);
  let now = $state(Date.now());

  onMount(() => {
    const media = window.matchMedia(WIDE_QUERY);
    desktop = media.matches;
    const onMedia = (event: MediaQueryListEvent) => (desktop = event.matches);
    media.addEventListener("change", onMedia);

    // A hidden page runs nothing; coming back to it or its window refreshes it.
    let ticker: ReturnType<typeof setInterval> | undefined;
    const startTicker = () => {
      clearInterval(ticker);
      ticker = setInterval(() => (now = Date.now()), 30_000);
    };
    const onVisibility = () => {
      if (document.visibilityState === "visible") {
        now = Date.now();
        startTicker();
        void store.resume();
      } else {
        clearInterval(ticker);
        store.pause();
      }
    };
    document.addEventListener("visibilitychange", onVisibility);
    // Another window can take focus while this page stays visible.
    window.addEventListener("focus", onVisibility);
    if (document.visibilityState === "visible") startTicker();
    else store.pause();

    void store.open();

    return () => {
      media.removeEventListener("change", onMedia);
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener("focus", onVisibility);
      clearInterval(ticker);
      store.pause();
    };
  });

  // Countdowns are measured from the moment the data arrived.
  $effect(() => {
    void store.limits;
    now = Date.now();
  });

  let accounts = $derived(store.limits?.accounts ?? []);
  let providers = $derived(buildProviders(accounts, now));
  let columns = $derived(distributeColumns(providers, desktop ? 2 : 1));
  let macs = $derived(store.apps?.macs ?? []);
  let users = $derived(usedBy(macs));
  let left = $derived(accountsLeft(accounts));

  /** The words come from the Mac that would change, so with several it has to say which. */
  function question(asked: Question): Question {
    const mac = macs.length > 1 ? macs.find(({ id }) => id === asked.request.mac) : undefined;
    return mac
      ? { ...asked, message: m.change_on({ mac: mac.name, message: asked.message }) }
      : asked;
  }

  const viewOptions = [
    { value: "used" as LimitView, label: m.history_used() },
    { value: "left" as LimitView, label: m.history_left() },
  ];

  function onTabKeydown(event: KeyboardEvent): void {
    let next = tabIndex;
    if (event.key === "ArrowRight") next = (tabIndex + 1) % TABS.length;
    else if (event.key === "ArrowLeft") next = (tabIndex + TABS.length - 1) % TABS.length;
    else return;
    event.preventDefault();
    tab = TABS[next]!.id;
    document.getElementById(`am-tab-${tab}`)?.focus();
  }
</script>

<div class="am">
  <main class="page">
    <header>
      <div class="bar">
        <h1>agentsmeter</h1>
        {#if !store.needsPairing}
          <div class="actions">
            {#if desktop || tab === "limits"}
              <SegGroup
                label={m.limit_view_label()}
                options={viewOptions}
                value={store.limitView}
                onselect={(view) => store.setLimitView(view)}
              />
            {/if}
            <button
              type="button"
              class="refresh"
              aria-label={m.refresh_all()}
              onclick={() => void store.refresh()}
            >
              <span class="refresh-icon" class:spin={store.refreshing}>
                <Icon name="refresh" size={16} stroke={1.8} />
              </span>
              <span class="refresh-text" aria-hidden="true">{m.refresh_all()}</span>
            </button>
          </div>
        {/if}
      </div>
      {#if !desktop && !store.needsPairing}
        <div class="tabs" role="tablist" aria-label={m.tabs_label()}>
          <span
            class="tab-thumb"
            aria-hidden="true"
            style:transform={`translateX(${tabIndex * 100}%)`}
          ></span>
          {#each TABS as { id, label } (id)}
            <button
              type="button"
              role="tab"
              id={`am-tab-${id}`}
              aria-selected={tab === id}
              aria-controls={`am-panel-${id}`}
              tabindex={tab === id ? 0 : -1}
              onclick={() => (tab = id)}
              onkeydown={onTabKeydown}
            >
              {label}
            </button>
          {/each}
        </div>
      {/if}
    </header>

    {#if store.outdated}
      <div class="notice" role="alert">
        <span>{m.updated()}</span>
        <button type="button" onclick={() => window.location.reload()}>{m.reload()}</button>
      </div>
    {:else if store.unreachable}
      <div class="notice error" role="alert">
        <span>{m.no_answer()}</span>
        <button type="button" onclick={() => void store.open()}>{m.retry()}</button>
      </div>
    {/if}

    {#if store.needsPairing}
      <Pairing {code} {connect} />
    {:else}
      <div class="panels">
        {#if desktop || tab === "accounts"}
          <div
            class="panel"
            role={desktop ? undefined : "tabpanel"}
            id="am-panel-accounts"
            aria-labelledby={desktop ? undefined : "am-tab-accounts"}
          >
            {#if desktop}<h2>{m.tab_accounts()}</h2>{/if}

            {#if store.appsError}
              <div class="notice error" role="alert">
                <span>{m.accounts_load_error({ error: store.appsError })}</span>
                <button type="button" onclick={() => void store.loadApps()}>{m.retry()}</button>
              </div>
            {/if}
            {#each macs as mac (mac.id)}
              <AccountsCard
                {mac}
                {left}
                {now}
                canChange={store.apps!.can_change}
                changing={store.changing}
                problem={store.changeError}
                onchange={(app, account_id) => void store.change({ mac: mac.id, app, account_id })}
              />
            {/each}
            {#if macs.length > 0 && !store.apps!.can_change}
              <p class="subtle">{m.view_only()}</p>
            {/if}
          </div>
        {/if}

        {#if desktop || tab === "limits"}
          <div
            class="panel"
            role={desktop ? undefined : "tabpanel"}
            id="am-panel-limits"
            aria-labelledby={desktop ? undefined : "am-tab-limits"}
          >
            {#if desktop}<h2>{m.tab_limits()}</h2>{/if}

            {#if store.limitsError}
              <div class="notice error" role="alert">
                <span>{m.limits_load_error({ error: store.limitsError })}</span>
                <button type="button" onclick={() => void store.loadLimits()}>{m.retry()}</button>
              </div>
            {/if}
            {#if store.limits?.updated_at && accounts.length === 0 && !store.refreshing}
              <p class="subtle">{m.limits_empty()}</p>
            {/if}

            <div class="columns" class:two={desktop}>
              {#each columns as column, c (c)}
                <div class="column">
                  {#each column as provider (provider.kind)}
                    <LimitsCard
                      {provider}
                      view={store.limitView}
                      refreshing={store.refreshing}
                      usedBy={users}
                      timezone={store.timezone}
                      burnRates={store.burnRates.filter(
                        (rate) => rate.provider_kind === provider.kind,
                      )}
                      loadHistory={store.loadHistory}
                    />
                  {/each}
                </div>
              {/each}
            </div>
          </div>
        {/if}
      </div>
    {/if}
  </main>

  {#if store.question && !store.needsPairing}
    <ChangeDialog
      question={question(store.question)}
      onconfirm={() => store.confirmChange()}
      oncancel={() => store.dismissQuestion()}
    />
  {/if}
</div>

<style>
  .am {
    /* Light theme. */
    --am-ground: radial-gradient(130% 55% at 50% -12%, #c9dcff 0%, #e3eaf6 45%, #eceef2 75%);
    --am-ink: #111318;
    --am-on-ink: #eceef2;
    --am-muted: #5f6470;
    --am-hair: rgba(17, 19, 24, 0.1);
    --am-surface: linear-gradient(
      180deg,
      rgba(250, 251, 253, 0.6) 0%,
      rgba(226, 232, 242, 0.5) 100%
    );
    --am-wash: radial-gradient(
      120% 110% at 70% 0%,
      rgba(96, 150, 255, 0.1) 0%,
      rgba(96, 150, 255, 0.03) 55%,
      rgba(96, 150, 255, 0) 100%
    );
    --am-card-shadow:
      inset 0 1px 0 rgba(255, 255, 255, 0.95), inset 0 -1px 0 rgba(20, 30, 60, 0.07),
      0 0 0 1px rgba(255, 255, 255, 0.55), 0 2px 4px rgba(20, 30, 60, 0.06),
      0 20px 36px -20px rgba(20, 30, 60, 0.5);
    --am-chip: linear-gradient(180deg, #ffffff, #eef0f4);
    --am-chip-shadow: inset 0 1px 0 #ffffff, 0 6px 14px -8px rgba(20, 30, 60, 0.45);
    --am-inset: rgba(17, 19, 24, 0.05);
    --am-seg-on: linear-gradient(180deg, #ffffff, #f3f4f7);
    --am-seg-shadow: 0 2px 6px -2px rgba(20, 30, 60, 0.3);
    --am-tick-on: #007aff;
    --am-tick-off: rgba(17, 19, 24, 0.18);
    --am-pace: #111318;
    --am-warn: #b45309;
    --am-hot: #dc2626;
    --am-tip-bg: #111318;
    --am-tip-ink: #f4f4f2;
    --am-tip-border: rgba(17, 19, 24, 0.08);

    position: relative;
    width: 100%;
    min-height: 100lvh;
    overflow-x: hidden;
    background: var(--am-ground);
    color: var(--am-ink);
    font-family: "Geist", system-ui, -apple-system, sans-serif;
    font-feature-settings: normal;
    line-height: 1.5;
  }

  @media (prefers-color-scheme: dark) {
    .am {
      --am-ground: radial-gradient(130% 55% at 50% -12%, #4a1e08 0%, #160904 45%, #000 75%);
      --am-ink: #f4f4f2;
      --am-on-ink: #000000;
      --am-muted: #9c9c98;
      --am-hair: rgba(255, 255, 255, 0.12);
      --am-surface: linear-gradient(180deg, rgba(44, 44, 44, 0.78) 0%, rgba(16, 16, 16, 0.72) 100%);
      --am-wash: radial-gradient(
        120% 110% at 70% 0%,
        rgba(255, 110, 50, 0.11) 0%,
        rgba(255, 110, 50, 0.04) 55%,
        rgba(255, 110, 50, 0) 100%
      );
      --am-card-shadow:
        inset 0 1px 0 rgba(255, 255, 255, 0.07), 0 18px 30px -18px rgba(0, 0, 0, 0.9);
      --am-chip: linear-gradient(180deg, #262626, #151515);
      --am-chip-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.08), 0 6px 14px -6px rgba(0, 0, 0, 0.8);
      --am-inset: rgba(255, 255, 255, 0.07);
      --am-seg-on: linear-gradient(180deg, #3a3a3a, #262626);
      --am-seg-shadow: inset 0 1px 0 rgba(255, 255, 255, 0.1);
      --am-tick-on: #0a84ff;
      --am-tick-off: rgba(255, 255, 255, 0.18);
      --am-pace: #f4f4f2;
      --am-warn: #ffb224;
      --am-hot: #ff5c47;
      --am-tip-bg: rgba(32, 32, 34, 0.94);
      --am-tip-ink: #f4f4f2;
      --am-tip-border: rgba(255, 255, 255, 0.14);
    }
  }

  .page {
    box-sizing: border-box;
    width: 100%;
    max-width: 560px;
    min-height: 100%;
    margin: 0 auto;
    padding: calc(18px + env(safe-area-inset-top)) calc(16px + env(safe-area-inset-right))
      calc(32px + env(safe-area-inset-bottom)) calc(16px + env(safe-area-inset-left));
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  header {
    display: flex;
    flex-direction: column;
    gap: 14px;
    padding: 6px 4px 4px;
  }

  .bar {
    display: flex;
    align-items: center;
    justify-content: space-between;
  }

  h1 {
    /* Puts the middle of the lowercase letters level with the controls'. */
    position: relative;
    top: -0.125em;
    margin: 0;
    font-family: "Gloock", Georgia, serif;
    /* Leaves room for the toggle and Refresh on a narrow phone. */
    font-size: clamp(20px, calc((100vw - 204px) * 0.178), 36px);
    font-weight: 400;
    line-height: 1;
    letter-spacing: -0.01em;
  }

  .actions {
    display: flex;
    align-items: center;
    gap: 10px;
  }

  /* As tall as the toggle beside it, 44px to touch. */
  .refresh {
    position: relative;
    width: 38px;
    height: 38px;
    border-radius: 19px;
    border: 0;
    padding: 0;
    background: var(--am-chip);
    box-shadow: var(--am-chip-shadow);
    color: inherit;
    font: inherit;
    display: flex;
    align-items: center;
    justify-content: center;
    cursor: pointer;
    -webkit-tap-highlight-color: transparent;
  }

  .refresh::after {
    content: "";
    position: absolute;
    inset: -3px;
  }

  .refresh-text {
    display: none;
  }

  .tabs {
    position: relative;
    display: flex;
    padding: 4px;
    border-radius: 999px;
    background: var(--am-inset);
  }

  .tab-thumb {
    position: absolute;
    top: 4px;
    bottom: 4px;
    left: 4px;
    width: calc((100% - 8px) / 2);
    border-radius: 999px;
    background: var(--am-seg-on);
    box-shadow: var(--am-seg-shadow);
    pointer-events: none;
    transition: transform 0.26s cubic-bezier(0.22, 1, 0.36, 1);
  }

  .tabs button {
    position: relative;
    z-index: 1;
    flex: 1;
    min-height: 44px;
    padding: 0 20px;
    border: 0;
    border-radius: 999px;
    background: transparent;
    color: var(--am-muted);
    font: inherit;
    font-size: 15px;
    font-weight: 600;
    cursor: pointer;
    transition: color 0.18s ease;
    -webkit-tap-highlight-color: transparent;
  }

  .tabs button[aria-selected="true"] {
    color: var(--am-ink);
  }

  .panels {
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  .panel {
    display: flex;
    flex-direction: column;
    gap: 14px;
    min-width: 0;
    animation: amPanelIn 0.22s cubic-bezier(0.22, 1, 0.36, 1);
  }

  @keyframes amPanelIn {
    from {
      opacity: 0;
      transform: translateY(6px);
    }
    to {
      opacity: 1;
      transform: translateY(0);
    }
  }

  @media (prefers-reduced-motion: reduce) {
    .tab-thumb,
    .tabs button {
      transition: none;
    }
    .panel {
      animation: none;
    }
  }

  .columns {
    display: flex;
    flex-direction: column;
    gap: 14px;
  }

  .column {
    display: flex;
    flex-direction: column;
    gap: 14px;
    min-width: 0;
  }

  .notice {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    margin: 0;
    padding: 12px 16px;
    border-radius: 18px;
    font-size: 14px;
    background: var(--am-surface);
    box-shadow: var(--am-card-shadow);
    backdrop-filter: blur(18px) saturate(140%);
    -webkit-backdrop-filter: blur(18px) saturate(140%);
  }

  .notice.error {
    color: var(--am-hot);
  }

  .notice button {
    flex: none;
    min-height: 44px;
    padding: 0 8px;
    border: 0;
    background: transparent;
    color: var(--am-ink);
    font: inherit;
    font-weight: 600;
    cursor: pointer;
  }

  .subtle {
    margin: 0 6px;
    font-size: 12px;
    color: var(--am-muted);
  }

  .refresh-icon {
    display: flex;
  }

  .spin {
    animation: am-spin 0.9s linear infinite;
  }

  @keyframes am-spin {
    to {
      transform: rotate(360deg);
    }
  }

  .am :global(button:focus-visible) {
    outline: 2px solid #3b82f6;
    outline-offset: 3px;
  }

  @media (prefers-reduced-motion: reduce) {
    .spin {
      animation: none;
    }
  }

  @media (min-width: 1280px) {
    .am {
      --am-ground: radial-gradient(90% 60% at 50% -15%, #c9dcff 0%, #e3eaf6 45%, #eceef2 75%);
    }

    @media (prefers-color-scheme: dark) {
      .am {
        --am-ground: radial-gradient(90% 60% at 50% -15%, #4a1e08 0%, #160904 45%, #000 75%);
      }
    }

    .page {
      max-width: none;
      padding: calc(28px + env(safe-area-inset-top)) 36px 36px;
      gap: 22px;
    }

    header {
      padding: 0;
    }

    h1 {
      top: 0;
      font-size: 42px;
    }

    .refresh {
      width: auto;
      padding: 0 14px 0 11px;
      gap: 6px;
      font-size: 13px;
      font-weight: 500;
    }

    .refresh-text {
      display: inline;
    }

    .panels {
      display: grid;
      /* Two limits cards share the wider side, so it gets the extra room. */
      grid-template-columns: minmax(430px, 1fr) minmax(0, 2fr);
      gap: 28px;
      align-items: start;
    }

    h2 {
      margin: 0 6px;
      font-size: 22px;
      font-weight: 500;
      letter-spacing: -0.02em;
    }

    .columns.two {
      display: grid;
      grid-template-columns: repeat(2, minmax(0, 1fr));
      gap: 20px;
      align-items: start;
    }

    .column {
      gap: 20px;
    }
  }
</style>
