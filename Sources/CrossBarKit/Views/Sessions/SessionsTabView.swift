import AppKit
import CrossBarAccounts
import CrossBarSessions
import SwiftUI

/// What the Sessions tab does outside the app. They sit behind closures so tests never touch the pasteboard,
/// Finder or a modal alert.
struct SessionsTabActions {
    var copy: @MainActor (_ text: String) -> Void
    var showInFinder: @MainActor (_ folder: URL) -> Void
    /// `true` when the user chose Delete.
    var confirmDelete: @MainActor (_ count: Int) -> Bool

    static func deleteMessage(count: Int) -> String {
        "Delete \(count) sessions from every account? They are moved to CrossBar's session-sync/trash folder, not erased."
    }

    static let system = SessionsTabActions(
        copy: Pasteboard.copy,
        showInFinder: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
        confirmDelete: { count in
            let alert = NSAlert()
            alert.messageText = deleteMessage(count: count)
            alert.addButton(withTitle: "Delete")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertFirstButtonReturn
        })
}

extension EnvironmentValues {
    @Entry var sessionActions = SessionsTabActions.system
}

/// The Sessions tab: customizable grouping (`Device → Project → Provider → Time`),
/// per-metric visibility (`Cost`, `Tokens`, `Model`), and session sync status.
struct SessionsTabView: View {
    @Environment(SessionListStore.self) private var sessionList: SessionListStore?
    @Environment(SessionSyncStore.self) private var sessionSync: SessionSyncStore?

    @AppStorage(SessionsViewOptions.groupByDeviceKey) private var groupByDevice = true
    @AppStorage(SessionsViewOptions.groupByProjectKey) private var groupByProject = false
    @AppStorage(SessionsViewOptions.groupByProviderKey) private var groupByProvider = false
    @AppStorage(SessionsViewOptions.showCostKey) private var showCost = true
    @AppStorage(SessionsViewOptions.showTokensKey) private var showTokens = false
    @AppStorage(SessionsViewOptions.showModelKey) private var showModel = true

    @State private var collapsedGroups: Set<String> = []
    /// How many rows were shown when a page that was read moved nothing.
    @State private var stalledAt: Int?

    private var hasOtherMacs: Bool { sessionList?.hasOtherMacs ?? false }

    private var options: SessionsViewOptions {
        SessionsViewOptions(
            groupByDevice: groupByDevice && hasOtherMacs,
            groupByProject: groupByProject,
            groupByProvider: groupByProvider,
            showCost: showCost,
            showTokens: showTokens,
            showModel: showModel
        )
    }

