import Observation
import ServiceManagement

@MainActor
@Observable
final class LaunchAtLoginSetting {
    static let failureMessage = "macOS wouldn't update Launch at Login. Check System Settings → Login Items."

    private(set) var isEnabled: Bool
    private(set) var errorMessage: String?

    @ObservationIgnored private let currentStatus: () -> Bool
    @ObservationIgnored private let setSystemEnabled: (Bool) throws -> Void
    @ObservationIgnored private let backgroundStatus: (@Sendable () -> Bool)?
    @ObservationIgnored private let backgroundSetEnabled: (@Sendable (Bool) throws -> Void)?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?

    /// System-backed instance that avoids synchronous `SMAppService` XPC on the main thread during init.
    init(initialStatus: Bool = false) {
        self.currentStatus = { SMAppService.mainApp.status == .enabled }
        self.setSystemEnabled = Self.systemSetEnabled
        self.backgroundStatus = { SMAppService.mainApp.status == .enabled }
        self.backgroundSetEnabled = Self.systemSetEnabled
        self.isEnabled = initialStatus
    }

    init(
        currentStatus: @escaping () -> Bool,
        setEnabled: @escaping (Bool) throws -> Void
    ) {
        self.currentStatus = currentStatus
        self.setSystemEnabled = setEnabled
        self.backgroundStatus = nil
        self.backgroundSetEnabled = nil
        self.isEnabled = currentStatus()
    }

    init(
        initialStatus: Bool,
        backgroundStatus: @escaping @Sendable () -> Bool,
        backgroundSetEnabled: @escaping @Sendable (Bool) throws -> Void
    ) {
        self.currentStatus = backgroundStatus
        self.setSystemEnabled = backgroundSetEnabled
        self.backgroundStatus = backgroundStatus
        self.backgroundSetEnabled = backgroundSetEnabled
        self.isEnabled = initialStatus
    }

    deinit {
        activeTask?.cancel()
    }

    func refreshStatus() {
        applyRefreshedStatus(currentStatus())
    }

    /// Queries `SMAppService.mainApp.status` off the main thread so opening Settings never stalls
    /// on `backgroundtaskmanagementd` XPC (which can block for 500ms+ per call).
    func refreshStatusInBackground() {
        guard let backgroundStatus else {
            refreshStatus()
            return
        }
        generation += 1
        let expected = generation
        activeTask?.cancel()
        activeTask = Task { [weak self] in
            let enabled = await Task.detached(priority: .userInitiated) {
                backgroundStatus()
            }.value
            guard !Task.isCancelled, let self, self.generation == expected else { return }
            self.applyRefreshedStatus(enabled)
        }
    }

    func update(to enabled: Bool) {
        guard enabled != isEnabled else { return }
        generation += 1
        let expected = generation
        activeTask?.cancel()

        guard let backgroundSetEnabled, let backgroundStatus else {
            do {
                try setSystemEnabled(enabled)
                isEnabled = currentStatus()
                errorMessage = nil
            } catch {
                AppLog.error(
                    .config,
                    "Launch at Login \(enabled ? "register" : "unregister") failed: \(error.localizedDescription)"
                )
                isEnabled = currentStatus()
                errorMessage = Self.failureMessage
            }
            return
        }

        isEnabled = enabled
        errorMessage = nil
        activeTask = Task { [weak self] in
            let outcome: (enabled: Bool, failed: String?) = await Task.detached(priority: .userInitiated) {
                do {
                    try backgroundSetEnabled(enabled)
                    return (backgroundStatus(), nil)
                } catch {
                    return (backgroundStatus(), error.localizedDescription)
                }
            }.value
            guard !Task.isCancelled, let self, self.generation == expected else { return }
            if let failure = outcome.failed {
                AppLog.error(
                    .config,
                    "Launch at Login \(enabled ? "register" : "unregister") failed: \(failure)"
                )
                self.isEnabled = outcome.enabled
                self.errorMessage = Self.failureMessage
            } else {
                self.isEnabled = outcome.enabled
                self.errorMessage = nil
            }
        }
    }

    private func applyRefreshedStatus(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        errorMessage = nil
    }

    private nonisolated static func systemSetEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
