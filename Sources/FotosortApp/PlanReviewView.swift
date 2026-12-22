import SwiftUI
import QuickLookThumbnailing
import QuickLook
import FotosortCore

struct PlanReviewView: View {
    @Environment(AppModel.self) private var model
    @State private var selectedID: String?
    @State private var tree: [PlanNode] = []
    /// Bumped every time `tree` is rebuilt (never compared by value against
    /// the tree itself — see `FilteredTreeCache`'s doc comment for why).
    @State private var treeGeneration = 0
    /// Empty means "no filter" — the full tree. Non-empty means "show only
    /// moves matching at least one of these categories," per the plan's
    /// requirement for warning-category filters (unknown camera,
    /// mtime-derived date, duplicates, suffixed collisions).
    @State private var activeFilters: Set<PlanWarningCategory> = []
    /// The tree actually shown: the full tree with no filter, or a pruned
    /// copy containing only branches with at least one matching move.
    /// Computed exactly once per change of (`treeGeneration`, `activeFilters`)
    /// by the `.task(id:)` below and cached here as plain `@State` — never
    /// recomputed just because `body` re-evaluates (e.g. on a row click).
    /// Filtering never mutates `tree` itself, so clearing the filter always
    /// restores the full plan.
    @State private var displayedTree: [PlanNode] = []
    /// Reused across renders (persisted via `@State`, not a plain stored
    /// property, so its cached entry survives view re-initialization) so the
    /// filter task below only redoes work when its inputs actually change.
    @State private var filterCache = FilteredTreeCache()
    @State private var appleDoubleCount = 0
    /// Gates "Apply" behind a confirmation naming the exact move count and
    /// destination (I5) — this button used to be bound to Return, so a
    /// stray keypress here could start moving a quarter-million files on a
    /// drive with no backup.
    @State private var showApplyConfirm = false
    @State private var showStartOverConfirm = false
    /// Per-category counts for the filter toggles, so a reviewer sees
    /// whether a problem covers 12 files or 17,000 before opening it.
    @State private var warningCounts: [PlanWarningCategory: Int] = [:]

    private var isFiltering: Bool { !activeFilters.isEmpty }

    /// The total move count currently on screen. While filtering, this is
    /// the filtered count — never the unfiltered plan total — so nothing
    /// shown pairs a filtered tree with a number that describes the full
    /// plan instead.
    private var visibleFileCount: Int {
        displayedTree.reduce(0) { $0 + $1.fileCount }
    }

