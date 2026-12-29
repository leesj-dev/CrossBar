import AppKit
import CrossBarSeats
import CrossBarSessions
import CrossBarUsage
import os
import SwiftUI
import Vision
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// List prices per MTok for the models the usage tests name; nil for any other.
func testCost(_ model: String, _ tokens: TokenCounts) -> Double? {
    let rates: (input: Double, output: Double)
    switch model.lowercased() {
    case "claude-opus-5-5": rates = (4, 20)
    case "gpt-5.5": rates = (5, 30)
    default: return nil
    }
    return (Double(tokens.input) * rates.input + Double(tokens.output) * rates.output) / 1e6
}

extension UsageRow {
    /// The row with its requests priced by `testCost`.
    func priced() -> UsageRow {
        guard let cost = testCost(model, tokens) else { return self }
        var row = self
        row.cost = cost
        row.pricedRequests = requests
        row.pricedTokens = tokens.total
        return row
    }
}

final class RoutingHTTPClient: HTTPClient, @unchecked Sendable {
    private let requestsLock = OSAllocatedUnfairLock(initialState: [HTTPRequest]())
    var requests: [HTTPRequest] { requestsLock.withLock { $0 } }
    private let handler: @Sendable (HTTPRequest) async throws -> HTTPResponse

    init(handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse) {
        self.handler = handler
    }

    /// A provider that refuses every sign-in.
    static var signedOut: RoutingHTTPClient { RoutingHTTPClient { _ in .json("", status: 401) } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        requestsLock.withLock { $0.append(request) }
        return try await handler(request)
    }
}

extension HTTPResponse {
    static func json(_ text: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: [:], body: Data(text.utf8))
    }
}

/// Plays the browser's part of a loopback sign-in: calls the authorize URL's redirect with its state and a
/// fake code, and returns the status the app's callback server answered with.
func completeLoopbackCallback(_ authorizeURL: URL) async -> Int? {
    guard
        let items = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems,
        let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
        let state = items.first(where: { $0.name == "state" })?.value,
        var callback = URLComponents(string: redirect)
    else { return nil }
    callback.host = "127.0.0.1"
    callback.queryItems = [
        URLQueryItem(name: "code", value: "fake-authorization-code"),
        URLQueryItem(name: "state", value: state)
    ]
    guard let url = callback.url else { return nil }
    do {
        let (_, response) = try await URLSession.shared.data(from: url)
        return (response as? HTTPURLResponse)?.statusCode
    } catch {
        return nil
    }
}

extension HTTPRequest {
    /// Claude's hourly reset-grants check, which shares the usage endpoint's path.
    var isClaudeResetGrantsCheck: Bool { url.query?.contains("cedar_ember=1") == true }
}

final class TestClock: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: Date.distantPast)

    init(_ value: Date) { set(value) }

    var now: Date { lock.withLock { $0 } }

    func set(_ value: Date) { lock.withLock { $0 = value } }
}

final class TestSwitch<Value: Sendable>: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<Value>

    init(_ value: Value) { lock = OSAllocatedUnfairLock(initialState: value) }

    var value: Value {
        get { lock.withLock { $0 } }
        set { lock.withLock { $0 = newValue } }
    }
}

/// A runtime that says which rows it has. The stand-ins below only need to refresh.
@MainActor
protocol DescribedRuntime: LimitsReading {
    var card: AccountCard { get }
    var metricDescriptors: [MetricDescriptor] { get }
}

extension DescribedRuntime {
    func forgetHourlyReads() {}
    func restore(_ snapshot: AccountSnapshot) {}
    func refreshHourlyReads(of snapshot: AccountSnapshot) async -> AccountSnapshot? { nil }
}

extension AccountRuntime: DescribedRuntime {
    var metricDescriptors: [MetricDescriptor] { account.metricDescriptors }
    var claudeSession: ClaudeSession? { (source as? ClaudeUsageSource)?.lastSession }

