import AppKit
import CrossBarSeats
import SwiftUI
import XCTest
@testable import CrossBarKit
@testable import CrossBarLink

@MainActor
final class AccountsTabTests: QuietWindowTestCase {
    private let personal = AccountsFixture.Entry(kind: .claude, label: "personal@example.com", plan: "Ultra")
    private let work = AccountsFixture.Entry(kind: .claude, label: "Work", plan: "Pro", used: (58, 10))
    private let chat = AccountsFixture.Entry(kind: .codex, label: "chat@example.com", plan: "Plus")

    private func open(_ fixture: AccountsFixture, on tab: DashboardTab = .accounts) -> HostedPopover {
        readsAccessibility()
        let hosted = host(fixture.container, defaults: fixture.defaults)
        fixture.defaults.set(tab.rawValue, forKey: DashboardTab.defaultKey)
        hosted.open()
        return hosted
    }

    private func shows(_ text: String, _ hosted: HostedPopover) -> Bool { accessibleTexts(in: hosted.host).contains(text) }

    // MARK: The tab

    func testTheTabListsThisMacsAppsAndEveryAccount() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key, work.key])
        let code = FakeSeat(.claudeCode, current: work.key, saved: [personal.key, work.key])
        let codex = FakeSeat(.codex)
        codex.set { $0.presence = .unused }
        let antigravity = FakeSeat(.antigravity)
        antigravity.set { $0.presence = .notInstalled }
        let hosted = open(try await .make([personal, work, chat], seats: [app, code, codex, antigravity], in: self))

        try await waitUntil { shows("Example Mac", hosted) }
        let texts = accessibleTexts(in: hosted.host)
        for text in ["Claude", "Claude Code", "All Accounts", "personal@example.com", "Work", "chat@example.com", "Show unused apps"] {
            XCTAssertTrue(texts.contains(text), "\(text) is missing from \(texts)")
        }
        XCTAssertFalse(texts.contains("Codex"), "an unused app stays hidden")
        XCTAssertFalse(texts.contains("Antigravity"))
        XCTAssertFalse(texts.contains { $0.contains("Switch") || $0.localizedCaseInsensitiveContains("seat") || $0.contains("hub") }, "\(texts)")
        XCTAssertNotNil(accessibleButton("Add New Account", in: hosted.host))

        pressAccessibly(try XCTUnwrap(accessibleButton("Show unused apps", in: hosted.host)))
        try await waitUntil { shows("Codex", hosted) }
        XCTAssertFalse(shows("Antigravity", hosted), "an app that isn't on this Mac can't be shown")
    }

    func testAnotherMacHasACardThatCanBeChangedOnlyWhileItIsOnline() async throws {
        let servers = FakeServers()
        let seat = FakeSeat(.claudeCode, current: personal.key, saved: [personal.key])
        let fixture = try await AccountsFixture.make([personal, work], seats: [seat], link: { servers.store($0) }, in: self)
        let link = fixture.container.link
        addTeardownBlock { @MainActor in link.stop() }
        link.servesMacs = true
        link.start(macID: UUID())
        try await waitUntil { link.isReady }
        let hosted = open(fixture)
        func say(_ state: String, changes: String = "") {
            servers.current!.say("""
            {"type":"macs","macs":[{"id":"m2","name":"Mac mini",\(state),"names":{},"apps":[{"app":"claudeCode","presence":"inUse",\
            "current":["\(work.key.rawValue)"],"ready":["\(work.key.rawValue)","\(personal.key.rawValue)"],"effect":"immediate"}]}],"changes":[\(changes)]}
            """)
        }
        let menu = "Claude Code Account on Mac mini"
        func hasMenu() -> Bool {
            accessibleNodes(in: hosted.host).contains { $0.value(forKey: "accessibilityLabel") as? String == menu }
        }

        say(#""online":true"#)
        try await waitUntil { self.shows("Mac mini", hosted) && hasMenu() }
        link.change(OtherMacSeat(mac: "m2", app: .claudeCode), to: personal.key)
        let sent = try XCTUnwrap(servers.current?.last("change"))
        XCTAssertEqual(sent["mac"] as? String, "m2")
        try await waitUntil { !hasMenu() }
        let id = try XCTUnwrap(sent["id"] as? String)
        say(#""online":true"#, changes: #"{"id":"\#(id)","state":"failed","message":"Quit it, then try again."}"#)
        try await waitUntil { self.shows("Warning: Quit it, then try again.", hosted) && hasMenu() }

        say(#""online":false,"last_seen_at":\#(Int(Date().timeIntervalSince1970) - 7300)"#)
        try await waitUntil { self.shows("Last seen 2 hours ago", hosted) && !hasMenu() }
        XCTAssertTrue(seat.now.changes.isEmpty, "nothing changes on this Mac")
    }

    func testTheTabWorksWithNoAccountAndNoApp() async throws {
        let hosted = open(try await .make([], seats: [], in: self))
        try await waitUntil { shows("No Accounts", hosted) }
        XCTAssertFalse(shows("Example Mac", hosted))
        XCTAssertNotNil(accessibleButton("Add New Account", in: hosted.host))
    }

    func testTheOpenTabNoticesASignInMadeElsewhere() async throws {
        let code = FakeSeat(.claudeCode, current: work.key, saved: [personal.key, work.key])
        let fixture = try await AccountsFixture.make([personal, work], seats: [code], in: self)
        let key = personal.key
        code.set { $0.current = [key] }
        _ = open(fixture)
        try await waitUntil { fixture.container.seats.state(of: .claudeCode)?.current == [key] }
    }

    func testAnAccountsPageReplacesTheTabsAndGoesBackToTheList() async throws {
        let fixture = try await AccountsFixture.make([personal, work], seats: [], in: self)
        let hosted = open(fixture)
        try await waitUntil { shows("All Accounts", hosted) }
        hosted.popover.openAccounts(fixture.cardIDs[1])
        try await waitUntil { shows("Remove Account…", hosted) }
        XCTAssertNil(accessibleButton("Usage", in: hosted.host))
        pressAccessibly(try XCTUnwrap(accessibleButton("Back", in: hosted.host)))
        try await waitUntil { shows("All Accounts", hosted) && accessibleButton("Usage", in: hosted.host) != nil }
    }

    func testAFailureStaysUnderItsAppUntilDismissed() async throws {
        let code = FakeSeat(.claudeCode, current: work.key, saved: [personal.key, work.key])
        code.set { $0.refusal = "Close the session first." }
        let fixture = try await AccountsFixture.make([personal, work], seats: [code], in: self)
        let hosted = open(fixture)
        await fixture.container.seats.change(.claudeCode, to: personal.key)
        try await waitUntil { shows("Warning: Close the session first.", hosted) }
        // It takes a click well beside its small mark.
        let button = try XCTUnwrap(accessibleButton("Dismiss Claude Code Notice", in: hosted.host))
        let frame = try XCTUnwrap(button.value(forKey: "accessibilityFrame") as? NSRect)
        let window = try XCTUnwrap(hosted.host.window)
        let center = hosted.host.convert(window.convertPoint(fromScreen: NSPoint(x: frame.midX, y: frame.midY)), from: nil)
        let fromTop = hosted.host.isFlipped ? center.y : hosted.host.bounds.height - center.y
        click(CGPoint(x: center.x - 10, y: fromTop + 10), window, hosted.host)
        try await waitUntil { !shows("Warning: Close the session first.", hosted) }
    }

    func testAnAppShowsWhereItIsGoingWhileItChanges() async throws {
        let gate = HeldResponse()
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key, work.key], gate: gate)
        let fixture = try await AccountsFixture.make([personal, work], seats: [app], in: self)
        let hosted = open(fixture)
        let change = Task { await fixture.container.seats.change(.claudeApp, to: work.key) }
        await gate.waitUntilHeld()
        try await waitUntil { shows("Changing Claude to Work", hosted) }
        await gate.release()
        _ = await change.value
        try await waitUntil { !shows("Changing Claude to Work", hosted) }
    }

    // MARK: The menu

    func testTheMenuMarksTheAccountInUseAndTurnsOffRefusedOnes() async throws {
        let row = SeatRow(
            app: .claudeCode, current: [],
            choices: [
                SeatChoice(key: work.key, title: "Work", detail: "Session 42% left", action: .none),
                SeatChoice(key: personal.key, title: "Personal", detail: "Not available now", action: .change, isRefused: true),
                SeatChoice(key: chat.key, title: "Other", detail: "Sign in…", action: .signIn),
            ],
            refusal: "Close it first.", problem: nil)
        let option = OptionKey()
        option.update(.option)
        let items = try menuItems(SeatMenuItems(row: row, option: option) { _ in }).filter { !$0.title.isEmpty }
        XCTAssertEqual(items.map(\.title), ["Close it first.", "Work", "Personal", "Other", "Sign In Again"])
        XCTAssertEqual(items.map { $0.subtitle ?? "" }, ["", "Session 42% left", "Not available now", "Sign in…", ""])
        XCTAssertEqual(items.map(\.state), [.off, .on, .off, .off, .off])
        XCTAssertEqual(items.map(\.isEnabled), [false, true, false, true, true])
        XCTAssertEqual(items.map(\.hasSubmenu), [false, false, false, false, true])
        // Those that offer "Sign in…" already are left out.
        XCTAssertEqual(row.signInAgain.map(\.title), ["Work", "Personal"])
        XCTAssertEqual(row.signInAgain.map(\.action), [.signIn, .signIn])
        XCTAssertEqual(row.signInAgain.map(\.isRefused), [false, false], "the reason can be that it has to be signed in to")
    }

    func testTheMenuOffersSignInAgainOnlyWhenItOpensWithOptionDown() async throws {
        let row = SeatRow(
            app: .claudeCode, current: [], choices: [SeatChoice(key: work.key, title: "Work", detail: "", action: .none)],
            refusal: nil, problem: nil)
        let option = OptionKey()
        let open = try menuOpener(SeatMenuItems(row: row, option: option) { _ in })
        func titles() throws -> [String] { try open().map(\.title).filter { !$0.isEmpty } }
        XCTAssertEqual(try titles(), ["Work"])
        option.update([.option, .shift])
        try await waitUntil { (try? titles()) == ["Work", "Sign In Again"] }
        option.update([])
        try await waitUntil { (try? titles()) == ["Work"] }
    }

    // MARK: Choosing

    private func choice(_ entry: AccountsFixture.Entry, _ action: SeatChoice.Action = .change) -> SeatChoice {
        SeatChoice(key: entry.key, title: entry.label, detail: "", action: action)
    }

    func testOnlyAChangeThatQuitsAnAppAsksAndItCountsTheSessions() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key, work.key])
        app.set { $0.runningSessions = 3 }
        let code = FakeSeat(.claudeCode, current: personal.key, saved: [personal.key, work.key])
        let seats = try await AccountsFixture.make([personal, work], seats: [app, code], in: self).container.seats
        let flow = SeatChangeFlow()

        await flow.choose(choice(work), for: .claudeCode, in: seats)
        XCTAssertNil(flow.question)
        XCTAssertEqual(code.now.changes, [work.key])

        await flow.choose(choice(work), for: .claudeApp, in: seats)
        let question = try XCTUnwrap(flow.question)
        XCTAssertEqual(app.now.changes, [], "nothing changes before the answer")
        XCTAssertEqual(question.title("Work"), "Change Claude to Work?")
        XCTAssertEqual(question.message, "Claude will quit and reopen. 3 Code sessions in it will stop.")

        await flow.confirm(question, in: seats)
        XCTAssertNil(flow.question)
        XCTAssertEqual(app.now.changes, [work.key])
        XCTAssertEqual(code.now.changes, [work.key], "one choice changes one app")
    }

    func testTheQuestionIsASheetOfThePanelAndItsButtonGoesAhead() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key, work.key])
        app.set { $0.runningSessions = 1 }
        let container = try await AccountsFixture.make([personal, work], seats: [app], in: self).container
        let flow = SeatChangeFlow()
        readsAccessibility()
        let (window, _) = show(
            MacSeatsCard(flow: flow).environment(\.macName, "Example Mac").environment(container).environment(container.layout)
                .environment(container.dataStore).environment(container.popover),
            size: CGSize(width: PanelMetrics.width, height: 300))
        await flow.choose(choice(work), for: .claudeApp, in: container.seats)
        // A sheet keeps the panel open when the user clicks outside it.
        try await waitUntil { window.attachedSheet != nil }
        let content = try XCTUnwrap(window.attachedSheet?.contentView)
        let texts = accessibleTexts(in: content)
        XCTAssertTrue(texts.contains("Change Claude to Work?"), "\(texts)")
        XCTAssertTrue(texts.contains("Claude will quit and reopen. 1 Code session in it will stop."), "\(texts)")
        pressAccessibly(try XCTUnwrap(accessibleButton("Quit and Reopen", in: content)))
        try await waitUntil { app.now.changes == [work.key] }
        XCTAssertNil(flow.question)
    }

    func testARefusedChangeAsksNothingAndLeavesTheReason() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key, work.key])
        let seats = try await AccountsFixture.make([personal, work], seats: [app], in: self).container.seats
        // It was fine when the menu opened.
        app.set { $0.refusal = "A second Claude window is open." }
        let flow = SeatChangeFlow()
        await flow.choose(choice(work), for: .claudeApp, in: seats)
        XCTAssertNil(flow.question)
        XCTAssertEqual(app.now.changes, [])
        XCTAssertEqual(seats.failures[.claudeApp], "A second Claude window is open.")
    }

    func testSigningInInTheAppAsksAndCanBeCancelled() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key, saved: [personal.key])
        app.set { $0.refusal = "CrossBar has no saved sign-in."; $0.runningSessions = 2 }
        let fixture = try await AccountsFixture.make([personal, work], seats: [app], in: self)
        let seats = fixture.container.seats
        let flow = SeatChangeFlow()

        await flow.choose(choice(work, .signIn), for: .claudeApp, in: seats)
        let question = try XCTUnwrap(flow.question)
        XCTAssertEqual(question.title("Work"), "Sign in to Work in Claude?")
        XCTAssertEqual(question.confirm, "Quit and Reopen")
        XCTAssertEqual(question.message, "Claude will quit and reopen on its sign-in screen. 2 Code sessions in it will stop.")
        XCTAssertEqual(app.now.signIns, [])
        await flow.confirm(question, in: seats)
        XCTAssertEqual(app.now.signIns, [work.key])

        app.set { $0.refusal = nil }
        let hosted = open(fixture)
        try await waitUntil { shows("Sign in to Work in\u{A0}Claude.", hosted) && shows("Not signed in", hosted) }
        XCTAssertNil(accessibleButton("Dismiss Claude Notice", in: hosted.host), "hiding the note would leave the app signed out")
        pressAccessibly(try XCTUnwrap(accessibleButton("Cancel Claude Sign-In", in: hosted.host)))
        try await waitUntil { app.now.changes == [personal.key] && !shows("Sign in to Work in\u{A0}Claude.", hosted) }
    }

    func testSigningInWithTheBrowserShowsWhereAndCanBeCancelled() async throws {
        let code = FakeSeat(.claudeCode, current: work.key), browser = FakeBrowser()
        let fixture = try await AccountsFixture.make([personal, work], seats: [code], browser: browser, in: self)
        let seats = fixture.container.seats
        let flow = SeatChangeFlow()
        var chosen = choice(personal, .signIn)
        chosen.email = "personal@example.com"

        await flow.choose(chosen, for: .claudeCode, in: seats)
        XCTAssertNil(flow.question, "nothing quits")
        let hosted = open(fixture)
        let sentence = "Sign in to personal@example.com in\u{A0}your\u{A0}browser."
        try await waitUntil { shows(sentence, hosted) && browser.now.open == .claudeCode }
        XCTAssertEqual(browser.now.emails, ["personal@example.com"])
        XCTAssertTrue(shows("Work", hosted), "the row keeps the account still in use")
        XCTAssertFalse(accessibleTexts(in: hosted.host).contains { $0.contains("Terminal") || $0 == "Copy" })
        pressAccessibly(try XCTUnwrap(accessibleButton("Cancel Claude Code Sign-In", in: hosted.host)))
        try await waitUntil { !shows(sentence, hosted) && browser.now.open == nil }
        XCTAssertEqual(code.now.current, [work.key])

        // The same account again goes the same way.
        await flow.choose(choice(work, .signIn), for: .claudeCode, in: seats)
        try await waitUntil { browser.now.open == .claudeCode }
        browser.signIn(.claudeCode, work.identity)
        try await waitUntil { code.now.adopted.map(\.account) == [work.key] && !seats.isBusy }
        XCTAssertEqual(seats.failures, [:])
        XCTAssertEqual(seats.pendingSignIns, [:])
    }

    func testAnOpenAppIsAskedAboutBeforeTheBrowserOpens() async throws {
        let codex = FakeSeat(.codex, current: chat.key), browser = FakeBrowser()
        let seats = try await AccountsFixture.make([chat], seats: [codex], browser: browser, in: self).container.seats
        let flow = SeatChangeFlow()
        let other = SeatChoice(key: AccountKey(provider: "codex", identity: "other"), title: "Other", detail: "", action: .signIn)
        await flow.choose(other, for: .codex, in: seats)
        let question = try XCTUnwrap(flow.question)
        XCTAssertEqual(question.confirm, "Sign In")
        XCTAssertEqual(question.message, "You’ll sign in using your browser. Codex will then quit and reopen, and any running tasks will stop.")
        XCTAssertNil(browser.now.open)
        await flow.confirm(question, in: seats)
        try await waitUntil { browser.now.open == .codex }
        browser.signIn(.codex, "other")
        try await waitUntil { codex.now.adopted.map(\.mayQuit) == [true] }
    }

    func testAnAccountThatIsOnlyInAnAppShowsItsAddress() async throws {
        let code = FakeSeat(.claudeCode, current: work.key)
        let key = work.key
        code.set { $0.addresses = [key: "work@example.com"] }
        let hosted = open(try await .make([personal], seats: [code], in: self))
        try await waitUntil { shows("work@example.com", hosted) }
    }

    // MARK: Usage

    func testUsageNamesTheAppsOnlyWithAccountsToTellApart() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key), code = FakeSeat(.claudeCode, current: personal.key)
        let several = open(try await .make([personal, work], seats: [app, code], in: self), on: .usage)
        try await waitUntil { shows("Used by Claude and Claude Code", several) }
        XCTAssertFalse(accessibleTexts(in: several.host).contains { $0.contains("Switch") })

        let one = open(try await .make([personal, chat], seats: [app, code], in: self), on: .usage)
        try await waitUntil { shows("personal@example.com", one) }
        XCTAssertFalse(accessibleTexts(in: one.host).contains { $0.hasPrefix("Used by") })
    }

    func testAUnifiedCardNamesTheAppsOfAllItsAccounts() async throws {
        let app = FakeSeat(.claudeApp, current: personal.key), code = FakeSeat(.claudeCode, current: work.key)
        let fixture = try await AccountsFixture.make([personal, work], seats: [app, code], in: self)
        _ = fixture.container.layout.setUnifiesAccounts(true, of: .claude)
        let hosted = open(fixture, on: .usage)
        try await waitUntil { shows("Used by Claude and Claude Code", hosted) }
    }
}

