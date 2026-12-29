import Foundation

/// Port of Chronicles' `modelId`, `modelName` and `modelColor` (src/web/analytics.mjs).
/// Regex semantics follow JavaScript: `\d` is `[0-9]`, `\b` is an ASCII word boundary,
/// `$` is end of input only, and `replace` with a non-global pattern replaces the first match.
public enum ModelIdentity {
    /// Codex's automatic-review model. Chronicles' default leaves it out of every cost and model view.
    public static let autoReviewID = "codex-auto-review"

    /// `modelId`: strips Copilot prefixes, lowercases and normalizes Claude version separators.
    public static func id(_ name: String) -> String {
        var s = name
        s = JSRegex.replaceFirst(JSRegex.copilotPrefix, in: s) { _ in "" }
        s = JSRegex.replaceFirst(JSRegex.copilotChatPrefix, in: s) { _ in "" }
        s = s.lowercased()
        s = JSRegex.replaceFirst(JSRegex.manufacturer, in: s) { _ in "" }
        s = JSRegex.replaceFirst(JSRegex.releaseDate, in: s) { _ in "" }
        s = JSRegex.replaceFirst(JSRegex.legacyHaiku, in: s) { m in
            let minor = m.group(2).map { "." + $0 } ?? ""
            return "claude-haiku-\(m.group(1) ?? "")\(minor)"
        }
        s = JSRegex.replaceFirst(JSRegex.claudeMinorVersion, in: s) { m in
            "\(m.group(1) ?? "").\(m.group(2) ?? "")"
        }
        s = JSRegex.replaceFirst(JSRegex.geminiFlashVariant, in: s) { m in
            "gemini-\(m.group(1) ?? "")-flash"
        }
        s = JSRegex.replaceFirst(JSRegex.geminiFourTierVariant, in: s) { m in
            "gemini-4-\(m.group(1) ?? "")"
        }
        // Antigravity records Gemini Helium, its official name, as gemini-4-helium.
        s = JSRegex.replaceFirst(JSRegex.geminiHeliumVariant, in: s) { _ in "gemini-helium" }
        return s
    }

    /// `modelName`: the display name; unknown families keep the original `name`.
    public static func displayName(_ name: String) -> String {
        let n = JSRegex.replaceFirst(JSRegex.claudePrefix, in: id(name)) { _ in "" }
        if n.hasPrefix("gpt-") {
            var t = replaceFirstLiteral("gpt-", with: "GPT-", in: n)
            t = t.replacingOccurrences(of: "-", with: " ")
            t = replaceFirstLiteral("GPT ", with: "GPT-", in: t)
            return JSRegex.replaceAll(JSRegex.gptCodeNames, in: t, capitalize)
        }
        if JSRegex.test(JSRegex.geminiPrefix, n) {
            var t = JSRegex.replaceFirst(JSRegex.geminiPrefix, in: n) { _ in "Gemini " }
            t = t.replacingOccurrences(of: "-", with: " ")
            return JSRegex.replaceAll(JSRegex.geminiWords, in: t, capitalize)
        }
        if JSRegex.test(JSRegex.grokPrefix, n) {
            let t = JSRegex.replaceFirst(JSRegex.grokWord, in: n) { _ in "Grok" }
            return t.replacingOccurrences(of: "-", with: " ")
        }
        if JSRegex.test(JSRegex.kimiPrefix, n) {
            var t = JSRegex.replaceFirst(JSRegex.kimiK, in: n) { _ in "Kimi K" }
            t = t.replacingOccurrences(of: "-", with: " ")
            return JSRegex.replaceFirst(JSRegex.codeWord, in: t) { _ in "Code" }
        }
        if n.hasPrefix("glm-") {
            return JSRegex.replaceFirst(JSRegex.glmFlash, in: n.uppercased()) { m in
                m.group(0) == "-FLASHX" ? " FlashX" : " Flash"
            }
        }
        if n.hasPrefix("deepseek-") {
            var t = JSRegex.replaceFirst(JSRegex.deepseekPrefix, in: n) { _ in "DeepSeek " }
            t = t.replacingOccurrences(of: "-", with: " ")
            return JSRegex.replaceAll(JSRegex.deepseekWords, in: t, capitalize)
        }
        if n == "muse-spark-open" || n == "meta-models/muse-spark-open-816b-a42b" { return "Muse Spark Open" }
        if n == "meta-llama/llama-3.3-70b-instruct-turbo" { return "Llama 3.3 70B Turbo" }
        for family in ["opus", "sonnet", "haiku", "fable", "mythos"] where n.hasPrefix(family + "-") {
            var t = replaceFirstLiteral(family + "-", with: family.prefix(1).uppercased() + family.dropFirst() + " ", in: n)
            t = JSRegex.replaceFirst(JSRegex.versionPair, in: t) { m in "\(m.group(1) ?? "").\(m.group(2) ?? "")" }
            return t.replacingOccurrences(of: "-", with: " ")
        }
        return name
    }

