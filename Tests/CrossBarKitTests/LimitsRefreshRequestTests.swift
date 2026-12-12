import XCTest
@testable import CrossBarKit

/// A read that waits until the test lets it finish.
@MainActor
private final class HeldRuntime: ProviderRuntime {
    let provider: Provider
    let widgetDescriptors: [WidgetDescriptor]
    let gate = HeldResponse()
    private(set) var refreshCount = 0

    init(account: Account) {
        provider = AccountProviderRuntime.provider(for: account)
        widgetDescriptors = AccountProviderRuntime.widgetDescriptors(for: account)
    }

    func refresh() async -> Result<ProviderSnapshot, RefreshFailure> {
        refreshCount += 1
        await gate.hold()
        return .success(ProviderSnapshot(provider: provider, plan: nil, lines: [.percent("Weekly", 10)]))
    }
}

@MainActor
final class LimitsRefreshRequestTests: XCTestCase {
    private var runtimes: [String: HeldRuntime] = [:]

    private func makeContainer(kinds: [ProviderKind]) -> (AppContainer, [Account]) {
        let defaults = isolatedDefaults()
        let store = AccountStore(defaults: defaults, vault: InMemoryCredentialVault())
        let accounts = kinds.map { store.add(kind: $0, label: $0.rawValue, credential: .oauth(.init(accessToken: "k"))) }
        let container = AppContainer.forTesting(accounts: store, defaults: defaults) { [weak self] current, _ in
            current.map { account in
                let runtime = HeldRuntime(account: account)
                self?.runtimes[account.cardID] = runtime
                return runtime
            }
        }
        return (container, accounts)
    }

    private func waitUntilReading(_ id: String) async {
        await runtimes[id]!.gate.waitUntilHeld()
    }

    func testRepeatedRequestsWhileOneRunsShareOneRead() async throws {
        let (container, accounts) = makeContainer(kinds: [.antigravity])
        let id = accounts[0].cardID

        let first = Task { await container.refreshForRequest(accountIDs: [id]) }
        await waitUntilReading(id)
        let repeats = (0..<3).map { _ in Task { await container.refreshForRequest(accountIDs: [id]) } }
        try await Task.sleep(for: .milliseconds(50))
        await runtimes[id]!.gate.release()
        await first.value
        for task in repeats { await task.value }

        XCTAssertEqual(runtimes[id]!.refreshCount, 1)
        XCTAssertNotNil(container.dataStore.snapshots[id])
    }

    func testARequestWaitsForARefreshTheAppAlreadyStartedInsteadOfStackingAnother() async throws {
        let (container, accounts) = makeContainer(kinds: [.codex])
        let id = accounts[0].cardID

        let button = Task { await container.dataStore.refresh(providerID: id, force: true) }
        await waitUntilReading(id)
        var finished = false
        let request = Task {
            await container.refreshForRequest(accountIDs: [id])
            finished = true
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(finished, "the request waits for the running read")
        await runtimes[id]!.gate.release()
        _ = await button.value
        await request.value

        XCTAssertTrue(finished)
        XCTAssertEqual(runtimes[id]!.refreshCount, 1)
    }

    func testOnlyTheListedAccountsRefreshAndUnknownIDsAreIgnored() async {
        let (container, accounts) = makeContainer(kinds: [.codex, .claude])
        let codex = accounts[0].cardID, claude = accounts[1].cardID
        for runtime in runtimes.values { await runtime.gate.release() }

        await container.refreshForRequest(accountIDs: ["cursor@00000000"])
        XCTAssertEqual(runtimes[codex]!.refreshCount, 0)

        await container.refreshForRequest(accountIDs: [claude, "cursor@00000000"])
        XCTAssertEqual(runtimes[codex]!.refreshCount, 0)
        XCTAssertEqual(runtimes[claude]!.refreshCount, 1)
    }

    func testARequestAfterTheLastOneFinishedReadsAgain() async {
        let (container, accounts) = makeContainer(kinds: [.codex])
        let id = accounts[0].cardID
        await runtimes[id]!.gate.release()

        await container.refreshForRequest(accountIDs: [id])
        await container.refreshForRequest(accountIDs: [id])

        XCTAssertEqual(runtimes[id]!.refreshCount, 2)
    }
}

@MainActor
final class LimitsRefreshListenerTests: XCTestCase {
    func testAnswersARequestThroughTheDistributedCenter() async throws {
        let bundleID = "io.github.leesj-dev.crossbar.tests.\(UUID().uuidString)"
        var refreshed: [[String]] = []
        let listener = LimitsRefreshListener(bundleIdentifier: bundleID) { ids in refreshed.append(ids) }
        defer { listener.stop() }
        let center = DistributedNotificationCenter.default()
        let requestID = UUID().uuidString
        var states: [String] = []
        let observer = center.addObserver(
            forName: LimitsRefreshSignal.replyName(bundleIdentifier: bundleID), object: requestID, queue: .main
        ) { notification in
            let state = notification.userInfo?[LimitsRefreshSignal.stateKey] as? String ?? "?"
            MainActor.assumeIsolated { states.append(state) }
        }
        defer { center.removeObserver(observer) }

        center.postNotificationName(
            LimitsRefreshSignal.requestName(bundleIdentifier: bundleID), object: requestID,
            userInfo: [LimitsRefreshSignal.accountIDsKey: ["codex@1a2b3c4d"]], deliverImmediately: true)
        for _ in 0..<200 where states.count < 2 { try await Task.sleep(for: .milliseconds(25)) }

        XCTAssertEqual(refreshed, [["codex@1a2b3c4d"]])
        XCTAssertEqual(states, ["accepted", "finished"])
    }

    func testIgnoresARequestWithoutARequestIDOrAccountList() {
        XCTAssertNil(LimitsRefreshSignal.accountIDs(in: nil))
        XCTAssertNil(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: "codex"]))
        XCTAssertEqual(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: []]), [])
        let long = (0..<100).map { "codex@\($0)" }
        XCTAssertEqual(LimitsRefreshSignal.accountIDs(in: [LimitsRefreshSignal.accountIDsKey: long])?.count, 64)
    }
}
