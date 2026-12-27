import CrossBarSeats
import XCTest
@testable import CrossBarKit

@MainActor
final class SeatRowsTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "a"), b = AccountKey(provider: "claude", identity: "b")
    private let c = AccountKey(provider: "claude", identity: "c"), x = AccountKey(provider: "codex", identity: "x")
    private let providerA = Provider(id: "claude@a", kind: .claude, accountLabel: "a@example.com")
    private let providerB = Provider(id: "claude@b", kind: .claude, accountLabel: "Work")

    private func rows(
        _ states: [SeatState], plans: [SeatApp: [AccountKey: ChangePlan]] = [:], providers: [Provider]? = nil,
        keys: [String: AccountKey]? = nil, addresses: [AccountKey: String] = [:], conceals: Bool = false
    ) -> SeatRows {
        SeatRows(states: states, plans: plans, providers: providers ?? [providerA, providerB],
                 keys: keys ?? ["claude@a": a, "claude@b": b], addresses: addresses, limits: { $0.id == "claude@a" ? "Session 42% left" : nil },
                 concealsNames: conceals)
    }

    private func state(
        _ app: SeatApp = .claudeApp, _ presence: SeatPresence = .inUse, current: Set<AccountKey> = [],
        ready: Set<AccountKey> = [], effect: SeatEffect = .restartsApp, problem: String? = nil
    ) -> SeatState {
        SeatState(app: app, presence: presence, current: current, ready: ready.union(current), effect: effect, problem: problem)
    }

    func testEachAccountSaysWhatIsLeftAndWhatChoosingItDoes() throws {
        let plan = ChangePlan(app: .claudeApp, account: b, effect: .restartsApp, runningSessions: 2)
        let row = try XCTUnwrap(rows([state(current: [a], ready: [b])], plans: [.claudeApp: [b: plan]]).rows.first)
        XCTAssertEqual(row.currentText, "a@example.com")
        XCTAssertEqual(row.choices.map(\.title), ["a@example.com", "Work"])
        XCTAssertEqual(row.choices.map(\.detail), ["Session 42% left", "Limits not available yet · Reopens Claude, ends 2 sessions"])
        XCTAssertEqual(row.choices.map(\.action), [.none, .change])
        XCTAssertTrue(row.hasMenu)
        XCTAssertFalse(row.offersAdding)

        let code = try XCTUnwrap(rows([state(.claudeCode, current: [b], ready: [a], effect: .immediate)]).rows.first)
        XCTAssertEqual(code.choices.first?.detail, "Session 42% left · Changes right away")
    }

    func testAnAccountWithoutASavedSignInIsOfferedLastAsASignIn() throws {
        let row = try XCTUnwrap(rows([state(current: [b])]).rows.first)
        XCTAssertEqual(row.choices.map(\.title), ["Work", "a@example.com"])
        XCTAssertEqual(row.choices.last?.action, .signIn)
        XCTAssertEqual(row.choices.last?.detail, "Session 42% left · Sign in…")
    }

    /// Its sign-in has ended, so the app is on it but can't use it.
    func testAnEndedCurrentAccountIsOfferedAsASignIn() throws {
        var ended = state(current: [a], problem: "It has ended.")
        ended.ready = []
        let row = try XCTUnwrap(rows([ended], providers: [providerA]).rows.first)
        XCTAssertEqual(row.currentText, "a@example.com")
        XCTAssertEqual(row.choices.map(\.action), [.signIn])
        XCTAssertTrue(row.hasMenu)
        XCTAssertEqual(row.problem, "It has ended.")
    }

    /// Nothing tells CrossBar that a sign-in of Claude Code or Antigravity has stopped working.
    func testTheOnlyAccountCanBeSignedInToAgain() throws {
        let row = try XCTUnwrap(rows([state(current: [a])], providers: [providerA]).rows.first)
        XCTAssertTrue(row.hasMenu)
        XCTAssertEqual(row.signInAgain.map(\.key), [a])
        XCTAssertEqual(row.currentText, "a@example.com")
        XCTAssertFalse(try XCTUnwrap(rows([state()], providers: []).rows.first).hasMenu, "there is no account at all")
        // The same account added twice is still one.
        let twin = Provider(id: "claude@twin", kind: .claude, accountLabel: "Twin")
        let twice = try XCTUnwrap(rows([state(current: [a])], providers: [providerA, twin], keys: ["claude@a": a, "claude@twin": a]).rows.first)
        XCTAssertEqual(twice.choices.count, 1)
    }

    func testAnAccountThatIsOnlyInTheAppIsNamedByItsKeyAndLeadsToAddingIt() throws {
        let row = try XCTUnwrap(rows([state(current: [c], ready: [a])], providers: [providerA]).rows.first)
        XCTAssertEqual(row.currentText, "Account \(c.shortName)")
        XCTAssertTrue(row.offersAdding)
        XCTAssertEqual(row.choices.last?.detail, "Add it to CrossBar to see its limits")
        let alone = try XCTUnwrap(rows([state(current: [c])], providers: []).rows.first)
        XCTAssertTrue(alone.hasMenu, "the menu is where adding it is offered")
    }

    func testAnAccountThatIsOnlyInTheAppIsNamedByItsAddressWhenKnown() throws {
        let states = [state(current: [c], ready: [a, b])]
        let row = try XCTUnwrap(rows(states, providers: [providerA], addresses: [c: "c@example.com"]).rows.first)
        XCTAssertEqual(row.currentText, "c@example.com")
        XCTAssertEqual(row.choices.map(\.title), ["a@example.com"] + [b, c].sorted { $0.rawValue < $1.rawValue }.map { $0 == c ? "c@example.com" : "Account \(b.shortName)" })
        XCTAssertTrue(row.offersAdding)
        // The row blurs it; a menu and a sentence can't.
        let concealed = rows(states, providers: [providerA], addresses: [c: "c@example.com"], conceals: true)
        XCTAssertEqual(concealed.rows.first?.current.map(\.isPrivate), [true])
        XCTAssertFalse(concealed.rows[0].choices.contains { $0.title.contains("@") })
        XCTAssertEqual(concealed.title(for: c), "Account \(c.shortName)")
        let unknown = try XCTUnwrap(rows([state(current: [c])], providers: [providerA], conceals: true).rows.first)
        XCTAssertEqual(unknown.current.map(\.isPrivate), [false])
    }

    func testALongNameFitsOnALineOfASentence() {
        let long = Provider(id: "claude@a", kind: .claude, accountLabel: "a.very.long.mailbox.name.for.testing@subsidiary.example.com")
        let named = Provider(id: "claude@b", kind: .claude, accountLabel: "Department of Extremely Long Account Names")
        let content = rows([], providers: [long, named])
        XCTAssertEqual(content.shortTitle(for: a), "a.very.long.m…\u{2060}ry.example.com")
        XCTAssertEqual(content.shortTitle(for: b), "Department of Extremely Long…")
        XCTAssertEqual(rows([]).shortTitle(for: a), "a@example.com")
    }

    func testABrowserSignInGetsTheAddressToFillIn() throws {
        let row = try XCTUnwrap(rows([state(.claudeCode, current: [c])], addresses: [c: "c@example.com"]).rows.first)
        let emails = Dictionary(uniqueKeysWithValues: row.choices.map { ($0.key, $0.email) })
        XCTAssertEqual(emails, [a: "a@example.com", b: nil, c: "c@example.com"], "a name is no address")
        XCTAssertEqual(row.signInAgain.map(\.email), ["c@example.com"])
    }

    func testAnEndedSignInSaysSo() throws {
        var ended = state(.codex, current: [x])
        let y = AccountKey(provider: "codex", identity: "y")
        ended.ended = [y]
        let provider = Provider(id: "codex@y", kind: .codex, accountLabel: "y@example.com")
        let row = try XCTUnwrap(rows([ended], providers: [provider], keys: ["codex@y": y]).rows.first)
        XCTAssertEqual(row.choices.last?.detail, "Limits not available yet · Sign-in expired · Sign in again…")
    }

    func testAMessageHidesAddressesInPrivacyMode() {
        XCTAssertEqual(rows([], conceals: true).shown("a@example.com is stuck."), "an account is stuck.")
        XCTAssertEqual(rows([]).shown("The sign-in wasn't completed."), "The sign-in wasn’t completed.")
    }

    func testARefusalIsToldBeforeAnythingIsChosen() throws {
        let plan = ChangePlan(app: .claudeApp, account: b, effect: .restartsApp, refusal: "Close it first.")
        let row = try XCTUnwrap(rows([state(current: [a], ready: [b])], plans: [.claudeApp: [b: plan]]).rows.first)
        XCTAssertEqual(row.refusal, "Close it first.")
        XCTAssertEqual(row.choices.map(\.isRefused), [false, true])
        XCTAssertEqual(row.choices.last?.detail, "Limits not available yet · Not available now")
    }

    func testAppsKeepTheirOwnRowsAndOnlyTheirProvidersAccounts() {
        let all = rows([state(.claudeApp, current: [a]), state(.claudeCode, current: [a]), state(.codex, .unused, current: [x]),
                        state(.antigravity, .notInstalled)]).rows
        XCTAssertEqual(all.map(\.app), [.claudeApp, .claudeCode, .codex], "the same account doesn't join two apps, and an app that isn't there has no row")
        XCTAssertEqual(all[2].choices.map(\.key), [x])
    }

    func testASignedOutOrUnreadableAppSaysSo() {
        XCTAssertEqual(rows([state()]).rows.first?.currentText, "Not signed in")
        XCTAssertEqual(rows([state(problem: "It can't be read.")]).rows.first?.currentText, "Unknown")
    }

    func testPrivacyModeKeepsNamesOutOfMenusAndMessages() throws {
        let content = rows([state(current: [a], ready: [b], problem: "a@example.com is stuck.")], conceals: true)
        let row = try XCTUnwrap(content.rows.first)
        XCTAssertEqual(row.choices.map(\.title), ["Account 1", "Account 2"])
        XCTAssertEqual(row.problem, "an account is stuck.")
        XCTAssertEqual(content.title(for: b), "Account 2")
    }

    func testAccountsWithNoIdentityAreLeftOut() throws {
        let local = AccountKey.local(provider: "claude", mac: UUID(), account: UUID())
        let row = try XCTUnwrap(rows([state(current: [a])], keys: ["claude@a": a, "claude@b": local]).rows.first)
        XCTAssertEqual(row.choices.map(\.key), [a])
    }

    func testAppNamesShowOnceAProviderHasSeveralAccounts() {
        let codex = Provider(id: "codex@1", kind: .codex)
        XCTAssertFalse(SeatRows.namesApps(for: [providerA, codex]))
        XCTAssertTrue(SeatRows.namesApps(for: [providerA, providerB, codex]))
        let copilots = (1...2).map { Provider(id: "copilot@\($0)", kind: .copilot) }
        XCTAssertFalse(SeatRows.namesApps(for: [providerA] + copilots), "no app here uses a Copilot account")
    }

    func testLongReasonsWrapIntoMenuLines() {
        let text = "Codex is running a task in the background (codex exec). Wait for it to finish, then try again."
        let lines = text.wrapped(at: 56)
        XCTAssertTrue(lines.allSatisfy { $0.count <= 56 }, "\(lines)")
        XCTAssertEqual(lines.joined(separator: " "), text)
    }

    func testLimitsAreAlwaysWhatIsLeft() {
        let descriptors = ["session", "weekly"].map { WidgetDescriptor.percent(key: $0, provider: providerA, title: $0.capitalized) }
        func summary(_ used: [String: Double]) -> String? {
            LimitSummary.text(for: providerA, descriptors: { _ in descriptors }) { descriptor in
                var data = WidgetData(title: descriptor.title, kind: .percent, used: used[descriptor.key] ?? 0, limit: 100)
                data.hasData = used[descriptor.key] != nil
                data.displayMode = .used
                return data
            }
        }
        XCTAssertEqual(summary(["session": 58, "weekly": 10]), "Session 42% left · Weekly 90% left")
        XCTAssertNil(summary([:]))
    }
}
