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

    /// `modelColor`: hue (0...359), saturation and lightness in percent.
    public static func hsl(_ name: String) -> (hue: Int, saturation: Int, lightness: Int) {
        let n = id(name)
        var v = 0.0
        if let versionText = JSRegex.firstGroup(JSRegex.colorVersion, in: n, group: 1) {
            // JS: String.replace("-", ".") replaces the first dash only; Number() of "4.6"/"5"/"4.6".
            v = Double(replaceFirstLiteral("-", with: ".", in: versionText)) ?? 0
        }
        var hue = 220.0
        var lightness = 55
        if n.contains("opus") {
            hue = 276
            lightness = v >= 5.5 ? 48 : v >= 5 ? 60 : v >= 4.8 ? 72 : 84
        } else if n.contains("sonnet") {
            hue = 34
            lightness = v >= 5.5 ? 48 : v >= 5 ? 60 : v >= 4.5 ? 72 : 84
        } else if n.contains("haiku") {
            hue = 78
            lightness = v >= 5.5 ? 48 : v >= 5 ? 60 : v >= 4.5 ? 72 : v >= 3.5 ? 80 : 88
        } else if n.contains("gpt") {
            hue = n.contains("terra") ? 54 : n.contains("luna") ? 148 : n.contains("astra") ? 352 : 218
            lightness = v >= 6.1 ? 43 : v >= 6 ? 51 : v >= 5.6 ? 59 : v >= 5.5 ? 67 : v >= 5.4 ? 75 : 83
        } else if n.contains("gemini") {
            if n.contains("carbon") {
                hue = 14
                lightness = 52
            } else if n.contains("neon") || n.contains("argon") || n.contains("pro") {
                hue = 246
                lightness = n.contains("neon") ? 48 : n.contains("argon") ? 61 : v >= 3.1 ? 74 : 84
            } else {
                hue = 184
                lightness = n.contains("hydrogen") ? 42 : v >= 3.8 ? 49 : v >= 3.7 ? 56 : v >= 3.6 ? 63 : v >= 3.5 ? 70 : v >= 3.1 ? 77 : 84
            }
        } else if n.contains("fable") {
            hue = 322
        } else {
            // JS: [...n].reduce((s, c) => s * 31 + c.charCodeAt(0), 0) % 360. The spread iterates code
            // points and charCodeAt(0) keeps only the first UTF-16 unit; the sum is a Double.
            var s = 0.0
            for scalar in n.unicodeScalars {
                s = s * 31 + Double(scalar.utf16.first!)
            }
            let remainder = s.truncatingRemainder(dividingBy: 360)
            // Names of ~200+ characters overflow the Double to Infinity, so JS yields NaN
            // ("hsl(NaN ...)", an invalid color); fall back to the default hue instead.
            hue = remainder.isNaN ? 220 : remainder
        }
        return (Int(abs(hue)), 70, lightness)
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

    // JS `\b(a|b)\b` over ASCII word characters.
    private static func word(_ alternatives: String) -> String {
        "(?<![A-Za-z0-9_])(?:\(alternatives))(?![A-Za-z0-9_])"
    }

    static let copilotPrefix = make("^copilot/")
    static let copilotChatPrefix = make("^github.copilot-chat/")
    static let legacyHaiku = make("^claude-([0-9]+)(?:[.-]([0-9]+))?-haiku(?=\\z|-)")
    static let claudeMinorVersion = make("(claude-(?:opus|sonnet|haiku|fable|mythos)-[0-9]+)-([0-9]{1,2})(?=\\z|-)")
    static let claudePrefix = make("^claude-")
    static let gptCodeNames = make(word("astra|sol|terra|luna"))
    static let geminiPrefix = make("^gemini[- ]")
    static let geminiFlashVariant = make("^gemini[- ](3\\.[5-8])[- ]flash(?=\\z|[- ](?!lite\\b|cyber\\b)).*")
    static let geminiFourTierVariant = make("^gemini[- ]4[- ](hydrogen|argon|neon|carbon)(?=\\z|[- ](?!lite\\b|cyber\\b)).*")
    static let geminiWords = make(word("flash|pro|argon|carbon|hydrogen|neon"))
    static let grokPrefix = make("^grok[- ]")
    static let grokWord = make("^grok")
    static let kimiPrefix = make("^kimi[- ]")
    static let kimiK = make("^kimi-k")
    static let codeWord = make(word("code"))
    static let glmFlash = make("-FLASHX?")
    static let deepseekPrefix = make("^deepseek-")
    static let deepseekWords = make(word("flash|pro"))
    static let versionPair = make("([0-9]+)-([0-9]+)(?=\\z|-)")
    static let colorVersion = make("(?:gpt|claude-opus|claude-sonnet|claude-haiku|opus|sonnet|haiku|gemini)[- ]([0-9]+(?:[.-][0-9]+)?)")
}
