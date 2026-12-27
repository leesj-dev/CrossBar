import Foundation
import os
import XCTest
@testable import CrossBarSeats

private func codexAuth(_ account: String, _ email: String, refresh: String, access: String? = nil) -> Data {
    json([
        "auth_mode": "chatgpt",
        "OPENAI_API_KEY": NSNull(),
        "tokens": [
            "id_token": jwt(["email": email, "https://api.openai.com/auth": ["chatgpt_account_id": account]]),
            "access_token": access ?? "access-\(account)", "refresh_token": refresh, "account_id": account
        ]
    ])
}

private let app = "/Applications/ChatGPT.app/Contents"

final class CodexSeatTests: XCTestCase {
    private var home: TestHome!
    private var desktop: FakeApp!
    private var processes: FakeProcesses!
    private var store: MemorySignInStore!

    private let one = codexAuth("acc-1", "one@example.com", refresh: "r1")
    private let two = codexAuth("acc-2", "two@example.com", refresh: "r2")
    private let keyOne = AccountKey(provider: "codex", identity: "acc-1/one@example.com")
    private let keyTwo = AccountKey(provider: "codex", identity: "acc-2/two@example.com")
    private var authURL: URL { home.url.appendingPathComponent(".codex/auth.json") }
    private var auth: Data? { try? Data(contentsOf: authURL) }

    override func setUp() {
        home = TestHome()
        desktop = FakeApp(running: false)
        processes = FakeProcesses()
        store = MemorySignInStore()
    }

    override func tearDown() { home.tearDown() }

    private func seat(store: (any SavedSignInStore)? = nil, check: @escaping SignInCheck = { _, _ in false }) -> CodexSeat {
        CodexSeat(
            folder: home.url.appendingPathComponent(".codex"), desktop: desktop, processes: processes,
            store: store ?? self.store, journal: home.journal, check: check, timing: .test, now: { Date() })
    }

    /// Two is signed in, and one has a copy from when CrossBar took it out.
    private func signInBoth() async throws {
        try store.saveOutgoing(.codex, identity: "acc-1/one@example.com", payload: one, now: Date())
        try write(two, to: authURL)
    }

    func test_changeWritesTheSavedBytesAndReopensTheAppThatRan() async throws {
        try await signInBoth()
        let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        desktop = FakeApp(running: [AppInstance(pid: 7, bundle: bundle)])
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .restartsApp)
        XCTAssertTrue(plan.canChange)

        let state = try await seat().change(to: keyOne)

        XCTAssertEqual(state.current, [keyOne])
        XCTAssertEqual(state.ready, [keyOne, keyTwo])
        XCTAssertEqual(auth, one)
        XCTAssertEqual(desktop.quits, [7])
        XCTAssertEqual(desktop.opened, [bundle])
        let mode = try FileManager.default.attributesOfItem(atPath: authURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func test_tokensRenewedWhileTheAppQuitsAreKept() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let (url, renewed) = (authURL, codexAuth("acc-2", "two@example.com", refresh: "r3"))
        desktop.onQuit { try? renewed.write(to: url) }

        _ = try await seat().change(to: keyOne)

        XCTAssertEqual(store.load(.codex, keyTwo)?.payload, renewed)
    }

    func test_aClosedAppIsNotOpened() async throws {
        try await signInBoth()
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .immediate)
        _ = try await seat().change(to: keyOne)
        XCTAssertEqual(auth, one)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_runningSessionsRefuseThePlanAndTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        processes.set([.fake(10, "/usr/local/bin/codex"), .fake(11, "/usr/local/bin/codex", ["exec", "fix it"])])

        let plan = await seat().plan(keyOne)
        XCTAssertTrue(plan.refusal?.contains("2 Codex sessions") == true, plan.refusal ?? "")
        await assertRefused(try await seat().change(to: keyOne), "2 Codex sessions")
        XCTAssertEqual(auth, two)
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_aSessionThatStartsWhileTheAppQuitsStopsTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let processes = processes!
        desktop.onQuit { processes.set([.fake(10, "/usr/local/bin/codex")]) }

