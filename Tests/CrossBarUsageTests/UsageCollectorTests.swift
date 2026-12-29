import Foundation
import XCTest
@testable import CrossBarUsage

final class UsageCollectorTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("crossbar-engine-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A stand-in engine: a shell script.
    private func engine(_ script: String, offline: Bool = false, home: URL? = nil) throws -> UsageEngine {
        let url = folder.appendingPathComponent("engine-\(UUID().uuidString)")
        try "#!/bin/sh\n\(script)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return UsageEngine(executable: url, cacheDirectory: folder.appendingPathComponent("cache"), offline: offline, home: home)
    }

    private struct Event {
        var id: UInt8
        var harness: String
        var timestamp: Int
        var session: String
        var cost: Double?
        var model = "m"
    }

    private func encode(_ events: [Event], skipped: UInt64 = 2) -> Data {
        var data = Data("CBUSAGE3".utf8)
        func add(_ value: some FixedWidthInteger) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        add(skipped)
        let strings = events.flatMap { [$0.harness, $0.model, $0.session] }
        add(UInt32(strings.count))
        for text in strings {
            add(UInt32(text.utf8.count))
            data.append(contentsOf: text.utf8)
        }
        add(UInt32(events.count))
        for (index, event) in events.enumerated() {
            data.append(contentsOf: [UInt8](repeating: event.id, count: 32))
            for offset in 0..<3 { add(UInt32(index * 3 + offset)) }
            add(Int64(event.timestamp))
            for count in 1...4 { add(UInt64(count)) }
            add((event.cost ?? .nan).bitPattern)
        }
        return data
    }

    /// A script that prints `data`.
    private func output(_ data: Data) throws -> String {
        let url = folder.appendingPathComponent("output-\(UUID().uuidString)")
        try data.write(to: url)
        return "cat '\(url.path)'"
    }

    private let sessionID = "01A20B2C-ab9a-7b50-bcc8-b5156fe0abb8"
    private let utc = TimeZone(identifier: "UTC")!
    private let hour = 1_793_545_200_000 // 2026-11-01T15:00:00Z

    func test_invalidEngineEventsAreSkippedIndividually() throws {
        var data = encode([
            Event(id: 1, harness: "claude", timestamp: Int.max, session: "s"),
            Event(id: 2, harness: "claude", timestamp: hour, session: "good"),
            Event(id: 3, harness: "claude", timestamp: hour, session: "s")
        ])
        data.replaceSubrange((data.count - 16)..<(data.count - 8), with: repeatElement(UInt8.max, count: 8))
        var sessions: [String] = []
        let skipped = try UsageEngine.stream(data, includeID: true) { raw, _ in sessions.append(raw.session) }
        XCTAssertEqual(sessions, ["good"])
        XCTAssertEqual(skipped, 4)
    }

    func test_rowsAndSessionsSumTheEngineEventsAndKeepUnpricedRequestsApart() async throws {
        let rollout = "rollout-2026-11-24T10-30-06-\(sessionID)"
        let script = try output(encode([
            Event(id: 0xab, harness: "codex", timestamp: hour, session: rollout, cost: 0.5),
            Event(id: 2, harness: "codex", timestamp: hour + 60_000, session: rollout),
            Event(id: 3, harness: "codex", timestamp: hour + 3_600_000, session: rollout, cost: 0),
            Event(id: 4, harness: "aside", timestamp: hour, session: "x", cost: 9)
        ]))
        let report = try await UsageCollector(engine: engine(script)).collect(timeZone: utc).report
        XCTAssertEqual(report.skipped, 2)
        XCTAssertEqual(report.events.map(\.id), ["ab", "02", "03"].map { String(repeating: $0, count: 32) }, "a tool CrossBar does not know is left out")
        XCTAssertEqual(report.rows.map(\.requests), [2, 1])
        XCTAssertEqual(report.rows.map(\.cost), [0.5, 0])
        XCTAssertEqual(report.rows.map(\.unpricedRequests), [1, 0], "a free request is priced")
        XCTAssertEqual(report.rows.map(\.pricedTokens), [10, 10])
        XCTAssertEqual(report.rows[0].date.rawValue, "2026-11-01")
        let session = try XCTUnwrap(report.sessions["codex:\(sessionID.lowercased())"])
        XCTAssertEqual(session.requests, 3)
        XCTAssertEqual(session.pricedRequests, 2)
        XCTAssertEqual(session.cost, 0.5)
        let rowsOnly = try await UsageCollector(engine: engine(script)).collect(timeZone: utc, includeEvents: false).report
        XCTAssertTrue(rowsOnly.events.isEmpty)
        XCTAssertEqual(rowsOnly.rows, report.rows)
    }

    func test_costsOfTheLastMonthAreAddedUpInTenMinuteSteps() async throws {
        let step = Int(Date().timeIntervalSince1970) / 600 * 600 - 86_400
        let script = try output(encode([
            Event(id: 1, harness: "claude", timestamp: step * 1000, session: "s", cost: 0.25),
            Event(id: 2, harness: "claude", timestamp: (step + 599) * 1000, session: "s", cost: 0.5),
            Event(id: 3, harness: "claude", timestamp: (step + 600) * 1000, session: "s", cost: 1),
            Event(id: 4, harness: "claude", timestamp: (step + 1_200) * 1000, session: "s", cost: 0),
            Event(id: 5, harness: "codex", timestamp: step * 1000, session: "s"),
            Event(id: 6, harness: "codex", timestamp: (step - 32 * 86_400) * 1000, session: "s", cost: 2)
        ]))
        let collection = try await UsageCollector(engine: engine(script)).collect(timeZone: utc, includeEvents: false)
        XCTAssertEqual(collection.local.tenMinuteCosts, ["claude": [step: 0.75, step + 600: 1]])
        XCTAssertEqual(collection.local.lastUse, [
            .claude: Date(timeIntervalSince1970: TimeInterval(step + 1_200)), .codex: Date(timeIntervalSince1970: TimeInterval(step))
        ])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(collection.report), as: UTF8.self).contains("tenMinute"))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(collection.report), as: UTF8.self).contains("lastUse"))
    }

    func test_costsOfAntigravityAreKeptByTheLimitTheirModelFills() {
        XCTAssertEqual(UsageReport.costKey(.antigravity, model: "gemini-4-neon"), "antigravity")
        XCTAssertEqual(UsageReport.costKey(.antigravity, model: "claude-opus-4-6"), "antigravityOther")
        XCTAssertEqual(UsageReport.costKey(.claude, model: "claude-opus-4-6"), "claude")
    }

    func test_aCodexSubagentCountsAsTheSessionThatStartedIt() async throws {
        let child = UUID().uuidString.lowercased(), grandchild = UUID().uuidString.lowercased(), parent = sessionID.lowercased()
        let script = try output(encode([
            Event(id: 1, harness: "codex", timestamp: hour, session: "rollout-2026-11-24T10-30-06-\(sessionID)", cost: 1),
            Event(id: 2, harness: "codex", timestamp: hour + 1_000, session: child, cost: 2, model: "reviewer"),
            Event(id: 3, harness: "codex", timestamp: hour + 2_000, session: grandchild, cost: 4, model: "reviewer")
        ]))
        // A loop must not hang it.
        let collector = try UsageCollector(engine: engine(script), codexParents: { [grandchild: child, child: parent, "x": "y", "y": "x"] })
        let collection = try await collector.collect(timeZone: utc)
        XCTAssertEqual(collection.report.sessions.keys.sorted(), ["codex:\(parent)"])
        XCTAssertEqual(collection.report.sessions["codex:\(parent)"]?.cost, 7)
        XCTAssertEqual(collection.report.sessions["codex:\(parent)"]?.lastModel, "m", "of its own latest turn")
        XCTAssertEqual(collection.report.rows.map(\.sessionKeys), [["codex:\(parent)"], ["codex:\(parent)"]])
        let parts = try XCTUnwrap(collection.local.parts).values.joined().sorted { $0.model < $1.model }
        XCTAssertEqual(parts.map(\.session), ["codex:\(parent)", "codex:\(parent)"])
        XCTAssertEqual(parts.map(\.isSubagent), [false, true])
    }

    func test_partsHoldTheSameUsageAsTheRows() async throws {
        let rollout = "rollout-2026-11-24T10-30-06-\(sessionID)"
        let script = try output(encode([
            Event(id: 1, harness: "codex", timestamp: hour, session: rollout, cost: 0.5),
            Event(id: 2, harness: "codex", timestamp: hour + 60_000, session: sessionID),
            Event(id: 3, harness: "codex", timestamp: hour + 900_000, session: rollout, cost: 0.25),
            Event(id: 4, harness: "claude", timestamp: hour, session: "agent", cost: 1)
        ]))
        let collection = try await UsageCollector(engine: engine(script)).collect(timeZone: utc, includeEvents: false)
        let days = try XCTUnwrap(collection.local.parts)
        let parts = days.values.flatMap { $0 }
        XCTAssertEqual(parts.map(\.start), [hour / 1000, hour / 1000, hour / 1000 + 900])
        XCTAssertEqual(parts.map(\.session), ["", "codex:\(sessionID.lowercased())", "codex:\(sessionID.lowercased())"])
        XCTAssertEqual(parts.map(\.amount.requests), [1, 2, 1], "one session under two names")
        let empty = UsageReport(rows: [], events: [], skipped: 0, timeZone: "UTC", updatedAt: Date())
        XCTAssertEqual(empty.adding([days], ownParts: [:]).rows, collection.report.rows)
        let without = try await UsageCollector(engine: engine(script)).collect(timeZone: utc, parts: false)
        XCTAssertNil(without.local.parts)
        XCTAssertEqual(without.report.rows, collection.report.rows)
    }

    func test_sessionKeys() {
        XCTAssertEqual(UsageCollector.sessionKey(.claude, session: sessionID), "claude:\(sessionID.lowercased())")
        XCTAssertNil(UsageCollector.sessionKey(.claude, session: "agent"))
        for name in [sessionID, "rollout-2026-11-24T10-30-06-\(sessionID)", "rollout-2026-11-24T10-30-06-\(sessionID)_\(UUID().uuidString)"] {
            XCTAssertEqual(UsageCollector.sessionKey(.codex, session: name), "codex:\(sessionID.lowercased())")
        }
        XCTAssertEqual(UsageCollector.sessionKey(.grok, session: "S1"), "grok:s1")
        XCTAssertNil(UsageCollector.sessionKey(.copilot, session: ""))
    }

    func test_passesItsOptionsAndCacheFolder() async throws {
        let seen = folder.appendingPathComponent("seen")
        let engine = try engine("echo \"$TOKSCALE_CONFIG_DIR|$@\" > '\(seen.path)'\n" + output(encode([])), offline: true, home: URL(fileURLWithPath: "/h"))
        _ = try await UsageCollector(engine: engine).collect(timeZone: utc)
        XCTAssertEqual(try String(contentsOf: seen, encoding: .utf8), "\(folder.path)/cache|--offline --home /h\n")
    }

    func test_failuresAreErrors() async throws {
        func error(_ engine: UsageEngine) async -> UsageEngineError? {
            do { _ = try await UsageCollector(engine: engine).collect(timeZone: utc); return nil } catch { return error as? UsageEngineError }
        }
        let missing = await error(UsageEngine(executable: nil, cacheDirectory: folder))
        XCTAssertEqual(missing, .notFound)
        let failed = await error(try engine("echo noise >&2; echo 'crossbar-engine: broken' >&2; exit 3"))
        XCTAssertEqual(failed, .failed("crossbar-engine: broken"))
        let whole = encode([Event(id: 1, harness: "codex", timestamp: hour, session: "s")])
        var badIndex = encode([])
        badIndex.replaceSubrange(20..<24, with: [1, 0, 0, 0])
        badIndex.append(Data(repeating: 0, count: 84))
        let old = Data("CBUSAGE2".utf8) + whole.dropFirst(8)
        for (name, data) in ["cut": whole.dropLast(), "longer": whole + [0], "old": old, "empty": Data(), "index": badIndex] {
            let unreadable = await error(try engine(try output(Data(data))))
            XCTAssertEqual(unreadable, .unreadable, name)
        }
    }

    func test_hoursFollowTheZone() async throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Kathmandu")) // +05:45
        let ids = [sessionID.lowercased(), "01a20b2c-ab9a-7b50-bcc8-b5156fe0abb9"]
        let events = (0..<120).map { minute in
            Event(id: UInt8(minute), harness: "codex", timestamp: hour + minute * 60_000, session: ids[minute % 2])
        }
        let collector = try UsageCollector(engine: engine(output(encode(events))))
        let rows = try await collector.collect(timeZone: zone).report.rows
        XCTAssertEqual(rows.map(\.requests), [15, 60, 45])
        XCTAssertEqual(rows.map { Int($0.hourStart.timeIntervalSince1970) - hour / 1000 }, [-2_700, 900, 4_500])
        XCTAssertEqual(rows.map(\.sessionKeys), Array(repeating: Set(ids.map { "codex:\($0)" }), count: 3))
    }

    func test_engineTimeoutAllowsGracefulTermination() async throws {
        var engine = try engine("""
        trap 'echo term > "$TOKSCALE_CONFIG_DIR/term"; exit 0' TERM
        for i in 1 2 3 4 5; do sleep 1; done
        """)
        // Long enough for a busy Mac to start the shell and set the trap.
        engine.timeout = .seconds(2)
        do {
            _ = try await UsageCollector(engine: engine).collect(timeZone: utc)
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? UsageEngineError, .failed("Timed out."))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: engine.cacheDirectory.appendingPathComponent("term").path))
    }

    func test_engineTimeoutKillsAnEngineIgnoringTermination() async throws {
        var engine = try engine("trap '' TERM; sleep 8 & exec sleep 7")
        engine.timeout = .milliseconds(300)
        let start = Date()
        do {
            _ = try await UsageCollector(engine: engine).collect(timeZone: utc)
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? UsageEngineError, .failed("Timed out."))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func test_cancellingEndsTheEngine() async throws {
        let engine = try engine("exec sleep 30")
        let start = Date()
        let task = Task { [utc] in try await UsageCollector(engine: engine).collect(timeZone: utc) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)
    }

    func test_locateFindsTheEngineBesideTheProgramInItsAppOrItsCheckout() throws {
        func place(_ path: String) throws -> URL {
            let url = folder.resolvingSymlinksInPath().appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: 0o755])
            return url
        }
        let helper = try place("A.app/Contents/Helpers/crossbar-engine")
        for program in ["A.app/Contents/MacOS/CrossBar", "A.app/Contents/Helpers/crossbar"] {
            XCTAssertEqual(UsageEngine.locate(environment: [:], program: try place(program))?.path, helper.path)
        }
        let built = try place("repo/engine/target/release/crossbar-engine")
        XCTAssertEqual(UsageEngine.locate(environment: [:], program: try place("repo/.build/debug/crossbar-cli"))?.path, built.path)
        XCTAssertEqual(UsageEngine.locate(environment: ["CROSSBAR_ENGINE": built.path], program: helper)?.path, built.path)
    }
}
