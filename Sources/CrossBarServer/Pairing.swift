import CrossBarMessages
import Foundation

/// The code that connects one more Mac, while there is one. It is kept in memory only.
struct PairingCodes {
    enum Try: Equatable {
        case right
        /// The number of wrong tries so far.
        case wrong(Int)
        /// This wrong try was the last one.
        case locked
        case noCode
    }

    private struct Code {
        var hash: Data
        var expiresAt: Int
        var wrongTries = 0
    }

    /// Crockford's base 32: no letter that looks like a digit, and no U.
    static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".unicodeScalars)
    private static let validFor = 600
    private static let tries = 5

    private var active: Code?

    var isActive: Bool { active != nil }

    /// Makes a code in place of the one before.
    mutating func start(now: Int) -> (text: String, expiresAt: Int) {
        let code = String(String.UnicodeScalarView(Secret.random(8).map { Self.alphabet[Int($0 & 31)] }))
        let expiresAt = now + Self.validFor
        active = Code(hash: Secret.hash(code), expiresAt: expiresAt)
        return ("\(code.prefix(4))-\(code.suffix(4))", expiresAt)
    }

    /// Says whether there was one.
    mutating func cancel() -> Bool {
        defer { active = nil }
        return isActive
    }

    /// Says whether it ended one.
    mutating func expire(now: Int) -> Bool {
        guard let code = active, now >= code.expiresAt else { return false }
        active = nil
        return true
    }

    /// Checks what someone typed. A right code ends, so it works once. Call `expire` first.
    mutating func check(_ typed: String) -> Try {
        guard var code = active else { return .noCode }
        if Secret.hash(Self.normalized(typed)) == code.hash {
            active = nil
            return .right
        }
        code.wrongTries += 1
        if code.wrongTries < Self.tries {
            active = code
            return .wrong(code.wrongTries)
        }
        active = nil
        return .locked
    }

    /// What was typed, as a code is made: without the dash and spaces, and with the look-alikes read as digits.
    static func normalized(_ typed: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in typed.unicodeScalars {
            var character = scalar
            if ("a"..."z").contains(scalar), let upper = Unicode.Scalar(scalar.value - 32) { character = upper }
            switch character {
            case "I", "L": character = "1"
            case "O": character = "0"
            default: break
            }
            if alphabet.contains(character) { result.append(character) }
        }
        return String(result)
    }
}

extension ServerState {
    /// Uses up the code if it is right. Throws `wrongCode` or `noCode`.
    func enterCode(_ typed: String, now: Int) throws {
        expireCode(now: now)
        switch codes.check(typed) {
        case .right:
            events.append(.pairing(.ended(.used)))
        case .wrong(let tries):
            log("wrong code, try \(tries)")
            throw Failure.wrongCode
        case .locked:
            log("too many wrong codes")
            events.append(.pairing(.ended(.locked)))
            throw Failure.noCode
        case .noCode:
            throw Failure.noCode
        }
    }
}