        await assertRefused(try await seat().change(to: keyOne), "Codex session")

        XCTAssertEqual(auth, two)
        XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")
    }

    func test_anAppThatStaysOpenChangesNothing() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        desktop.stayOpen()

        await assertRefused(try await seat().change(to: keyOne), "stayed open")
        XCTAssertEqual(auth, two)
    }

    func test_anAPIKeySignInNamesNobodyAndIsNeverReplaced() async throws {
        try await signInBoth()
        let key = Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8)
        try write(key, to: authURL)

        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
        await assertRefused(try await seat().change(to: keyOne), "API key")
        XCTAssertEqual(auth, key)
    }

    func test_aSignInThatCannotBeSavedIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(try await seat(store: RefusingStore(wrapped: store)).change(to: keyOne), "could not save")
        XCTAssertEqual(auth, two)
    }

    func test_aSignInKeptInTheKeychainIsRefused() async throws {
        try await signInBoth()
        let config = home.url.appendingPathComponent(".codex/config.toml")
        try write(Data("model = \"x\"\ncli_auth_credentials_store = \"keyring\"\n".utf8), to: config)
        await assertRefused(try await seat().change(to: keyOne), "cli_auth_credentials_store")
        XCTAssertEqual(auth, two)

        try write(Data("cli_auth_credentials_store = \"file\"\n".utf8), to: config)
        let plan = await seat().plan(keyOne)
        XCTAssertNil(plan.refusal)
    }

    func test_aFailedWritePutsThePreviousSignInBack() async throws {
        try await signInBoth()
        let folder = authURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }

        let error = await assertRefused(try await seat().change(to: keyOne), "put back")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(auth, two)
    }

    /// The file is replaced in one step, so it is always one whole sign-in.
    func test_aChangeThatWasCutShortLeavesAWholeSignIn() async throws {
        for signedIn in [one, two] {
            try await signInBoth()
            try write(signedIn, to: authURL)
            try home.journal.begin(.codex, from: keyTwo, to: keyOne, now: Date())
            let problems = await home.controller(seat()).capture()
            XCTAssertTrue(problems.isEmpty, "\(problems)")
            XCTAssertEqual(auth, signedIn)
            XCTAssertNil(try home.journal.entry(.codex))
        }

        try write(Data("{".utf8), to: authURL)
        try home.journal.begin(.codex, from: keyTwo, to: keyOne, now: Date())
        let problems = await home.controller(seat()).recover()
        XCTAssertNotNil(problems[.codex])
        XCTAssertNotNil(try home.journal.entry(.codex))
    }

    func test_signedOutCodexIsHiddenUntilThereIsACopy() async throws {
        desktop = FakeApp(running: [], installed: false)
        var state = await seat().inspect()
        XCTAssertEqual(state.presence, .notInstalled)
        try FileManager.default.createDirectory(at: authURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .unused)
        try await signInBoth()
        try FileManager.default.removeItem(at: authURL)
        state = await seat().inspect()
        XCTAssertEqual(state.presence, .inUse)
        XCTAssertEqual(state.ready, [keyOne])
        _ = try await seat().change(to: keyOne)
        XCTAssertEqual(auth, one)
    }

    // MARK: Signing in

    /// `codex login` ends the sign-in it finds in `auth.json` on the server, so there must be none.
    func test_signingInTakesTheSavedSignInOutAndOpensTheAppThatRan() async throws {
        try await signInBoth()
        let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        desktop = FakeApp(running: [AppInstance(pid: 7, bundle: bundle)])
        let (url, journal, two) = (authURL, home.journal, keyTwo)
        desktop.onQuit { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "it is only removed once the app has quit") }
        desktop.onOpen {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let entry = try? journal.entry(.codex)
            XCTAssertEqual(entry?.previous, two)
            XCTAssertNil(entry?.target)
        }

        let step = try await home.controller(seat()).beginSignIn(.codex, keyOne)

        XCTAssertEqual(step, .appOpened)
        XCTAssertNil(auth)
        XCTAssertEqual(store.load(.codex, keyTwo)?.payload, self.two)
        XCTAssertEqual(desktop.quits, [7])
        XCTAssertEqual(desktop.opened, [bundle])
        XCTAssertNil(try home.journal.entry(.codex))

        // The user gives up. CrossBar took the sign-in out itself, so it still works.
        desktop = FakeApp(running: true)
        let controller = home.controller(seat())
        await controller.capture()
        let state = await controller.state(of: .codex)
        XCTAssertEqual(state?.current, [])
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])
        try await controller.change(.codex, to: keyTwo)
        XCTAssertEqual(auth, self.two)
    }

    func test_signingInWithoutTheAppNamesTheCommand() async throws {
        try write(one, to: authURL)
        desktop = FakeApp(installed: false)
        guard case .runCommand(_, let command) = try await seat().beginSignIn(keyTwo) else { return XCTFail("expected a command") }
        XCTAssertEqual(command, "codex login")
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, one)
        XCTAssertNil(auth)
    }

    func test_signingInWhileSignedOutOnlyOpensTheApp() async throws {
        let step = try await seat().beginSignIn(keyTwo)
        XCTAssertEqual(step, .appOpened)
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(desktop.opened, [nil])
    }

    func test_signingInIsRefusedWhileSessionsRun() async throws {
        try write(one, to: authURL)
        desktop = FakeApp(installed: false)
        processes.set([.fake(10, "/usr/local/bin/codex")])

        await assertRefused(try await seat().beginSignIn(keyTwo), "Codex session")
        XCTAssertNil(store.load(.codex, keyOne))
        XCTAssertEqual(auth, one)

        processes.set([])
        guard case .runCommand(let instruction, _) = try await seat().beginSignIn(keyTwo) else { return XCTFail("expected a command") }
        XCTAssertTrue(instruction.contains("Close every Codex session"), instruction)
    }

    func test_aSignInThatCannotBeSavedOrRemovedStays() async throws {
        try write(one, to: authURL)
        desktop = FakeApp(running: true)
        await assertRefused(try await seat(store: RefusingStore(wrapped: store)).beginSignIn(keyTwo), "could not save")
        XCTAssertTrue(desktop.quits.isEmpty)

        let folder = authURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        let error = await assertRefused(try await seat().beginSignIn(keyTwo), "put back")
        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(auth, one)
        XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")
    }

    func test_aSignInThatWasCutShortKeepsTheCopy() async throws {
        try await signInBoth()
        try store.saveOutgoing(.codex, identity: "acc-2/two@example.com", payload: two, now: Date())
        try home.journal.begin(.codex, from: keyTwo, to: nil, now: Date())
        try FileManager.default.removeItem(at: authURL)

        let controller = home.controller(seat())
        let problems = await controller.capture()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        let state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])
    }

    // MARK: Copies that no longer work

    /// Log Out and `codex login` both end the sign-in on the server.
    func test_anAccountTheAppLostWithoutCrossBarIsNoLongerReady() async throws {
        for next in [one, Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8), nil] {
            store = MemorySignInStore()
            try await signInBoth()
            _ = await home.controller(seat()).capture()
            if let next { try write(next, to: authURL) } else { try FileManager.default.removeItem(at: authURL) }

            // CrossBar was closed meanwhile.
            let controller = home.controller(seat())
            for _ in 1...2 {
                let state = await controller.state(of: .codex)
                XCTAssertEqual(state?.ready, [keyOne])
                await controller.capture()
            }
            XCTAssertNotNil(store.load(.codex, keyTwo), "the copy is kept")
            await assertRefused(try await controller.change(.codex, to: keyTwo), "has ended")

            // Signing in to it again makes a new one.
            let renewed = codexAuth("acc-2", "two@example.com", refresh: "r9")
            try write(renewed, to: authURL)
            await controller.capture()
            let state = await controller.state(of: .codex)
            XCTAssertEqual(state?.current, [keyTwo])
            XCTAssertTrue(state?.ready.contains(keyTwo) == true)
            XCTAssertNil(state?.problem)
        }
    }

    func test_crossBarsOwnChangesEndNoAccount() async throws {
        try await signInBoth()
        let controller = home.controller(seat())
        for key in [keyOne, keyTwo, keyOne] {
            await controller.capture()
            try await controller.change(.codex, to: key)
            let state = await controller.state(of: .codex)
            XCTAssertEqual(state?.ready, [keyOne, keyTwo])
        }
        // Lost right after a change, before the next save.
        try FileManager.default.removeItem(at: authURL)
        let state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyTwo])
    }

    /// The account is still the app's own after a change that failed, so losing it later means it was logged out.
    func test_anAccountLostRightAfterAFailedChangeIsNoLongerReady() async throws {
        let folder = authURL.deletingLastPathComponent()
        let (one, two) = (keyOne, keyTwo)
        for signsIn in [false, true] {
            for (name, message) in [("stays open", "stayed open"), ("session starts", "Codex session"), ("put back", "put back")] {
                store = MemorySignInStore()
                processes = FakeProcesses()
                desktop = FakeApp(running: true)
                try await signInBoth()
                let controller = home.controller(seat())
                await controller.capture()
                switch name {
                case "stays open": desktop.stayOpen()
                case "session starts":
                    let processes = processes!
                    desktop.onQuit { processes.set([.fake(10, "/usr/local/bin/codex")]) }
                default: try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
                }

                if signsIn {
                    await assertRefused(try await controller.beginSignIn(.codex, one), message)
                } else {
                    await assertRefused(try await controller.change(.codex, to: one), message)
                }

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                var state = await controller.state(of: .codex)
                XCTAssertEqual(state?.current, [two], name)
                XCTAssertEqual(state?.ready, [one, two], name)
                try FileManager.default.removeItem(at: authURL)
                await controller.capture()
                state = await controller.state(of: .codex)
                XCTAssertEqual(state?.ready, [one], name)
            }
        }
    }

    func test_aChangeThatWasCutShortEndsNoAccount() async throws {
        try await signInBoth()
        _ = await home.controller(seat()).capture()
        // Everything a change does up to the moment the new sign-in is in place.
        try store.saveOutgoing(.codex, identity: "acc-2/two@example.com", payload: two, now: Date())
        try home.journal.begin(.codex, from: keyTwo, to: keyOne, now: Date())
        try write(one, to: authURL)

        let controller = home.controller(seat())
        await controller.capture()
        let state = await controller.state(of: .codex)
        XCTAssertEqual(state?.current, [keyOne])
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])
    }

    func test_aFileThatCannotBeReadEndsNoAccount() async throws {
        try await signInBoth()
        let controller = home.controller(seat())
        await controller.capture()
        let folder = authURL.deletingLastPathComponent()

        try write(Data(), to: authURL)
        var problems = await controller.capture()
        XCTAssertNotNil(problems[.codex])
        var state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])

        try write(two, to: authURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        problems = await controller.capture()
        state = await controller.state(of: .codex)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        XCTAssertNotNil(problems[.codex])
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])

        // Codex moves the sign-in from the file to the Keychain with this setting.
        try write(Data("cli_auth_credentials_store = \"keyring\"\n".utf8), to: folder.appendingPathComponent("config.toml"))
        try FileManager.default.removeItem(at: authURL)
        state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyOne, keyTwo])
    }

    func test_aCopyTheServerRefusesIsMarkedBeforeAnythingQuits() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let asked = OSAllocatedUnfairLock<[String]>(initialState: [])
        let access = jwt(["exp": Date().addingTimeInterval(3_600).timeIntervalSince1970])
        let ended = codexAuth("acc-1", "one@example.com", refresh: "r1", access: access)
        try store.save(.codex, identity: "acc-1/one@example.com", payload: ended, now: Date())
        let seat = seat { token, account in
            asked.withLock { $0 += [token, account ?? ""] }
            return true
        }

        let error = await assertRefused(try await home.controller(seat).change(.codex, to: keyOne), "has ended")

        XCTAssertEqual(asked.withLock { $0 }, [access, "acc-1"])
        XCTAssertFalse(error?.message.contains(access) == true)
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(auth, two)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, ended, "the copy is kept")
        // CrossBar is opened again, and nothing asks twice.
        var state = await home.controller(seat).state(of: .codex)
        XCTAssertEqual(state?.ready, [keyTwo])
        let plan = await home.controller(seat).plan(.codex, to: keyOne)
        XCTAssertTrue(plan.refusal?.contains("has ended") == true, plan.refusal ?? "")
        await assertRefused(try await home.controller(seat).change(.codex, to: keyOne), "has ended")
        XCTAssertEqual(asked.withLock { $0.count }, 2)

        // The same sign-in back in the app has still ended, and doesn't keep the user from leaving it.
        try write(ended, to: authURL)
        await home.controller(seat).capture()
        state = await home.controller(seat).state(of: .codex)
        XCTAssertEqual(state?.current, [keyOne])
        XCTAssertFalse(state?.ready.contains(keyOne) == true)
        XCTAssertTrue(state?.problem?.contains("has ended") == true, state?.problem ?? "")
        await assertRefused(try await home.controller(seat).change(.codex, to: keyOne), "has ended")

        // A new sign-in to the account is a new copy.
        try write(codexAuth("acc-1", "one@example.com", refresh: "r8"), to: authURL)
        await home.controller(seat).capture()
        state = await home.controller(seat).state(of: .codex)
        XCTAssertEqual(state?.ready.contains(keyOne), true)
        XCTAssertNil(state?.problem)
    }

    func test_anEndedCurrentAccountCanBeLeft() async throws {
        try await signInBoth()
        try await seat().capture()
        let copy = try XCTUnwrap(store.load(.codex, keyTwo))
        store.write(copy, .codex, marks: SavedMarks(session: SeatApp.codex.session(in: two), isRefused: true))
        let controller = home.controller(seat())
        var state = await controller.state(of: .codex)
        XCTAssertTrue(state?.problem?.contains("has ended") == true)

        try await controller.change(.codex, to: keyOne)

        XCTAssertEqual(auth, one)
        state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyOne], "saving it on the way out doesn't make it work again")
        XCTAssertNil(state?.problem)
    }

    func test_noClearAnswerDoesNotBlockTheChange() async throws {
        let soon = Date().addingTimeInterval(3_600).timeIntervalSince1970
        let answers: [(String, Any?, SignInCheck)] = [
            ("works", soon, { _, _ in false }),
            ("expired", Date().timeIntervalSince1970 - 5, { _, _ in XCTFail("an expired token proves nothing"); return true }),
            ("no date", nil, { _, _ in XCTFail("it may have expired"); return true }),
            // It doesn't even notice being cancelled.
            ("slow", soon, { _, _ in
                await withCheckedContinuation { done in
                    DispatchQueue.global().asyncAfter(deadline: .now() + 3) { done.resume() }
                }
                return true
            })
        ]
        for (name, expiry, check) in answers {
            store = MemorySignInStore()
            try await signInBoth()
            let access = jwt(expiry.map { ["exp": $0] } ?? [:])
            let saved = codexAuth("acc-1", "one@example.com", refresh: "r1", access: access)
            try store.save(.codex, identity: "acc-1/one@example.com", payload: saved, now: Date())
            let start = ContinuousClock.now
            _ = try await seat(check: check).change(to: keyOne)
            XCTAssertEqual(auth, saved, name)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), name)
        }
    }

    func test_aRefreshTokenSavedForAnotherAccountIsNotSavedAgain() async throws {
        try await signInBoth()
        try write(codexAuth("acc-2", "two@example.com", refresh: "r1"), to: authURL)

        await assertRefused(try await seat().capture(), "another account")
        XCTAssertNil(store.load(.codex, keyTwo))
    }
}