    convenience init(
        account: Account, vault: any CredentialVault, http: any HTTPClient = RoutingHTTPClient.signedOut, now: @escaping () -> Date = Date.init,
        claudeSessions: ClaudeSessions = ClaudeSessions(), codexClaims: CodexUnsettledClaims = CodexUnsettledClaims(),
        antigravityUsage: @escaping AntigravityUsageSource.Usage = { _ in throw ProviderError.signInExpired(.antigravity) }
    ) {
        let made = ProviderCatalog(
            http: http, now: now, claudeSessions: claudeSessions, codexClaims: codexClaims, antigravityUsage: antigravityUsage
        ).runtime(for: account, vault: vault)
        self.init(signIn: made.signIn, source: made.source)
    }

    func claim(_ reset: ResetClaimRef, requestID: String) async -> ResetClaimOutcome {
        guard let source = source as? any ResetClaiming else {
            XCTFail("\(account.kind) has no resets")
            return .failed(.refused)
        }
        return await source.claim(reset, requestID: requestID)
    }
}

@MainActor
final class StubRuntime: DescribedRuntime {
    let card: AccountCard
    let metricDescriptors: [MetricDescriptor]
    var answer: @MainActor (Int) -> Result<AccountSnapshot, RefreshFailure>
    private(set) var refreshCount = 0

    init(card: AccountCard, descriptors: [MetricDescriptor], answer: @escaping @MainActor (Int) -> Result<AccountSnapshot, RefreshFailure>) {
        self.card = card
        metricDescriptors = descriptors
        self.answer = answer
    }

    convenience init(card: AccountCard, descriptors: [MetricDescriptor], snapshot: AccountSnapshot) {
        self.init(card: card, descriptors: descriptors) { _ in .success(snapshot) }
    }

    convenience init(card: AccountCard, descriptors: [MetricDescriptor], failure: RefreshFailure) {
        self.init(card: card, descriptors: descriptors) { _ in .failure(failure) }
    }

    convenience init(card: AccountCard, descriptors: [MetricDescriptor], results: [Result<AccountSnapshot, RefreshFailure>]) {
        self.init(card: card, descriptors: descriptors) { results[min($0, results.count - 1)] }
    }

    func refresh() async -> Result<AccountSnapshot, RefreshFailure> {
        defer { refreshCount += 1 }
        return answer(refreshCount)
    }
}

extension Result where Success == AccountSnapshot, Failure == RefreshFailure {
    var failure: RefreshFailure? {
        if case .failure(let failure) = self { failure } else { nil }
    }
}

@MainActor
final class HangingProviderRuntime: DescribedRuntime {
    let card: AccountCard
    let metricDescriptors: [MetricDescriptor]
    private(set) var wasCancelled = false

    init(card: AccountCard, descriptors: [MetricDescriptor]) {
        self.card = card
        metricDescriptors = descriptors
    }

    func refresh() async -> Result<AccountSnapshot, RefreshFailure> {
        do {
            try await Task.sleep(for: .seconds(60))
        } catch {
            wasCancelled = true
        }
        return .failure(RefreshFailure(message: "hung", kind: .refused))
    }
}

extension AppContainer {
    /// Never reads the real history: the store collects from `usageHistory` or a stub that finds nothing.
    static func forTesting(
        accounts: AccountStore,
        defaults: UserDefaults,
        http: any HTTPClient = RoutingHTTPClient.signedOut,
        usageHistory: UsageHistoryStore? = nil,
        seats: SeatController? = nil,
        link: LinkStore? = nil,
        sessionList: SessionListStore? = nil,
        quotaNotifications: QuotaNotificationEvaluator = QuotaNotificationEvaluator(),
        makeRuntime: (@MainActor (Account) -> any LimitsReading)? = nil,
        antigravityUsage: @escaping AntigravityUsageSource.Usage = { _ in throw ProviderError.signInExpired(.antigravity) }
    ) -> AppContainer {
        let home = TemporaryHome()
        retainedHomes.append(home)
        return AppContainer(
            accounts: accounts,
            defaults: defaults,
            http: http,
            antigravityUsage: antigravityUsage,
            logins: .forTesting(http: http, home: home.url),
            usageHistory: usageHistory ?? UsageHistoryStore(collector: EmptyUsageCollector()),
            // Keeps its copies in memory and sees no Keychain, process or app of this Mac.
            seats: seats ?? .isolated(home: home.url),
            makeRuntime: makeRuntime,
            // Under the same temporary home, so no test can sync or list the real Claude folders.
            sessionSync: Self.sessionSyncForTesting(home: home.url),
            sessionList: sessionList ?? SessionListStore(catalog: SessionCatalog(
                sources: .standard(environment: [:], home: home.url), isProcessAlive: { _ in false }, openPaths: { [] })),
            link: link, quotaNotifications: quotaNotifications
        )
    }
}

