<p align="center"><img src="docs/images/icon.png" width="128" alt="CrossBar icon" /></p>

<h1 align="center">CrossBar</h1>

<p align="center"><b>Your AI coding limits, costs and sessions, one click away in the menu bar.</b></p>

<p align="center">English · <a href="README.ko.md">한국어</a></p>

CrossBar is a macOS menu bar app for people who code with Claude, Codex, Antigravity, and other AI tools. It shows how much of each account's usage limit you have used. It also shows what your usage would cost at list prices and which models it went to. Finally, it lists the sessions you ran. Everything is read from your own Mac; nothing is uploaded.

<table>
  <tr>
    <td width="33%" valign="top"><a href="docs/images/usage.png"><img src="docs/images/usage.png" alt="Usage tab" /></a></td>
    <td width="33%" valign="top"><a href="docs/images/models.png"><img src="docs/images/models.png" alt="Models tab" /></a></td>
    <td width="33%" valign="top"><a href="docs/images/sessions.png"><img src="docs/images/sessions.png" alt="Sessions tab" /></a></td>
  </tr>
  <tr>
    <td valign="top"><b>Usage</b>: today's, yesterday's and the last 30 days' cost, and the session and weekly limits of every account</td>
    <td valign="top"><b>Models</b>: cost or tokens per model, day by day or hour by hour</td>
    <td valign="top"><b>Sessions</b>: recent sessions with their cost, tokens and model, by project or by tool</td>
  </tr>
</table>

## Why CrossBar

### How it started

