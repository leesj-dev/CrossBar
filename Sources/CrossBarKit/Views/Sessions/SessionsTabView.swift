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

/// The Sessions tab: customizable grouping (by device, project and provider, in the user's order),
/// per-metric visibility (`Cost`, `Tokens`, `Model`), and session sync status.
struct SessionsTabView: View {
    @Environment(SessionListStore.self) private var sessionList: SessionListStore?
    @Environment(SessionSyncStore.self) private var sessionSync: SessionSyncStore?

    @AppStorage(SessionsViewOptions.groupByDeviceKey) private var groupByDevice = true
    @AppStorage(SessionsViewOptions.groupByProjectKey) private var groupByProject = false
    @AppStorage(SessionsViewOptions.groupByProviderKey) private var groupByProvider = false
    @AppStorage(SessionsViewOptions.groupOrderKey) private var groupOrder = SessionGroupOrder.standard
    @AppStorage(SessionsViewOptions.showCostKey) private var showCost = true
    @AppStorage(SessionsViewOptions.showTokensKey) private var showTokens = false
    @AppStorage(SessionsViewOptions.showModelKey) private var showModel = true

    @State private var collapsedGroups: Set<String> = []
    /// How many rows were shown when a page that was read moved nothing.
    @State private var stalledAt: Int?

    private var hasOtherDevices: Bool { sessionList?.hasOtherDevices ?? false }

    private var options: SessionsViewOptions {
        SessionsViewOptions(
            groupByDevice: groupByDevice && hasOtherDevices,
            groupByProject: groupByProject,
            groupByProvider: groupByProvider,
            groupOrder: groupOrder,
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
            // Only the list the grip is in moves with the drag.
            .animation(nil, value: groupOrder)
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
            CheckboxMenu(title: "Group") {
                SessionGroupList(order: $groupOrder, groupings: groupOrder.groupings.filter { $0 != .device || hasOtherDevices }) { grouping in
                    switch grouping {
                    case .device: $groupByDevice
                    case .project: $groupByProject
                    case .provider: $groupByProvider
                    }
                }
            }
            CheckboxMenu(title: "Show") {
                CheckboxMenuRow(title: "Cost", isOn: $showCost)
                CheckboxMenuRow(title: "Tokens", isOn: $showTokens)
                CheckboxMenuRow(title: "Model", isOn: $showModel)
            }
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
            let lines = SessionListLine.lines(
                of: SessionGrouper.group(sessions: sessions, options: options, folderNames: folderNames), collapsed: collapsedGroups)
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    Group {
                        switch line.content {
                        case .group(let node):
                            groupHeader(node, depth: line.depth)
                        case .session(let session):
                            row(
                                for: session,
                                folderNames: folderNames,
                                showProjectOnRow: showProjectOnRow,
                                showProviderOnRow: showProviderOnRow
                            )
                        }
                    }
                    .padding(.leading, CGFloat(line.depth) * 8)
                    .padding(.top, line.gap)
                }
                loadMoreSentinel(shown: lines.count)
                    .padding(.top, Theme.Spacing.m)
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

    private func groupHeader(_ node: SessionGroupNode, depth: Int) -> some View {
        let isCollapsed = collapsedGroups.contains(node.id)
        return Button {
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
