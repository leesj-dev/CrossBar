import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class LimitsStoreNotificationTests: XCTestCase {
    func testButtonAndAccountMenuEvaluateAfterReading() async {
        for menu in [false, true] {
            let defaults = isolatedDefaults()
            defaults.set(true, forKey: PaceMilestone.warning.settingKey)
            let accounts = AccountStore.forTesting(defaults: defaults)
            let account = await accounts.added(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "k")))
            let card = AccountCard(account: account)
            let descriptor = MetricDescriptor.percent(key: "session", card: card, title: "Session")
            func reading(_ used: Double) -> AccountSnapshot {
                AccountSnapshot(card: card, plan: nil, lines: [.percent("Session", used)])
            }
            let runtime = StubRuntime(card: card, descriptors: [descriptor], snapshot: reading(40))
            var posts = 0
            let evaluator = QuotaNotificationEvaluator { _, _, _, _ in
                posts += 1
                return true
            }
            let app = AppContainer.forTesting(accounts: accounts, defaults: defaults, quotaNotifications: evaluator) { _ in runtime }
            await app.limits.refreshForRequest(accountIDs: [account.cardID])
            XCTAssertEqual(posts, 0)
            let next = reading(75)
            runtime.answer = { _ in .success(next) }
            if menu {
                await app.limits.refreshAccounts([account.cardID])
            } else {
                await app.limits.refreshNow()
            }
            XCTAssertEqual(posts, 1, "menu = \(menu)")
        }
    }

    func testAnAlertThatIsNeverDeliveredHoldsUpNoRefresh() async throws {
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: PaceMilestone.warning.settingKey)
        let accounts = AccountStore.forTesting(defaults: defaults)
        let account = await accounts.added(kind: .claude, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let card = AccountCard(account: account)
        let descriptor = MetricDescriptor.percent(key: "session", card: card, title: "Session")
        func reading(_ used: Double) -> AccountSnapshot {
            AccountSnapshot(card: card, plan: nil, lines: [.percent("Session", used)])
        }
        let runtime = StubRuntime(card: card, descriptors: [descriptor], snapshot: reading(40))
        let gate = HeldResponse()
        let evaluator = QuotaNotificationEvaluator { _, _, _, _ in
            await gate.hold()
            return true
        }
        let app = AppContainer.forTesting(accounts: accounts, defaults: defaults, quotaNotifications: evaluator) { _ in runtime }
        await app.limits.refreshNow()
        let next = reading(75)
        runtime.answer = { _ in .success(next) }

        let pressed = Task { await app.limits.refreshNow() }
        await gate.waitUntilHeld()
        XCTAssertFalse(app.limits.isRefreshingNow)

        app.limits.runLoop(from: .panelOpened)
        try await waitUntil { app.limits.nextRefreshAt != nil }
        app.stop()
        await gate.release()
        await pressed.value
    }

    func testOverlappingEvaluationsPostOnce() async throws {
        let gate = HeldResponse()
        var posts = 0
        let evaluator = QuotaNotificationEvaluator { _, _, _, _ in
            posts += 1
            await gate.hold()
            return true
        }
        let (store, _, descriptor) = makeStore(used: 40, settings: isolatedDefaults(), recorder: Recorder())
        func tick() async {
            await evaluator.evaluate([descriptor], data: store.data(for:), isOn: { _ in true }, now: base, cardName: { $0 })
        }
        store.snapshots[Self.card.id] = snapshot(used: 40)
        await tick()
        store.snapshots[Self.card.id] = snapshot(used: 75)
        let first = Task { await tick() }
        await gate.waitUntilHeld()
        let second = Task { await tick() }
        try await Task.sleep(for: .milliseconds(30))
        await gate.release()
        await first.value
        await second.value
        XCTAssertEqual(posts, 1)
    }

    private let week: TimeInterval = 7 * 24 * 60 * 60
    private let base = Date(timeIntervalSince1970: 1_700_000_000)
    private var resetsAt: Date { base.addingTimeInterval(week * 0.10) }

    private final class Recorder {
        var posts: [(String, String, String, String)] = []
    }

    private static let card = AccountCard(id: "test", kind: .claude)

    private var notify: @MainActor (Date) async -> Void = { _ in }

    private func notifier(
        _ store: LimitsStore,
        descriptors: [MetricDescriptor],
        cards: [AccountCard],
        settings: UserDefaults,
        recorder: Recorder,
        delivered: @escaping @MainActor () -> Bool = { true }
    ) -> @MainActor (Date) async -> Void {
        let evaluator = QuotaNotificationEvaluator { idPrefix, title, subtitle, body in
            recorder.posts.append((idPrefix, title, subtitle, body))
            return delivered()
        }
        return { now in
            await evaluator.evaluate(
                descriptors,
                data: store.data(for:),
                isOn: { settings.bool(forKey: $0.settingKey) },
                now: now,
                cardName: { id in cards.first { $0.id == id }?.fullName ?? id }
            )
        }
    }

    private static func descriptor() -> MetricDescriptor {
        MetricDescriptor(
            card: card,
            key: "session",
            metricLabel: "Session",
            sample: MetricReading(title: "Session", kind: .percent, used: 10, limit: 100)
        )
    }

    private func snapshot(used: Double, resetsAt: Date? = nil) -> AccountSnapshot {
        AccountSnapshot(
            cardID: Self.card.id,
            displayName: Self.card.displayName,
            lines: [.progress(label: "Session", used: used, limit: 100, format: .percent,
                              resetsAt: resetsAt ?? self.resetsAt, periodDurationMs: Int(week * 1000))]
        )
    }

    private func makeStore(
        used: Double,
        settings: UserDefaults,
        recorder: Recorder,
        delivered: @escaping @MainActor () -> Bool = { true }
    ) -> (LimitsStore, StubRuntime, MetricDescriptor) {
        let descriptor = Self.descriptor()
        let runtime = StubRuntime(card: Self.card, descriptors: [descriptor], snapshot: snapshot(used: used))
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        notify = notifier(
            store, descriptors: [descriptor], cards: [Self.card], settings: settings, recorder: recorder,
            delivered: delivered
        )
        return (store, runtime, descriptor)
    }

    private func allOn(_ settings: UserDefaults) {
        for milestone in PaceMilestone.allCases { settings.set(true, forKey: milestone.settingKey) }
    }

    private func evaluate(
        _ store: LimitsStore,
        runtime: StubRuntime,
        used: Double? = nil,
        resetsAt: Date? = nil,
        now: Date? = nil
    ) async {
        if let used {
            let next = snapshot(used: used, resetsAt: resetsAt)
            runtime.answer = { _ in .success(next) }
        }
        await store.refreshAll(force: true)
        await notify(now ?? base)
    }

    func testTwoAccountsOfOneProviderNameThemselvesInTheSubtitle() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let cards = [("claude@aaaa", "Personal"), ("claude@bbbb", "Work")].map {
            AccountCard(id: $0.0, kind: .claude, accountLabel: $0.1)
        }
        let descriptors = cards.map { card in
            MetricDescriptor(
                card: card,
                key: "session",
                metricLabel: "Session",
                sample: MetricReading(title: "Session", kind: .percent, used: 10, limit: 100)
            )
        }
        func snapshot(_ card: AccountCard, used: Double) -> AccountSnapshot {
            AccountSnapshot(
                cardID: card.id,
                displayName: card.displayName,
                lines: [.progress(label: "Session", used: used, limit: 100, format: .percent,
                                  resetsAt: resetsAt, periodDurationMs: Int(week * 1000))]
            )
        }
        let runtimes = zip(cards, descriptors).map {
            StubRuntime(card: $0, descriptors: [$1], snapshot: snapshot($0, used: 40))
        }
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting(runtimes, defaults: defaults)
        notify = notifier(store, descriptors: descriptors, cards: cards, settings: settings, recorder: recorder)
        await store.refreshAll(force: true)
        await notify(base)
        XCTAssertTrue(recorder.posts.isEmpty, "more than half left should not fire")

        for (runtime, card) in zip(runtimes, cards) {
            let next = snapshot(card, used: 75)
            runtime.answer = { _ in .success(next) }
        }
        await store.refreshAll(force: true)
        await notify(base)

        XCTAssertEqual(recorder.posts.map(\.2), ["Claude · Personal Session", "Claude · Work Session"])
    }

    func testUnderThirtyPercentFiresOnceThroughTheStore() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        XCTAssertTrue(recorder.posts.isEmpty, "more than half left should not fire")

        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertEqual(recorder.posts.count, 1)
        XCTAssertEqual(recorder.posts.first?.0, "test.healthyToClose")
        XCTAssertEqual(recorder.posts.first?.1, "Warning")
        XCTAssertEqual(recorder.posts.first?.3, "30% or less left for this window.")

        await notify(base)
        XCTAssertEqual(recorder.posts.count, 1)
    }

    func testCloseToRunningOutFiresThroughTheStore() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 87, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        XCTAssertTrue(recorder.posts.isEmpty, "first launch primes the baseline without firing")

        await evaluate(store, runtime: runtime, used: 95)
        XCTAssertTrue(recorder.posts.contains { $0.0 == "test.closeToRunningOut" })
        XCTAssertTrue(recorder.posts.contains { $0.3 == "May run out before the limit resets." })
        XCTAssertTrue(recorder.posts.contains { $0.2 == "Claude Session" })
    }

    func testResetJitterDoesNotRefireRunningOutThroughTheStore() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 80, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)

        await evaluate(store, runtime: runtime, used: 95)
        XCTAssertEqual(recorder.posts.filter { $0.0 == "test.closeToRunningOut" }.count, 1)

        await evaluate(store, runtime: runtime, used: 95, resetsAt: resetsAt.addingTimeInterval(0.09))

        XCTAssertEqual(recorder.posts.filter { $0.0 == "test.closeToRunningOut" }.count, 1)
    }

    func testAResetThatMovesForwardBeforeItPassesDoesNotRefireThroughTheStore() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertEqual(recorder.posts.map(\.1), ["Warning"])

        await evaluate(store, runtime: runtime, used: 75, resetsAt: resetsAt.addingTimeInterval(600))

        XCTAssertEqual(recorder.posts.map(\.1), ["Warning"], "a rolling reset that moves forward is the same window")
    }

    func testAResetThatMovesForwardAfterItPassedStartsANewWindowThroughTheStore() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertEqual(recorder.posts.map(\.1), ["Warning"])

        await evaluate(store, runtime: runtime, used: 75, resetsAt: resetsAt.addingTimeInterval(week), now: resetsAt.addingTimeInterval(60))

        XCTAssertEqual(recorder.posts.map(\.1), ["Warning", "Warning"])
    }

    func testAllTogglesOffSuppressesAllPosts() async {
        let settings = isolatedDefaults()
        settings.set(false, forKey: PaceMilestone.critical.settingKey)
        settings.set(false, forKey: PaceMilestone.warning.settingKey)
        settings.set(false, forKey: PaceMilestone.burningFast.settingKey)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 80, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 95)
        XCTAssertTrue(recorder.posts.isEmpty)
    }

    func testAnOffTriggerDoesNotConsumeTheEdge() async {
        let settings = isolatedDefaults()
        settings.set(true, forKey: PaceMilestone.burningFast.settingKey)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertTrue(recorder.posts.isEmpty)

        settings.set(true, forKey: PaceMilestone.warning.settingKey)
        await notify(base)
        XCTAssertEqual(recorder.posts.map(\.0), ["test.healthyToClose"])
    }

    func testPerTriggerOffSuppressesThatMilestoneOnly() async {
        let settings = isolatedDefaults()
        allOn(settings)
        settings.set(false, forKey: PaceMilestone.warning.settingKey)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder)
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertFalse(recorder.posts.contains { $0.0 == "test.healthyToClose" })
        await evaluate(store, runtime: runtime, used: 95)
        XCTAssertTrue(recorder.posts.contains { $0.0 == "test.closeToRunningOut" })
    }

    func testLowRemainingFiresInUsedDisplayMode() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 80, settings: settings, recorder: recorder)
        store.display.meterStyle = .used
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 95)
        XCTAssertTrue(
            recorder.posts.contains { $0.0 == "test.underTenPercent" },
            "Critical must fire on 10% or less remaining even when the meter displays 'used'"
        )
    }

    func testFailedDeliveryRetriesNextTick() async {
        let settings = isolatedDefaults()
        allOn(settings)
        let recorder = Recorder()
        let (store, runtime, _) = makeStore(used: 40, settings: settings, recorder: recorder,
                                            delivered: { false })
        await evaluate(store, runtime: runtime)
        await evaluate(store, runtime: runtime, used: 75)
        await evaluate(store, runtime: runtime, used: 75)
        XCTAssertEqual(recorder.posts.count, 2, "failed delivery should retry on the next tick")
    }
}