extension ProviderLogins {
    static func forTesting(http: any HTTPClient, home: URL) -> ProviderLogins {
        ProviderLogins(http: http, antigravityCLI: { AntigravityCLI(root: home.appending(path: "Antigravity"), executable: nil) })
    }
}

extension AccountStore {
    /// Keeps the sign-ins in memory and never touches the folder of the Antigravity sign-ins.
    static func forTesting(
        defaults: UserDefaults, vault: any CredentialVault = InMemoryCredentialVault(),
        acceptProfile: @escaping @Sendable (UUID) throws -> Void = { _ in },
        removeProfile: @escaping @Sendable (UUID) throws -> Void = { _ in }, makeID: @escaping () -> UUID = { UUID() }
    ) -> AccountStore {
        AccountStore(defaults: defaults, vault: vault, acceptProfile: acceptProfile, removeProfile: removeProfile, makeID: makeID)
    }

    /// `add`, for an account the test only needs to be there.
    @discardableResult
    func added(
        kind: ProviderKind, label: String, organization: String? = nil, domain: String? = nil, credential: AccountCredential
    ) async -> Account {
        do {
            return try await add(kind: kind, label: label, organization: organization, domain: domain, credential: credential)
        } catch {
            XCTFail("\(label) could not be added: \(error.localizedDescription)")
            return Account(kind: kind, label: label)
        }
    }
}

extension AppContainer {
    static func sessionSyncForTesting(home: URL) -> SessionSyncStore {
        let paths = SessionSyncPaths.standard(home: home)
        return SessionSyncStore(engine: SessionSyncEngine(paths: paths, isClaudeRunning: { false }), paths: paths)
    }
}

/// An empty temporary stand-in for the home folder, removed when the test run ends.
final class TemporaryHome: Sendable {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-kit-home-\(UUID().uuidString)", isDirectory: true)

    init() { try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }

    deinit { try? FileManager.default.removeItem(at: url) }
}

/// Keeps the temporary homes of test containers alive until the test run ends.
@MainActor private var retainedHomes: [TemporaryHome] = []

/// A history collector that finds nothing and touches no files.
struct EmptyUsageCollector: UsageCollecting {
    func collect(timeZone: TimeZone, parts: Bool) async throws -> UsageCollection { UsageCollection(report: .empty) }
}

extension LimitsStore {
    static func forTesting(
        _ runtimes: [any DescribedRuntime],
        registry: CardRegistry? = nil,
        display: DisplaySettings? = nil,
        cache: AccountSnapshotCache? = nil,
        defaults: UserDefaults,
        now: @escaping () -> Date = Date.init,
        refreshTimeout: TimeInterval = RefreshDeadline.defaultTimeout,
        offlineRetryDelays: [TimeInterval] = []
    ) -> LimitsStore {
        LimitsStore(
            registry: registry ?? CardRegistry(cards: runtimes.map(\.card), descriptors: runtimes.flatMap(\.metricDescriptors)),
            runtimes: Dictionary(uniqueKeysWithValues: runtimes.map { ($0.card.id, $0) }),
            display: display ?? DisplaySettings(defaults: defaults),
            cache: cache ?? AccountSnapshotCache(userDefaults: defaults, storageKey: "snapshots"),
            defaults: defaults,
            now: now,
            refreshTimeout: refreshTimeout,
            offlineRetryDelays: offlineRetryDelays
        )
    }
}

final class InMemoryCredentialVault: CredentialVault, @unchecked Sendable {
    private let credentials = OSAllocatedUnfairLock(initialState: [UUID: AccountCredential]())

    func load(_ id: UUID) throws -> AccountCredential? { credentials.withLock { $0[id] } }
    func save(_ credential: AccountCredential, for id: UUID) throws { credentials.withLock { $0[id] = credential } }
    func delete(_ id: UUID) throws { credentials.withLock { $0[id] = nil } }

