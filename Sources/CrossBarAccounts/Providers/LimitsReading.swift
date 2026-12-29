import Foundation

/// Reads one account's limits. `AccountRuntime` is the real one.
@MainActor
package protocol LimitsReading: AnyObject {
    func refresh() async -> Result<AccountSnapshot, RefreshFailure>
    func forgetHourlyReads()
    func restore(_ snapshot: AccountSnapshot)
    func refreshHourlyReads(of snapshot: AccountSnapshot) async -> AccountSnapshot?
}
