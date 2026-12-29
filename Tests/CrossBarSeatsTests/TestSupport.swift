import Foundation
import os
import XCTest
@testable import CrossBarSeats

/// A unique temporary folder that stands in for the home directory; tests never touch the real one.
final class TestHome {
    let url: URL

    init() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CrossBarSeatsTests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    var lockFile: URL { url.appendingPathComponent("SignIns/.lock") }
    var journal: ChangeJournal { ChangeJournal(beside: lockFile) }

    /// A controller as a new run of CrossBar makes it.
    func controller(_ seats: any SeatAdapter...) -> SeatController {
        SeatController(adapters: seats, lockFile: lockFile, lockWait: .milliseconds(50))
    }
}

extension SeatController {
    /// The part of a browser sign-in that comes before the browser.
    func prepare(_ account: AccountKey, _ app: SeatApp) async throws {
        do { _ = try await signInWithBrowser(app, to: account) } catch let error as SeatError where error.message.contains("no browser") {}
    }
}

/// A desktop app that only exists here.
final class FakeApp: ManagedApp {
    private struct State {
        var instances: [AppInstance]
        var opened: [URL?] = []
        var quits: [Int32] = []
        var staysOpen = false
        var stubborn: Int32?
        var onQuit: (@Sendable () -> Void)?
        var onOpen: (@Sendable () -> Void)?
    }

    private let state: OSAllocatedUnfairLock<State>
    let installed: Bool

    init(running: [AppInstance] = [], installed: Bool = true) {
        state = OSAllocatedUnfairLock(initialState: State(instances: running))
        self.installed = installed
    }

    convenience init(running: Bool) {
        self.init(running: running ? [AppInstance(pid: 500, bundle: URL(fileURLWithPath: "/Applications/Fake.app"))] : [])
    }

    func isInstalled() -> Bool { installed }
    func instances() async -> [AppInstance] { state.withLock { $0.instances } }

    func requestQuit(_ instance: AppInstance) async {
        let hook = state.withLock { state -> (@Sendable () -> Void)? in
            state.quits.append(instance.pid)
            guard !state.staysOpen, state.stubborn != instance.pid else { return nil }
            state.instances.removeAll { $0 == instance }
            return state.onQuit
        }
        hook?()
    }

    func open(_ bundle: URL?) async throws {
        let hook = state.withLock { state -> (@Sendable () -> Void)? in
            state.opened.append(bundle)
            state.instances.append(AppInstance(pid: 600 + Int32(state.opened.count), bundle: bundle))
            return state.onOpen
        }
        hook?()
    }

    func startCopy() { state.withLock { $0.instances.append(AppInstance(pid: 999, bundle: nil)) } }
    func stayOpen() { state.withLock { $0.staysOpen = true } }
    /// Opens a second copy that never quits.
    func openStubbornCopy() {
        state.withLock {
            $0.instances.append(AppInstance(pid: 999, bundle: nil))
            $0.stubborn = 999
        }
    }
    /// Runs as the app quits, for what a real one writes on its way out.
    func onQuit(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.onQuit = body } }
    func onOpen(_ body: @escaping @Sendable () -> Void) { state.withLock { $0.onOpen = body } }
    var opened: [URL?] { state.withLock { $0.opened } }
    var quits: [Int32] { state.withLock { $0.quits } }
}

/// The running processes, as a test sets them.
final class FakeProcesses: ProcessList {
    private let state = OSAllocatedUnfairLock<(list: [RunningProcess]?, next: [RunningProcess]?)>(initialState: ([], nil))

    func all() throws -> [RunningProcess] {
        let list = state.withLock { state -> [RunningProcess]? in
            defer { if let next = state.next { state = (next, nil) } }
            return state.list
        }
        guard let list else { throw SeatError("CrossBar couldn't read the list of running programs.") }
        return list
    }

    func set(_ list: [RunningProcess]) { state.withLock { $0 = (list, nil) } }
    /// What every look after the next one sees.
    func setAfterNextLook(_ list: [RunningProcess]) { state.withLock { $0.next = list } }
    func makeUnreadable() { state.withLock { $0 = (nil, nil) } }
}