    var body: some View {
        // Stacked, not a safe-area inset: an inset over a split view lets
        // the sidebar filters and the grid's first row slide under it.
        VStack(spacing: 0) {
            LayoutControls()
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.bar)
            Divider()
            splitView
        }
        .frame(minWidth: 900, minHeight: 560)
    }

    private var splitView: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                FilterBar(activeFilters: $activeFilters, counts: warningCounts)
                Divider()
                if isFiltering && displayedTree.isEmpty {
                    // Otherwise an active filter that matches nothing leaves
                    // the sidebar fully blank, with only the bottom bar's
                    // "0 files match filter" text as a signal — easy to
                    // mistake for a broken tree rather than a real "no
                    // matches" result.
                    ContentUnavailableView("No Matches",
                                           systemImage: "line.3.horizontal.decrease.circle",
                                           description: Text("No planned moves match the selected filter."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(displayedTree, children: \.optionalChildren, selection: $selectedID) { node in
                        HStack {
                            Text(node.name)
                            Spacer()
                            if node.warningCount > 0 {
                                Label(node.warningCount.formatted(), systemImage: "exclamationmark.triangle.fill")
                                    .labelStyle(.titleAndIcon)
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                                    .monospacedDigit()
                            }
                            Text(node.fileCount, format: .number).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(node.name)
                        .accessibilityValue(node.warningCount > 0
                            ? "\(node.fileCount) files, \(node.warningCount) to review"
                            : "\(node.fileCount) files")
                        .tag(node.id)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            if let node = selectedNode, !node.moves.isEmpty {
                FolderContentsView(node: node)
                    // A fresh grid per folder: forces LazyVGrid to tear down
                    // and rebuild its cells (and their in-flight thumbnail
                    // tasks) rather than reusing rows meant for a different
                    // folder's files while scrolled mid-list.
                    .id(node.id)
            } else {
                ContentUnavailableView("Select a folder",
                                       systemImage: "folder",
                                       description: Text("Choose a folder on the left to see the photos that will land in it."))
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if isFiltering {
                        Label("\(visibleFileCount.formatted()) \(visibleFileCount == 1 ? "file" : "files") match filter", systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.callout).monospacedDigit()
                            .foregroundStyle(.orange)
                    } else {
                        Text(fileCountSummary)
                            .font(.callout).monospacedDigit()
                    }
                    if model.isExFAT {
                        Label("exFAT volume — run Disk Utility First Aid before applying",
                              systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Spacer()
                    // The only way off this screen besides Apply: a wrong
                    // folder or a wish to rescan must not mean quitting.
                    Button("Choose Another Folder…") { showStartOverConfirm = true }
                        .confirmationDialog("Discard this plan?", isPresented: $showStartOverConfirm,
                                            titleVisibility: .visible) {
                            Button("Discard Plan") { model.startOver() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Nothing has been moved. Metadata already read is kept, so scanning this folder again only re-reads what changed.")
                        }
                    Button(model.layout.renames ? "Move and Rename…" : "Move Files…") { showApplyConfirm = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.moves.isEmpty || model.isReplanning)
                        .confirmationDialog(applyTitle, isPresented: $showApplyConfirm, titleVisibility: .visible) {
                            Button(model.layout.renames ? "Move and Rename" : "Move Files", role: .destructive) { model.startApply() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text(applyMessage)
                        }
                }
                // I8: the scan's skip count (symlinks not followed, entries
                // that couldn't be stat'ed) never reached this screen before
                // — the user approved a plan with no idea N entries weren't
                // even considered for it.
                if model.progress.skipped > 0 {
                    Label("\(model.progress.skipped.formatted()) item\(model.progress.skipped == 1 ? "" : "s") skipped during scan and not included in this plan",
                          systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(12)
            .background(.bar)
        }
        .task(id: model.planGeneration) {
            let root = model.libraryRoot ?? URL(filePath: "/")
            let moves = model.moves
            let result = await Task.detached(priority: .userInitiated) {
                (PlanTree.build(from: moves, libraryRoot: root),
                 moves.lazy.filter(\.isAppleDouble).count,
                 moves.warningCounts())
            }.value
            guard !Task.isCancelled else { return }
            tree = result.0
            appleDoubleCount = result.1
            warningCounts = result.2
            treeGeneration += 1
        }
        .task(id: FilterKey(generation: treeGeneration, filters: activeFilters)) {
            let currentTree = tree
            let generation = treeGeneration
            let filters = activeFilters
            let cache = filterCache
            let result = await Task.detached(priority: .userInitiated) {
                cache.value(tree: currentTree, generation: generation, filters: filters)
            }.value
            guard !Task.isCancelled else { return }
            displayedTree = result
            // If the active filter removed the selected node from view, drop
            // the selection rather than silently keep showing a folder's
            // contents that no longer match the filter.
            // Open on something worth looking at rather than a blank pane:
            // the folder with the most to review. Also re-picks when a filter
            // hides the selected folder.
            if find(selectedID, in: result) == nil {
                selectedID = PlanNode.firstToReview(in: result)?.id
            }
        }
    }

    private var fileCountSummary: String {
        let base = "\(model.moves.count.formatted()) file\(model.moves.count == 1 ? "" : "s") to move"
        guard appleDoubleCount > 0 else { return base }
        return base + " (of which \(appleDoubleCount.formatted()) \(appleDoubleCount == 1 ? "is a" : "are") “._” companion\(appleDoubleCount == 1 ? "" : "s"))"
    }

    /// Restates the layout chosen at the top of the screen, so a rename of
    /// every file is never approved without being named (I5, I6).
    private var applyTitle: String {
        let n = model.moves.count
        return "\(model.layout.renames ? "Move and rename" : "Move") \(n.formatted()) file\(n == 1 ? "" : "s")?"
    }

    private var applyMessage: String {
        let root = model.libraryRoot?.path ?? "the chosen folder"
        return "Into \(root), like \(model.layout.example(splitByType: model.splitByType)). "
            + "Your original files are moved in place, not copied. You can stop at any time without losing anything, "
            + "and Undo puts everything back."
    }

    private var selectedNode: PlanNode? {
        find(selectedID, in: displayedTree)
    }

    private func find(_ id: String?, in nodes: [PlanNode]) -> PlanNode? {
        guard let id else { return nil }
        for node in nodes {
            if node.id == id { return node }
            if let hit = find(id, in: node.children) { return hit }
        }
        return nil
    }
}

/// How the plan organises files: folders and names as two choices, shown
/// with one example path. Changing anything re-plans from the scan already
/// done, so the tree and grid update without rescanning.
private struct LayoutControls: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 20) {
                Picker("Folders", selection: $model.layout.folders) {
                    ForEach(FolderStyle.allCases) { Text($0.label).tag($0) }
                }
                .fixedSize()
                Picker("Names", selection: $model.layout.names) {
                    ForEach(NameStyle.allCases) { Text($0.label).tag($0) }
                }
                .fixedSize()
                Toggle("Separate RAW, JPG, HEIC and video", isOn: $model.splitByType)
                Spacer()
            }
            HStack(spacing: 6) {
                Text(model.layout.example(splitByType: model.splitByType))
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if model.isReplanning {
                    ProgressView().controlSize(.small)
                    Text("Updating plan…").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Example destination")
        }
        .pickerStyle(.menu)
        .onChange(of: model.layout) { model.replan() }
        .onChange(of: model.splitByType) { model.replan() }
    }
}

/// Native toggle buttons for the four review categories, each with its
/// count, so VoiceOver announces on/off and a reviewer sees the size of each
/// problem before filtering. Selecting one or more narrows both the tree
/// and the grid to matching files.
private struct FilterBar: View {
    @Binding var activeFilters: Set<PlanWarningCategory>
    let counts: [PlanWarningCategory: Int]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Show only")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                if !activeFilters.isEmpty {
                    Button("Show All") { activeFilters.removeAll() }
                        .font(.caption)
                        .buttonStyle(.link)
                }
            }
            ForEach(PlanWarningCategory.allCases) { category in
                let count = counts[category] ?? 0
                Toggle(isOn: Binding(
                    get: { activeFilters.contains(category) },
                    set: { on in if on { activeFilters.insert(category) } else { activeFilters.remove(category) } }
                )) {
                    HStack {
                        Text(category.label)
                        Spacer()
                        Text(count, format: .number).monospacedDigit().foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                .toggleStyle(.button)
                .controlSize(.small)
                .disabled(count == 0 && !activeFilters.contains(category))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private extension PlanNode {
    var optionalChildren: [PlanNode]? { children.isEmpty ? nil : children }
}

/// `.task(id:)`'s change signal for the filtered-tree task. Deliberately
/// cheap to compare — `generation` is an `Int` and `filters` is a set of at
/// most four small enum cases — rather than keying off the tree itself
/// (`[PlanNode]`), whose synthesized `Equatable` would walk every node,
/// including every leaf's `moves` array, on every `body` evaluation just to
/// decide whether to recompute. That would silently reintroduce the exact
/// per-render O(total moves) cost this cache exists to eliminate.
private struct FilterKey: Equatable {
    var generation: Int
    var filters: Set<PlanWarningCategory>
}

/// Caps the grid at 300 thumbnails. A folder can legitimately hold tens of
/// thousands of moves (e.g. a phone dumping a decade into one camera roll);
/// rendering all of them would build tens of thousands of offscreen SwiftUI
/// views and queue as many thumbnail reads. 300 is enough to catch a
/// misclassified folder at a glance without either cost.
struct FolderContentsView: View {
    let node: PlanNode
    private let visible: [PlannedMove]
    private let appleDoubleCount: Int

    /// Click selects, Space or double-click opens Quick Look, and the arrow
    /// keys inside Quick Look step through this folder's photos.
    @State private var selected: URL?
    @State private var preview: URL?
    @FocusState private var gridFocused: Bool

    init(node: PlanNode) {
        self.node = node
        visible = node.moves.filter { !$0.isAppleDouble }
        appleDoubleCount = node.moves.count - visible.count
    }

    private static let displayCap = 300

    var body: some View {
        ScrollView {
            // The sidebar may keep this folder collapsed (it is picked for
            // you on open), so say which one this is.
            HStack(alignment: .firstTextBaseline) {
                Text(node.id.split(separator: "/").joined(separator: " / "))
                    .font(.headline)
                Spacer()
                Text("\(visible.count.formatted()) photo\(visible.count == 1 ? "" : "s") and video\(visible.count == 1 ? "" : "s")")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding([.horizontal, .top], 12)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], spacing: 8) {
                ForEach(visible.prefix(Self.displayCap)) { move in
                    // allCases order, not Set order, so the label doesn't
                    // reshuffle between renders.
                    let warnings = PlanWarningCategory.allCases.filter(move.warningCategories.contains)
                        .map(\.label).joined(separator: ", ")
                    VStack(spacing: 3) {
                        ThumbnailView(url: move.from)
                        Text(move.to.lastPathComponent)
                            .font(.caption2).lineLimit(1).truncationMode(.middle)
                        // The date that decided the folder, so a wrong one is
                        // visible without opening anything.
                        Text(Self.dateText(move))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        if !warnings.isEmpty {
                            Text(warnings)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                        }
                    }
                    .padding(4)
                    .background(selected == move.from ? Color.accentColor.opacity(0.22) : .clear,
                                in: RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { preview = move.from }
                    .onTapGesture { selected = move.from; gridFocused = true }
                    // The tile shows only where a file lands; where it comes
                    // from is what tells a reviewer whether that's right.
                    .help("From: \(move.from.path)\nTo: \(move.to.path)")
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(selected == move.from ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction(named: "Quick Look") { preview = move.from }
                    .contextMenu {
                        Button("Quick Look") { preview = move.from }
                        Button("Show Original in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([move.from])
                        }
                    }
                }
            }
            .padding(12)
            if visible.count > Self.displayCap {
                Text("+ \((visible.count - Self.displayCap).formatted()) more")
                    .foregroundStyle(.secondary)
                    .padding()
            }
            if appleDoubleCount > 0 {
                Text("Plus \(appleDoubleCount.formatted()) “._” companion file\(appleDoubleCount == 1 ? "" : "s") moving with their photos.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.bottom)
            }
        }
        .focusable()
        .focused($gridFocused)
        .focusEffectDisabled()
        .onKeyPress(.space) {
            guard let selected else { return .ignored }
            preview = selected
            return .handled
        }
        .quickLookPreview($preview, in: visible.prefix(Self.displayCap).map(\.from))
        .navigationTitle(node.name)
    }

    /// "8 Jul 2022, 19:06". A guessed date is flagged by the warning line
    /// below it, so it isn't repeated here.
    private static func dateText(_ move: PlannedMove) -> String {
        guard let date = move.date else { return "" }
        return date.formatted(.dateTime.day().month(.abbreviated).year().hour().minute())
    }
}

actor ThumbnailLoadLimiter {
    static let shared = ThumbnailLoadLimiter(maxConcurrent: 4)

    private let maxConcurrent: Int
    private var running = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int) {
        self.maxConcurrent = maxConcurrent
    }

    /// Waits for a slot. Throws `CancellationError` if the calling task is
    /// cancelled before one becomes available, without leaving anything
    /// behind in the queue.
    func acquire() async throws {
        if running < maxConcurrent {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiters.append((id, continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
        // `release()` handed its slot over, so `running` already counts it.
    }

    /// Must be called exactly once for every `acquire()` that returned
    /// without throwing.
    func release() {
        if waiters.isEmpty {
            running -= 1
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }
}

/// Small process-wide cache so re-scrolling past a cell (the grid recycles
/// offscreen rows) doesn't re-read the source file and re-generate a
/// thumbnail it already produced this session.
final class ThumbnailCache: @unchecked Sendable {
    static let shared = ThumbnailCache()

    private let cache: NSCache<NSURL, NSImage> = {
        let cache = NSCache<NSURL, NSImage>()
        cache.countLimit = 1000
        return cache
    }()

    private init() {}

    func image(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func store(_ image: NSImage, for url: URL) {
        cache.setObject(image, forKey: url as NSURL)
    }
}

struct ThumbnailView: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(1, contentMode: .fill)
            } else {
                Rectangle().fill(.quaternary).aspectRatio(1, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: url) { await load() }
    }

    private func load() async {
        if let cached = ThumbnailCache.shared.image(for: url) {
            image = cached
            return
        }
        guard !Task.isCancelled else { return }

        do {
            try await ThumbnailLoadLimiter.shared.acquire()
        } catch {
            // Cancelled while waiting for a slot — the cell scrolled away.
            return
        }

        // No `defer` here: releasing the slot is itself an async actor call,
        // and every path below — cancelled, failed generation, or success —
        // must release exactly the one slot `acquire()` handed out.
        let representation: QLThumbnailRepresentation?
        if Task.isCancelled {
            representation = nil
        } else {
            let request = QLThumbnailGenerator.Request(
                fileAt: url, size: CGSize(width: 220, height: 220),
                scale: 2, representationTypes: .thumbnail)
            representation = try? await QLThumbnailGenerator.shared
                .generateBestRepresentation(for: request)
        }
        await ThumbnailLoadLimiter.shared.release()

        guard let representation, !Task.isCancelled else { return }
        let generated = representation.nsImage
        ThumbnailCache.shared.store(generated, for: url)
        image = generated
    }
}
