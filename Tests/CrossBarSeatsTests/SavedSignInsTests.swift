import CrossBarSystem
import Foundation
import os
import XCTest
@testable import CrossBarSeats

/// CrossBar's own Keychain service, held in memory.
final class MemoryItems: PrivateItems {
    enum Fault { case none, refusesWrites, garblesWrites }

    private let state = OSAllocatedUnfairLock<(items: [String: (data: Data, note: Data)], fault: Fault, loads: Int, saves: Int)>(
        initialState: ([:], .none, 0, 0))

    func notes() throws -> [String: Data] { state.withLock { $0.items.mapValues(\.note) } }
    func load(_ account: String) throws -> Data? { state.withLock { $0.loads += 1; return $0.items[account]?.data } }
    func save(_ data: Data, note: Data, account: String) throws {
        try state.withLock {
            switch $0.fault {
            case .none: $0.items[account] = (data, note)
            case .refusesWrites: throw SeatError("The Keychain is locked.")
            case .garblesWrites: $0.items[account] = (Data("x".utf8), note)
            }
            $0.saves += 1
        }
    }
    func delete(_ account: String) throws { state.withLock { $0.items[account] = nil } }

    func fail(_ fault: Fault) { state.withLock { $0.fault = fault } }
    var accounts: Set<String> { state.withLock { Set($0.items.keys) } }
    var loads: Int { state.withLock { $0.loads } }
    var saves: Int { state.withLock { $0.saves } }
}

private func claudePayload(_ account: String, refresh: String) -> Data {
    json(["claudeAiOauth": ["accountUuid": account, "organizationUuid": "org", "refreshToken": refresh]])
}

private func codexPayload(_ account: String, _ email: String) -> Data {
    json(["tokens": ["id_token": jwt(["email": email]), "account_id": account]])
}

final class AccountKeyTests: XCTestCase {
    func test_keysAreTheSameOnEveryMac() {
        XCTAssertEqual(AccountKey(provider: "antigravity", identity: "one@example.com").rawValue, "antigravity:d25354f658256d39")
    }

    func test_caseDoesNotMatterAndTheOrganizationDoes() {
        XCTAssertEqual(AccountKey(provider: "codex", identity: "ID/One@Example.com"), AccountKey(provider: "codex", identity: "id/one@example.com"))
        XCTAssertNotEqual(AccountKey(provider: "claude", identity: "a/o1"), AccountKey(provider: "claude", identity: "a/o2"))
        XCTAssertNotEqual(AccountKey(provider: "claude", identity: "a"), AccountKey(provider: "codex", identity: "a"))
        XCTAssertEqual(SeatApp.claudeApp.key("a/o"), SeatApp.claudeCode.key("a/o"))
    }

    func test_anAccountWithoutAnIdentityHasAKeyOfItsMac() throws {
        let (mac, account) = (UUID(), UUID())
        let key = AccountKey.local(provider: "zai", mac: mac, account: account)
        XCTAssertEqual(key.rawValue, "zai:local-\(mac.uuidString.lowercased())-\(account.uuidString.lowercased())")
        XCTAssertNotEqual(key, .local(provider: "zai", mac: UUID(), account: account))
        XCTAssertEqual(key.provider, "zai")
    }

    func test_aKeyIsOneStringInJSON() throws {
        let key = AccountKey(provider: "claude", identity: "a/o")
        XCTAssertEqual(try JSONDecoder().decode([AccountKey].self, from: JSONEncoder().encode([key])), [key])
        XCTAssertEqual(String(decoding: try JSONEncoder().encode([key]), as: UTF8.self), "[\"\(key.rawValue)\"]")
        XCTAssertEqual(key.shortName.count, 8)
        XCTAssertTrue(key.rawValue.hasPrefix("claude:\(key.shortName)"))
    }
}

final class SavedSignInsTests: XCTestCase {
    private var home: TestHome!

    override func setUp() { home = TestHome() }
    override func tearDown() { home.tearDown() }

