import CrossBarSeats
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class SeatRowsTests: XCTestCase {
    private let a = AccountKey(provider: "claude", identity: "a"), b = AccountKey(provider: "claude", identity: "b")
    private let c = AccountKey(provider: "claude", identity: "c"), x = AccountKey(provider: "codex", identity: "x")
    private let providerA = AccountCard(id: "claude@a", kind: .claude, accountLabel: "a@example.com")
    private let providerB = AccountCard(id: "claude@b", kind: .claude, accountLabel: "Work")

    private func rows(
        _ states: [SeatState], plans: [SeatApp: [AccountKey: ChangePlan]] = [:], cards: [AccountCard]? = nil,
        keys: [String: AccountKey]? = nil, addresses: [AccountKey: String] = [:], conceals: Bool = false
    ) -> SeatRows {
        SeatRows(states: states, plans: plans, cards: cards ?? [providerA, providerB],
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
        XCTAssertEqual(row.choices.map(\.detail), ["Session 42% left", "Limits not available yet · Reopens Claude Desktop"])
        XCTAssertEqual(row.choices.map(\.action), [.none, .change])
        XCTAssertTrue(row.hasMenu)
        XCTAssertFalse(row.offersAdding)

        let code = try XCTUnwrap(rows([state(.claudeCode, current: [b], ready: [a], effect: .immediate)]).rows.first)
        XCTAssertEqual(code.choices.first?.detail, "Session 42% left")
    }

    func testAnAccountWithoutASavedSignInIsOfferedLastAsASignIn() throws {
        let row = try XCTUnwrap(rows([state(current: [b])]).rows.first)
        XCTAssertEqual(row.choices.map(\.title), ["Work", "a@example.com"])
        XCTAssertEqual(row.choices.last?.action, .signIn)
        XCTAssertEqual(row.choices.last?.detail, "Session 42% left")
    }

    /// Its last reading only gets older.
    func testAPausedAccountShowsNoLimits() throws {
        var paused = providerA
        paused.isEnabled = false
        let row = try XCTUnwrap(rows([state(current: [b], ready: [a], effect: .immediate)], cards: [paused, providerB]).rows.first)
        XCTAssertEqual(row.choices.map(\.detail), ["Disabled", "Limits not available yet"])
    }

    /// Its sign-in has ended, so the app is on it but can't use it.
    func testAnEndedCurrentAccountIsOfferedAsASignIn() throws {
        var ended = state(current: [a], problem: "It has ended.")
        ended.ready = []
        let row = try XCTUnwrap(rows([ended], cards: [providerA]).rows.first)
        XCTAssertEqual(row.currentText, "a@example.com")
        XCTAssertEqual(row.choices.map(\.action), [.signIn])
        XCTAssertTrue(row.hasMenu)
        XCTAssertEqual(row.problem, "It has ended.")
    }

    func testTheOnlyAccountStillHasAMenu() throws {
        let row = try XCTUnwrap(rows([state(current: [a])], cards: [providerA]).rows.first)
        XCTAssertTrue(row.hasMenu)
        XCTAssertEqual(row.currentText, "a@example.com")
        XCTAssertFalse(try XCTUnwrap(rows([state()], cards: []).rows.first).hasMenu, "there is no account at all")
        // The same account added twice is still one.
        let twin = AccountCard(id: "claude@twin", kind: .claude, accountLabel: "Twin")
        let twice = try XCTUnwrap(rows([state(current: [a])], cards: [providerA, twin], keys: ["claude@a": a, "claude@twin": a]).rows.first)
        XCTAssertEqual(twice.choices.count, 1)
    }

    func testAnAccountThatIsOnlyInTheAppIsNamedByItsKeyAndLeadsToAddingIt() throws {
        let row = try XCTUnwrap(rows([state(current: [c], ready: [a])], cards: [providerA]).rows.first)
        XCTAssertEqual(row.currentText, "Account \(c.shortName)")
        XCTAssertTrue(row.offersAdding)
        XCTAssertEqual(row.choices.last?.detail, "Add it to CrossBar to see its limits")
        let alone = try XCTUnwrap(rows([state(current: [c])], cards: []).rows.first)
        XCTAssertTrue(alone.hasMenu, "the menu is where adding it is offered")
    }

    func testAnAccountThatIsOnlyInTheAppIsNamedByItsAddressWhenKnown() throws {
        let states = [state(current: [c], ready: [a, b])]
        let row = try XCTUnwrap(rows(states, cards: [providerA], addresses: [c: "c@example.com"]).rows.first)
        XCTAssertEqual(row.currentText, "c@example.com")
        let others = [b, c].sorted { $0.rawValue < $1.rawValue }.map { $0 == c ? "c@example.com" : "Account \(b.shortName)" }
        XCTAssertEqual(row.choices.map(\.title), ["a@example.com"] + others)
        XCTAssertTrue(row.offersAdding)
        // The row blurs it; a menu and a sentence can't.
        let concealed = rows(states, cards: [providerA], addresses: [c: "c@example.com"], conceals: true)
        XCTAssertEqual(concealed.rows.first?.current.map(\.isPrivate), [true])
        XCTAssertFalse(concealed.rows[0].choices.contains { $0.title.contains("@") })
        XCTAssertEqual(concealed.title(for: c), "Account \(c.shortName)")
        let unknown = try XCTUnwrap(rows([state(current: [c])], cards: [providerA], conceals: true).rows.first)
        XCTAssertEqual(unknown.current.map(\.isPrivate), [false])
    }

    func testALongNameFitsOnALineOfASentence() {
        let long = AccountCard(id: "claude@a", kind: .claude, accountLabel: "a.very.long.mailbox.name.for.testing@subsidiary.example.com")
        let named = AccountCard(id: "claude@b", kind: .claude, accountLabel: "Department of Extremely Long Account Names")
        let content = rows([], cards: [long, named])
        XCTAssertEqual(content.shortTitle(for: a), "a.very.long.m…\u{2060}ry.example.com")
        XCTAssertEqual(content.shortTitle(for: b), "Department of Extremely Long…")
        XCTAssertEqual(rows([]).shortTitle(for: a), "a@example.com")
    }

    func testABrowserSignInGetsTheAddressToFillIn() throws {
        let row = try XCTUnwrap(rows([state(.claudeCode, current: [c])], addresses: [c: "c@example.com"]).rows.first)
        let emails = Dictionary(uniqueKeysWithValues: row.choices.map { ($0.key, $0.email) })
        XCTAssertEqual(emails, [a: "a@example.com", b: nil, c: "c@example.com"], "a name is no address")
    }

    func testAnEndedSignInSaysSo() throws {
        var ended = state(.codex, current: [x])
        let y = AccountKey(provider: "codex", identity: "y")
        ended.ended = [y]
        let card = AccountCard(id: "codex@y", kind: .codex, accountLabel: "y@example.com")
        let row = try XCTUnwrap(rows([ended], cards: [card], keys: ["codex@y": y]).rows.first)
        XCTAssertEqual(row.choices.last?.detail, "Sign-in expired · Limits not available yet")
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
        XCTAssertEqual(row.choices.last?.detail, "Limits not available yet")
    }

    func testAntigravityWithAProblemOffersNoSignInThatWouldFail() throws {
        let key = AccountKey(provider: "antigravity", identity: "a")
        let card = AccountCard(id: "antigravity@a", kind: .antigravity, accountLabel: "a@example.com")
        let plan = ChangePlan(app: .antigravity, account: key, effect: .immediate, refusal: "It can't be read.")
        let row = try XCTUnwrap(rows(
            [state(.antigravity, problem: "It can't be read.")], plans: [.antigravity: [key: plan]],
            cards: [card], keys: ["antigravity@a": key]).rows.first)
        XCTAssertEqual(row.choices.map(\.action), [.signIn])
        XCTAssertEqual(row.choices.map(\.isRefused), [true])
        XCTAssertEqual(row.refusal, "It can’t be read.")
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

    func testRemoteConfirmationHidesBothNames() {
        let key = AccountKey(provider: "claude", identity: "synthetic")
        let card = AccountCard(id: "claude@1", kind: .claude, accountLabel: "Work")
        var rows = SeatRows(states: [], cards: [card], keys: [card.id: key], concealsNames: true)
        let question = OtherMacChange.Question(title: "Change Claude to Work?", message: "Tasks will stop.", confirm: "Quit", sessions: 2)
        func shown() -> OtherMacChange.Question {
            OtherMacCard.confirmation(question, app: .claudeApp, account: key, macName: "Alice", rows: rows)
        }
        XCTAssertFalse(shown().title.contains("Work"))
        XCTAssertTrue(shown().title.contains("Account 1"))
        XCTAssertFalse(shown().message.contains("Alice"))
        XCTAssertEqual(shown().message, "On your other Mac: Tasks will stop.")
        XCTAssertEqual(shown().sessions, 2)
        XCTAssertEqual(shown().confirm, question.confirm)
        rows.concealsNames = false
        XCTAssertEqual(shown().title, question.title)
        XCTAssertEqual(shown().message, "On Alice: Tasks will stop.")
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
        let codex = AccountCard(id: "codex@1", kind: .codex)
        XCTAssertFalse(SeatRows.namesApps(for: [providerA, codex]))
        XCTAssertTrue(SeatRows.namesApps(for: [providerA, providerB, codex]))
        let copilots = (1...2).map { AccountCard(id: "copilot@\($0)", kind: .copilot) }
        XCTAssertFalse(SeatRows.namesApps(for: [providerA] + copilots), "no app here uses a Copilot account")
    }

    func testLongReasonsWrapIntoMenuLines() {
        let text = "A codex exec or review is running. Wait for it to finish, then try again."
        let lines = text.wrapped(at: 56)
        XCTAssertTrue(lines.allSatisfy { $0.count <= 56 }, "\(lines)")
        XCTAssertEqual(lines.joined(separator: " "), text)
    }

    func testLimitsAreAlwaysWhatIsLeft() {
        let descriptors = ["session", "weekly"].map { MetricDescriptor.percent(key: $0, card: providerA, title: $0.capitalized) }
        func summary(_ used: [String: Double]) -> String? {
            LimitSummary.text(for: providerA, descriptors: { _ in descriptors }) { descriptor in
                var data = MetricReading(title: descriptor.title, kind: .percent, used: used[descriptor.key] ?? 0, limit: 100)
                data.hasData = used[descriptor.key] != nil
                data.displayMode = .used
                return data
            }
        }
        XCTAssertEqual(summary(["session": 58, "weekly": 10]), "Session 42% left · Weekly 90% left")
        XCTAssertNil(summary([:]))
    }
}
