// Pure view logic for the Accounts tab.

import type { AppAccount, LimitsAccount, Mac, MacApp } from "./api.js";
import { consumptionPercent, resourceLabel, viewPercent } from "./limits.js";
import { m } from "./strings.js";

/** "Claude", "Claude and Claude Code", "Claude, Claude Code and Codex" */
function list(names: string[]): string {
  return names.length < 2
    ? names.join("")
    : `${names.slice(0, -1).join(", ")} and ${names.at(-1)}`;
}

/** The apps that use each account, as one text by account id. */
export function usedBy(macs: Mac[]): Map<string, string> {
  const apps = new Map<string, Set<string>>();
  for (const app of macs.flatMap((mac) => mac.apps)) {
    for (const account of app.accounts) {
      if (!account.in_use) continue;
      const names = apps.get(account.account_id) ?? new Set();
      apps.set(account.account_id, names.add(app.name));
    }
  }
  return new Map([...apps].map(([id, names]) => [id, list([...names])]));
}

/** "Session 58% left · Weekly 69% left" by account id, for accounts that report either. */
export function accountsLeft(accounts: LimitsAccount[]): Map<string, string> {
  const left = new Map<string, string>();
  for (const { account_id, resources } of accounts) {
    const parts = ["session", "weekly"].flatMap((key) => {
      const used = resources[key] && consumptionPercent(resources[key]);
      if (used === undefined) return [];
      return m.limit_left({
        limit: resourceLabel(key),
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
  const effect = account.in_use
    ? undefined
    : app.effect === "restartsApp"
      ? m.effect_reopens({ app: app.name })
      : m.effect_immediate();
  return [left, effect].filter((part) => part !== undefined).join(" · ");
}
