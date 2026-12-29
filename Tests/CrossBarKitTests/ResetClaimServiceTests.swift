import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class ResetClaimServiceTests: XCTestCase {
    @MainActor
    private final class Recorder {
        var refreshes = 0
    }

    private func makeService(
        outcome: ResetClaimOutcome,
        refreshOutcomes: [RefreshOutcome] = [.refreshed],
        recorder: Recorder,
        refreshed: XCTestExpectation
    ) -> ResetClaimService {
        ResetClaimService(
            accountID: "codex@test",
            items: [],
            claimReset: { _, _ in outcome },
            refreshAccount: {
                defer { recorder.refreshes += 1; refreshed.fulfill() }
                return refreshOutcomes[min(recorder.refreshes, refreshOutcomes.count - 1)]
            }
        )
    }

    func testClaimRefreshesTheAccountUnlessItFailed() async {
        let outcomes: [ResetClaimOutcome] = [
            .success, .nothingToReset, .noCredit, .unconfirmed, .unavailableNow(until: nil), .failed(.connection)
        ]
        for outcome in outcomes {
            let recorder = Recorder()
            let failed = outcome == .failed(.connection)
            let refreshed = expectation(description: "the post-claim refresh after \(outcome)")
            refreshed.isInverted = failed
            let service = makeService(outcome: outcome, recorder: recorder, refreshed: refreshed)

            let result = await service.claim(Self.credit(expiringAt: Date()), requestID: "redeem-1")

            XCTAssertEqual(result, outcome)
            await fulfillment(of: [refreshed], timeout: failed ? 0.1 : 5)
            XCTAssertEqual(recorder.refreshes, failed ? 0 : 1, "\(outcome)")
        }
    }

    func testThePostClaimRefreshRunsOnceWhateverItReturns() async {
        for refresh in [RefreshOutcome.skipped, .failed, .backedOff] {
            let recorder = Recorder()
            let refreshed = expectation(description: "the post-claim refresh answering \(refresh)")
            let service = makeService(outcome: .success, refreshOutcomes: [refresh], recorder: recorder, refreshed: refreshed)

            _ = await service.claim(Self.credit(expiringAt: Date()), requestID: "redeem-1")

            await fulfillment(of: [refreshed], timeout: 5)
            XCTAssertEqual(recorder.refreshes, 1, "\(refresh)")
        }
    }

    func testOnlyClaudeCodexAndZAIAccountsGetAClaimService() {
        for kind in ProviderKind.allCases {
            let runtime = AccountRuntime(account: Account(kind: kind, label: "Work"), vault: InMemoryCredentialVault())
            let service = runtime.resetClaimService { .refreshed }
            switch kind {
            case .claude, .codex, .zai:
                XCTAssertEqual(service?.accountID, runtime.account.cardID)
                XCTAssertEqual(service?.items, [], "nothing to list before the first reset read")
            case .amp, .cursor, .antigravity, .copilot, .devin, .grok, .muse, .ollama, .opencodeGo, .openrouter, .vercel, .capy:
                XCTAssertNil(service, kind.rawValue)
            }
        }
    }

    func testContainerServesTheCardsClaimAndForcesItsRefreshPastTheBackoff() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let http = RoutingHTTPClient { _ in .json("", status: 500) }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let codex = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "key")))
        var backedOff = false
        for _ in 0..<200 where !backedOff {
            backedOff = await container.limitsStore.refresh(cardID: codex.cardID) == .backedOff
            if !backedOff { try await Task.sleep(for: .milliseconds(5)) }
        }
        XCTAssertTrue(backedOff, "the account's failed refresh puts it in the failure backoff")
        XCTAssertNil(container.resetClaim(for: "codex@missing"))

        let service = try XCTUnwrap(container.resetClaim(for: codex.cardID))
        XCTAssertEqual(service.accountID, codex.cardID)
        let before = http.requests.count
        let refresh = await service.refreshAccount()
        XCTAssertEqual(refresh, .failed, "the post-claim refresh runs despite the backoff")
        XCTAssertGreaterThan(http.requests.count, before)
    }

    func testChatGPTCreditsListAsFullResetsWhateverTheirType() {
        let runtime = AccountRuntime(account: Account(kind: .codex, label: "Work"), vault: InMemoryCredentialVault())
        let expiries = [Date(timeIntervalSince1970: 1_800_000_000), Date(timeIntervalSince1970: 1_800_100_000)]
        let items = runtime.resetClaimService(expiries: expiries) { .refreshed }?.items ?? []
        XCTAssertEqual(items.map(\.kind), [.full, .full])
        XCTAssertEqual(items.map(\.claim), expiries.map(ResetClaimRef.codexCredit))
        XCTAssertTrue(items.allSatisfy(\.usable))
    }

    private static func credit(expiringAt expiry: Date) -> ResetItem {
        ResetItem(kind: .full, expiresAt: expiry, claim: .codexCredit(expiry))
    }

    func testErrorsMapToTheAdviceTheMessageGives() {
        XCTAssertEqual(ResetClaimFailure(ProviderError.signInExpired(.claude)), .signInExpired)
        XCTAssertEqual(ResetClaimFailure(ProviderError.signInExpired(.codex)), .signInExpired)
        XCTAssertEqual(ResetClaimFailure(URLError(.timedOut)), .connection)
        XCTAssertEqual(ResetClaimFailure(ProviderError.connectionFailed), .connection)
        XCTAssertEqual(ResetClaimFailure(ProviderError.requestFailed(500)), .refused)
    }

    func testCodexClaimRereadsTheUsageAndTheResetCountAtOnce() async throws {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let http = Self.codexHTTP(expiry: expiry, claimed: TestSwitch(false))
        let runtime = try makeCodexRuntime(http: http)
        let defaults = isolatedDefaults()
        let store = LimitsStore.forTesting([runtime], defaults: defaults)
        let descriptor = try XCTUnwrap(runtime.metricDescriptors.first { $0.sample.showsResetExpiries })
        await store.refreshAll()
        XCTAssertEqual(store.data(for: descriptor).unboundedDetail, "1 available")
        XCTAssertEqual(store.data(for: descriptor).expiriesAt, [expiry])

        let refreshed = expectation(description: "the post-claim refresh")
        let service = try XCTUnwrap(runtime.resetClaimService {
            defer { refreshed.fulfill() }
            return await store.refresh(cardID: runtime.card.id, force: true)
        })
        let sentBefore = http.requests.count
        let outcome = await service.claim(Self.credit(expiringAt: expiry), requestID: "redeem-1")
        await fulfillment(of: [refreshed], timeout: 1)

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(
            http.requests.dropFirst(sentBefore).map(\.url),
            [CodexUsageClient.resetCreditsURL, CodexUsageClient.consumeResetCreditURL, CodexUsageClient.usageURL, CodexUsageClient.resetCreditsURL]
        )
        XCTAssertEqual(store.data(for: descriptor).unboundedDetail, "0 available")
        XCTAssertEqual(store.data(for: descriptor).expiriesAt, [])
    }

    func testACodexClaimReturnsBeforeItsRefreshRuns() async throws {
        let expiry = Date(timeIntervalSince1970: 1_800_000_000)
        let runtime = try makeCodexRuntime(http: Self.codexHTTP(expiry: expiry, claimed: TestSwitch(false)))
        let recorder = Recorder()
        let gate = Gate()
        let refreshed = expectation(description: "the post-claim refresh")
        let service = try XCTUnwrap(runtime.resetClaimService {
            await gate.wait()
            recorder.refreshes += 1
            refreshed.fulfill()
            return .refreshed
        })

        let outcome = await service.claim(Self.credit(expiringAt: expiry), requestID: "redeem-1")

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(recorder.refreshes, 0, "the claim's result shows before the refresh drops the spent row")
        gate.open()
        await fulfillment(of: [refreshed], timeout: 5)
        XCTAssertEqual(recorder.refreshes, 1)
    }

    @MainActor
    private final class Gate {
        private var isOpen = false
        private var waiting: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiting = $0 }
        }

        func open() {
            isOpen = true
            waiting?.resume()
            waiting = nil
        }
    }

    private func makeCodexRuntime(http: RoutingHTTPClient) throws -> AccountRuntime {
        let account = Account(kind: .codex, label: "Work")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(OAuthTokens(accessToken: "token")), for: account.id)
        return AccountRuntime(account: account, vault: vault, http: http)
    }

    private static func codexHTTP(expiry: Date, claimed: TestSwitch<Bool>) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            let available = claimed.value ? 0 : 1
            switch request.url {
            case CodexUsageClient.usageURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                    #"{"rate_limit_reset_credits":{"available_count":\#(available)}}"#.utf8))
            case CodexUsageClient.resetCreditsURL:
                let credit = #"{"id":"RateLimitResetCredit_1","status":"available","expires_at":"\#(CrossBarISO8601.string(from: expiry))"}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(
                    #"{"available_count":\#(available),"credits":[\#(available == 1 ? credit : "")]}"#.utf8))
            case CodexUsageClient.consumeResetCreditURL:
                claimed.value = true
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"code":"reset"}"#.utf8))
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
    }
}
