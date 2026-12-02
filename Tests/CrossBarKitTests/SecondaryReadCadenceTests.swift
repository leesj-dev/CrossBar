import Foundation
import XCTest
@testable import CrossBarKit

@MainActor
final class SecondaryReadCadenceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testCodexReadsResetCreditsHourly() async throws {
        let counts = try await hourOfRefreshes(.codex, credential: .oauth(OAuthTokens(accessToken: "token"))) { _ in
            .json(#"{"rate_limit":{}}"#)
        }
        XCTAssertEqual(counts.perHour[CodexUsageClient.usageURL.path], 12)
        XCTAssertEqual(counts.perHour[CodexUsageClient.resetCreditsURL.path], 1)
        XCTAssertEqual(counts.total, 13)
        XCTAssertEqual(counts.nextHour[CodexUsageClient.resetCreditsURL.path], 1, "read again once the hour is up")
    }

    func testTheLiveResetCountWinsOverTheHourlyListAndKeepsItsExpiriesOnlyWhileTheyAgree() async throws {
        let expiry = CrossBarISO8601.string(from: start.addingTimeInterval(3 * 86_400))
        let cases: [(name: String, dedicated: Int, live: Int, expiries: Int)] = [
            ("spent outside CrossBar", 1, 0, 0),
            ("granted since the hourly read", 0, 1, 0),
            ("unchanged", 1, 1, 1)
        ]
        for entry in cases {
            let account = Account(kind: .codex, label: "Work")
            let vault = InMemoryCredentialVault()
            try vault.save(.oauth(OAuthTokens(accessToken: "token")), for: account.id)
            let live = TestSwitch(entry.dedicated)
            let http = RoutingHTTPClient { request in
                switch request.url {
                case CodexUsageClient.resetCreditsURL:
                    let credits = entry.dedicated > 0 ? #"{"id":"RateLimitResetCredit_1","status":"available","expires_at":"\#(expiry)"}"# : ""
                    return .json(#"{"available_count":\#(entry.dedicated),"credits":[\#(credits)]}"#)
                default:
                    return .json(#"{"rate_limit":{},"rate_limit_reset_credits":{"available_count":\#(live.value)}}"#)
                }
            }
            let clock = TestClock(start)
            let runtime = AccountProviderRuntime(account: account, vault: vault, http: http, now: { clock.now })
            _ = await runtime.refresh()
            live.value = entry.live
            clock.set(start.addingTimeInterval(RefreshSetting.interval))
            let snapshot = try await runtime.refresh().get()

            guard case .values(_, let values, let expiries)? = snapshot.lines.first(where: { $0.label == "Rate Limit Resets" }) else {
                return XCTFail("\(entry.name): no resets row")
            }
            XCTAssertEqual(values, [MetricValue(number: Double(entry.live), kind: .count, label: "available")], entry.name)
            XCTAssertEqual(expiries.count, entry.expiries, entry.name)
            XCTAssertEqual(http.requests.count { $0.url == CodexUsageClient.resetCreditsURL }, 1, "\(entry.name): the list is read once an hour")
        }
    }

    func testAForcedRefreshAsksTheHourlyReadsAgain() async throws {
        let codex = try await passThenForcedRefresh(.codex) { _ in .json(#"{"rate_limit":{}}"#) }
        XCTAssertEqual(codex.map { $0[CodexUsageClient.resetCreditsURL.path] }, [1, 2])
    }

    private func passThenForcedRefresh(
        _ kind: ProviderKind,
        credential: AccountCredential = .oauth(OAuthTokens(accessToken: "token")),
        handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse
    ) async throws -> [[String: Int]] {
        let account = Account(kind: kind, label: kind.displayName)
        let vault = InMemoryCredentialVault()
        try vault.save(credential, for: account.id)
        let http = RoutingHTTPClient { handler($0) }
        let clock = TestClock(start)
        let runtime = AccountProviderRuntime(account: account, vault: vault, http: http, now: { clock.now })
        let store = WidgetDataStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })
        func counts() -> [String: Int] {
            http.requests.reduce(into: [:]) { $0[$1.url.path, default: 0] += 1 }
        }
        await store.refreshAll()
        clock.set(start.addingTimeInterval(RefreshSetting.interval))
        await store.refreshAll()
        let scheduled = counts()
        clock.set(start.addingTimeInterval(RefreshSetting.interval + 60))
        await store.refreshAll(force: true)
        return [scheduled, counts()]
    }

    private struct Counts {
        var perHour: [String: Int]
        var total: Int
        var nextHour: [String: Int]
        var lastPlan: String?
    }

    private func hourOfRefreshes(
        _ kind: ProviderKind,
        credential: AccountCredential,
        handler: @escaping @Sendable (HTTPRequest) -> HTTPResponse
    ) async throws -> Counts {
        let account = Account(kind: kind, label: kind.displayName)
        let vault = InMemoryCredentialVault()
        try vault.save(credential, for: account.id)
        let http = RoutingHTTPClient { handler($0) }
        let clock = TestClock(start)
        let runtime = AccountProviderRuntime(account: account, vault: vault, http: http, now: { clock.now })
        var lastPlan: String?
        for pass in 0..<12 {
            clock.set(start.addingTimeInterval(TimeInterval(pass) * RefreshSetting.interval))
            lastPlan = (try? await runtime.refresh().get())?.plan
        }
        let hour = http.requests
        clock.set(start.addingTimeInterval(RefreshSetting.secondaryReadInterval))
        _ = await runtime.refresh()
        let next = http.requests.dropFirst(hour.count)
        func byPath(_ requests: some Sequence<HTTPRequest>) -> [String: Int] {
            requests.reduce(into: [:]) { $0[$1.url.path, default: 0] += 1 }
        }
        return Counts(perHour: byPath(hour), total: hour.count, nextHour: byPath(next), lastPlan: lastPlan)
    }
}
