import Foundation
import Security
import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AccountRemovalTests: XCTestCase {
    func testRemovingAnAccountDiscardsItsInFlightTokenRefresh() async throws {
        let defaults = isolatedDefaults()
        let vault = InMemoryCredentialVault()
        let accounts = AccountStore.forTesting(defaults: defaults, vault: vault)
        let account = await accounts.added(
            kind: .claude,
            label: "Personal",
            credential: .oauth(OAuthTokens(accessToken: "old-access", refreshToken: "old-refresh", expiresAt: .distantPast))
        )
        let network = HeldResponse()
        let http = RoutingHTTPClient { _ in
            await network.hold()
            return HTTPResponse(
                statusCode: 200,
                headers: [:],
                body: Data(#"{"access_token":"new-access","refresh_token":"rotated-refresh","expires_in":3600}"#.utf8)
            )
        }
        let container = AppContainer.forTesting(accounts: accounts, defaults: defaults, http: http)
        let limitsStore = container.limitsStore

        let refresh = Task { await limitsStore.refresh(cardID: account.cardID, force: true) }
        await network.waitUntilHeld()
        XCTAssertEqual(limitsStore.refreshingCardIDs, [account.cardID])
        XCTAssertEqual(http.requests.map(\.url.absoluteString), ["https://platform.claude.com/v1/oauth/token"])

        try await accounts.remove(account.id)

        XCTAssertTrue(limitsStore.refreshingCardIDs.isEmpty, "removal cancels the refresh before remove returns")
        await network.release()
        let outcome = await refresh.value

        XCTAssertEqual(outcome, .skipped)
        XCTAssertNil(try vault.load(account.id), "the late token response must not recreate the credential")
        XCTAssertNil(limitsStore.snapshots[account.cardID])
        XCTAssertNil(limitsStore.errorMessage(for: account.cardID))
        XCTAssertTrue(limitsStore.refreshingCardIDs.isEmpty)
        XCTAssertNil(AccountSnapshotCache(userDefaults: defaults).load()[account.cardID])
        XCTAssertTrue(accounts.accounts.isEmpty)
        XCTAssertTrue(container.layout.displayGroups.isEmpty)
    }

    func testAFailedRemovalKeepsTheAccountAndExplainsTheKeychainError() async throws {
        let vault = FailingVault()
        vault.deleteError.value = KeychainVaultError.status(errSecInteractionNotAllowed)
        let accounts = AccountStore.forTesting(defaults: isolatedDefaults(), vault: vault)
        let account = await accounts.added(kind: .claude, label: "Claude", credential: .oauth(.init(accessToken: "key")))

        var problem: String?
        do { try await accounts.remove(account.id) } catch { problem = error.localizedDescription }

        XCTAssertEqual(accounts.accounts.map(\.id), [account.id])
        let keychainReason = try XCTUnwrap(SecCopyErrorMessageString(errSecInteractionNotAllowed, nil) as String?)
        XCTAssertEqual(problem, "CrossBar couldn't use its Keychain item for this account (\(keychainReason)).")
    }
}
