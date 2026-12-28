import Foundation
import os
import XCTest
@testable import CrossBarLink

/// A program that only exists here. It ends when its input is closed.
final class FakeRun: ProgramRun {
    private struct State {
        var hasEnded = false
        var signals: [String] = []
    }

    let events: AsyncStream<ProgramEvent>
    private let report: AsyncStream<ProgramEvent>.Continuation
    private let state = OSAllocatedUnfairLock(initialState: State())

    init() { (events, report) = AsyncStream.makeStream(of: ProgramEvent.self) }

    func end(_ status: Int32) {
        guard state.withLock({ state in defer { state.hasEnded = true }; return !state.hasEnded }) else { return }
        report.yield(.ended(status))
        report.finish()
    }

    var signals: [String] { state.withLock { $0.signals } }
    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    func closeInput() {
        state.withLock { $0.signals.append("close") }
        end(0)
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
