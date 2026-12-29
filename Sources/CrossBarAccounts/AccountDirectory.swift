import CrossBarSeats
import Foundation

/// One of CrossBar's accounts, as the command line tool names it.
package struct AccountEntry: Equatable, Sendable {
    /// The account's card id (`claude@1a2b3c4d`), as the limits output keys it.
    package let cardID: String
    package let provider: String
    package let name: String
    /// Nil until the app has read the account's sign-in once.
    package let key: AccountKey?

    package init(cardID: String, provider: String, name: String, key: AccountKey?) {
        self.cardID = cardID
        self.provider = provider
        self.name = name
        self.key = key
    }
}

/// CrossBar's accounts and their keys, read from the app's settings.
package enum AccountDirectory {
    /// What names this Mac in the limit history. Nil until the app has run once.
    package static func macID(_ defaults: UserDefaults) -> String? {
        defaults.string(forKey: AccountKeyStore.macIDKey)?.lowercased()
    }

    /// In the app's order.
    @MainActor
    package static func read(_ defaults: UserDefaults) -> [AccountEntry] {
        let keys = AccountKeyStore.published(in: defaults)
        return AccountStore.load(from: defaults).accounts.map { account in
            AccountEntry(
                cardID: account.cardID, provider: account.kind.rawValue,
                name: AccountCard(account: account).accountName, key: keys[account.cardID])
        }
    }
}
