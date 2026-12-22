import Foundation
import FotosortCore

/// Thread-safe on/off switch for an in-flight apply/resume run — the
/// `Executor.apply` counterpart of `ScanCancellation` (I6). A plain locked
/// `Bool` for the same reason `ScanCancellation` is: the apply loop runs
/// inside a `Task.detached` doing genuinely blocking filesystem work, and
/// checking a flag from the main actor needs no `Task` cancellation at all.
final class ApplyCancellation: @unchecked Sendable {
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

/// A previous run discovered on launch (see `AppModel.checkForPreviousRuns`).
/// Construction is deliberately cheap -- `ApplyEngine.findPreviousRuns` never
/// touches the filesystem beyond reading the journal itself (task 14,
/// finding 5) -- so a freshly-discovered run only knows its journal, the
/// library root recorded in it (if any), and that its journal *might* be
/// worth a look. Everything else (exact counts, whether Resume can actually
/// converge, whether Undo has anything to reverse) requires reconciling
/// against the filesystem, which is comparatively expensive across a
/// quarter-million moves -- so it's deferred to `detail`, populated only
/// once the user selects this run (see `ApplyEngine.reconcileRun`).
struct PreviousRun: Identifiable, Sendable {
    var id: URL { journalURL }
    var journalURL: URL
    /// The folder this run's moves came from, if its journal recorded one
    /// (see `Journal.recordLibraryRoot`). `nil` for a journal written before
    /// that existed.
    var libraryRoot: URL?
    var detail: Detail

    enum Detail: Sendable, Equatable {
        /// Journal-only: this run's most recent attempts include at least
        /// one that isn't `.done`, so it's worth a look, but whether that
        /// means real outstanding work, an unresolvable skip, or a
        /// deliberate undo isn't known yet -- and the counts, if shown at
        /// all, must be described as approximate rather than exact (see the
        /// task-14 brief's finding 5).
        case unreconciled
        /// A filesystem reconciliation is in flight for this run.
        case reconciling
        /// The filesystem-reconciled truth: what `remaining`/`undo` would
        /// actually do to this journal right now.
        case reconciled(Executor.RunSummary)
        /// This run's journal file exists but couldn't be read at all (I7) --
        /// a permissions problem, a real I/O failure, or content that isn't
        /// valid UTF-8. Before this case existed, `findPreviousRuns`'s
        /// `try?` silently dropped a journal in this state, which could mean
        /// a run that genuinely needs recovery vanishes from the list
        /// outright -- exactly the "never report something you can't back"
        /// rule being violated by omission. Carries the error's description
        /// so the recovery screen can say something concrete instead of
        /// just failing to mention the run at all. Never offers Resume,
        /// Undo, or Dismiss -- none of those can act on a journal that can't
        /// be decoded.
        case unreadable(String)
    }

    /// True once this run's `detail` has been resolved into an honest
    /// classification that says real work remains and Resume can make
    /// progress. Never true for `.unreconciled`/`.reconciling` -- offering
    /// Resume before reconciling would risk offering an action that can't
    /// converge (task 14, findings 1-3).
    var canResume: Bool {
        if case .reconciled(let summary) = detail {
            return summary.classification == .interrupted && summary.outstandingCount > 0
        }
        return false
    }

    /// True once reconciliation shows at least one move is currently
    /// standing, so `Executor.undo` has something real to reverse.
    var canUndo: Bool {
        if case .reconciled(let summary) = detail { return summary.completedCount > 0 }
        return false
    }