@MainActor
final class PopoverStateTests: XCTestCase {
    func testReturnOpensTheAccountsTabAndGoesBackToTheTabBefore() {
        let popover = PopoverState()
        popover.dashboardTab = .models
        popover.toggleAccounts()
        XCTAssertEqual(popover.dashboardTab, .accounts)
        popover.toggleAccounts()
        XCTAssertEqual(popover.dashboardTab, .models)

        popover.screen = .settings
        popover.toggleAccounts()
        XCTAssertEqual(popover.screen, .dashboard)
        XCTAssertEqual(popover.dashboardTab, .accounts)

        popover.customizeProviderID = "claude@1"
        popover.toggleAccounts()
        XCTAssertNil(popover.customizeProviderID, "from an account's page it goes to the list first")
        XCTAssertEqual(popover.dashboardTab, .accounts)
    }

    func testEscapeStepsFromAPageToTheListAndThenClosesThePanel() {
        let popover = PopoverState()
        popover.openAccounts("claude@1")
        XCTAssertEqual(popover.openAccountPage, "claude@1")
        XCTAssertTrue(popover.back())
        XCTAssertNil(popover.openAccountPage)
        XCTAssertEqual(popover.dashboardTab, .accounts)
        XCTAssertFalse(popover.back(), "the list is a tab like the others, where Esc closes the panel")
    }

    func testEveryWayOutOfTheTabClosesThePageAndTheSheet() {
        let ways: [(String, (PopoverState) -> Void)] = [
            ("another tab", { $0.dashboardTab = .usage }),
            ("Settings", { $0.toggle(.settings) }),
            ("the panel closing", { $0.reset() }),
            ("Sign In Again with this tab as the default", { $0.showDashboard(on: .accounts) }),
        ]
        for (name, leave) in ways {
            let popover = PopoverState()
            popover.openAccounts("claude@1")
            popover.isAddingAccount = true
            leave(popover)
            XCTAssertNil(popover.customizeProviderID, name)
            XCTAssertFalse(popover.isAddingAccount, name)
        }
    }

    func testTheEmptyUsageTabsSheetOutlivesThePanel() {
        let popover = PopoverState()
        popover.isAddingAccount = true
        popover.reset()
        XCTAssertTrue(popover.isAddingAccount)
    }
}