    func test_keychainItemsShowNoAddressAndUnchangedSignInsAreNotOpened() throws {
        let items = MemoryItems()
        let store = KeychainSignInStore(items: items)
        let first = Date(timeIntervalSince1970: 1_000)
        try store.save(.codex, identity: "id/one@example.com", payload: Data("1".utf8), now: first)
        try store.save(.codex, identity: "id/one@example.com", payload: Data("1".utf8), now: Date())

        let key = SeatApp.codex.key("id/one@example.com")
        XCTAssertEqual(items.accounts, ["codex|\(key.rawValue)"])
        XCTAssertFalse(try items.notes().values.contains { String(decoding: $0, as: UTF8.self).contains("example") })
        XCTAssertEqual(try store.ready(.codex), [key])
        XCTAssertTrue(try store.ready(.claudeCode).isEmpty)
        XCTAssertEqual(items.saves, 1)
        XCTAssertEqual(items.loads, 0)

        try store.save(.codex, identity: "id/one@example.com", payload: Data("2".utf8), now: Date(timeIntervalSince1970: 2_000))
        let copy = try XCTUnwrap(store.load(.codex, key))
        XCTAssertEqual(copy.payload, Data("2".utf8))
        XCTAssertEqual(copy.savedAt, first)
        XCTAssertEqual(copy.capturedAt, Date(timeIntervalSince1970: 2_000))
        try store.forget(.codex, key)
        XCTAssertNil(try store.load(.codex, key))
    }

    func test_anOutgoingSignInHasToReadBack() throws {
        let items = MemoryItems()
        let store = KeychainSignInStore(items: items)
        for fault in [MemoryItems.Fault.refusesWrites, .garblesWrites] {
            items.fail(fault)
            XCTAssertThrowsError(try store.saveOutgoing(.codex, identity: "a", payload: Data("1".utf8), now: Date())) {
                XCTAssertTrue($0.localizedDescription.contains("current sign-in couldn't be saved"), $0.localizedDescription)
            }
        }
        items.fail(.none)
        // The note says the copy is there and unchanged, while its content is damaged.
        XCTAssertThrowsError(try store.load(.codex, SeatApp.codex.key("a")))
        try store.saveOutgoing(.codex, identity: "a", payload: Data("1".utf8), now: Date())
        XCTAssertEqual(try store.load(.codex, SeatApp.codex.key("a"))?.payload, Data("1".utf8))
    }

