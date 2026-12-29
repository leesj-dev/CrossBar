import { fireEvent, render, screen, within } from "@testing-library/svelte";
import { afterEach, expect, it, vi } from "vitest";
import apps from "../../Tests/Fixtures/web/apps.json";
import rates from "../../Tests/Fixtures/web/burn-rate.json";
import changes from "../../Tests/Fixtures/web/changes.json";
import historyUsage from "../../Tests/Fixtures/web/history-usage.json";
import history from "../../Tests/Fixtures/web/history.json";
import limits from "../../Tests/Fixtures/web/limits.json";
import pair from "../../Tests/Fixtures/web/pair.json";
import refusals from "../../Tests/Fixtures/web/refusals.json";
import usage from "../../Tests/Fixtures/web/usage.json";
import { fakeServer, Refusal } from "./fake-server.js";
import Page from "./Page.svelte";

afterEach(() => {
  vi.unstubAllGlobals();
  vi.useRealTimers();
  window.history.replaceState(null, "", "/");
});

it("shows the phone answers from PhoneAnswerFilesTests", async () => {
  vi.useFakeTimers({ toFake: ["Date"] });
  vi.setSystemTime(new Date("2026-12-27T03:00:01Z"));
  window.history.replaceState(null, "", "/#7K3M-Q9TD");
  const { status, body } = refusals.not_paired;
  const refuse = () => new Refusal(status, body.code, body.error);
  fakeServer({
    "GET limits": refuse,
    "POST limits/refresh": refuse,
    "GET limits/burn-rate": refuse,
    "GET apps": refuse,
  });
  render(Page);
  const connect = await screen.findByRole("button", { name: "Connect" });
  const server = fakeServer({
    "POST pair": () => pair,
    "GET limits": () => limits,
    "POST limits/refresh": () => limits,
    "GET limits/burn-rate": () => rates,
    "GET limits/history": () => history,
    "GET apps": () => apps,
    "PUT changes": () => changes.waiting,
    "GET changes": () => changes.needs_confirmation,
  });
  await fireEvent.click(connect);
  const claude = within(await screen.findByRole("region", { name: "Claude limits" }));
  expect(claude.getByText("42%")).toBeTruthy();
  const burn = await claude.findByRole("group", { name: "Burn rate" });
  expect(within(burn).getByText("272%")).toBeTruthy();
  await fireEvent.click(claude.getByRole("button", { name: "Weekly history" }));
  expect(await claude.findByText("64%")).toBeTruthy();
  expect(history.usage).toBe("unsupported");
  expect(claude.queryByRole("button", { name: "Cost" })).toBeNull();
  expect(server.count("GET limits/history")).toBe(1);

  // The app's name for the limit, which the key alone would make "Credits".
  const chatgpt = within(screen.getByRole("region", { name: "ChatGPT limits" }));
  expect(chatgpt.getByText("Extra Usage")).toBeTruthy();
  expect(chatgpt.getByText("821 credits")).toBeTruthy();

  await fireEvent.click(screen.getByRole("tab", { name: "Accounts" }));
  expect(screen.getByText("Last seen 3 hours ago")).toBeTruthy();
  const mac = within(screen.getByRole("region", { name: "Test Mac" }));
  await fireEvent.click(mac.getByRole("button", { name: "Claude Desktop Work" }));
  await fireEvent.click(mac.getByRole("button", { name: "Personal Reopens Claude Desktop" }));
  // The page asks how the change goes after a moment.
  const name = "Change Claude Desktop to Personal?";
  const dialog = await screen.findByRole("dialog", { name }, { timeout: 4_000 });
  expect(server.count("GET changes")).toBe(1);
  const { mac: id, app, account_id } = changes.needs_confirmation;
  expect(server.requests.find((r) => r.name === "PUT changes")?.body).toEqual({
    mac: id,
    app,
    account_id,
  });
  expect(within(dialog).getByRole("button", { name: "Quit and Reopen" })).toBeTruthy();
});

it("shows the usage from PhoneAnswerFilesTests", async () => {
  fakeServer({
    "GET limits": () => limits,
    "POST limits/refresh": () => limits,
    "GET limits/history": () => historyUsage,
    "GET usage": () => usage,
  });
  render(Page);
  const claude = within(await screen.findByRole("region", { name: "Claude limits" }));
  await fireEvent.click(claude.getByRole("button", { name: "Weekly history" }));
  await fireEvent.click(await claude.findByRole("button", { name: "Cost" }));
  const { cost } = historyUsage.windows.at(-1)!.usage!;
  expect(claude.getAllByText(`$${cost.toFixed(2)}`).length).toBeGreaterThan(0);
  expect(claude.getByRole("columnheader", { name: "Per 1%" })).toBeTruthy();

  await fireEvent.click(screen.getByRole("tab", { name: "Tokens" }));
  const tokens = within(await screen.findByRole("region", { name: "Tokens" }));
  expect(await tokens.findByText("31.8")).toBeTruthy();
  expect(tokens.getByRole("button", { name: "Dec 23, 10.2M" })).toBeTruthy();
  expect(tokens.getByText("Claude Code")).toBeTruthy();
  const models = within(screen.getByRole("region", { name: "By model" }));
  expect(models.getByText("Opus 5.5")).toBeTruthy();
});