    public struct ColorMeta: Equatable, Sendable {
        public let family: String
        public let hue: Int
        public let version: Double
        public let tiered: Bool
    }

    public struct OklchColor: Equatable, Sendable {
        public let l: Double
        public let c: Double
        public let h: Int
    }

    private static let topLightnessCount = 5
    private static let familyPalettes: [String: (baseL: Double, baseC: Double, stepL: Double, hue: Int)] = [
        "opus": (0.52, 0.22, 0.08, 306),
        "sonnet": (0.68, 0.14, 0.06, 68),
        "haiku": (0.76, 0.18, 0.045, 126),
        "gpt": (0.49, 0.18, 0.08, 261),
        "gpt-terra": (0.73, 0.15, 0.05, 103),
        "gpt-luna": (0.76, 0.18, 0.045, 154),
        "gpt-astra": (0.51, 0.19, 0.08, 21),
        "gemini": (0.68, 0.12, 0.06, 203),
        "gemini-pro": (0.43, 0.24, 0.10, 274),
        "gemini-carbon": (0.62, 0.17, 0.07, 37),
        "fable": (0.63, 0.21, 0.07, 347)
    ]

    private static func round3(_ v: Double) -> Double {
        (v * 1000).rounded() / 1000
    }

    /// Perceptual OKLCH lightness and chroma for a model's rank (0 = newest) within its family.
    public static func familyOklch(family: String, rank: Int) -> (l: Double, c: Double) {
        guard let p = familyPalettes[family] else { return (0.7, 0.14) }
        if rank < topLightnessCount {
            return (
                min(0.94, round3(p.baseL + Double(rank) * p.stepL)),
                round3(p.baseC * (1 - Double(rank) * 0.10))
            )
        }
        let tailBase = min(0.94, p.baseL + Double(topLightnessCount - 1) * p.stepL)
        return (
            min(0.95, round3(tailBase + Double(rank - topLightnessCount + 1) * 0.015)),
            round3(p.baseC * 0.35)
        )
    }

    /// Family OKLCH hue and version metadata for a model.
    public static func colorMeta(_ name: String) -> ColorMeta {
        let n = id(name)
        var v = 0.0
        if let versionText = JSRegex.firstGroup(JSRegex.colorVersion, in: n, group: 1) {
            v = Double(replaceFirstLiteral("-", with: ".", in: versionText)) ?? 0
        }
        let family: String?
        if n.contains("opus") { family = "opus" }
        else if n.contains("sonnet") { family = "sonnet" }
        else if n.contains("haiku") { family = "haiku" }
        else if n.contains("gpt") {
            if n.contains("terra") { family = "gpt-terra" }
            else if n.contains("luna") { family = "gpt-luna" }
            else if n.contains("astra") { family = "gpt-astra" }
            else { family = "gpt" }
        } else if n.contains("gemini") {
            if n.contains("carbon") { family = "gemini-carbon" }
            else if n.contains("neon") || n.contains("argon") || n.contains("pro") {
                family = "gemini-pro"
                if n.contains("neon") { v += 0.02 }
                else if n.contains("argon") { v += 0.01 }
            } else {
                family = "gemini"
                // A Gemini 4 model without the number in its name, newer than Hydrogen.
                if n.contains("helium") { v = 4.01 }
            }
        } else if n.contains("fable") { family = "fable" }
        else { family = nil }
        if let family, let p = familyPalettes[family] {
            return ColorMeta(family: family, hue: p.hue, version: v, tiered: true)
        }
        var s = 0.0
        for scalar in n.unicodeScalars {
            s = s * 31 + Double(scalar.utf16.first!)
        }
        let remainder = s.truncatingRemainder(dividingBy: 360)
        let hue = remainder.isNaN ? 261 : remainder
        return ColorMeta(family: "other:\(n)", hue: Int(abs(hue)), version: v, tiered: false)
    }

    /// Perceptually uniform OKLCH color for a model.
    public static func oklch(_ name: String, familyRank: Int = 0) -> OklchColor {
        let meta = colorMeta(name)
        let (l, c) = meta.tiered ? familyOklch(family: meta.family, rank: familyRank) : (0.7, 0.14)
        return OklchColor(l: l, c: c, h: meta.hue)
    }

