import XCTest
@testable import CrossBarKit

@MainActor
final class MenuBarContentTests: XCTestCase {
    private let personal = Provider(id: "claude@1", kind: .claude, accountLabel: "Personal")
    private let work = Provider(id: "claude@2", kind: .claude, accountLabel: "Work")
    private let chatGPT = Provider(id: "codex@1", kind: .codex, accountLabel: "ChatGPT")

    private func descriptor(_ provider: Provider, _ key: String, _ title: String) -> WidgetDescriptor {
        .percent(key: key, provider: provider, title: title)
    }

    private func descriptors(_ provider: Provider) -> [WidgetDescriptor] {
        [descriptor(provider, "sonnet", "Sonnet"), descriptor(provider, "weekly", "Weekly"), descriptor(provider, "session", "Session")]
    }

    /// `readings` maps descriptor ids to the percent used; any other descriptor has no reading.
    private func content(
        _ providers: [Provider], hidden: Set<String> = [], readings: [String: Double],
        descriptors: ((Provider) -> [WidgetDescriptor])? = nil
    ) -> MenuBarContent {
        let byID = Dictionary(uniqueKeysWithValues: providers.map { ($0.id, $0) })
        return MenuBarContentBuilder.build(
            providers: providers, hiddenAccountIDs: hidden,
            descriptors: { id in byID[id].map { descriptors?($0) ?? self.descriptors($0) } ?? [] },
            data: { descriptor in
                var data = WidgetData(title: descriptor.title, kind: .percent, used: readings[descriptor.id] ?? 0, limit: 100,
                                      displayMode: .remaining)
                data.hasData = readings[descriptor.id] != nil
                return data
            }
        )
    }

    private func everyReading(_ providers: Provider...) -> [String: Double] {
        Dictionary(uniqueKeysWithValues: providers.flatMap { provider in
            [("\(provider.id).session", 10.0), ("\(provider.id).weekly", 40.0), ("\(provider.id).sonnet", 99.0)]
        })
    }

    func testEveryCheckedAccountShowsSessionOverWeeklyInDashboardOrderWhateverIsLeft() {
        let strip = content([chatGPT, personal, work], readings: everyReading(chatGPT, personal, work))

        XCTAssertEqual(strip.accounts.map(\.id), ["codex@1", "claude@1", "claude@2"])
        XCTAssertEqual(strip.accounts.map { $0.values.map(\.label) }, Array(repeating: ["Session", "Weekly"], count: 3),
                       "Sonnet is never shown, even nearly used up")
        XCTAssertEqual(strip.accounts[0].values.map(\.value), ["90%", "60%"], "values follow Show Usage As")
    }

    func testMergingSharesOneMarkPerKindAtItsFirstPositionWithoutBadges() {
        let providers = [personal, chatGPT, work]
        let readings = everyReading(personal, chatGPT, work)

        let separate = content(providers, readings: readings)
        XCTAssertEqual(separate.groups.map(\.id), ["claude@1", "codex@1", "claude@2"])

        var merged = content(providers, readings: readings)
        merged.mergesSameKind = true
        XCTAssertEqual(merged.groups.map(\.id), ["claude@1", "codex@1"])
        XCTAssertEqual(merged.groups.map(\.columns.count), [2, 1])
        XCTAssertEqual(merged.groups.map(\.showsBadge), [false, true])
    }

    func testAnUncheckedAccountLeavesTheStripAndWithNoneCheckedTheAppIconShows() {
        let readings = everyReading(personal, work)
        XCTAssertEqual(content([personal, work], hidden: [personal.id], readings: readings).accounts.map(\.id), [work.id])
        XCTAssertTrue(content([personal, work], hidden: [personal.id, work.id], readings: readings).isEmpty)
        XCTAssertTrue(content([], readings: [:]).isEmpty)
    }

    func testAnAccountShowsWhatItHasAndWithoutAReadingItLeaves() {
        let strip = content([personal, work, chatGPT], readings: ["claude@1.weekly": 20, "codex@1.session": 50, "codex@1.sonnet": 5])
        XCTAssertEqual(strip.accounts.map(\.id), [personal.id, chatGPT.id], "Work has no reading yet")
        XCTAssertEqual(strip.accounts.map { $0.values.map(\.label) }, [["Weekly"], ["Session"]])

        let noSession = content([personal], readings: everyReading(personal), descriptors: { [self.descriptor($0, "weekly", "Weekly")] })
        XCTAssertEqual(noSession.accounts.map { $0.values.map(\.label) }, [["Weekly"]])
    }

