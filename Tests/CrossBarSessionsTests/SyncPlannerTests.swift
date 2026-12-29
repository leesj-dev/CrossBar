import XCTest
@testable import CrossBarSessions

final class SyncPlannerTests: XCTestCase {
    // Same ids as the original tool's tests, so key order (a, b, c) matches.
    private let keyA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa/a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0"
    private let keyB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb/b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0"
    private let keyC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc/c0c0c0c0-c0c0-4c0c-8c0c-c0c0c0c0c0c0"
    private let noHint = ArchiveHint(exists: false, known: false, ids: [])

    private func sid(_ n: Int) -> String {
        let d = String(n)
        let r = { (k: Int) in String(repeating: d, count: k) }
        return "local_\(r(8))-\(r(4))-4\(r(3))-8\(r(3))-\(r(12))"
    }

    private func rec(_ id: String, activity: Double = 1000, archived: Bool = false, title: String? = nil,
                     mtime: Double = 1000) -> SessionRecord {
        let json = "{\"sessionId\":\"\(id)\",\"cliSessionId\":\"cli-\(id)\",\"lastActivityAt\":\(Int(activity)),"
            + "\"isArchived\":\(archived),\"title\":\"\(title ?? id)\"}"
        let bytes = Data(json.utf8)
        return SessionRecord(id: id, file: URL(fileURLWithPath: "/dev/null/\(id).json"), bytes: bytes,
                             mtimeMs: mtime, lastActivityAt: activity, isArchived: archived)
    }

    private func folder(_ key: String, _ recs: [SessionRecord] = [], invalid: [String: String] = [:],
                        hint: ArchiveHint? = nil) -> SessionFolder {
        let parts = key.split(separator: "/").map(String.init)
        return SessionFolder(key: key, account: parts[0], org: parts[1], dir: URL(fileURLWithPath: "/dev/null/\(key)"),
                             records: Dictionary(uniqueKeysWithValues: recs.map { ($0.id, $0) }),
                             invalid: invalid, hint: hint ?? noHint)
    }

    private func run(_ folders: [SessionFolder], state: SyncState = .empty, protected: Set<String> = [],
                     resolution: HeldResolution? = nil) -> SyncPlan {
        SyncPlanner.plan(folders: folders, state: state, protectedKeys: protected, now: 5000, heldResolution: resolution)
    }

    private func create(_ folder: String, _ id: String, from: String, archived: Bool? = nil) -> SyncAction {
        .create(folder: folder, id: id, from: from, patch: RecordPatch(archived: archived))
    }
    private func overwrite(_ folder: String, _ id: String, from: String, archived: Bool? = nil) -> SyncAction {
        .overwrite(folder: folder, id: id, from: from, patch: RecordPatch(archived: archived))
    }
    private func hints(_ plan: SyncPlan) -> [SyncAction] {
        plan.actions.filter { if case .hint = $0 { true } else { false } }
    }

    /// Archive memory as a pass leaves it: which ids each folder held and which it had archived.
    private func remembered(_ folders: [String: [String]], consensus: [String] = []) -> SyncState {
        SyncState(known: Dictionary(uniqueKeysWithValues: folders.keys.map { ($0, [sid(1)]) }),
                  archive: ArchiveMemory(consensus: consensus, folders: folders))
    }

    func test_decisionOnlyResolvesShownFolderAndIDs() {
        let shown = [keyA: [sid(1), sid(2)]]
        let state = SyncState(known: [keyB: [sid(4)]], held: [keyA: [sid(1), sid(2), sid(3)], keyB: [sid(1)]])
        let folders = [folder(keyA), folder(keyB)]
        let deletion = run(folders, state: state, resolution: .delete(shown, askedAt: 5000))
        XCTAssertEqual(deletion.held, [keyA: [sid(1), sid(3)], keyB: [sid(1), sid(4)]])
        XCTAssertEqual(deletion.tombstones, [sid(2): 5000])
        XCTAssertEqual(run(folders, state: state, resolution: .restore(shown)).held, [keyA: [sid(3)], keyB: [sid(1), sid(4)]])
    }

