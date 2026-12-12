import XCTest
@testable import CrossBarCLI
@testable import CrossBarKit

final class RefreshArgumentsTests: XCTestCase {
    func testParsesRefreshWithAndWithoutAProvider() throws {
        XCTAssertEqual(try CLIArguments.parse(["refresh"]), CLIArguments(refresh: true))
        XCTAssertEqual(try CLIArguments.parse(["refresh", "Antigravity"]), CLIArguments(providerID: "antigravity", refresh: true))
        XCTAssertEqual(try CLIArguments.parse(["refresh", "codex@1a2b3c4d"]).providerID, "codex@1a2b3c4d")
        XCTAssertEqual(try CLIArguments.parse(["refresh"]).timeout, 45)
    }

    func testParsesTheTimeoutOnEitherSideOfTheProvider() throws {
        XCTAssertEqual(try CLIArguments.parse(["refresh", "--timeout", "10"]).timeout, 10)
        XCTAssertEqual(
            try CLIArguments.parse(["refresh", "--timeout", "2.5", "claude"]),
            CLIArguments(providerID: "claude", refresh: true, timeout: 2.5))
        XCTAssertEqual(try CLIArguments.parse(["refresh", "claude", "--timeout", "600"]).timeout, 600)
        XCTAssertTrue(try CLIArguments.parse(["refresh", "--help"]).showHelp)
    }

    func testRejectsBadRefreshArguments() {
        for arguments in [
            ["refresh", "--timeout"],
            ["refresh", "--timeout", "soon"],
            ["refresh", "--timeout", "0"],
            ["refresh", "--timeout", "-5"],
            ["refresh", "--timeout", "601"],
            ["refresh", "--timeout", "nan"],
            ["refresh", "--json"],
            ["refresh", "--force"],
            ["refresh", "claude", "codex"]
        ] {
            XCTAssertThrowsError(try CLIArguments.parse(arguments), "\(arguments)") { error in
                guard case CLIError.usage = error else { return XCTFail("unexpected error \(error)") }
            }
        }
    }

    func testRefreshIsOnlyASubcommandInFirstPlace() throws {
        XCTAssertEqual(try CLIArguments.parse(["claude"]).refresh, false)
        XCTAssertThrowsError(try CLIArguments.parse(["claude", "refresh"]))
    }
}

/// Time moves only when the wait sleeps.
final class FakeClock: RefreshClock, @unchecked Sendable {
    var current: Date
    private(set) var slept: [TimeInterval] = []

    init(_ start: Date = Date(timeIntervalSinceReferenceDate: 800_000_000.4)) { current = start }

    func now() -> Date { current }
    func sleep(seconds: TimeInterval) async {
        slept.append(seconds)
        current = current.addingTimeInterval(seconds)
    }
}

@MainActor
final class FakeSnapshotSource: RefreshSnapshotSource {
    var answer: ([String]) -> [String: Date]
    init(_ answer: @escaping ([String]) -> [String: Date]) { self.answer = answer }
    func fetchedAt(accountIDs: [String]) -> [String: Date] { answer(accountIDs) }
}

@MainActor
final class FakeChannel: RefreshChannel {
    var isAppRunning = true
    /// The reply the app has given by a time.
    var replyAt: (Date) -> RefreshReply = { _ in .accepted }
    let clock: FakeClock
    private(set) var sent: [[String]] = []

    init(clock: FakeClock) { self.clock = clock }

    var reply: RefreshReply { sent.isEmpty ? .none : replyAt(clock.now()) }
    func send(accountIDs: [String]) { sent.append(accountIDs) }
}

@MainActor
final class RefreshWaitTests: XCTestCase {
    private let ids = ["antigravity@11111111", "codex@22222222"]

    private func run(
        _ wait: RefreshWait = RefreshWait(timeout: 45),
        clock: FakeClock,
        source: FakeSnapshotSource,
        channel: FakeChannel
    ) async -> RefreshWait.Outcome {
        await wait.run(accountIDs: ids, startedAt: clock.now(), clock: clock, source: source, channel: channel)
    }