    func test_filesKeepTheFolderAndFormatOfEarlierVersions() throws {
        let store = FileSignInStore(root: home.url)
        try store.save(.claudeApp, identity: "a/o", payload: Data("1".utf8), now: Date(timeIntervalSince1970: 1_000))

        let name = "\(sha256Hex(Data("a/o".utf8)).prefix(32)).json"
        let file = home.url.appendingPathComponent("claudeDesktop/\(name)")
        let saved = object(try Data(contentsOf: file))
        XCTAssertEqual(Set(saved.keys), ["identity", "savedAt", "capturedAt", "payload"])
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(store.load(.claudeApp, SeatApp.claudeApp.key("a/o"))?.payload, Data("1".utf8))
        try store.forget(.claudeApp, SeatApp.claudeApp.key("a/o"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

final class SignInMigrationTests: XCTestCase {
    private var home: TestHome!
    private var items: MemoryItems!
    private var files: FileSignInStore!
    private var store: KeychainSignInStore!

    override func setUp() {
        home = TestHome()
        items = MemoryItems()
        files = FileSignInStore(root: home.url)
        store = KeychainSignInStore(items: items)
    }

    override func tearDown() { home.tearDown() }

    private var migration: SignInMigration {
        SignInMigration(
            files: files, store: store, lockFile: home.url.appendingPathComponent(".lock"), lockWait: .milliseconds(50))
    }

    private func copy(_ identity: String, _ payload: Data, captured: Double? = 3_000.123456) -> SavedSignIn {
        SavedSignIn(
            identity: identity, savedAt: Date(timeIntervalSince1970: 1_000.5), lastUsedAt: Date(timeIntervalSince1970: 2_000.25),
            capturedAt: captured.map(Date.init(timeIntervalSince1970:)), payload: payload)
    }

    func test_copiesMoveUnchangedAndTheFilesGo() async throws {
        let claude = copy("a/org", claudePayload("a", refresh: "r"))
        let codex = copy("id/one@example.com", codexPayload("id", "one@example.com"), captured: nil)
        let desktop = copy("a/org", Data("encrypted".utf8))
        try files.write(claude, .claudeCode, marks: SavedMarks())
        try files.write(codex, .codex, marks: SavedMarks())
        try files.write(desktop, .claudeApp, marks: SavedMarks())

        let report = await migration.run()

        XCTAssertEqual(report, .init(moved: 2))
        XCTAssertEqual(try store.load(.claudeCode, SeatApp.claudeCode.key("a/org")), claude)
        XCTAssertEqual(try store.load(.codex, SeatApp.codex.key("id/one@example.com")), codex)
        XCTAssertTrue(files.files(.claudeCode).isEmpty)
        XCTAssertTrue(files.files(.codex).isEmpty)
        XCTAssertEqual(files.copies(.claudeApp), [desktop], "the Claude app's copies stay files")
        let again = await migration.run()
        XCTAssertEqual(again, .init())
    }

    func test_anyFailureKeepsTheFile() async throws {
        let claude = copy("a/org", claudePayload("a", refresh: "r"))
        try files.write(claude, .claudeCode, marks: SavedMarks())
        for fault in [MemoryItems.Fault.refusesWrites, .garblesWrites] {
            items.fail(fault)
            let report = await migration.run()
            XCTAssertEqual(report.moved, 0)
            XCTAssertEqual(report.kept.count, 1)
            XCTAssertFalse(report.kept[0].contains("a/org"))
            XCTAssertEqual(files.copies(.claudeCode), [claude])
        }
    }

    func test_filesThatDoNotProveTheirAccountStay() async throws {
        try files.write(copy("b/org", claudePayload("a", refresh: "r")), .claudeCode, marks: SavedMarks())
        try write(Data("{".utf8), to: home.url.appendingPathComponent("codex/broken.json"))
        let report = await migration.run()
        XCTAssertEqual(report.moved, 0)
        XCTAssertEqual(report.kept.count, 2)
        XCTAssertTrue(items.accounts.isEmpty)
        XCTAssertEqual(files.files(.claudeCode).count + files.files(.codex).count, 2)
    }

    func test_aFileOfTwoAccountsStays() async throws {
        try files.write(copy("a/org", claudePayload("a", refresh: "r")), .claudeCode, marks: SavedMarks())
        try files.write(copy("b/org", claudePayload("b", refresh: "r")), .claudeCode, marks: SavedMarks())
        let mixed = json([
            "claudeAiOauth": ["accountUuid": "c", "organizationUuid": "org", "refreshToken": "rc"], "oauthAccount": ["accountUuid": "a"]
        ])
        try files.write(copy("c/org", mixed), .claudeCode, marks: SavedMarks())
        let report = await migration.run()
        XCTAssertEqual(report.moved, 1)
        XCTAssertEqual(report.kept.count, 2)
        XCTAssertEqual(files.files(.claudeCode).count, 2)

        // The account has signed in again since, so its file is of no use any more.
        let newer = copy("c/org", claudePayload("c", refresh: "new"), captured: 9_000)
        try store.write(newer, .claudeCode, marks: SavedMarks())
        let later = await migration.run()
        XCTAssertEqual(later.kept.count, 1)
        XCTAssertFalse(files.copies(.claudeCode).contains { $0.identity == "c/org" })
        XCTAssertEqual(try store.load(.claudeCode, SeatApp.claudeCode.key("c/org")), newer)
    }

    func test_theNewerCopyWins() async throws {
        let key = SeatApp.claudeCode.key("a/org")
        let newer = copy("a/org", claudePayload("a", refresh: "new"), captured: 9_000)
        try store.write(newer, .claudeCode, marks: SavedMarks())
        try files.write(copy("a/org", claudePayload("a", refresh: "old")), .claudeCode, marks: SavedMarks())
        _ = await migration.run()
        XCTAssertEqual(try store.load(.claudeCode, key), newer)
        XCTAssertTrue(files.files(.claudeCode).isEmpty)

        // An earlier version that is still in use has saved again.
        let latest = copy("a/org", claudePayload("a", refresh: "latest"), captured: 10_000)
        try files.write(latest, .claudeCode, marks: SavedMarks())
        _ = await migration.run()
        XCTAssertEqual(try store.load(.claudeCode, key), latest)
    }

    func test_aChangeUnderWayPostponesTheMove() async throws {
        try files.write(copy("a/org", claudePayload("a", refresh: "r")), .claudeCode, marks: SavedMarks())
        let held = try XCTUnwrap(ChangeLock.acquire(home.url.appendingPathComponent(".lock")))
        let report = await migration.run()
        withExtendedLifetime(held) {}
        XCTAssertTrue(report.wasBusy)
        XCTAssertEqual(files.files(.claudeCode).count, 1)
    }
}
