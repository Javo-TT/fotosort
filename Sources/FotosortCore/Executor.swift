import Foundation

public enum ExecutorError: LocalizedError, Equatable, Sendable {
    /// The apply run was stopped by the user (via the `isCancelled` closure
    /// passed to `Executor.apply`) at a clean move boundary -- never
    /// mid-move. Not a failure of the plan or the filesystem: everything
    /// completed before the stop is fully journaled and safe, and the
    /// remaining moves are simply outstanding, exactly as if the process had
    /// been interrupted any other way (I6). A caller distinguishes this from
    /// a genuine I/O failure only to phrase a friendlier message; the
    /// recovery story (Resume picks up where it left off) is identical.
    case cancelled
    /// The folder this run created for its files is gone: the drive was
    /// unplugged. Every remaining source would read as missing too, so the
    /// run stops with its moves outstanding instead of skipping them all.
    case volumeUnavailable
    /// `undo` put back what it could, but some files could not be moved.
    case undoIncomplete(restored: Int, failed: Int, firstFailure: String)

    public var errorDescription: String? {
        switch self {
        case .cancelled:
            return "The run was cancelled."
        case .volumeUnavailable:
            return "The library's drive is no longer available. Reconnect it."
        case .undoIncomplete(let restored, let failed, let firstFailure):
            return "Restored \(restored) file\(restored == 1 ? "" : "s"), but \(failed) could not be moved back. "
                + "Fix the cause and undo again. First problem: \(firstFailure)"
        }
    }
}

/// Performs the planned moves. This type never deletes a file: `moveItem` is
/// the only filesystem mutation it performs. AppleDouble `._` companions are
/// not carried along implicitly by that call — `FileGrouper` groups each `._`
/// file with its parent and `Planner` emits a separate `PlannedMove` for it,
/// so companions move because they get their own explicit move, not as a
/// side effect of moving the primary file.
public struct Executor {
    private let journal: Journal
    private let fileManager: FileManager

    public init(journal: Journal, fileManager: FileManager = .default) {
        self.journal = journal
        self.fileManager = fileManager
    }