    /// True once reconciliation shows this run is terminal -- finished
    /// (with or without unresolvable skips), or deliberately undone -- so it
    /// should be offered a permanent dismissal rather than kept resurfacing
    /// forever (task 14, finding 1; extended to `.clean`/`.undone` in round
    /// 3, finding 3, since those two are the *more* common terminal shapes
    /// and were left with no exit at all). Never true for `.interrupted`
    /// (real work Resume should do): an unresolved ambiguity is exactly the
    /// state that demands a human look, so a one-click Dismiss must never
    /// reach it, even when a skip or an undo happened in the same run.
    ///
    /// `.needsAttention` is split (task 14, round 4, finding B): when
    /// nothing has reconciled at all (`completedCount == 0`), the volume
    /// most likely never answered, and there is genuinely nothing yet to
    /// acknowledge -- still not dismissible, same as before. But once at
    /// least one move *has* reconciled (`completedCount > 0`), the volume
    /// answered and the remaining ambiguity is a real, standing fact about
    /// specific files, not a disconnected drive -- that shape needs its own
    /// exit or it nags at every launch forever. `true` here does not mean a
    /// bare one-click Dismiss is offered for it: the caller (`RecoveryView`)
    /// is required to gate this specific case behind a confirmation that
    /// names the ambiguous files, so ambiguity is still never buried by an
    /// unconsidered click.
    var canDismiss: Bool {
        guard case .reconciled(let summary) = detail else { return false }
        switch summary.classification {
        case .finishedWithSkips, .undone, .clean: return true
        case .needsAttention: return summary.completedCount > 0
        case .interrupted: return false
        }
    }
}

/// Result of `ApplyEngine.apply`, whether it was a fresh plan or a
/// reconstructed resume. Skips and ambiguities are carried on *both* cases
/// (task 14, finding 4): a run that skips 50 files and then hard-aborts on a
/// destination collision must still report those 50 skips, not just the
/// abort -- the case where honest reporting matters most.
enum ApplyOutcome: Sendable {
    /// `completed` is the whole journal's own honest "moved" total
    /// (`RunSummary.reportedMovedCount`), not just this call's -- so the
    /// finished screen always reports the true, cumulative total for the
    /// run, even after a resume. Deliberately `reportedMovedCount`, not
    /// `completedCount` (task 14, round 3, finding 4) and not the plainer
    /// `movedCount` either (task 14, round 4, finding C): `completedCount`
    /// requires the filesystem to confirm each move, which reads as zero for
    /// everything once the library volume disappears mid-run, and bare
    /// `movedCount` can both under- and overcount (miss a move whose `.done`
    /// never landed but the filesystem confirms standing; double-count a
    /// done move the filesystem now shows reversed by hand) -- exactly the
    /// moments an honest count matters most.
    /// `archived` is how many emptied source folders this call moved into
    /// `_archive/` (see `Archiver`); they are not counted in `completed`.
    case success(completed: Int, archived: Int, skipped: [Executor.SkippedMove], ambiguous: [JournalEntry])
    /// `completed` mirrors `.success`'s: the journal's own honest moved
    /// total at the moment of the abort, not whatever the progress throttle
    /// last forwarded before the failure (task 14, minor fix), and not a
    /// filesystem-reconciled or bare `.done`-record count either (task 14,
    /// round 3 finding 4; round 4 finding C).
    case failure(message: String, completed: Int, skipped: [Executor.SkippedMove], ambiguous: [JournalEntry])
}

/// Pure, non-UI apply/undo/recovery orchestration extracted from `AppModel`
/// for the same reason `ScanEngine` was: unit-testable without SwiftUI/
/// AppKit, with an injectable journal directory so tests never touch the
/// real `~/Library/Application Support/Fotosort/`.
enum ApplyEngine {
    struct Dependencies: Sendable {
        /// Overrides the directory journals are read from and written to.
        /// `nil` (the production default) resolves to the real support
        /// directory. Tests must always supply a temp-directory URL here.
        ///
        /// No `fileManager` override here (unlike `Executor`'s own
        /// parameter, which defaults to `.default`): `FileManager` isn't
        /// `Sendable` in this SDK, and every path below only ever needs the
        /// real one — the only thing tests substitute is the directory.
        var journalDirectory: URL? = nil
    }

    private static func directory(_ dependencies: Dependencies) -> URL {
        dependencies.journalDirectory ?? ScanCache.supportDirectory()
    }

    /// A fresh journal path for a brand-new apply run, under the
    /// (possibly test-overridden) journal directory.
    static func newJournalURL(_ dependencies: Dependencies, timestamp: Date = Date()) -> URL {
        Journal.defaultURL(in: directory(dependencies), timestamp: timestamp)
    }

    static func findPreviousRuns(dependencies: Dependencies = Dependencies()) -> [PreviousRun] {
        let dir = directory(dependencies)
        return Journal.allJournalURLs(in: dir).compactMap { url -> PreviousRun? in
            let entries: [JournalEntry]
            do {
                entries = try Journal.read(url: url)
            } catch {
                // I7: a journal that *exists* but can't be read at all (a
                // permissions problem, a genuine I/O failure, invalid
                // encoding) must never silently vanish from this list the
                // way `try?` used to make it -- it may be exactly the run
                // that most needs recovery. Surfaced as `.unreadable` rather
                // than dropped; its dismissal state can't be checked either
                // (that requires reading it), so it's never excluded on that
                // basis the way a genuinely-read, dismissed run is below.
                return PreviousRun(journalURL: url, libraryRoot: nil,
                                    detail: .unreadable(error.localizedDescription))
            }
            guard !Journal.wasDismissed(entries: entries) else { return nil }
            guard Journal.status(entries: entries).isIncomplete else { return nil }
            return PreviousRun(journalURL: url,
                                libraryRoot: Journal.libraryRoot(entries: entries),
                                detail: .unreconciled)
        }
    }

