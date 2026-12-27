import Foundation
import os
import XCTest
@testable import CrossBarLink

/// A program that only exists here. It ends when its input is closed, unless told otherwise.
final class FakeRun: ProgramRun {
    private struct State {
        var sent: [Data] = []
        var hasEnded = false
        var isStubborn = false
        var signals: [String] = []
    }

    let events: AsyncStream<ProgramEvent>
    private let report: AsyncStream<ProgramEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())
    /// What it says once it has read a line.
    private let answer: @Sendable (FakeRun, [String: Any]) -> Void

    init(isStubborn: Bool = false, answer: @escaping @Sendable (FakeRun, [String: Any]) -> Void = { _, _ in }) {
        (events, report) = AsyncStream.makeStream(of: ProgramEvent.self)
        self.answer = answer
        state.withLock { $0.isStubborn = isStubborn }
    }

    /// Ready as soon as it is greeted.
    static func ready(port: Int? = nil) -> FakeRun {
        FakeRun { run, message in
            if message["type"] as? String == "hello" { run.sayReady(port: port) }
        }
    }

    func sayReady(port: Int? = nil) {
        say(#"{"type":"ready","protocol":1,"version":"0.1.0"\#(port.map { ",\"port\":\($0)" } ?? "")}"#)
    }

    func say(_ line: String) { report.yield(.line(Data(line.utf8))) }

    func end(_ status: Int32) {
        guard state.withLock({ state in defer { state.hasEnded = true }; return !state.hasEnded }) else { return }
        report.yield(.ended(status))
        report.finish()
    }

    var sent: [[String: Any]] { state.withLock { $0.sent }.map(object) }
    var types: [String] { sent.compactMap { $0["type"] as? String } }
    var signals: [String] { state.withLock { $0.signals } }
    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    func send(_ line: Data) {
        state.withLock { $0.sent.append(line) }
        answer(self, object(line))
    }

    func closeInput() { note("close", ends: 0) }
    func terminate() { note("terminate", ends: -15) }
    func kill() {
        state.withLock { $0.signals.append("kill") }
        end(-9)
    }

    private func note(_ signal: String, ends status: Int32) {
        state.withLock { $0.signals.append(signal) }
        if !state.withLock({ $0.isStubborn }) { end(status) }
    }
}

final class Box<Value: Sendable>: Sendable {
    private let lock: OSAllocatedUnfairLock<Value>
    init(_ value: Value) { lock = OSAllocatedUnfairLock(initialState: value) }
    var value: Value { lock.withLock { $0 } }
    func change(_ body: @Sendable (inout Value) -> Void) { lock.withLock { body(&$0) } }
}

func object(_ line: Data) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
}

extension XCTestCase {
    @MainActor
    func waitUntil(
        timeout: Duration = .seconds(5), _ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Timed out waiting", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func temporaryFolder() -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CrossBarLinkTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }
}
