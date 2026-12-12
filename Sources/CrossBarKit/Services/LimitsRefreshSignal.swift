import Foundation

/// How `crossbar refresh` asks the running app to refresh limits. Both sides post distributed notifications
/// named after the app's bundle identifier, so a development copy and the release don't answer each other.
///
/// The command posts a request: its object is a fresh request id and its user info lists the account ids to
/// refresh. The app answers with replies whose object is that request id: `accepted` at once, `finished` once
/// every listed account's refresh has ended, whether it read new usage or failed. The request carries no
/// credentials and the replies carry no usage: the command reads usage from the app's settings domain.
public enum LimitsRefreshSignal {
    public static let accountIDsKey = "accountIDs"
    public static let stateKey = "state"
    /// More ids than any Mac has accounts; a longer list is cut here.
    public static let maxAccountIDs = 64

    public enum State: String, Sendable {
        case accepted
        case finished
    }

    public static func requestName(bundleIdentifier: String) -> Notification.Name {
        Notification.Name("\(bundleIdentifier).limits-refresh.request")
    }

    public static func replyName(bundleIdentifier: String) -> Notification.Name {
        Notification.Name("\(bundleIdentifier).limits-refresh.reply")
    }

    /// The account ids a request lists, or nil when it lists none the right way.
    public static func accountIDs(in userInfo: [AnyHashable: Any]?) -> [String]? {
        guard let ids = userInfo?[accountIDsKey] as? [String] else { return nil }
        return Array(ids.prefix(maxAccountIDs))
    }
}