    func test_deletionWaitingForAnotherFolderDoesNotBringTheSessionBack() {
        let state = SyncState(known: [keyB: [sid(1)]], held: [keyA: [sid(1)]])
        let folders = [folder(keyA), folder(keyB), folder(keyC, [rec(sid(1))])]
        let deletion = run(folders, state: state, resolution: .delete([keyA: [sid(1)]], askedAt: 5000))
        XCTAssertEqual(deletion.actions, [])
        XCTAssertEqual(deletion.held, [keyA: [sid(1)], keyB: [sid(1)]])
    }

    func test_decisionLeavesLaterDisappearancesHeld() {
        let later = (2...7).map(sid)
        let state = SyncState(known: [keyB: later], held: [keyA: [sid(1)]])
        let folders = [folder(keyA), folder(keyB), folder(keyC, ([sid(1)] + later).map { rec($0) })]
        let deletion = run(folders, state: state, resolution: .delete([keyA: [sid(1)]], askedAt: 5000))
        XCTAssertEqual(deletion.tombstones, [sid(1): 5000])
        XCTAssertEqual(deletion.held, [keyB: later])
        let restore = run(folders, state: state, resolution: .restore([keyA: [sid(1)]]))
        XCTAssertEqual(restore.held, [keyB: later])
        XCTAssertFalse(restore.actions.contains { $0.folder == keyB && $0 != create(keyB, sid(1), from: keyC) })
    }

    func test_sessionTheUserIsAskedAboutIsNotDeletedByAnotherFolder() {
        let state = SyncState(known: [keyB: [sid(1), sid(2)]], held: [keyA: [sid(1)]])
        let folders = [folder(keyA), folder(keyB), folder(keyC, [rec(sid(1)), rec(sid(2))])]
        let plan = run(folders, state: state)
        XCTAssertEqual(plan.held, [keyA: [sid(1)], keyB: [sid(1)]])
        XCTAssertEqual(plan.tombstones, [sid(2): 5000])
        XCTAssertEqual(plan.actions, [.trash(folder: keyC, id: sid(2))])
    }

    func test_sessionHeldInOneFolderIsNotDeletedByAnotherInTheSamePass() {
        let many = (1...6).map(sid)
        // The folder that was reset comes after the one that only lost a session, and before it.
        for (reset, other) in [(keyB, keyA), (keyA, keyB)] {
            let state = SyncState(known: [reset: many, other: [sid(1)]])
            let plan = run([folder(keyA), folder(keyB), folder(keyC, many.map { rec($0) })], state: state)
            XCTAssertEqual(plan.held, [reset: many, other: [sid(1)]])
            XCTAssertEqual(plan.tombstones, [:])
            XCTAssertFalse(plan.actions.contains { if case .trash = $0 { true } else { false } })
        }
    }

    func test_sessionThatCameBackIsNotDeletedByAnOldAnswer() {
        let state = SyncState(known: [keyA: []], held: [keyA: [sid(1), sid(2)]])
        let folders = [folder(keyA, [rec(sid(1))]), folder(keyB, [rec(sid(1)), rec(sid(2))])]
        XCTAssertEqual(run(folders, state: state).held, [keyA: [sid(2)]])
        let deletion = run(folders, state: state, resolution: .delete([keyA: [sid(1), sid(2)]], askedAt: 5000))
        XCTAssertEqual(deletion.tombstones, [sid(2): 5000])
    }

