import CrossBarAccounts
import Foundation
import Observation

@MainActor
@Observable
final class AccountRenameStore {
    struct Edit: Equatable {
        let cardID: String
        fileprivate let serial: Int
    }

    private(set) var edit: Edit?
    var draft = ""
    @ObservationIgnored private var serial = 0
    @ObservationIgnored private let accounts: AccountStore

    init(accounts: AccountStore) {
        self.accounts = accounts
    }

    func begin(_ cardID: String) {
        guard let account = accounts.account(cardID: cardID) else { return }
        commit()
        serial += 1
        edit = Edit(cardID: cardID, serial: serial)
        draft = account.label
    }

    func commit(_ edit: Edit? = nil) {
        guard let open = close(edit) else { return }
        let label = draft.trimmed
        guard !label.isEmpty,
              let account = accounts.account(cardID: open.cardID),
              account.label != label else { return }
        accounts.rename(account.id, to: label)
    }

    func cancel(_ edit: Edit? = nil) {
        close(edit)
    }

    @discardableResult
    private func close(_ edit: Edit?) -> Edit? {
        guard let open = self.edit, edit == nil || edit == open else { return nil }
        self.edit = nil
        return open
    }
}