    func update(_ credential: AccountCredential, for id: UUID) throws {
        try credentials.withLock {
            guard $0[id] != nil else { throw CredentialVaultError.missingCredential }
            $0[id] = credential
        }
    }
}

final class FailingVault: CredentialVault, @unchecked Sendable {
    let loadError = TestSwitch<(any Error)?>(nil)
    let saveError = TestSwitch<(any Error)?>(nil)
    let updateError = TestSwitch<(any Error)?>(nil)
    let deleteError = TestSwitch<(any Error)?>(nil)
    private let stored = InMemoryCredentialVault()

    func load(_ id: UUID) throws -> AccountCredential? {
        if let error = loadError.value { throw error }
        return try stored.load(id)
    }

    func save(_ credential: AccountCredential, for id: UUID) throws {
        if let error = saveError.value { throw error }
        try stored.save(credential, for: id)
    }

    func update(_ credential: AccountCredential, for id: UUID) throws {
        if let error = updateError.value { throw error }
        try stored.update(credential, for: id)
    }

    func delete(_ id: UUID) throws {
        if let error = deleteError.value { throw error }
        try stored.delete(id)
    }
}

/// Tells which thread used it, and holds the calls named in `held` until `release()`.
final class HeldVault: CredentialVault, @unchecked Sendable {
    enum Call { case load, save, update, delete }

    let held = TestSwitch<Set<Call>>([])
    let waiting = TestSwitch(false)
    let deletes = TestSwitch(0)
    /// How many more updates fail.
    let failingUpdates = TestSwitch(0)
    let wasUsedOnTheMainThread = TestSwitch(false)
    private let gate = DispatchSemaphore(value: 0)
    private let stored = InMemoryCredentialVault()

    func release() {
        held.value = []
        gate.signal()
    }

    private func pass(_ call: Call) {
        if Thread.isMainThread { wasUsedOnTheMainThread.value = true }
        guard held.value.contains(call) else { return }
        waiting.value = true
        _ = gate.wait(timeout: .now() + 5)
        waiting.value = false
    }

    func load(_ id: UUID) throws -> AccountCredential? {
        pass(.load)
        return try stored.load(id)
    }

    func save(_ credential: AccountCredential, for id: UUID) throws {
        pass(.save)
        try stored.save(credential, for: id)
    }

    func update(_ credential: AccountCredential, for id: UUID) throws {
        pass(.update)
        if failingUpdates.value > 0 {
            failingUpdates.value -= 1
            throw URLError(.cannotWriteToFile)
        }
        try stored.update(credential, for: id)
    }

    func delete(_ id: UUID) throws {
        pass(.delete)
        deletes.value += 1
        try stored.delete(id)
    }

    /// What is stored, without going through `held`.
    func peek(_ id: UUID) throws -> AccountCredential? { try stored.load(id) }
}

