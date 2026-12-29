<!--
  The By model card: each model, with its color from the chart, its share of
  the total and its amount in the metric shown.
-->
<script lang="ts">
  import { formatMetric, metricValue } from "./format.js";
  import type { PageStore } from "./store.svelte.js";
  import { m } from "./strings.js";
  import { formatShare, rankedModels, total } from "./tokens.js";

  let { store }: { store: PageStore } = $props();

  let metric = $derived(store.metric);
  let models = $derived(rankedModels(store.usage?.series.models ?? [], metric));
  let sum = $derived(total(models, metric));
</script>

{#if models.length > 0}
  <section class="card surface" aria-label={m.by_model()}>
    <h2>{m.by_model()}</h2>
    <ul class:old={store.usageIsOld}>
      {#each models as model (model.name)}
        <li>
          <span class="dot" aria-hidden="true" style:background={model.color}></span>
          <span class="name">{model.name}</span>
          <span class="share num">{formatShare(metricValue(model, metric), sum)}</span>
          <span class="value num">{formatMetric(metricValue(model, metric), metric)}</span>
        </li>
      {/each}
    </ul>
  </section>
{/if}

<style>
  .card {
    padding: 14px 18px 6px;
  }

  h2 {
    margin: 0 0 4px;
    font-size: 20px;
    font-weight: 500;
    letter-spacing: -0.02em;
    line-height: 1.2;
  }

  ul {
    list-style: none;
    margin: 0;
    padding: 0;
  }

  li {
    display: grid;
    grid-template-columns: 12px minmax(0, 1fr) auto minmax(64px, auto);
    column-gap: 12px;
    align-items: center;
    min-height: 46px;
    border-top: 1px solid var(--am-hair);
  }

  li:first-child {
    border-top: 0;
  }

  .dot {
    width: 10px;
    height: 10px;
    border-radius: 3px;
  }

  .name {
    font-size: 15px;
    white-space: nowrap;
    overflow: hidden;
    text-overflow: ellipsis;
  }

  .share {
    font-size: 13px;
    color: var(--am-muted);
    text-align: right;
  }

  .value {
    font-size: 17px;
    font-weight: 300;
    text-align: right;
    white-space: nowrap;
  }

  @media (min-width: 1280px) {
    .card {
      padding: 14px 22px 6px;
    }

    li {
      grid-template-columns: 12px minmax(0, 1fr) auto minmax(72px, auto);
      min-height: 42px;
    }

    .name {
      font-size: 14px;
    }
  }
</style>
