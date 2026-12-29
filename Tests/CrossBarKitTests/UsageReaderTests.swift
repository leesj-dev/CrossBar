import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class UsageReaderTests: XCTestCase {
    func testAppSettingsDetermineExpiration() async throws {
        XCTAssertEqual(RefreshSetting.minutesKey, "refreshIntervalMinutes")
        XCTAssertEqual(LogLevelSetting.key, "logLevel")
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let account = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let fetched = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 660)
        cache(weekly(account, used: 20, refreshedAt: fetched), in: defaults)
        for minutes in [1, 30] {
            defaults.set(minutes, forKey: RefreshSetting.minutesKey)
            let result = try providers(in: UsageReader.read(defaults))[account.cardID]
            XCTAssertEqual(result?["stale"] as? Bool, minutes == 1)
            XCTAssertEqual(result?["expiresAt"] as? String, CrossBarISO8601.string(from: fetched.addingTimeInterval(Double(minutes * 120))))
        }
    }

    private func cache(_ snapshot: AccountSnapshot, in defaults: UserDefaults) {
        let cache = AccountSnapshotCache(userDefaults: defaults)
        cache.save(cache.load().merging([snapshot.cardID: snapshot]) { $1 })
    }

    private func weekly(_ account: Account, used: Double, refreshedAt: Date = Date()) -> AccountSnapshot {
        AccountSnapshot(
            cardID: account.cardID,
            displayName: account.kind.displayName,
            lines: [.progress(label: "Weekly", used: used, limit: 100, format: .percent)],
            refreshedAt: refreshedAt
        )
    }

    private func providers(in result: UsageReadResult) throws -> [String: [String: Any]] {
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: result.data) as? [String: Any])
        return try XCTUnwrap(root["providers"] as? [String: [String: Any]])
    }

    func testPrintsEveryCachedAccountFromTheAppDomain() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let codex = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let claude = await store.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))
        await store.added(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "k")))
        cache(weekly(codex, used: 20), in: defaults)
        cache(weekly(claude, used: 30), in: defaults)

        let result = try UsageReader.read(defaults)
        let providers = try providers(in: result)

        XCTAssertTrue(result.hasSnapshots)
        XCTAssertEqual(Set(providers.keys), [codex.cardID, claude.cardID])
        let resources = try XCTUnwrap(providers[codex.cardID]?["resources"] as? [String: Any])
        XCTAssertEqual((resources["weekly"] as? [String: Any])?["used"] as? Double, 20)
        XCTAssertEqual(providers[codex.cardID]?["displayName"] as? String, "ChatGPT · Work")
    }

    func testProviderKindNamesEveryAccountOfThatKindAndCardIDNamesOne() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let first = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let second = await store.added(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "k")))
        let claude = await store.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))
        for account in [first, second, claude] {
            cache(weekly(account, used: 10), in: defaults)
        }

        XCTAssertEqual(Set(try providers(in: UsageReader.read(defaults, token: "codex")).keys), [first.cardID, second.cardID])
        XCTAssertEqual(Set(try providers(in: UsageReader.read(defaults, token: "Codex")).keys), [first.cardID, second.cardID])
        XCTAssertEqual(Set(try providers(in: UsageReader.read(defaults, token: second.cardID)).keys), [second.cardID])
        XCTAssertEqual(Set(try providers(in: UsageReader.read(defaults, token: "claude")).keys), [claude.cardID])
    }

    func testAnAccountIsStaleOnlyOnceTheAppShowsItsValuesAsOld() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let recent = await store.added(kind: .claude, label: "Recent", credential: .oauth(.init(accessToken: "k")))
        let old = await store.added(kind: .claude, label: "Old", credential: .oauth(.init(accessToken: "k")))
        let now = Date()
        cache(weekly(recent, used: 10, refreshedAt: now.addingTimeInterval(-6 * 60)), in: defaults)
        cache(weekly(old, used: 10, refreshedAt: now.addingTimeInterval(-11 * 60)), in: defaults)

        let providers = try providers(in: UsageReader.read(defaults))

        XCTAssertEqual(providers[recent.cardID]?["stale"] as? Bool, false, "refreshed 6 minutes ago")
        XCTAssertEqual(providers[old.cardID]?["stale"] as? Bool, true, "refreshed 11 minutes ago")
        let app = LimitsStore.forTesting([], defaults: defaults, now: { now })
        app.snapshots = AccountSnapshotCache(userDefaults: defaults).load()
        XCTAssertNil(app.stalenessHint(for: recent.cardID))
        XCTAssertNotNil(app.stalenessHint(for: old.cardID))
    }

    func testUnknownProviderThrowsEvenWhenNothingIsCached() async {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))

        XCTAssertThrowsError(try UsageReader.read(defaults, token: "cursor")) { error in
            guard case UsageReaderError.unknownProvider(let token) = error else {
                return XCTFail("unexpected error \(error)")
            }
            XCTAssertEqual(token, "cursor")
        }
        XCTAssertThrowsError(try UsageReader.read(defaults, token: "codex@00000000"))
    }

    func testAnEntryThisBuildCannotReadLeavesTheOtherAccountsReadable() throws {
        let defaults = isolatedDefaults()
        defaults.set(StoredAccountList.data, forKey: AccountStore.storageKey)
        cache(weekly(StoredAccountList.claude, used: 20), in: defaults)

        let result = try UsageReader.read(defaults)

        XCTAssertEqual(Set(try providers(in: result).keys), [StoredAccountList.claude.cardID])
    }

    func testNothingFetchedYetPrintsTheEmptyEnvelope() async throws {
        let defaults = isolatedDefaults()
        let empty = try UsageReader.read(defaults)
        XCTAssertFalse(empty.hasSnapshots)
        XCTAssertTrue(try providers(in: empty).isEmpty)

        let store = AccountStore.forTesting(defaults: defaults)
        await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let unfetched = try UsageReader.read(defaults, token: "codex")
        XCTAssertFalse(unfetched.hasSnapshots)
        XCTAssertTrue(try providers(in: unfetched).isEmpty)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: unfetched.data) as? [String: Any])
        XCTAssertEqual(root["schema"] as? String, "crossbar.limits.v2")
    }

    func testAccountIDsUseTheSameMatchingAsTheProviderArgument() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let work = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let home = await store.added(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "k")))
        let claude = await store.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))

        XCTAssertEqual(try UsageReader.accountIDs(in: defaults), [work.cardID, home.cardID, claude.cardID])
        XCTAssertEqual(try UsageReader.accountIDs(in: defaults, token: "Codex"), [work.cardID, home.cardID])
        XCTAssertEqual(try UsageReader.accountIDs(in: defaults, token: home.cardID.uppercased()), [home.cardID])
        XCTAssertThrowsError(try UsageReader.accountIDs(in: defaults, token: "cursor"))
        XCTAssertEqual(try UsageReader.accountIDs(in: isolatedDefaults()), [], "no accounts is not an unknown provider")
    }

    func testFetchedAtGivesEachListedAccountsSavedReadingTime() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let codex = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let claude = await store.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))
        let unfetched = await store.added(kind: .codex, label: "Home", credential: .oauth(.init(accessToken: "k")))
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        cache(weekly(codex, used: 10, refreshedAt: when), in: defaults)
        cache(weekly(claude, used: 10, refreshedAt: when.addingTimeInterval(60)), in: defaults)

        let fetched = UsageReader.fetchedAt(defaults, accountIDs: [codex.cardID, unfetched.cardID, "cursor@00000000"])

        XCTAssertEqual(fetched, [codex.cardID: when])
    }

    func testReadingByAccountIDsPrintsOnlyThoseAccounts() async throws {
        let defaults = isolatedDefaults()
        let store = AccountStore.forTesting(defaults: defaults)
        let codex = await store.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "k")))
        let claude = await store.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "k")))
        cache(weekly(codex, used: 10), in: defaults)
        cache(weekly(claude, used: 10), in: defaults)

        let result = UsageReader.read(defaults, accountIDs: [claude.cardID, "cursor@00000000"])

        XCTAssertTrue(result.hasSnapshots)
        XCTAssertEqual(Set(try providers(in: result).keys), [claude.cardID])
        XCTAssertFalse(UsageReader.read(defaults, accountIDs: []).hasSnapshots)
    }
}