    func testEveryProviderKindCarriesItsShownLimits() {
        for kind in ProviderKind.allCases {
            var descriptorKeys = Set(AccountProviderRuntime.widgetDescriptors(for: Account(kind: kind, label: kind.displayName)).map(\.key))
            if kind == .copilot {
                descriptorKeys.formUnion(AccountProviderRuntime.widgetDescriptors(
                    for: Account(kind: .copilot, label: "Acme", organization: "acme")
                ).map(\.key))
            }
            let keySets = MenuBarContentBuilder.shownKeySets(for: kind)
            XCTAssertFalse(keySets.isEmpty, "\(kind) has no shown key sets")
            for keySet in keySets {
                XCTAssertFalse(keySet.isEmpty, "\(kind) has an empty key set")
                XCTAssertTrue(keySet.allSatisfy(descriptorKeys.contains), "\(kind) expects \(keySet) but has \(descriptorKeys)")
            }
        }
    }

    func testAntigravityShowsGeminiSessionAndWeeklyAndFallsBackWhenAbsent() {
        let account = Account(kind: .antigravity, label: "Antigravity")
        let antigravity = AccountProviderRuntime.provider(for: account)
        let descriptors = AccountProviderRuntime.widgetDescriptors(for: account)

        let full = content([antigravity], readings: [
            "\(antigravity.id).geminiPro": 15,
            "\(antigravity.id).geminiWeekly": 35,
            "\(antigravity.id).argonWeekly": 90,
            "\(antigravity.id).claude": 80,
            "\(antigravity.id).claudeWeekly": 70
        ], descriptors: { _ in descriptors })
        XCTAssertEqual(full.accounts.map(\.id), [antigravity.id])
        XCTAssertEqual(full.accounts[0].values.map(\.label), ["Gemini 5h", "Gemini Weekly"])
        XCTAssertEqual(full.accounts[0].values.map(\.value), ["85%", "65%"])
        XCTAssertNotNil(MenuBarStripRenderer.image(for: full))

        let claudeOnly = content([antigravity], readings: [
            "\(antigravity.id).claude": 25,
            "\(antigravity.id).claudeWeekly": 60
        ], descriptors: { _ in descriptors })
        XCTAssertEqual(claudeOnly.accounts.map(\.id), [antigravity.id])
        XCTAssertEqual(claudeOnly.accounts[0].values.map(\.label), ["Other 5h", "Other Weekly"])
        XCTAssertEqual(claudeOnly.accounts[0].values.map(\.value), ["75%", "40%"])

        let argonOnly = content([antigravity], readings: [
            "\(antigravity.id).argonWeekly": 45
        ], descriptors: { _ in descriptors })
        XCTAssertEqual(argonOnly.accounts.map(\.id), [antigravity.id])
        XCTAssertEqual(argonOnly.accounts[0].values.map(\.label), ["Argon Weekly"])
        XCTAssertEqual(argonOnly.accounts[0].values.map(\.value), ["55%"])

        let weeklyOnly = content([antigravity], readings: [
            "\(antigravity.id).geminiWeekly": 100,
            "\(antigravity.id).claude": 0,
            "\(antigravity.id).claudeWeekly": 0
        ], descriptors: { _ in descriptors })
        XCTAssertEqual(weeklyOnly.accounts.map(\.id), [antigravity.id])
        XCTAssertEqual(weeklyOnly.accounts[0].values.map(\.label), ["Gemini 5h", "Gemini Weekly"])
        XCTAssertEqual(weeklyOnly.accounts[0].values.map(\.value), ["-", "0%"])
        XCTAssertNotNil(MenuBarStripRenderer.image(for: weeklyOnly))
    }

    func testAccessibilityTextReadsEveryAccountAndItsValues() {
        let strip = content([personal, chatGPT], readings: ["claude@1.session": 4, "claude@1.weekly": 5, "codex@1.weekly": 30])
        XCTAssertEqual(strip.accessibilityText, "\(personal.fullName) Session 96%, Weekly 95%; \(chatGPT.fullName) Weekly 70%")
    }

    func testEveryAccountStartsCheckedAndAnUncheckedOneStaysSoAfterARelaunch() {
        let defaults = isolatedDefaults()
        let store = WidgetDataStore.forTesting([], defaults: defaults)
        XCTAssertTrue(store.showsInMenuBar("claude@1"))
        XCTAssertTrue(store.showsInMenuBar("claude@2"))

        store.setShowsInMenuBar(false, providerID: "claude@1")
        let relaunched = WidgetDataStore.forTesting([], defaults: defaults)
        XCTAssertFalse(relaunched.showsInMenuBar("claude@1"))
        XCTAssertTrue(relaunched.showsInMenuBar("codex@1"), "an account added later starts checked")

        relaunched.setShowsInMenuBar(true, providerID: "claude@1")
        XCTAssertTrue(WidgetDataStore.forTesting([], defaults: defaults).showsInMenuBar("claude@1"))
    }
}
