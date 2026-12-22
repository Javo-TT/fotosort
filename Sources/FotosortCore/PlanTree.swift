import Foundation

/// The four categories the plan-review screen's design calls out as needing
/// a reviewer's attention before Apply: unknown camera, mtime-derived date,
/// duplicates, and suffixed collisions. Backed directly by fields already on
/// `PlannedMove` — nothing here is inferred or guessed.
public enum PlanWarningCategory: String, CaseIterable, Sendable, Identifiable, Equatable {
    case unreadable
    case unknownCamera
    case mtimeDate
    case duplicate
    case suffixed

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .unreadable: return "Can't be opened"
        case .unknownCamera: return "No camera info"
        case .mtimeDate: return "Date guessed from file"
        case .duplicate: return "Duplicates"
        case .suffixed: return "Renamed to avoid a clash"
        }
    }
}

extension PlannedMove {
    /// Which warning categories this move falls into. A move can match more
    /// than one (e.g. a duplicate with an mtime-derived date).
    public var warningCategories: Set<PlanWarningCategory> {
        var categories: Set<PlanWarningCategory> = []
        if unreadable { categories.insert(.unreadable) }
        if dateSource == .modificationTime { categories.insert(.mtimeDate) }
        if resolution == .duplicate { categories.insert(.duplicate) }
        if resolution == .suffixed { categories.insert(.suffixed) }
        // Flat layouts have no camera folder, so the planner's own camera
        // token decides; the folder name covers moves made without one.
        if camera == "unknown" || to.deletingLastPathComponent().lastPathComponent == "unknown" {
            categories.insert(.unknownCamera)
        }
        return categories
    }

    public var hasWarning: Bool { !warningCategories.isEmpty }

    /// A `._` AppleDouble companion: Finder metadata, not a photo.
    public var isAppleDouble: Bool { from.lastPathComponent.hasPrefix("._") }
}

extension Array where Element == PlannedMove {
    /// Per-category counts for the review filters, `._` companions excluded.
    public func warningCounts() -> [PlanWarningCategory: Int] {
        var counts: [PlanWarningCategory: Int] = [:]
        for move in self where !move.isAppleDouble {
            for category in move.warningCategories { counts[category, default: 0] += 1 }
        }
        return counts
    }
}

extension PlanNode {
    /// The folder a reviewer should see first: the one holding the most
    /// moves that need review, else the first folder with files in it.
    public static func firstToReview(in nodes: [PlanNode]) -> PlanNode? {
        func leaves(_ nodes: [PlanNode]) -> [PlanNode] {
            nodes.flatMap { node in (node.moves.isEmpty ? [] : [node]) + leaves(node.children) }
        }
        let all = leaves(nodes)
        return all.max { $0.warningCount < $1.warningCount }.flatMap { $0.warningCount > 0 ? $0 : nil }
            ?? all.first
    }
}

/// One folder (or leaf-with-files) in the plan-review tree. `fileCount` and
/// `hasWarning` are computed eagerly at build time and stored, not
/// recomputed on each access — a folder can hold tens of thousands of moves,
/// and the tree view reads both once per row on every layout pass, so they
/// must be O(1).
public struct PlanNode: Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var children: [PlanNode]
    public var moves: [PlannedMove]
    public var fileCount: Int
    /// True if this node's own moves, or any descendant's, match one of the
    /// four warning categories. Rolled up so a collapsed ancestor (e.g. a
    /// year folder) still signals that something inside it needs review —
    /// see PlanReviewView's row rendering.
    public var hasWarning: Bool
    public var warningCount: Int

    public init(id: String, name: String, children: [PlanNode], moves: [PlannedMove]) {
        self.id = id
        self.name = name
        self.children = children
        self.moves = moves
        // A node can hold both direct moves and children at once (reachable
        // under `_duplicates/`, which mirrors arbitrary source layout, so a
        // duplicate folder can itself contain both loose files and
        // subfolders). Both must count — previously this used
        // `children.isEmpty ? moves.count : children.reduce(...)`, which
        // silently dropped a node's own direct moves whenever it also had
        // children.
        self.fileCount = moves.count + children.reduce(0) { $0 + $1.fileCount }
        self.hasWarning = moves.contains { $0.hasWarning } || children.contains { $0.hasWarning }
        self.warningCount = moves.reduce(0) { $0 + ($1.hasWarning && !$1.isAppleDouble ? 1 : 0) }
            + children.reduce(0) { $0 + $1.warningCount }
    }
}