/// A stored account list with a Claude account and an entry of a kind this build does not have, with a
/// field this build does not know, as a build with another provider would save it.
enum StoredAccountList {
    static let claude = Account(
        id: UUID(uuidString: "8AD3B217-0000-4000-8000-000000000000")!,
        kind: .claude,
        label: "Work",
        addedAt: Date(timeIntervalSinceReferenceDate: 0)
    )
    static let futureEntry = #"{"id":"F00DF00D-0000-4000-8000-000000000000","kind":"future-provider","label":"Future","seats":[{"id":1}],"addedAt":1}"#
    static let data = Data((#"[{"id":"8AD3B217-0000-4000-8000-000000000000","kind":"claude","label":"Work","addedAt":0},"# + futureEntry + "]").utf8)
}

@MainActor
func scrollViews(in view: NSView) -> [NSScrollView] {
    [view as? NSScrollView].compactMap { $0 } + view.subviews.flatMap(scrollViews)
}

struct HostedPopover {
    let panel: QuietMenuBarPanel
    let host: NSView
    let popover: PopoverState
    let defaults: UserDefaults
    let limitsStore: LimitsStore

    @MainActor
    func open() {
        popover.show(dashboardTab: .preferred(in: defaults))
        host.layoutSubtreeIfNeeded()
    }
}

extension QuietWindowTestCase {
    /// The popover as `StatusItemController` hosts it, on its dashboard, one Claude account of two rows
    /// per label, in an offscreen panel. Motion is on whatever the Mac's Reduce Motion setting (the CI
    /// runner image turns it on) unless `reduceMotion`, since the tests watch the slide and the morph. The caller installs a
    /// height bridge on `MenuBarPopover`, cleared when the test ends, and then calls `open()`.
    func hostPopover(accounts labels: [String], sessions: [SessionSummary] = [], reduceMotion: Bool = false) async throws -> HostedPopover {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let container = AppContainer.forTesting(accounts: store, defaults: defaults)
        for label in labels { await store.added(kind: .claude, label: label, credential: .oauth(.init(accessToken: "key"))) }
        let ids = store.accounts.map(\.cardID)
        for _ in 0..<400 where container.layout.displayGroups.count < ids.count { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(container.layout.displayGroups.count, ids.count, "the accounts never reached the dashboard")
        for id in ids {
            container.limitsStore.snapshots[id] = AccountSnapshot(
                cardID: id, displayName: "Claude", plan: "Ultra",
                lines: ["Session", "Weekly"].map {
                    .progress(label: $0, used: 30, limit: 100, format: .percent, resetsAt: Date().addingTimeInterval(3600), periodDurationMs: 5 * 3_600_000)
                }
            )
        }
        if !sessions.isEmpty {
            await container.sessionList.reload()
            container.sessionList.setOtherMacs([OtherMacSessions(isOnline: true, told: sessions.count, sessions: sessions)])
        }
        defaults.set(DashboardTab.usage.rawValue, forKey: DashboardTab.defaultKey)
        return host(container, defaults: defaults, reduceMotion: reduceMotion)
    }

    /// The popover of `container`, for the caller to `open()`.
    func host(
        _ container: AppContainer, defaults: UserDefaults, appearance: NSAppearance.Name = .aqua, reduceMotion: Bool = false
    ) -> HostedPopover {
        let hosting = NSHostingView(rootView: AnyView(
            DashboardView()
                .defaultAppStorage(defaults)
                .environment(\.reduceAnimations, reduceMotion)
                .environment(\.macName, "Example Mac")
                .environment(container)
                .environment(container.layout)
                .environment(container.popover)
                .environment(container.limitsStore)
                .environment(container.renaming)
                .environment(container.sessionList)
                .environment(\.colorScheme, appearance == .darkAqua ? .dark : .light)
        ))
        let panel = QuietMenuBarPanel(contentRect: NSRect(x: 0, y: 0, width: PanelMetrics.width, height: PanelHeightController.defaultHeight))
        panel.appearance = NSAppearance(named: appearance)
        panel.host(hosting)
        addTeardownBlock {
            MenuBarPopover.applyHeight = nil
            MenuBarPopover.clampHeight = nil
        }
        QuietTestProcess.show(panel, in: self)
        return HostedPopover(panel: panel, host: hosting, popover: container.popover, defaults: defaults, limitsStore: container.limitsStore)
    }
}

/// The lines Vision reads in an image. Accurate recognition throws `nilError` on a virtual Mac, such
/// as an Amp Mac satellite, so there the tests read with fast recognition instead.
func recognizedLines(in image: CGImage, usesLanguageCorrection: Bool = true) throws -> [String] {
    func read(_ level: VNRequestTextRecognitionLevel) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = usesLanguageCorrection
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
    do {
        return try read(.accurate)
    } catch {
        return try read(.fast)
    }
}

extension XCTestCase {
    func isolatedDefaults() -> UserDefaults {
        let suite = "\(type(of: self)).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }
}

/// A response the test holds open until it calls `release()`.
actor HeldResponse {
    private var released = false
    private var held: [CheckedContinuation<Void, Never>] = []
    private var arrived = false
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func hold() async {
        arrived = true
        for waiter in arrivalWaiters { waiter.resume() }
        arrivalWaiters = []
        guard !released else { return }
        await withCheckedContinuation { held.append($0) }
    }

    func waitUntilHeld() async {
        guard !arrived else { return }
        await withCheckedContinuation { arrivalWaiters.append($0) }
    }

    func release() {
        released = true
        for continuation in held { continuation.resume() }
        held = []
    }
}