    func testReturnsOnceEveryAccountHasAReadingFromAfterTheRequest() async {
        let clock = FakeClock()
        let start = clock.now()
        // Antigravity's CLI read lands after 3 s, Codex after 1 s.
        let source = FakeSnapshotSource { [clock] _ in
            var fetched = ["antigravity@11111111": start - 600, "codex@22222222": start - 600]
            if clock.now() >= start + 1 { fetched["codex@22222222"] = start + 1 }
            if clock.now() >= start + 3 { fetched["antigravity@11111111"] = start + 3 }
            return fetched
        }
        let channel = FakeChannel(clock: clock)

        let outcome = await run(clock: clock, source: source, channel: channel)

        XCTAssertEqual(outcome, .refreshed)
        XCTAssertEqual(channel.sent, [ids], "one request listing every account")
        XCTAssertEqual(clock.now().timeIntervalSince(start), 3, accuracy: 0.26)
    }

    func testAReadingSavedEarlierInTheSameSecondCountsBecauseTheAppSavesWholeSeconds() {
        let started = Date(timeIntervalSinceReferenceDate: 1000.7)
        XCTAssertTrue(RefreshWait.isFresh(Date(timeIntervalSinceReferenceDate: 1000), since: started))
        XCTAssertTrue(RefreshWait.isFresh(Date(timeIntervalSinceReferenceDate: 1001), since: started))
        XCTAssertFalse(RefreshWait.isFresh(Date(timeIntervalSinceReferenceDate: 999), since: started))
    }

    func testAnAppThatIsNotRunningIsNotAskedOrWaitedFor() async {
        let clock = FakeClock()
        let channel = FakeChannel(clock: clock)
        channel.isAppRunning = false

        let outcome = await run(clock: clock, source: FakeSnapshotSource { _ in [:] }, channel: channel)

        XCTAssertEqual(outcome, .appNotRunning)
        XCTAssertTrue(channel.sent.isEmpty)
        XCTAssertTrue(clock.slept.isEmpty)
    }

    func testAnAppThatNeverAnswersCountsAsNotRunningAfterTheAnswerTimeout() async {
        let clock = FakeClock()
        let start = clock.now()
        let channel = FakeChannel(clock: clock)
        channel.replyAt = { _ in .none }

        let outcome = await run(clock: clock, source: FakeSnapshotSource { _ in [:] }, channel: channel)

        XCTAssertEqual(outcome, .appNotRunning)
        XCTAssertEqual(clock.now().timeIntervalSince(start), 5, accuracy: 0.26)
    }

    func testTimesOutWhenTheAppTookTheRequestButNoNewReadingArrives() async {
        let clock = FakeClock()
        let start = clock.now()
        let channel = FakeChannel(clock: clock)
        let source = FakeSnapshotSource { ids in Dictionary(uniqueKeysWithValues: ids.map { ($0, start - 60) }) }

        let outcome = await run(RefreshWait(timeout: 12), clock: clock, source: source, channel: channel)

        XCTAssertEqual(outcome, .timedOut)
        XCTAssertEqual(clock.now().timeIntervalSince(start), 12, accuracy: 0.001, "never sleeps past the timeout")
    }

    func testATimeoutShorterThanTheAnswerTimeoutStillCountsAsNotRunning() async {
        let clock = FakeClock()
        let channel = FakeChannel(clock: clock)
        channel.replyAt = { _ in .none }

        let outcome = await run(RefreshWait(timeout: 2), clock: clock, source: FakeSnapshotSource { _ in [:] }, channel: channel)

        XCTAssertEqual(outcome, .appNotRunning)
    }

