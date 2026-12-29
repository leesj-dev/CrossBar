// Pure view logic for the Accounts tab.

import type { AppAccount, LimitsAccount, Mac, MacApp } from "./api.js";
import { consumptionPercent, limitName, viewPercent } from "./limits.js";
import { m } from "./strings.js";

/** "Claude", "Claude Desktop and Claude CLI", "Claude Desktop, Claude CLI and Codex" */
function list(names: string[]): string {
  return names.length < 2 ? names.join("") : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`;
}

/** The apps that use each account, as one text by account id. With several Macs it says on which. */
export function usedBy(macs: Mac[]): Map<string, string> {
  const texts = new Map<string, string[]>();
  for (const mac of macs) {
    const apps = new Map<string, string[]>();
    for (const app of mac.apps) {
      for (const { account_id, in_use } of app.accounts) {
        if (in_use) apps.set(account_id, [...(apps.get(account_id) ?? []), app.name]);
      }
    }
    for (const [id, names] of apps) {
      const text = macs.length > 1 ? m.used_on({ apps: list(names), mac: mac.name }) : list(names);
      texts.set(id, [...(texts.get(id) ?? []), text]);
    }
  }
  return new Map([...texts].map(([id, parts]) => [id, parts.join(", ")]));
}

/** "3 hours ago" */
export function ago(time: string, now: number): string {
  const minutes = Math.floor((now - Date.parse(time)) / 60_000);
  if (minutes < 1) return "just now";
  const relative = new Intl.RelativeTimeFormat("en-US");
  if (minutes < 60) return relative.format(-minutes, "minute");
  if (minutes < 24 * 60) return relative.format(-Math.floor(minutes / 60), "hour");
  return relative.format(-Math.floor(minutes / (24 * 60)), "day");
}

/** "Session 58% left · Weekly 69% left" by account id, for accounts that report either. */
export function accountsLeft(accounts: LimitsAccount[]): Map<string, string> {
  const keys = [
    "session",
    "weekly",
    "geminiSession",
    "geminiWeekly",
    "nonGeminiSession",
    "nonGeminiWeekly",
  ];
  const left = new Map<string, string>();
  for (const { account_id, resources, titles } of accounts) {
    const parts = keys.flatMap((key) => {
      const used = resources[key] && consumptionPercent(resources[key]);
      if (used === undefined) return [];
      return m.limit_left({
        limit: limitName(titles, key),
        percent: Math.round(viewPercent(used, "left")),
      });
    });
    if (parts.length > 0) left.set(account_id, parts.join(" · "));
  }
  return left;
}

/** The line under an account's name; "" when there is nothing to say. */
export function accountDetail(app: MacApp, account: AppAccount, left: string | undefined): string {
  if (!account.in_use) {
    if (account.state === "ended") return m.account_ended();
    if (account.state === "not_signed_in") return m.account_not_signed_in();
  }
  const effect =
    !account.in_use && app.effect === "restartsApp"
      ? m.effect_reopens({ app: app.name })
      : undefined;
  return [left, effect].filter((part) => part !== undefined).join(" · ");
}
