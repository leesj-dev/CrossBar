import XCTest
@testable import CrossBarAccounts

@MainActor
final class CapyProviderTests: XCTestCase {
    private let body = #"{"organization":{"name":"Acme"},"grantedDollars":20,"remainingDollars":15,"resetsAt":"2027-01-01T00:00:00Z","unlimited":false,"included":[{"feature":"review_credits","unit":"credits","granted":100,"remaining":40,"resetsAt":null},{"feature":"machine_minutes","unit":"minutes","granted":null,"remaining":30},{"feature":"something_new","unit":"x"}]}"#

    func testAGrantShowsItsShareAndTheMenuBarTheDollarsLeft() async throws {
        let account = Account(kind: .capy, label: "Acme")
        let vault = InMemoryCredentialVault()
        try vault.save(.apiKey("k"), for: account.id)
        let body = body
        let http = RoutingHTTPClient { _ in .json(body, status: 200) }
        let snapshot = try await AccountRuntime(account: account, vault: vault, http: http).readSnapshot(using: .apiKey("k"))
        let readings = account.metricDescriptors.compactMap { snapshot.data(for: $0) }

        XCTAssertEqual(readings.map(\.title), ["Credits", "Reviews", "Minutes"])
        XCTAssertEqual(readings[0].menuBarValue, "$15")
        XCTAssertTrue(readings[0].valueText.contains("%"), readings[0].valueText)
        XCTAssertEqual(readings[2].values.map(\.number), [30], "no grant: the amount left")
        let resources = LimitsEnvelope.resources(of: snapshot, descriptors: account.metricDescriptors)
        XCTAssertEqual(resources["credits"]?.available, 15)
    }

    func testTheMenuBarHasTheCents() {
        for (left, shown) in [(111.55, "$111.55"), (1.6, "$1.60"), (-3.25, "-$3.25")] {
            let usage = CapyUsage(credits: .init(remaining: left, granted: 320))
            let account = Account(kind: .capy, label: "Acme")
            let snapshot = AccountSnapshot(cardID: account.cardID, displayName: "Capy", lines: CapyUsageMapper.map(usage).lines)
            XCTAssertEqual(account.metricDescriptors.compactMap { snapshot.data(for: $0) }.first?.menuBarValue, shown)
        }
    }

    func testTheNewAccountIsNamedAfterItsOrganization() async throws {
        let body = body
        let login = APIKeyLogin(kind: .capy, http: RoutingHTTPClient { _ in .json(body, status: 200) })
        let (stream, input) = AsyncStream<String>.makeStream()
        input.yield("key")

        let result = try await login.login(prompt: { _ in }, pastedCode: stream)

        XCTAssertEqual(result.label, "Acme")
    }

    func testARefusedKeySaysSo() async {
        for (status, words) in [(401, "rejected the API key"), (403, "whole organization")] {
            let client = CapyUsageClient(http: RoutingHTTPClient { _ in .json("", status: status) })
            do {
                _ = try await client.balance(key: "k")
                XCTFail("status \(status) read a balance")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(words), error.localizedDescription)
            }
        }
    }
}
