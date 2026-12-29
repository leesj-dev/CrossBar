// Pure view logic for the Tokens tab: ranking by the metric shown, the chart's
// bars and their labels, and the days it can show.

import type { UsageBucket, UsageModel, UsageSeries } from "./api.js";
import { addDays, clockRange, dayLabel, formatMetric, metricValue, type Metric } from "./format.js";

/**
 * The big number split into its large part and the smaller suffix drawn
 * beside it: 38.4M reads {38.4, M}, $41.20 reads {$41, .20}.
 */
export function splitBigNumber(value: number, metric: Metric): { value: string; unit: string } {
  const text = formatMetric(value, metric);
  if (metric === "cost") {
    const dot = text.lastIndexOf(".");
    return { value: text.slice(0, dot), unit: text.slice(dot) };
  }
  const match = /^([\d.]+)([A-Z]?)$/.exec(text);
  return match ? { value: match[1]!, unit: match[2]! } : { value: text, unit: "" };
}

/** Share of a total as 45.6%, with <0.1% for a nonzero share that rounds to 0. */
export function formatShare(part: number, total: number): string {
  if (total <= 0 || part <= 0) return "0%";
  const percent = (part / total) * 100;
  return percent < 0.05 ? "<0.1%" : `${percent.toFixed(1)}%`;
}

export function total(rows: { tokens: number; cost: number }[], metric: Metric): number {
  return rows.reduce((sum, row) => sum + metricValue(row, metric), 0);
}

type Row = { name: string; tokens: number; cost: number };

function largestFirst<T extends Row>(rows: T[], metric: Metric): T[] {
  return rows.toSorted(
    (a, b) => metricValue(b, metric) - metricValue(a, metric) || a.name.localeCompare(b.name),
  );
}

/** The models with something in the metric, the largest first. */
export function rankedModels<T extends Row>(models: T[], metric: Metric): T[] {
  return largestFirst(
    models.filter((model) => metricValue(model, metric) > 0),
    metric,
  );
}

/** All tools that were used, also when their use has no price, the largest first. */
export function rankedTools<T extends Row>(tools: T[], metric: Metric): T[] {
  return largestFirst(
    tools.filter((tool) => tool.tokens > 0 || tool.cost > 0),
    metric,
  );
}

/** One bucket's amount per model, in the order of `models`. */
export function bucketSegments(
  bucket: UsageBucket,
  models: Pick<UsageModel, "name">[],
  metric: Metric,
): number[] {
  return models.map(({ name }) =>
    total(
      bucket.models.filter((model) => model.name === name),
      metric,
    ),
  );
}

/** "15:00 – 16:00" for an hour, "Dec 11" for a day. */
export function bucketRange(bucket: UsageBucket, kind: UsageSeries["bucket"]): string {
  return kind === "day" ? dayLabel(bucket.start) : clockRange(bucket.start, bucket.end);
}

/** Index of the last bucket with usage in the metric, or -1. */
export function lastActiveBucket(buckets: UsageBucket[], metric: Metric): number {
  return buckets.findLastIndex((bucket) => total(bucket.models, metric) > 0);
}

/** Short weekday of a date or a time that starts with one ("Thu"). */
export function weekdayLabel(start: string): string {
  const [year, month, day] = start.slice(0, 10).split("-").map(Number);
  return new Date(Date.UTC(year!, month! - 1, day!)).toLocaleDateString("en-US", {
    weekday: "short",
    timeZone: "UTC",
  });
}

/** Calendar date YYYY-MM-DD of an instant in an IANA timezone. */
export function dateInZone(date: Date, timeZone: string): string {
  const parts = new Intl.DateTimeFormat("en-CA", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).formatToParts(date);
  const pick = (type: string) => parts.find((part) => part.type === type)!.value;
  return `${pick("year")}-${pick("month")}-${pick("day")}`;
}

/** Heading for one day: Today, Yesterday, or `2026/12/02 Wed`. */
export function formatDay(
  day: string,
  today: string,
  labels: { today: string; yesterday: string },
): string {
  if (day === today) return labels.today;
  if (day === addDays(today, -1)) return labels.yesterday;
  return `${day.replaceAll("-", "/")} ${weekdayLabel(day)}`;
}

/** Five labels under an hourly chart: 00..24 for one day, or the hours of the last 24. */
export function hourlyXLabels(buckets: UsageBucket[], rolling: boolean): string[] {
  if (!rolling || buckets.length < 24) return ["00", "06", "12", "18", "24"];
  const hours = [0, 6, 12, 18].map((i) => buckets[i]!.start.slice(11, 13));
  const end = buckets.at(-1)!.end.slice(11, 13);
  return [...hours, end === "00" ? "24" : end];
}

/** Linearly interpolated percentile (0..1) over positive values. */
export function percentile(values: number[], p: number): number {
  const positive = values.filter((value) => value > 0).sort((a, b) => a - b);
  if (positive.length === 0) return 0;
  const index = p * (positive.length - 1);
  const low = positive[Math.floor(index)]!;
  return low + (index - Math.floor(index)) * (positive[Math.ceil(index)]! - low);
}

/**
 * The value the axis of one day has to hold: `usual` on most days, so that
 * stepping between days keeps the scale, more for a larger day, and less for
 * one under `lowShare` of it.
 */
export function dayAxisTarget(dayMax: number, usual: number, lowShare = 0.2): number {
  if (usual <= 0 || dayMax > usual) return dayMax;
  if (dayMax > 0 && dayMax <= usual * lowShare) return usual * lowShare;
  return usual;
}

/**
 * Top-left of a chart tooltip for an anchor point: right of it over the left
 * half of the plot and left of it over the right half, 8px inside the plot.
 */
export function tooltipOrigin(
  anchor: { x: number; y: number },
  size: { width: number; height: number },
  container: { width: number; height: number },
): { x: number; y: number } {
  const x = anchor.x <= container.width / 2 ? anchor.x + 12 : anchor.x - 12 - size.width;
  return {
    x: Math.max(8, Math.min(container.width - 8 - size.width, x)),
    y: Math.max(8, Math.min(container.height - 8 - size.height, anchor.y)),
  };
}

/** Balanced rows of at most `maxPerRow`, so no chip is left alone on a full row. */
export function splitChipRows<T>(items: T[], maxPerRow = 3): T[][] {
  const rows: T[][] = [];
  const count = Math.ceil(items.length / maxPerRow);
  for (let offset = 0; rows.length < count; offset += rows.at(-1)!.length) {
    const size = Math.ceil((items.length - offset) / (count - rows.length));
    rows.push(items.slice(offset, offset + size));
  }
  return rows;
}
