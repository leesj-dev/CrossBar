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
Sources/CrossBarCLI/       The `crossbar` command line tool
engine/                    Rust usage engine (`crossbar-engine`) built on tokscale-core
script/                    Build, test, signing and release scripts
```

## Build and run

```sh
script/build_and_run.sh
```

This builds CrossBar, stages a signed development app at `dist/CrossBar.app` and launches it.

- The development build uses its own bundle identifier (`io.github.leesj-dev.crossbar.dev`), so it never touches an installed copy's settings or Keychain items.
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
