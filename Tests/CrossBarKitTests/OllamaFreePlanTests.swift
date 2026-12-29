import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// A free ollama.com account: no allowance, no session or weekly limits, no purchased credits, no usage.
@MainActor
final class OllamaFreePlanTests: XCTestCase {
    nonisolated private static let now = Date(timeIntervalSince1970: 1_793_392_200)
    nonisolated static let account = #"{"ID":"u1","Email":"free@example.com","Name":"free","Plan":"free"}"#
    nonisolated static let balance = #"{"included":{"balance_usd":0,"allowance_usd":0,"period":{"from":"2026-10-14T00:00:00Z","until":"2026-11-14T00:00:00Z"}},"purchased":{"balance_usd":0}}"#

    nonisolated static func route(balance: String) -> @Sendable (HTTPRequest) async throws -> HTTPResponse {
        { request in
            switch request.url.path {
            case OllamaUsageClient.balancePath: HTTPResponse(statusCode: 200, headers: [:], body: Data(balance.utf8))
            default: HTTPResponse(statusCode: 200, headers: [:], body: Data(account.utf8))
            }
        }
    }

    private func refresh(balance: String) async throws -> (LimitsStore, AccountRuntime) {
        let account = Account(kind: .ollama, label: "free@example.com")
        let vault = InMemoryCredentialVault()
        try vault.save(.apiKey("ollama-key"), for: account.id)
        let clock = TestClock(Self.now)
        let runtime = AccountRuntime(account: account, vault: vault, http: RoutingHTTPClient(handler: Self.route(balance: balance)),
                                     now: { clock.now })
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })
        _ = await store.refresh(cardID: runtime.card.id, force: true)
        return (store, runtime)
    }

    func testAFreeAccountRefreshesWithAZeroBalanceZeroUsageAndNoMonthlyRow() async throws {
        let (store, runtime) = try await refresh(balance: Self.balance)

        XCTAssertNil(store.errorMessage(for: runtime.card.id))
        XCTAssertEqual(store.plan(for: runtime.card.id), "Free")
        var shown: [String: String] = [:]
        for descriptor in runtime.metricDescriptors {
            let data = store.data(for: descriptor)
            if data.hasData { shown[descriptor.key] = data.unboundedDetail }
        }
        XCTAssertEqual(shown, [
            "purchasedCredits": "$0 left"
        ], "a $0 allowance is no monthly allowance; the balance shows at 0")
    }

    func testABalanceBodyWithoutAnIncludedObjectIsStillInvalid() async throws {
        for body in [#"{"purchased":{"balance_usd":0}}"#, #"{"ok":true}"#, "[]"] {
            let (store, runtime) = try await refresh(balance: body)
            XCTAssertEqual(store.errorMessage(for: runtime.card.id), ProviderError.invalidResponse.localizedDescription, body)
        }
    }
}
