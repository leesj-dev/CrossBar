import Foundation

/// Moves the Claude Code and Codex copies earlier versions kept as files into the Keychain. A file is deleted
/// only after its copy has been read back from the Keychain, so any failure leaves it for the next run. It
/// can run at every launch: an older version that is still in use writes new files.
///
/// The Claude app's copies stay as files, and accounts don't have to sign in again.
public struct SignInMigration: Sendable {
    public struct Report: Equatable, Sendable {
        public var moved = 0
        /// Files left where they are, with the reason. The text names no account.
        public var kept: [String] = []
        /// Another process was changing an account, so nothing was looked at.
        public var wasBusy = false
    }

    let files: FileSignInStore
    let store: any SavedSignInStore
    let lockFile: URL
    var lockWait: Duration = .seconds(5)

    public func run() async -> Report {
        var report = Report()
        let waiting = files.files(.claudeCode).count + files.files(.codex).count
        guard waiting > 0 else { return report }
        guard let lock = try? await ChangeLock.acquire(lockFile, waiting: lockWait) else {
            report.wasBusy = true
            return report
        }
        defer { withExtendedLifetime(lock) {} }
        for app in [SeatApp.claudeCode, .codex] {
            for file in files.files(app) {
                do {
                    try move(file.copy, at: file.url, app)
                    report.moved += 1
                } catch {
                    report.kept.append("\(app.displayName): \(reason(error))")
                }
            }
        }
        return report
    }

    private func move(_ copy: SavedSignIn?, at url: URL, _ app: SeatApp) throws {
        // The identity comes from the sign-in itself, so a file that names another account is not trusted.
        guard let copy, let identity = Self.identity(of: copy.payload, app), identity == copy.identity else {
            throw SeatError("The saved copy is damaged.")
        }
        let key = app.key(identity)
        // A file from an older version can be behind what this one has saved since. Then it goes, even when
        // its parts name two accounts.
        if let saved = try store.load(app, key), saved != copy, saved.seenAt >= copy.seenAt {
            try FileManager.default.removeItem(at: url)
            return
        }
        try store.requireOneAccount(app, identity: identity, payload: copy.payload)
        try store.write(copy, app, marks: SavedMarks(session: app.session(in: copy.payload)))
        guard try store.load(app, key) == copy else { throw SeatError("The copy in the Keychain couldn't be verified.") }
        try FileManager.default.removeItem(at: url)
    }

    private static func identity(of payload: Data, _ app: SeatApp) -> String? {
        switch app {
        case .claudeCode: ClaudeCodeLogin.parts(of: payload)?.identity
        case .codex: (try? CodexAuth.parse(payload))?.identity
        case .claudeApp, .antigravity: nil
        }
    }
}
