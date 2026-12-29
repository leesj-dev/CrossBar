import AppKit
import CrossBarSeats
import SwiftUI
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

/// Made-up accounts and apps for the Accounts and Usage tabs. Nothing here reaches a network, a Keychain,
/// a process or an app: readings are stubs and the apps are `FakeSeat`s.
@MainActor
struct AccountsFixture {
    struct Entry {
        let kind: ProviderKind
        let label: String
        var plan: String?
        /// What is used of the two main limits; nil for an account with no reading.
        var used: (Double, Double)? = (30, 60)
        var problem: String?
        /// How long the two limits' windows are, in seconds; nil when the reading doesn't say.
        var windows: (Int, Int)?

        var identity: String { kind == .antigravity ? label : "id-\(label)/org" }
        var key: AccountKey { AccountKey(provider: kind.rawValue, identity: identity) }
    }

    let container: AppContainer
    let defaults: UserDefaults
    let cardIDs: [String]

    static func make(
        _ entries: [Entry], seats: [FakeSeat], browser: FakeBrowser = FakeBrowser(), usageHistory: UsageHistoryStore? = nil,
        link: ((UserDefaults) -> LinkStore)? = nil, sessionList: SessionListStore? = nil, in testCase: XCTestCase
    ) async throws -> AccountsFixture {
        let defaults = testCase.isolatedDefaults()
        defaults.set(false, forKey: CostSetting.visibleKey)
        let store = AccountStore.forTesting(defaults: defaults)
        for entry in entries {
            guard entry.kind != .antigravity else {
                await store.added(
                    kind: entry.kind, label: entry.label, credential: .antigravity(AntigravityProfile(id: UUID(), email: entry.identity)))
                continue
            }
            // An older CrossBar can have saved one account twice, which `add` refuses, so the identity comes after it.
            let account = await store.added(kind: entry.kind, label: entry.label, credential: .oauth(OAuthTokens(accessToken: "token")))
            try store.credentialVault.save(
                .oauth(OAuthTokens(accessToken: "token", extras: [OAuthTokens.identityKey: entry.identity])), for: account.id)
        }
        let home = TemporaryHome()
        testCase.addTeardownBlock { withExtendedLifetime(home) {} }
        let controller = SeatController(
            adapters: seats, browser: browser, lockFile: home.url.appendingPathComponent("SignIns/.lock"), lockWait: .milliseconds(200))
        let container = AppContainer.forTesting(
            accounts: store, defaults: defaults, usageHistory: usageHistory, seats: controller, link: link?(defaults), sessionList: sessionList
        ) { account in
            let card = AccountCard(account: account)
            let descriptors = account.metricDescriptors
            let entry = entries.first { $0.kind == account.kind && $0.label == account.label }
            guard let used = entry?.used else {
                return StubRuntime(card: card, descriptors: descriptors,
                                   failure: RefreshFailure(message: entry?.problem ?? "No reading.", kind: .refused))
            }
            let keys = account.kind == .antigravity ? ["geminiPro", "geminiWeekly"] : ["session", "weekly"]
            let windows = [entry?.windows?.0, entry?.windows?.1]
            let lines = zip(keys, zip([used.0, used.1], windows)).compactMap { key, reading in
                descriptors.first { $0.key == key }.map {
                    MetricLine.percent(
                        $0.metricLabel, reading.0, resetsAt: Date().addingTimeInterval(key == keys[0] ? 7_500 : 300_000),
                        periodMs: reading.1.map { $0 * 1_000 })
                }
            }
            let snapshot = AccountSnapshot(card: card, plan: entry?.plan, lines: lines, notice: entry?.problem)
            return StubRuntime(card: card, descriptors: descriptors, snapshot: snapshot)
        }
        for id in store.accounts.map(\.cardID) { _ = await container.limitsStore.refresh(cardID: id, force: true) }
        await container.accountKeys.update(store.accounts, vault: store.credentialVault, identities: [:])
        XCTAssertEqual(container.accountKeys.keys.count, entries.count)
        await container.seats.refreshPlans()
        return AccountsFixture(container: container, defaults: defaults, cardIDs: store.accounts.map(\.cardID))
    }
}

/// Reading and pressing views through accessibility, as VoiceOver would. A test turns the tree on with
/// `readsAccessibility()` first.
@MainActor
extension QuietWindowTestCase {
    func readsAccessibility() {
        NSApplication.shared.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        addTeardownBlock { @MainActor in NSApplication.shared.setValue(false, forKey: "accessibilityEnhancedUserInterface") }
    }

    func accessibleNodes(in element: Any) -> [NSObject] {
        guard let node = element as? NSObject else { return [] }
        let children = node.value(forKey: "accessibilityChildren") as? [Any] ?? []
        return [node] + children.flatMap { accessibleNodes(in: $0) }
    }

    func accessibleTexts(in element: Any) -> [String] {
        accessibleNodes(in: element).flatMap { node in
            ["accessibilityValue", "accessibilityLabel"].compactMap { (node.value(forKey: $0) as? String).flatMap { $0.isEmpty ? nil : $0 } }
        }
    }

    func accessibleButton(_ label: String, in host: NSView) -> NSObject? {
        // A link-style button has a link's role.
        let roles = [NSAccessibility.Role.button.rawValue, NSAccessibility.Role.link.rawValue]
        return accessibleNodes(in: host).first { node in
            roles.contains(node.value(forKey: "accessibilityRole") as? String ?? "")
                && accessibleTexts(in: node).contains(label)
        }
    }

    /// macOS 27 has a menu's name in its title, which the nodes of earlier versions don't know.
    func accessibleName(of node: NSObject) -> String? {
        ["accessibilityLabel", "accessibilityTitle"].lazy
            .filter { node.responds(to: NSSelectorFromString($0)) }
            .compactMap { node.value(forKey: $0).flatMap { $0 as? String ?? ($0 as? NSAttributedString)?.string } }
            .first { !$0.isEmpty }
    }

    func pressAccessibly(_ node: NSObject) { node.perform(NSSelectorFromString("accessibilityPerformPress")) }

    /// The items a SwiftUI menu hands to AppKit, which makes them only as the menu opens. Asking its delegate
    /// for them opens nothing.
    func menuItems(_ content: some View) throws -> [NSMenuItem] {
        let (_, host) = show(Menu("Menu") { content }.menuStyle(.borderlessButton), in: .titled, size: CGSize(width: 200, height: 40))
        func popUpButtons(_ view: NSView) -> [NSPopUpButton] {
            [view as? NSPopUpButton].compactMap { $0 } + view.subviews.flatMap(popUpButtons)
        }
        let button = try XCTUnwrap(popUpButtons(host).first)
        let menu = try XCTUnwrap(button.menu)
        let selector = NSSelectorFromString("popUpButtonCell:willShowMenu:")
        let delegate = try XCTUnwrap(menu.delegate as? NSObject)
        guard delegate.responds(to: selector) else { throw XCTSkip("this macOS fills SwiftUI's menus in another way") }
        _ = delegate.perform(selector, with: button.cell, with: menu)
        return menu.items
    }
}
