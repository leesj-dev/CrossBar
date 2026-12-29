import Foundation

package enum MetricFormatter {
    package enum Style {
        case tray
        case row
        /// Tooltips and bounded headlines: every digit, grouped ("$2,059.07", "56,904,995").
        case full
    }

    package static let locale = Locale(identifier: "en_US")

    package static func number(_ value: Double, kind: MetricKind, style: Style, currencyCode: String? = nil) -> String {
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
    package static func compactCount(_ value: Double, trimTrailingZeros: Bool = false) -> String {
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
    package static func costPerMtok(_ value: Double, style: Style) -> String {
        number(value, kind: .dollars, style: style) + "/MTok"
    }
}
