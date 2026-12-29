import Foundation
import XCTest
@testable import CrossBarSeats

private let appBundle = URL(fileURLWithPath: "/Applications/Antigravity.app")

/// A Keychain value in the shape Antigravity writes. `named` leaves the address out, as it can.
private func login(_ email: String, refresh: String, access: String = "x", named: Bool = true) -> Data {
    var root: [String: Any] = [
        "token": ["access_token": access, "refresh_token": refresh, "token_type": "Bearer", "expiry": "2026-12-27T05:00:00Z"],
        "auth_method": "consumer"
    ]
    if named { root["id_token_email"] = email }
    return Data("go-keyring-base64:\(json(root).base64EncodedString())".utf8)
}

final class AntigravitySeatTests: XCTestCase {
    private var home: TestHome!
    private var item: MemoryLoginItem!
    private var desktop: FakeApp!
    private var processes: FakeProcesses!
    private var store: MemorySignInStore!

    private let keyA = AccountKey(provider: "antigravity", identity: "a@example.com")
    private let keyB = AccountKey(provider: "antigravity", identity: "b@example.com")
    private let valueA = login("a@example.com", refresh: "ra")
    private let valueB = login("b@example.com", refresh: "rb")
    private var paths: AntigravitySeat.Paths { .init(home: home.url) }

    override func setUp() {
        home = TestHome()
        item = MemoryLoginItem()
        desktop = FakeApp(running: false)
        processes = FakeProcesses()
        store = MemorySignInStore()
        try! write(Data(), to: paths.gemini.appendingPathComponent("antigravity-unified-session"))
    }

    override func tearDown() { home.tearDown() }

    private func seat(item: (any LoginItem)? = nil, store: (any SavedSignInStore)? = nil) -> AntigravitySeat {
        AntigravitySeat(
            paths: paths, item: item ?? self.item, desktop: desktop, processes: processes, store: store ?? self.store,
            journal: home.journal, timing: .test, now: { Date() })
    }

    func testTheFlagFileSaysWhichItemHoldsTheSignIn() async throws {
        let unified = MemoryLoginItem(), plain = MemoryLoginItem()
        unified.set(valueA, at: Date().addingTimeInterval(-60))
        plain.set(valueB, at: Date().addingTimeInterval(-60))
        let item = AntigravityItem(flag: paths.unifiedFlag, unified: unified, plain: plain)

        let withFlag = await seat(item: item).inspect()
        XCTAssertEqual(withFlag.current, [keyA])

        try FileManager.default.removeItem(at: paths.unifiedFlag)
        let withoutFlag = await seat(item: item).inspect()
        XCTAssertEqual(withoutFlag.current, [keyB])
        XCTAssertNil(withoutFlag.problem)

        try item.delete()
        XCTAssertNil(try plain.read())
        XCTAssertEqual(try unified.read(), valueA)
    }

    /// The item as a sign-in some time ago left it, so what the test writes now is newer.
    private func signIn(_ value: Data, secondsAgo: Double = 60) {
        item.set(value, at: Date().addingTimeInterval(-secondsAgo))
    }

    /// A has a copy and B is signed in.
    private func signInBoth() async throws {
        signIn(valueA)
        try await seat().capture()
        signIn(valueB)
    }