CrossBar began with [OpenUsage](https://github.com/robinebers/openusage). Up to 0.7.x, OpenUsage showed a Cost card next to the usage limits, with the list-price cost of your local Claude Code and Codex history. In 0.8.0 the card was gone, and only the limits were left. CrossBar puts the two back together: the providers and usage limits of OpenUsage 0.8.2, with the Cost card of 0.7.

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
- **Many tools, one view.** Local history from Claude Code, Codex, Antigravity, Copilot, OpenCode and Grok is counted together. Usage limits are also shown for Amp, Grok Build (formerly Cursor), Devin, Muse Code, Ollama, OpenRouter and Z.ai.
- **One Claude session list across accounts.** While CrossBar runs, it keeps the Claude desktop app's session lists the same in every account. It backs up the folder first, moves deleted sessions to a trash folder, and holds large deletions until you confirm them.
- **Local and private.** History is read on your Mac, credentials stay on it too, and Privacy Mode hides usage and account names from screenshots and screen recordings.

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

CrossBar checks for updates once a day and asks before installing one. **Check for Updates…** in the panel's ⋯ menu checks right away, and **Settings → Advanced → Updates** turns the daily check off. Updates are verified with CrossBar's update key before they are installed. Every release is signed with the same certificate, so macOS keeps CrossBar's Keychain access after an update.

### Build and sign it yourself

If you would rather not allow a downloaded app, build CrossBar on your own Mac. A copy you build and sign yourself opens without the warning.

You need:

- Xcode 26, for its Swift 6.2 toolchain and `actool`, which compiles the app icon
- Rust through [rustup](https://rustup.rs) (`brew install rustup`); the build picks the toolchain pinned in `engine/rust-toolchain.toml`

```sh
git clone https://github.com/leesj-dev/CrossBar.git
cd CrossBar
script/make_signing_identity.sh
script/build_dmg.sh --local
open dist/release/CrossBar-*.dmg
```

- `make_signing_identity.sh` creates a self-signed code signing certificate, "CrossBar Self-Signed", in your login keychain. It is created only once; later builds reuse it, so macOS keeps CrossBar's Keychain access across rebuilds.
- `build_dmg.sh --local` builds a universal app, signs it with that certificate, and packs it into a DMG.

The first build downloads tokscale-core and the Swift packages, and takes several minutes. A copy built with `--local` never checks for updates; pull and run the same commands to update it.

### First steps

1. Click the CrossBar icon in the menu bar, or press the shortcut set in **Settings → General → Global Shortcut**.
2. The Cost card on the Usage tab works right away, from your local history, with no sign-in.
3. To see usage limits, click **Add Account** and sign in to Claude, ChatGPT or another provider.

## Features

### Usage tab

- **Cost card**: Today, Yesterday and 30 Days, shown as Cost, Cost/MTok or Tokens.
- **Usage-limit cards**: one per provider, with the session and weekly limits of each account and when they reset. The tick on a bar is where you would be at an even pace; **Settings → Display** turns it on. **Unify Accounts** there shows all your Claude or ChatGPT accounts as one.
- **Limit resets**: when Claude, ChatGPT or Z.ai has granted your account a reset, the card lists it with its expiry, and you can use it from there.
- **Menu bar**: every account checked under **Settings → Display → Menu Bar Icons** shows its session and weekly limits beside the provider's mark. When a provider has more than one account, the mark carries the first letter of the account's name.

To move Claude Code, the Claude app or Codex to another account, see [Switching Claude and Codex accounts](#switching-claude-and-codex-accounts).

### Models tab

- Choose the metric and the range (7 days, 30 days, 90 days or All time).
- See the total with its daily average (click a total of tokens or requests for every digit), a daily stacked-bar chart, and the model list.
- Click a model to hide or show it. Click a day to see it hour by hour; the back chevron or Esc returns to the days.

### Sessions tab

- Recent sessions with an indicator on the ones still running. **Show** picks what each one lists: cost, tokens and latest model.
- **Group** groups them by project or by provider.
- Right-click a session to copy its resume command or show its project in Finder.
- The footer shows the Claude session list sync, with Pause and Resume.

### Settings

General (Show Cost card, Launch at Login, Default Tab, Refresh Every, Global Shortcut, appearance), Display, Alerts (Warning, Critical, Burning Fast, Use It or Lose It), and Advanced (Privacy Mode, updates, the command line tool, log level).

## Supported tools

### Local history (costs, Models and Sessions)

Claude Code, Codex, Antigravity, Copilot, OpenCode and Grok.

Copilot's history includes the VS Code Chat requests tokscale-core skips, as in Chronicles. Requests stored without token counts add to the Requests total only, and count as unpriced.

An app opened from Finder does not see `CLAUDE_CONFIG_DIR` or `CODEX_HOME` exported in a shell, so it reads `~/.claude` and `~/.codex`. The command line tool honours the variables.

### Usage limits

Claude and ChatGPT, plus these providers ported from OpenUsage 0.8.2:

| Provider    | Sign-in                                                                                         |
| ----------- | ----------------------------------------------------------------------------------------------- |
| Amp         | Browser sign-in                                                                                 |
| Antigravity | Google sign-in through the Antigravity CLI (`agy`)                                              |
| Copilot     | GitHub sign-in (github.com or a GHE.com domain), or an organization and a token for its billing |
| Devin       | Browser sign-in                                                                                 |
| Grok        | Browser sign-in                                                                                 |
| Grok Build  | Browser sign-in at cursor.com (Grok Build is the app Cursor became)                             |
| Muse Code   | Browser sign-in                                                                                 |
| Ollama      | API key                                                                                         |
| OpenCode    | OpenCode Console sign-in, or a Go API key                                                       |
| OpenRouter  | API key (a Management key shows the account's balance; a standard key shows its own limits)     |
| Z.ai        | API key                                                                                         |

Antigravity needs its CLI, `agy` 1.5.22 or later, in `~/.local/bin`, `/opt/homebrew/bin` or `/usr/local/bin`. Its limits refresh when you open CrossBar, choose Refresh, or press ⌘R — not on a background schedule.

API keys and tokens are stored in the Keychain; `agy` keeps each Antigravity sign-in in a private folder under `~/Library/Application Support/io.github.leesj-dev.crossbar/`. Apart from Antigravity, these providers have not been checked with live accounts yet; their behavior is covered by the tests OpenUsage wrote against recorded responses.

## How costs are counted

Costs are estimates at list prices, not what you were billed. The usage engine, `crossbar-engine` ([engine/](engine/README.md)), reads the history and prices every request with [tokscale-core](https://github.com/junhoyeo/tokscale).

- Rates come from LiteLLM, OpenRouter and models.dev. A cost the tool recorded itself is used as it is.
- The rates tokscale-core leaves out are listed with their sources in [engine/src/rules.rs](engine/src/rules.rs).
- A request without a price counts toward tokens but not cost. The Models tab says how many such requests a day or a model has.
- Rates are today's, whatever the day of the usage. They are fetched while the app runs and cached in `~/Library/Application Support/CrossBar/engine/`. Without a network on the very first launch, costs stay unpriced until the rates arrive.

## Claude session list sync

While CrossBar runs, it watches the Claude desktop app's per-account session folders and makes them agree:

- A session that exists in one account is created in the others. When copies differ, the newest one wins.
- Archiving or unarchiving a session in one account applies to the others.
- Marking a session as completed (its "needs input" or "failed" dot) is kept across accounts. Claude itself forgets that mark for sessions on this Mac when the account changes, so CrossBar reads it and writes it into the session records.
- Scheduled tasks and the suggested-task backlog are merged across accounts item by item, with each task's latest run time, so a task that ran in one account is not run again in another. Sidebar groups and unread marks stay per account.
- Deleting a few sessions removes them from the others too. They are moved to `session-sync/trash/`, not erased. If more than 5 vanish from one account at once, CrossBar holds them, and the Sessions tab offers Delete Everywhere, which asks first, or Bring Back.
- While Claude is running, new sessions are added to its open account right away. Existing records in that account are not overwritten or removed until Claude quits.
- Before its first change, CrossBar copies the sessions folder to `session-sync/backups/`. If the folder layout is not what it expects, it stops and says so instead of guessing.
- While sessions are being copied between accounts, arrows turn beside the Claude heading in the Usage tab and the Sessions tab footer says how many accounts are syncing. A clock in their place means some changes wait until Claude quits or switches accounts.
- Pause in the Sessions tab stops syncing until you choose Resume.

Its state, backups and trash live in `~/Library/Application Support/CrossBar/session-sync/`.

Limits:

- Don't run another tool that syncs the same folders while CrossBar runs, or a second copy of CrossBar.
- SSH environments are not copied between accounts yet. An SSH session copied to another account may need its environment added there.
- Codex sessions are not synced, because the Codex desktop app already lists the sessions of every account on the Mac. `codex resume <id>`, the command the Sessions tab copies, opens a session from any account.

## Switching Claude and Codex accounts

On the Usage tab, each Claude or ChatGPT account that an app on this Mac is signed in to shows a laptop mark beside its name, and an account an app can be moved to shows **Switch**. For a Claude account the apps are Claude Code and the Claude app, whose Code tab runs Claude Code with the app's own sign-in; for a ChatGPT account it is Codex. Switch signs every app of that kind in to the account. `crossbar switch` does the same from a terminal or another program, such as AgentsView's phone page.

- CrossBar keeps a copy of each sign-in it sees, and of the sign-in a switch replaces, as private files in `~/Library/Application Support/CrossBar/SignIns`. An app can be switched to an account once that account was signed in to it on this Mac (`/login` in Claude Code, signing in in the Claude app, `codex login`). An app with no copy for the account keeps its sign-in. CrossBar never signs in on its own.
- While Claude Code and the Claude app are on different accounts, both accounts show the laptop mark, and **Switch** on either brings the other app over.
- Claude Code: only the Claude sign-in in its Keychain item and the `oauthAccount` entry of `~/.claude.json` change; MCP servers' tokens and other settings stay. Claude Code sessions that are running move to the new account at their next token renewal, because Claude Code checks the stored sign-in before saving renewed tokens.
- The Claude app: CrossBar quits it, replaces its sign-in settings and claude.ai cookies (still encrypted with the app's own key, so a copy works only on this Mac), reopens it and waits for its log to name the new account. Code sessions running in the app stop when it quits.
- Log Out in the Claude app ends that account's session on the server, so CrossBar's copy of it stops working: CrossBar notices the logout in the app's log, forgets the copy and stops offering **Switch** for it until the account is signed in to the app again.
- After **Add New Account** adds a Claude account the Claude app was never signed in to, CrossBar offers to sign the app in to it too, because the browser's sign-in doesn't reach the app. **Open Claude** saves the app's current account, clears the sign-in on this Mac only and reopens the app on its sign-in screen; once you sign in there, **Switch** moves between both accounts. **Not Now** adds the account for its usage limits only.
- Codex: `auth.json` is replaced byte for byte. A switch is refused while a Codex CLI runs in a terminal, since it would write the old account back; the Codex desktop app is quit and reopened around the switch.

## Command line

**Settings → Advanced → Terminal Helper → Install…** adds the command line tool as `crossbar`:

```text
crossbar [provider]
crossbar refresh [provider] [--timeout <seconds>]
crossbar usage [--json] [--timezone <IANA name>]
crossbar switch [account]
```

- `crossbar` prints the usage limits the app last fetched, as JSON.
- `crossbar refresh` asks the running app to refresh now, as its Refresh button would (Antigravity through `agy` included), waits until each account has a new reading (45 seconds at most by default), then prints them as `crossbar` does. The command reads no sign-in and calls no provider itself. Repeated requests while one runs wait for it instead of starting more reads.
- `provider` is an account id (`codex@1a2b3c4d`) or a provider kind (`claude`, `antigravity`) for every account of that kind; omit it for every account.
- Exit codes: 0 printed, 2 bad arguments or unknown provider, 4 nothing fetched yet, 5 the app is not running, 6 an account got no new reading before the timeout or its refresh failed. With 5 and 6 the last reading is still printed.
- `crossbar usage` reads your local history and prints a summary, or a full report with `--json`. It prices with the rates the app last fetched, never uses the network and does not read the Keychain.
- `crossbar switch` prints, as `crossbar.switch.v1` JSON, whether each Claude and ChatGPT account is signed in to Claude Code, the Claude app or Codex on this Mac (`active`) and whether it can be switched to (`switchable`). With an account id it first switches, as **Switch** does; exit code 7 means the switch was refused or failed, with the reason on standard error.

## Privacy

- Your coding tools' history is read on your Mac and never uploaded.
- The price fetch downloads public price lists and sends nothing about you.
- The update check downloads the appcast from GitHub. Sparkle's system profile is not sent.
- Account credentials stay in the macOS Keychain, or with the Antigravity CLI for Antigravity accounts. Saved Claude Code and Codex sign-ins for switching are private files readable only by you, as Codex keeps its own.
- Privacy Mode hides usage and account names while the screen is being captured.

## Development

Building a development copy, running the tests and the release steps are in [docs/development.md](docs/development.md).

## License

[MIT](LICENSE).

CrossBar builds on these projects:

- [OpenUsage](https://github.com/robinebers/openusage) by Robin Ebers (MIT): CrossBar includes its code for the provider usage limits. CrossBar is an independent project and is not affiliated with or endorsed by OpenUsage.
- [tokscale-core](https://github.com/junhoyeo/tokscale) by Junho Yeo (MIT) parses local history and prices each request.
- [Chronicles](https://github.com/leesj-dev/Chronicles) (MIT), a usage dashboard by the same author: its log parsing, model naming and Models chart were ported to CrossBar.
- [Sparkle](https://sparkle-project.org) (MIT) installs updates.

The licenses of all bundled code are in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
