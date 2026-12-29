import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class LimitsEnvelopeTests: XCTestCase {
    private let fetchedAt = CrossBarISO8601.date(from: "2026-07-13T01:39:30.000Z")!
    private let generatedAt = CrossBarISO8601.date(from: "2026-07-13T01:40:00.000Z")!

    private static let documentedExample = """
    {
      "schema": "crossbar.limits.v2",
      "generatedAt": "2026-07-13T01:40:00.000Z",
      "providers": {
        "codex": {
          "displayName": "ChatGPT · Work",
          "plan": "Pro 200",
          "fetchedAt": "2026-07-13T01:39:30.000Z",
          "expiresAt": "2026-07-13T01:49:30.000Z",
          "stale": false,
          "resources": {
            "session": {
              "kind": "consumption",
              "unit": "percent",
              "used": 42,
              "limit": 100,
              "remaining": 58,
              "utilization": 0.42,
              "resetsAt": "2026-07-13T06:00:00.000Z",
              "windowSeconds": 18000
            },
            "credits": {
              "kind": "balance",
              "unit": "credits",
              "available": 821
            }
          }
        }
      }
    }
    """

    private func json(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func input(_ card: AccountCard, snapshot: AccountSnapshot, descriptors: [MetricDescriptor]) -> LimitsEnvelope.Input {
        LimitsEnvelope.Input(
            registry: CardRegistry(cards: [card], descriptors: descriptors),
            refreshInterval: 300,
            snapshots: [card.id: snapshot],
            generatedAt: generatedAt
        )
    }

    private func limitResource(
        _ key: String,
        of card: AccountCard,
        snapshot: AccountSnapshot,
        descriptors: [MetricDescriptor]
    ) throws -> [String: Any] {
        let root = try json(LimitsEnvelope.encode(input(card, snapshot: snapshot, descriptors: descriptors)))
        let entry = try XCTUnwrap((root["providers"] as? [String: Any])?[card.id] as? [String: Any])
        return try XCTUnwrap((entry["resources"] as? [String: Any])?[key] as? [String: Any])
    }

    /// Everything but the new field stays as it was, and an account whose key isn't known has no field at all.
    func testTheAccountKeyIsAddedToItsEntryOnly() throws {
        let card = AccountCard(id: "codex@1a2b3c4d", kind: .codex)
        let snapshot = AccountSnapshot(cardID: card.id, displayName: "ChatGPT", lines: [], refreshedAt: fetchedAt)
        var input = input(card, snapshot: snapshot, descriptors: [])
        let without = try json(LimitsEnvelope.encode(input))
        input.accountKeys = [card.id: AccountKey(rawValue: "codex:0123456789abcdef"), "codex@other": AccountKey(rawValue: "codex:x")]
        var with = try json(LimitsEnvelope.encode(input))

        var providers = try XCTUnwrap(with["providers"] as? [String: [String: Any]])
        XCTAssertEqual(providers[card.id]?.removeValue(forKey: "accountKey") as? String, "codex:0123456789abcdef")
        with["providers"] = providers
        XCTAssertEqual(with as NSDictionary, without as NSDictionary)
    }

    @MainActor
    func testEnvelopeMatchesTheDocumentedExample() throws {
        let account = Account(kind: .codex, label: "Work")
        let snapshot = AccountSnapshot(
            cardID: account.cardID,
            displayName: "ChatGPT",
            plan: "Pro 200",
            lines: [
                .progress(label: "Session", used: 42, limit: 100, format: .percent,
                          resetsAt: CrossBarISO8601.date(from: "2026-07-13T06:00:00.000Z"),
                          periodDurationMs: 18_000_000),
                .values(label: "Credits", values: CodexUsageMapper.creditValues(remaining: 821.6)),
                .badge(label: "Pay as you go", text: "2500 cap")
            ],
            refreshedAt: fetchedAt
        )
        let descriptors = account.metricDescriptors
        let card = AccountCard(account: account)
        var request = input(card, snapshot: snapshot, descriptors: descriptors)
        // The phone page is told the app's names for the same limits; the document above has none.
        XCTAssertEqual(
            LimitsEnvelope.titles(of: snapshot, descriptors: descriptors), ["session": "Session", "credits": "Extra Usage"])
        var renamed = snapshot
        renamed.lineTitles = ["Session": "Renamed"]
        XCTAssertEqual(
            LimitsEnvelope.titles(of: renamed, descriptors: descriptors), ["session": "Renamed", "credits": "Extra Usage"])
        let actual = try json(LimitsEnvelope.encode(request))
        let expected = try json(Data(
            Self.documentedExample.replacingOccurrences(of: "\"codex\": {", with: "\"\(account.cardID)\": {").utf8
        ))

        XCTAssertEqual(actual as NSDictionary, expected as NSDictionary)

        request.generatedAt = fetchedAt.addingTimeInterval(600)
        let expired = try json(LimitsEnvelope.encode(request))
        let entries = try XCTUnwrap(expired["providers"] as? [String: [String: Any]])
        XCTAssertEqual(entries[account.cardID]?["stale"] as? Bool, true)
    }

    func testCardWithoutSnapshotHasNoEntryAndTheEnvelopeHasOnlyFilledKeys() throws {
        let input = LimitsEnvelope.Input(
            registry: CardRegistry(cards: [AccountCard(id: "codex@ab12cd34", kind: .codex)], descriptors: []),
            refreshInterval: 300,
            snapshots: [:],
            generatedAt: generatedAt
        )
        let pending = try json(LimitsEnvelope.encode(input))
        XCTAssertTrue((pending["providers"] as? [String: Any])?.isEmpty == true)
        XCTAssertEqual(Set(pending.keys), ["schema", "generatedAt", "providers"])
    }

    func testProvidersPrintInTheRequestedOrderAndOnlyThoseRequested() throws {
        let cards = ["claude@2", "claude@1"].map { AccountCard(id: $0, kind: .claude) }
        let weekly = cards.map {
            MetricDescriptor.percent(key: "weekly", card: $0, title: "Weekly").exportingLimit("weekly", unit: "percent")
        }
        func snapshot(_ id: String) -> AccountSnapshot {
            AccountSnapshot(cardID: id, displayName: "Z.ai",
                            lines: [.progress(label: "Weekly", used: 1, limit: 100, format: .percent)],
                            refreshedAt: fetchedAt)
        }
        let input = LimitsEnvelope.Input(
            registry: CardRegistry(cards: cards, descriptors: weekly),
            refreshInterval: 300,
            snapshots: ["claude@1": snapshot("claude@1"), "claude@2": snapshot("claude@2"), "claude@3": snapshot("claude@3")],
            generatedAt: generatedAt
        )

        let root = try json(LimitsEnvelope.encode(input))
        XCTAssertEqual((root["providers"] as? [String: Any]).map { Set($0.keys) } ?? [], ["claude@1", "claude@2"])
    }

    func testFlexibleConsumptionExportsUncappedValueWithoutInventingLimit() throws {
        let card = AccountCard(id: "claude", kind: .claude)
        let extra = MetricDescriptor.boundedDollars(
            key: "extra", card: card, title: "Extra Usage",
            metricLabel: "Extra usage spent", limit: 100
        ).exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars))
        let snapshot = AccountSnapshot(
            cardID: "claude",
            displayName: "Claude",
            lines: [.values(label: "Extra usage spent", values: [MetricValue(number: 12.5, kind: .dollars)])],
            refreshedAt: fetchedAt
        )
        let resource = try limitResource("extraUsage", of: card, snapshot: snapshot, descriptors: [extra])

        XCTAssertEqual(resource["used"] as? Double, 12.5)
        XCTAssertEqual(resource["unit"] as? String, "usd")
        XCTAssertNil(resource["limit"])
        XCTAssertNil(resource["remaining"])
        XCTAssertNil(resource["utilization"])
    }

    func testClaudeExtraUsageExportsItsBillingCurrencyAsTheUnit() throws {
        let card = AccountCard(id: "claude", kind: .claude)
        let extra = MetricDescriptor.boundedDollars(
            key: "extra", card: card, title: "Extra Usage",
            metricLabel: "Extra usage spent", limit: 100
        ).exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars))
        func unit(_ line: MetricLine) throws -> String? {
            let snapshot = AccountSnapshot(cardID: "claude", displayName: "Claude", lines: [line], refreshedAt: fetchedAt)
            return try limitResource("extraUsage", of: card, snapshot: snapshot, descriptors: [extra])["unit"] as? String
        }

        XCTAssertEqual(try unit(.progress(label: "Extra usage spent", used: 12.34, limit: 50, format: .currency(code: "EUR"))), "eur")
        XCTAssertEqual(try unit(.values(label: "Extra usage spent",
                                        values: [MetricValue(number: 15, kind: .dollars, currencyCode: "EUR")])), "eur")
    }

    func testProgressResourceUnitFollowsRuntimeMetricFormat() throws {
        let card = AccountCard(id: "claude", kind: .claude)
        let total = MetricDescriptor.percent(
            key: "usage", card: card, title: "Total Usage", metricLabel: "Total usage"
        ).exportingLimit("totalUsage", unit: "percent")
        let snapshot = AccountSnapshot(
            cardID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Total usage", used: 37, limit: 750, format: .count(suffix: "requests"))],
            refreshedAt: fetchedAt
        )
        let resource = try limitResource("totalUsage", of: card, snapshot: snapshot, descriptors: [total])

        XCTAssertEqual(resource["unit"] as? String, "requests")
        XCTAssertEqual(resource["used"] as? Double, 37)
        XCTAssertEqual(resource["limit"] as? Double, 750)
    }

    @MainActor
    func testAReportedZeroCodexBalanceIsExported() throws {
        let account = Account(kind: .codex, label: "ChatGPT")
        let card = AccountCard(account: account)
        let usage = try CodexUsageMapper.mapUsageResponse(
            HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"credits":{"balance":"0"}}"#.utf8))
        )
        let resource = try limitResource(
            "credits", of: card, snapshot: AccountSnapshot(card: card, plan: usage.plan, lines: usage.lines),
            descriptors: account.metricDescriptors
        )
        XCTAssertEqual(resource["available"] as? Double, 0)
    }

    @MainActor
    func testResetExpiriesPrintSortedAsISO8601() throws {
        let account = Account(kind: .claude, label: "Claude")
        let descriptors = account.metricDescriptors
        let later = CrossBarISO8601.date(from: "2026-07-20T01:39:30.000Z")!
        let sooner = CrossBarISO8601.date(from: "2026-07-14T01:39:30.000Z")!
        let snapshot = AccountSnapshot(
            cardID: account.cardID,
            displayName: "Claude",
            lines: [.values(label: "Rate Limit Resets",
                            values: [MetricValue(number: 2, kind: .count, label: "available")],
                            expiriesAt: [later, sooner])],
            refreshedAt: fetchedAt
        )
        let resource = try limitResource(
            "rateLimitResets", of: AccountCard(account: account), snapshot: snapshot, descriptors: descriptors
        )

        XCTAssertEqual(resource["kind"] as? String, "balance")
        XCTAssertEqual(resource["unit"] as? String, "resets")
        XCTAssertEqual(resource["available"] as? Double, 2)
        XCTAssertEqual(resource["expiresAt"] as? [String], ["2026-07-14T01:39:30.000Z", "2026-07-20T01:39:30.000Z"])
    }

    @MainActor
    func testEveryProviderKindDeclaresTheDocumentedResourceKeys() {
        let actual = Dictionary(uniqueKeysWithValues: ProviderKind.allCases.map { kind in
            let descriptors = Account(kind: kind, label: kind.displayName).metricDescriptors
            return (kind.rawValue, Set(descriptors.flatMap(\.limitResources).map(\.key)))
        })
        let expected: [String: Set<String>] = [
            "claude": ["session", "weekly", "sonnet", "fable", "extraUsage", "rateLimitResets"],
            "codex": ["session", "weekly", "spark", "sparkWeekly", "credits", "rateLimitResets"],
            "cursor": ["totalUsage", "grokBot", "autoUsage", "apiUsage", "onDemand", "requests", "credits"],
            "amp": ["agentUsage", "orbHours", "free", "credits"],
            "antigravity": ["geminiSession", "geminiWeekly", "argonWeekly", "nonGeminiSession", "nonGeminiWeekly"],
            "capy": ["credits", "reviewCredits", "machineMinutes"],
            "copilot": ["premiumCredits", "extraUsage", "chat", "completions"],
            "devin": ["daily", "weekly", "extraUsageBalance"],
            "grok": ["weekly"],
            "muse": ["session", "weekly"],
            "ollama": ["session", "weekly", "monthly", "purchasedCredits"],
            "opencode": ["session", "weekly", "monthly"],
            "openrouter": ["balance", "keyLimit"],
            "vercel": ["session", "monthly", "credits"],
            "zai": ["session", "weekly", "webSearches", "rateLimitResets"]
        ]

        XCTAssertEqual(actual, expected)
        let organization = Account(kind: .copilot, label: "acme", organization: "acme").metricDescriptors
        XCTAssertEqual(Set(organization.flatMap(\.limitResources).map(\.key)), ["orgCredits", "orgSpend"])
    }
}
