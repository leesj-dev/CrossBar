/// Checks for new releases. Only a released build has one: a development build has no appcast, so the
/// update controls stay hidden.
@MainActor
public protocol AppUpdating: AnyObject {
    /// False while a check or an update is already running.
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    func checkForUpdates()
}
