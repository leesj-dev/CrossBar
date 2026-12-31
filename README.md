<p align="center"><img src="docs/images/icon.png" width="128" alt="CrossBar icon" /></p>

<h1 align="center">CrossBar</h1>

<p align="center"><b>Your AI coding limits, costs and sessions, one click away in the menu bar.</b></p>

<p align="center">English · <a href="README.ko.md">한국어</a></p>

CrossBar is a macOS menu bar app for people who code with Claude, Codex, Antigravity, and other AI tools. It shows how much of each account's usage limit you have used, what your usage would cost at list prices, which models it went to, and the sessions you ran. It also changes the account that Claude Desktop, Claude CLI, Codex or Antigravity uses. If you like, it brings all your Macs together and shows your limits on your phone. Your history is read on your own Mac and never uploaded to a service; Macs you connect, and devices that open the web dashboard, get what they show directly, over Tailscale.

<table>
  <tr>
    <td width="25%" valign="top"><a href="docs/images/usage.png"><img src="docs/images/usage.png" alt="Usage tab" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/models.png"><img src="docs/images/models.png" alt="Models tab" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/sessions.png"><img src="docs/images/sessions.png" alt="Sessions tab" /></a></td>
    <td width="25%" valign="top"><a href="docs/images/accounts.png"><img src="docs/images/accounts.png" alt="Accounts tab" /></a></td>
  </tr>
  <tr>
    <td valign="top"><b>Usage</b>: today's, yesterday's and the last 30 days' cost, and the session and weekly limits of every account</td>
    <td valign="top"><b>Models</b>: cost or tokens per model, day by day or hour by hour</td>
    <td valign="top"><b>Sessions</b>: recent sessions with their cost, tokens and model, by project, provider or device</td>
    <td valign="top"><b><a href="#accounts-tab">Accounts</a></b>: the account each app uses, and all your accounts</td>
  </tr>
</table>

## Why CrossBar

### How it started