    var body: some View {
        let sessions = sessionList?.sessions ?? []
        let folderNames = SessionFolderNamer.shortNames(for: sessions.map(\.projectPath))
        let showProjectOnRow = !options.groupByProject
        let showProviderOnRow = !options.groupByProvider

        VStack(alignment: .leading, spacing: Theme.Spacing.m) {
            controlsBar
            contentView(
                sessions: sessions,
                folderNames: folderNames,
                showProjectOnRow: showProjectOnRow,
                showProviderOnRow: showProviderOnRow
            )
            if let sessionSync {
                SyncStatusFooter(store: sessionSync)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task { await sessionList?.reloadIfStale() }
    }

    // MARK: - Top controls bar

    private var controlsBar: some View {
        HStack(spacing: Theme.Spacing.m) {
            Spacer(minLength: Theme.Spacing.s)
            Menu {
                if hasOtherMacs { Toggle("Device", isOn: $groupByDevice) }
                Toggle("Project", isOn: $groupByProject)
                Toggle("Provider", isOn: $groupByProvider)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease")
                    Text("Group")
                        .font(.system(size: 11))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()

            Menu {
                Toggle("Cost", isOn: $showCost)
                Toggle("Tokens", isOn: $showTokens)
                Toggle("Model", isOn: $showModel)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "eye")
                    Text("Show")
                        .font(.system(size: 11))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .fixedSize()
        }
    }

    // MARK: - Content

    @ViewBuilder
    private func contentView(
        sessions: [SessionSummary],
        folderNames: [String: String],
        showProjectOnRow: Bool,
        showProviderOnRow: Bool
    ) -> some View {
        if sessions.isEmpty {
            emptyState
        } else if options.isGrouped {
            let nodes = SessionGrouper.group(sessions: sessions, options: options, folderNames: folderNames)
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.m) {
                ForEach(nodes) { node in
                    groupSection(
                        node,
                        depth: 0,
                        folderNames: folderNames,
                        showProjectOnRow: showProjectOnRow,
                        showProviderOnRow: showProviderOnRow
                    )
                }
                loadMoreSentinel(shown: nodes.reduce(0) { $0 + $1.shownCount(collapsed: collapsedGroups) })
            }
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(sessions) { session in
                    row(
                        for: session,
                        folderNames: folderNames,
                        showProjectOnRow: showProjectOnRow,
                        showProviderOnRow: showProviderOnRow
                    )
                }
                loadMoreSentinel(shown: sessions.count)
            }
        }
    }

    /// Loads the next older page once it scrolls into view. While it stays in view it asks again only when the rows
    /// shown change: a page that lands in folded groups moves nothing, and would otherwise be followed by all the rest.
    /// A button then asks for the next one.
    @ViewBuilder
    private func loadMoreSentinel(shown: Int) -> some View {
        if let sessionList, sessionList.hasMore {
            let isLoading = sessionList.isLoadingMore
            HStack(spacing: Theme.Spacing.s) {
                Spacer(minLength: 0)
                if isLoading {
                    MotionAwareProgressView()
                    Text("Loading older sessions…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if stalledAt == shown {
                    Button { Task { await sessionList.loadMore() } } label: {
                        Text("Show Older Sessions")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Color.clear.frame(height: 1)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, isLoading || stalledAt == shown ? Theme.Spacing.s : 2)
            .task(id: shown) {
                await sessionList.loadMore()
                if !Task.isCancelled { stalledAt = shown }
            }
        }
    }

    private func groupSection(
        _ node: SessionGroupNode,
        depth: Int,
        folderNames: [String: String],
        showProjectOnRow: Bool,
        showProviderOnRow: Bool
    ) -> AnyView {
        let isCollapsed = collapsedGroups.contains(node.id)
        return AnyView(
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    withAnimation(Motion.spring) {
                        if isCollapsed {
                            collapsedGroups.remove(node.id)
                        } else {
                            collapsedGroups.insert(node.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 8)
                        groupIcon(for: node.kind)
                        Text(node.title)
                            .font(.system(size: depth == 0 ? 11.5 : 11, weight: .semibold))
                            .foregroundStyle(depth == 0 ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text("\(node.totalCount)")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if !isCollapsed {
                    VStack(alignment: .leading, spacing: depth == 0 && !node.children.isEmpty ? Theme.Spacing.m : 6) {
                        ForEach(node.children) { child in
                            groupSection(
                                child,
                                depth: depth + 1,
                                folderNames: folderNames,
                                showProjectOnRow: showProjectOnRow,
                                showProviderOnRow: showProviderOnRow
                            )
                        }
                        ForEach(node.sessions) { session in
                            row(
                                for: session,
                                folderNames: folderNames,
                                showProjectOnRow: showProjectOnRow,
                                showProviderOnRow: showProviderOnRow
                            )
                        }
                    }
                    .padding(.leading, 8)
                }
            }
        )
    }

    @ViewBuilder
    private func groupIcon(for kind: SessionGroupNode.Kind) -> some View {
        switch kind {
        case .device:
            Image(systemName: "laptopcomputer")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        case .project:
            Image(systemName: "folder")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        case .provider(let tool):
            ProviderIcon(id: tool.harness.rawValue, side: 12, inset: 0.04)
                .accessibilityHidden(true)
        }
    }

    private func row(
        for session: SessionSummary,
        folderNames: [String: String],
        showProjectOnRow: Bool,
        showProviderOnRow: Bool
    ) -> some View {
        let shortFolder = session.projectPath.map { folderNames[$0] ?? SessionFolderNamer.lastComponent(of: $0) }
        return SessionRow(
            session: session,
            folderName: shortFolder,
            options: options,
            showProject: showProjectOnRow,
            showProviderIcon: showProviderOnRow
        )
    }

    private var emptyState: some View {
        Text(sessionList?.hasLoaded == false ? "Reading sessions…" : "No sessions on this Mac yet.")
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 22)
    }
}
