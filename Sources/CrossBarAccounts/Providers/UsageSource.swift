import Foundation

/// Reads one account's usage from its provider.
@MainActor
package protocol UsageSource {
    func read(_ credential: AccountCredential) async throws -> ProviderUsage
}

/// Shows parts of the last saved snapshot until its own reads have answered.
@MainActor
protocol SnapshotRestoring: UsageSource {
    func restore(_ snapshot: AccountSnapshot)
}

/// Asks for some things only once an hour.
@MainActor
protocol HourlyReading: UsageSource {
    /// The next pass asks for them again.
    func forgetHourlyReads()
}

/// Has hourly reads that can't be sent beside the usage read.
@MainActor
protocol HourlyRefreshing: UsageSource {
    /// Nil when nothing changed.
    func refreshHourlyReads(of snapshot: AccountSnapshot) async -> AccountSnapshot?
}

/// Has limit resets the user can spend.
@MainActor
protocol ResetClaiming: UsageSource {
    /// `shownExpiries` are the resets row's own.
    func resetItems(shownExpiries: [Date]) -> [ResetItem]
    func claim(_ reset: ResetClaimRef, requestID: String) async -> ResetClaimOutcome
}

package struct ProviderUsage: Equatable, Sendable {
    package var plan: String?
    var lines: [MetricLine]
    package var notice: String?
    /// Row titles this reading renames, keyed by line label.
    var lineTitles: [String: String] = [:]
    /// Claude's last reset-grants answer.
    var resetGrants: ClaudeResetGrantStatus?
}

extension MetricLine {
    static func percent(_ label: String, _ used: Double, resetsAt: Date? = nil, periodMs: Int? = nil) -> MetricLine {
        .progress(label: label, used: used, limit: 100, format: .percent, resetsAt: resetsAt, periodDurationMs: periodMs)
    }
}

extension HTTPResponse {
    /// Nil as well for a body that says nothing, which must not replace what an earlier one said.
    var statedBody: Data? {
        isSuccess && ProviderParse.jsonObject(body)?.isEmpty == false ? body : nil
    }
}