    /// Assigns non-colliding OKLCH colors across sibling versions in each family.
    public static func oklchMap(forIDs names: [String]) -> [String: OklchColor] {
        var seen = Set<String>()
        var byFamily: [String: [(id: String, meta: ColorMeta)]] = [:]
        for name in names {
            let modelID = id(name)
            guard seen.insert(modelID).inserted else { continue }
            let meta = colorMeta(modelID)
            byFamily[meta.family, default: []].append((modelID, meta))
        }
        var result: [String: OklchColor] = [:]
        for entries in byFamily.values {
            let sorted = entries.sorted {
                if $0.meta.version != $1.meta.version { return $0.meta.version > $1.meta.version }
                return $0.id < $1.id
            }
            for (rank, entry) in sorted.enumerated() {
                let (l, c) = entry.meta.tiered ? familyOklch(family: entry.meta.family, rank: rank) : (0.7, 0.14)
                result[entry.id] = OklchColor(l: l, c: c, h: entry.meta.hue)
            }
        }
        return result
    }

    // MARK: - Helpers

    private static func capitalize(_ word: String) -> String {
        word.prefix(1).uppercased() + word.dropFirst()
    }

    /// JS `String.prototype.replace(string, string)`: first occurrence only.
    private static func replaceFirstLiteral(_ target: String, with replacement: String, in text: String) -> String {
        guard let range = text.range(of: target) else { return text }
        return text.replacingCharacters(in: range, with: replacement)
    }
}

/// Thin NSRegularExpression layer with JS-compatible patterns.
enum JSRegex {
    struct Match {
        let text: NSString
        let result: NSTextCheckingResult
        func group(_ index: Int) -> String? {
            let r = result.range(at: index)
            return r.location == NSNotFound ? nil : text.substring(with: r)
        }
    }

    static func make(_ pattern: String) -> NSRegularExpression {
        do { return try NSRegularExpression(pattern: pattern) } catch { fatalError("Invalid regex \(pattern): \(error)") }
    }

    static func test(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    static func firstGroup(_ regex: NSRegularExpression, in text: String, group: Int) -> String? {
        let ns = text as NSString
        guard let result = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return Match(text: ns, result: result).group(group)
    }

    static func replaceFirst(_ regex: NSRegularExpression, in text: String, _ transform: (Match) -> String) -> String {
        let ns = text as NSString
        guard let result = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return text }
        return ns.replacingCharacters(in: result.range, with: transform(Match(text: ns, result: result)))
    }

    static func replaceAll(_ regex: NSRegularExpression, in text: String, _ transform: (String) -> String) -> String {
        let ns = text as NSString
        var output = ""
        var cursor = 0
        for result in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            output += ns.substring(with: NSRange(location: cursor, length: result.range.location - cursor))
            output += transform(ns.substring(with: result.range))
            cursor = result.range.location + result.range.length
        }
        return output + ns.substring(from: cursor)
    }

    /// JS `\b(a|b)\b` over ASCII word characters.
    private static func word(_ alternatives: String) -> String {
        "(?<![A-Za-z0-9_])(?:\(alternatives))(?![A-Za-z0-9_])"
    }

    static let copilotPrefix = make("^copilot/")
    static let copilotChatPrefix = make("^github.copilot-chat/")
    static let manufacturer = make("^(?:anthropic/(?=claude-)|openai/(?=gpt-)|google/(?=gemini-))")
    static let releaseDate = make("-[0-9]{8}\\z")
    static let legacyHaiku = make("^claude-([0-9]+)(?:[.-]([0-9]+))?-haiku(?=\\z|-)")
    static let claudeMinorVersion = make("(claude-(?:opus|sonnet|haiku|fable|mythos)-[0-9]+)-([0-9]{1,2})(?=\\z|-)")
    static let claudePrefix = make("^claude-")
    static let gptCodeNames = make(word("astra|sol|terra|luna"))
    static let geminiPrefix = make("^gemini[- ]")
    static let geminiFlashVariant = make("^gemini[- ](3\\.[5-8])[- ]flash(?=\\z|[- ](?!lite\\b|cyber\\b)).*")
    static let geminiFourTierVariant = make("^gemini[- ]4[- ](hydrogen|argon|neon|carbon)(?=\\z|[- ](?!lite\\b|cyber\\b)).*")
    static let geminiHeliumVariant = make("^gemini[- ](?:4[- ])?helium(?=\\z|[- ](?!lite\\b|cyber\\b)).*")
    static let geminiWords = make(word("flash|pro|argon|carbon|helium|hydrogen|neon"))
    static let grokPrefix = make("^grok[- ]")
    static let grokWord = make("^grok")
    static let kimiPrefix = make("^kimi[- ]")
    static let kimiK = make("^kimi-k")
    static let codeWord = make(word("code"))
    static let glmFlash = make("-FLASHX?")
    static let deepseekPrefix = make("^deepseek-")
    static let deepseekWords = make(word("flash|pro"))
    static let versionPair = make("([0-9]+)-([0-9]{1,2})(?=\\z|-)")
    static let colorVersion = make("(?:gpt|claude-(?:opus|sonnet|haiku|fable)|opus|sonnet|haiku|fable|gemini)[- ]([0-9]+(?:[.-][0-9]+)?)")
}