    /// Newest-first list of journals the user has permanently acknowledged
    /// via `dismissRun` -- i.e. every journal carrying a `.dismissed`
    /// marker, regardless of what `findPreviousRuns` would say about it.
    /// Exists so dismissing a run is never a one-way door that quietly takes
    /// Undo out of reach (task 14, round 3, finding 2): the app never
    /// deletes a journal, so nothing this function would ever return is
    /// gone, only set aside from the every-launch nag. Cheap and
    /// journal-only, same as `findPreviousRuns` -- but unlike that function,
    /// never called automatically; only when something (the recovery
    /// screen's "Show Dismissed Runs" disclosure) actually asks to see this
    /// list, so a user who never asks pays none of its cost.
    static func findDismissedRuns(dependencies: Dependencies = Dependencies()) -> [PreviousRun] {
        let dir = directory(dependencies)
        return Journal.allJournalURLs(in: dir).compactMap { url -> PreviousRun? in
            guard let entries = try? Journal.read(url: url) else { return nil }
            guard Journal.wasDismissed(entries: entries) else { return nil }
            return PreviousRun(journalURL: url,
                                libraryRoot: Journal.libraryRoot(entries: entries),
                                detail: .unreconciled)
        }
    }

    /// The expensive, filesystem-reconciled answer for one run -- exactly
    /// what `Executor.remaining`/`Executor.undo` would do to it right now.
    /// Call this only for a run the user has selected or is acting on, never
    /// for every journal on launch (see `findPreviousRuns`).
    static func reconcileRun(_ run: PreviousRun) throws -> Executor.RunSummary {
        try Executor.runSummary(journalURL: run.journalURL)
    }

    static func candidateMoves(for run: PreviousRun) throws -> [PlannedMove] {
        let status = try Journal.status(url: run.journalURL)
        return (status.outstandingMoves + status.completedMoves).compactMap { entry -> PlannedMove? in
            guard let from = entry.from, let to = entry.to else { return nil }
            return PlannedMove(id: entry.id, from: from, to: to, dateSource: .modificationTime, resolution: .none)
        }
    }

    /// Permanently acknowledges a terminal run (finished with unresolvable
    /// skips, deliberately undone, or the archetypal stranded-but-done crash
    /// shape -- see `Executor.Classification`/`PreviousRun.canDismiss`) so it
    /// stops being returned by `findPreviousRuns` on every future launch.
    /// The app never deletes a journal (or anything else), so this appends a
    /// `.dismissed` marker to it rather than removing the file -- see
    /// `Journal.recordDismissal` -- and the run stays reachable afterward
    /// through `findDismissedRuns` (task 14, round 3, finding 2), never only
    /// through code that already knows its journal path.
    static func dismissRun(_ run: PreviousRun) -> Result<Void, Error> {
        Result { try Journal(url: run.journalURL).recordDismissal() }
    }

