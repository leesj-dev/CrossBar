import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class OpenRouterUsageMapperTests: XCTestCase {
    private let thursday = ISO8601DateFormatter().date(from: "2026-10-29T11:00:00Z")!

    private func body(_ text: String) -> Data { Data(text.utf8) }

    private func date(_ text: String) -> Date? { ISO8601DateFormatter().date(from: text) }

    private func keyLimit(_ fields: String) throws -> MetricLine? {
        let text = #"{"data":{"is_management_key":false,"usage_daily":0,"usage_weekly":0,"usage_monthly":0,"# + fields + "}}"
        return try OpenRouterUsageMapper.key(body(text), now: thursday).lines.first { $0.label == "Key Limit" }
    }

    func testAKeyResponseMissingWhatTheCardNeedsIsInvalid() {
        let malformed = [
            #"{"data":{"usage_daily":1.5,"usage_weekly":4,"usage_monthly":12}}"#,
            #"{"data":{"is_management_key":false,"usage_daily":1.5,"usage_weekly":4,"usage_monthly":12,"limit":10,"limit_remaining":null}}"#,
            #"{"error":{"code":500,"message":"Internal Server Error"}}"#
        ]
        for text in malformed {
            XCTAssertThrowsError(try OpenRouterUsageMapper.key(body(text)), text) {
                XCTAssertEqual($0 as? ProviderError, .invalidResponse, text)
            }
        }
    }

    func testAKeyLimitWithoutAResetHasNoResetAndNoLimitHasNoRow() throws {
        XCTAssertEqual(try keyLimit(#""limit":10,"limit_remaining":7.5,"limit_reset":null"#), .progress(
            label: "Key Limit", used: 2.5, limit: 10, format: .dollars, resetsAt: nil, periodDurationMs: nil
        ))
        XCTAssertNil(try keyLimit(#""limit":null,"limit_remaining":null,"limit_reset":null"#))
    }

    /// `total_credits` is every credit ever bought, not a limit, so the credits show as a balance and never as a meter.
    func testCreditsShowOnlyTheBalance() throws {
        XCTAssertEqual(try OpenRouterUsageMapper.creditsLines(body(#"{"data":{"total_credits":10,"total_usage":12.5}}"#)), [
            .values(label: "Balance", values: [MetricValue(number: 0, kind: .dollars)])
        ])
        XCTAssertThrowsError(try OpenRouterUsageMapper.creditsLines(body(#"{"data":{"total_credits":100}}"#)))
    }
}
