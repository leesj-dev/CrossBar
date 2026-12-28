// Every text on the page that doesn't come from the server.

export const m = {
  tabs_label: () => "View",
  tab_limits: () => "Limits",
  tab_accounts: () => "Accounts",
  refresh_all: () => "Refresh all",
  updating: () => "Updating",
  retry: () => "Retry",

  no_answer: () => "Can't reach your Mac. It may be asleep, or CrossBar isn't open.",
  updated: () => "CrossBar was updated. Reload this page.",
  reload: () => "Reload",
  limits_empty: () => "No accounts yet. Add one in CrossBar on your Mac.",
  limits_load_error: ({ error }: { error: string }) => `Couldn't load limits. ${error}`,
  accounts_load_error: ({ error }: { error: string }) => `Couldn't load accounts. ${error}`,

  limits_section_label: ({ provider }: { provider: string }) => `${provider} limits`,
  limit_view_label: () => "Show limits as",
  used_by: ({ apps }: { apps: string }) => `Used by ${apps}`,
  stale: () => "stale",
  today_delta: ({ delta }: { delta: string }) => `${delta}% today`,
  resets_in: () => "resets in",

  burn_label: ({ models }: { models?: "gemini" | "other" }) =>
    models ? `${models === "gemini" ? "Gemini" : "Other"} burn rate` : "Burn rate",
  burn_chart: ({ label }: { label: string }) => `${label} over time`,
  burn_promotion: ({ factor }: { factor: number }) => `${factor}x promotion`,

  metric_label: () => "Show",
  metric_tokens: () => "Tokens",
  metric_cost: () => "Cost",
  history_toggle: ({ limit }: { limit: string }) => `${limit} history`,
  history_percent: () => "Limit",
  history_none: () => "no reading",
  history_empty: () => "No readings yet",
  history_load_error: ({ error }: { error: string }) => `Couldn't load the history. ${error}`,
  history_chart: () => "Limit history",
  history_window: () => "Window",
  history_used: () => "Used",
  history_left: () => "Left",
  history_per_percent: () => "Per 1%",
  history_loading: () => "Adding up tokens and cost…",

  used_on: ({ apps, mac }: { apps: string; mac: string }) => `${apps} on ${mac}`,
  last_seen: ({ time }: { time: string }) => `Last seen ${time}`,
  no_apps: () => "This Mac hasn't reported its apps yet.",
  change_on: ({ mac, message }: { mac: string; message: string }) => `On ${mac}: ${message}`,
  not_signed_in: () => "Not signed in",
  changing: () => "Changing…",
  limit_left: ({ limit, percent }: { limit: string; percent: number }) =>
    `${limit} ${percent}% left`,
  effect_reopens: ({ app }: { app: string }) => `Reopens ${app}`,
  account_ended: () => "Signed out. Sign in on your Mac.",
  account_not_signed_in: () => "Sign in on your Mac to use it here.",
  view_only: () =>
    "This device can only view. To allow changes, open CrossBar on your Mac and go to Settings > Devices.",
  show_unused: () => "Show Unused Apps",
  hide_unused: () => "Hide Unused Apps",
  change_unknown: () =>
    "CrossBar didn't say how this ended. Check which account is in use.",
  cancel: () => "Cancel",

  pair_title: () => "Connect to CrossBar",
  pair_text: () =>
    "On your Mac, open CrossBar, go to Settings > Devices, and click Add Device. Then enter the code here.",
  pair_code: () => "Code",
  pair_connect: () => "Connect",
  pair_connecting: () => "Connecting…",
  pair_home_screen: () =>
    "Want agentsmeter on your Home Screen? Tap Share, then Add to Home Screen, and enter the code there.",
};
