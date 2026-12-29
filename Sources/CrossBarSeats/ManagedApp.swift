import AppKit
import Foundation

/// One running copy of an app.
struct AppInstance: Equatable, Sendable {
    var pid: Int32
    var bundle: URL?
}

/// A desktop app that a change has to quit and open again.
protocol ManagedApp: Sendable {
    func isInstalled() -> Bool
    func instances() async -> [AppInstance]
    /// Asks one copy to quit normally. It may refuse, for example while a dialog is showing.
    func requestQuit(_ instance: AppInstance) async
    /// Opens the app at `bundle`, or wherever it is installed when nil.
    func open(_ bundle: URL?) async throws
}

/// How long a change waits for an app. Tests use shorter times.
struct AppTiming: Sendable {
    var quit: Duration = .seconds(30)
    var confirm: Duration = .seconds(45)
    /// How long a sign-in has to stay the same before it is taken for one that has finished loading.
    var settle: Duration = .seconds(3)
    var poll: Duration = .milliseconds(250)
    /// How long the server gets to say whether a copy still works.
    var check: Duration = .seconds(5)
}

extension ManagedApp {
    /// Quits every running copy and returns them, so the same ones can be opened again. When one stays open,
    /// the change stops. During undo, leave closed copies closed.
    func quitAll(
        _ timing: AppTiming, name: String, reopenOnFailure: Bool = true, beforeQuit: () throws -> Void
    ) async throws -> [AppInstance] {
        let running = await instances()
        if !running.isEmpty { try beforeQuit() }
        for instance in running { await requestQuit(instance) }
        let deadline = ContinuousClock.now + timing.quit
        while true {
            let left = await instances()
            if left.isEmpty { return running }
            guard ContinuousClock.now < deadline else {
                if reopenOnFailure { await reopen(running.filter { !left.contains($0) }) }
                throw SeatError("\(name) couldn't quit. Close any open dialogs in it, then try again.")
            }
            try? await Task.sleep(for: timing.poll)
        }
    }

    func reopen(_ instances: [AppInstance]) async {
        for instance in instances { try? await open(instance.bundle) }
    }
}

struct RunningAppControl: ManagedApp {
    let bundleIdentifier: String
    let fallbackPath: String

    static let claude = RunningAppControl(
        bundleIdentifier: "com.anthropic.claudefordesktop", fallbackPath: "/Applications/Claude.app")
    /// Two apps have this identifier, ChatGPT.app and the older Codex.app, so the one that ran is reopened by
    /// its own path. Both read `auth.json` and write their renewed tokens back to it.
    static let codex = RunningAppControl(bundleIdentifier: "com.openai.codex", fallbackPath: "/Applications/Codex.app")
    static let antigravity = RunningAppControl(
        bundleIdentifier: "com.google.antigravity", fallbackPath: "/Applications/Antigravity.app")

    func isInstalled() -> Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil
    }

    /// Every copy of the app on this Mac, the one macOS would open first.
    func locations() -> [URL] { NSWorkspace.shared.urlsForApplications(withBundleIdentifier: bundleIdentifier) }

    func instances() async -> [AppInstance] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated }
            .map { AppInstance(pid: $0.processIdentifier, bundle: $0.bundleURL) }
    }

    func requestQuit(_ instance: AppInstance) async {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first { $0.processIdentifier == instance.pid }?.terminate()
    }

    func open(_ bundle: URL?) async throws {
        let url = bundle ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier)
            ?? URL(fileURLWithPath: fallbackPath)
        try await Self.launch(url)
    }

    @MainActor private static func launch(_ url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

/// An app that is not on this Mac, for a controller that must not touch real ones.
struct NoApp: ManagedApp {
    func isInstalled() -> Bool { false }
    func instances() async -> [AppInstance] { [] }
    func requestQuit(_ instance: AppInstance) async {}
    func open(_ bundle: URL?) async throws { throw SeatError("There is no app to open.") }
}
