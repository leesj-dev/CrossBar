# Developing CrossBar

This page is for working on CrossBar itself. To install or build the app for everyday use, see the [README](../README.md#quick-start).

## Requirements

- macOS 15 or later
- Xcode 26: its Swift 6.2 toolchain (the package uses `swift-tools-version: 6.2`), and `actool`, which compiles the Icon Composer document `assets/AppIcon.icon` into the app icon
- Rust through rustup (`brew install rustup`). `script/build_engine.sh` builds the usage engine with the toolchain pinned in `engine/rust-toolchain.toml`.
- Node.js (`brew install node`), for the web dashboard; `web/package.json` says which versions work. The built page isn't in Git.

## Layout

```text
Sources/CrossBarApp/       App entry point and the Sparkle updater (the only target that links Sparkle)
Sources/CrossBarKit/       Menu bar panel, tabs, settings and stores
Sources/CrossBarAccounts/  Accounts, providers, sign-ins and the last readings; nothing that draws
Sources/CrossBarUsage/     Reads the engine's report and turns it into costs, models and sessions
Sources/CrossBarSessions/  Claude desktop session list sync and the session catalog
Sources/CrossBarSeats/     Which account each app on this Mac is signed in to, and changing it
Sources/CrossBarLink/      Runs the server in the app, talks to it or to another Mac's, and publishes it with Tailscale
Sources/CrossBarServer/    The server: the limit history, the page's API and the API of other Macs (SwiftNIO, SQLite)
Sources/CrossBarMessages/  What the app, the server and the servers of other Macs say to each other
Sources/CrossBarLinkLines/ JSON lines for crossbar-server and tests
Sources/CrossBarSystem/    File, process and encoding helpers
Sources/CrossBarCLI/       The `crossbar` command line tool
Sources/CrossBarServerTool/ `crossbar-server`, the server as a program of its own for work on the page; it never ships
engine/                    Rust usage engine (`crossbar-engine`) built on tokscale-core
web/                       The web dashboard (Svelte), which the app carries in `Contents/Resources/Page`
script/                    Build, test, signing and release scripts
```

## Build and run

```sh
script/build_and_run.sh
```

This builds CrossBar, stages a signed development app at `dist/CrossBar.app` and launches it.

- The development build uses its own bundle identifier (`io.github.leesj-dev.crossbar.dev`), so it has its own settings and accounts. The sign-ins kept for changing accounts are shared with an installed copy, because both change the same apps: the Keychain service `io.github.leesj-dev.crossbar.saved-sign-ins` and the folder `~/Library/Application Support/CrossBar/SignIns`.
- It is signed with an Apple Development identity if one is in the keychain, so permission grants survive rebuilds. Without one it is ad-hoc signed.
- It never checks for updates.

`script/build_and_run.sh build` builds and signs without launching. `logs` launches and streams the app's log.

Running the development build next to an installed copy is not supported, because both would sync the same Claude session folders. Sync passes take a lock, so the second copy skips its passes, but quit the installed copy while you work.

## Tests

```sh
script/check.sh
```

This builds the engine for the CLI tests, checks that each Swift target declares the CrossBar modules it imports, runs the Swift and engine tests, lints the app and page, and runs the page tests. It lists any failures at the end. GitHub Actions runs the same command on macOS 26 for pull requests and pushes to `main`.

On a Mac someone is using, `script/test_quiet.sh` checks the frontmost app five times a second and fails if a test took the keyboard. On the runner, `CI=true` turns off that watch. The checks leave out tests that need the keyboard. Run them on an idle Mac with `CROSSBAR_FOCUS_TESTS=1 script/test_quiet.sh --filter 'InlineRenameFocusTests|MetricMenuTests'`.

To run just the Swift tests, use `script/test_quiet.sh`, or `script/test_quiet.sh --filter CrossBarUsageTests` for the usage tests. Without a built engine, that suite skips `UsageCommandTests.testCollectsThroughTheEngine`; `script/check.sh` builds the engine first. The engine and the page have their own tests:

```sh
(cd engine && cargo test --locked)
(cd web && npm ci --ignore-scripts && npm run check && npm test)
```

`LinkIntegrationTests` runs the app's side against the real server, with made-up accounts, a temporary folder and no Tailscale.

`script/compare_chronicles.py` checks that CrossBar and a local checkout of [Chronicles](https://github.com/leesj-dev/Chronicles), a separate dashboard by the same author, count and price usage the same way. It is optional; neither app needs the other.

## Lint and format

`script/lint.sh` checks the Swift code with SwiftFormat and SwiftLint and the page with oxfmt, oxlint and svelte-check, and changes nothing. `script/lint.sh swift` and `script/lint.sh web` check only one of them, and `script/lint.sh format` rewrites the sources in the format. The first run downloads the pinned SwiftFormat and SwiftLint into `.build/lint-tools`.

## Accounts and providers

`CrossBarAccounts` is what the app and `crossbar` share, so the command line tool links no view. Its declarations are `package` only where another target uses them. In `CrossBarKit`, `Support`, `Models` and `Services` use nothing from `Stores`, `Views` or `App`, and `Stores` nothing from `Views` or `App`; views read the app's parts from `AppContainer`. The tests of both targets are in `CrossBarKitTests`.

- An `Account` is what is stored, and an `AccountCard` what the app shows it as. A card has an `id` such as `claude@1a2b3c4d` (`cardID`), which the settings and `crossbar` use too. "Provider" always means the company, `ProviderKind`.
- `AccountRuntime` reads one account: `AccountSignIn` loads, renews and saves its sign-in, and the provider's `UsageSource` reads the usage. The result is an `AccountSnapshot` of labelled lines. A `MetricDescriptor` says which line a row shows, and a `MetricReading` is that row with its values.
- `LimitsStore` has the runtimes and the snapshots. `LimitsRefresher` decides when they are read, and `SignInReplacement` is the only way to give an account another sign-in.
- `AccountStore` changes one account at a time. It writes the Keychain item first and the list after it, both off the main actor, and quitting waits for them.
- The names of types and properties are free to change, but not what is stored or sent: settings keys, JSON fields, raw values, the lines' labels and the plan names. `CodingKeys` keep the old field where a property has another name.
- To add a provider, make a folder in `Providers` with its client, mapper, metrics, source and sign-in, and add a case to `ProviderKind`. The compiler names the switches that need it, and a test asks for its mark in `web/src/marks.ts`.
- A request that spends a reset calls `AccountSignIn.requireAccount` right before it is sent, and keeps its request id until the provider has said what became of it.

## The session list and the sync

`SessionCatalog` in `CrossBarSessions/Catalog` has one reader for each tool. `listing()` looks at the folders once, and `next(_:)` opens only the files the next page needs, so a page never misses or repeats a session. The sync (`SessionSyncEngine`) shares the record parser with it and nothing else, because it deletes.

## Changing accounts

`SeatController` in `CrossBarSeats` is the only code that changes the account of an app. It has one adapter per app, and one change runs at a time across every process, under the lock file `SignIns/.lock` that earlier versions use too.

- `SeatController.live()` reaches this Mac's real sign-ins and stops a test that calls it. `AppContainer` has no default for its controller; tests pass `.isolated(home:)`, or one made of fake adapters. Nothing else that `AppContainer`, `AccountStore` or a login reaches this Mac or the network with has a default either: `AppContainer.live` puts the real ones together, and tests call `.forTesting`.
- `ChangeJournal` (`SignIns/.changes.json`) records a change before the first write and until its result has been checked: the app, the two account keys and the phase, nothing secret. An entry that is still there belongs to a change that was cut short or could not be undone. `SeatController` hands it to the adapter's `recover` at launch and before every save or change. Until that succeeds, the app's sign-in is neither saved nor replaced, and the reason is its `problem`. An entry that can't be read holds up only its own app; a file that can't be read holds up all of them until the user deletes it, as the message says. `recover` quits and opens no app, and replaces nothing CrossBar has no copy of.
- The sign-ins of Claude Code and Antigravity are written with `/usr/bin/security`, as those tools do it, so the item's access list stays as it is and macOS asks nothing. The value goes to `security -i` on standard input. One whose command line is longer than `security -i` reads (4,032 bytes, an item of about 2 KB, since it is written as hex) goes in the arguments instead. That gives programs of the same user nothing they didn't have, but other users logged in to the Mac can see it in the process list while the command runs. It is left so on purpose. Use another way only after trying it on a Keychain item made for the test.
- Every save goes through `requireOneAccount`, which refuses a sign-in whose parts name two accounts, or whose session cookie or refresh token is the one saved for another account.
- Don't use the apps' own Log Out while testing, or `codex login` over a sign-in you want to keep: both end the sign-in on the server, and its saved copy with it. `beginSignIn`, for the Claude app and Antigravity, therefore saves the current sign-in and takes it out of the app first, under a journal entry without a target.
- Claude Code and Codex sign in through the browser instead, without touching the app's sign-in. `SeatController.signInWithBrowser` refuses what would be refused later, then `CommandLineSignIn` runs `claude auth login` or `codex login` with an empty folder (`Application Support/<bundle id>/SignIn/<app>`) as its `CLAUDE_CONFIG_DIR` or `CODEX_HOME`, and hands back a `NewSignIn` that only lives in memory. Claude Code keeps the tokens in a Keychain item named after a digest of that folder's path, so the path is fixed: a crash's leftovers are cleared at the next launch or sign-in, and so is the program itself, which `<app>.json` beside the folder names. Neither the change lock nor `isBusy` is held while the browser is open.
- `adopt` then puts the `NewSignIn` in place like a change, also for the account in use, where `change` has nothing to do. Another account's is saved first and stays available when the change is refused. The account in use keeps the copy it has until the new sign-in has replaced it, because the app does too.
- `SeatController.live()` is the only one with a real `BrowserSignIn`. Tests use a fake, or `CommandLineSignIn` with shell scripts for the programs and files for the Keychain, and never open a browser.
- The address of an account CrossBar has no name for comes from `SeatAdapter.address(of:)` and stays in `SeatStore.addresses`. Never add it to `SeatState`, which is published in the settings and sent to the command line tool, and never log it.
- `SavedMarks` says which Codex copies no longer work. `wasCurrent` is set when the current sign-in is saved and cleared when CrossBar replaces it, so an account that has it without being current left some other way. `isRefused` is the server's answer to `SignInCheck`, which `CodexSeat.change` asks before it quits anything; it stays until another sign-in of the account is saved. Such an account is not in `ready`. For Claude Code and Antigravity nothing tells, so their copies stay offered. Tests pass their own `SignInCheck` and never use the network.
- `SeatStore` is what the views use. At launch it lets the controller settle such a change, then moves the copies of earlier versions into the Keychain before it first looks at the apps, then saves the current sign-ins every five minutes and when the panel opens.
- `SeatRows` turns the apps' states, the change plans and the accounts into what the Accounts tab shows, and `SeatChangeFlow` decides when a change is confirmed. Neither draws anything, so most of the tab is tested as data. `AccountsFixture` in the tests hosts the whole panel with made-up accounts.
- macOS ties the saved copies to the app that made them, so the command line tool never opens them. `crossbar accounts` asks the app through distributed notifications (`SeatsSignal`), as `crossbar refresh` does. Any process can see those, so they name accounts by key and never by address.
- The app publishes two values in its settings for the tool: `crossbar.accountKeys.v1`, the key of each account id, and `crossbar.seats.v1`, the last state of the apps. Neither holds an email address or a credential.
- An account key is the provider and the first 16 hex digits of the SHA-256 of the account's identity. An account without an identity, such as an API key's, gets a key made of this Mac's id and its own.

## The web dashboard and the limit history

`LocalServer` in `CrossBarServer` keeps the history of the limits and answers the phone. It is an actor in the app's own process with a thread of its own. It reads no sign-in and calls no provider, and `CrossBarServer` never depends on `CrossBarSeats`: the app sends it what to show and carries out what a phone asks for. It runs only while **Record Limit History** is on in **Settings → Advanced** or **Web Dashboard** in **Settings → Devices**, or while this Mac is the hub, or was it until some Macs that were off have followed; all are off by default.

- The app and the server exchange the values in `CrossBarMessages`. They are JSON only between Macs, and between a test program and `crossbar-server`, which reads and writes one object per line using `CrossBarLinkLines`.
- The page has no sign-in of its own. `tailscale serve` adds `Tailscale-User-Login` and replaces one the client sent, and the server lets in the login the app published as the owner, and others to look when `guest_views` allows it. A request without the header, as from a tagged device, gets nothing but the page's files. Programs on the Mac reach the port directly and can send any header. The server can't check who is on the other end: macOS 27 shows an app only its own user's sockets, so Tailscale's (run by root) look like another user's. Pairing codes are only for connecting Macs.
- Requests come from other devices, and a trap in the server would end the whole app. Arithmetic on numbers from outside therefore reports its overflow or stays within bounds, and nothing from outside is force-unwrapped or used as an index unchecked.
- `LinkServer` starts and stops the server, and tries again after longer and longer waits when it can't start. A newer database, unreadable data and missing page files are final.
- `LinkBridge` turns the stores into messages. It collects changes for 200 ms and sends whole states, and everything again once a server is ready. Never send it `SeatStore.addresses`, or a text that still has an address in it.
- A page's change goes through `SeatStore.changeForPhone`. It never quits an app, or ends more sessions, than the phone has confirmed.
- The server listens on `127.0.0.1` only. `PhonePublisher` runs `tailscale serve` in the foreground on a free port from 8443 to 8452, so the address disappears with the app, and never touches another service's entry. A shell holds the command, and it is ended only by closing the shell's input.
- Another Mac's app connects to the server of the hub (`MainMac` in the code), which never connects to it. `MainMacLink` takes the same messages as `LinkServer`, so `LinkBridge` doesn't know which one it feeds. It reports with `PUT /api/v1/mac/state` and waits for news with `GET /api/v1/mac/updates`, which answers as soon as something is new, or after 25 seconds. A Mac that hasn't asked for 40 seconds counts as off.
- Usage travels in parts (`UsagePart`): what one session used with one model in a quarter of an hour, with no title, path or text. Each app sends the UTC days that changed, the server keeps them by Mac and day and passes them on unread, and `UsageReport.adding` adds them up in each app. Of a part that several Macs have, the one with the most tokens counts. A connected Mac keeps the others' usage in `OtherMacsUsage.json`, for when it can't reach the hub.
- A Mac's name goes with the time it was chosen (`named_at`), and the latest one counts, so it can be changed on any Mac.
- The next hub does the work of a move (`LinkStore+Hub.swift`, `Hub.swift` in `CrossBarServer`). It starts its server, copies `GET /api/v1/mac/hub/archive` page by page, and only then sends `POST /api/v1/mac/hub/hand-over`, which can be repeated. From then on the hub so far answers every Mac with 410 `moved` and the new address. The archive holds the hashes of the Macs' tokens, so each Mac keeps its own. `HubTakeOver` holds everything about a move on the next hub, and what is left to do is saved, so CrossBar goes on with it after a restart. The hub so far runs that way until every Mac has left it, or for 30 days (`moved` in its database).
- A Mac asks the server before it carries out a request, and the server agrees once and in time, so a Mac that wakes up later changes nothing. Its token is good only for its own state, and is kept in its Keychain.
- `ServerFolders.live()` and `Tailscale.live()` stop a test that calls them. `AppContainer` gets a `LinkStore` that does nothing unless it is given another; tests use `FakeServers`.
- The development build has its own history, in `~/Library/Application Support/io.github.leesj-dev.crossbar.dev/Server/`.

To work on the page, `(cd web && npm run dev:mock)` serves it with invented answers. `python3 -I script/fake_app.py` plays the app for `crossbar-server` (build it with `swift build --product crossbar-server`) and prints the command that points `npm run dev` at it. With `--second-mac` an invented Mac mini is connected as well, and Return turns it off and on.

`THIRD_PARTY_NOTICES.md` lists the Rust code linked into `crossbar-engine`, with the license texts, and the app carries the file in `Contents/Resources`. Update it when `engine/Cargo.lock` or the toolchain changes. This lists what is linked for one target (run it for `x86_64-apple-darwin` too):

```sh
(cd engine && cargo tree --locked --target aarch64-apple-darwin -e normal,no-proc-macro --prefix none --format '{p} {l}' | sed 's/ (\*)//' | sort -u)
```

`web/public/licenses.txt` lists the work of others in the page and the server, with SwiftNIO and the packages it brings. Update it when their versions in `Package.resolved`, a font or an icon changes.

## Releasing

A release is signed with two keys, both kept in the login keychain of the Mac that builds it. Create them once:

```sh
script/make_signing_identity.sh
swift package resolve
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account crossbar
```

- `make_signing_identity.sh` creates the self-signed code signing certificate "CrossBar Self-Signed". Every release is signed with it, so macOS keeps CrossBar's Keychain access after an update.
- `generate_keys` creates the Sparkle update key. Its public half must match `script/sparkle_public_key.txt`.

Back both up: Keychain Access exports the certificate with its private key as .p12, and `generate_keys --account crossbar -x <file>` exports the update key. A release signed with another certificate makes macOS ask for Keychain access again, and one signed with another update key cannot update the copies already installed.

To release:

1. Look at what changed in [OpenUsage](https://github.com/robinebers/openusage) since the commit named in `docs/provenance.md`, port only fixes to a provider's API, a sign-in or security, and note the last commit you looked at. The `*UsageClient` and `*UsageMapper` files have the same names there.
2. Set the version in `VERSION`, and write what changed for the people who use CrossBar in `docs/releases/<version>.md`. The update window shows it.
3. Run `script/build_dmg.sh`. It builds the universal app into `dist/release/`, packs `CrossBar-<version>.dmg`, and writes `appcast.xml` pointing at that release's download.
4. Tag the commit `v<version>`, create a GitHub release for the tag with the same notes, and attach the `.dmg` and `appcast.xml`. Installed copies read the appcast of the latest release.

A release is not notarized and is signed without the hardened runtime: without a Team ID, library validation would refuse Sparkle.