final class CodexProcessesTests: XCTestCase {
    private func use(_ arguments: String...) -> CodexProcesses.Use { CodexProcesses.use(["codex"] + arguments) }

    func test_theCommandDecidesWhatCounts() {
        XCTAssertEqual(use(), .session)
        XCTAssertEqual(use("resume", "--last"), .session)
        XCTAssertEqual(use("fix the build"), .session)
        XCTAssertEqual(use("--", "exec-server"), .session)
        XCTAssertEqual(use("mcp-server"), .session, "an unknown command may use the sign-in")
        XCTAssertEqual(use("exec", "fix"), .task)
        XCTAssertEqual(use("-m", "gpt-5.5", "--search", "e", "fix"), .task)
        XCTAssertEqual(use("-c", "features.code_mode_host=true", "app-server"), .server)
        XCTAssertEqual(use("--config=a=b", "app-server"), .server)
        XCTAssertEqual(use("-c", "a=b", "exec-server"), .none)
        XCTAssertEqual(use("--version"), .none)
    }

    func test_theDesktopAppsChildrenAreLeftOutAndOthersAreNot() {
        let inApp = "\(app)/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        let found = CodexProcesses([
            .fake(1, "/sbin/launchd", parent: 0),
            .fake(100, "\(app)/MacOS/ChatGPT"),
            .fake(101, "\(app)/Frameworks/Codex Framework.framework/Helpers/Codex (Service)", parent: 100),
            .fake(102, inApp, ["-c", "features.code_mode_host=true", "app-server"], parent: 101),
            .fake(103, inApp, ["-c", "a=b", "exec-server"], parent: 100),
            .fake(104, "\(app)/Resources/codex-cli/bin/codex-code-mode-host", parent: 102),
            // The same file, started in a terminal.
            .fake(110, "/bin/zsh"),
            .fake(111, inApp, parent: 110),
            // Homebrew's link, a background task, and an editor.
            .fake(112, "/opt/homebrew/Caskroom/codex/1/codex-aarch64-apple-darwin", ["exec", "x"]),
            .fake(113, "/Users/example/.vscode/extensions/openai.chatgpt-1/bin/codex", ["app-server"]),
            .fake(114, "/usr/bin/vim", ["/Codex/codex.md"])
        ])
        XCTAssertEqual(found.sessions, 1)
        XCTAssertEqual(found.tasks, 1)
        XCTAssertEqual(found.servers, 1)
    }

    func test_aServerTheAppLeftBehindCounts() {
        let found = CodexProcesses([.fake(102, "\(app)/Resources/codex", ["app-server"], parent: 1)])
        XCTAssertEqual(found.servers, 1)
        XCTAssertTrue(found.refusal?.contains("editor") == true)
    }

    func test_argumentsThatCannotBeReadCount() {
        var hidden = RunningProcess.fake(9, "/usr/local/bin/codex")
        hidden.arguments = nil
        XCTAssertEqual(CodexProcesses([hidden]).sessions, 1)
    }

    func test_argumentsAreReadWithoutTheEnvironment() {
        func bytes(_ count: UInt8, _ parts: [String]) -> ArraySlice<UInt8> {
            var bytes: [UInt8] = [count, 0, 0, 0]
            bytes += Array("/a b/codex".utf8)
            bytes += [0, 0, 0]
            for part in parts { bytes += Array(part.utf8) + [0] }
            return bytes[...]
        }
        XCTAssertEqual(LiveProcessList.parse(bytes(3, ["codex", "", "exec", "TOKEN=secret"])), ["codex", "", "exec"])
        XCTAssertNil(LiveProcessList.parse(bytes(5, ["codex"])))
    }
}