    /// Applies `moves` against `journalURL`, first reconciling against the
    /// filesystem (`Executor.remaining`) so a move already in effect —
    /// whether from an earlier call in the same session or a previous app
    /// launch — is never retried. Works uniformly for a brand-new plan
    /// (an empty/absent journal, so `remaining` is everything) and for a
    /// resume (a journal already holding some completed or ambiguous
    /// attempts).
    ///
    /// `libraryRoot`, when given, is recorded into the journal (once --
    /// `Journal.libraryRoot` is checked first) so the recovery screen can
    /// later show more than a bare journal filename. Always `nil` for a
    /// resume: the journal already has the original run's marker, and a
    /// resume may run before the user has chosen a folder in this session at
    /// all.
    ///
    /// `onProgress(completed, total)` fires synchronously on the calling
    /// thread as each move finishes — callers running this off the main
    /// actor are responsible for throttling before hopping back, the same
    /// way `ScanEngine.Dependencies.updateThrottle` does for the scan.
    /// `total` is `moves.count`, the real, already-known size of the whole
    /// plan this journal is working through — a genuine percentage is
    /// legitimate here, unlike the scan's indeterminate progress.
    static func apply(_ moves: [PlannedMove], journalURL: URL, libraryRoot: URL? = nil,
                       dependencies: Dependencies = Dependencies(),
                       isCancelled: @escaping @Sendable () -> Bool = { false },
                       onProgress: @escaping @Sendable (Int, Int) -> Void) -> ApplyOutcome {
        // A resume's journal can hold folder moves into `_archive/` too. They
        // are worked out afresh once the files have moved: replayed in with
        // the files, a folder could leave before the last file in it does.
        let root = libraryRoot ?? (try? Journal.libraryRoot(entries: Journal.read(url: journalURL)))
        let archivePath = root.map { $0.standardizedFileURL.path + "/" + Archiver.folderName + "/" }
        func isArchiveMove(_ move: PlannedMove) -> Bool {
            archivePath.map { move.to.standardizedFileURL.path.hasPrefix($0) } ?? false
        }
        let earlierArchiveMoves = moves.filter(isArchiveMove)
        let moves = earlierArchiveMoves.isEmpty ? moves : moves.filter { !isArchiveMove($0) }
        do {
            let remaining = try Executor.remaining(moves, journalURL: journalURL)
            let alreadyCompletedIDs = Set(try Journal.status(url: journalURL).completedMoves.map(\.id))
            let alreadyDone = moves.filter { alreadyCompletedIDs.contains($0.id) }.count
            let total = moves.count

            onProgress(alreadyDone, total)

            let journal = try Journal(url: journalURL)
            if let libraryRoot, try Journal.libraryRoot(entries: Journal.read(url: journalURL)) == nil {
                try journal.recordLibraryRoot(libraryRoot)
            }
            let executor = Executor(journal: journal)
            try executor.apply(remaining, isCancelled: isCancelled) { doneThisRun in
                onProgress(alreadyDone + doneThisRun, total)
            }

            // Folders the run emptied go to `_archive/` through the same
            // journal, so undo restores them too. A resume has no
            // `libraryRoot` argument; the journal recorded it. A folder moved
            // before keeps its id, so the journal's latest word on that id is
            // this attempt and not the earlier one.
            var archived = 0
            if let root {
                let earlierIDs = Dictionary(earlierArchiveMoves.map { ($0.from.standardizedFileURL.path, $0.id) },
                                            uniquingKeysWith: { $1 })
                let folders = Archiver.moves(after: moves, libraryRoot: root).map { folder in
                    var folder = folder
                    folder.id = earlierIDs[folder.from.standardizedFileURL.path] ?? folder.id
                    return folder
                }
                let standing = try Set(Journal.status(url: journalURL).completedMoves.map(\.id))
                archived = earlierArchiveMoves.count { standing.contains($0.id) }
                let before = archived
                try executor.apply(folders) { archived = before + $0 }
            }

            let summary = try Executor.runSummary(journalURL: journalURL)
            return .success(completed: summary.reportedMovedCount - archived, archived: archived,
                            skipped: summary.skipped, ambiguous: summary.ambiguous)
        } catch ExecutorError.cancelled {
            // I6: a user-requested stop, not a failure -- phrased as such
            // rather than the raw `ExecutorError.cancelled` case name.
            // Whatever completed is fully journaled; the rest is simply
            // outstanding and Resume can pick it back up.
            let summary = try? Executor.runSummary(journalURL: journalURL)
            let moved = summary?.reportedMovedCount ?? 0
            return .failure(message: "Stopped — \(moved) of \(moves.count) moved so far. Nothing was lost; you can resume later.",
                             completed: moved,
                             skipped: summary?.skipped ?? [],
                             ambiguous: summary?.ambiguous ?? [])
        } catch {
            // A run that skips files and then hard-aborts (e.g. a genuine
            // I/O failure) must still report those skips, not just the abort
            // (task 14, finding 4) -- best-effort, since if the journal
            // itself can't be read there's nothing left to report beyond the
            // error.
            let summary = try? Executor.runSummary(journalURL: journalURL)
            return .failure(message: "Stopped: \(error.localizedDescription) Every move made so far is recorded, "
                                + "so you can resume or undo it from Previous Runs.",
                             completed: summary?.reportedMovedCount ?? 0,
                             skipped: summary?.skipped ?? [],
                             ambiguous: summary?.ambiguous ?? [])
        }
    }

    /// Reverses everything currently in effect for `journalURL`, whether
    /// that journal's run was fully applied or only partly finished. Has no
    /// progress to report — `Executor.undo`'s signature doesn't offer one —
    /// so a caller showing this to the user must use an indeterminate
    /// indicator, not a fabricated percentage.
    static func undo(journalURL: URL) -> Result<Int, Error> {
        Result { try Executor.undo(journalURL: journalURL) }
    }
}
