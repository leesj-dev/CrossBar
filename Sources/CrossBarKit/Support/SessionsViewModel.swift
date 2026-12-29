import CrossBarSessions
import Foundation

/// Persisted display & grouping options for the Sessions tab.
struct SessionsViewOptions: Equatable, Sendable {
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
    var showCost: Bool = true
    var showTokens: Bool = false
    var showModel: Bool = true

    var isGrouped: Bool { groupByDevice || groupByProject || groupByProvider }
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

/// One node in the Sessions tab grouping hierarchy (`Device → Project → Provider → Time`).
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

    /// The rows on screen, its own header included: nothing inside a folded group.
    func shownCount(collapsed: Set<String>) -> Int {
        1 + (collapsed.contains(id) ? 0 : sessions.count + children.reduce(0) { $0 + $1.shownCount(collapsed: collapsed) })
    }
}

enum SessionGrouper {
    static func group(
        sessions: [SessionSummary],
        options: SessionsViewOptions,
        folderNames: [String: String]
    ) -> [SessionGroupNode] {
        var levels: [Level] = []
        if options.groupByDevice { levels.append(.device) }
        if options.groupByProject { levels.append(.project) }
        if options.groupByProvider { levels.append(.provider) }
        guard !levels.isEmpty else { return [] }
        return buildNodes(items: sessions, levels: levels, prefix: "", folderNames: folderNames)
    }

    private enum Level {
        case device
        case project
        case provider
    }

    private static func buildNodes(
        items: [SessionSummary],
        levels: [Level],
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
