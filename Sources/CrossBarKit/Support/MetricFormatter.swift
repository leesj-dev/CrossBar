import Foundation

enum MetricFormatter {
    enum Style {
        case tray
        case row
        /// Tooltips and bounded headlines: every digit, grouped ("$2,059.07", "56,904,995").
        case full
    }

    private static let locale = Locale(identifier: "en_US")

    static func number(_ value: Double, kind: MetricKind, style: Style, currencyCode: String? = nil) -> String {
        switch kind {
        case .percent:
            return "\(Int(ProviderParse.clampPercent(value).rounded()))%"
        case .dollars:
            let code = currencyCode ?? "USD"
            let symbol = Locale(identifier: "en_US@currency=\(code)").currencySymbol ?? code
            if abs(value) >= 1000, style != .full {
                return symbol + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
            }
            switch style {
            case .tray:
                let digits = value != 0 && abs(value) < 1 ? 2 : 0
                return symbol + value.formatted(.number.precision(.fractionLength(digits)).locale(locale))
            case .row:
                let whole = (value * 100).rounded().truncatingRemainder(dividingBy: 100) == 0
                return value.formatted(.currency(code: code).precision(.fractionLength(whole ? 0 : 2)).locale(locale))
            case .full:
                return value.formatted(.currency(code: code).precision(.fractionLength(2)).locale(locale))
            }
        case .count:
            if style != .full, abs(value) >= 1000 {
                return compactCount(value)
            }
            return value.formatted(.number.precision(.fractionLength(0...1)).locale(locale))
        }
    }

    /// `12.4K`, `392.0M`, `2.60B`: fixed one decimal below a billion, fixed two from a billion up.
    /// Pass `trimTrailingZeros: true` for chart axis ticks (`500M`, `2B`).
    static func compactCount(_ value: Double, trimTrailingZeros: Bool = false) -> String {
        let decimals = abs(value) >= 999_950_000 ? 2 : 1
        let precision: NumberFormatStyleConfiguration.Precision = trimTrailingZeros
            ? .fractionLength(0...decimals)
            : .fractionLength(decimals)
        return value.formatted(.number.notation(.compactName).precision(precision).locale(locale))
    }

    static func string(for value: MetricValue, style: Style) -> String {
        let text = number(value.number, kind: value.kind, style: style, currencyCode: value.currencyCode)
        guard let label = value.label, !label.isEmpty else { return text }
        return "\(text) \(label)"
    }

    /// Dollars per million tokens for legends and tooltips: dollar formatting plus a fixed `/MTok`
    /// suffix so those one-line surfaces never drift.
    static func costPerMtok(_ value: Double, style: Style) -> String {
        number(value, kind: .dollars, style: style) + "/MTok"
    }

    /// The Cost ring's two-line center: a short primary on top and a quiet unit underneath so
    /// Cost/MTok doesn't cram `/MTok` into the hole. Shared by the live card and the share PNG.
    struct CostRingCenter: Equatable {
        let primary: String
        let unit: String
    }

    static func totalSpendRingCenter(_ value: Double, metric: CostMetric) -> CostRingCenter {
        switch metric {
        case .cost:
            // Keep the `$`: the unit line still says "dollars" for clarity in the hole.
            return CostRingCenter(primary: number(value, kind: .dollars, style: .tray), unit: "dollars")
        case .tokens:
            return tokenRingCenter(value)
        case .costPerMtok:
            // `$1.37` with two decimals under 1k; abbreviated above. The unit line is `MTok`.
            return CostRingCenter(primary: costPerMtokRingPrimary(value), unit: "MTok")
        }
    }

    /// Dollar-rate figure for the Cost/MTok hole: `$` plus two decimals under 1k, abbreviated above.
    private static func costPerMtokRingPrimary(_ value: Double) -> String {
        if abs(value) >= 1000 {
            return "$" + value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)).locale(locale))
        }
        return number(value, kind: .dollars, style: .full)
    }

    /// Token totals put the magnitude word on the second line (`392.0` / `million`, `2.60` / `billion`)
    /// so the hole stays short even when the total runs past a billion.
    private static func tokenRingCenter(_ value: Double) -> CostRingCenter {
        let magnitude = abs(value)
        func scaled(_ divisor: Double, _ unit: String) -> CostRingCenter {
            let decimals = divisor >= 1_000_000_000 ? 2 : 1
            let precision: NumberFormatStyleConfiguration.Precision = divisor >= 1_000
                ? .fractionLength(decimals)
                : .fractionLength(0...1)
            return CostRingCenter(
                primary: (value / divisor).formatted(.number.precision(precision).locale(locale)),
                unit: unit)
        }
        if magnitude >= 1_000_000_000 { return scaled(1_000_000_000, "billion") }
        if magnitude >= 1_000_000 { return scaled(1_000_000, "million") }
        if magnitude >= 1_000 { return scaled(1_000, "thousand") }
        return scaled(1, "tokens")
    }
}