    func testStopsSoonAfterTheAppFinishesWithoutANewReadingForEveryAccount() async {
        let clock = FakeClock()
        let start = clock.now()
        let channel = FakeChannel(clock: clock)
        channel.replyAt = { now in now >= start + 4 ? .finished : .accepted }
        // Codex refreshed; Antigravity's read failed and kept its old reading.
        let source = FakeSnapshotSource { [clock] _ in
            ["antigravity@11111111": start - 600, "codex@22222222": clock.now() >= start + 2 ? start + 2 : start - 600]
        }

        let outcome = await run(clock: clock, source: source, channel: channel)

        XCTAssertEqual(outcome, .notAllRefreshed)
        XCTAssertEqual(clock.now().timeIntervalSince(start), 6, accuracy: 0.26, "the finish plus two seconds' grace")
    }

    func testAReadingThatReachesThisProcessJustAfterTheFinishReplyStillCounts() async {
        let clock = FakeClock()
        let start = clock.now()
        let channel = FakeChannel(clock: clock)
        channel.replyAt = { now in now >= start + 1 ? .finished : .accepted }
        let source = FakeSnapshotSource { [clock] ids in
            let fetched = clock.now() >= start + 1.5 ? start + 1 : start - 600
            return Dictionary(uniqueKeysWithValues: ids.map { ($0, fetched) })
        }

        let outcome = await run(clock: clock, source: source, channel: channel)

        XCTAssertEqual(outcome, .refreshed)
    }

    func testAnAccountWithNoReadingAtAllKeepsTheWaitGoing() async {
        let clock = FakeClock()
        let start = clock.now()
        let channel = FakeChannel(clock: clock)
        let source = FakeSnapshotSource { [clock] _ in
            clock.now() >= start + 2 ? ["codex@22222222": start + 2] : [:]
        }

        let outcome = await run(RefreshWait(timeout: 3), clock: clock, source: source, channel: channel)

        XCTAssertEqual(outcome, .timedOut, "antigravity@11111111 never got a reading")
    }
}

@MainActor
final class RefreshCommandTests: XCTestCase {
    private func isolatedDefaults() -> UserDefaults {
        let suite = "RefreshCommandTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func save(_ account: Account, refreshedAt: Date, in defaults: UserDefaults) {
        let cache = ProviderSnapshotCache(userDefaults: defaults)
        let snapshot = ProviderSnapshot(
            providerID: account.cardID,
            displayName: account.kind.displayName,
            lines: [.progress(label: "Weekly", used: 10, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )
        cache.save(cache.load().merging([account.cardID: snapshot]) { $1 })
    }

    private func providers(_ data: Data) throws -> Set<String> {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        return Set(try XCTUnwrap(root["providers"] as? [String: Any]).keys)
    }

    /// The app's refresh, played by the test: each request saves new readings for what it lists.
    private final class AppPlayingChannel: RefreshChannel {
        var isAppRunning = true
        var reply: RefreshReply = .none
        var onSend: ([String]) -> Void = { _ in }
        private(set) var sent: [[String]] = []
        func send(accountIDs: [String]) {
            sent.append(accountIDs)
            reply = .accepted
            onSend(accountIDs)
        }
    }

    private final class DefaultsSource: RefreshSnapshotSource {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
        func fetchedAt(accountIDs: [String]) -> [String: Date] { UsageReader.fetchedAt(defaults, accountIDs: accountIDs) }
    }

    func testRefreshesOnlyTheAccountsTheProviderNamesAndPrintsThem() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let work = store.add(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let home = store.add(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "k")))
        let claude = store.add(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))
        let clock = FakeClock(Date())
        for account in [work, home, claude] { save(account, refreshedAt: clock.now() - 600, in: defaults) }
        let channel = AppPlayingChannel()
        let accounts = [work, home, claude]
        channel.onSend = { [clock] ids in
            for account in accounts where ids.contains(account.cardID) {
                self.save(account, refreshedAt: clock.now() + 1, in: defaults)
            }
        }

        let output = try await RefreshCommand.run(
            providerID: "CODEX", timeout: 45, defaults: defaults,
            clock: clock, source: DefaultsSource(defaults), channel: channel)

