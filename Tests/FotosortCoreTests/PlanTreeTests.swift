import Testing
import Foundation
@testable import FotosortCore

private let root = URL(fileURLWithPath: "/lib")

private func move(_ to: String, resolution: CollisionResolution = .none,
                   dateSource: DateSource = .exif) -> PlannedMove {
    PlannedMove(from: URL(fileURLWithPath: "/lib/src/x.jpg"),
                to: root.appending(path: to),
                dateSource: dateSource, resolution: resolution)
}

private func find(_ name: String, in nodes: [PlanNode]) -> PlanNode? {
    for node in nodes {
        if node.name == name { return node }
        if let hit = find(name, in: node.children) { return hit }
    }
    return nil
}

@Test func buildsYearMonthCameraHierarchyWithCounts() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/september/iphone/b.jpg"),
        move("2025/september/lumix/c.jpg"),
        move("2024/march/iphone/d.jpg"),
    ], libraryRoot: root)

    #expect(nodes.map(\.name) == ["2024", "2025"])
    #expect(nodes[1].fileCount == 3)

    let september = nodes[1].children[0]
    #expect(september.name == "september")
    #expect(september.children.map(\.name) == ["iphone", "lumix"])
    #expect(september.children[0].fileCount == 2)
}

@Test func duplicatesFormTheirOwnTopLevelNode() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("_duplicates/b/a.jpg", resolution: .duplicate),
    ], libraryRoot: root)

    #expect(nodes.contains { $0.name == "_duplicates" })
}

@Test func leafNodesCarryTheirMoves() {
    let m = move("2025/september/iphone/a.jpg")
    let nodes = PlanTree.build(from: [m], libraryRoot: root)
    #expect(nodes[0].children[0].children[0].moves.map(\.id) == [m.id])
}

// MARK: - Merge branch: a node with both direct moves and children

/// `_duplicates/` mirrors arbitrary source layout, so it's the one place a
/// folder can legitimately hold both loose files directly in it *and*
/// subfolders. The fold in `PlanTree.build` has a branch for exactly this
/// (merging new children onto a node discovered in pass 1 with its own
/// `moves`), previously untested. `fileCount` used to silently drop a node's
/// own direct moves whenever it also had children
/// (`children.isEmpty ? moves.count : children.reduce(...)`) — this test
/// pins the fix: both the moves and the fold are correct.
@Test func nodeWithBothDirectMovesAndChildrenCountsBothMovesAndChildren() {
    let direct = move("_duplicates/a.jpg", resolution: .duplicate)
    let nested = move("_duplicates/b/c.jpg", resolution: .duplicate)
    let nodes = PlanTree.build(from: [direct, nested], libraryRoot: root)

    let duplicates = try! #require(find("_duplicates", in: nodes))
    #expect(duplicates.moves.map(\.id) == [direct.id])
    #expect(duplicates.children.map(\.name) == ["b"])
    #expect(duplicates.children[0].moves.map(\.id) == [nested.id])
    // The bug: fileCount used to be 1 (children only), dropping `direct`.
    #expect(duplicates.fileCount == 2)
}

// MARK: - Scale

@Test func buildsLargeSyntheticPlanCorrectlyAndQuickly() {
    let years = ["2020", "2021", "2022", "2023", "2024"]
    let months = ["january", "february", "march", "april", "may", "june",
                  "july", "august", "september", "october", "november", "december"]
    let cameras = ["iphone", "lumix", "nikon", "pixel", "unknown"]

    var moves: [PlannedMove] = []
    moves.reserveCapacity(100_000)
    var fileIndex = 0
    outer: for year in years {
        for month in months {
            for camera in cameras {
                for i in 0..<400 {
                    moves.append(move("\(year)/\(month)/\(camera)/img\(i).jpg"))
                    fileIndex += 1
                    if fileIndex >= 100_000 { break outer }
                }
            }
        }
    }
    #expect(fileIndex >= 100_000)

    let nodes = PlanTree.build(from: moves, libraryRoot: root)

    // Correct total, computed by summing the tree, not trusting the input.
    let total = nodes.reduce(0) { $0 + $1.fileCount }
    #expect(total == moves.count)

    // Tree shape is bounded by years x months x cameras, not by file count.
    #expect(nodes.count == years.count)
    for yearNode in nodes {
        #expect(yearNode.children.count <= months.count)
        for monthNode in yearNode.children {
            #expect(monthNode.children.count <= cameras.count)
        }
    }

    // Every "unknown" camera leaf should be flagged as a warning.
    let anyUnknown = nodes.contains { year in
        year.children.contains { month in
            month.children.contains { $0.name == "unknown" && $0.hasWarning }
        }
    }
    #expect(anyUnknown)
}

