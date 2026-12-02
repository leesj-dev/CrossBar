import CrossBarSessions
import SwiftUI

/// One session row. Clicking it does nothing; its context menu copies the resume command or shows the project.
struct SessionRow: View {
    let session: SessionSummary
    var folderName: String? = nil
    var options: SessionsViewOptions = SessionsViewOptions()
    var showProject: Bool = true
    var showProviderIcon: Bool = true

    @Environment(\.sessionActions) private var actions
    @Environment(UsageHistoryStore.self) private var history: UsageHistoryStore?

    /// `home` becomes `~` only as a whole path component, so `/Users/a` does not shorten `/Users/ab`.
    static func displayPath(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> String {
        if path == home { return "~" }
        let prefix = home.hasSuffix("/") ? home : home + "/"
        return path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
    }

    static func canShowInFinder(_ session: SessionSummary) -> Bool {
        session.projectPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    static func copyResumeCommand(_ session: SessionSummary, using actions: SessionsTabActions) {
        actions.copy(session.resumeCommand)
    }

    static func showInFinder(_ session: SessionSummary, using actions: SessionsTabActions) {
        guard canShowInFinder(session), let path = session.projectPath else { return }
        actions.showInFinder(URL(fileURLWithPath: path, isDirectory: true))
    }

    private var usage: SessionUsageSummary? {
        history?.sessionUsage(for: session)
    }

    private func hasMetadataRow(usage: SessionUsageSummary?) -> Bool {
        if showProject, let folderName, !folderName.isEmpty { return true }
        if options.showCost, usage?.costText != nil { return true }
        if options.showTokens, usage != nil { return true }
        if options.showModel, usage?.modelText != nil { return true }
        return false
    }

    var body: some View {
        let usage = self.usage
        return HStack(alignment: .top, spacing: 6) {
            Circle()
                .fill(Theme.positive)
                .frame(width: 6, height: 6)
                .opacity(session.isRunning ? 1 : 0)
                .padding(.top, 5)
                .accessibilityLabel(session.isRunning ? "Running" : "")
                .accessibilityHidden(!session.isRunning)

            if showProviderIcon {
                ProviderIcon(id: session.tool.iconID, side: 14, inset: 0.04)
                    .padding(.top, 1)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.m) {
                    Text(session.title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: Theme.Spacing.s)
                    Text(Formatters.ago(session.lastActivity))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)

                if hasMetadataRow(usage: usage) {
                    metadataRow(usage: usage)
                }
            }
        }
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .contextMenu {
            Button("Copy Resume Command") { Self.copyResumeCommand(session, using: actions) }
            if session.projectPath != nil {
                Button("Show Project in Finder") { Self.showInFinder(session, using: actions) }
            }
        }
    }

    private func metadataRow(usage: SessionUsageSummary?) -> some View {
        HStack(spacing: 8) {
            if showProject, let folderName, !folderName.isEmpty {
                metaTag(icon: "folder", text: folderName)
            }
            if options.showCost, let costText = usage?.costText {
                metaTag(icon: "dollarsign.circle", text: costText, monospaced: true)
                    .fixedSize()
            }
            if options.showTokens, let usage {
                metaTag(icon: "square.stack.3d.up", text: usage.tokensText, monospaced: true)
                    .fixedSize()
            }
            if options.showModel, let modelText = usage?.modelText {
                metaTag(icon: "cpu", text: modelText)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private func metaTag(icon: String, text: String, monospaced: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            if monospaced {
                Text(text).monospacedDigit()
            } else {
                Text(text).truncationMode(.tail)
            }
        }
    }
}
