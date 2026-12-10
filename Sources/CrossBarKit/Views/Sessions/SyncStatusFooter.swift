import SwiftUI

/// Whether the session lists of the Claude Desktop accounts are being kept in agreement, with what to do about it.
struct SyncStatusFooter: View {
    let store: SessionSyncStore

    @Environment(\.sessionActions) private var actions
    @State private var isWorking = false

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            switch store.status {
            case .normal(let lastChange):
                line(Self.onText(lastChange: lastChange, syncing: store.syncingFolderCount)) { button("Pause") { store.isPaused = true } }
            case .paused:
                line("Session list sync is paused") { button("Resume") { store.isPaused = false } }
            case .unrecognized(let note):
                Text("Session list sync stopped: Claude's session folders are not in a shape CrossBar knows.")
                Text(note).foregroundStyle(.secondary)
            case .needsConfirmation(let count):
                Text("\(count) sessions disappeared from one account at once. Delete them everywhere, or bring them back?")
                HStack(spacing: Theme.Spacing.l) {
                    button("Delete Everywhere", disabledWhileRunning: true) {
                        guard actions.confirmDelete(count) else { return }
                        await store.runNow(heldResolution: .delete)
                    }
                    button("Bring Back", disabledWhileRunning: true) { await store.runNow(heldResolution: .restore) }
                    Spacer(minLength: 0)
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, Theme.Spacing.m)
    }

    static func onText(lastChange: Date?, syncing: Int = 0, now: Date = Date()) -> String {
        if syncing > 0 { return "Syncing sessions to \(syncing) \(syncing == 1 ? "account" : "accounts")…" }
        guard let lastChange else { return "Session list sync is on" }
        return "Session list sync is on · last change \(Formatters.ago(lastChange, now: now))"
    }

    private func line(_ text: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.m) {
            Text(text)
            Spacer(minLength: 0)
            trailing()
        }
    }

    /// The buttons wait while a pass runs, so a second press never queues another resolution.
    private func button(_ title: String, disabledWhileRunning: Bool = false, _ action: @escaping @MainActor () async -> Void) -> some View {
        Button(title) {
            isWorking = true
            Task {
                await action()
                isWorking = false
            }
        }
        .buttonStyle(.link)
        .disabled(isWorking || (disabledWhileRunning && store.isRunning))
    }
}