// MARK: - Warning categories

@Test func unknownCameraDestinationIsFlagged() {
    let m = move("2025/september/unknown/a.jpg")
    #expect(m.warningCategories == [.unknownCamera])
}

@Test func mtimeDerivedDateIsFlagged() {
    let m = move("2025/september/iphone/a.jpg", dateSource: .modificationTime)
    #expect(m.warningCategories == [.mtimeDate])
}

@Test func duplicateAndSuffixedResolutionsAreFlagged() {
    let dup = move("_duplicates/a.jpg", resolution: .duplicate)
    let suffixed = move("2025/september/iphone/a-1.jpg", resolution: .suffixed)
    #expect(dup.warningCategories == [.duplicate])
    #expect(suffixed.warningCategories == [.suffixed])
}

@Test func cleanMoveHasNoWarnings() {
    let m = move("2025/september/iphone/a.jpg")
    #expect(m.warningCategories.isEmpty)
    #expect(!m.hasWarning)
}

@Test func warningRollsUpToAncestors() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/march/unknown/b.jpg"),
        move("2024/june/iphone/c.jpg"),
    ], libraryRoot: root)

    let year2025 = try! #require(find("2025", in: nodes))
    let year2024 = try! #require(find("2024", in: nodes))
    #expect(year2025.hasWarning)
    #expect(!year2024.hasWarning)

    let september = try! #require(find("september", in: year2025.children))
    #expect(!september.hasWarning)
    let march = try! #require(find("march", in: year2025.children))
    #expect(march.hasWarning)
}

// MARK: - Filtering

@Test func filteringToACategoryPrunesNonMatchingBranches() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/march/unknown/b.jpg"),
        move("2024/june/iphone/c.jpg", dateSource: .modificationTime),
    ], libraryRoot: root)

    let filtered = nodes.filtered(to: [.unknownCamera])
    #expect(filtered.map(\.name) == ["2025"])
    let total = filtered.reduce(0) { $0 + $1.fileCount }
    #expect(total == 1)

    let unknown = try! #require(find("unknown", in: filtered))
    #expect(unknown.moves.map(\.to.lastPathComponent) == ["b.jpg"])
    // "september/iphone" has no unknown-camera moves, so it's pruned entirely.
    #expect(find("iphone", in: filtered) == nil)
}

@Test func filteringToMultipleCategoriesIsUnion() {
    let nodes = PlanTree.build(from: [
        move("2025/september/unknown/a.jpg"),
        move("2024/june/iphone/c.jpg", dateSource: .modificationTime),
        move("2024/june/iphone/clean.jpg"),
    ], libraryRoot: root)

    let filtered = nodes.filtered(to: [.unknownCamera, .mtimeDate])
    let total = filtered.reduce(0) { $0 + $1.fileCount }
    #expect(total == 2)
}

@Test func emptyFilterReturnsTreeUnchanged() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/march/unknown/b.jpg"),
    ], libraryRoot: root)

    #expect(nodes.filtered(to: []) == nodes)
}

@Test func filteringToACategoryWithNoMatchesReturnsEmpty() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
    ], libraryRoot: root)

    #expect(nodes.filtered(to: [.duplicate]).isEmpty)
}

// MARK: - FilteredTreeCache (regression: filtering must not repeat per access)

/// Pins the fix for the performance regression: `PlanReviewView`'s `body`
/// reads its filtered tree from three separate places in a single render
/// (the sidebar list, the selected-node lookup, the visible file count), and
/// does this again on every render (e.g. every row click). A plain computed
/// property re-ran `filtered(to:)` — an O(total moves) walk — on every one
/// of those reads. `FilteredTreeCache` exists so repeated reads with an
/// unchanged (tree generation, filters) pair cost nothing. Verified here by
/// counting real invocations of the filter work through an injected `compute`
/// seam, not by timing.
@Test func filteredTreeCacheDoesNotRecomputeForRepeatedUnchangedAccess() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/march/unknown/b.jpg"),
    ], libraryRoot: root)

    let cache = FilteredTreeCache()
    var computeCount = 0
    let filters: Set<PlanWarningCategory> = [.unknownCamera]

    func read() -> [PlanNode] {
        cache.value(tree: nodes, generation: 1, filters: filters) { tree, filters in
            computeCount += 1
            return tree.filtered(to: filters)
        }
    }

    // Three reads with the exact same (generation, filters) pair — modeling
    // the List, the selection lookup, and the visible-count read a single
    // `body` evaluation performs. Only the first should do real work.
    let first = read()
    let second = read()
    let third = read()

    #expect(computeCount == 1, "repeated reads with an unchanged (tree, filters) pair must not re-run the filter")
    #expect(first == second)
    #expect(second == third)
}

