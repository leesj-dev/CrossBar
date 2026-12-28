<!--
  A provider's burn rate: how far its 5-hour limit goes for the same recorded
  cost, as a percent of what is typical. The number is the latest value; the
  curve shows the last days, and pointing at it, or tapping it, reads one time.
  The dashed line is what to expect: 100%, or more in a promotion.
-->
<script lang="ts">
  import type { LimitBurnRate } from "./api.js";
  import { m } from "./strings.js";
  import { LOW_PERCENT, burnChart, nearestPoint, timeLabel } from "./burn.js";
  import { bucketRange } from "./format.js";

  let { rate }: { rate: LimitBurnRate } = $props();

  let selected: string | null = $state(null);

  let label = $derived(m.burn_label({ models: rate.models }));
  let chart = $derived(burnChart(rate));
  let latest = $derived(chart.points.at(-1)!);
  let percent = $derived(Math.round(latest.percent));
  let shown = $derived(chart.points.find((point) => point.time === selected));
  let mark = $derived(shown ?? latest);

  function onpointer(event: PointerEvent & { currentTarget: HTMLElement }): void {
    const { left, width } = event.currentTarget.getBoundingClientRect();
    const at = nearestPoint(chart.points, ((event.clientX - left) / width) * 100);
    selected = chart.points[at]!.time;
  }

  function onkeydown(event: KeyboardEvent): void {
    const at = chart.points.indexOf(mark);
    let next = at;
    if (event.key === "ArrowRight") next = Math.min(chart.points.length - 1, at + 1);
    else if (event.key === "ArrowLeft") next = Math.max(0, at - 1);
    else if (event.key === "Home") next = 0;
    else if (event.key === "End") next = chart.points.length - 1;
    else return;
    event.preventDefault();
    selected = chart.points[next]!.time;
  }
</script>

<div class="burn" role="group" aria-label={label}>
  <span class="title">{label}</span>
  <span class="number num" class:low={percent < LOW_PERCENT}>{percent}%</span>
  {#if shown}
    <div class="tip num" role="status">
      <span>{timeLabel(shown.time)}</span>
      <span class="tip-value">{Math.round(shown.percent)}%</span>
    </div>
  {/if}
  <div
    class="plot"
    role="slider"
    tabindex="0"
    aria-label={m.burn_chart({ label })}
    aria-valuemin={0}
    aria-valuemax={chart.points.length - 1}
    aria-valuenow={chart.points.indexOf(mark)}
    aria-valuetext={`${timeLabel(mark.time)}, ${Math.round(mark.percent)}%`}
    onpointerdown={onpointer}
    onpointermove={onpointer}
    onpointerleave={(event) => {
      // A finger that lifts leaves too; its reading stays until focus moves.
      if (event.pointerType !== "touch") selected = null;
    }}
    onfocus={() => (selected ??= latest.time)}
    onblur={() => (selected = null)}
    {onkeydown}
  >
    {#each chart.references as reference (reference.left)}
      <span
        class="reference num"
        style:left={`${reference.left}%`}
        style:width={`${reference.width}%`}
        style:bottom={`${100 - reference.y}%`}
      >
        {reference.factor === 1
          ? "100%"
          : m.burn_promotion({ factor: reference.factor })}
      </span>
    {/each}
    <svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">
      <path class="gaps" d={chart.gaps} />
      <path d={chart.line} />
    </svg>
    {#if shown}
      <span class="cursor" aria-hidden="true" style:left={`${shown.x}%`}></span>
    {/if}
    <span class="dot" aria-hidden="true" style:left={`${mark.x}%`} style:top={`${mark.y}%`}></span>
  </div>
  <div class="x num" aria-hidden="true">
    {#each chart.days as day (day.date)}
      <span style:left={`${day.x}%`}>{bucketRange(day.date, undefined, "day")}</span>
    {/each}
  </div>
</div>

<style>
  .burn {
    position: relative;
    display: flex;
    flex-direction: column;
    align-items: stretch;
    padding: 12px 0 8px;
    border-top: 1px solid var(--am-hair);
  }

  .title {
    font-size: 13px;
    color: var(--am-muted);
  }

  .num {
    font-variant-numeric: tabular-nums;
    letter-spacing: -0.03em;
  }

  .number {
    font-size: 34px;
    font-weight: 300;
    line-height: 1.2;
  }

  .number.low {
    color: var(--am-warn);
  }

  /* Beside the number, over empty space, so that it never covers the line. */
  .tip {
    position: absolute;
    top: 16px;
    right: 0;
    display: flex;
    flex-direction: column;
    align-items: flex-end;
    padding: 5px 10px;
    border: 1px solid var(--am-tip-border);
    border-radius: 10px;
    background: var(--am-tip-bg);
    color: var(--am-tip-ink);
    font-size: 11px;
    line-height: 1.3;
    white-space: nowrap;
    pointer-events: none;
  }

  .tip-value {
    font-size: 16px;
  }

  .plot {
    position: relative;
    height: 140px;
    margin-top: 6px;
    border-bottom: 1px solid var(--am-hair);
    cursor: crosshair;
    touch-action: pan-y;
    -webkit-tap-highlight-color: transparent;
  }

  .plot:focus-visible {
    outline: 2px solid var(--am-ink);
    outline-offset: 2px;
    border-radius: 4px;
  }

  svg {
    position: absolute;
    inset: 0;
    width: 100%;
    height: 100%;
    overflow: visible;
  }

  path {
    fill: none;
    stroke: var(--am-tick-on);
    stroke-width: 2;
    stroke-linecap: round;
    stroke-linejoin: round;
    vector-effect: non-scaling-stroke;
  }

  .gaps {
    stroke-width: 1.5;
    opacity: 0.3;
  }

  .reference {
    position: absolute;
    border-bottom: 1px dashed var(--am-muted);
    color: var(--am-muted);
    font-size: 10px;
    line-height: 1.4;
    white-space: nowrap;
  }

  .cursor {
    position: absolute;
    top: 0;
    bottom: 0;
    border-left: 1px solid var(--am-hair);
  }

  .dot {
    position: absolute;
    width: 8px;
    height: 8px;
    margin: -4px 0 0 -4px;
    border-radius: 50%;
    background: var(--am-tick-on);
  }

  .x {
    position: relative;
    height: 18px;
    padding-top: 4px;
    font-size: 10px;
    color: var(--am-muted);
  }

  .x span {
    position: absolute;
    transform: translateX(-50%);
    white-space: nowrap;
  }
</style>
