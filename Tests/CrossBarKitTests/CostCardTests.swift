import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class CostCardTests: XCTestCase {
    func test_ringCenterFormatsEachMetric() {
        XCTAssertEqual(CostRingCenter(34, metric: .cost), .init(primary: "$34", unit: "dollars"))
        XCTAssertEqual(CostRingCenter(1.37, metric: .costPerMtok), .init(primary: "$1.37", unit: "MTok"))
        XCTAssertEqual(CostRingCenter(2_500, metric: .costPerMtok), .init(primary: "$2.5K", unit: "MTok"))
        XCTAssertEqual(CostRingCenter(461_800_000, metric: .tokens), .init(primary: "461.8", unit: "million"))
        XCTAssertEqual(CostRingCenter(392_000_000, metric: .tokens), .init(primary: "392.0", unit: "million"))
        XCTAssertEqual(CostRingCenter(1_200_000_000, metric: .tokens), .init(primary: "1.20", unit: "billion"))
        XCTAssertEqual(CostRingCenter(2_600_000_000, metric: .tokens), .init(primary: "2.60", unit: "billion"))
        XCTAssertEqual(CostRingCenter(10_834_000_000, metric: .tokens), .init(primary: "10.83", unit: "billion"))
        XCTAssertEqual(CostRingCenter(12_300, metric: .tokens), .init(primary: "12.3", unit: "thousand"))
        XCTAssertEqual(CostRingCenter(12_000, metric: .tokens), .init(primary: "12.0", unit: "thousand"))
        XCTAssertEqual(CostRingCenter(42, metric: .tokens), .init(primary: "42", unit: "tokens"))
    }

    func test_ringPromotesRoundedTokenTotals() {
        XCTAssertEqual(CostRingCenter(999_949, metric: .tokens), .init(primary: "999.9", unit: "thousand"))
        XCTAssertEqual(CostRingCenter(999_950, metric: .tokens), .init(primary: "1.0", unit: "million"))
        XCTAssertEqual(CostRingCenter(999_949_999, metric: .tokens), .init(primary: "999.9", unit: "million"))
        XCTAssertEqual(CostRingCenter(999_950_000, metric: .tokens), .init(primary: "1.00", unit: "billion"))
    }

    func test_fullStyleKeepsEveryDigit() {
        XCTAssertEqual(MetricFormatter.number(2059.07, kind: .dollars, style: .full), "$2,059.07")
        XCTAssertEqual(MetricFormatter.number(56_904_995, kind: .count, style: .full), "56,904,995")
    }

    func test_compactCountsKeepTwoDecimalsFromABillion() {
        XCTAssertEqual(MetricFormatter.number(56_904_995, kind: .count, style: .row), "56.9M")
        XCTAssertEqual(MetricFormatter.number(392_000_000, kind: .count, style: .row), "392.0M")
        XCTAssertEqual(MetricFormatter.number(10_834_000_000, kind: .count, style: .row), "10.83B")
        XCTAssertEqual(MetricFormatter.number(2_600_000_000, kind: .count, style: .row), "2.60B")
        XCTAssertEqual(MetricFormatter.number(2_000_000_000, kind: .count, style: .row), "2.00B")
        XCTAssertEqual(MetricFormatter.number(12_400, kind: .count, style: .row), "12.4K")
        XCTAssertEqual(MetricFormatter.number(12_000, kind: .count, style: .row), "12.0K")
        XCTAssertEqual(MetricFormatter.costPerMtok(4, style: .full), "$4.00/MTok")
    }
}