extension RunningProcess {
    static func fake(
        _ pid: Int32, _ executable: String, _ arguments: [String]? = nil, parent: Int32 = 1, started: Date? = nil
    ) -> RunningProcess {
        RunningProcess(
            pid: pid, parent: parent, started: started, executable: executable,
            arguments: [executable] + (arguments ?? []))
    }
}

struct FakeActivity: ClaudeActivity {
    var entrypoints: Set<String> = []
    func recentEntrypoints() async -> Set<String> { entrypoints }
}

/// A Keychain item that misbehaves on writes.
final class FaultyItem: LoginItem {
    enum Fault: Sendable {
        /// The Keychain refuses.
        case refuses
        /// The write reports success and stores something else.
        case stores(Data)
    }

    let wrapped: MemoryLoginItem
    /// One per write, first to last; later writes work.
    private let faults: OSAllocatedUnfairLock<[Fault?]>

    init(_ wrapped: MemoryLoginItem, _ faults: [Fault?]) {
        self.wrapped = wrapped
        self.faults = OSAllocatedUnfairLock(initialState: faults)
    }

    func read() throws -> Data? { try wrapped.read() }
    func write(_ data: Data) throws {
        switch faults.withLock({ $0.isEmpty ? nil : $0.removeFirst() }) {
        case .refuses: throw SeatError("The Keychain refused.")
        case .stores(let other): try wrapped.write(other)
        case nil: try wrapped.write(data)
        }
    }
    func delete() throws { try wrapped.delete() }
    func modifiedAt() throws -> Date? { try wrapped.modifiedAt() }
    func serviceHasItem() throws -> Bool { try wrapped.serviceHasItem() }
}

/// A Keychain item that tells the test when it is written.
struct WatchedItem: LoginItem {
    let wrapped: MemoryLoginItem
    let onWrite: @Sendable () -> Void
    func read() throws -> Data? { try wrapped.read() }
    func write(_ data: Data) throws {
        onWrite()
        try wrapped.write(data)
    }
    func delete() throws {
        onWrite()
        try wrapped.delete()
    }
    func modifiedAt() throws -> Date? { try wrapped.modifiedAt() }
    func serviceHasItem() throws -> Bool { try wrapped.serviceHasItem() }
}

/// A store that can't save, so nothing may be replaced.
struct RefusingStore: SavedSignInStore {
    let wrapped: MemorySignInStore
    func notes(_ app: SeatApp) throws -> [AccountKey: SavedNote] { wrapped.notes(app) }
    func load(_ app: SeatApp, _ key: AccountKey) throws -> SavedSignIn? { wrapped.load(app, key) }
    func write(_ copy: SavedSignIn, _ app: SeatApp, marks: SavedMarks) throws { throw SeatError("The Keychain is locked.") }
    func forget(_ app: SeatApp, _ key: AccountKey) throws { wrapped.forget(app, key) }
}

extension AppTiming {
    static let test = AppTiming(
        quit: .milliseconds(200), confirm: .milliseconds(200), settle: .milliseconds(20), poll: .milliseconds(10),
        check: .milliseconds(200))
}

func json(_ object: [String: Any]) -> Data { try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) }

func object(_ data: Data?) -> [String: Any] {
    data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
}

func jwt(_ claims: [String: Any]) -> String {
    let payload = json(claims).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    return "e30.\(payload).sig"
}

func write(_ data: Data, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}

@discardableResult
func assertRefused(
    _ expression: @autoclosure () async throws -> some Any, _ text: String = "", file: StaticString = #filePath, line: UInt = #line
) async -> SeatError? {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch let error as SeatError {
        if !text.isEmpty { XCTAssertTrue(error.message.contains(text), error.message, file: file, line: line) }
        return error
    } catch {
        XCTFail("unexpected error \(error)", file: file, line: line)
    }
    return nil
}