        XCTAssertEqual(output.code, ExitCode.printed)
        XCTAssertNil(output.message)
        XCTAssertEqual(channel.sent.map(Set.init), [[work.cardID, home.cardID]])
        XCTAssertEqual(try providers(output.data), [work.cardID, home.cardID])
    }

    func testAnUnknownProviderIsRefusedBeforeTheAppIsAsked() async {
        let defaults = isolatedDefaults()
        AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
            .add(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let channel = AppPlayingChannel()

        do {
            _ = try await RefreshCommand.run(
                providerID: "cursor", timeout: 45, defaults: defaults,
                clock: FakeClock(), source: DefaultsSource(defaults), channel: channel)
            XCTFail("expected an error")
        } catch {
            guard case UsageReaderError.unknownProvider("cursor") = error else { return XCTFail("unexpected error \(error)") }
        }
        XCTAssertTrue(channel.sent.isEmpty)
    }

    func testATimeoutPrintsTheLastReadingAndNamesTheAccountsLeftOld() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let antigravity = store.add(kind: .codex, label: "Slow", credential: .oauth(.init(accessToken: "k")))
        let clock = FakeClock(Date())
        save(antigravity, refreshedAt: clock.now() - 600, in: defaults)

        let output = try await RefreshCommand.run(
            providerID: nil, timeout: 3, defaults: defaults,
            clock: clock, source: DefaultsSource(defaults), channel: AppPlayingChannel())

        XCTAssertEqual(output.code, ExitCode.timedOut)
        XCTAssertEqual(try providers(output.data), [antigravity.cardID])
        XCTAssertEqual(output.message, "timed out after 3s for \(antigravity.cardID); printed the last reading")
    }

    func testAnAppThatIsNotRunningStillPrintsTheLastReading() async throws {
        let defaults = isolatedDefaults()
        let codex = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
            .add(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        save(codex, refreshedAt: Date() - 600, in: defaults)
        let channel = AppPlayingChannel()
        channel.isAppRunning = false

        let output = try await RefreshCommand.run(
            providerID: nil, timeout: 45, defaults: defaults,
            clock: FakeClock(), source: DefaultsSource(defaults), channel: channel)

        XCTAssertEqual(output.code, ExitCode.appNotRunning)
        XCTAssertEqual(try providers(output.data), [codex.cardID])
    }

    func testNoAccountsOrNoReadingIsNothingFetched() async throws {
        let empty = isolatedDefaults()
        let none = try await RefreshCommand.run(
            providerID: nil, timeout: 45, defaults: empty,
            clock: FakeClock(), source: DefaultsSource(empty), channel: AppPlayingChannel())
        XCTAssertEqual(none.code, ExitCode.nothingFetched)

        let unfetched = isolatedDefaults()
        AccountStore(defaults: unfetched, vault: InMemoryCredentialVault())
            .add(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let channel = AppPlayingChannel()
        channel.onSend = { _ in channel.reply = .finished }
        let failed = try await RefreshCommand.run(
            providerID: nil, timeout: 45, defaults: unfetched,
            clock: FakeClock(), source: DefaultsSource(unfetched), channel: channel)
        XCTAssertEqual(failed.code, ExitCode.nothingFetched)
    }
}

/// Keeps sign-ins in memory, so the tests never touch the Keychain.
private final class InMemoryCredentialVault: CredentialVault, @unchecked Sendable {
    private var credentials: [UUID: AccountCredential] = [:]
    private let lock = NSLock()

    func load(_ id: UUID) throws -> AccountCredential? { lock.withLock { credentials[id] } }
    func save(_ credential: AccountCredential, for id: UUID) throws { lock.withLock { credentials[id] = credential } }
    func delete(_ id: UUID) throws { lock.withLock { credentials[id] = nil } }
    func update(_ credential: AccountCredential, for id: UUID) throws { lock.withLock { credentials[id] = credential } }
}
