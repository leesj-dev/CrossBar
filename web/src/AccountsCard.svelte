<!--
  A Mac's card on the Accounts tab: a row per app with the account it uses. A
  row opens the accounts the app can use, and tapping one changes to it.
-->
<script lang="ts">
  import { accountDetail, ago } from "./accounts.js";
  import type { AppAccount, ChangeRequest, Mac, MacApp } from "./api.js";
  import Icon from "./Icon.svelte";
  import { m } from "./strings.js";

  interface Props {
    mac: Mac;
    /** What is left of each account's limits. */
    left: ReadonlyMap<string, string>;
    canChange: boolean;
    now: number;
    /** The change this page has running, on any Mac. */
    changing: ChangeRequest | null;
    /** Why the last change didn't happen. */
    problem: { mac: string; app: string; message: string } | null;
    onchange: (app: string, accountId: string) => void;
  }

  let { mac, left, canChange, now, changing, problem, onchange }: Props = $props();

  // One app's accounts are open at a time, so the card stays short on a phone.
  let openApp: string | null = $state(null);
  let showsUnused = $state(false);

  let hasUnused = $derived(mac.apps.some((app) => app.presence === "unused"));
  let apps = $derived(mac.apps.filter((app) => app.presence !== "unused" || showsUnused));

  function isChanging(app: MacApp): boolean {
    return (
      app.changing_to !== undefined || (changing?.mac === mac.id && changing.app === app.app)
    );
  }

  function inUse(app: MacApp): string {
    const names = app.accounts.filter((account) => account.in_use).map((account) => account.name);
    return names.length > 0 ? names.join(", ") : m.not_signed_in();
  }
</script>

{#snippet content(app: MacApp, account: AppAccount)}
  {@const detail = accountDetail(app, account, left.get(account.account_id))}
  <span class="check">{#if account.in_use}<Icon name="check" size={14} />{/if}</span>
  <span class="text">
    <span class="name">{account.name}</span>
    {#if detail}<span class="detail num">{detail}</span>{/if}
  </span>
{/snippet}

<section class="card" class:offline={!mac.online} aria-label={mac.name}>
  <div class="head">
    <Icon name="laptop" size={20} stroke={1.8} />
    <h2>{mac.name}</h2>
    {#if !mac.online && mac.last_seen_at}
      <span class="seen">{m.last_seen({ time: ago(mac.last_seen_at, now) })}</span>
    {/if}
  </div>
  {#if mac.apps.length === 0}<p class="none">{m.no_apps()}</p>{/if}

  {#each apps as app (app.app)}
    {@const open = openApp === app.app}
    <div class="app">
      <button
        type="button"
        class="row"
        aria-expanded={open}
        onclick={() => (openApp = open ? null : app.app)}
      >
        <span class="label">
          {app.name}
          <span class="chevron" class:open><Icon name="chevron" size={11} /></span>
        </span>
        {#if isChanging(app)}
          <span class="current">
            <span class="spin"><Icon name="refresh" size={12} /></span>
            {m.changing()}
          </span>
        {:else}
          <span class="current"><span class="current-name">{inUse(app)}</span></span>
        {/if}
      </button>
      {#if app.problem && mac.online}<p class="note">{app.problem}</p>{/if}
      {#if problem?.mac === mac.id && problem.app === app.app}
        <p class="note failed" role="alert">{problem.message}</p>
      {/if}
      {#if open && app.accounts.length > 0}
        <ul>
          {#each app.accounts as account (account.account_id)}
            <li aria-current={account.in_use ? "true" : undefined}>
              {#if canChange && mac.online && !account.in_use && account.state === "ready"}
                <button
                  type="button"
                  class="account"
                  disabled={changing !== null || isChanging(app)}
                  onclick={() => onchange(app.app, account.account_id)}
                >
                  {@render content(app, account)}
                </button>
              {:else}
                <div class="account">{@render content(app, account)}</div>
              {/if}
            </li>
          {/each}
        </ul>
      {/if}
    </div>
  {/each}

  {#if hasUnused}
    <button type="button" class="unused" onclick={() => (showsUnused = !showsUnused)}>
      {showsUnused ? m.hide_unused() : m.show_unused()}
    </button>
  {/if}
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
    display: flex;
    align-items: center;
    gap: 8px;
    min-height: 30px;
    margin-bottom: 2px;
  }

  h2 {
    min-width: 0;
    font-size: 20px;
    font-weight: 500;
    letter-spacing: -0.02em;
    line-height: 1.2;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .seen {
    flex: none;
    margin-left: auto;
    font-size: 12px;
    color: var(--am-muted);
  }

  .none {
    padding: 8px 0 12px;
    font-size: 13px;
    color: var(--am-muted);
  }

  .offline .row,
  .offline ul {
    opacity: 0.55;
  }

  .app {
    padding: 4px 0;
    border-top: 1px solid var(--am-hair);
  }

  .head + .app {
    border-top: 0;
  }

  .row {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 12px;
    width: 100%;
    min-height: 44px;
    text-align: left;
    -webkit-tap-highlight-color: transparent;
  }

  .label {
    flex: none;
    font-size: 14px;
    white-space: nowrap;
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

  .current {
    display: inline-flex;
    align-items: center;
    gap: 5px;
    min-width: 0;
    font-size: 13px;
    color: var(--am-muted);
  }

  .current-name {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .note {
    margin: 2px 0 8px;
    padding: 8px 12px;
    border-radius: 12px;
    background: var(--am-inset);
    font-size: 13px;
  }

  .note.failed {
    color: var(--am-hot);
  }

  ul {
    margin: 4px 0 8px;
    padding: 4px 0;
    border-radius: 16px;
    background: var(--am-inset);
    list-style: none;
  }

  li + li {
    border-top: 1px solid var(--am-hair);
  }

  .account {
    display: flex;
    align-items: center;
    gap: 8px;
    width: 100%;
    min-height: 44px;
    padding: 6px 12px;
    text-align: left;
    -webkit-tap-highlight-color: transparent;
  }

  .check {
    flex: none;
    width: 14px;
  }

  .text {
    display: flex;
    flex-direction: column;
    min-width: 0;
  }

  .name {
    font-size: 14px;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .detail {
    font-size: 12px;
    color: var(--am-muted);
  }

  .num {
    font-variant-numeric: tabular-nums;
    letter-spacing: -0.03em;
  }

  .unused {
    width: 100%;
    min-height: 44px;
    border-top: 1px solid var(--am-hair);
    font-size: 13px;
    font-weight: 500;
    color: var(--am-muted);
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
    .spin {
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
  }
</style>
