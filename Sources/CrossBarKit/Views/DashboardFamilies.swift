import CrossBarAccounts
import Foundation

extension AccountCard {
    var isNamedByEmail: Bool {
        accountLabel?.contains("@") ?? false
    }
}
