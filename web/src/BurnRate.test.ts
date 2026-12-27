import { fireEvent, render, screen } from "@testing-library/svelte";
import { describe, expect, it } from "vitest";
import type { LimitBurnRate } from "./api.js";
import BurnRate from "./BurnRate.svelte";

const rate: LimitBurnRate = {
  provider_kind: "claude",
  from: "2026-12-21T19:00:00+09:00",
  to: "2026-12-22T19:00:00+09:00",
  points: [
    { time: "2026-12-21T20:05:00+09:00", percent: 80.4 },
    { time: "2026-12-22T10:05:00+09:00", percent: 187.6 },
    { time: "2026-12-22T18:05:00+09:00", percent: 141 },
  ],
  promotions: [{ start: "2026-12-22T04:00:00+09:00", end: "2027-01-04T09:00:00+09:00", factor: 2 }],
};

describe("BurnRate", () => {
  it("keeps the latest value as its number and reads the time pointed at", async () => {
    const { container } = render(BurnRate, { rate });
    const number = container.querySelector(".number")!;
    const chart = screen.getByRole("slider", { name: "Burn rate over time" });
    chart.getBoundingClientRect = () => new DOMRect(0, 0, 240, 84);
    expect(number.textContent).toBe("141%");
    expect(screen.queryByRole("status")).toBeNull();

    // Ten pixels an hour from 19:00: 09:30 is nearest to 10:05.
    await fireEvent.pointerMove(chart, { clientX: 145 });
    expect(screen.getByRole("status").textContent).toContain("Dec 22, 10:05");
    expect(screen.getByRole("status").textContent).toContain("188%");
    expect(number.textContent).toBe("141%");

    await fireEvent.pointerLeave(chart);
    expect(screen.queryByRole("status")).toBeNull();
  });

  it("moves along the curve with the keyboard", async () => {
    render(BurnRate, { rate });
    const chart = screen.getByRole("slider", { name: "Burn rate over time" });
    expect(chart.getAttribute("aria-valuetext")).toBe("Dec 22, 18:05, 141%");
    chart.focus();
    await fireEvent.keyDown(chart, { key: "ArrowLeft" });
    expect(chart.getAttribute("aria-valuetext")).toBe("Dec 22, 10:05, 188%");
    await fireEvent.keyDown(chart, { key: "Home" });
    expect(screen.getByRole("status").textContent).toContain("80%");
  });

  it("names a promotion on the chart", () => {
    render(BurnRate, { rate });
    expect(screen.getByText("2x promotion")).toBeTruthy();
  });
});
