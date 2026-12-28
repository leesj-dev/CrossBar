import Foundation

/// The fields of a request or an answer, in their order. Names are in lowercase.
struct Headers: Equatable, Sendable {
    private(set) var fields: [(name: String, value: String)] = []

    init(_ fields: [(String, String)] = []) { self.fields = fields.map { ($0.0.lowercased(), $0.1) } }

    func all(_ name: String) -> [String] { fields.filter { $0.name == name }.map(\.value) }
    func contains(_ name: String) -> Bool { fields.contains { $0.name == name } }

    /// Only visible ASCII, spaces and tabs. Anything else is not compared: Swift takes some other characters for ASCII ones.
    static func isText(_ value: String) -> Bool { value.utf8.allSatisfy { $0 == 0x09 || (0x20...0x7E).contains($0) } }

    /// The one value of a field, if it is text. Two could be read differently by whoever passed the request on.
    func single(_ name: String) -> String? {
        let values = all(name)
        return values.count == 1 && Self.isText(values[0]) ? values[0] : nil
    }

    /// The first value.
    subscript(name: String) -> String? { fields.first { $0.name == name }?.value }

    mutating func set(_ name: String, _ value: String) {
        fields.removeAll { $0.name == name }
        fields.append((name, value))
    }

    static func == (a: Headers, b: Headers) -> Bool { a.fields.elementsEqual(b.fields) { $0 == $1 } }
}

/// The first line and the fields of a request.
struct RequestHead: Equatable, Sendable {
    var method: String
    /// As it was sent, without the query.
    var path: String
    /// Empty without one.
    var query: String
    /// Whether the first line named a host, as in a request to a proxy.
    var hasAuthority: Bool
    var headers: Headers

    /// `target` is what the first line has after the method.
    init(method: String, target: String, headers: Headers) {
        self.method = method
        self.headers = headers
        // `*` names no host either.
        hasAuthority = target.utf8.first != UInt8(ascii: "/") && target != "*"
        // Bytes, because a character can join the `?` or `#` before it.
        let whole = target.utf8.prefix { $0 != UInt8(ascii: "#") }
        let parts = whole.split(separator: UInt8(ascii: "?"), maxSplits: 1, omittingEmptySubsequences: false)
        path = parts.first.map { String(decoding: $0, as: UTF8.self) } ?? ""
        query = parts.count > 1 ? String(decoding: parts[parts.index(after: parts.startIndex)], as: UTF8.self) : ""
    }

    /// A field of the query as `URLSearchParams` writes it, or nil if it is missing or not text.
    func parameter(_ name: String) -> String? {
        guard let field = query.utf8.split(separator: UInt8(ascii: "&")).first(where: { $0.starts(with: Array("\(name)=".utf8)) }) else { return nil }
        var bytes: [UInt8] = []
        var rest = field.dropFirst(name.utf8.count + 1).makeIterator()
        func digit() -> UInt8? {
            guard let character = rest.next().map({ Character(UnicodeScalar($0)) }), character.isASCII else { return nil }
            return character.hexDigitValue.map(UInt8.init)
        }
        while let byte = rest.next() {
            switch byte {
            case UInt8(ascii: "+"): bytes.append(UInt8(ascii: " "))
            case UInt8(ascii: "%"):
                guard let high = digit(), let low = digit() else { return nil }
                bytes.append(high << 4 | low)
            default: bytes.append(byte)
            }
        }
        return String(validating: bytes, as: UTF8.self)
    }
}

/// An answer.
struct Reply: Equatable, Sendable {
    var status: Int
    var headers = Headers()
    var body = Data()

    static func json(_ status: Int, _ value: some Encodable) throws -> Reply {
        Reply(
            status: status, headers: Headers([("content-type", "application/json; charset=utf-8"), ("cache-control", "no-store")]),
            body: try JSON.encoder.encode(value))
    }

    static let nothingNew = Reply(status: 204)
}

enum JSON {
    /// Always writes the same value the same way.
    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Reads what somebody sent. Anything wrong with it is a `badRequest`.
    static func read<Value: Decodable>(_ type: Value.Type = Value.self, _ body: Data) throws -> Value {
        do { return try JSONDecoder().decode(type, from: body) } catch { throw Failure.badRequest }
    }

    /// The text of an array that `JSONSerialization` read, always the same for the same content. For what is kept and
    /// passed on without being understood.
    static func text(of array: Any) throws -> String {
        guard array is [Any], let text = try? JSONSerialization.data(withJSONObject: array, options: [.sortedKeys, .withoutEscapingSlashes])
        else { throw Failure.badRequest }
        return String(decoding: text, as: UTF8.self)
    }

    static func isArray(_ text: String) -> Bool { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) is [Any] }
}
