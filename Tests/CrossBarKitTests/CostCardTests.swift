import SwiftUI
import XCTest
@testable import CrossBarKit

@MainActor
final class CostCardTests: XCTestCase {
    func test_ringCenterFormatsEachMetric() {
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(34, metric: .cost), .init(primary: "$34", unit: "dollars"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(1.37, metric: .costPerMtok), .init(primary: "$1.37", unit: "MTok"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(2_500, metric: .costPerMtok), .init(primary: "$2.5K", unit: "MTok"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(461_800_000, metric: .tokens), .init(primary: "461.8", unit: "million"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(392_000_000, metric: .tokens), .init(primary: "392.0", unit: "million"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(1_200_000_000, metric: .tokens), .init(primary: "1.20", unit: "billion"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(2_600_000_000, metric: .tokens), .init(primary: "2.60", unit: "billion"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(10_834_000_000, metric: .tokens), .init(primary: "10.83", unit: "billion"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(12_300, metric: .tokens), .init(primary: "12.3", unit: "thousand"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(12_000, metric: .tokens), .init(primary: "12.0", unit: "thousand"))
        XCTAssertEqual(MetricFormatter.totalSpendRingCenter(42, metric: .tokens), .init(primary: "42", unit: "tokens"))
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

    func test_infoTooltipNamesThePriceSources() {
        let tooltip = CostCard.infoTooltip
        XCTAssertTrue(tooltip.contains("(LiteLLM, OpenRouter and models.dev)"), tooltip)
        XCTAssertTrue(tooltip.hasSuffix("Models without a published price count toward tokens only."))
    }
}
