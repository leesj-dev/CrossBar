// Pure view logic for a provider's burn rate: how far its 5-hour limit goes for
// the same recorded cost, as a curve in percent of what is typical.

import type { LimitBurnRate } from "./api.js";
import { addDays, dayLabel } from "./format.js";

/** Below this percent the limit drains notably faster than usual. */
export const LOW_PERCENT = 90;

/** Points further apart than this, in milliseconds, are joined by a faint line. */
const MAX_JOINED_GAP = 3_600_000;

export interface BurnPoint {
  time: string;
  percent: number;
  /** Position in percent of the chart, from the left and from the top. */
  x: number;
  y: number;
}

/** What to expect over a stretch of the chart: 100%, or more in a promotion. */
export interface BurnReference {
  factor: number;
  left: number;
  width: number;
  y: number;
}

export interface BurnChart {
  points: BurnPoint[];
  /** SVG path while there was use. */
  line: string;
  /** SVG path across the time without. */
  gaps: string;
  references: BurnReference[];
  /** Local midnights, for the day labels. */
  days: { date: string; x: number }[];
}

/** "Dec 22, 15:05" */
export function timeLabel(time: string): string {
  return `${dayLabel(time)}, ${time.slice(11, 16)}`;
}

/** Index of the point nearest to x, in percent of the chart. */
export function nearestPoint(points: BurnPoint[], x: number): number {
  const after = points.findIndex((point) => point.x >= x);
  if (after === -1) return points.length - 1;
  if (after === 0) return 0;
  return x - points[after - 1]!.x < points[after]!.x - x ? after - 1 : after;
}

export function burnChart(rate: LimitBurnRate): BurnChart {
  const from = Date.parse(rate.from);
  const to = Date.parse(rate.to);
  const x = (time: number) => ((time - from) / (to - from)) * 100;

  const spans: { factor: number; start: number; end: number }[] = [];
  let at = from;
  for (const promotion of rate.promotions) {
    const start = Math.max(from, Date.parse(promotion.start));
    const end = Math.min(to, Date.parse(promotion.end));
    if (start > at) spans.push({ factor: 1, start: at, end: start });
    spans.push({ factor: promotion.factor, start, end });
    at = end;
  }
  if (at < to) spans.push({ factor: 1, start: at, end: to });

  const highest = Math.max(
    ...rate.points.map((point) => point.percent),
    ...spans.map((span) => span.factor * 100),
  );
  // Room above the highest value keeps the line and its labels inside.
  const y = (percent: number) => 100 - (percent / (highest * 1.15)) * 100;

  const times = rate.points.map((point) => Date.parse(point.time));
  const points = rate.points.map((point, i) => ({
    ...point,
    x: x(times[i]!),
    y: y(point.percent),
  }));

  let line = "";
  let gaps = "";
  points.forEach((point, i) => {
    const here = `${point.x.toFixed(2)} ${point.y.toFixed(2)}`;
    const previous = points[i - 1];
    if (previous && times[i]! - times[i - 1]! <= MAX_JOINED_GAP) {
      line += `L${here}`;
      return;
    }
    line += `M${here}`;
    if (!previous) return;
    // Level at both ends, so that it runs on from the curve without a corner.
    const middle = ((previous.x + point.x) / 2).toFixed(2);
    const [from, to] = [previous.y.toFixed(2), point.y.toFixed(2)];
    gaps += `M${previous.x.toFixed(2)} ${from}C${middle} ${from} ${middle} ${to} ${here}`;
  });

  const days: BurnChart["days"] = [];
  const offset = rate.from.slice(19);
  const offsetChanges = offset !== rate.to.slice(19);
  for (let date = addDays(rate.from.slice(0, 10), 1); ; date = addDays(date, 1)) {
    let midnight = Date.parse(`${date}T00:00:00${offset}`);
    if (offsetChanges && points.length > 0) {
      const nearest = points[nearestPoint(points, x(midnight))]!;
      const local = Date.parse(`${date}T00:00:00${nearest.time.slice(19)}`);
      if (Number.isFinite(local)) midnight = local;
    }
    if (midnight >= to) break;
    days.push({ date, x: x(midnight) });
  }

  return {
    points,
    line,
    gaps,
    references: spans.map((span) => ({
      factor: span.factor,
      left: x(span.start),
      width: x(span.end) - x(span.start),
      y: y(span.factor * 100),
    })),
    days,
  };
}
