import XCTest
@testable import CrossBarAccounts
@testable import CrossBarKit

@MainActor
final class AccountRenameStoreTests: XCTestCase {
    func testCommitSavesTheTrimmedDraft() async {
        let (accounts, renaming) = makeStores()
        let account = await accounts.added(kind: .claude, label: "AM1", credential: .oauth(.init(accessToken: "key")))

        renaming.begin(account.cardID)
        renaming.draft = "  Personal \n"
        renaming.commit()

        XCTAssertEqual(accounts.account(cardID: account.cardID)?.label, "Personal")
        XCTAssertNil(renaming.edit)
    }

    func testCommittingAnEmptyDraftKeepsTheName() async {
        let (accounts, renaming) = makeStores()
        let account = await accounts.added(kind: .codex, label: "alex@example.com", credential: .oauth(.init(accessToken: "key")))

        renaming.begin(account.cardID)
        renaming.draft = " \t "
        renaming.commit()

        XCTAssertEqual(accounts.account(cardID: account.cardID)?.label, "alex@example.com")
        XCTAssertNil(renaming.edit)
    }

    func testCancelDiscardsTheDraft() async {
        let (accounts, renaming) = makeStores()
        let account = await accounts.added(kind: .claude, label: "AM1", credential: .oauth(.init(accessToken: "key")))

        renaming.begin(account.cardID)
        renaming.draft = "AM2"
        renaming.cancel()
        renaming.commit()

        XCTAssertEqual(accounts.account(cardID: account.cardID)?.label, "AM1")
        XCTAssertNil(renaming.edit)
    }

    func testAnUnchangedDraftDoesNotTouchTheAccounts() async {
        let (accounts, renaming) = makeStores()
        let account = await accounts.added(kind: .claude, label: "AM1", credential: .oauth(.init(accessToken: "key")))
        renaming.begin(account.cardID)
        renaming.draft = " AM1 "
        accounts.didChange = { XCTFail("a no-op rename must not make AppContainer re-apply the layout") }

        renaming.commit()
    }

    func testBeginningAnotherRenameSavesTheOpenOne() async {
        let (accounts, renaming) = makeStores()
        let first = await accounts.added(kind: .claude, label: "AM1", credential: .oauth(.init(accessToken: "key")))
        let second = await accounts.added(kind: .claude, label: "AM2", credential: .oauth(.init(accessToken: "key")))

        renaming.begin(first.cardID)
        renaming.draft = "Work"
        renaming.begin(second.cardID)

        XCTAssertEqual(accounts.account(cardID: first.cardID)?.label, "Work")
        XCTAssertEqual(renaming.edit?.cardID, second.cardID)
        XCTAssertEqual(renaming.draft, "AM2")
    }

    func testAStaleEditCannotCloseTheNextOne() async throws {
        let (accounts, renaming) = makeStores()
        let account = await accounts.added(kind: .claude, label: "AM1", credential: .oauth(.init(accessToken: "key")))

        renaming.begin(account.cardID)
        let stale = try XCTUnwrap(renaming.edit)
        renaming.cancel()
        renaming.begin(account.cardID)
        renaming.draft = "AM3"

        renaming.commit(stale)
        renaming.cancel(stale)

        XCTAssertEqual(renaming.edit?.cardID, account.cardID)
        XCTAssertEqual(accounts.account(cardID: account.cardID)?.label, "AM1")
    }

    func testRenamingAnUnknownAccountDoesNothing() {
        let (_, renaming) = makeStores()

        renaming.begin("claude@missing")

        XCTAssertNil(renaming.edit)
    }

    func testFullNamePairsProviderAndAccountName() {
        XCTAssertEqual(
            AccountCard(id: "claude@1", kind: .claude, accountLabel: "AM1").fullName,
            "Claude · AM1"
        )
        XCTAssertEqual(
            AccountCard(id: "claude@2", kind: .claude, accountLabel: "").fullName,
            "Claude"
        )
        XCTAssertEqual(
            AccountCard(id: "codex@1", kind: .codex, accountLabel: "chatgpt").fullName,
            "ChatGPT"
        )
    }

    private func makeStores() -> (AccountStore, AccountRenameStore) {
        let defaults = isolatedDefaults()
        let accounts = AccountStore.forTesting(defaults: defaults)
        return (accounts, AccountRenameStore(accounts: accounts))
    }
}