extension PlanNode {
    /// A filtered copy of this subtree containing only moves that match at
    /// least one of `categories`, and only descendant folders that contain
    /// at least one such move. `nil` when nothing in this subtree matches.
    /// `fileCount` on the result reflects the filtered count, computed fresh
    /// by `init`, never the original unfiltered count.
    public func filtered(to categories: Set<PlanWarningCategory>) -> PlanNode? {
        guard !categories.isEmpty else { return self }
        let matchingMoves = moves.filter { !$0.warningCategories.isDisjoint(with: categories) }
        let filteredChildren = children.compactMap { $0.filtered(to: categories) }
        guard !matchingMoves.isEmpty || !filteredChildren.isEmpty else { return nil }
        return PlanNode(id: id, name: name, children: filteredChildren, moves: matchingMoves)
    }
}

extension Array where Element == PlanNode {
    /// Filters a forest of top-level nodes the same way `PlanNode.filtered`
    /// filters one subtree. Passing an empty category set returns `self`
    /// unchanged (no filter active).
    public func filtered(to categories: Set<PlanWarningCategory>) -> [PlanNode] {
        guard !categories.isEmpty else { return self }
        return compactMap { $0.filtered(to: categories) }
    }
}

public final class FilteredTreeCache: @unchecked Sendable {
    private let lock = NSLock()
    private var lastGeneration: Int?
    private var lastFilters: Set<PlanWarningCategory>?
    private var lastResult: [PlanNode] = []

    public init() {}

    /// Returns the filtered tree for `tree`/`filters`, recomputing via
    /// `compute` only when `generation` or `filters` differ from the
    /// previous call. `compute` defaults to `Array.filtered(to:)` but is
    /// injectable so tests can count real invocations instead of timing
    /// them.
    public func value(
        tree: [PlanNode],
        generation: Int,
        filters: Set<PlanWarningCategory>,
        compute: ([PlanNode], Set<PlanWarningCategory>) -> [PlanNode] = { $0.filtered(to: $1) }
    ) -> [PlanNode] {
        lock.lock()
        if lastGeneration == generation, lastFilters == filters {
            let cached = lastResult
            lock.unlock()
            return cached
        }
        lock.unlock()

        let result = compute(tree, filters)

        lock.lock()
        lastGeneration = generation
        lastFilters = filters
        lastResult = result
        lock.unlock()
        return result
    }
}

public enum PlanTree {
    /// Months in calendar order, then everything else by name.
    private static func inReadingOrder(_ a: PlanNode, _ b: PlanNode) -> Bool {
        let month = { (node: PlanNode) in MonthNames.english.firstIndex(of: node.name) ?? MonthNames.english.count }
        return (month(a), a.name) < (month(b), b.name)
    }

    public static func build(from moves: [PlannedMove], libraryRoot: URL) -> [PlanNode] {
        let rootPath = libraryRoot.path.hasSuffix("/") ? libraryRoot.path : libraryRoot.path + "/"

        // Pass 1: bucket every move by its full path-component chain,
        // relative to the library root. One dictionary insert per move.
        var byPath: [[String]: [PlannedMove]] = [:]
        for move in moves {
            let folder = move.to.deletingLastPathComponent().path
            let relative = folder.hasPrefix(rootPath) ? String(folder.dropFirst(rootPath.count)) : folder
            let parts = relative.split(separator: "/").map(String.init)
            guard !parts.isEmpty else { continue }
            byPath[parts, default: []].append(move)
        }

        // Pass 2: build every node bottom-up from its own path-component
        // chain, keyed by the chain itself, then fold each level's children
        // into its parent by dictionary lookup — no re-walking the moves.
        var nodesByPath: [[String]: PlanNode] = [:]
        for (parts, folderMoves) in byPath {
            nodesByPath[parts] = PlanNode(id: parts.joined(separator: "/"), name: parts[parts.count - 1],
                                           children: [], moves: folderMoves)
        }

        let maxDepth = byPath.keys.map(\.count).max() ?? 0
        for depth in stride(from: maxDepth, through: 1, by: -1) {
            var childrenByParent: [[String]: [PlanNode]] = [:]
            for (parts, node) in nodesByPath where parts.count == depth {
                if parts.count == 1 {
                    // Top-level node; nothing to attach it to.
                    continue
                }
                let parentParts = Array(parts.dropLast())
                childrenByParent[parentParts, default: []].append(node)
            }
            for (parentParts, kids) in childrenByParent {
                let sortedKids = kids.sorted(by: inReadingOrder)
                if let existing = nodesByPath[parentParts] {
                    nodesByPath[parentParts] = PlanNode(id: existing.id, name: existing.name,
                                                         children: sortedKids, moves: existing.moves)
                } else {
                    // Intermediate folder with no moves directly in it (e.g.
                    // "2025" holding only month subfolders).
                    let name = parentParts.last ?? ""
                    nodesByPath[parentParts] = PlanNode(id: parentParts.joined(separator: "/"), name: name,
                                                         children: sortedKids, moves: [])
                }
            }
        }

        return nodesByPath
            .filter { $0.key.count == 1 }
            .values
            .sorted { $0.name < $1.name }
    }
}