    func test_sessionChangedAfterTheQuestionIsKept() {
        let state = SyncState(held: [keyA: [sid(1), sid(2)]])
        let folders = [folder(keyA), folder(keyB, [rec(sid(1), mtime: 4500), rec(sid(2), mtime: 3500)])]
        let deletion = run(folders, state: state, resolution: .delete([keyA: [sid(1), sid(2)]], askedAt: 4000))
        XCTAssertEqual(deletion.tombstones, [sid(2): 4000])
        XCTAssertFalse(deletion.actions.contains(.trash(folder: keyB, id: sid(1))))
    }

    func test_missingSessionIsCreatedFromWinner() {
        let r = run([folder(keyA, [rec(sid(1))]), folder(keyB)])
        XCTAssertEqual(r.actions, [create(keyB, sid(1), from: keyA)])
        XCTAssertEqual(r.deferred, [])
    }

    func test_missingSessionIsCreatedEvenInProtectedFolder() {
        let r = run([folder(keyA, [rec(sid(1))]), folder(keyB)], protected: [keyB])
        XCTAssertEqual(r.actions, [create(keyB, sid(1), from: keyA)])
    }

    func test_mostRecentActivityWinsOverNewerFile() {
        let r = run([folder(keyA, [rec(sid(1), activity: 200, mtime: 1000)]),
                     folder(keyB, [rec(sid(1), activity: 100, mtime: 9000)])])
        XCTAssertEqual(r.actions, [overwrite(keyB, sid(1), from: keyA)])
    }

    func test_equalActivityIsDecidedByNewestFile() {
        let r = run([folder(keyA, [rec(sid(1), title: "old", mtime: 1000)]),
                     folder(keyB, [rec(sid(1), title: "new", mtime: 2000)])])
        XCTAssertEqual(r.actions, [overwrite(keyA, sid(1), from: keyB)])
    }

