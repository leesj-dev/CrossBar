import { describe, expect, it } from "vitest";
import {
  bucketRange,
  bucketSegments,
  dateInZone,
  dayAxisTarget,
  formatDay,
  formatShare,
  hourlyXLabels,
  lastActiveBucket,
  percentile,
  rankedModels,
  rankedTools,
  splitBigNumber,
  splitChipRows,
  tooltipOrigin,
  weekdayLabel,
} from "./tokens.js";

const models = [
  { name: "a", tokens: 700, cost: 1 },
  { name: "b", tokens: 600, cost: 9 },
  { name: "free", tokens: 50, cost: 0 },
  { name: "idle", tokens: 0, cost: 0 },
];

const bucket = (start: string, end: string, used = models.slice(0, 0)) => ({
  start,
  end,
  models: used,
});

describe("splitBigNumber", () => {
  it.each([
    [38_400_000, "tokens", "38.4", "M"],
    [842, "tokens", "842", ""],
    [1234.5, "cost", "$1,234", ".50"],
  ] as const)("%s as %s", (value, metric, large, unit) => {
    expect(splitBigNumber(value, metric)).toEqual({ value: large, unit });
  });
});

describe("formatShare", () => {
  it("rounds to one decimal and keeps a small share apart from none", () => {
    expect(formatShare(17_500_000, 38_400_000)).toBe("45.6%");
    expect(formatShare(15_000, 38_400_000)).toBe("<0.1%");
    expect(formatShare(0, 38_400_000)).toBe("0%");
  });
});

describe("ranking", () => {
  it("puts the largest first and leaves out what has nothing in the metric", () => {
    expect(rankedModels(models, "tokens").map(({ name }) => name)).toEqual(["a", "b", "free"]);
    expect(rankedModels(models, "cost").map(({ name }) => name)).toEqual(["b", "a"]);
  });

  it("keeps a tool whose use has no price", () => {
    expect(rankedTools(models, "cost").map(({ name }) => name)).toEqual(["b", "a", "free"]);
  });

  it("lays a bucket's models out in that order", () => {
    const used = bucket("", "", [models[1]!, models[2]!]);
    expect(bucketSegments(used, rankedModels(models, "tokens"), "tokens")).toEqual([0, 600, 50]);
  });

  it("finds the last bucket with usage in the metric", () => {
    const buckets = [bucket("", "", models), bucket("", "", [models[2]!]), bucket("", "")];
    expect(lastActiveBucket(buckets, "tokens")).toBe(1);
    expect(lastActiveBucket(buckets, "cost")).toBe(0);
  });
});

describe("buckets and days", () => {
  it("reads a bucket from its own start and end, also across a clock change", () => {
    const at = (start: string, end: string) => bucketRange(bucket(start, end), "hour");
    expect(at("2026-03-08T01:00:00-08:00", "2026-03-08T03:00:00-07:00")).toBe("01:00 – 03:00");
    expect(at("2026-12-11T23:00:00+09:00", "2026-12-12T00:00:00+09:00")).toBe("23:00 – 24:00");
    expect(bucketRange(bucket("2026-12-11T00:00:00+09:00", ""), "day")).toBe("Dec 11");
    expect(weekdayLabel("2026-12-11T00:00:00+09:00")).toBe("Fri");
  });

  it("labels the last 24 hours by their own hours, and one day 00 to 24", () => {
    const hour = (i: number) => String((22 + i) % 24).padStart(2, "0");
    const rolling = Array.from({ length: 24 }, (_, i) =>
      bucket(`2026-12-11T${hour(i)}:00:00+09:00`, `2026-12-11T${hour(i + 1)}:00:00+09:00`),
    );
    expect(hourlyXLabels(rolling, true)).toEqual(["22", "04", "10", "16", "22"]);
    expect(hourlyXLabels(rolling, false)).toEqual(["00", "06", "12", "18", "24"]);
  });

  it("names a day by the date of the time zone", () => {
    const instant = new Date("2026-12-11T20:00:00Z");
    expect(dateInZone(instant, "Asia/Seoul")).toBe("2026-12-12");
    expect(dateInZone(instant, "America/Los_Angeles")).toBe("2026-12-11");
    const labels = { today: "Today", yesterday: "Yesterday" };
    expect(formatDay("2026-12-12", "2026-12-12", labels)).toBe("Today");
    expect(formatDay("2026-12-11", "2026-12-12", labels)).toBe("Yesterday");
    expect(formatDay("2026-12-02", "2026-12-12", labels)).toBe("2026/12/02 Wed");
  });
});

describe("chart", () => {
  it("keeps one day's scale near the usual one", () => {
    expect(percentile([0, 0, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100], 0.95)).toBeCloseTo(95.5, 2);
    expect(percentile([0, 0], 0.95)).toBe(0);
    expect(dayAxisTarget(60, 100)).toBe(100);
    expect(dayAxisTarget(300, 100)).toBe(300);
    expect(dayAxisTarget(4, 100)).toBeCloseTo(20, 6);
    expect(dayAxisTarget(0, 100)).toBe(100);
    expect(dayAxisTarget(4, 0)).toBe(4);
  });

  it("puts the tooltip on the other side of the pointer, inside the plot", () => {
    const size = { width: 140, height: 60 };
    const plot = { width: 400, height: 160 };
    expect(tooltipOrigin({ x: 80, y: 40 }, size, plot)).toEqual({ x: 92, y: 40 });
    expect(tooltipOrigin({ x: 300, y: 40 }, size, plot)).toEqual({ x: 148, y: 40 });
    expect(tooltipOrigin({ x: 395, y: 150 }, size, plot)).toEqual({ x: 243, y: 92 });
  });

  it("splits chips into balanced rows", () => {
    const rows = (count: number) => splitChipRows(Array.from({ length: count }, () => 0));
    expect(rows(0)).toEqual([]);
    expect(rows(4).map((row) => row.length)).toEqual([2, 2]);
    expect(rows(7).map((row) => row.length)).toEqual([3, 2, 2]);
  });
});
