import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class CodexResetClaimTests: XCTestCase {
    /// Far off, because an unsettled claim is forgotten once its credit has expired.
    private nonisolated static let expiry = Date(timeIntervalSince1970: 4_000_000_000)

    private nonisolated static func listBody(expiry: Date = expiry, status: String = "available") -> Data {
        Data("""
        {"credits": [
            {"id": "RateLimitResetCredit_other", "status": "available",
             "expires_at": "\(CrossBarISO8601.string(from: expiry.addingTimeInterval(999_999)))"},
            {"id": "RateLimitResetCredit_target", "status": "\(status)",
             "expires_at": "\(CrossBarISO8601.string(from: expiry))"}
        ], "available_count": 2}
        """.utf8)
    }

    private nonisolated static func consumeBody(code: String) -> Data {
        Data(#"{"code": "\#(code)", "windows_reset": 2}"#.utf8)
    }

    func testConsumeOutcomeDecodesAllProtocolCodes() {
        func outcome(_ code: String, status: Int = 200) -> ResetClaimOutcome {
            CodexUsageMapper.resetClaimOutcome(from: HTTPResponse(statusCode: status, headers: [:], body: Self.consumeBody(code: code)))
        }
        XCTAssertEqual(outcome("reset"), .success)
        // The idempotency key already spent this credit on a lost-response retry, so it's still a success.
        XCTAssertEqual(outcome("already_redeemed"), .success)
        XCTAssertEqual(outcome("nothing_to_reset"), .nothingToReset)
        XCTAssertEqual(outcome("no_credit"), .noCredit)
        XCTAssertEqual(outcome("something_new"), .failed(.refused))
        XCTAssertEqual(outcome("reset", status: 500), .failed(.refused))
        XCTAssertEqual(outcome("reset", status: 401), .failed(.signInExpired))
        XCTAssertEqual(
            CodexUsageMapper.resetClaimOutcome(from: HTTPResponse(statusCode: 200, headers: [:], body: Data("not json".utf8))),
            .failed(.refused)
        )
    }

    func testCreditMatchingByExpiry() throws {
        let body = try XCTUnwrap(ProviderParse.jsonObject(Self.listBody()))
        XCTAssertEqual(CodexUsageMapper.resetCreditID(in: body, expiringAt: Self.expiry), "RateLimitResetCredit_target")
        XCTAssertEqual(
            CodexUsageMapper.resetCreditID(in: body, expiringAt: Self.expiry.addingTimeInterval(0.5)),
            "RateLimitResetCredit_target"
        )
        XCTAssertNil(CodexUsageMapper.resetCreditID(in: body, expiringAt: Self.expiry.addingTimeInterval(3600)))
    }

    func testCreditMatchingSkipsNonAvailableStatusButKeepsMissingStatus() throws {
        let redeemed = try XCTUnwrap(ProviderParse.jsonObject(Self.listBody(status: "redeemed")))
        XCTAssertNil(CodexUsageMapper.resetCreditID(in: redeemed, expiringAt: Self.expiry))

        let noStatus = try XCTUnwrap(ProviderParse.jsonObject(Data(
            #"{"credits": [{"id": "RateLimitResetCredit_bare", "expires_at": \#(Self.expiry.timeIntervalSince1970)}]}"#.utf8
        )))
        XCTAssertEqual(CodexUsageMapper.resetCreditID(in: noStatus, expiringAt: Self.expiry), "RateLimitResetCredit_bare")
    }

    func testClaimMatchesCreditAndConsumesItWithTheAccountsLogin() async throws {
        let http = makeHTTP()
        let runtime = try makeRuntime(http: http)

        let outcome = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(http.requests.map(\.url), [CodexUsageClient.resetCreditsURL, CodexUsageClient.consumeResetCreditURL])
        XCTAssertEqual(http.requests.map { $0.headers["Authorization"] }, ["Bearer token-123", "Bearer token-123"])
        XCTAssertEqual(http.requests.map { $0.headers["ChatGPT-Account-Id"] }, ["acct-456", "acct-456"])
        XCTAssertEqual(http.requests.last?.method, "POST")
        XCTAssertEqual(http.requests.last?.headers["Content-Type"], "application/json")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.requests.last?.body)) as? [String: String])
        XCTAssertEqual(payload["credit_id"], "RateLimitResetCredit_target", "the freshly matched id, by expiry")
        XCTAssertEqual(payload["redeem_request_id"], "redeem-1", "the caller's idempotency key, verbatim")
    }

    func testAClaimRefusedWithACutShortTokenRenewsTheSignInOnceAndRetries() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexLogin.tokenURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"access_token":"token-new","refresh_token":"refresh-new"}"#.utf8))
            case _ where request.headers["Authorization"] == "Bearer token-123":
                HTTPResponse(statusCode: 401, headers: [:], body: Data())
            case CodexUsageClient.resetCreditsURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Self.listBody())
            default:
                HTTPResponse(statusCode: 200, headers: [:], body: Self.consumeBody(code: "reset"))
            }
        }
        let runtime = try makeRuntime(http: http, credential: .oauth(OAuthTokens(
            accessToken: "token-123", refreshToken: "refresh-123", extras: ["chatgpt_account_id": "acct-456"]
        )))

        let outcome = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")

        XCTAssertEqual(outcome, .success)
        XCTAssertEqual(http.requests.map(\.url), [
            CodexUsageClient.resetCreditsURL, CodexLogin.tokenURL, CodexUsageClient.resetCreditsURL, CodexUsageClient.consumeResetCreditURL
        ])
        XCTAssertEqual(http.requests.last?.headers["Authorization"], "Bearer token-new")
    }

    func testClaimFailuresCollapseToFriendlyOutcomes() async throws {
        let noRequests = RoutingHTTPClient { request in
            XCTFail("no request should be sent without a credential: \(request.url)")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        let cases: [(name: String, runtime: AccountRuntime, expected: ResetClaimOutcome)] = [
            ("list down", try makeRuntime(http: makeHTTP(listStatus: 503)), .failed(.refused)),
            ("list rejected", try makeRuntime(http: makeHTTP(listStatus: 401)), .failed(.signInExpired)),
            ("consume down", try makeRuntime(http: makeHTTP(consumeStatus: 500, consumeBody: Data("gateway error".utf8))),
             .failed(.refused)),
            ("signed out", try makeRuntime(http: noRequests, credential: nil), .failed(.signInExpired))
        ]

        for entry in cases {
            let outcome = await entry.runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")
            XCTAssertEqual(outcome, entry.expected, entry.name)
        }
    }

    func testLostConsumeAnswerIsRetriedWithTheSameKeyAndCredit() async throws {
        let consumed = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.resetCreditsURL:
                let body = consumed.value ? Data(#"{"credits": [], "available_count": 0}"#.utf8) : Self.listBody()
                return HTTPResponse(statusCode: 200, headers: [:], body: body)
            case CodexUsageClient.consumeResetCreditURL:
                guard consumed.value else {
                    consumed.value = true
                    throw URLError(.networkConnectionLost)
                }
                return HTTPResponse(statusCode: 200, headers: [:], body: Self.consumeBody(code: "already_redeemed"))
            default:
                XCTFail("unexpected request: \(request.url)")
                return HTTPResponse(statusCode: 500, headers: [:], body: Data())
            }
        }
        let runtime = try makeRuntime(http: http)

        let first = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")
        let retry = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")

        XCTAssertEqual(first, .failed(.connection))
        XCTAssertEqual(retry, .success, "already_redeemed proves the original claim landed")
        XCTAssertEqual(http.requests.filter { $0.url == CodexUsageClient.resetCreditsURL }.count, 1, "the replay skips matching")
        let replay = try XCTUnwrap(http.requests.last)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(replay.body)) as? [String: String])
        XCTAssertEqual(payload["credit_id"], "RateLimitResetCredit_target", "the originally matched credit id")
        XCTAssertEqual(payload["redeem_request_id"], "redeem-1")
    }

    func testALostAnswerIsReplayedAfterARestartInsteadOfSpendingAnotherCredit() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let account = await AccountStore.forTesting(defaults: defaults, vault: vault).added(
            kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "token", extras: ["chatgpt_account_id": "acct-456"])))
        let consumed = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.usageURL:
                return .json(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#)
            case CodexUsageClient.resetCreditsURL:
                let second = #"{"id":"second","expires_at":4000000000}"#
                return .json(#"{"credits":[\#(consumed.value ? second : #"{"id":"first","expires_at":4000000000},"# + second)]}"#)
            default:
                guard consumed.value else {
                    consumed.value = true
                    throw URLError(.networkConnectionLost)
                }
                return .json(#"{"code":"already_redeemed"}"#)
            }
        }
        func claimAfterLaunch(_ requestID: String) async throws -> ResetClaimOutcome {
            let container = AppContainer.forTesting(accounts: AccountStore.forTesting(defaults: defaults, vault: vault), defaults: defaults, http: http)
            return await (try XCTUnwrap(container.resetClaim(for: account.cardID))).claimReset(.codexCredit(Self.expiry), requestID)
        }

        let lost = try await claimAfterLaunch("original")
        let retry = try await claimAfterLaunch("after-restart")
        let next = try await claimAfterLaunch("next")

        XCTAssertEqual([lost, retry, next], [.failed(.connection), .success, .success])
        let posts = try http.requests.filter { $0.method == "POST" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.body)) as? [String: String])
        }
        XCTAssertEqual(posts.map { $0["credit_id"] }, ["first", "first", "second"])
        XCTAssertEqual(posts.map { $0["redeem_request_id"] }, ["original", "original", "next"], "a settled claim is forgotten")
    }

    /// Nobody knows whether the first claim spent its credit, so the press that hears the refusal spends no other.
    func testARefusedRepeatOfALostClaimIsUnconfirmedAndOnlyTheNextPressSpendsAnotherCredit() async throws {
        for status in [400, 404, 410, 422] {
            let accounts = AccountStore.forTesting(defaults: isolatedDefaults())
            let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "token")))
            let posts = TestSwitch(0)
            let http = RoutingHTTPClient { request in
                switch request.url {
                case CodexUsageClient.usageURL:
                    return .json(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#)
                case CodexUsageClient.resetCreditsURL:
                    let second = #"{"id":"second","expires_at":4000000000}"#
                    return .json(#"{"credits":[\#(posts.value > 0 ? second : #"{"id":"first","expires_at":4000000000},"# + second)]}"#)
                default:
                    posts.value += 1
                    if posts.value == 1 { throw URLError(.networkConnectionLost) }
                    return posts.value == 2 ? .json("{}", status: status) : .json(#"{"code":"reset"}"#)
                }
            }
            let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: http)
            // The popover keeps its request id until a claim is settled.
            func press() async throws -> ResetClaimOutcome {
                await (try XCTUnwrap(container.resetClaim(for: account.cardID))).claim(
                    ResetItem(kind: .full, expiresAt: Self.expiry, claim: .codexCredit(Self.expiry)), requestID: "popover")
            }
            func listReads() -> Int { http.requests.filter { $0.url == CodexUsageClient.resetCreditsURL }.count }

            let lost = try await press()
            let before = listReads()
            let refused = try await press()
            XCTAssertEqual([lost, refused], [.failed(.connection), .unconfirmed], "\(status)")
            XCTAssertEqual(posts.value, 2, "\(status): this press spends no other credit")
            try await waitUntil { listReads() == before + 1 }
            let next = try await press()
            XCTAssertEqual(next, .success, "\(status)")

            let bodies = try http.requests.filter { $0.method == "POST" }.map {
                try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.body)) as? [String: String])
            }
            XCTAssertEqual(bodies.map { $0["credit_id"] }, ["first", "first", "second"], "\(status)")
            let ids = bodies.map { $0["redeem_request_id"] }
            XCTAssertEqual(ids[1], "popover")
            XCTAssertNotEqual(ids[2], "popover", "\(status): a request id stands for one credit")
        }
    }

    func testUnsettledClaimsGoWithTheirCreditAndTheirAccount() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let kept = await accounts.added(kind: .codex, label: "Kept", credential: .oauth(.init(accessToken: "a")))
        let removed = await accounts.added(kind: .codex, label: "Removed", credential: .oauth(.init(accessToken: "b")))
        func claim(_ credit: String, expiredFor age: TimeInterval) -> CodexUnsettledClaims.Claim {
            .init(requestID: "request-\(credit)", creditID: credit, accountID: "acct", expiry: Date().addingTimeInterval(-age))
        }
        let saved = CodexUnsettledClaims(defaults: defaults)
        for (id, claim) in [
            (kept.id, claim("late", expiredFor: 80_000)), (kept.id, claim("gone", expiredFor: 90_000)),
            (removed.id, claim("removed", expiredFor: 0))
        ] { saved.add(claim, of: id) }

        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults)
        try await accounts.remove(removed.id)
        withExtendedLifetime(container) {}

        let data = try XCTUnwrap(defaults.data(forKey: "crossbar.codexUnsettledClaims.v1"))
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
        XCTAssertEqual(stored.mapValues { $0.map { $0["creditID"] as? String } }, [kept.id.uuidString: ["late"]])
        XCTAssertEqual(
            stored[kept.id.uuidString]?.first.map { Set($0.keys) }, ["requestID", "creditID", "accountID", "expiry"], "nothing else is stored")
    }

    func testAnAccountRemovedDuringAClaimSpendsNothingMore() async throws {
        for isReadingCredits in [true, false] {
            let held = HeldResponse()
            let http = RoutingHTTPClient { request in
                switch request.url {
                case CodexUsageClient.resetCreditsURL:
                    if isReadingCredits { await held.hold() }
                    return .init(statusCode: 200, headers: [:], body: Self.listBody())
                case CodexLogin.tokenURL:
                    await held.hold()
                    return .json(#"{"access_token":"new","refresh_token":"new-r"}"#)
                case CodexUsageClient.consumeResetCreditURL:
                    return .init(statusCode: 401, headers: [:], body: Data())
                default:
                    return .json(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#)
                }
            }
            let accounts = AccountStore.forTesting(defaults: isolatedDefaults())
            let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(OAuthTokens(
                accessToken: "old", refreshToken: "old-r", extras: ["chatgpt_account_id": "acct-456"])))
            let container = AppContainer.forTesting(accounts: accounts, defaults: isolatedDefaults(), http: http)
            let runtime = try XCTUnwrap(container.limitsStore.runtime(for: account.cardID))
            let claim = Task { await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1") }
            await held.waitUntilHeld()
            try await accounts.remove(account.id)
            await held.release()
            let outcome = await claim.value
            XCTAssertNotEqual(outcome, .success)
            XCTAssertEqual(http.requests.filter { $0.url == CodexUsageClient.consumeResetCreditURL }.count, isReadingCredits ? 0 : 1)
        }
    }

    func testMissingCreditReplaysAfterSigningInAgain() async throws {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        let account = await accounts.added(kind: .codex, label: "Work", credential: .oauth(.init(accessToken: "old")))
        let consumed = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.usageURL:
                return .json(#"{"rate_limit":{"primary_window":{"used_percent":42}}}"#)
            case CodexUsageClient.resetCreditsURL:
                return consumed.value ? .json(#"{"credits":[]}"#) : .init(statusCode: 200, headers: [:], body: Self.listBody())
            default:
                guard consumed.value else {
                    consumed.value = true
                    throw URLError(.networkConnectionLost)
                }
                return .json(#"{"code":"already_redeemed"}"#)
            }
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let service = try XCTUnwrap(container.resetClaim(for: account.cardID))
        let first = await service.claimReset(.codexCredit(Self.expiry), "original")
        XCTAssertEqual(first, .failed(.connection))
        try await container.signInReplacement.replace(with: .oauth(.init(accessToken: "new")), for: account.cardID)
        let reopened = try XCTUnwrap(container.resetClaim(for: account.cardID))
        let retry = await reopened.claimReset(.codexCredit(Self.expiry), "retry")
        XCTAssertEqual(retry, .success)
        let posts = http.requests.filter { $0.method == "POST" }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.first?.body, posts.last?.body)
        XCTAssertEqual(posts.last?.headers["Authorization"], "Bearer new")
    }

    func testSameCreditWithUpdatedExpiryKeepsItsRequestID() async throws {
        let changed = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.resetCreditsURL {
                let expiry = changed.value ? Self.expiry.addingTimeInterval(60) : Self.expiry
                return .init(statusCode: 200, headers: [:], body: Self.listBody(expiry: expiry))
            }
            changed.value = true
            return .json("{}", status: 503)
        }
        let runtime = try makeRuntime(http: http)
        _ = await runtime.claim(.codexCredit(Self.expiry), requestID: "original")
        _ = await runtime.claim(.codexCredit(Self.expiry.addingTimeInterval(60)), requestID: "retry")
        let posts = http.requests.filter { $0.method == "POST" }
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts.first?.body, posts.last?.body)
    }

    func testReopenedClaimReplaysMissingCreditUntilSettled() async throws {
        let consumed = TestSwitch(false)
        let settled = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            if request.url == CodexUsageClient.resetCreditsURL {
                let credits = consumed.value ? #"{"id":"second","expires_at":4000000000}"# :
                    #"{"id":"first","expires_at":4000000000},{"id":"second","expires_at":4000000000}"#
                return .init(statusCode: 200, headers: [:], body: Data(#"{"credits":[\#(credits)]}"#.utf8))
            }
            guard consumed.value else {
                consumed.value = true
                throw URLError(.networkConnectionLost)
            }
            return .init(statusCode: 200, headers: [:], body: Self.consumeBody(code: settled.value ? "already_redeemed" : "unknown"))
        }
        let runtime = try makeRuntime(http: http)
        let first = await runtime.claim(.codexCredit(Self.expiry), requestID: "original")
        let unknown = await runtime.claim(.codexCredit(Self.expiry), requestID: "reopened")
        settled.value = true
        let retry = await runtime.claim(.codexCredit(Self.expiry), requestID: "retry")
        _ = await runtime.claim(.codexCredit(Self.expiry), requestID: "next")
        XCTAssertEqual(first, .failed(.connection))
        XCTAssertEqual(unknown, .failed(.refused))
        XCTAssertEqual(retry, .success)
        let posts = try http.requests.filter { $0.method == "POST" }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap($0.body)) as? [String: String])
        }
        XCTAssertEqual(posts.map { $0["credit_id"] }, ["first", "first", "first", "second"])
        XCTAssertEqual(posts.map { $0["redeem_request_id"] }, ["original", "original", "original", "next"])
    }

    func testARequestRefusedAsSuchDoesNotKeepItsCredit() async throws {
        let http = makeHTTP(consumeStatus: 400, consumeBody: Data("{}".utf8))
        let claims = CodexUnsettledClaims()
        let runtime = try makeRuntime(http: http, claims: claims)
        let outcome = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")
        XCTAssertEqual(outcome, .failed(.refused))
        XCTAssertEqual(claims.claims(of: runtime.account.id, at: Date()), [])
    }

    func testAnotherAccountDoesNotReplayTheClaim() async throws {
        let http = makeHTTP()
        let claims = CodexUnsettledClaims()
        let runtime = try makeRuntime(http: http, claims: claims)
        claims.add(
            .init(requestID: "original", creditID: "another-accounts-credit", accountID: "acct-other", expiry: Self.expiry),
            of: runtime.account.id
        )
        let outcome = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")
        XCTAssertEqual(outcome, .success)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(http.requests.last?.body)) as? [String: String])
        XCTAssertEqual(payload["credit_id"], "RateLimitResetCredit_target")
        XCTAssertEqual(payload["redeem_request_id"], "redeem-1")
    }

    func testRefreshReadsEachCreditsExpiryWithTheAccountsLogin() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.usageURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"rate_limit_reset_credits":{"available_count":2}}"#.utf8))
            case CodexUsageClient.resetCreditsURL:
                HTTPResponse(statusCode: 200, headers: [:], body: Self.listBody())
            default:
                HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let runtime = try makeRuntime(http: http)

        let snapshot = try await runtime.refresh().get()

        guard case .values(_, let values, let expiries) = snapshot.line(label: "Rate Limit Resets") else {
            return XCTFail("expected the Rate Limit Resets row")
        }
        XCTAssertEqual(values, [MetricValue(number: 2, kind: .count, label: "available")])
        XCTAssertEqual(expiries, [Self.expiry, Self.expiry.addingTimeInterval(999_999)])
        let creditsRequest = try XCTUnwrap(http.requests.first { $0.url == CodexUsageClient.resetCreditsURL })
        XCTAssertEqual(creditsRequest.headers["Authorization"], "Bearer token-123")
        XCTAssertEqual(creditsRequest.headers["ChatGPT-Account-Id"], "acct-456")
    }

    func testAClaimThatFindsNoCreditMakesItsRefreshReadTheListAgain() async throws {
        let spent = TestSwitch(false)
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.usageURL:
                let count = spent.value ? 0 : 1
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"rate_limit_reset_credits":{"available_count":\#(count)}}"#.utf8))
            case CodexUsageClient.resetCreditsURL:
                let body = spent.value ? Data(#"{"credits": [], "available_count": 0}"#.utf8) : Self.listBody()
                return HTTPResponse(statusCode: 200, headers: [:], body: body)
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let runtime = try makeRuntime(http: http)
        _ = try await runtime.refresh().get()
        spent.value = true

        let outcome = await runtime.claim(.codexCredit(Self.expiry), requestID: "redeem-1")
        let snapshot = try await runtime.refresh().get()

        XCTAssertEqual(outcome, .noCredit)
        XCTAssertFalse(http.requests.contains { $0.url == CodexUsageClient.consumeResetCreditURL }, "no consume POST is ever sent")
        XCTAssertEqual(http.requests.count { $0.url == CodexUsageClient.resetCreditsURL }, 3, "the pass, the claim, and the claim's refresh")
        guard case .values(_, let values, let expiries) = snapshot.line(label: "Rate Limit Resets") else {
            return XCTFail("expected the Rate Limit Resets row")
        }
        XCTAssertEqual(values, [MetricValue(number: 0, kind: .count, label: "available")])
        XCTAssertTrue(expiries.isEmpty)
    }

    func testRefreshFallsBackToTheUsageCountWhenTheCreditListFails() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.usageURL:
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(#"{"rate_limit_reset_credits":{"available_count":1}}"#.utf8))
            case CodexUsageClient.resetCreditsURL:
                throw URLError(.timedOut)
            default:
                return HTTPResponse(statusCode: 404, headers: [:], body: Data())
            }
        }
        let runtime = try makeRuntime(http: http)

        let snapshot = try await runtime.refresh().get()

        guard case .values(_, let values, let expiries) = snapshot.line(label: "Rate Limit Resets") else {
            return XCTFail("expected the Rate Limit Resets row")
        }
        XCTAssertEqual(values, [MetricValue(number: 1, kind: .count, label: "available")])
        XCTAssertTrue(expiries.isEmpty)
    }

    private func makeHTTP(
        listStatus: Int = 200,
        consumeStatus: Int = 200,
        consumeBody: Data = consumeBody(code: "reset")
    ) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            switch request.url {
            case CodexUsageClient.resetCreditsURL:
                return HTTPResponse(statusCode: listStatus, headers: [:], body: Self.listBody())
            case CodexUsageClient.consumeResetCreditURL:
                return HTTPResponse(statusCode: consumeStatus, headers: [:], body: consumeBody)
            default:
                XCTFail("unexpected request: \(request.url)")
                return HTTPResponse(statusCode: 500, headers: [:], body: Data())
            }
        }
    }

    private func makeRuntime(
        http: RoutingHTTPClient,
        credential: AccountCredential? = .oauth(OAuthTokens(accessToken: "token-123", extras: ["chatgpt_account_id": "acct-456"])),
        claims: CodexUnsettledClaims = CodexUnsettledClaims()
    ) throws -> AccountRuntime {
        let account = Account(kind: .codex, label: "Work")
        let vault = InMemoryCredentialVault()
        if let credential { try vault.save(credential, for: account.id) }
        return AccountRuntime(account: account, vault: vault, http: http, codexClaims: claims)
    }
}
