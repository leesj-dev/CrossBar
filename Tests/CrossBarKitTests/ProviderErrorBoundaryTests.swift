import Foundation
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class ProviderErrorBoundaryTests: XCTestCase {
    private static let signedInKinds: [(ProviderKind, AccountCredential)] = [
        (.claude, .oauth(OAuthTokens(accessToken: "token"))),
        (.codex, .oauth(OAuthTokens(accessToken: "token")))
    ]

    private func refresh(
        _ kind: ProviderKind, credential: AccountCredential = .oauth(.init(accessToken: "key")),
        handler: @escaping @Sendable (HTTPRequest) async throws -> HTTPResponse
    ) async throws -> Result<AccountSnapshot, RefreshFailure> {
        let account = Account(kind: kind, label: "Work")
        let vault = InMemoryCredentialVault()
        try vault.save(credential, for: account.id)
        return await AccountRuntime(account: account, vault: vault, http: RoutingHTTPClient(handler: handler)).refresh()
    }

    func testAnUnauthorizedResponseIsARefusedCredentialWhateverTheBodySays() async throws {
        for (kind, credential) in Self.signedInKinds {
            let snapshot = try await refresh(kind, credential: credential) { _ in .json("{}", status: 401) }
            XCTAssertEqual(snapshot.failure?.message, ProviderError.signInExpired(kind).localizedDescription, "\(kind)")
        }
    }

    func testAMissingKeychainItemAsksForANewSignIn() async {
        let accounts = [
            (Account(kind: .claude, label: "Work"), "Claude sign-in expired. Sign in again to keep reading usage."),
            (Account(kind: .codex, label: "Work"), "ChatGPT sign-in expired. Sign in again to keep reading usage.")
        ]
        for (account, message) in accounts {
            let runtime = AccountRuntime(account: account, vault: InMemoryCredentialVault(), http: RoutingHTTPClient { _ in .json("") })
            let snapshot = await runtime.refresh()
            XCTAssertEqual(snapshot.failure?.message, message)
        }
    }

    func testAServerErrorNamesItsStatus() async throws {
        for (kind, credential) in Self.signedInKinds {
            let snapshot = try await refresh(kind, credential: credential) { _ in .json("<html>down</html>", status: 503) }
            XCTAssertEqual(snapshot.failure?.message, ProviderError.requestFailed(503).localizedDescription, "\(kind)")
        }
    }

    func testATransportErrorKeepsItsOwnMessage() async throws {
        let offline = URLError(.notConnectedToInternet)
        for (kind, credential) in Self.signedInKinds {
            let snapshot = try await refresh(kind, credential: credential) { _ in throw offline }
            XCTAssertEqual(snapshot.failure?.message, offline.localizedDescription, "\(kind)")
        }
    }
}
