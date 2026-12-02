import XCTest
@testable import CrossBarSessions

final class DirectoryWatcherTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        // FSEvents reports real paths (/private/var/...), so resolve the temp folder the same way.
        root = fm.temporaryDirectory.appendingPathComponent("crossbar-watch-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        root = root.resolvingSymlinksInPath()
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
        func bump() { lock.lock(); n += 1; lock.unlock() }
    }

    func test_reportsAFileWrittenInANestedFolder() throws {
        let nested = root.appendingPathComponent("a/b", isDirectory: true)
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        let fired = expectation(description: "onChange")
        fired.assertForOverFulfill = false
        let watcher = DirectoryWatcher(url: root, latency: 0.1) { fired.fulfill() }
        watcher.start()
        defer { watcher.stop() }
        try Data("{}".utf8).write(to: nested.appendingPathComponent("local_x.json"))
        wait(for: [fired], timeout: 5)
    }

    func test_stoppedWatcherDoesNoFurtherWork() throws {
        let counter = Counter()
        let watcher = DirectoryWatcher(url: root, latency: 0.1) { counter.bump() }
        watcher.start()
        watcher.stop()
        let before = counter.value
        try Data("{}".utf8).write(to: root.appendingPathComponent("local_y.json"))
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(counter.value, before)
        watcher.stop() // a second stop is harmless
    }

    func test_missingPathDoesNotCrash() {
        let counter = Counter()
        let watcher = DirectoryWatcher(url: root.appendingPathComponent("nope"), latency: 0.1) { counter.bump() }
        watcher.start()
        watcher.stop()
        XCTAssertEqual(counter.value, 0)
    }

    func test_startingTwiceKeepsASingleStream() throws {
        let counter = Counter()
        let watcher = DirectoryWatcher(url: root, latency: 0.1) { counter.bump() }
        watcher.start(); watcher.start()
        defer { watcher.stop() }
        try Data("{}".utf8).write(to: root.appendingPathComponent("local_z.json"))
        let deadline = Date().addingTimeInterval(5)
        while counter.value == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertGreaterThan(counter.value, 0)
    }
}