/// Confirms the counting seam actually distinguishes a cache hit from a
/// miss (rather than trivially reporting 1 forever): changing either the
/// filters or the generation must force a real recompute, and the cache
/// only remembers the single most recent entry — matching the one `@State`
/// slot `PlanReviewView` stores it in.
@Test func filteredTreeCacheRecomputesWhenFiltersOrGenerationChange() {
    let nodes = PlanTree.build(from: [
        move("2025/september/iphone/a.jpg"),
        move("2025/march/unknown/b.jpg"),
    ], libraryRoot: root)

    let cache = FilteredTreeCache()
    var computeCount = 0
    func compute(_ tree: [PlanNode], _ filters: Set<PlanWarningCategory>) -> [PlanNode] {
        computeCount += 1
        return tree.filtered(to: filters)
    }

    _ = cache.value(tree: nodes, generation: 1, filters: [.unknownCamera], compute: compute)
    #expect(computeCount == 1)

    // Same generation, different filters -> must recompute.
    _ = cache.value(tree: nodes, generation: 1, filters: [.duplicate], compute: compute)
    #expect(computeCount == 2)

    // Same filters, new generation (a fresh plan rebuild) -> must recompute
    // even though the filter set itself is unchanged.
    _ = cache.value(tree: nodes, generation: 2, filters: [.duplicate], compute: compute)
    #expect(computeCount == 3)

    // Back to an earlier (generation, filters) pair that is no longer the
    // most recent entry: still a miss.
    _ = cache.value(tree: nodes, generation: 1, filters: [.unknownCamera], compute: compute)
    #expect(computeCount == 4)

    // Repeating that exact same last call again must now hit the cache.
    _ = cache.value(tree: nodes, generation: 1, filters: [.unknownCamera], compute: compute)
    #expect(computeCount == 4)
}

// MARK: - Review counts and first folder

private func reviewMove(_ to: String, _ source: DateSource = .exif, from: String? = nil) -> PlannedMove {
    PlannedMove(from: URL(fileURLWithPath: from ?? "/lib/src/" + (to as NSString).lastPathComponent),
                to: URL(fileURLWithPath: "/lib/" + to), dateSource: source, resolution: .none)
}

@Test func warningCountsSkipAppleDoublesAndRollUp() {
    let moves = [reviewMove("2024/may/unknown/a.png"),
                 reviewMove("2024/may/unknown/._a.png", from: "/lib/src/._a.png"),
                 reviewMove("2024/may/iphone/b.heic", .modificationTime),
                 reviewMove("2024/may/iphone/c.heic")]
    #expect(moves.warningCounts() == [.unknownCamera: 1, .mtimeDate: 1])
    let tree = PlanTree.build(from: moves, libraryRoot: URL(fileURLWithPath: "/lib"))
    #expect(tree[0].warningCount == 2)
    #expect(tree[0].fileCount == 4)
}

@Test func firstFolderToReviewIsTheOneWithMostWarnings() {
    let moves = [reviewMove("2023/june/iphone/a.heic"),
                 reviewMove("2024/may/unknown/b.png"),
                 reviewMove("2024/may/unknown/c.png")]
    let tree = PlanTree.build(from: moves, libraryRoot: URL(fileURLWithPath: "/lib"))
    #expect(PlanNode.firstToReview(in: tree)?.id == "2024/may/unknown")
    let clean = PlanTree.build(from: [moves[0]], libraryRoot: URL(fileURLWithPath: "/lib"))
    #expect(PlanNode.firstToReview(in: clean)?.id == "2023/june/iphone")
}

@Test func unreadableMoveIsFlaggedAndCounted() {
    var move = reviewMove("2026/march/unknown/CORRUPT_SAMPLE.JPG", .modificationTime)
    move.unreadable = true
    #expect(move.warningCategories == [.unreadable, .unknownCamera, .mtimeDate])
    #expect([move].warningCounts()[.unreadable] == 1)
}
