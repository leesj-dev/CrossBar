import CryptoKit
import Foundation

/// Tokens, random ids and digests.
enum Secret {
    static func hash(_ content: Data) -> Data { Data(SHA256.hash(data: content)) }
    static func hash(_ text: String) -> Data { hash(Data(text.utf8)) }

    static func random(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    /// The secret of a phone or a Mac. Only its hash is stored here.
    static func token() -> String { hex(Data(random(32))) }

    static func uuid() -> String { UUID().uuidString.lowercased() }

    /// Whether it is a UUID in lowercase.
    static func isUUID(_ text: String) -> Bool {
        text.utf8.count == 36 && text.utf8.enumerated().allSatisfy { index, byte in
            [8, 13, 18, 23].contains(index) ? byte == UInt8(ascii: "-") : isHexDigit(byte)
        }
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
    }

    static func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    /// The 32 bytes of a hash as `hex` writes them.
    static func unhex(_ text: String) -> Data? {
        let digits = Array(text.utf8)
        guard digits.count == 64, digits.allSatisfy(isHexDigit) else { return nil }
        return Data(stride(from: 0, to: 64, by: 2).compactMap { UInt8(String(decoding: digits[$0...$0 + 1], as: UTF8.self), radix: 16) })
    }
}