    private func writeScope(_ tag: String, secondsAgo: Double = 0) throws {
        try write(Data(tag.utf8), to: paths.scope)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-secondsAgo)], ofItemAtPath: paths.scope.path)
    }

    /// agy's log with one account line written `secondsAgo`.
    private func writeLog(_ email: String, secondsAgo: Double, started: Double = 300) throws {
        func text(_ secondsAgo: Double, _ format: String) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = format
            return formatter.string(from: Date().addingTimeInterval(-secondsAgo))
        }
        let line = "I\(text(secondsAgo, "MMdd HH:mm:ss")).123456 1 auth.go:1] applyAuthResult: email=\(email), authMethod=consumer, quotaProject=\n"
        try write(Data(line.utf8), to: paths.logs.appendingPathComponent("cli-\(text(started, "yyyyMMdd_HHmmss")).log"))
    }

    // MARK: Whose sign-in it is

    func test_noPermissionToQuitAntigravity() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        do {
            try await seat().beginSignIn(keyA, ending: .none)
            XCTFail("Unexpected sign-in")
        } catch let error as SessionsRunning {
            XCTAssertEqual(error.plan.account, keyA)
        }
        XCTAssertTrue(desktop.quits.isEmpty)
        XCTAssertEqual(try item.read(), valueB)
    }

    func test_undoPartialQuitDoesNotReopen() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let (item, desktop) = (item!, desktop!)
        desktop.onOpen {
            try? item.delete()
            desktop.startCopy()
            desktop.onQuit { desktop.stayOpen() }
        }
        let failure = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)))
        XCTAssertEqual(failure?.leftChanged, true)
        XCTAssertEqual(desktop.quits, [500, 601, 999])
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_undoServerTimeoutDoesNotReopen() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let (item, processes) = (item!, processes!)
        desktop.onOpen {
            try? item.delete()
            processes.makeUnreadable()
        }
        let failure = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)))
        XCTAssertEqual(failure?.leftChanged, true)
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_failedRestoreAfterOpeningLeavesAntigravityClosed() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()
        signIn(valueB)
        try writeScope("ubbbb", secondsAgo: 120)
        desktop = FakeApp(running: true)
        let scope = paths.scope
        desktop.onOpen { try? write(Data("ubbbb".utf8), to: scope) }
        let failure = await assertRefused(try await seat(item: FaultyItem(item, [nil, .refuses])).change(to: keyA, ending: .upTo(0)))
        XCTAssertEqual(failure?.leftChanged, true)
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_aValueThatNamesItsAccountIsKnown() async throws {
        signIn(valueA)
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(state.ready, [keyA])
        XCTAssertNil(state.problem)
    }

    func test_theIDTokenNamesTheAccountToo() {
        let value = json(["token": ["refresh_token": "r"], "id_token": jwt(["email": "A@Example.com"])])
        XCTAssertEqual(AntigravityLogin(value)?.email, "a@example.com")
        let both = json(["token": ["refresh_token": "r"], "id_token": jwt(["email": "a@example.com"]), "id_token_email": "b@example.com"])
        XCTAssertNil(AntigravityLogin(both), "two names would leave a guess")
        XCTAssertNil(AntigravityLogin(Data("unknown".utf8)))
    }

    func test_aValueWithoutANameIsNeverSavedOrReplaced() async throws {
        try await signInBoth()
        let unnamed = login("c@example.com", refresh: "rc", named: false)
        signIn(unnamed)

        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertTrue(state.problem?.contains("Antigravity's account couldn't be determined") == true)
        await assertRefused(try await seat().capture(), "Antigravity's account couldn't be determined")
        XCTAssertEqual(Set(store.notes(.antigravity).keys), [keyA])
        await assertRefused(try await seat().change(to: keyA, ending: .none), "Antigravity's account couldn't be determined")
        await assertRefused(try await seat().beginSignIn(keyA, ending: .none), "Antigravity's account couldn't be determined")
        XCTAssertEqual(try item.read(), unnamed)
        XCTAssertTrue(desktop.quits.isEmpty)
    }

    func test_agysLogNamesTheAccountOnlyWhenItIsNewerThanTheItem() async throws {
        signIn(login("a@example.com", refresh: "ra", named: false))
        try writeLog("a@example.com", secondsAgo: 90)
        var state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty, "the line speaks of an earlier sign-in")

        try writeLog("A@example.com", secondsAgo: 10)
        state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])

        try writeLog("b@example.com", secondsAgo: 5, started: 200)
        state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty, "two accounts since the item was written")
    }

    func test_aRenewedTokenKeepsTheAccount() async throws {
        signIn(login("a@example.com", refresh: "ra", access: "1", named: false))
        try writeLog("a@example.com", secondsAgo: 10)
        try await seat().capture()

        // Renewed: other bytes, and the log line is now older than the item.
        let renewed = login("a@example.com", refresh: "ra", access: "2", named: false)
        signIn(renewed, secondsAgo: 0)
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
        try await seat().capture()
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, renewed)
        XCTAssertEqual(store.load(.antigravity, keyA)?.identity, "a@example.com")
    }

    func test_theAppsTagRecognizesAnAccountThatSignedInAgain() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()

        signIn(login("a@example.com", refresh: "new", named: false))
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])

        signIn(login("a@example.com", refresh: "new", named: false), secondsAgo: 0)
        try writeScope("uaaaa", secondsAgo: 30)
        let stale = await seat().inspect()
        XCTAssertTrue(stale.current.isEmpty, "a tag from before the item was written says nothing about it")
    }

    func test_sourcesThatDisagreeNameNobody() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()

        // agy, still running for A, names A after another account signed in. The app's tag isn't A's.
        signIn(login("b@example.com", refresh: "rb", named: false))
        try writeScope("ubbbb")
        try writeLog("a@example.com", secondsAgo: 10)
        let state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty)
        XCTAssertNotNil(state.problem)
        await assertRefused(try await seat().capture(), "Antigravity's account couldn't be determined")
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, valueA)
        XCTAssertEqual(store.notes(.antigravity)[keyA]?.marks.scope, "uaaaa")
    }

    func test_theValuesOwnNameOutweighsTheAppsTagButNotAnotherName() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()

        // A signed in again, and the app wrote A's tag.
        signIn(login("a@example.com", refresh: "new"))
        var state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])

        // An update makes the tag another way.
        try writeScope("u2222")
        state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
        XCTAssertNil(state.problem)
        try await seat().capture()
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, login("a@example.com", refresh: "new"))
        XCTAssertEqual(store.notes(.antigravity)[keyA]?.marks.scope, "u2222")

        try FileManager.default.removeItem(at: paths.scope)
        try writeLog("b@example.com", secondsAgo: 10)
        state = await seat().inspect()
        XCTAssertTrue(state.current.isEmpty, "agy says another account")
    }

    /// The desktop app is still open with A when agy signs in to B, and writes A's tag.
    func test_theTagOfAnAppThatIsStillOpenBlocksNeitherAccount() async throws {
        signIn(valueA)
        try await seat().capture()
        signIn(valueB)
        try writeScope("uaaaa")
        try await seat().capture()
        XCTAssertEqual(store.load(.antigravity, keyB)?.payload, valueB)

        // A signs in again, and its tag is the one B's copy was given.
        let again = login("a@example.com", refresh: "new")
        signIn(again)
        let state = await seat().inspect()
        XCTAssertEqual(state.current, [keyA])
        try await seat().capture()
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, again)
        XCTAssertEqual(store.load(.antigravity, keyB)?.payload, valueB)
        XCTAssertNil(store.notes(.antigravity)[keyA]?.marks.scope, "a tag two copies share would name neither")

        // Once the app has loaded B, both have their own.
        signIn(valueB)
        try writeScope("ubbbb")
        try await seat().capture()
        signIn(again)
        try writeScope("uaaaa")
        try await seat().capture()
        XCTAssertEqual(store.notes(.antigravity)[keyB]?.marks.scope, "ubbbb")
        XCTAssertEqual(store.notes(.antigravity)[keyA]?.marks.scope, "uaaaa")
    }

    func test_aLogLineAloneDoesNotReplaceACopy() async throws {
        signIn(valueA)
        try await seat().capture()
        // Neither the value nor the app names anyone; the line can come from an agy that started before.
        signIn(login("b@example.com", refresh: "rb", named: false))
        try writeLog("a@example.com", secondsAgo: 10)

        await assertRefused(try await seat().capture(), "Antigravity's account couldn't be determined")
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, valueA)
    }

    // MARK: Changing

    func test_changePutsTheSavedValueBackAndReopensTheApp() async throws {
        try await signInBoth()
        desktop = FakeApp(running: [AppInstance(pid: 9, bundle: appBundle)])
        let (item, renewed) = (item!, login("b@example.com", refresh: "rb", access: "2"))
        desktop.onQuit { item.set(renewed, at: Date()) }

        let state = try await seat().change(to: keyA, ending: .upTo(0))

        XCTAssertEqual(state.current, [keyA])
        XCTAssertEqual(state.ready, [keyA, keyB])
        XCTAssertEqual(try item.read(), valueA)
        XCTAssertEqual(store.load(.antigravity, keyB)?.payload, renewed, "tokens renewed on the way out are kept")
        XCTAssertEqual(desktop.opened, [appBundle])

        // The app puts B back as it quits, so the account CrossBar was asked to replace is gone.
        await assertRefused(try await seat().change(to: keyB, ending: .upTo(0)), "changed in the meantime")
        signIn(valueA)
        desktop.onQuit {}
        _ = try await seat().change(to: keyB, ending: .upTo(0))
        XCTAssertEqual(try item.read(), renewed)
    }

    func test_aSignedOutAntigravityTakesASavedAccount() async throws {
        signIn(valueA)
        try await seat().capture()
        try item.delete()
        let signedOut = await seat().inspect()
        XCTAssertTrue(signedOut.current.isEmpty)
        XCTAssertNil(signedOut.problem)
        XCTAssertEqual(signedOut.presence, .inUse)

        _ = try await seat().change(to: keyA, ending: .none)
        XCTAssertEqual(try item.read(), valueA)
    }

    func test_anItemUnderAnotherNameStopsTheChange() async throws {
        signIn(valueA)
        try await seat().capture()
        try item.delete()

        await assertRefused(try await seat(item: RenamedItem(wrapped: item)).change(to: keyA, ending: .none), "sign-in couldn't be found")
        XCTAssertNil(try item.read())
    }

    func test_agyAndTheEditorRefuseButCrossBarsOwnChecksDoNot() async throws {
        try await signInBoth()
        let agy = "/Users/example/.local/bin/agy"
        processes.set([.fake(20, agy)])
        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.refusal, "The Antigravity CLI (agy) is running. Quit it, then try again.")
        await assertRefused(try await seat().change(to: keyA, ending: .none), "(agy)")
        await assertRefused(try await seat().beginSignIn(keyA, ending: .none), "(agy)")

        processes.set([.fake(21, "/Applications/Antigravity IDE.app/Contents/MacOS/Electron")])
        await assertRefused(try await seat().change(to: keyA, ending: .none), "editor")
        processes.set([.fake(22, "/opt/x/language_server_macos_arm", ["--app_data_dir", "antigravity-ide"])])
        await assertRefused(try await seat().change(to: keyA, ending: .none), "editor")
        processes.makeUnreadable()
        await assertRefused(try await seat().change(to: keyA, ending: .none), "couldn't read the list")
        XCTAssertEqual(try item.read(), valueB)

        processes.set([
            .fake(30, "/Applications/CrossBar.app/Contents/MacOS/CrossBar"), .fake(31, agy, ["usage", "--json"], parent: 30),
            .fake(32, agy, ["usage", "--json"], parent: getpid())
        ])
        _ = try await seat().change(to: keyA, ending: .none)
        XCTAssertEqual(try item.read(), valueA)
    }

    func test_agyStartedWhileTheAppQuitsStopsTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let processes = processes!
        desktop.onQuit { processes.set([.fake(20, "/usr/local/bin/agy")]) }

        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "(agy)")
        XCTAssertEqual(try item.read(), valueB)
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_aServerThatOutlivesTheAppStopsTheChange() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        processes.set([.fake(20, "\(appBundle.path)/Contents/Resources/bin/language_server")])

        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "still running in the background")
        XCTAssertEqual(try item.read(), valueB)
        XCTAssertEqual(desktop.opened.count, 1)
    }

    func test_otherSignInStateThatChangedRefuses() async throws {
        try await signInBoth()
        let flag = paths.gemini.appendingPathComponent("antigravity-unified-session")
        try FileManager.default.removeItem(at: flag)
        let plan = await seat().plan(keyA)
        XCTAssertEqual(plan.refusal, "Antigravity has changed since this sign-in was saved. Sign in again.")
        await assertRefused(try await seat().change(to: keyA, ending: .none), "has changed since this sign-in")

        try write(Data(), to: flag)
        // MCP servers' tokens and lock files are not a sign-in to Antigravity.
        try write(Data("x".utf8), to: paths.gemini.appendingPathComponent("antigravity-cli/mcp-oauth-tokens.json"))
        let same = await seat().plan(keyA)
        XCTAssertNil(same.refusal)

        try write(Data("x".utf8), to: paths.gemini.appendingPathComponent("antigravity-cli/antigravity-oauth-token-unified"))
        await assertRefused(try await seat().change(to: keyA, ending: .none), "has changed since this sign-in")
        XCTAssertEqual(try item.read(), valueB)
    }

    func test_aWriteThatDoesNotReadBackIsUndone() async throws {
        try await signInBoth()
        let error = await assertRefused(
            try await seat(item: FaultyItem(item, [.stores(Data("x".utf8))])).change(to: keyA, ending: .upTo(0)),
            "Antigravity's Keychain item couldn't be updated.")
        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(try item.read(), valueB)

        desktop = FakeApp(running: true)
        let stuck = await assertRefused(
            try await seat(item: FaultyItem(item, [.stores(Data("x".utf8)), .refuses])).change(to: keyA, ending: .upTo(0)), "couldn't be restored")
        XCTAssertEqual(stuck?.leftChanged, true)
        XCTAssertTrue(desktop.opened.isEmpty)
    }

    func test_aSignInThatCannotBeSavedIsNeverReplaced() async throws {
        try await signInBoth()
        await assertRefused(try await seat(store: RefusingStore(wrapped: store)).change(to: keyA, ending: .none), "couldn't be saved")
        XCTAssertEqual(try item.read(), valueB)
    }

    func test_anAppThatLoadsAnotherAccountGetsThePreviousSignInBack() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()
        signIn(valueB)
        try writeScope("ubbbb", secondsAgo: 120)
        desktop = FakeApp(running: true)
        let scope = paths.scope
        desktop.onOpen { try? write(Data("ubbbb".utf8), to: scope) }

        let error = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "is for a different account")

        XCTAssertEqual(error?.leftChanged, false)
        XCTAssertEqual(try item.read(), valueB)
        XCTAssertEqual(desktop.opened.count, 2)
        XCTAssertNotNil(store.load(.antigravity, keyA))
    }

    func test_anAppThatCannotBeClosedAgainKeepsTheReasonTheChangeFailed() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()
        signIn(valueB)
        try writeScope("ubbbb", secondsAgo: 120)
        desktop = FakeApp(running: true)
        let (desktop, scope) = (desktop!, paths.scope)
        desktop.onOpen {
            desktop.stayOpen()
            try? write(Data("ubbbb".utf8), to: scope)
        }

        let error = await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)),
                                        "The previous sign-in couldn't be restored. Sign in to Antigravity again.")

        XCTAssertEqual(error?.leftChanged, true)
        XCTAssertEqual(error?.cause, "The saved sign-in is for a different account. Sign in again.")
    }

    func test_anAppThatDropsTheSignInGetsThePreviousOneBack() async throws {
        try await signInBoth()
        desktop = FakeApp(running: true)
        let (item, valueA) = (item!, valueA)
        desktop.onOpen { if (try? item.read()) == valueA { try? item.delete() } }

        await assertRefused(try await seat().change(to: keyA, ending: .upTo(0)), "didn't accept")
        XCTAssertEqual(try item.read(), valueB)
    }

    // MARK: A change that was cut short

    func test_aStopAfterTheItemWasWrittenFinishesTheChange() async throws {
        try await signInBoth()
        try await seat().capture()
        signIn(valueA)
        try home.journal.begin(.antigravity, from: keyB, to: keyA, now: Date())

        let problems = await home.controller(seat()).recover()

        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(try item.read(), valueA)
        XCTAssertNil(try home.journal.entry(.antigravity))
    }

    func test_aChangeThatCouldNotBeUndoneIsUndoneOnceTheAppHasQuit() async throws {
        signIn(valueA)
        try writeScope("uaaaa")
        try await seat().capture()
        signIn(valueB)
        try writeScope("ubbbb", secondsAgo: 120)
        desktop = FakeApp(running: true)
        let (running, scope) = (desktop!, paths.scope)
        running.onOpen {
            running.stayOpen()
            try? write(Data("ubbbb".utf8), to: scope)
        }
        await assertRefused(try await home.controller(seat()).change(.antigravity, to: keyA, ending: .upTo(0)), "couldn't be restored")
        XCTAssertEqual(try home.journal.entry(.antigravity)?.phase, .notPutBack)

        var problems = await home.controller(seat()).capture()
        XCTAssertEqual(problems[.antigravity], "To finish the last account change, quit Antigravity and agy.")
        XCTAssertEqual(try item.read(), valueA)
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, valueA)

        desktop = FakeApp(running: false)
        problems = await home.controller(seat()).recover()
        XCTAssertTrue(problems.isEmpty, "\(problems)")
        XCTAssertEqual(try item.read(), valueB)
    }

    func test_anItemNobodyCanNameIsNotReplacedToUndoAChange() async throws {
        try await signInBoth()
        try await seat().capture()
        let unnamed = login("c@example.com", refresh: "rc", named: false)
        signIn(unnamed)
        try home.journal.begin(.antigravity, from: keyB, to: keyA, now: Date())

        let problems = await home.controller(seat()).recover()

        XCTAssertNotNil(problems[.antigravity])
        XCTAssertEqual(try item.read(), unnamed)
        XCTAssertNotNil(try home.journal.entry(.antigravity))
    }

    // MARK: Signing in

    func test_signingInSavesClearsAndOpens() async throws {
        signIn(valueA)
        desktop = FakeApp(running: [AppInstance(pid: 9, bundle: appBundle)])

        try await seat().beginSignIn(keyB, ending: .upTo(0))

        XCTAssertNil(try item.read())
        XCTAssertEqual(store.load(.antigravity, keyA)?.payload, valueA)
        XCTAssertEqual(desktop.quits, [9])
        XCTAssertEqual(desktop.opened, [appBundle])
    }

    func test_theItemsDateIsReadFromItsAttributes() {
        let attributes = """
        attributes:
            "acct"<blob>="antigravity-unified"
            "cdat"<timedate>=0x32303236313232323033323133355A00  "20261222032135Z\\000"
            "mdat"<timedate>=0x32303236313232363139343530305A00  "20261226194500Z\\000"
        """
        XCTAssertEqual(
            SecurityCommandItem.modificationDate(in: attributes), ISO8601DateFormatter().date(from: "2026-12-26T19:45:00Z"))
        XCTAssertNil(SecurityCommandItem.modificationDate(in: "attributes:"))
    }
}

/// Another version keeps its item in the same service under another account name.
private struct RenamedItem: LoginItem {
    let wrapped: MemoryLoginItem
    func read() throws -> Data? { nil }
    func write(_ data: Data) throws { try wrapped.write(data) }
    func delete() throws {}
    func modifiedAt() throws -> Date? { nil }
    func serviceHasItem() throws -> Bool { true }
}
