import Foundation
import XCTest
@testable import CrossBarAccounts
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
            let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { clock.now })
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

    /// The first pass after a relaunch: the usage read answers, the plan read doesn't.
    func testAFailedFirstPlanReadKeepsTheSavedPlan() async throws {
        let signIn = AccountCredential.oauth(OAuthTokens(accessToken: "token", extras: [OpenCodeLogin.orgKey: "wrk_01"]))
        let cases: [(kind: ProviderKind, credential: AccountCredential, path: String, usage: HTTPResponse)] = [
            (.grok, signIn, GrokUsageClient.creditsConfigURL.path, .json(#"{"error":"no personal team"}"#, status: 412)),
            (.opencodeGo, signIn, OpenCodeUsageClient.usageURL.path, .json(#"{"usage":{"rolling":{"percent":1,"resetsAt":"2027-01-01T00:00:00Z"},"weekly":{"percent":1,"resetsAt":"2027-01-01T00:00:00Z"},"monthly":{"percent":1,"resetsAt":"2027-01-01T00:00:00Z"}}}"#, status: 200)),
            (.ollama, .apiKey("key"), OllamaUsageClient.balancePath, .json(OllamaFreePlanTests.balance, status: 200)),
            (.zai, .apiKey("key"), ZAIUsageClient.quotaURL.path, .json(#"{"data":{"limits":[]}}"#, status: 200)),
            (.cursor, signIn, CursorUsageClient.usageURL.path, .json(#"{"planUsage":{"totalPercentUsed":1,"limit":100,"remaining":99}}"#, status: 200))
        ]
        let failures: [HTTPResponse] = [.json("{}", status: 503), .json("{}", status: 200)]
        for (entry, failure) in cases.flatMap({ entry in failures.map { (entry, $0) } }) {
            let account = Account(kind: entry.kind, label: entry.kind.displayName)
            let vault = InMemoryCredentialVault()
            try vault.save(entry.credential, for: account.id)
            let http = RoutingHTTPClient { request in
                request.url.path == entry.path ? entry.usage : failure
            }
            let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { [start] in start })
            runtime.restore(AccountSnapshot(card: runtime.card, plan: "Saved", lines: []))

            let snapshot = try await runtime.refresh().get()

            XCTAssertEqual(snapshot.plan, "Saved", "\(entry.kind.displayName), HTTP \(failure.statusCode)")
        }
    }

    /// Whether a Cursor account is merged comes from the plan read alone, so a failed first one is not an answer.
    func testAFailedFirstCursorPlanReadIsAskedAgainNextPass() async throws {
        let reads = TestSwitch(0)
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case CursorUsageClient.usageURL.path:
                return .json(#"{"planUsage":{"totalPercentUsed":1,"limit":100,"remaining":99}}"#)
            case CursorUsageClient.planURL.path:
                reads.value += 1
                return reads.value == 1 ? .json("{}", status: 503) : .json(#"{"isMerged":true,"planInfo":{"planName":"Ultra"}}"#)
            default:
                return .json("{}", status: 404)
            }
        }
        let account = Account(kind: .cursor, label: "Cursor")
        let vault = InMemoryCredentialVault()
        try vault.save(.oauth(OAuthTokens(accessToken: "token")), for: account.id)
        let clock = TestClock(start)
        let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { clock.now })
        _ = try await runtime.refresh().get()
        clock.set(start.addingTimeInterval(RefreshSetting.interval))
        _ = try await runtime.refresh().get()

        XCTAssertEqual(reads.value, 2)
        XCTAssertTrue(http.requests.contains { $0.url == CursorUsageClient.complatCreditBalanceURL }, "a merged account's balance is read")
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
        let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { clock.now })
        let store = LimitsStore.forTesting([runtime], defaults: isolatedDefaults(), now: { clock.now })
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
        let runtime = AccountRuntime(account: account, vault: vault, http: http, now: { clock.now })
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
