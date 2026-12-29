import { describe, expect, it } from "vitest";
import type { LimitBurnRate } from "./api.js";
import { burnChart, nearestPoint, timeLabel } from "./burn.js";

/** Ten hours across a midnight in Seoul. */
const rate = (
  points: [string, number][],
  promotions: LimitBurnRate["promotions"] = [],
): LimitBurnRate => ({
  provider_kind: "claude",
  from: "2026-12-21T19:00:00+09:00",
  to: "2026-12-22T05:00:00+09:00",
  points: points.map(([time, percent]) => ({ time: `2026-12-${time}:00+09:00`, percent })),
  promotions,
});

describe("burnChart", () => {
  it("places points by time, higher when the limit went further", () => {
    const { points } = burnChart(
      rate([
        ["21T20:00", 100],
        ["22T00:00", 50],
      ]),
    );
    expect(points.map(({ x }) => x)).toEqual([10, 50]);
    expect(points[1]!.y).toBeGreaterThan(points[0]!.y);
  });

  it("joins points up to an hour apart and bridges longer gaps separately", () => {
    const chart = burnChart(
      rate([
        ["21T19:05", 100],
        ["21T20:05", 100],
        ["22T02:05", 100],
      ]),
    );
    expect(chart.line.match(/[ML]/g)).toEqual(["M", "L", "M"]);
    expect(chart.gaps.match(/[MC]/g)).toEqual(["M", "C"]);
  });

  it("raises the reference during a promotion, cut to the chart", () => {
    const promotion = {
      start: "2026-12-22T04:00:00+09:00",
      end: "2027-01-04T09:00:00+09:00",
      factor: 2,
    };
    const { references, points } = burnChart(rate([["22T04:30", 200]], [promotion]));
    expect(references.map(({ factor, left, width }) => [factor, left, width])).toEqual([
      [1, 0, 90],
      [2, 90, 10],
    ]);
    expect(references[1]!.y).toBe(points[0]!.y);
  });

  it("goes back to 100% after a promotion that ends inside the chart", () => {
    const promotion = {
      start: "2026-12-01T00:00:00+09:00",
      end: "2026-12-22T00:00:00+09:00",
      factor: 2,
    };
    const { references } = burnChart(rate([["22T04:30", 100]], [promotion]));
    expect(references.map(({ factor, left }) => [factor, left])).toEqual([
      [2, 0],
      [1, 50],
    ]);
  });

  it("marks local midnights across the end of daylight saving time", () => {
    const { days } = burnChart({
      ...rate([]),
      from: "2026-10-31T15:00:00-04:00",
      to: "2026-11-03T14:00:00-05:00",
      points: [
        { time: "2026-11-01T00:10:00-04:00", percent: 100 },
        { time: "2026-11-01T23:50:00-05:00", percent: 100 },
      ],
    });
    expect(days).toEqual([
      { date: "2026-11-01", x: (9 / 72) * 100 },
      { date: "2026-11-02", x: (34 / 72) * 100 },
      { date: "2026-11-03", x: (58 / 72) * 100 },
    ]);
  });

  it("marks midnight in the response's timezone", () => {
    expect(burnChart(rate([["22T04:30", 100]])).days).toEqual([{ date: "2026-12-22", x: 50 }]);
  });
});

describe("nearestPoint", () => {
  it.each([
    [0, 0],
    [39, 0],
    [41, 1],
    [100, 1],
  ])("at %d percent picks point %d", (x, want) => {
    const { points } = burnChart(
      rate([
        ["21T21:00", 100],
        ["22T01:00", 100],
      ]),
    );
    expect(nearestPoint(points, x)).toBe(want);
  });
});

describe("timeLabel", () => {
  it("reads the time as the server wrote it", () => {
    expect(timeLabel("2026-12-22T15:05:00+09:00")).toBe("Dec 22, 15:05");
  });
});