    public func apply(_ moves: [PlannedMove], isCancelled: () -> Bool = { false },
                       progress: (Int) -> Void) throws {
        // Order moves so a "vacating" move -- one whose `from` is the `to` of
        // some other move in this same batch -- always runs before the move
        // that wants to occupy that slot (C1, Case A: a source folder that
        // sorts ahead of the year/month/camera tree, e.g. `100_MSDCF` or
        // `!archive`, claims a destination a file already sitting there gets
        // displaced from). Falls back to plain destination-folder order
        // otherwise: exFAT has no directory index, so locality still matters
        // for everything not involved in such a dependency.
        let ordered = Self.topologicallyOrdered(moves)
        try journal.recordIntents(ordered)

        for folder in Set(ordered.map { $0.to.deletingLastPathComponent() }) {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        var completed = 0
        for move in ordered {
            if isCancelled() {
                throw ExecutorError.cancelled
            }
            guard fileManager.fileExists(atPath: move.from.path) else {
                guard fileManager.fileExists(atPath: move.to.deletingLastPathComponent().path) else {
                    throw ExecutorError.volumeUnavailable
                }
                // A vanished source no longer aborts the whole run (task 11,
                // finding 3): across hundreds of thousands of moves, one
                // transient missing file -- e.g. an OS-generated AppleDouble
                // sidecar on exFAT that exists at scan time and is gone again a
                // moment later, see ExFATTests -- must not cost the user every
                // remaining move. It's still journaled as `.skipped`, paired
                // with the `.intent` already recorded for it, so it stays
                // visible and retryable rather than silently vanishing from the
                // record; see `skippedMoves(journalURL:)`.
                try journal.recordSkipped(id: move.id, reason: "source missing at apply time")
                continue
            }
            guard !fileManager.fileExists(atPath: move.to.path) else {
                // C1, fix 2: an occupied destination no longer aborts the
                // whole run, for exactly the same reason a vanished source
                // doesn't. The topological reorder above already resolves
                // the common shape (a displaced in-place file) so this
                // should rarely fire in practice, but it remains the safety
                // net for whatever the reorder can't resolve (a genuine
                // cycle -- see `topologicallyOrdered` -- or a destination
                // occupied by something the plan never accounted for at
                // all). The existing destination-existence guard above still
                // prevents any overwrite either way: this is a skip, never a
                // silent clobber.
                try journal.recordSkipped(id: move.id, reason: "destination already occupied: \(move.to.path)")
                continue
            }

            do {
                try fileManager.moveItem(at: move.from, to: move.to)
            } catch let error as CocoaError where error.code == .fileWriteNoPermission {
                // One file macOS won't let go of, usually locked in Finder.
                // Stopping here would stop every resume at the same file.
                // Other errors (disk full, read-only volume) would hit every
                // move, so those still end the run.
                try journal.recordSkipped(id: move.id, reason: "locked, or no permission to move it")
                continue
            }
            try journal.recordDone(id: move.id)

            completed += 1
            progress(completed)
        }
    }

    static func topologicallyOrdered(_ moves: [PlannedMove]) -> [PlannedMove] {
        let base = moves.sorted { $0.to.deletingLastPathComponent().path
                                 < $1.to.deletingLastPathComponent().path }
        guard base.count > 1 else { return base }

        // `from` is unique per plan (each source file has exactly one
        // move), so this map is safe to build without one entry silently
        // overwriting another.
        var indexByFromPath: [String: Int] = [:]
        indexByFromPath.reserveCapacity(base.count)
        for (index, move) in base.enumerated() {
            indexByFromPath[move.from.path.lowercased()] = index
        }

        var adjacency: [Int: [Int]] = [:]
        var inDegree = [Int](repeating: 0, count: base.count)
        for (afterIndex, move) in base.enumerated() {
            let key = move.to.path.lowercased()
            guard let beforeIndex = indexByFromPath[key], beforeIndex != afterIndex else { continue }
            adjacency[beforeIndex, default: []].append(afterIndex)
            inDegree[afterIndex] += 1
        }

        guard !adjacency.isEmpty else { return base }

        var queue = (0..<base.count).filter { inDegree[$0] == 0 }
        var head = 0
        var order: [Int] = []
        order.reserveCapacity(base.count)
        while head < queue.count {
            let node = queue[head]; head += 1
            order.append(node)
            for next in adjacency[node] ?? [] {
                inDegree[next] -= 1
                if inDegree[next] == 0 { queue.append(next) }
            }
        }

        guard order.count < base.count else { return order.map { base[$0] } }

        // A cycle: some nodes never reached in-degree zero. Append them in
        // their original base order rather than hang or drop them -- see the
        // doc comment above.
        let ordered = Set(order)
        let leftover = (0..<base.count).filter { !ordered.contains($0) }
        return (order + leftover).map { base[$0] }
    }

    // MARK: - Crash recovery reconciliation
    //
    // Two journal shapes are ambiguous on their own, for the same reason: a
    // record can be written non-atomically with respect to the `moveItem` it
    // describes, so the record can lag what's actually on disk.
    //
    // - An `.intent` with no matching `.done` might mean the move never started,
    //   or that it completed and the process died (or hit an I/O failure) in the
    //   gap before `recordDone` could be durably written — task-10 finding 1.
    // - A `.done` with no matching `.undone` might mean the move still stands, or
    //   that `Executor.undo` reversed it and the process died in the gap between
    //   `moveItem` succeeding and `recordUndone` being durably written — the
    //   regression this fix closes. `undo`'s move-then-journal sequence is the
    //   same two-step shape as `apply`'s, so it inherits the same failure mode.
    //
    // The journal alone can't tell these apart in either case, but the
    // filesystem can: if the file sits at the destination and not the source, the
    // move stands; if it's back at the source and not the destination, it doesn't
    // (never attempted, or reversed). Only when neither or both are present is it
    // truly unknown, and that case is surfaced rather than guessed at. Both
    // journal shapes are resolved by the same probe below rather than two
    // parallel ones.

    // A journal is an ordered log, not a set of facts keyed by move id: the
    // same id can legitimately appear more than once, because a `.skipped` (or,
    // in principle, a `.done`-then-`.undone`) move is retryable, and a retry
    // through the same journal appends a fresh `.intent` for that id rather
    // than reusing the old one. So every reader below is occurrence-aware: it
    // asks "what is the most recent attempt for this id, and how did *that one*
    // resolve" rather than "what states have ever been recorded for this id" —
    // the latter is what silently made a retried move unreconcilable forever
    // (a stale `.skipped` from attempt 1 would keep excluding attempt 2 from
    // the filesystem probe) and crashed `skippedMoves` outright the moment any
    // id had two `.intent` lines (`Dictionary(uniqueKeysWithValues:)` traps on
    // a duplicate key). Nothing below builds a dictionary that assumes ids are
    // unique. The "most recent attempt per id" rule itself lives on `Journal`
    // (`Journal.Attempt` / `Journal.latestAttempts`) so `Journal.status` — which
    // has no filesystem to probe — applies the exact same rule rather than a
    // second implementation that could drift from this one.

    private typealias Attempt = Journal.Attempt

    private struct Reconciliation {
        /// Move ids whose most recent attempt the filesystem confirms is
        /// currently sitting at its destination, keyed to that attempt's
        /// `.intent` (for its `from`/`to`, and its journal position so `undo`
        /// can reverse in a stable order).
        var effectivelyDone: [UUID: Attempt]
        /// Most-recent-attempt `.intent` entries the filesystem cannot resolve
        /// either way.
        var ambiguous: [JournalEntry]
        /// Most-recent-attempt `.intent` entries that are genuinely
        /// outstanding: never attempted (or reversed by something other than
        /// `Executor.undo`), confirmed by the filesystem probe. Distinct from
        /// `skipped`/`undone` below -- those two are *also* not currently in
        /// effect, but for reasons the journal already records outright, with
        /// no probe needed. Exists (task 14, findings 1-3) so a caller can
        /// tell "a crash-stranded move that resuming can still finish" apart
        /// from "a skip that resuming will just re-skip" or "a move the user
        /// deliberately reversed" -- `remaining`/`undo` don't need this split
        /// (they treat all three as equally retryable/reversible, unchanged
        /// from before this addition), but honest run-level reporting does.
        var pending: [JournalEntry]
        /// Most-recent-attempt `.intent` entries whose latest outcome is
        /// `.skipped` -- never touched by the filesystem probe (see below).
        var skipped: [JournalEntry]
        /// Most-recent-attempt `.intent` entries whose latest outcome is
        /// `.undone` -- never touched by the filesystem probe (see below).
        var undone: [JournalEntry]
        /// Ids of latest attempts whose recorded outcome is `.done`,
        /// regardless of what the filesystem probe above concludes for that
        /// attempt (task 14, round 3, finding 4). A `.done` record is only
        /// ever written by `Executor.apply` right after its `moveItem`
        /// already succeeded, so it is a fact about what the executor did --
        /// unlike `effectivelyDone`, it needs no `fileExists` call to be
        /// true, and so stays honest even when the volume that received the
        /// move is no longer mounted (every `fileExists` on it then reads
        /// `false` for both `from` and `to`, which would otherwise make a
        /// run that genuinely moved 143,000 files read as "0 moved"). Exists
        /// alongside `effectivelyDone`, not instead of it: that field is
        /// still exactly right for deciding what `undo` can currently
        /// reverse, which does require the volume to answer truthfully. Kept
        /// as a set of ids, not just a count, because `runSummary` (task 14,
        /// round 4, finding C) needs to intersect it against `ambiguous` to
        /// build the honest "moved" total -- a done-recorded id the
        /// filesystem now shows back at `from` (i.e. also in `pending`, e.g.
        /// reversed by hand outside `Executor.undo`) must not be counted as
        /// both moved and outstanding.
        var doneIDs: Set<UUID>
    }

    private static func reconcile(_ entries: [JournalEntry], fileManager: FileManager) -> Reconciliation {
        let attempts = Journal.latestAttempts(entries).values.sorted { $0.index < $1.index }

        var effectivelyDone: [UUID: Attempt] = [:]
        var ambiguous: [JournalEntry] = []
        var pending: [JournalEntry] = []
        var skipped: [JournalEntry] = []
        var undone: [JournalEntry] = []
        var doneIDs: Set<UUID> = []

        // One move's old slot is often another's new one (`x_2` -> `x_1`
        // while `x_3` -> `x_2`), so "something is at this path" is only
        // evidence about a move if that something is its own file. Probe
        // every path once, then discount the ones a neighbour accounts for.
        var atFrom = [Bool](repeating: false, count: attempts.count)
        var atTo = atFrom
        var byFrom: [String: Int] = [:]
        var byTo: [String: Int] = [:]
        for (i, attempt) in attempts.enumerated() {
            guard let from = attempt.intent.from?.path, let to = attempt.intent.to?.path else { continue }
            atFrom[i] = fileManager.fileExists(atPath: from)
            atTo[i] = fileManager.fileExists(atPath: to)
            byFrom[from.lowercased()] = i
            if attempt.outcome == nil || attempt.outcome?.state == .done { byTo[to.lowercased()] = i }
        }
        let fromNeighbour = attempts.map { a in a.intent.from.flatMap { byTo[$0.path.lowercased()] } }
        let toNeighbour = attempts.map { a in a.intent.to.flatMap { byFrom[$0.path.lowercased()] } }
        /// Moves whose file has arrived at `to`: `from` is empty, or refilled
        /// by a neighbour that has itself arrived.
        let arrived = settled(near: atTo, far: atFrom, next: fromNeighbour)
        /// Moves whose file is still at `from`: `to` is empty, or not yet
        /// vacated by a neighbour that is itself still waiting.
        let waiting = settled(near: atFrom, far: atTo, next: toNeighbour)

        for (i, attempt) in attempts.enumerated() {
            switch attempt.outcome?.state {
            case .undone:
                // Trusted outright: `recordUndone` is only ever written after
                // its `moveItem` has already succeeded, so its presence is
                // proof the file is back at `from`, not just a claim.
                undone.append(attempt.intent)
            case .skipped:
                // Never moved at all -- `apply` recorded the intent then
                // bailed out before touching the filesystem (task 11, finding
                // 3). Excluded from the probe for the same reason `.undone`
                // is: the filesystem state for it (absent at both `from` and
                // `to`, ordinarily) would otherwise misread as ambiguous
                // rather than as "never attempted".
                skipped.append(attempt.intent)
            case .done, nil:
                // Either recorded done, or still just an open intent -- both
                // need the filesystem probe, since `.done` can lag or predate
                // reality the same way an unresolved intent can (see the
                // block comment above `Reconciliation`).
                guard attempt.intent.from != nil, attempt.intent.to != nil else { continue }
                if attempt.outcome?.state == .done { doneIDs.insert(attempt.intent.id) }
                let atDestination = atTo[i] && !(toNeighbour[i].map { $0 != i && waiting[$0] } ?? false)
                let atSource = atFrom[i]
                    && !(atDestination && fromNeighbour[i].map { $0 != i && arrived[$0] } ?? false)
                switch (atSource, atDestination) {
                case (false, true):
                    // Not at the source, present at the destination: the move
                    // stands, whether or not `.done` was ever durably recorded.
                    effectivelyDone[attempt.intent.id] = attempt
                case (true, false):
                    // Back at the source, nothing at the destination: never
                    // attempted, or already reversed outside of `Executor.undo`.
                    pending.append(attempt.intent)
                case (true, true), (false, false):
                    // Can't tell — don't guess, don't act, surface it instead.
                    ambiguous.append(attempt.intent)
                }
            case .intent:
                break // unreachable: an outcome is never itself an `.intent`.
            case .dismissed, .libraryRoot:
                break // unreachable: never attached as an outcome -- see Journal.latestAttempts.
            }
        }
        return Reconciliation(effectivelyDone: effectivelyDone, ambiguous: ambiguous,
                               pending: pending, skipped: skipped, undone: undone,
                               doneIDs: doneIDs)
    }

    /// For each move: is something at `near`, and is `far` empty or holding
    /// the file of a `next` move for which the same is true? Follows chains
    /// iteratively with every answer kept, so a long one (a renumbered burst)
    /// stays linear and can't overflow the stack.
    private static func settled(near: [Bool], far: [Bool], next: [Int?]) -> [Bool] {
        var answers = [Bool?](repeating: nil, count: near.count)
        for start in near.indices where answers[start] == nil {
            var path: [Int] = []
            var i = start
            var answer: Bool
            while true {
                if let known = answers[i] { answer = known; break }
                answers[i] = false // a cycle (a true swap) settles nothing
                path.append(i)
                if !near[i] { answer = false; break }
                if !far[i] { answer = true; break }
                guard let following = next[i] else { answer = false; break }
                i = following
            }
            for index in path { answers[index] = answer }
        }
        return answers.map { $0 ?? false }
    }

    /// Unmatched `.intent` entries whose filesystem state doesn't resolve whether
    /// the move happened (both `from` and `to` exist, or neither does). Neither
    /// `undo` nor `remaining` acts on these; call this to find out about them so
    /// they can be surfaced to the user instead of silently dropped.
    public static func ambiguousEntries(journalURL: URL, fileManager: FileManager = .default) throws -> [JournalEntry] {
        let entries = try Journal.read(url: journalURL)
        return ambiguousEntries(entries: entries, fileManager: fileManager)
    }

    /// Same as `ambiguousEntries(journalURL:)`, over already-decoded entries
    /// -- see `runSummary(journalURL:)`, which needs this and `skippedMoves`
    /// together and reads the journal only once to get both (task 14,
    /// finding 5).
    private static func ambiguousEntries(entries: [JournalEntry], fileManager: FileManager) -> [JournalEntry] {
        reconcile(entries, fileManager: fileManager).ambiguous
    }

    /// One planned move `apply` chose to skip rather than perform, together
    /// with why. `apply`'s signature stays `throws` with no return so existing
    /// callers are unaffected (task 11, finding 3); a caller that cares reads
    /// this back from the same journal afterward -- mirrors `ambiguousEntries`.
    public struct SkippedMove: Sendable, Equatable {
        public let id: UUID
        public let from: URL
        public let to: URL
        public let reason: String
    }

    /// Moves whose *most recent* attempt was skipped, most recent journal
    /// last. A move skipped once and then successfully retried through the
    /// same journal is not reported here — its latest attempt is `.done`, not
    /// `.skipped` — matching `remaining`/`reconcile`'s "latest attempt wins"
    /// reading of the log. A `.skipped` entry only carries an id and a reason;
    /// its `from`/`to` are read off the matching `.intent` entry `apply`
    /// always records right before it.
    public static func skippedMoves(journalURL: URL) throws -> [SkippedMove] {
        skippedMoves(entries: try Journal.read(url: journalURL))
    }

    /// Same as `skippedMoves(journalURL:)`, over already-decoded entries --
    /// see `runSummary(journalURL:)`.
    private static func skippedMoves(entries: [JournalEntry]) -> [SkippedMove] {
        let attempts = Journal.latestAttempts(entries).values.sorted { $0.index < $1.index }
        return attempts.compactMap { attempt -> SkippedMove? in
            guard let outcome = attempt.outcome, outcome.state == .skipped,
                  let from = attempt.intent.from, let to = attempt.intent.to
            else { return nil }
            return SkippedMove(id: attempt.intent.id, from: from, to: to, reason: outcome.reason ?? "unknown")
        }
    }

    // MARK: - Run-level summary (task 14, findings 1-3)
    //
    // `PreviousRun`'s *display* used to be derived from `Journal.status`
    // (journal-only) while its *actions* (`remaining`/`undo`, above) were
    // always filesystem-reconciled -- the two could and did disagree (see the
    // task-14 brief). `runSummary` is the single, filesystem-reconciled
    // source of truth for both: it's built from the exact same `reconcile`
    // pass `remaining`/`undo` use, so a run's reported counts and offered
    // buttons can never again describe a different reality than what those
    // two functions would actually do.

    /// A previous run's classification, precise enough to decide which
    /// buttons a recovery UI may honestly offer.
    public enum Classification: Sendable, Equatable {
        /// At least one move is genuinely outstanding -- never attempted, or
        /// reversed by something other than `Executor.undo` -- so `remaining`
        /// has real work left and Resume can make progress.
        case interrupted
        /// Nothing is genuinely outstanding (no `pending`), but at least one
        /// move's latest attempt can't be resolved either way by the
        /// filesystem probe. Checked before `.finishedWithSkips`/`.undone`/
        /// `.clean` precisely so an ambiguity is never buried under one of
        /// those (task 14, round 3, finding 1): the textbook shape on this
        /// drive is a skipped `._` sidecar *and* an ambiguous one in the same
        /// run, and a run in this state must never be reachable through a
        /// one-click Dismiss. Also reached whenever the library volume isn't
        /// mounted while reconciling *any* past run -- every `.done`/open
        /// intent then reads `(false, false)`, i.e. ambiguous -- so the
        /// message this drives should say so, not describe phantom
        /// "outstanding" work `outstandingCount` (0 here) would contradict.
        case needsAttention
        /// Nothing is genuinely outstanding or ambiguous, but at least one
        /// move's latest attempt was skipped and never successfully retried.
        /// Terminal: the only way this becomes non-empty is a fresh attempt
        /// for that id through the same journal, and `remaining`/Resume
        /// already offers that -- but re-running Resume alone won't converge
        /// if the source is durably gone, so this is reported (and
        /// dismissible) rather than offered as ordinary unfinished work.
        case finishedWithSkips
        /// Nothing is genuinely outstanding or ambiguous, and at least one
        /// move was reversed by `Executor.undo`. The user did this on
        /// purpose -- unlike `.interrupted`, this must never be described as
        /// "did not finish cleanly", and re-applying must not be the default
        /// action. `completedCount` can still be nonzero here: `Executor.undo`
        /// silently leaves a move alone if its `from` already exists when it
        /// gets to it (task 14, round 3, finding 5) -- e.g. a recreated
        /// AppleDouble sidecar -- so a run can be *partially* undone with no
        /// error at all. A caller must describe that honestly (some moves
        /// reversed, some still standing), never as "nothing from it is
        /// currently in effect".
        case undone
        /// Nothing is genuinely outstanding, ambiguous, skipped-and-stuck, or
        /// undone. Most often reached for a run whose journal-only view
        /// looked incomplete -- e.g. the archetypal crash shape where a move
        /// succeeded but `recordDone` never landed, so the cheap, journal-only
        /// pass in `ApplyEngine.findPreviousRuns` still flags it -- but the
        /// filesystem confirms every move that was ever attempted is
        /// currently in effect. `completedCount` can still be greater than
        /// zero here, and `Executor.undo` can still reverse it, which is
        /// exactly the case task 14's finding 3 requires stay honestly
        /// offered rather than hidden: a caller must not treat `.clean` as
        /// "nothing to show".
        case clean
    }

    /// A previous run's filesystem-reconciled counts, skip/ambiguity detail,
    /// and classification -- everything a recovery UI needs to both display
    /// a run honestly and decide which actions to offer for it.
    public struct RunSummary: Sendable, Equatable {
        /// Filesystem-confirmed count of moves currently standing at their
        /// destination -- i.e. what `Executor.undo` could reverse right now.
        /// Requires the volume to answer `fileExists` truthfully; see
        /// `movedCount` for the count that doesn't.
        public let completedCount: Int
        /// The journal's own count of moves the executor actually performed
        /// -- a `.done` record for that move's latest attempt -- regardless
        /// of whether the filesystem can currently confirm it (task 14,
        /// round 3, finding 4). Kept as the volume-vanished floor: it never
        /// collapses to zero just because the library volume is unplugged,
        /// but it can also *overcount* -- it still includes an id the
        /// filesystem now shows reversed by hand outside `Executor.undo`
        /// (i.e. also present in `pending`), since a `.done` record alone
        /// can't tell that apart from a move that still stands. Not the
        /// right value to show a user (see `reportedMovedCount`); kept
        /// public only because it's an honest, cheaply-explained fact in its
        /// own right, and because `movedCountStaysHonestWhenTheLibraryVolumeVanishesMidRun`
        /// pins its exact volume-vanished behaviour.
        public let movedCount: Int
        /// The count to actually show a user as "moved" (task 14, round 4,
        /// finding C): the union of `completedCount` (filesystem-confirmed
        /// present) and the done-recorded ids the filesystem could not
        /// resolve either way (`ambiguous`) -- e.g. a volume that vanished
        /// mid-run, or a recreated `._` sidecar alongside a genuine move.
        /// Deliberately *excludes* a done-recorded id the filesystem
        /// actively shows back at `from` (i.e. in `pending`, reversed by
        /// hand outside `Executor.undo`): that id is outstanding, not moved,
        /// and must never be counted as both in the same summary. Fixes
        /// three dishonest readings `movedCount` alone produced: an
        /// undercount on `.clean` when a move's `.done` record never landed
        /// but the filesystem confirms it standing; a same-N-moved-and-N-
        /// remaining double count on `.interrupted` when a done move was
        /// reversed outside `undo`; and an "99 of 100 moved" headline next
        /// to "every planned move completed" after a resume.
        public let reportedMovedCount: Int
        /// Moves genuinely outstanding -- see `Classification.interrupted`.
        /// Excludes skipped and undone moves, unlike `Journal.status`'s
        /// `outstandingMoves`, which lumps all three together.
        public let outstandingCount: Int
        /// Count of moves whose latest attempt was reversed by
        /// `Executor.undo`. Together with `completedCount`, distinguishes a
        /// fully undone run (`completedCount == 0`) from a partially undone
        /// one (`completedCount > 0 && undoneCount > 0`) -- see
        /// `Classification.undone`.
        public let undoneCount: Int
        public let skipped: [SkippedMove]
        public let ambiguous: [JournalEntry]
        public let classification: Classification
    }

    /// Reconciles `journalURL` against the filesystem once and classifies
    /// the whole run from the result. This is the expensive path (up to two
    /// `fileExists` calls per attempt) that `ApplyEngine.findPreviousRuns`'s
    /// cheap, journal-only launch-time pass deliberately avoids running for
    /// every journal on every launch (task 14, finding 5) -- call this only
    /// for a run the user has actually selected or acted on.
    public static func runSummary(journalURL: URL, fileManager: FileManager = .default) throws -> RunSummary {
        let entries = try Journal.read(url: journalURL)
        let reconciliation = reconcile(entries, fileManager: fileManager)
        let skipped = skippedMoves(entries: entries)

        // Priority order matters and is the whole fix (task 14, round 3):
        // pending work always wins (there's real progress Resume can make);
        // otherwise an unresolved ambiguity always wins next, so it is never
        // buried under a dismissible classification just because a skip or
        // an undo also happened in the same run; only once neither of those
        // applies do skipped/undone/clean get a look, in that order.
        let classification: Classification
        if !reconciliation.pending.isEmpty {
            classification = .interrupted
        } else if !reconciliation.ambiguous.isEmpty {
            classification = .needsAttention
        } else if !reconciliation.undone.isEmpty {
            classification = .undone
        } else if !skipped.isEmpty {
            classification = .finishedWithSkips
        } else {
            classification = .clean
        }

        // Union of "filesystem confirms it standing" and "journal recorded
        // it done and the filesystem hasn't disproven that" -- see
        // `RunSummary.reportedMovedCount`. `doneIDs` only ever lands in
        // `effectivelyDone`, `pending`, or `ambiguous` (it's a subset of
        // ids that went through the `.done, nil` probe above), so
        // intersecting it with `ambiguous` picks up exactly the done-but-
        // unresolvable ids without double-counting anything already in
        // `effectivelyDone`, and without pulling in anything from `pending`.
        let ambiguousIDs = Set(reconciliation.ambiguous.map(\.id))
        let reportedMovedCount = reconciliation.effectivelyDone.count
            + reconciliation.doneIDs.intersection(ambiguousIDs).count

        return RunSummary(completedCount: reconciliation.effectivelyDone.count,
                           movedCount: reconciliation.doneIDs.count,
                           reportedMovedCount: reportedMovedCount,
                           outstandingCount: reconciliation.pending.count,
                           undoneCount: reconciliation.undone.count,
                           skipped: skipped,
                           ambiguous: reconciliation.ambiguous,
                           classification: classification)
    }

    /// Moves not yet effectively completed, per the journal reconciled against the
    /// filesystem (see `reconcile`). Excludes moves the filesystem confirms already
    /// happened, and excludes ambiguous ones rather than blindly re-offering them.
    public static func remaining(_ moves: [PlannedMove], journalURL: URL,
                                  fileManager: FileManager = .default) throws -> [PlannedMove] {
        let entries = try Journal.read(url: journalURL)
        let reconciliation = reconcile(entries, fileManager: fileManager)
        let ambiguousIDs = Set(reconciliation.ambiguous.map(\.id))
        return moves.filter { !reconciliation.effectivelyDone.keys.contains($0.id) && !ambiguousIDs.contains($0.id) }
    }

    /// Replays the journal backwards, reconciled against the filesystem (see
    /// `reconcile`), and records a `.undone` entry for each move it reverses so the
    /// journal keeps telling the truth about what's currently on disk. Returns the
    /// number of files restored. A file that can't be moved back (locked, say)
    /// doesn't stop the rest: `ExecutorError.undoIncomplete` reports it at the
    /// end, and undoing again retries just those.
    ///
    /// The journal handle used to write those `.undone` records is opened lazily,
    /// on the first reversal actually performed — `Journal.init` creates the file
    /// (and its parent directories) if absent, and a read-only call against a
    /// journal path that doesn't exist, or one with nothing left to reverse, must
    /// not leave a stray empty journal file behind.
    @discardableResult
    public static func undo(journalURL: URL, fileManager: FileManager = .default) throws -> Int {
        let entries = try Journal.read(url: journalURL)
        let reconciliation = reconcile(entries, fileManager: fileManager)
        var journal: Journal?

        // `effectivelyDone` already holds exactly one attempt per id -- the
        // most recent one, the only one that can possibly still be standing.
        // Reversing in descending journal order (rather than iterating raw
        // entries and filtering by id, the pre-fix approach) means an older,
        // superseded `.intent` for the same id -- e.g. from an attempt that
        // was skipped and later retried -- is never visited at all, instead of
        // being visited and merely no-op'd by the guards below.
        let toReverse = reconciliation.effectivelyDone.values.sorted { $0.index > $1.index }

        var restored = 0
        var failures: [String] = []
        for attempt in toReverse {
            let entry = attempt.intent
            guard let from = entry.from, let to = entry.to else { continue }
            guard fileManager.fileExists(atPath: to.path) else { continue }
            guard !fileManager.fileExists(atPath: from.path) else { continue }

            do {
                try fileManager.createDirectory(at: from.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
                try fileManager.moveItem(at: to, to: from)
            } catch {
                failures.append("\(to.path): \(error.localizedDescription)")
                continue
            }

            let activeJournal = try journal ?? Journal(url: journalURL)
            journal = activeJournal
            try activeJournal.recordUndone(id: entry.id)

            restored += 1
        }
        if let first = failures.first {
            throw ExecutorError.undoIncomplete(restored: restored, failed: failures.count, firstFailure: first)
        }
        return restored
    }
}
