// Numbers, dates and chart scales as text.

export type Metric = "tokens" | "cost";

/** An amount of use in the metric being shown. */
export function metricValue(row: { tokens: number; cost: number }, metric: Metric): number {
  return metric === "cost" ? row.cost : row.tokens;
}

function trimmed(value: number, digits: number): string {
  return String(Number(value.toFixed(digits)));
}

/** 38400000 reads 38.4M, 150000 reads 150K, 842 stays 842. */
export function formatTokens(tokens: number): string {
  const abs = Math.abs(tokens);
  if (abs >= 999_950_000) return `${(tokens / 1e9).toFixed(2)}B`;
  if (abs >= 999_500) return `${(tokens / 1e6).toFixed(1)}M`;
  if (abs >= 1000) return `${Math.round(tokens / 1000)}K`;
  return String(Math.round(tokens));
}

/** 41.2 reads $41.20; a positive amount under half a cent reads <$0.01. */
export function formatCost(cost: number): string {
  if (cost > 0 && cost < 0.005) return "<$0.01";
  return "$" + cost.toLocaleString("en-US", { minimumFractionDigits: 2, maximumFractionDigits: 2 });
}

export function formatMetric(value: number, metric: Metric): string {
  return metric === "cost" ? formatCost(value) : formatTokens(value);
}

export interface Axis {
  /** Value at the top of the chart. */
  top: number;
  /** Ticks from the top down to zero. */
  ticks: number[];
}

const AXIS_STEPS = [1, 1.5, 2, 2.5, 4, 5, 10];

/**
 * A chart axis with 3 to 5 intervals whose top holds the largest bar,
 * picking the tightest round ceiling. Without data it shows `emptyStep`
 * per step (3 steps) so the axis still reads.
 */
export function niceAxis(max: number, emptyStep: number): Axis {
  if (max <= 0) {
    return { top: emptyStep * 3, ticks: [emptyStep * 3, emptyStep * 2, emptyStep, 0] };
  }
  let bestStep = emptyStep;
  let bestCount = 3;
  let bestTop = Number.POSITIVE_INFINITY;
  for (const count of [3, 4, 5]) {
    const raw = max / count;
    const magnitude = 10 ** Math.floor(Math.log10(raw));
    const normalized = raw / magnitude;
    const pick = AXIS_STEPS.find((candidate) => candidate >= normalized - 1e-9) ?? 10;
    const step = pick * magnitude;
    const top = step * count;
    if (top < bestTop - 1e-9) {
      bestTop = top;
      bestStep = step;
      bestCount = count;
    }
  }
  const ticks: number[] = [];
  for (let i = bestCount; i >= 0; i--) {
    ticks.push(bestStep * i);
  }
  return { top: bestTop, ticks };
}

/** Axis tick text: 12M, 500K, 0 or $12, $0.50. */
export function formatAxisTick(value: number, metric: Metric): string {
  if (value === 0) return metric === "cost" ? "$0" : "0";
  if (metric === "cost") {
    return "$" + (Number.isInteger(value) ? String(value) : value.toFixed(2));
  }
  if (value >= 1e9) return `${trimmed(value / 1e9, 2)}B`;
  if (value >= 1e6) return `${trimmed(value / 1e6, 1)}M`;
  if (value >= 1e3) return `${trimmed(value / 1e3, 1)}K`;
  return String(value);
}

function clock(start: string): string {
  return start.slice(11, 16);
}

/**
 * Tooltip heading for a bucket. Hourly buckets read "15:00 – 16:00" (the
 * clock times of the bucket's start and the next bucket's start, "24:00"
 * when the next one begins the next day); daily buckets read "Dec 11".
 * `next` is the following bucket's start, absent for the last bucket.
 */
export function bucketRange(
  start: string,
  next: string | undefined,
  bucket: "hour" | "day",
): string {
  if (bucket === "day") {
    const [year, month, day] = start.slice(0, 10).split("-").map(Number);
    return new Date(Date.UTC(year!, month! - 1, day!)).toLocaleDateString("en-US", {
      month: "short",
      day: "numeric",
      timeZone: "UTC",
    });
  }
  const from = clock(start);
  if (next === undefined) {
    const hour = Number(start.slice(11, 13)) + 1;
    return `${from} – ${String(hour).padStart(2, "0")}:${start.slice(14, 16)}`;
  }
  const crossesMidnight = next.slice(0, 10) !== start.slice(0, 10) && clock(next) === "00:00";
  return `${from} – ${crossesMidnight ? "24:00" : clock(next)}`;
}

/** A YYYY-MM-DD date moved by a whole number of days. */
export function addDays(date: string, days: number): string {
  const [year, month, day] = date.split("-").map(Number);
  return new Date(Date.UTC(year!, month! - 1, day! + days)).toISOString().slice(0, 10);
}
