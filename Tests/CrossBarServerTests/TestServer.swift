import CrossBarLinkLines
import CrossBarMessages
import Foundation
import XCTest
@testable import CrossBarServer

/// Reads `2026-12-22T09:30Z` or a full RFC 3339 time.
func t(_ text: String) -> Int {
    let full = text.utf8.count == 17 ? text.replacingOccurrences(of: "Z", with: ":00Z") : text
    return Int(ISO8601DateFormatter().date(from: full)!.timeIntervalSince1970)
}

func sample(_ at: String, _ used: Double) -> Sample { Sample(fetchedAt: t(at), used: used, limit: 100) }

/// JSON as something that `XCTAssertEqual` compares by value.
func json(_ text: String) -> NSObject { json(Data(text.utf8)) }
func json(_ data: Data) -> NSObject { (try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)) as? NSObject ?? NSNull() }
func json(_ value: some Encodable) -> NSObject { json(try! JSON.encoder.encode(value)) }

extension NSObject {
    /// A field of a JSON object or an element of an array, `NSNull` when it is missing.
    subscript(key: String) -> NSObject { (self as? NSDictionary)?[key] as? NSObject ?? NSNull() }
    subscript(index: Int) -> NSObject {
        guard let array = self as? [NSObject], array.indices.contains(index) else { return NSNull() }
        return array[index]
    }
    var text: String { self as? String ?? "" }
}

/// The server without a network, with its clock and what it told the app.
final class TestServer {
    static let port = 49210
    static let local = "127.0.0.1:49210"
    static let remote = "test-mac.example.ts.net:8443"
    static let mac = "5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10"
    static let id = "4a1d1f0e-7f8b-4b53-9a43-1c9a4c0e2b01"
    static let now = 1_798_340_401
    static let seoul = "timezone=Asia%2FSeoul"

    static let limits = """
    {"type":"limits","accounts":[
      {"key":"claude:0123456789abcdef","provider":"claude","provider_name":"Claude","name":"Work","plan":"Max",
       "fetched_at":1798340400,"expires_at":1798341000,
       "resources":{
         "session":{"kind":"consumption","unit":"percent","used":42,"limit":100,"remaining":58,"utilization":0.42,"resetsAt":"2026-12-27T07:00:00.000Z","windowSeconds":18000},
         "weekly":{"kind":"consumption","unit":"percent","used":31,"limit":100,"remaining":69,"utilization":0.31,"resetsAt":"2026-12-30T00:00:00.000Z","windowSeconds":604800}},
       "titles":{"session":"Session","weekly":"Weekly"}},
      {"key":"claude:fedcba9876543210","provider":"claude","provider_name":"Claude","name":"Personal","problem":"Sign in again to read usage.","resources":{}},
      {"key":"openrouter:local-5f0c0b52-3c1e-4a0e-9d57-0d5c1c1f2a10-7d3c9a10-0000-4000-8000-000000000001","provider":"openrouter","provider_name":"OpenRouter","name":"OpenRouter",
       "fetched_at":1798340400,"expires_at":1798341000,
       "resources":{"balance":{"kind":"balance","unit":"usd","available":12.5}},"titles":{"balance":"Balance"}}]}
    """

    static let seats = """
    {"type":"seats","busy":{"app":"codex","account":"codex:00112233445566aa"},"apps":[
      {"app":"claudeApp","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef","claude:fedcba9876543210"],"effect":"restartsApp"},
      {"app":"claudeCode","presence":"inUse","current":["claude:0123456789abcdef"],"ready":["claude:0123456789abcdef"],"ended":["claude:fedcba9876543210"],"effect":"immediate"},
      {"app":"codex","presence":"inUse","current":["codex:00112233445566aa"],"ready":["codex:00112233445566aa","codex:99aabbccddeeff00"],"effect":"restartsApp","problem":"The last account change didn't finish."},
      {"app":"antigravity","presence":"notInstalled","current":[],"ready":[],"effect":"immediate"}]}
    """

    let state: ServerState
    var now = TestServer.now

    /// Knows its accounts and apps and is published, unless it is `empty`.
    init(empty: Bool = false, phones: Bool = true, macs: Bool = true) throws {
        state = ServerState(
            database: try .inMemory(), macID: Self.mac.uppercased(), name: LinkOwnName(name: "Test Mac", namedAt: 0), port: Self.port,
            servesPhones: phones, servesMacs: macs)
        guard !empty else { return }
        tell(Self.limits)
        tell(Self.seats)
        tell(#"{"type":"publish","origin":"https://\#(Self.remote)"}"#)
    }

    /// A message from the app, as the pipe of `crossbar-server` has it.
    func tell(_ message: String) {
        guard let message = try! LinkMessage.parse(Data(message.utf8)) else { return }
        state.receive(message, now: now)
    }

    /// What the app was told since the last call, as JSON.
    func sent() -> [NSObject] {
        defer { state.events = [] }
        return state.events.map { json($0) }
    }

    struct Got {
        let reply: Reply
        var status: Int { reply.status }
        var body: NSObject { json(reply.body) }
        /// The status and the code of a refusal, such as `403 view_only`.
        var refusal: String { "\(reply.status) \(body["code"].text)" }
        func header(_ name: String) -> String { reply.headers[name] ?? "" }
    }

    func send(_ method: String, _ target: String, _ headers: [(String, String)], _ body: String = "") -> Got {
        Got(reply: state.respond(RequestHead(method: method, target: target, headers: Headers(headers)), body: Data(body.utf8), now: now))
    }

    func get(_ target: String, _ cookie: String) -> Got { send("GET", target, [("host", Self.local), ("cookie", cookie)]) }

    func write(_ method: String, _ target: String, _ cookie: String, _ body: String) -> Got {
        send(method, target, [("host", Self.local), ("origin", "http://\(Self.local)"), ("cookie", cookie)], body)
    }

    /// Makes a code for a phone.
    func code(canChange: Bool) -> String {
        _ = sent()
        tell(#"{"type":"pair_start","can_change":\#(canChange)}"#)
        return sent()[0]["code"].text
    }

    func enter(_ code: String, _ cookie: String = "") -> Got { write("POST", "/api/v1/pair", cookie, #"{"code":"\#(code)"}"#) }

    /// Pairs a phone and returns its cookie.
    func pair(canChange: Bool, file: StaticString = #filePath, line: UInt = #line) -> String {
        let got = enter(code(canChange: canChange))
        XCTAssertEqual(got.status, 200, file: file, line: line)
        XCTAssertEqual(got.body, json(#"{"can_change":\#(canChange)}"#), file: file, line: line)
        return String(got.header("set-cookie").prefix { $0 != ";" })
    }

    func wish(_ id: String, _ cookie: String, _ app: String, _ account: String) -> Got {
        write("PUT", "/api/v1/changes/\(id)", cookie, #"{"mac":"\#(Self.mac)","app":"\#(app)","account_id":"\#(account)"}"#)
    }
}

extension XCTestCase {
    /// A folder that is deleted at the end of the test.
    func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CrossBarServerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}