    func test_identicalCopiesNeedNothingWhateverTheirFileTimes() {
        let r = run([folder(keyA, [rec(sid(1), mtime: 1000)]), folder(keyB, [rec(sid(1), mtime: 2000)])])
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.deferred, [])
    }

    func test_overwriteInProtectedFolderIsDeferred() {
        let r = run([folder(keyA, [rec(sid(1), activity: 200)]), folder(keyB, [rec(sid(1), activity: 100)])],
                    protected: [keyB])
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.deferred, [overwrite(keyB, sid(1), from: keyA)])
    }

    func test_firstPassTreatsNothingAsDeleted() {
        let r = run([folder(keyA, [rec(sid(1))]), folder(keyB)])
        XCTAssertEqual(r.tombstones, [:])
        XCTAssertEqual(r.held, [:])
    }

    func test_vanishedSessionIsTombstonedAndTrashedElsewhere() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1))])],
                    state: SyncState(known: [keyA: [sid(1)], keyB: [sid(1)]]))
        XCTAssertEqual(r.tombstones, [sid(1): 5000])
        XCTAssertEqual(r.actions, [.trash(folder: keyB, id: sid(1))])
    }

    func test_trashingFromProtectedFolderIsDeferred() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1))])],
                    state: SyncState(known: [keyA: [sid(1)], keyB: [sid(1)]]), protected: [keyB])
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.deferred, [.trash(folder: keyB, id: sid(1))])
    }

    func test_tombstonedSessionIsNotRecreatedFromOlderLeftover() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1), mtime: 1000)])],
                    state: SyncState(tombstones: [sid(1): 4000]))
        XCTAssertEqual(r.actions, [.trash(folder: keyB, id: sid(1))])
        XCTAssertEqual(r.tombstones, [sid(1): 4000])
    }

    func test_copyNewerThanTombstoneLiftsIt() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1), mtime: 4500)])],
                    state: SyncState(tombstones: [sid(1): 4000]))
        XCTAssertEqual(r.tombstones, [:])
        XCTAssertEqual(r.actions, [create(keyA, sid(1), from: keyB)])
    }

    func test_moreThanFiveVanishedAreHeld() {
        let ids = [1, 2, 3, 4, 5, 6].map(sid)
        let r = run([folder(keyA), folder(keyB, ids.map { rec($0) })], state: SyncState(known: [keyA: ids, keyB: ids]))
        XCTAssertEqual(r.tombstones, [:])
        XCTAssertEqual(r.held, [keyA: ids])
        XCTAssertEqual(r.actions, [])
    }

    func test_exactlyFiveVanishedAreRealDeletions() {
        let ids = [1, 2, 3, 4, 5].map(sid)
        let r = run([folder(keyA), folder(keyB, ids.map { rec($0) })], state: SyncState(known: [keyA: ids, keyB: ids]))
        XCTAssertEqual(r.tombstones.keys.sorted(), ids)
        XCTAssertEqual(r.actions.filter { if case .trash = $0 { true } else { false } }.count, 5)
    }

    func test_knownFolderThatDisappearedHoldsItsSessions() {
        let r = run([folder(keyB, [rec(sid(1))])], state: SyncState(known: [keyA: [sid(1)], keyB: [sid(1)]]))
        XCTAssertEqual(r.held, [keyA: [sid(1)]])
        XCTAssertEqual(r.tombstones, [:])
        XCTAssertEqual(r.actions, [])
    }

    func test_heldSessionsStillSyncBetweenOtherFolders() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1))]), folder(keyC)], state: SyncState(held: [keyA: [sid(1)]]))
        XCTAssertEqual(r.actions, [create(keyC, sid(1), from: keyB)])
        XCTAssertEqual(r.held, [keyA: [sid(1)]])
    }

    func test_resolvingHeldAsDeleteTombstonesAndTrashes() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1))])], state: SyncState(held: [keyA: [sid(1)]]),
                    resolution: .delete([keyA: [sid(1)]], askedAt: 5000))
        XCTAssertEqual(r.held, [:])
        XCTAssertEqual(r.tombstones, [sid(1): 5000])
        XCTAssertEqual(r.actions, [.trash(folder: keyB, id: sid(1))])
    }

    func test_resolvingHeldAsRestoreRecreatesThem() {
        let r = run([folder(keyA), folder(keyB, [rec(sid(1))])], state: SyncState(held: [keyA: [sid(1)]]),
                    resolution: .restore([keyA: [sid(1)]]))
        XCTAssertEqual(r.held, [:])
        XCTAssertEqual(r.actions, [create(keyA, sid(1), from: keyB)])
    }

    func test_folderHoldingInvalidCopyIsLeftAloneForThatSession() {
        let r = run([folder(keyA, [rec(sid(1))]), folder(keyB, invalid: [sid(1): "bad-json"]), folder(keyC)])
        XCTAssertEqual(r.actions, [create(keyC, sid(1), from: keyA)])
        XCTAssertEqual(r.notes, ["\(keyB) has an unreadable copy of \(sid(1)) (bad-json); left alone"])
    }

    func test_invalidCopyStillCountsAsPresent() {
        let r = run([folder(keyA, invalid: [sid(1): "bad-json"]), folder(keyB, [rec(sid(1))])],
                    state: SyncState(known: [keyA: [sid(1)], keyB: [sid(1)]]))
        XCTAssertEqual(r.tombstones, [:])
        XCTAssertEqual(r.actions, [])
    }

    func test_abortsWhenFewerThanHalfAreValid() {
        let r = run([folder(keyA, [rec(sid(1))], invalid: [sid(2): "bad-json", sid(3): "bad-json"]), folder(keyB)])
        XCTAssertEqual(r.abort, "only 1 of 3 record files are readable")
        XCTAssertEqual(r.actions, [])
    }

    func test_existingHintIsRewrittenAfterPass() {
        let hint = ArchiveHint(exists: true, known: true, ids: [])
        let r = run([folder(keyA, [rec(sid(2), archived: true), rec(sid(1), archived: true)]), folder(keyB, hint: hint)])
        XCTAssertEqual(hints(r), [.hint(folder: keyB, ids: [sid(1), sid(2)])])
    }

    func test_hintNotCreatedWhereNoneExistsNorTouchedWhenShapeUnknown() {
        let unknown = ArchiveHint(exists: true, known: false, ids: [])
        let r = run([folder(keyA, [rec(sid(1), archived: true)]), folder(keyB), folder(keyC, hint: unknown)])
        XCTAssertEqual(hints(r), [])
    }

    func test_hintInProtectedFolderIsLeftToTheApp() {
        let hint = ArchiveHint(exists: true, known: true, ids: [])
        let r = run([folder(keyA, [rec(sid(1), archived: true)]), folder(keyB, hint: hint)], protected: [keyB])
        XCTAssertEqual(hints(r), [])
    }

    func test_hintLeftAloneWhenNoRecordInItsFolderChanges() {
        let stale = ArchiveHint(exists: true, known: true, ids: [sid(9)])
        let r = run([folder(keyA, [rec(sid(1))], hint: stale), folder(keyB, [rec(sid(1))])])
        XCTAssertEqual(r.actions, [])
    }

    func test_hintDropsASessionBeingTrashed() {
        let hint = ArchiveHint(exists: true, known: true, ids: [sid(1)])
        let r = run([folder(keyA), folder(keyB, [rec(sid(1), archived: true)], hint: hint)],
                    state: SyncState(known: [keyA: [sid(1)], keyB: [sid(1)]]))
        XCTAssertEqual(r.actions, [.trash(folder: keyB, id: sid(1)), .hint(folder: keyB, ids: [])])
    }

    func test_archiveSpreadsEvenWhenAnotherCopyHasNewerFile() {
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]), folder(keyB, [rec(sid(1), mtime: 9000)])],
                    state: remembered([keyA: [], keyB: []]))
        XCTAssertEqual(r.actions, [overwrite(keyB, sid(1), from: keyB, archived: true)])
        XCTAssertEqual(r.archived, [sid(1)])
    }

    func test_unarchiveSpreadsTheSameWay() {
        let r = run([folder(keyA, [rec(sid(1), mtime: 1000)]), folder(keyB, [rec(sid(1), archived: true, mtime: 9000)])],
                    state: remembered([keyA: [sid(1)], keyB: [sid(1)]], consensus: [sid(1)]))
        XCTAssertEqual(r.actions, [overwrite(keyB, sid(1), from: keyB, archived: false)])
        XCTAssertEqual(r.archived, [])
    }

    func test_folderThatNeverReceivedAnArchiveIsBehindNotUnarchiving() {
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]), folder(keyB, [rec(sid(1), mtime: 9000)])],
                    state: remembered([keyA: [sid(1)], keyB: []], consensus: [sid(1)]))
        XCTAssertEqual(r.actions, [overwrite(keyB, sid(1), from: keyB, archived: true)])
        XCTAssertEqual(r.archived, [sid(1)])
    }

    func test_archiveForOpenAccountWaitsUntilFree() {
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]), folder(keyB, [rec(sid(1), mtime: 9000)])],
                    state: remembered([keyA: [], keyB: []]), protected: [keyB])
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.deferred, [overwrite(keyB, sid(1), from: keyB, archived: true)])
    }

    func test_newerContentFromAnotherFolderKeepsTheArchive() {
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]),
                     folder(keyB, [rec(sid(1), activity: 2000, title: "continued", mtime: 9000)]),
                     folder(keyC, [rec(sid(1), mtime: 1000)])],
                    state: remembered([keyA: [], keyB: [], keyC: []]))
        XCTAssertEqual(r.actions, [
            overwrite(keyA, sid(1), from: keyB, archived: true),
            overwrite(keyC, sid(1), from: keyB, archived: true),
            overwrite(keyB, sid(1), from: keyB, archived: true)
        ])
    }

    func test_oppositeChangesAreSettledByNewerFile() {
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 3000)]), folder(keyB, [rec(sid(1), mtime: 2000)])],
                    state: remembered([keyA: [], keyB: [sid(1)]]))
        XCTAssertEqual(r.archived, [sid(1)])
        XCTAssertEqual(r.actions, [overwrite(keyB, sid(1), from: keyA)])
    }

    func test_withoutArchiveMemoryAnArchiveInAnyFolderWins() {
        let r = run([folder(keyA, [rec(sid(1), mtime: 9000)]), folder(keyB, [rec(sid(1), archived: true, mtime: 1000)]),
                     folder(keyC)])
        XCTAssertEqual(r.archived, [sid(1)])
        XCTAssertEqual(r.actions, [
            create(keyC, sid(1), from: keyA, archived: true),
            overwrite(keyA, sid(1), from: keyA, archived: true)
        ])
    }

    func test_rememberedArchiveStandsWhenNothingChangedIt() {
        let r = run([folder(keyA, [rec(sid(1), archived: true)]), folder(keyB, [rec(sid(1), archived: true)])],
                    state: remembered([keyA: [sid(1)], keyB: [sid(1)]], consensus: [sid(1)]))
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.archived, [sid(1)])
    }

    func test_hintFollowsArchiveDecisionNotCopiedFile() {
        let hint = ArchiveHint(exists: true, known: true, ids: [])
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]),
                     folder(keyB, [rec(sid(1), mtime: 9000)], hint: hint)],
                    state: remembered([keyA: [], keyB: []]))
        XCTAssertEqual(hints(r), [.hint(folder: keyB, ids: [sid(1)])])
    }

    // Swift-only behaviour.

    func test_malformedWinnerSkipsItsWritesWithANote() {
        let malformed = Data(#"{"sessionId":"x","isArchived":{"a":1}}"#.utf8)
        let bad = SessionRecord(id: sid(1), file: URL(fileURLWithPath: "/dev/null/\(sid(1)).json"), bytes: malformed,
                                mtimeMs: 9000, lastActivityAt: 1000, isArchived: false)
        let r = run([folder(keyA, [rec(sid(1), archived: true, mtime: 1000)]), folder(keyB, [bad])],
                    state: remembered([keyA: [], keyB: []]))
        XCTAssertEqual(r.actions, [])
        XCTAssertEqual(r.notes, ["\(sid(1)): archive flag could not be applied; left alone"])
        XCTAssertEqual(r.archived, [], "a skipped session must not enter the archive consensus")
    }

    func test_stateDecodesWithMissingKeysAndRoundTrips() throws {
        let empty = try JSONDecoder().decode(SyncState.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, .empty)
        let json = #"{"version":1,"known":{"k":["a"]},"tombstones":{"a":12.5},"held":{},"firstBackup":"b","lastChange":7,"archive":{"consensus":["a"],"folders":{"k":[]}}}"#
        let state = try JSONDecoder().decode(SyncState.self, from: Data(json.utf8))
        XCTAssertEqual(state.known, ["k": ["a"]])
        XCTAssertEqual(state.archive, ArchiveMemory(consensus: ["a"], folders: ["k": []]))
        XCTAssertEqual(try JSONDecoder().decode(SyncState.self, from: JSONEncoder().encode(state)), state)
    }

    func test_plannerIsDeterministicWhateverTheFolderOrder() {
        let a = [folder(keyA, [rec(sid(1))]), folder(keyB), folder(keyC)]
        XCTAssertEqual(run(a), run(a.reversed()))
    }
}

extension SessionRecord {
    fileprivate init(id: String, file: URL, bytes: Data, mtimeMs: Double, lastActivityAt: Double, isArchived: Bool,
                     waitingSince: Double? = nil) {
        self.init(id: id, path: file.path, digest256: .of(bytes), contents: bytes, signature: .init(stat()),
                  mtimeMs: mtimeMs, lastActivityAt: lastActivityAt, isArchived: isArchived, waitingSince: waitingSince)
    }
}
