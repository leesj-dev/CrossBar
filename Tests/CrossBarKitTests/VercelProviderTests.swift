import XCTest
@testable import CrossBarAccounts

@MainActor
final class VercelProviderTests: XCTestCase {
    private let pass = #"{"balance":"12.5","token_pass":{"granted":"5","remaining":"3.75","resets_at":"2027-01-01T00:00:00.000Z","window":{"limit":"1","used":"0.25","resets_at":"2026-12-18T17:40:00.000Z"}}}"#

    func testTheCreditsAnswerBecomesSessionMonthlyAndExtraUsage() throws {
        let usage = try VercelUsageMapper.map(Data(pass.utf8))

        XCTAssertEqual(usage.plan, "Token Pass")
        XCTAssertEqual(usage.lines.map(\.label), ["Session", "Monthly", "AI Gateway Credits"])
    }

    func testWithoutAWindowThePlanIsPlusAndATeamWithoutAPassSaysSo() throws {
        let plus = try VercelUsageMapper.map(Data(#"{"balance":"0","token_pass":{"granted":"20","remaining":"10"}}"#.utf8))
        XCTAssertEqual(plus.plan, "Token Pass Plus")
        XCTAssertFalse(try VercelUsageMapper.hasTokenPass(Data(#"{"balance":"1","token_pass":null}"#.utf8)))
        XCTAssertThrowsError(try VercelUsageMapper.map(Data(#"{"balance":"1"}"#.utf8)))
        XCTAssertThrowsError(try VercelUsageMapper.hasTokenPass(Data("{}".utf8)))
    }

    func testSignInKeepsTheDefaultTeamWhenItHasAPassElseTheFirstThatDoes() async throws {
        for (passing, expected) in [(["a", "b"], "b"), (["a"], "a")] {
            let team = try await VercelLogin(http: teams(passing: passing)).tokenPassTeam(accessToken: "t")
            XCTAssertEqual(team.id, expected)
        }
    }

    func testAFailedCheckOfAnEarlierTeamDoesNotPickALaterOne() async {
        let http = teams(passing: ["a"], failing: "b")
        do {
            _ = try await VercelLogin(http: http).tokenPassTeam(accessToken: "t")
            XCTFail("picked a team while the default one couldn't be checked")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("check every Vercel team"), error.localizedDescription)
        }
    }

    func testARejectedAPIKeyIsNotAnExpiredSignIn() async throws {
        let account = Account(kind: .vercel, label: "Vercel")
        let vault = InMemoryCredentialVault()
        try vault.save(.apiKey("k"), for: account.id)
        let http = RoutingHTTPClient { _ in HTTPResponse(statusCode: 401, headers: [:], body: Data()) }
        let runtime = AccountRuntime(account: account, vault: vault, http: http)

        do {
            _ = try await runtime.readSnapshot(using: .apiKey("k"))
            XCTFail("a refused key read usage")
        } catch {
            XCTAssertEqual(error as? ProviderError, .keyRejected("Vercel rejected the API key."))
        }
    }

    /// Team "b" is the default one.
    private func teams(passing: [String], failing: String? = nil) -> RoutingHTTPClient {
        let pass = pass
        return RoutingHTTPClient { request in
            let url = request.url.absoluteString
            func answer(_ status: Int, _ body: String) -> HTTPResponse {
                HTTPResponse(statusCode: status, headers: [:], body: Data(body.utf8))
            }
            if url.contains("/v2/user") { return answer(200, #"{"user":{"defaultTeamId":"b"}}"#) }
            if url.contains("/v2/teams") { return answer(200, #"{"teams":[{"id":"a","name":"A"},{"id":"b","name":"B"}]}"#) }
            let team = String(url.suffix(1))
            if team == failing { return answer(500, "") }
            return answer(200, passing.contains(team) ? pass : #"{"balance":"0","token_pass":null}"#)
        }
    }
}
