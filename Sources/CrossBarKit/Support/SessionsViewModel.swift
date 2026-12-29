import CrossBarSessions
import Foundation
import SwiftUI

/// What the Sessions tab can group by.
enum SessionGrouping: String, CaseIterable, Sendable {
    case device
    case project
    case provider

    var title: String {
        switch self {
        case .device: "Device"
        case .project: "Project"
        case .provider: "Provider"
        }
    }
}

/// The groupings from the outermost to the innermost, those that are off included. Saved as their names.
struct SessionGroupOrder: RawRepresentable, Equatable, Sendable {
    static let standard = SessionGroupOrder(rawValue: "")

    private(set) var groupings: [SessionGrouping]

    /// Every grouping once, whatever was saved: a name this version doesn't know is left out, and a missing one goes last.
    init(rawValue: String) {
        var seen = Set<SessionGrouping>()
        groupings = (rawValue.split(separator: ",").compactMap { SessionGrouping(rawValue: String($0)) } + SessionGrouping.allCases)
            .filter { seen.insert($0).inserted }
    }

    var rawValue: String { groupings.map(\.rawValue).joined(separator: ",") }

    /// False when nothing moved.
    mutating func move(_ dragged: String, to target: String) -> Bool {
        guard let next = groupings.map(\.rawValue).reordered(dragged: dragged, target: target) else { return false }
        self = SessionGroupOrder(rawValue: next.joined(separator: ","))
        return true
    }
}

/// Persisted display & grouping options for the Sessions tab.
struct SessionsViewOptions: Equatable, Sendable {
    static let groupOrderKey = "sessions.groupOrder"
    static let groupByDeviceKey = "sessions.groupByDevice"
    static let groupByProjectKey = "sessions.groupByProject"
    static let groupByProviderKey = "sessions.groupByProvider"
    static let showCostKey = "sessions.showCost"
    static let showTokensKey = "sessions.showTokens"
    static let showModelKey = "sessions.showModel"

    /// Only with sessions elsewhere than on this Mac.
    var groupByDevice: Bool = false
    var groupByProject: Bool = false
    var groupByProvider: Bool = false
    var groupOrder: SessionGroupOrder = .standard
    var showCost: Bool = true
    var showTokens: Bool = false
    var showModel: Bool = true

    var isGrouped: Bool { !groupings.isEmpty }

    /// The groupings that are on, from the outermost to the innermost.
    var groupings: [SessionGrouping] {
        groupOrder.groupings.filter {
            switch $0 {
            case .device: groupByDevice
            case .project: groupByProject
            case .provider: groupByProvider
            }
        }
    }
}

/// Maps full project paths to short folder names (last path component, disambiguated with parent when needed).
enum SessionFolderNamer {
    static let noProjectLabel = "No Project"

    static func shortNames(for paths: [String?]) -> [String: String] {
        let unique = Set(paths.compactMap { $0?.trimmed }.filter { !$0.isEmpty })
        var byLast: [String: [String]] = [:]
        for path in unique {
            let last = lastComponent(of: path)
            byLast[last, default: []].append(path)
        }
        var result: [String: String] = [:]
        for (last, group) in byLast {
            if group.count == 1, let only = group.first {
                result[only] = last
            } else {
                for path in group {
                    let parent = parentComponent(of: path)
                    result[path] = parent.isEmpty ? last : "\(parent)/\(last)"
                }
            }
        }
        return result
    }

    static func lastComponent(of path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let last = url.lastPathComponent
        return last.isEmpty ? path : last
    }

    private static func parentComponent(of path: String) -> String {
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent
        return (parent == "/" || parent.isEmpty) ? "" : parent
    }
}

/// One node in the Sessions tab grouping hierarchy.
struct SessionGroupNode: Identifiable, Equatable {
    enum Kind: Equatable {
        case device(isThisMac: Bool)
        case project
        case provider(SessionTool)
    }

    let id: String
    let kind: Kind
    let title: String
    let latestActivity: Date
    let sessions: [SessionSummary]
    let children: [SessionGroupNode]

    var totalCount: Int {
        sessions.count + children.reduce(0) { $0 + $1.totalCount }
    }
}

