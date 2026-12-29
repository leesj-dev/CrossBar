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

    func test_authLinkIsKept() async throws {
        try await signInBoth()
        let target = home.url.appendingPathComponent("auth")
        try FileManager.default.moveItem(at: authURL, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(at: authURL, withDestinationURL: target)
        _ = try await seat().change(to: keyOne, ending: .none)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: authURL.path), target.path)
        XCTAssertEqual(try Data(contentsOf: target), one)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o600)
    }

    func test_restoreNeverRemovesADirectory() async throws {
        try store.saveOutgoing(.codex, identity: "acc-1/one@example.com", payload: one, now: Date())
        var adapter = seat()
        adapter.replaceAuth = { data, url, check in
            try write(Data([42]), to: url.appendingPathComponent("keep"))
            try replaceAppFile(data, at: url, mode: 0o600, beforeRename: check)
        }
        let failure = await assertRefused(try await adapter.change(to: keyOne, ending: .none))
        XCTAssertEqual(failure?.leftChanged, true)
        XCTAssertEqual(try Data(contentsOf: authURL.appendingPathComponent("keep")), Data([42]))
    }

    func test_restoreLeavesAnotherSignInBehindNewLink() async throws {
        try await signInBoth()
        let other = codexAuth("acc-3", "three@example.com", refresh: "r3")
        let destination = home.url.appendingPathComponent("other")
        try write(other, to: destination)
        var adapter = seat()
        let target = one
        adapter.replaceAuth = { data, url, check in
            if data == target {
                try FileManager.default.removeItem(at: url)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: destination)
                throw CocoaError(.fileWriteUnknown)
            }
            try replaceAppFile(data, at: url, mode: 0o600, beforeRename: check)
        }
        let failure = await assertRefused(try await adapter.change(to: keyOne, ending: .none))
        XCTAssertEqual(failure?.leftChanged, false)
        XCTAssertEqual(auth, other)
    }

    func test_restoreChecksDiskAfterRenameError() async throws {
        try await signInBoth()
        var adapter = seat()
        adapter.replaceAuth = { data, url, check in
            try replaceAppFile(data, at: url, mode: 0o600, beforeRename: check)
            throw CocoaError(.fileWriteUnknown)
        }
        let failure = await assertRefused(try await adapter.change(to: keyOne, ending: .none))
        XCTAssertEqual(failure?.leftChanged, false)
        XCTAssertEqual(auth, two)
    }

    func test_restoreUnlinksOnlyTheSignInJustWritten() async throws {
        try store.saveOutgoing(.codex, identity: "acc-1/one@example.com", payload: one, now: Date())
        var adapter = seat()
        adapter.replaceAuth = { data, url, check in
            try replaceAppFile(data, at: url, mode: 0o600, beforeRename: check)
            throw CocoaError(.fileWriteUnknown)
        }
        let failure = await assertRefused(try await home.controller(adapter).change(.codex, to: keyOne, ending: .none))
        XCTAssertEqual(failure?.leftChanged, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authURL.path))
        XCTAssertNil(try home.journal.entry(.codex))
    }

    func test_adoptChecksAgainAfterSavingOutgoing() async throws {
        try await signInBoth()
        let app = try XCTUnwrap(desktop)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let adapter = CodexSeat(folder: authURL.deletingLastPathComponent(), desktop: app, processes: processes,
                                store: store, journal: home.journal, check: { _, _ in false }, timing: .test, now: {
                                    if calls.withLock({ $0 += 1; return $0 }) == 2 { app.startCopy() }
                                    return Date()
                                })
        await assertRefused(try await adapter.adopt(newSignIn(one), mayQuit: false), "opened")
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(auth, two)
    }

    func test_noPermissionToQuitCodex() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        do {
            _ = try await seat().change(to: keyOne, ending: .none)
            XCTFail("Unexpected change")
        } catch let error as SessionsRunning {
            XCTAssertEqual(error.plan.runningSessions, 0)
            XCTAssertTrue(error.localizedDescription.contains("opened"))
        }
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(auth, two)
    }

    func test_failedRestoreLeavesCodexClosed() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let url = authURL
        let app = try XCTUnwrap(desktop)
        let adapter = CodexSeat(folder: url.deletingLastPathComponent(), desktop: app, processes: processes,
                                store: store, journal: home.journal, check: { _, _ in false }, timing: .test, now: {
                                    if !app.quits.isEmpty {
                                        try? FileManager.default.removeItem(at: url)
                                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
                                    }
                                    return Date()
                                })
        let failure = await assertRefused(try await adapter.change(to: keyOne, ending: .upTo(0)))
        XCTAssertEqual(failure?.leftChanged, true)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_changeWritesTheSavedBytesAndReopensTheAppThatRan() async throws {
        try await signInBoth()
        let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        desktop = FakeApp(running: [AppInstance(pid: 7, bundle: bundle)])
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .restartsApp)
        XCTAssertTrue(plan.canChange)

        let state = try await seat().change(to: keyOne, ending: .upTo(0))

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

        _ = try await seat().change(to: keyOne, ending: .upTo(0))

        XCTAssertEqual(store.load(.codex, keyTwo)?.payload, renewed)
    }

    func test_aClosedAppIsNotOpened() async throws {
        try await signInBoth()
        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.effect, .immediate)
        _ = try await seat().change(to: keyOne, ending: .none)
        XCTAssertEqual(auth, one)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_runningSessionsRefuseThePlanAndTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        processes.set([.fake(10, "/usr/local/bin/codex"), .fake(11, "/usr/local/bin/codex", ["exec", "fix it"])])

        let plan = await seat().plan(keyOne)
        XCTAssertEqual(plan.refusal, "2 Codex sessions are running. Close them, then try again.")
        await assertRefused(try await seat().change(to: keyOne, ending: .upTo(0)), "2 Codex sessions")
        XCTAssertEqual(auth, two)
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_aSessionThatStartsWhileTheAppQuitsStopsTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let processes = processes!
        desktop.onQuit { processes.set([.fake(10, "/usr/local/bin/codex")]) }

        await assertRefused(try await seat().change(to: keyOne, ending: .upTo(0)), "A Codex session is running. Close it, then try again.")

        XCTAssertEqual(auth, two)
        XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")
    }

    func test_anAppThatStaysOpenChangesNothing() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        desktop.stayOpen()

        await assertRefused(try await seat().change(to: keyOne, ending: .upTo(0)), "couldn't quit")
        XCTAssertEqual(auth, two)
    }

    func test_anAPIKeySignInNamesNobodyAndIsNeverReplaced() async throws {
        try await signInBoth()
        let key = Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8)
        try write(key, to: authURL)

        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
        await assertRefused(try await seat().change(to: keyOne, ending: .none), "API key")
        XCTAssertEqual(auth, key)
    }

    func test_aSignInThatCannotBeSavedIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(try await seat(store: RefusingStore(wrapped: store)).change(to: keyOne, ending: .none), "couldn't be saved")
        XCTAssertEqual(auth, two)
    }

    func test_aSignInKeptInTheKeychainIsRefused() async throws {
        try await signInBoth()
        let config = home.url.appendingPathComponent(".codex/config.toml")
        try write(Data("model = \"x\"\ncli_auth_credentials_store = \"keyring\"\n".utf8), to: config)
        await assertRefused(try await seat().change(to: keyOne, ending: .none), "cli_auth_credentials_store")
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

        let error = await assertRefused(try await seat().change(to: keyOne, ending: .none))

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
        _ = try await seat().change(to: keyOne, ending: .none)
        XCTAssertEqual(auth, one)
    }

    // MARK: Signing in

    private func newSignIn(_ payload: Data) throws -> NewSignIn {
        let auth = try CodexAuth.parse(payload)
        return NewSignIn(app: .codex, identity: try XCTUnwrap(auth.identity), payload: payload, email: auth.email)
    }

    private func assertMarks(
        _ key: AccountKey, wasCurrent: Bool?, isRefused: Bool?, file: StaticString = #filePath, line: UInt = #line
    ) {
        let marks = store.notes(.codex)[key]?.marks
        XCTAssertEqual(marks?.wasCurrent, wasCurrent, "wasCurrent", file: file, line: line)
        XCTAssertEqual(marks?.isRefused, isRefused, "isRefused", file: file, line: line)
    }

    /// Saves a copy the server is known to have refused.
    private func saveRefused(_ payload: Data, wasCurrent: Bool? = nil) throws {
        let copy = SavedSignIn(identity: try newSignIn(payload).identity, savedAt: Date(), payload: payload)
        store.write(copy, .codex, marks: SavedMarks(session: SeatApp.codex.session(in: payload), wasCurrent: wasCurrent, isRefused: true))
    }

    func test_preparingChangesNothingAndSavesTheCurrentSignIn() async throws {
        try write(one, to: authURL)
        desktop = FakeApp(running: true)
        try await seat().prepareSignIn(keyTwo)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, one)
        assertMarks(keyOne, wasCurrent: true, isRefused: nil)
        XCTAssertEqual(auth, one)
        XCTAssertTrue(desktop.quits.isEmpty)

        await assertRefused(try await seat(store: RefusingStore(wrapped: MemorySignInStore())).prepareSignIn(keyTwo), "couldn't be saved")
        try write(Data(#"{"OPENAI_API_KEY":"sk-test"}"#.utf8), to: authURL)
        await assertRefused(try await seat().prepareSignIn(keyTwo), "API key")
        try write(one, to: authURL)
        processes.set([.fake(10, "/usr/local/bin/codex")])
        await assertRefused(try await seat().prepareSignIn(keyTwo), "Codex session")
    }

    func test_aNewSignInIsPutInPlaceLikeAChange() async throws {
        try await signInBoth()
        try saveRefused(one)
        let bundle = URL(fileURLWithPath: "/Applications/ChatGPT.app")
        desktop = FakeApp(running: [AppInstance(pid: 7, bundle: bundle)])
        let (url, journal, first, second, before) = (authURL, home.journal, keyOne, keyTwo, two)
        desktop.onQuit { XCTAssertEqual(try? Data(contentsOf: url), before, "it is only replaced once the app has quit") }
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        desktop.onOpen {
            XCTAssertEqual(try? Data(contentsOf: url), renewed)
            let entry = try? journal.entry(.codex)
            XCTAssertEqual(entry?.previous, second)
            XCTAssertEqual(entry?.target, first)
        }

        let controller = home.controller(seat())
        let state = try await controller.adopt(newSignIn(renewed), mayQuit: true)

        XCTAssertEqual(state.current, [keyOne])
        XCTAssertEqual(state.ready, [keyOne, keyTwo])
        XCTAssertNil(state.ended)
        XCTAssertEqual(desktop.quits, [7])
        XCTAssertEqual(desktop.opened, [bundle])
        XCTAssertEqual(store.load(.codex, keyTwo)?.payload, two)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, renewed)
        assertMarks(keyOne, wasCurrent: true, isRefused: nil)
        assertMarks(keyTwo, wasCurrent: nil, isRefused: nil)
        XCTAssertNil(try home.journal.entry(.codex))
    }

    /// `change` has nothing to do for the account in use, and a save would put the old sign-in over the new one.
    func test_aNewSignInOfTheAccountInUseReplacesTheOldOne() async throws {
        try write(one, to: authURL)
        try saveRefused(one, wasCurrent: true)
        desktop = FakeApp(running: true)
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        let controller = home.controller(seat())
        var state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ended, [keyOne])

        try await controller.prepare(keyOne, .codex)
        try await controller.adopt(newSignIn(renewed), mayQuit: true)
        await controller.capture()

        XCTAssertEqual(auth, renewed)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, renewed)
        assertMarks(keyOne, wasCurrent: true, isRefused: nil)
        state = await controller.state(of: .codex)
        XCTAssertEqual(state?.ready, [keyOne])
        XCTAssertNil(state?.problem)
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_aNewSignInThatHasToWaitIsKeptForAnotherAccount() async throws {
        try await signInBoth()
        try saveRefused(one, wasCurrent: true)
        processes.set([.fake(10, "/usr/local/bin/codex")])
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        let controller = home.controller(seat())

        let error = await assertRefused(try await controller.adopt(newSignIn(renewed), mayQuit: true), "Codex session")

        XCTAssertEqual(error?.message, "A Codex session is running. Close it, then try again. Your sign-in was saved, so you can choose this account later.")
        XCTAssertEqual(auth, two)
        assertMarks(keyOne, wasCurrent: nil, isRefused: nil)
        processes.set([])
        try await controller.change(.codex, to: keyOne, ending: .none)
        XCTAssertEqual(auth, renewed)
    }

    func test_aNewSignInOfTheAccountInUseThatHasToWaitIsDropped() async throws {
        try write(one, to: authURL)
        try saveRefused(one, wasCurrent: true)
        processes.set([.fake(10, "/usr/local/bin/codex")])
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        let controller = home.controller(seat())
        await assertRefused(try await controller.adopt(newSignIn(renewed), mayQuit: true), "A Codex session is running. Close it, then try again.")
        await controller.capture()
        XCTAssertEqual(auth, one)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, one)
        assertMarks(keyOne, wasCurrent: true, isRefused: true)
    }

    /// Nobody agreed to it, because the app was closed when the sign-in began.
    func test_anAppOpenedMeanwhileIsNotQuit() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        await assertRefused(
            try await seat().adopt(newSignIn(renewed), mayQuit: false),
            "Codex is open. Quit it, then try again. Your sign-in was saved, so you can choose this account later.")
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(auth, two)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, renewed)
        desktop = FakeApp(running: false)
        _ = try await seat().adopt(newSignIn(renewed), mayQuit: false)
        XCTAssertEqual(auth, renewed)
    }

    func test_aNewSignInThatCannotBeWrittenPutsTheOldOneBack() async throws {
        let folder = authURL.deletingLastPathComponent()
        let renewed = codexAuth("acc-1", "one@example.com", refresh: "r9")
        for current in [one, two] {
            store = MemorySignInStore()
            try write(current, to: authURL)
            desktop = FakeApp(running: true)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
            let error = await assertRefused(try await seat().adopt(newSignIn(renewed), mayQuit: true), "")
            XCTAssertEqual(error?.message.hasSuffix("choose this account later."), current == two)
            XCTAssertEqual(error?.leftChanged, false)
            XCTAssertEqual(auth, current)
            XCTAssertEqual(store.load(.codex, keyOne)?.payload, current == one ? one : renewed)
            assertMarks(current == one ? keyOne : keyTwo, wasCurrent: true, isRefused: nil)
            XCTAssertEqual(desktop.opened.count, 1, "the app is opened again as it was")
        }
    }

    func test_signingInWhileSignedOutNeedsNothingElse() async throws {
        try await seat().prepareSignIn(keyOne)
        let state = try await seat().adopt(newSignIn(one), mayQuit: false)
        XCTAssertEqual(state.current, [keyOne])
        XCTAssertEqual(auth, one)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_theAddressComesFromTheSignInOrItsCopy() async throws {
        try await signInBoth()
        let found = await (seat().address(of: keyTwo), seat().address(of: keyOne), seat().address(of: AccountKey(provider: "codex", identity: "x")))
        XCTAssertEqual(found.0, "two@example.com")
        XCTAssertEqual(found.1, "one@example.com")
        XCTAssertNil(found.2)
    }

    /// `codex login` waits for the browser with a folder of its own, and it must not hold up a change.
    func test_crossBarsOwnBrowserSignInIsNoSession() async throws {
        try await signInBoth()
        processes.set([
            .fake(10, "/x/codex", ["login"], parent: getpid()), .fake(11, "/bin/sh", parent: getpid()), .fake(12, "/y/codex", ["login"], parent: 11)
        ])
        let plan = await seat().plan(keyOne)
        XCTAssertNil(plan.refusal)
        processes.set([.fake(10, "/x/codex", ["login"])])
        let other = await seat().plan(keyOne)
        XCTAssertNotNil(other.refusal, "somebody else's still counts")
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
            await assertRefused(try await controller.change(.codex, to: keyTwo, ending: .none), "signed out")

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
            try await controller.change(.codex, to: key, ending: .none)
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
            for (name, message) in [("stays open", "couldn't quit"), ("session starts", "Codex session"), ("put back", "")] {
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
                    await assertRefused(try await controller.adopt(newSignIn(codexAuth("acc-1", "one@example.com", refresh: "r9")), mayQuit: true), message)
                } else {
                    await assertRefused(try await controller.change(.codex, to: one, ending: .upTo(0)), message)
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

        let error = await assertRefused(try await home.controller(seat).change(.codex, to: keyOne, ending: .upTo(0)), "signed out")

        XCTAssertEqual(asked.withLock { $0 }, [access, "acc-1"])
        XCTAssertFalse(error?.message.contains(access) == true)
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(auth, two)
        XCTAssertEqual(store.load(.codex, keyOne)?.payload, ended, "the copy is kept")
        // CrossBar is opened again, and nothing asks twice.
        var state = await home.controller(seat).state(of: .codex)
        XCTAssertEqual(state?.ready, [keyTwo])
        let plan = await home.controller(seat).plan(.codex, to: keyOne)
        XCTAssertEqual(plan.refusal, "You've been signed out of this account. Sign in again.")
        await assertRefused(try await home.controller(seat).change(.codex, to: keyOne, ending: .upTo(0)), "signed out")
        XCTAssertEqual(asked.withLock { $0.count }, 2)

        // The same sign-in back in the app has still ended, and doesn't keep the user from leaving it.
        try write(ended, to: authURL)
        await home.controller(seat).capture()
        state = await home.controller(seat).state(of: .codex)
        XCTAssertEqual(state?.current, [keyOne])
        XCTAssertFalse(state?.ready.contains(keyOne) == true)
        XCTAssertTrue(state?.problem?.contains("signed out") == true, state?.problem ?? "")
        await assertRefused(try await home.controller(seat).change(.codex, to: keyOne, ending: .upTo(0)), "signed out")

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
        XCTAssertTrue(state?.problem?.contains("signed out") == true)

        try await controller.change(.codex, to: keyOne, ending: .none)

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
            _ = try await seat(check: check).change(to: keyOne, ending: .none)
            XCTAssertEqual(auth, saved, name)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), name)
        }
    }

    func test_aRefreshTokenSavedForAnotherAccountIsNotSavedAgain() async throws {
        try await signInBoth()
        try write(codexAuth("acc-2", "two@example.com", refresh: "r1"), to: authURL)

        await assertRefused(try await seat().capture(), "a different account")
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
        XCTAssertEqual(found.refusal, "An editor or another app is using Codex. Quit it, then try again.")
        let task = CodexProcesses([.fake(9, "/usr/local/bin/codex", ["exec", "fix it"])])
        XCTAssertEqual(task.refusal, "A codex exec or review is running. Wait for it to finish, then try again.")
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
