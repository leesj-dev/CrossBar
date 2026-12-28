import SwiftUI

/// What there is to say about keeping the session lists of the Claude Desktop accounts in agreement: nothing
/// while they are.
struct SyncStatusFooter: View {
    let store: SessionSyncStore

    @Environment(\.sessionActions) private var actions
    @State private var isWorking = false

    var body: some View {
        if store.status != .normal || store.syncingFolderCount > 0 { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            switch store.status {
            case .normal:
                Text(Self.syncingText(accounts: store.syncingFolderCount))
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

    static func syncingText(accounts: Int) -> String {
        "Syncing sessions to \(accounts) \(accounts == 1 ? "account" : "accounts")…"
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