/// One line of the grouped list. The groups are laid out flat, because a lazy stack builds each of its children whole:
/// a group with all its rows as one child would be drawn in full, and again for each frame of the panel's morph.
struct SessionListLine: Identifiable, Equatable {
    enum Content: Equatable {
        case group(SessionGroupNode)
        case session(SessionSummary)
    }

    let content: Content
    let depth: Int
    /// The space above it.
    let gap: CGFloat

    var id: String {
        switch content {
        case .group(let node): "group:\(node.id)"
        case .session(let session): "session:\(session.id)"
        }
    }

    /// The lines on screen: nothing inside a folded group.
    static func lines(of nodes: [SessionGroupNode], collapsed: Set<String>) -> [SessionListLine] {
        var lines: [SessionListLine] = []
        func add(_ nodes: [SessionGroupNode], depth: Int, first: CGFloat, spacing: CGFloat) {
            for (index, node) in nodes.enumerated() {
                lines.append(SessionListLine(content: .group(node), depth: depth, gap: index == 0 ? first : spacing))
                guard !collapsed.contains(node.id) else { continue }
                add(node.children, depth: depth + 1, first: 2, spacing: depth == 0 ? Theme.Spacing.m : 6)
                for (index, session) in node.sessions.enumerated() {
                    lines.append(SessionListLine(content: .session(session), depth: depth + 1, gap: index == 0 ? 2 : 6))
                }
            }
        }
        add(nodes, depth: 0, first: 0, spacing: Theme.Spacing.m)
        return lines
    }
}

enum SessionGrouper {
    static func group(
        sessions: [SessionSummary],
        options: SessionsViewOptions,
        folderNames: [String: String]
    ) -> [SessionGroupNode] {
        buildNodes(items: sessions, levels: options.groupings, prefix: "", folderNames: folderNames)
    }

    private static func buildNodes(
        items: [SessionSummary],
        levels: [SessionGrouping],
        prefix: String,
        folderNames: [String: String]
    ) -> [SessionGroupNode] {
        guard let level = levels.first else { return [] }
        let rest = Array(levels.dropFirst())

        var buckets: [String: (kind: SessionGroupNode.Kind, title: String, items: [SessionSummary])] = [:]
        for item in items {
            let (key, kind, title): (String, SessionGroupNode.Kind, String)
            switch level {
            case .device:
                key = "dev:\(item.device?.id ?? "")"
                kind = .device(isThisMac: item.device == nil)
                title = item.device?.name ?? "This Mac"
            case .project:
                if let path = item.projectPath, !path.isEmpty {
                    let label = folderNames[path] ?? SessionFolderNamer.lastComponent(of: path)
                    key = "proj:\(label.lowercased())"
                    kind = .project
                    title = label
                } else {
                    key = "proj:__none__"
                    kind = .project
                    title = SessionFolderNamer.noProjectLabel
                }
            case .provider:
                key = "prov:\(item.tool.rawValue)"
                kind = .provider(item.tool)
                title = item.tool.label
            }
            if var existing = buckets[key] {
                existing.items.append(item)
                buckets[key] = existing
            } else {
                buckets[key] = (kind, title, [item])
            }
        }

        let nodes = buckets.map { key, bucket -> SessionGroupNode in
            let nodeID = prefix.isEmpty ? key : "\(prefix)/\(key)"
            let sortedItems = bucket.items.sorted {
                $0.lastActivity != $1.lastActivity ? $0.lastActivity > $1.lastActivity : $0.id < $1.id
            }
            let latest = sortedItems.first?.lastActivity ?? .distantPast
            if rest.isEmpty {
                return SessionGroupNode(id: nodeID, kind: bucket.kind, title: bucket.title,
                                        latestActivity: latest, sessions: sortedItems, children: [])
            } else {
                let children = buildNodes(items: sortedItems, levels: rest, prefix: nodeID, folderNames: folderNames)
                return SessionGroupNode(id: nodeID, kind: bucket.kind, title: bucket.title,
                                        latestActivity: latest, sessions: [], children: children)
            }
        }

        return nodes.sorted { lhs, rhs in
            if case .device(let isLeft) = lhs.kind, case .device(let isRight) = rhs.kind, isLeft != isRight { return isLeft }
            if lhs.latestActivity != rhs.latestActivity {
                return lhs.latestActivity > rhs.latestActivity
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }
}
