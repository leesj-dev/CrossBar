import CrossBarUsage
import SwiftUI

extension ModelIdentity {
    /// Converts `oklch(l, c, h)` to gamut-mapped sRGB components in 0...1.
    static func rgb(oklch: OklchColor) -> (red: Double, green: Double, blue: Double) {
        let rad = Double(oklch.h) * .pi / 180
        let cosH = cos(rad)
        let sinH = sin(rad)
        func linearRGB(chroma: Double) -> (Double, Double, Double) {
            let a = chroma * cosH
            let b = chroma * sinH
            let l_ = oklch.l + 0.3963377774 * a + 0.2158037573 * b
            let m_ = oklch.l - 0.1055613458 * a - 0.0638541728 * b
            let s_ = oklch.l - 0.0894841775 * a - 1.2914855480 * b
            let l = l_ * l_ * l_
            let m = m_ * m_ * m_
            let s = s_ * s_ * s_
            return (
                +4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s
            )
        }
        func inGamut(_ rgb: (Double, Double, Double)) -> Bool {
            rgb.0 >= 0 && rgb.0 <= 1 && rgb.1 >= 0 && rgb.1 <= 1 && rgb.2 >= 0 && rgb.2 <= 1
        }
        var picked = linearRGB(chroma: oklch.c)
        if !inGamut(picked) {
            var low = 0.0
            var high = oklch.c
            for _ in 0..<12 {
                let mid = (low + high) / 2
                if inGamut(linearRGB(chroma: mid)) { low = mid } else { high = mid }
            }
            picked = linearRGB(chroma: low)
        }
        func compand(_ v: Double) -> Double {
            let clamped = max(0, min(1, v))
            return clamped <= 0.0031308 ? 12.92 * clamped : 1.055 * pow(clamped, 1 / 2.4) - 0.055
        }
        return (compand(picked.0), compand(picked.1), compand(picked.2))
    }

    static func color(forID id: String) -> Color {
        let c = rgb(oklch: oklch(id))
        return Color(red: c.red, green: c.green, blue: c.blue)
    }
}
