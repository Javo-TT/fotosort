import Foundation
import FotosortCore

/// Thread-safe on/off switch shared between the main actor and the dedicated
/// scan thread. A plain locked `Bool` rather than `Task` cancellation: the
/// scan runs on a `Thread`, off Swift's cooperative pool, so there is no
/// `Task` to cancel it with.
final class ScanCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return flag
    }

    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

struct ScanProgress: Equatable, Sendable {
    var processed = 0
    var bytes: Int64 = 0
    var unknownCamera = 0
    var mtimeDerived = 0
    var unreadable = 0
    var skipped = 0
    var currentPath = ""
    var filesPerSecond = 0.0
    var elapsedSeconds: TimeInterval = 0
    var cameraCounts: [String: Int] = [:]
}

/// What a finished scan read, kept so the plan can be rebuilt for another
/// layout without scanning again.
struct PlanInput: Sendable {
    var groups: [FileGroup]
    var metadata: [URL: RawMetadata]
}

/// Result handed back from the background scan thread to the main actor.
enum ScanOutcome: Sendable {
    case success(moves: [PlannedMove], input: PlanInput)
    case cancelled
    case failure(String)
}

/// A generation token issued by `advance()`. A callback holding a token
/// stays "current" only until the next `advance()` call — used to drop a
/// superseded scan's late-arriving updates/results instead of letting them
/// clobber whatever a newer scan (or a cancellation) has already done.
///
/// Deliberately pure and non-UI so it can be unit-tested without any actor
/// hops or background threads: it's just a counter.
struct ScanGenerationGuard: Equatable {
    private(set) var current = 0

    @discardableResult
    mutating func advance() -> Int {
        current += 1
        return current
    }

    func isCurrent(_ token: Int) -> Bool { token == current }
}

/// Pure, non-UI scan orchestration extracted from `AppModel` so it is
/// testable without SwiftUI/AppKit, and so tests can inject deterministic
/// seams (a fake metadata reader, a temp cache location, a zero update
/// throttle) instead of relying on wall-clock timing or the real,
/// hours-long drive scan.
///
/// `run` is a plain, synchronous, `nonisolated` function — it does no
/// threading of its own. `AppModel` is the one that runs it on a dedicated
/// `Thread` (see its doc comment for why not `Task.detached`).
enum ScanEngine {
    /// Everything about a scan run that a test might need to substitute.
    /// Every field defaults to the real, production behavior; only tests
    /// override any of them.
    struct Dependencies: Sendable {
        /// Overrides where the cache is read from / written to. `nil` (the
        /// production default) resolves to `ScanCache.defaultURL`, i.e. the
        /// real `~/Library/Application Support/Fotosort/`. Tests must
        /// always supply a temp-directory URL here — never leave this nil.
        var cacheURL: URL? = nil
        var loadCache: @Sendable (URL) throws -> ScanCache = ScanCache.load
        var readMetadata: @Sendable (URL, MediaKind) -> RawMetadata = MetadataReader.read
        /// Minimum wall-clock gap between `onUpdate` calls. Production
        /// throttles to avoid flooding the main actor with a per-file
        /// update across a few hundred thousand files. Tests set this to 0
        /// so every processed file produces a deterministic update instead
        /// of depending on real elapsed time.
        var updateThrottle: TimeInterval = 0.15
    }

    static func run(
        root: URL,
        cancellation: ScanCancellation,
        dependencies: Dependencies = Dependencies(),
        layout: Layout = .yearMonthCamera,
        splitByType: Bool = false,
        onUpdate: @escaping @Sendable (ScanProgress) -> Void,
        onFinished: @escaping @Sendable (ScanOutcome) -> Void
    ) {
        let scanner = Scanner(root: root)
        let cacheURL = dependencies.cacheURL ?? ScanCache.defaultURL(forVolumeNamed: root.lastPathComponent)
        let cache = (try? dependencies.loadCache(cacheURL)) ?? ScanCache(url: cacheURL)

        var files: [ScannedFile] = []
        var metadata: [URL: RawMetadata] = [:]
        var progress = ScanProgress()
        let started = Date()
        var lastUIUpdate = Date.distantPast
        var lastSave = Date()

        do {
            try scanner.scan(onFile: { file in
                guard !cancellation.isCancelled else { return }

                files.append(file)
                progress.processed += 1
                progress.bytes += file.size
                progress.currentPath = file.url.path
                // Sidecars and `._` companions carry no metadata of their own:
                // counting them would bury the real photos under "unknown",
                // and caching them would only bloat the cache.
                if file.kind != .sidecar && file.kind != .appleDouble {
                    let meta: RawMetadata
                    if let cached = cache.metadata(for: file), !cached.unreadable {
                        meta = cached
                    } else {
                        meta = dependencies.readMetadata(file.url, file.kind)
                        // "Can't be opened" may be a loose cable rather than
                        // a damaged file, so it is never remembered.
                        if !meta.unreadable { cache.store(meta, for: file) }
                    }
                    metadata[file.url] = meta

                    if meta.date == nil { progress.mtimeDerived += 1 }
                    if meta.unreadable { progress.unreadable += 1 }
                    let camera = CameraNormalizer.normalize(make: meta.make, model: meta.model)
                    // Same rule the plan uses for the `unknown` folder, so the
                    // two screens never disagree (an empty Make counts too).
                    if camera == "unknown" { progress.unknownCamera += 1 }
                    progress.cameraCounts[camera, default: 0] += 1
                }

                let elapsed = Date().timeIntervalSince(started)
                progress.elapsedSeconds = elapsed
                progress.filesPerSecond = elapsed > 0 ? Double(progress.processed) / elapsed : 0

                if Date().timeIntervalSince(lastSave) >= 60 {
                    lastSave = Date()
                    try? cache.save()
                }

                let now = Date()
                if now.timeIntervalSince(lastUIUpdate) >= dependencies.updateThrottle {
                    lastUIUpdate = now
                    onUpdate(progress)
                }
            }, onSkip: { _ in
                progress.skipped += 1
            }, shouldStop: { cancellation.isCancelled })
        } catch {
            // A cancelled scan must never write the cache: by the time it
            // reaches here (a slow read can hold it up) a newer scan on the
            // same root may have saved its own, more complete cache, and this
            // run's in-memory snapshot is stale. Saving it here would
            // silently overwrite the newer cache with this smaller one. The
            // periodic saves above, made before cancellation, already
            // captured this run's genuine progress; no merge is needed here,
            // just not clobbering.
            if !cancellation.isCancelled {
                try? cache.save()
            }
            onFinished(.failure(error.localizedDescription))
            return
        }

        if cancellation.isCancelled {
            onFinished(.cancelled)
            return
        }

        // Reached only when this run was never cancelled, so it's safe to
        // persist unconditionally here — see the comment in the catch block
        // above for why the order matters.
        try? cache.save()

        onUpdate(progress)

        let groups = FileGrouper.group(files)
        let planner = Planner(classifier: Classifier(), libraryRoot: root, layout: layout, splitByType: splitByType)
        do {
            let plannedMoves = try planner.plan(groups: groups, metadata: metadata)
            onFinished(.success(moves: plannedMoves, input: PlanInput(groups: groups, metadata: metadata)))
        } catch {
            onFinished(.failure(error.localizedDescription))
        }
    }
}