CrossBar began with [OpenUsage](https://github.com/robinebers/openusage). Up to 0.7.x, OpenUsage showed a Cost card next to the usage limits, with the list-price cost of your local Claude Code and Codex history. In 0.8.0 the card was gone, and only the limits were left. CrossBar puts the two back together: the providers and usage limits of OpenUsage 0.8.3, with the Cost card of 0.7.

Then it adds what a glance at the menu bar was still missing:

- **Models tab.** [Chronicles](https://github.com/leesj-dev/Chronicles), a usage dashboard by the same author, makes it easy to see which models your usage went to, day by day. The Models tab brings that view into the menu bar, so you don't need to open a separate dashboard.
- **Sessions tab.** It shows how many tokens each session used and what it would cost, and which sessions are still running, so you can keep track of them in one list.

### What other tools leave out

- **Limits without costs.** Menu bar apps for usage limits tell you how much of a plan is left, but not what that usage was worth or which models it went to.
- **Costs without limits.** Tools that price your local history run in a terminal or a browser, apart from the limits you are actually watching. Many of them also price every request at a single base rate. They miss long-context tiers, fast modes and other surcharges, and free requests.
- **One session list per Claude account.** The Claude desktop app keeps a separate session list for each account. After you switch accounts, the sessions from the other one are gone from the list.

### What CrossBar does instead

- **Limits and costs in one panel.** Session and weekly limits sit beside the cost of your usage, for every account you add. The menu bar itself shows each account's limits, so you rarely need to open the panel.
- **Prices that follow the published rates.** Every request is priced with long-context tiers, 1-hour cache writes and priority tiers. The rules tokscale-core leaves out are added on top: Claude fast mode, Codex Ultrafast and GPT-5.5 Fast, free Codex auto-review, and DeepSeek's half price outside peak hours. Usage without a known price is left out of the cost, never guessed.
- **Many tools, one view.** Local history from Claude Code, Codex, Antigravity, Copilot, OpenCode and Grok is counted together. Usage limits are also shown for Amp, Grok Build (formerly Cursor), Devin, Muse Code, Ollama, OpenRouter, Vercel, Capy and Z.ai.
- **One Claude session list across accounts.** While CrossBar runs, it keeps the Claude desktop app's session lists the same in every account. It backs up the folder first, moves deleted sessions to a trash folder, and holds large deletions until you confirm them.
- **Change accounts without signing in again.** The Accounts tab changes the account an app uses, one app at a time, once you have signed in to that account there. See [Changing the account an app uses](#changing-the-account-an-app-uses).
- **All your Macs in one place.** Connect your Macs to add up their costs, list their sessions and change their accounts from any of them. See [Other Macs](#other-macs).
- **Your limits on your phone.** The [web dashboard](#web-dashboard) shows your limits, how fast you use them up, and your tokens and costs. It is off until you turn it on.
- **Local and private.** History is read on your Mac, credentials stay on it too, and [Privacy Mode](#privacy) covers account names while your screen is shared or recorded.

## Quick start

CrossBar needs macOS 15 or later and runs on Apple silicon and Intel Macs.

### Download the app

1. Download `CrossBar-<version>.dmg` from [Releases](https://github.com/leesj-dev/CrossBar/releases/latest).
2. Open it and drag **CrossBar** into Applications.
3. Open CrossBar. It appears in the menu bar and has no Dock icon.

CrossBar is not signed with an Apple Developer ID or notarized, so macOS blocks it the first time you open it. To allow it, either:

- try to open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**, or
- remove the download quarantine flag in Terminal:

  ```sh
  xattr -dr com.apple.quarantine /Applications/CrossBar.app
  ```

CrossBar checks for updates once a day and asks before installing one. **Check for Updates…** in the panel's ⋯ menu checks right away, and **Settings → Advanced** turns the daily check off. Updates are verified with CrossBar's update key before they are installed. Every release is signed with the same certificate, so macOS keeps CrossBar's Keychain access after an update.

### Build and sign it yourself

If you would rather not allow a downloaded app, build CrossBar on your own Mac. A copy you build and sign yourself opens without the warning.

You need:

- Xcode 26, for its Swift 6.2 toolchain and `actool`, which compiles the app icon
- Rust through [rustup](https://rustup.rs) (`brew install rustup`); the build picks the toolchain pinned in `engine/rust-toolchain.toml`
- [Node.js](https://nodejs.org) 22, 24 or 26, in a recent release (`brew install node`), which builds the web dashboard

```sh
git clone https://github.com/leesj-dev/CrossBar.git
cd CrossBar
script/make_signing_identity.sh
script/build_dmg.sh --local
open dist/release/CrossBar-*.dmg
```

- `make_signing_identity.sh` creates a self-signed code signing certificate, "CrossBar Self-Signed", in your login keychain. It is created only once; later builds reuse it, so macOS keeps CrossBar's Keychain access across rebuilds.
- `build_dmg.sh --local` builds a universal app, signs it with that certificate, and packs it into a DMG.

The first build downloads tokscale-core and the Swift, Rust and npm packages, and takes several minutes. A copy built with `--local` never checks for updates; pull and run the same commands to update it.

### First steps

1. Click the CrossBar icon in the menu bar, or press the shortcut set in **Settings → General → Global Shortcut**.
2. The Cost card on the Usage tab works right away, from your local history, with no sign-in.
3. To see usage limits, click **Add Account** and sign in to Claude, ChatGPT or another provider.

## Features

### Usage tab

- **Cost card**: Today, Yesterday and 30 Days, shown as Cost, Cost/MTok or Tokens.
- **Usage-limit cards**: one per provider, with the session and weekly limits of each account and when they reset. The tick on a bar is where you would be at an even pace; **Settings → Display** turns it on.
- **Limit resets**: when Claude, ChatGPT or Z.ai has granted your account a reset, the card lists it with its expiry, and you can use it from there.
- **Menu bar**: every account checked under **Settings → Display → Menu Bar Icons** shows its session and weekly limits beside the provider's mark. When a provider has more than one account, the mark carries the first letter of the account's name, or the first two when names start alike. **Merge Same Provider** puts a provider's accounts under one mark instead.

Once you have more than one account of Claude, ChatGPT or Antigravity, a laptop before an account's name shows that this Mac is signed in to it. While Claude Desktop and Claude CLI are on different accounts, a window stands for Claude Desktop and a terminal for Claude CLI instead. Point at a symbol to see the app's name. To move an app to another account, see [Changing the account an app uses](#changing-the-account-an-app-uses).

### Models tab

- Choose the metric and the range (Last 24h, 7 days, 30 days, 90 days or All time).
- See the total with its daily average (click a total of tokens or requests for every digit), a daily stacked-bar chart, and the model list.
- Click a model to hide or show it. Click a day to see it hour by hour. The arrows beside the date go to the day before or after, and **Back** or Esc returns to the days.

### Sessions tab

- Recent sessions with an indicator on the ones still running. **Show** picks what each one lists: cost, tokens (off at first) and latest model.
- **Group** groups them by project or by provider, and by device when [other Macs](#other-macs) are connected. Drag the grips to choose which comes first.
- A session the Claude app runs over SSH is listed under the Mac or server it runs on.
- Subagents are not listed. What they use counts as their session's.
- Right-click a session to copy its resume command or show its project in Finder.
- The Claude session list sync is always on. The footer speaks up only while it copies sessions, needs a decision or has stopped.

### Accounts tab

- See which account each app on this Mac uses, and click it to choose another. How that works, and what to avoid, is in [Changing the account an app uses](#changing-the-account-an-app-uses).
- [Other Macs](#other-macs) you connected have a card of their own.
- **All Accounts** lists every account in CrossBar, and **Add New Account** adds one. Turn **Enabled** off on an account's page to pause it: it keeps its name, place, settings and sign-in, but is not read or shown until you turn it back on.

### Settings

General (Show Cost card, Launch at Login, Default Tab, Refresh Every, Global Shortcut, appearance), Display, Alerts (Warning, Critical, Burning Fast, Use It or Lose It), Devices (the [web dashboard](#web-dashboard) and [other Macs](#other-macs)), and Advanced (updates, Privacy Mode, the limit history, the command line tool, log level).

## Supported tools

### Local history (costs, Models and Sessions)

Claude Code, Codex, Antigravity, Copilot, OpenCode and Grok.

Copilot's history includes the VS Code Chat requests tokscale-core skips, as in Chronicles. Requests stored without token counts add to the Requests total only, and count as unpriced.

An app opened from Finder does not see `CLAUDE_CONFIG_DIR` or `CODEX_HOME` exported in a shell, so it reads `~/.claude` and `~/.codex`. The command line tool honours the variables.

### Usage limits

Claude and ChatGPT, plus these providers ported from OpenUsage 0.8.3:

| Provider    | Sign-in                                                                                         |
| ----------- | ----------------------------------------------------------------------------------------------- |
| Amp         | Browser sign-in                                                                                 |
| Antigravity | Google sign-in through the Antigravity CLI (`agy`)                                              |
| Capy        | Read-only API key (dollar, review credit and machine minute balances)                           |
| Copilot     | GitHub sign-in (github.com or a GHE.com domain), or an organization and a token for its billing |
| Devin       | Browser sign-in                                                                                 |
| Grok        | Browser sign-in                                                                                 |
| Grok Build  | Browser sign-in at cursor.com (Grok Build is the app Cursor became)                             |
| Muse Code   | Browser sign-in                                                                                 |
| Ollama      | API key                                                                                         |
| OpenCode    | OpenCode Console sign-in, or a Go API key                                                       |
| OpenRouter  | API key (a Management key shows the account's balance; a standard key shows its own limits)     |
| Vercel      | Sign-in or an AI Gateway API key, for a team with a Token Pass                                  |
| Z.ai        | API key                                                                                         |

Antigravity needs its CLI, `agy` 1.5.22 or later, in `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin`, or installed with mise. Its limits refresh when you open CrossBar, choose Refresh, or press ⌘R. Opening the web dashboard on another device reads them too. In the background, CrossBar runs `agy` only after Antigravity was used on this Mac, not while it is idle.

API keys and tokens are stored in the Keychain; `agy` keeps each Antigravity sign-in in a private folder under `~/Library/Application Support/io.github.leesj-dev.crossbar/`. Apart from Antigravity, these providers have not been checked with live accounts yet; their behavior is covered by tests written against the responses OpenUsage expects.

## How costs are counted

Costs are estimates at list prices, not what you were billed. The usage engine, `crossbar-engine` ([engine/](engine/README.md)), reads the history and prices every request with [tokscale-core](https://github.com/junhoyeo/tokscale).

- Rates come from LiteLLM, OpenRouter and models.dev. A cost the tool recorded itself is used as it is.
- The rates tokscale-core leaves out are listed with their sources in `src/rules.rs` of the shared `usage-core` crate.
- A request without a price counts toward tokens but not cost. The Models tab says how many such requests a day or a model has.
- Rates are today's, whatever the day of the usage. They are fetched while the app runs and cached in `~/Library/Application Support/CrossBar/engine/`. Without a network on the very first launch, costs stay unpriced until the rates arrive.

## Claude session list sync

While CrossBar runs, it watches the Claude desktop app's per-account session folders and makes them agree:

- A session that exists in one account is created in the others. When copies differ, the newest one wins.
- Signing in to the desktop app with an API key uses a separate data folder, `Claude-3p`. Its sessions are synced with the subscription accounts too, but scheduled tasks and the backlog are not, because every run there is billed to the key. Records in that folder are not overwritten or removed while Claude is using it.
- Archiving or unarchiving a session in one account applies to the others.
- Marking a session as completed (its "needs input" or "failed" dot) is kept across accounts. Claude itself forgets that mark for sessions on this Mac when the account changes, so CrossBar reads it and writes it into the session records.
- Scheduled tasks and the suggested-task backlog are merged across accounts item by item, with each task's latest run time, so a task that ran in one account is not run again in another. Sidebar groups and unread marks stay per account.
- Deleting a few sessions removes them from the others too. They are moved to `session-sync/trash/`, not erased. If more than 5 vanish from one account at once, CrossBar holds them, and the Sessions tab offers Delete Everywhere, which asks first, or Bring Back.
- While Claude is running, new sessions are added to its open account right away. Existing records in that account are not overwritten or removed until Claude quits.
- Before its first change, CrossBar copies the sessions folder to `session-sync/backups/`. If the folder layout is not what it expects, it stops and says so instead of guessing.
- While sessions are being copied between accounts, arrows turn beside the Claude heading in the Usage tab and the Sessions tab footer says how many accounts are syncing. A clock in their place means some changes wait until Claude quits or changes to another account.

Its state, backups and trash live in `~/Library/Application Support/CrossBar/session-sync/`.

Limits:

- Don't run another tool that syncs the same folders while CrossBar runs, or a second copy of CrossBar.
- SSH environments are not copied between accounts yet. An SSH session copied to another account may need its environment added there.
- Codex sessions are not synced, because the Codex desktop app already lists the sessions of every account on the Mac. `codex resume <id>`, the command the Sessions tab copies, opens a session from any account.

## Changing the account an app uses

CrossBar can change which account Claude Desktop, Claude CLI (Claude Code in a terminal and in VS Code), Codex and Antigravity on this Mac are signed in to. Each is changed on its own: the Claude app's Code tab runs Claude Code with the app's own sign-in, so the Claude app and Claude Code in a terminal can be on different accounts.

> [!IMPORTANT]
> **Antigravity:** Google may not allow this, so decide for yourself whether to use it. [Its terms](https://antigravity.google/terms) don't mention changing accounts, but they forbid using Antigravity's sign-in directly in other software, and Google may suspend the use of Antigravity for it. CrossBar sends nothing to Google with that sign-in; it keeps copies in the Keychain and puts back the one you choose. It makes the copies while it runs, even if you never change the account, and keeps them when you remove the account from CrossBar. Usage limits don't need any of this: `agy` reads them with a sign-in of its own.

The **Accounts** tab does it. Return opens the tab, and pressed again goes back to the tab before.

- The card at the top is your Mac, with a row for each app and the account it uses. Click the account to choose another: the menu shows what is left of each account's limits and what choosing it does. When the app can't change now, the menu says why.
- CrossBar asks first only when an app has to quit and reopen, and says how many Code sessions running in the Claude app will stop.
- **Sign In to** before an account's name means the app was never signed in to it on this Mac, or, with **Sign-in expired** below, that its saved sign-in has ended. For Claude Code and Codex your browser opens, and the app keeps its account until you have signed in there; if the browser signs in to another account than the one you chose, nothing changes. Both are refused while a session of theirs is running. The Claude app and Antigravity open on their own sign-in screen instead: CrossBar keeps the sign-in the app has now and signs the app out on this Mac only. **Cancel** under the app leaves it, or puts it back, as it was.
- **Don't use the apps' own Log Out**, and don't run `codex login` or `/login` yourself to change accounts. They can end the current sign-in on the server, and CrossBar's saved copy stops working with it. Use **Sign In to** in the menu instead.
- **Show unused apps** shows the apps you haven't used lately, or aren't signed in to. An app that is signed in to an account you haven't added shows its email address, or `Account` and the start of its key when the sign-in names none.
- **All Accounts** below lists the accounts in CrossBar. Drag one to reorder, right-click to rename, or open it to choose its metrics, replace its API key or remove it. When its sign-in has a problem, **Sign In Again…** is there too. **Add New Account** adds one.

In a terminal, `crossbar accounts` lists the apps and the accounts, and `crossbar accounts use claudeCode claude@1a2b3c4d` changes one app. How it works:

- CrossBar keeps a copy of each sign-in it sees while it runs, and of the sign-in a change replaces. An app can change to an account once that account was signed in to it on this Mac (through **Sign In to**, or in the app itself). CrossBar never signs in without you.
- For a sign-in in the browser CrossBar runs the app's own command line program, `claude auth login` or `codex login`, with an empty private folder for its settings, so it finds no earlier sign-in to end. The folder, and the Keychain item Claude Code makes for it, are deleted right afterwards. Codex's program comes with its desktop app; Claude Code has to be installed. CrossBar stops waiting after 10 minutes.
- The copies for Claude Code, Codex and Antigravity are in the macOS Keychain. The Claude app's stay encrypted with the app's own key, as private files in `~/Library/Application Support/CrossBar/SignIns`, so they work only on this Mac. Copies that earlier versions kept there for Claude Code and Codex are moved to the Keychain when CrossBar opens; you don't have to sign in again.
- A change that fails puts the previous sign-in back, and says so if it can't. Quitting CrossBar waits for a change to end. One that is cut short, for example by a power cut, is finished or undone when CrossBar opens again; if the app is running, the Accounts tab asks you to quit it first.
- Claude Code: only the Claude sign-in in its Keychain item and the `oauthAccount` entry of `~/.claude.json` change; MCP servers' tokens and other settings stay. A change is refused while Claude Code sessions run in a terminal or VS Code, because they could make the old account's copy useless. Only the default settings folder is supported, not `CLAUDE_CONFIG_DIR`.
- The Claude app: CrossBar quits it, replaces its sign-in settings and claude.ai cookies, reopens it and waits for its log to name the new account. Code sessions running in the app stop when it quits. A change is refused while a second Claude window with its own data folder is open.
- Log Out in the Claude app ends that account's session on the server, so CrossBar's copy of it stops working: CrossBar notices the logout in the app's log and no longer offers the account. Sign in to the account in the app again to use it there.
- After **Add New Account** adds a Claude account the Claude app was never signed in to, CrossBar offers to sign the app in to it too, because the browser's sign-in doesn't reach the app. **Open Claude** saves the app's current account, clears the sign-in on this Mac only and reopens the app on its sign-in screen. **Not Now** adds the account for its usage limits only.
- Codex: `auth.json` is replaced byte for byte, and the Codex desktop app is quit and reopened around the change. A change is refused while a Codex CLI, `codex exec` or an editor extension runs, since it could write the old account back. Only `~/.codex` is supported, not `CODEX_HOME`.
- Log Out in Codex and `codex login` end the current sign-in on the server. When Codex has left an account without CrossBar, its copy is no longer offered. Before a change quits anything, CrossBar also asks ChatGPT whether the copy still works, with the request it reads usage limits with; it never renews the copy's tokens. A clear no stops the change, and no answer within 5 seconds doesn't. A copy that has ended is kept, but only signing in to the account again helps.
- Antigravity: the app and `agy` share one sign-in. The app is quit and reopened, and a change is refused while `agy` or the Antigravity editor runs.

## Web dashboard

agentsmeter, a page for the browser of your phone or any other device, shows every account's limits, how they went over the last weeks and how fast you are using them up, and the tokens and cost by model and tool. Devices signed in to your Tailscale account can also change the account an app on this Mac uses. The page is off until you turn it on, and it needs [Tailscale](https://tailscale.com) on this Mac and on the device, with MagicDNS and HTTPS Certificates turned on in Tailscale's DNS settings.

1. Turn on **Settings → Devices → Web Dashboard**. Once Tailscale has published it, the page's address shows there.
2. Open that address on your phone or any other device signed in to the same Tailscale account, or click **Open** to see it on this Mac. There is no code to enter.

- Tailscale says who is asking, and CrossBar lets in the devices of your own account. Turn on **Others Can View** to also show the page to other Tailscale users who can reach this Mac, such as people you share it with. They see limits, account names, plans, tokens and costs, and can't change accounts. A [tagged device](https://tailscale.com/kb/1068/tags) has no user, so it never gets in. The same goes for the Mac itself: don't tag the Mac CrossBar runs on, or your own devices are no longer recognized as yours.
- CrossBar can't tell Tailscale from other programs on this Mac. Anyone with an account on it, or any program running on it, can connect directly, claim to be you, see the dashboard and change accounts. Don't turn the dashboard on where you share the Mac with people you don't trust; **Settings → Devices** says so when the Mac has other users.
- With [other Macs](#other-macs) connected, the dashboard is the hub's, which shows all of them. Turn it on there. The other Macs show the hub's address and have no page of their own until they disconnect.
- The page works while CrossBar is open and the Mac is awake. It goes away when you turn it off or quit CrossBar.
- Changing an account follows the rules of [the Accounts tab](#changing-the-account-an-app-uses). When an app has to quit and reopen, the page asks first. Signing in happens only on the Mac.
- How fast you are using a limit up is worked out from the costs of this Mac and the [Macs connected to it](#other-macs). It is too low while you also work on a Mac that isn't connected.
- Tokens adds up all of these Macs over the last 24 hours, 7 days or 30 days. Press a day to see its hours.
- A limit's history can also show the tokens and cost behind it, and the cost of 1%. That needs a provider with a single account, because local history doesn't say which account was used.

**Record Limit History** under **Settings → Advanced** keeps the readings of your limits without the page. It is always on while the web dashboard or other Macs use the readings. They are saved in `~/Library/Application Support/io.github.leesj-dev.crossbar/Server/`.

## Other Macs

Connect your Macs to see on each of them, and on the web dashboard, which accounts the apps of all of them use, and to change them. One is the hub, which the others connect to. Each Mac needs CrossBar and [Tailscale](https://tailscale.com), and the hub needs MagicDNS and HTTPS Certificates turned on in Tailscale's DNS settings.

1. On the first Mac, click **Add Mac…** under **Settings → Devices → My Macs** and copy the link. It works once, for 10 minutes. This Mac becomes the hub.
2. On the other Mac, click **Add Mac…** in the same place and paste the link.

**My Macs** is the same on every Mac. Each of them can add another Mac, and the menu beside a Mac has the rest:

- **Rename…** changes what a Mac is called on all of them.
- **Use as Hub…** makes another Mac the hub. Choose the one that is on the most. The limit history is copied to it, and the other Macs connect to it by themselves, also one that is off now and opens CrossBar within 30 days. The Mac that was the hub has to be on for that. If you use the web dashboard it moves too: its address changes, so your devices have to open the new one. When something goes wrong before the new hub has everything, the hub stays where it was.
- **Remove…**, on the hub, and **Disconnect…**, on another Mac, end the connection.

- The Accounts tab then has a card for every Mac. A Mac that is off or asleep shows as it was, with when it was last seen, and can't be changed.
- An account can be used on a Mac only after signing in to it there. Sign-ins never leave the Mac they are on.
- The Macs see each other while CrossBar is open on the hub. Everything on a Mac itself works without it.
- The hub's web dashboard shows the accounts of all the Macs, with the newest limits any of them has read.
- The Cost card and the Models tab add up the tokens and costs of all the Macs. Choose **All Devices**, **This Mac** or another one in their menu. A Mac that is off counts with what it last reported, and history that was copied from one Mac to another counts once.
- The Sessions tab lists the recent sessions of all the Macs, and older ones as you scroll. Those of a Mac that is off are there as far as they were listed before. A session of another Mac can be seen but not opened from here.

## Command line

**Settings → Advanced → Command Line Tool → Install…** adds the command line tool as `crossbar`:

```text
crossbar [provider]
crossbar refresh [provider] [--timeout <seconds>]
crossbar usage [--json] [--timezone <IANA name>]
crossbar accounts [--json]
crossbar accounts use <app> <account> [--yes]
```

- `crossbar` prints the usage limits the app last fetched, as JSON. Each account carries an `accountKey`, which is the same on every Mac, except for accounts whose sign-in doesn't name them, such as those added with an API key.
- `crossbar refresh` asks the running app to refresh now, as its Refresh button would (Antigravity through `agy` included), waits until each account has a new reading (45 seconds at most by default), then prints them as `crossbar` does. The command reads no sign-in and calls no provider itself. Repeated requests while one runs wait for it instead of starting more reads.
- `provider` is an account id (`codex@1a2b3c4d`) or a provider kind (`claude`, `antigravity`) for every account of that kind; omit it for every account.
- Exit codes: 0 printed, 2 bad arguments or unknown provider, 4 nothing fetched yet, 5 the app is not running, 6 an account got no new reading before the timeout or its refresh failed. With 5 and 6 the last reading is still printed.
- `crossbar usage` reads your local history and prints a summary, or a full report with `--json`. It prices with the rates the app last fetched, never uses the network and does not read the Keychain. It counts this Mac only and, unlike the app, includes Codex's automatic reviews.
- `crossbar accounts` asks the running app which account each app on this Mac is signed in to and which accounts it can change to. It also lists every account in CrossBar with its id and key. `--json` prints the same as `crossbar.accounts.v1`.
- `crossbar accounts use <app> <account>` changes one app: `claudeApp`, `claudeCode`, `codex` or `antigravity`. The account is an id or a key. An open app is quit and reopened, except Claude Code, whose account can't change while its sessions run. When that would end Code sessions running in the Claude app, the command stops and says how many, and `--yes` goes ahead.
- Both need the app. Exit code 5 means it is not running or did not answer (`crossbar accounts` then prints the last state it saved), 6 that a change has not finished yet, and 7 that a change was refused or failed, with the reason on standard error.

## Privacy

- Your coding tools' history is read on your Mac and never uploaded.
- The price fetch downloads public price lists and sends nothing about you.
- The update check downloads the appcast from GitHub. Sparkle's system profile is not sent.
- The web dashboard is off by default. When it is on, your devices, and with **Others Can View** those of other Tailscale users, read the limits, account names and plans straight from this Mac, encrypted, over Tailscale. Sign-ins and email addresses are not part of it, except an address that is an account's name.
- Connecting Macs is off by default. A connected Mac sends the hub its name, the limits, names and plans of its accounts, which accounts its apps use, its tokens and costs by session id, model and quarter of an hour, and, for its recent sessions, the title, the project folder, when it was last used, whether it is running and the SSH host it runs on, encrypted, over Tailscale. It sends nothing else of a conversation; a session without a title is listed by the start of its first message. The hub keeps the usage and the sessions while the Mac is connected, and passes them on to the others with the names of the Macs and accounts and which accounts the apps use. Sign-ins stay on their Mac.
- An account's name can be an email address. When you sign in without typing a name, the account is named after the address you signed in with, if the provider reports one, and connected Macs and everyone who can see the web dashboard receive that name. To keep the address off them, rename the account: right-click it under **All Accounts**.
- Account credentials stay in the macOS Keychain, or with the Antigravity CLI for Antigravity accounts. So do the sign-ins CrossBar keeps to change the account in Claude Code, Codex and Antigravity. The Claude app's are private files, still encrypted with the app's own key.
- Privacy Mode works while your screen is shared or recorded: the menu bar then shows only the app icon, and the panel blurs account names. Limits and costs in the panel stay visible. Still screenshots, such as ⌘⇧3 and ⌘⇧4, can't be detected, so they show everything.

## Development

Building a development copy, running the tests and the release steps are in [docs/development.md](docs/development.md).

## License

[MIT](LICENSE).

CrossBar builds on these projects:

- [OpenUsage](https://github.com/robinebers/openusage) by Robin Ebers (MIT): CrossBar includes its code for the provider usage limits. CrossBar is an independent project and is not affiliated with or endorsed by OpenUsage.
- [tokscale-core](https://github.com/junhoyeo/tokscale) by Junho Yeo (MIT) parses local history and prices each request.
- [Chronicles](https://github.com/leesj-dev/Chronicles) (MIT), a usage dashboard by the same author: its log parsing, model naming and Models chart were ported to CrossBar.
- [Sparkle](https://sparkle-project.org) (MIT) installs updates.

The licenses of the bundled code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md), and those of the web dashboard and its server in [web/public/licenses.txt](web/public/licenses.txt). The app carries both.
