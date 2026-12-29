import Foundation
import os
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

final class ProviderLoginTests: XCTestCase {
    func testClaudeLoginExchangesCodeAndMapsProfile() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/v1/oauth/token":
                Self.response(#"{"access_token":"claude-access","refresh_token":"claude-refresh","expires_in":3600}"#)
            case "/api/oauth/profile":
                Self.response(#"{"account":{"email":"claude@example.com","uuid":"acct"}}"#)
            default:
                Self.response("{}", status: 404)
            }
        }
        let prompt = PromptCapture()
        let callback = CallbackStatus()

        let result = try await ClaudeLogin(http: http).login(
            prompt: Self.browserPrompt(prompt, callback: callback),
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "claude@example.com")
        XCTAssertEqual(callback.value, 200)
        let authorizeURL = try XCTUnwrap(prompt.value?.browserURL)
        let query = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "scope" }?.value, "user:profile user:inference")
        let tokenRequest = try XCTUnwrap(http.requests.first { $0.url.path == "/v1/oauth/token" })
        let body = try XCTUnwrap(Self.jsonBody(tokenRequest))
        XCTAssertEqual(body["grant_type"] as? String, "authorization_code")
        XCTAssertEqual(body["code"] as? String, "fake-authorization-code")
        XCTAssertEqual(body["client_id"] as? String, ClaudeLogin.clientID)
        XCTAssertEqual((body["redirect_uri"] as? String).flatMap(URL.init(string:))?.host, "localhost")
        let verifier = try XCTUnwrap(body["code_verifier"] as? String)
        XCTAssertNotEqual(body["state"] as? String, verifier)
        XCTAssertEqual(body["state"] as? String, query.first { $0.name == "state" }?.value)
        XCTAssertFalse(authorizeURL.absoluteString.contains(verifier), "the authorize URL carries the challenge, never the verifier")
    }

    func testClaudeLoginFailsWhenItCannotReadTheProfile() async throws {
        let profiles = [
            Self.response(#"{"type":"error","error":{"type":"rate_limit_error"}}"#, status: 429),
            Self.response(#"{"account":{"email":"claude@example.com"}}"#)
        ]
        for profile in profiles {
            let http = RoutingHTTPClient { request in
                request.url.path == "/v1/oauth/token"
                    ? Self.response(#"{"access_token":"claude-access","refresh_token":"claude-refresh","expires_in":3600}"#)
                    : profile
            }
            do {
                let result = try await ClaudeLogin(http: http).login(
                    prompt: Self.browserPrompt(PromptCapture(), callback: CallbackStatus()),
                    pastedCode: emptyInput()
                )
                XCTFail("signed in as \(result.label) without the profile that identifies the account (HTTP \(profile.statusCode))")
            } catch {
                XCTAssertEqual(error.localizedDescription, "Claude didn’t return your profile. Click Try Again to sign in again.")
            }
        }
    }

    func testCodexLoginUsesPiOriginatorAndMapsAccountClaims() async throws {
        let accessToken = Self.jwt(#"{"https://api.openai.com/auth":{"chatgpt_account_id":"chatgpt-account"}}"#)
        let idToken = Self.jwt(#"{"email":"codex@example.com"}"#)
        let http = RoutingHTTPClient { request in
            guard request.url.path == "/oauth/token" else { return Self.response("{}", status: 404) }
            return Self.response("""
            {"access_token":"\(accessToken)","refresh_token":"codex-refresh","id_token":"\(idToken)","expires_in":3600}
            """)
        }
        let prompt = PromptCapture()
        let callback = CallbackStatus()

        let result = try await CodexLogin(http: http).login(
            prompt: Self.browserPrompt(prompt, callback: callback),
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "codex@example.com")
        XCTAssertEqual(callback.value, 200)
        guard case .oauth(let tokens) = result.credential else {
            return XCTFail("Expected OAuth credentials")
        }
        XCTAssertEqual(tokens.extras["chatgpt_account_id"], "chatgpt-account")
        let authorizeURL = try XCTUnwrap(prompt.value?.browserURL)
        let query = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.first { $0.name == "originator" }?.value, "pi")
        XCTAssertEqual(query.first { $0.name == "scope" }?.value, "openid profile email offline_access")
        XCTAssertEqual(query.first { $0.name == "redirect_uri" }?.value, "http://localhost:1455/auth/callback")
        let body = Self.formBody(try XCTUnwrap(http.requests.first { $0.url.path == "/oauth/token" }))
        XCTAssertEqual(body["grant_type"], "authorization_code")
        XCTAssertEqual(body["client_id"], CodexLogin.clientID)
        XCTAssertEqual(body["code"], "fake-authorization-code")
        XCTAssertEqual(body["redirect_uri"], "http://localhost:1455/auth/callback")
        XCTAssertFalse(body["code_verifier", default: ""].isEmpty)
    }

    /// Nothing is pasted. The end of the input is the user giving up, which must not come before the browser's answer,
    /// but has to come when there is none.
    private func emptyInput() -> AsyncStream<String> {
        AsyncStream {
            try? await Task.sleep(for: .seconds(10))
            return nil
        }
    }

    private func pastedInput(_ value: String) -> AsyncStream<String> {
        AsyncStream { $0.yield(value); $0.finish() }
    }

    private static func ollamaHTTP(account: String, status: Int = 200) -> RoutingHTTPClient {
        RoutingHTTPClient { request in
            request.url.path == "/api/me"
                ? Self.response(account, status: status)
                : Self.response(#"{"included":{"balance_usd":72.5,"allowance_usd":100}}"#)
        }
    }

    private static func browserPrompt(
        _ prompt: PromptCapture,
        callback: CallbackStatus
    ) -> @Sendable (LoginPrompt) async -> Void {
        { value in
            prompt.store(value)
            guard case .browser(let authorizeURL, _) = value else { return }
            callback.store(await Self.completeLoopbackCallback(authorizeURL))
        }
    }

    private static func completeLoopbackCallback(_ authorizeURL: URL) async -> Int? {
        guard
            let items = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems,
            let redirect = items.first(where: { $0.name == "redirect_uri" })?.value,
            let state = items.first(where: { $0.name == "state" })?.value,
            var callback = URLComponents(string: redirect)
        else { return nil }
        callback.host = "127.0.0.1"
        callback.queryItems = [
            URLQueryItem(name: "code", value: "fake-authorization-code"),
            URLQueryItem(name: "state", value: state)
        ]
        guard let url = callback.url else { return nil }
        do {
            let (_, response) = try await URLSession.shared.data(from: url)
            return (response as? HTTPURLResponse)?.statusCode
        } catch {
            return nil
        }
    }

    private static func response(_ json: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(statusCode: status, headers: [:], body: Data(json.utf8))
    }

    private static func jsonBody(_ request: HTTPRequest) -> [String: Any]? {
        guard let body = request.body else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    private static func formBody(_ request: HTTPRequest) -> [String: String] {
        guard
            let body = request.body.flatMap({ String(data: $0, encoding: .utf8) }),
            let items = URLComponents(string: "https://example.invalid/?\(body)")?.queryItems
        else { return [:] }
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, last in last })
    }

    private static func jwt(_ payload: String) -> String {
        let encoded = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "eyJhbGciOiJub25lIn0.\(encoded).signature"
    }

    func testCopilotDeviceLoginMapsGitHubProfile() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/login/device/code":
                Self.response(#"{"device_code":"device","user_code":"ABCD-EFGH","verification_uri":"https://github.com/login/device","expires_in":600,"interval":1}"#)
            case "/login/oauth/access_token":
                Self.response(#"{"access_token":"copilot-access"}"#)
            case "/user":
                Self.response(#"{"login":"copilot-user"}"#)
            default:
                Self.response("{}", status: 404)
            }
        }
        let prompt = PromptCapture()

        let result = try await CopilotLogin(http: http).login(
            prompt: { prompt.store($0) },
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "copilot-user")
        XCTAssertEqual(prompt.value?.deviceCode?.userCode, "ABCD-EFGH")
        let start = try XCTUnwrap(http.requests.first { $0.url.path == "/login/device/code" })
        XCTAssertEqual(Self.formBody(start)["scope"], "read:user")
        let token = try XCTUnwrap(http.requests.first { $0.url.path == "/login/oauth/access_token" })
        XCTAssertEqual(Self.formBody(token)["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        XCTAssertEqual(Self.formBody(token)["device_code"], "device")
    }

    func testGrokDeviceLoginMapsEmailFromToken() async throws {
        let accessToken = Self.jwt(#"{"email":"grok@example.com"}"#)
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/oauth2/device/code":
                Self.response(#"{"device_code":"device","user_code":"GROK-CODE","verification_uri":"https://auth.x.ai/activate","verification_uri_complete":"https:/activate","expires_in":600,"interval":1}"#)
            case "/oauth2/token":
                Self.response("""
                {"access_token":"\(accessToken)","refresh_token":"grok-refresh","expires_in":3600}
                """)
            default:
                Self.response("{}", status: 404)
            }
        }
        let prompt = PromptCapture()

        let result = try await GrokLogin(http: http).login(
            prompt: { prompt.store($0) },
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "grok@example.com")
        XCTAssertEqual(prompt.value?.deviceCode?.userCode, "GROK-CODE")
        XCTAssertEqual(prompt.value?.deviceCode?.verificationURL, URL(string: "https://auth.x.ai/activate"), "an unusable prefilled link falls back to the plain one")
        let start = try XCTUnwrap(http.requests.first { $0.url.path == "/oauth2/device/code" })
        XCTAssertEqual(Self.formBody(start)["client_id"], GrokLogin.clientID)
        XCTAssertEqual(Self.formBody(start)["scope"], "openid email offline_access grok-cli:access")
        let token = try XCTUnwrap(http.requests.first { $0.url.path == "/oauth2/token" })
        XCTAssertEqual(Self.formBody(token)["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        XCTAssertEqual(Self.formBody(token)["device_code"], "device")
    }

    func testADeviceLoginKeepsPollingThroughAServerError() async throws {
        let polls = TestSwitch(0)
        let http = RoutingHTTPClient { request in
            guard request.url.path == "/oauth2/token" else {
                return .json(#"{"device_code":"device","user_code":"GROK-CODE","verification_uri":"https://auth.x.ai/activate","expires_in":600,"interval":1}"#)
            }
            polls.value += 1
            return polls.value == 1 ? .json("<html>Bad gateway</html>", status: 502) : .json(#"{"access_token":"grok-access"}"#)
        }

        let result = try await GrokLogin(http: http).login(prompt: { _ in }, pastedCode: emptyInput())

        XCTAssertEqual(polls.value, 2)
        XCTAssertEqual(result.label, "Grok Account")
    }

    func testTheCursorLoginKeepsPollingThroughAServerError() async throws {
        let polls = TestSwitch(0)
        let http = RoutingHTTPClient { request in
            guard request.url.path == "/auth/poll" else { return .json("{}", status: 404) }
            polls.value += 1
            return polls.value == 1
                ? .json("<html>Unavailable</html>", status: 503)
                : .json(#"{"accessToken":"cursor-access","refreshToken":"cursor-refresh"}"#)
        }

        _ = try await CursorLogin(http: http).login(prompt: { _ in }, pastedCode: emptyInput())

        XCTAssertEqual(polls.value, 2)
    }

    func testTheCodexDeviceLoginKeepsPollingThroughAServerError() async throws {
        // With the callback port taken, by this test or by whoever already holds it, Codex signs in by device code.
        let blocker = try? await LoopbackCallbackServer.start(state: "blocker", port: 1455, path: "/auth/callback")
        defer { blocker?.cancel() }
        let polls = TestSwitch(0)
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/api/accounts/deviceauth/usercode":
                return .json(#"{"device_auth_id":"device","user_code":"CODE","interval":1}"#)
            case "/api/accounts/deviceauth/token":
                polls.value += 1
                return polls.value == 1
                    ? .json("<html>Bad gateway</html>", status: 502)
                    : .json(#"{"authorization_code":"code","code_verifier":"verifier"}"#)
            case "/oauth/token":
                return .json(#"{"access_token":"codex-access"}"#)
            default:
                return .json("{}", status: 404)
            }
        }

        _ = try await CodexLogin(http: http).login(prompt: { _ in }, pastedCode: emptyInput())

        XCTAssertEqual(polls.value, 2)
    }

    func testMuseDeviceLoginSendsNoScopeAndNamesTheAccountByEmail() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/oidc/device/authorization":
                Self.response(#"{"device_code":"device","user_code":"MUSE-CODE","verification_uri":"https://auth.meta.com/oauth/device/","verification_uri_complete":"https://auth.meta.com/oauth/device/?code=MUSE-CODE","expires_in":600,"interval":1}"#)
            case "/oidc/device/token":
                Self.response(#"{"access_token":"dca:muse-access","token_type":"Bearer"}"#)
            case "/muse-code/key":
                Self.response(#"{"api_key":"LLM|SYNTHETIC-inference-key","user_email":"muse@example.com","is_subs_active":true}"#)
            default:
                Self.response("{}", status: 404)
            }
        }
        let prompt = PromptCapture()

        let result = try await MuseLogin(http: http).login(
            prompt: { prompt.store($0) },
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "muse@example.com")
        XCTAssertEqual(result.credential, .oauth(OAuthTokens(
            accessToken: "dca:muse-access",
            extras: [OAuthTokens.identityKey: "muse:muse@example.com"]
        )), "only the dca: token is stored, never the inference key the key read returns")
        XCTAssertEqual(prompt.value?.deviceCode?.userCode, "MUSE-CODE")
        XCTAssertEqual(prompt.value?.deviceCode?.verificationURL, URL(string: "https://auth.meta.com/oauth/device/?code=MUSE-CODE"), "the browser opens with the code filled in")
        let start = try XCTUnwrap(http.requests.first { $0.url.path == "/oidc/device/authorization" })
        XCTAssertEqual(Self.formBody(start), ["client_id": MuseLogin.clientID], "no scope field at all")
        let token = try XCTUnwrap(http.requests.first { $0.url.path == "/oidc/device/token" })
        XCTAssertEqual(Self.formBody(token)["grant_type"], "urn:ietf:params:oauth:grant-type:device_code")
        XCTAssertEqual(Self.formBody(token)["device_code"], "device")
        let key = try XCTUnwrap(http.requests.first { $0.url.path == "/muse-code/key" })
        XCTAssertEqual(key.headers["Authorization"], "Bearer dca:muse-access")
        XCTAssertEqual(Self.jsonBody(key)?["onboard"] as? Bool, false)
    }

    func testAmpDeviceLoginOpensTheAmpCLIPageAndNamesTheAccountByItsUsageEmail() async throws {
        let accessToken = Self.jwt(#"{"sub":"user_01AMP","exp":1794290794}"#)
        let polls = TestSwitch(0)
        let http = RoutingHTTPClient { request in
            switch (request.url.host, request.url.path) {
            case ("ampcode.com", "/api/auth/cli-device-authorization"):
                return .json(#"{"device_code":"device","user_code":"DS2-3VV-FPM","verification_uri":"https://ampcode.com/auth/cli/device","verification_uri_complete":"https://ampcode.com/auth/cli/device?user_code=DS2-3VV-FPM&src=server","expires_in":300,"interval":1}"#)
            case ("ampcode.com", "/api/auth/cli-device-token"):
                polls.value += 1
                if polls.value == 1 { return .json(#"{"error":"authorization_pending"}"#, status: 400) }
                return .json(#"{"access_token":"\#(accessToken)","refresh_token":"amp-refresh"}"#)
            case (_, "/api/internal"):
                return .json(#"{"ok":true,"result":{"displayText":"Signed in as amp@example.com (example)\nIndividual credits: $1.00 remaining"}}"#)
            default:
                return .json("{}", status: 404)
            }
        }
        let prompt = PromptCapture()

        let result = try await AmpLogin(http: http).login(prompt: { prompt.store($0) }, pastedCode: emptyInput())

        XCTAssertEqual(result.label, "amp@example.com")
        XCTAssertEqual(result.credential, .oauth(OAuthTokens(
            accessToken: accessToken,
            refreshToken: "amp-refresh",
            expiresAt: Date(timeIntervalSince1970: 1_794_290_794),
            extras: [OAuthTokens.identityKey: "amp:user_01AMP"]
        )))
        XCTAssertEqual(prompt.value?.deviceCode?.userCode, "DS2-3VV-FPM")
        XCTAssertEqual(
            prompt.value?.deviceCode?.verificationURL, URL(string: "https://ampcode.com/auth/cli/device?user_code=DS2-3VV-FPM&src=server"),
            "the page Amp returns for its own code"
        )
        let start = try XCTUnwrap(http.requests.first)
        XCTAssertEqual(start.url, URL(string: "https://ampcode.com/api/auth/cli-device-authorization"))
        XCTAssertEqual(start.body, Data(), "the Amp CLI starts with an empty form")
        let tokenRequests = http.requests.filter { $0.url.path == "/api/auth/cli-device-token" }
        XCTAssertEqual(tokenRequests.count, 2)
        for poll in tokenRequests {
            XCTAssertEqual(
                Self.formBody(poll), ["device_code": "device", "grant_type": "urn:ietf:params:oauth:grant-type:device_code"],
                "Amp rejects a device token request that names a client"
            )
        }
        let usage = try XCTUnwrap(http.requests.first { $0.url.path == "/api/internal" })
        XCTAssertEqual(usage.headers["Authorization"], "Bearer \(accessToken)")
    }

    func testOpenCodeDeviceLoginRunsTheCLIsConsoleSignInAndNamesTheAccountByEmail() async throws {
        let http = RoutingHTTPClient { request in
            switch request.url.path {
            case "/console/auth/device/code":
                Self.response(#"{"device_code":"device","user_code":"OPEN-CODE","verification_uri_complete":"/console/device?user_code=OPEN-CODE&client_id=opencode-cli","expires_in":600,"interval":1}"#)
            case "/console/auth/device/token":
                Self.response(#"{"access_token":"console","refresh_token":"console-refresh","expires_in":3600,"token_type":"Bearer","org_id":"wrk_01"}"#)
            case "/console/api/user":
                Self.response(#"{"id":"usr_01","email":"dev@example.com","name":"Dev","role":"owner"}"#)
            default:
                Self.response("{}", status: 404)
            }
        }
        let prompt = PromptCapture()

        let result = try await OpenCodeLogin(http: http).login(prompt: { prompt.store($0) }, pastedCode: emptyInput())

        XCTAssertEqual(result.label, "dev@example.com")
        guard case .oauth(let tokens) = result.credential else { return XCTFail("expected a sign-in") }
        XCTAssertEqual(tokens.accessToken, "console")
        XCTAssertEqual(tokens.refreshToken, "console-refresh")
        XCTAssertNotNil(tokens.expiresAt)
        XCTAssertEqual(tokens.extras, [OAuthTokens.identityKey: "opencode:usr_01:wrk_01", OpenCodeLogin.orgKey: "wrk_01"])
        XCTAssertEqual(prompt.value?.deviceCode?.userCode, "OPEN-CODE")
        XCTAssertEqual(
            prompt.value?.deviceCode?.verificationURL,
            URL(string: "https://opencode.ai/console/device?user_code=OPEN-CODE&client_id=opencode-cli")
        )
        let start = try XCTUnwrap(http.requests.first { $0.url.path == "/console/auth/device/code" })
        XCTAssertEqual(Self.formBody(start), ["client_id": "opencode-cli", "supports_org_scope": "true"])
        let user = try XCTUnwrap(http.requests.first { $0.url.path == "/console/api/user" })
        XCTAssertEqual(user.headers["Authorization"], "Bearer console")
        XCTAssertEqual(user.headers["x-org-id"], "wrk_01")
    }

    func testCursorLoginPollsForTokens() async throws {
        let http = RoutingHTTPClient { _ in
            Self.response(#"{"accessToken":"\#(Self.jwt(#"{"sub":"auth0|user_abc"}"#))","refreshToken":"cursor-refresh","authId":"auth0|user_abc"}"#)
        }
        let prompt = PromptCapture()

        let result = try await CursorLogin(http: http).login(
            prompt: { prompt.store($0) },
            pastedCode: emptyInput()
        )

        XCTAssertEqual(result.label, "Grok Build Account")
        XCTAssertEqual(result.credential.identity, "cursor:user_abc", "the id comes from the token's subject; the poll carries no user id")
        let authorizeURL = try XCTUnwrap(prompt.value?.browserURL)
        XCTAssertEqual(authorizeURL.host, "cursor.com")
        XCTAssertEqual(authorizeURL.path, "/loginDeepControl")
        let authorizeQuery = try XCTUnwrap(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(authorizeQuery.first { $0.name == "mode" }?.value, "login")
        XCTAssertEqual(authorizeQuery.first { $0.name == "redirectTarget" }?.value, "cli")
        let poll = try XCTUnwrap(http.requests.first { $0.url.path == "/auth/poll" })
        let pollQuery = URLComponents(url: poll.url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertFalse(pollQuery?.first { $0.name == "uuid" }?.value?.isEmpty ?? true)
        XCTAssertFalse(pollQuery?.first { $0.name == "verifier" }?.value?.isEmpty ?? true)
    }

    func testCursorLoginNamesTheAccountByTheProfileEmail() async throws {
        let accessToken = Self.jwt(#"{"sub":"auth0|user_abc"}"#)
        let http = RoutingHTTPClient { request in
            request.url.path == "/api/auth/me"
                ? Self.response(#"{"email":"dev@example.com","name":"Dev","sub":"auth0|user_abc"}"#)
                : Self.response(#"{"accessToken":"\#(accessToken)","refreshToken":"cursor-refresh"}"#)
        }

        let result = try await CursorLogin(http: http).login(prompt: { _ in }, pastedCode: emptyInput())

        XCTAssertEqual(result.label, "dev@example.com")
        let profile = try XCTUnwrap(http.requests.first { $0.url.path == "/api/auth/me" })
        XCTAssertEqual(profile.url.host, "cursor.com")
        XCTAssertEqual(profile.headers["Cookie"], "WorkosCursorSessionToken=user_abc%3A%3A\(accessToken)")
    }

    func testCursorLoginKeepsTheDefaultNameWhenTheProfileReadFails() async throws {
        let http = RoutingHTTPClient { request in
            request.url.path == "/api/auth/me"
                ? Self.response("{}", status: 500)
                : Self.response(#"{"accessToken":"\#(Self.jwt(#"{"sub":"auth0|user_abc"}"#))","refreshToken":"cursor-refresh"}"#)
        }

        let result = try await CursorLogin(http: http).login(prompt: { _ in }, pastedCode: emptyInput())

        XCTAssertNotNil(http.requests.first { $0.url.path == "/api/auth/me" })
        XCTAssertEqual(result.label, "Grok Build Account")
        XCTAssertEqual(result.credential.identity, "cursor:user_abc")
    }

    func testAnAnswerOfAnotherShapeIsAnInvalidResponse() {
        XCTAssertThrowsError(try LoginHTTP.decode(OAuthTokenResponse.self, from: Self.response(#"{"unexpected":1}"#))) { error in
            XCTAssertEqual(error.localizedDescription, "The sign-in service returned an invalid response.")
        }
    }

    func testOllamaKeyLoginNamesTheAccountByTheEmailOfItsPlanRead() async throws {
        for account in [#"{"Email":"dev@example.com","Name":"dev","Plan":"pro"}"#, #"{"email":"dev@example.com","name":"dev","plan":"pro"}"#] {
            let http = Self.ollamaHTTP(account: account)

            let result = try await APIKeyLogin(kind: .ollama, http: http).login(prompt: { _ in }, pastedCode: pastedInput("ollama-key"))

            XCTAssertEqual(result.label, "dev@example.com")
            XCTAssertEqual(http.requests.filter { $0.url.path == "/api/me" }.count, 1, "the plan read names the account; no second request")
        }
    }

    func testOllamaKeyLoginKeepsTheProviderNameWithoutAnEmail() async throws {
        for (account, status) in [(#"{"Name":"dev","Plan":"free"}"#, 200), (#"{"Email":""}"#, 200), ("{}", 401)] {
            let http = Self.ollamaHTTP(account: account, status: status)

            let result = try await APIKeyLogin(kind: .ollama, http: http).login(prompt: { _ in }, pastedCode: pastedInput("ollama-key"))

            XCTAssertEqual(result.label, "Ollama")
        }
    }

    func testOllamaKeyLoginAddsAFreePlanAccount() async throws {
        let http = RoutingHTTPClient(handler: OllamaFreePlanTests.route(balance: OllamaFreePlanTests.balance))

        let result = try await APIKeyLogin(kind: .ollama, http: http).login(prompt: { _ in }, pastedCode: pastedInput("ollama-key"))

        XCTAssertEqual(result.label, "free@example.com")
    }
}

private final class PromptCapture: @unchecked Sendable {
    private let prompt = OSAllocatedUnfairLock<LoginPrompt?>(initialState: nil)

    var value: LoginPrompt? { prompt.withLock { $0 } }

    func store(_ value: LoginPrompt) {
        prompt.withLock { $0 = value }
    }
}

extension LoginPrompt {
    fileprivate var browserURL: URL? {
        guard case .browser(let url, _) = self else { return nil }
        return url
    }

    fileprivate var deviceCode: (userCode: String, verificationURL: URL)? {
        guard case .deviceCode(let userCode, let verificationURL) = self else { return nil }
        return (userCode, verificationURL)
    }
}

private final class CallbackStatus: @unchecked Sendable {
    private let status = OSAllocatedUnfairLock<Int?>(initialState: nil)

    var value: Int? { status.withLock { $0 } }

    func store(_ value: Int?) {
        status.withLock { $0 = value }
    }
}
