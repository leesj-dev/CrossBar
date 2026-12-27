# Developing CrossBar

This page is for working on CrossBar itself. To install or build the app for everyday use, see the [README](../README.md#quick-start).

## Requirements

- macOS 15 or later
- Xcode 26: its Swift 6.2 toolchain (the package uses `swift-tools-version: 6.2`), and `actool`, which compiles the Icon Composer document `assets/AppIcon.icon` into the app icon
- Rust through rustup (`brew install rustup`). `script/build_engine.sh` builds the usage engine with the toolchain pinned in `engine/rust-toolchain.toml`.

## Layout

```text
Sources/CrossBarApp/       App entry point and the Sparkle updater (the only target that links Sparkle)
Sources/CrossBarKit/       Menu bar panel, tabs, settings, providers and stores
Sources/CrossBarUsage/     Reads the engine's report and turns it into costs, models and sessions
Sources/CrossBarSessions/  Claude desktop session list sync and the session catalog
Sources/CrossBarSeats/     Which account each app on this Mac is signed in to, and changing it
Sources/CrossBarFiles/     Private file helpers that CrossBarSeats and CrossBarSessions share
Sources/CrossBarCLI/       The `crossbar` command line tool
engine/                    Rust usage engine (`crossbar-engine`) built on tokscale-core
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
script/test_quiet.sh
```

runs the whole suite without letting test windows take the keyboard. `swift test --filter CrossBarUsageTests` runs only the usage tests. The engine has its own tests: `(cd engine && cargo test --locked)`.

`script/compare_chronicles.py` checks that CrossBar and a local checkout of [Chronicles](https://github.com/leesj-dev/Chronicles), a separate dashboard by the same author, count and price usage the same way. It is optional; neither app needs the other.

`script/check_removed.sh` looks for code that the original port was meant to leave out. Some provider names it bans were later brought back on purpose, so it currently reports them.

## Changing accounts

`SeatController` in `CrossBarSeats` is the only code that changes the account of an app. It has one adapter per app, and one change runs at a time across every process, under the lock file `SignIns/.lock` that earlier versions use too.

- `SeatController.live()` reaches this Mac's real sign-ins and stops a test that calls it. `AppContainer` has no default for its controller; tests pass `.isolated(home:)`, or one made of fake adapters.
- `ChangeJournal` (`SignIns/.changes.json`) records a change before the first write and until its result has been checked: the app, the two account keys and the phase, nothing secret. An entry that is still there belongs to a change that was cut short or could not be undone. `SeatController` hands it to the adapter's `recover` at launch and before every save or change. Until that succeeds, the app's sign-in is neither saved nor replaced, and the reason is its `problem`. An entry that can't be read holds up only its own app; a file that can't be read holds up all of them until the user deletes it, as the message says. `recover` quits and opens no app, and replaces nothing CrossBar has no copy of.
- Every save goes through `requireOneAccount`, which refuses a sign-in whose parts name two accounts, or whose session cookie or refresh token is the one saved for another account.
- Don't use the apps' own Log Out while testing, or `codex login` over a sign-in you want to keep: both end the sign-in on the server, and its saved copy with it. `beginSignIn`, for the Claude app and Antigravity, therefore saves the current sign-in and takes it out of the app first, under a journal entry without a target.
- Claude Code and Codex sign in through the browser instead, without touching the app's sign-in. `SeatController.signInWithBrowser` refuses what would be refused later, then `CommandLineSignIn` runs `claude auth login` or `codex login` with an empty folder (`Application Support/<bundle id>/SignIn/<app>`) as its `CLAUDE_CONFIG_DIR` or `CODEX_HOME`, and hands back a `NewSignIn` that only lives in memory. Claude Code keeps the tokens in a Keychain item named after a digest of that folder's path, so the path is fixed: a crash's leftovers are cleared at the next launch or sign-in, and so is the program itself, which `<app>.json` beside the folder names. Neither the change lock nor `isBusy` is held while the browser is open.
- `adopt` then puts the `NewSignIn` in place like a change, also for the account in use, where `change` has nothing to do. Another account's is saved first and stays available when the change is refused. The account in use keeps the copy it has until the new sign-in has replaced it, because the app does too.
- `SeatController.live()` is the only one with a real `BrowserSignIn`. Tests use a fake, or `CommandLineSignIn` with shell scripts for the programs and files for the Keychain, and never open a browser.
- The address of an account CrossBar has no name for comes from `SeatAdapter.address(of:)` and stays in `SeatStore.addresses`. Never add it to `SeatState`, which is published in the settings and sent to the command line tool, and never log it.
- `SavedMarks` says which Codex copies no longer work. `wasCurrent` is set when the current sign-in is saved and cleared when CrossBar replaces it, so an account that has it without being current left some other way. `isRefused` is the server's answer to `SignInCheck`, which `CodexSeat.change` asks before it quits anything; it stays until another sign-in of the account is saved. Such an account is not in `ready`. For Claude Code and Antigravity nothing tells, so their copies stay offered. Tests pass their own `SignInCheck` and never use the network.
- `SeatStore` is what the views use. At launch it lets the controller settle such a change, then moves the copies of earlier versions into the Keychain before it first looks at the apps, then saves the current sign-ins every five minutes and when the panel opens.
- `SeatRows` turns the apps' states, the change plans and the accounts into what the Accounts tab shows, and `SeatChangeFlow` decides when a change is confirmed. Neither draws anything, so most of the tab is tested as data. `AccountsFixture` in the tests hosts the whole panel with made-up accounts.
- macOS ties the saved copies to the app that made them, so the command line tool never opens them. `crossbar accounts` and `crossbar switch` ask the app through distributed notifications (`SeatsSignal`), as `crossbar refresh` does. Any process can see those, so they name accounts by key and never by address.
- The app publishes two values in its settings for the tool: `crossbar.accountKeys.v1`, the key of each account id, and `crossbar.seats.v1`, the last state of the apps. Neither holds an email address or a credential.
- An account key is the provider and the first 16 hex digits of the SHA-256 of the account's identity. An account without an identity, such as an API key's, gets a key made of this Mac's id and its own.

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

1. Set the version in `VERSION`.
2. Run `script/build_dmg.sh`. It builds the universal app into `dist/release/`, packs `CrossBar-<version>.dmg`, and writes `appcast.xml` pointing at that release's download.
3. Tag the commit `v<version>`, create a GitHub release for the tag, and attach the `.dmg` and `appcast.xml`. Installed copies read the appcast of the latest release.

A release is not notarized and is signed without the hardened runtime: without a Team ID, library validation would refuse Sparkle.
