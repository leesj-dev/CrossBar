import Foundation
import XCTest
@testable import CrossBarUsage

final class HarnessCodableTests: XCTestCase {
    func test_tokenCountsRoundTripWithoutDerivedFields() throws {
        let tokens = TokenCounts(input: 1, output: 2, cacheRead: 3, cacheWrite: 4)
        let data = try JSONEncoder().encode(tokens)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("isZero"))
        XCTAssertFalse(text.contains("total"))
        XCTAssertEqual(try JSONDecoder().decode(TokenCounts.self, from: data), tokens)
    }

    func test_usageEventRoundTrips() throws {
        let event = UsageEvent(
            id: String(repeating: "ab", count: 32), harness: .codex,
            timestamp: Timestamp.parse("2026-11-01T15:00:00.123Z")!, model: "gpt-5.5",
            tokens: TokenCounts(input: 10, output: 20, cacheRead: 30, cacheWrite: 40))
        let data = try JSONEncoder().encode(event)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("isZero"))
        XCTAssertEqual(try JSONDecoder().decode(UsageEvent.self, from: data), event)
    }
}
