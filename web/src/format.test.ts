import { describe, expect, it } from "vitest";
import {
  addDays,
  bucketRange,
  formatAxisTick,
  formatCost,
  formatTokens,
  niceAxis,
} from "./format.js";

describe("formatTokens", () => {
  it.each([
    [38_400_000, "38.4M"],
    [8_000_000, "8.0M"],
    [150_000, "150K"],
    [842, "842"],
    [0, "0"],
    [999_600, "1.0M"],
    [1_200_000_000, "1.20B"],
    [1_234_000_000, "1.23B"],
  ])("%s reads %s", (tokens, want) => {
    expect(formatTokens(tokens)).toBe(want);
  });
});

describe("formatCost", () => {
  it.each([
    [41.2, "$41.20"],
    [0.1, "$0.10"],
    [0, "$0.00"],
    [1234.5, "$1,234.50"],
    [0.001, "<$0.01"],
  ])("%s reads %s", (cost, want) => {
    expect(formatCost(cost)).toBe(want);
  });
});

describe("niceAxis", () => {
  it("tops the chart at a round value above the tallest bar", () => {
    expect(niceAxis(10_500_000, 1_000_000)).toEqual({
      top: 12_000_000,
      ticks: [12_000_000, 8_000_000, 4_000_000, 0],
    });
    expect(niceAxis(150_000, 1_000_000).ticks).toEqual([150_000, 100_000, 50_000, 0]);
    expect(niceAxis(41.2, 1).ticks).toEqual([45, 30, 15, 0]);
  });

  it("falls back to the empty step when nothing was used", () => {
    expect(niceAxis(0, 1_000_000).ticks).toEqual([3_000_000, 2_000_000, 1_000_000, 0]);
  });

  it("always holds the tallest bar and avoids 300M jumps under 200M", () => {
    for (const max of [1, 7, 99_999, 3_400_001, 120_000_000]) {
      expect(niceAxis(max, 1).top).toBeGreaterThanOrEqual(max);
    }
    expect(niceAxis(175_000_000, 1_000_000)).toEqual({
      top: 200_000_000,
      ticks: [200_000_000, 150_000_000, 100_000_000, 50_000_000, 0],
    });
  });
});

describe("formatAxisTick", () => {
  it.each([
    [0, "tokens", "0"],
    [12_000_000, "tokens", "12M"],
    [7_500_000, "tokens", "7.5M"],
    [50_000, "tokens", "50K"],
    [0, "cost", "$0"],
    [12, "cost", "$12"],
    [7.5, "cost", "$7.50"],
  ] as const)("%s as %s reads %s", (value, metric, want) => {
    expect(formatAxisTick(value, metric)).toBe(want);
  });
});

describe("bucketRange", () => {
  it("reads hourly buckets as clock ranges with an en dash", () => {
    expect(bucketRange("2026-12-11T15:00:00+09:00", "2026-12-11T16:00:00+09:00", "hour")).toBe(
      "15:00 – 16:00",
    );
  });

  it("ends the last hour of the day at 24:00", () => {
    expect(bucketRange("2026-12-11T23:00:00+09:00", "2026-12-12T00:00:00+09:00", "hour")).toBe(
      "23:00 – 24:00",
    );
    expect(bucketRange("2026-12-11T23:00:00+09:00", undefined, "hour")).toBe("23:00 – 24:00");
  });

  it("reads a daily bucket as its date", () => {
    expect(bucketRange("2026-12-11T00:00:00+09:00", "2026-12-12T00:00:00+09:00", "day")).toBe(
      "Dec 11",
    );
  });
});

describe("addDays", () => {
  it("moves dates across month and year ends", () => {
    expect(addDays("2026-12-06", -6)).toBe("2026-11-30");
    expect(addDays("2026-01-03", -6)).toBe("2025-12-28");
  });
});
