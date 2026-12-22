import AppKit
import Foundation
import SwiftUI
import FotosortCore

enum Phase: Equatable {
    case recovery
    case chooseFolder
    case scanning
    case review
    case applying
    case finished
}

private final class ApplyProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    private let minInterval: TimeInterval

    init(minInterval: TimeInterval) { self.minInterval = minInterval }

    /// True if enough time has passed since the last forwarded update to
    /// forward this one too, in which case the clock resets from here.
    func shouldForward(now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard now.timeIntervalSince(last) >= minInterval else { return false }
        last = now
        return true
    }
}

// ScanProgress, ScanCancellation, ScanOutcome, ScanGenerationGuard, and the
// scan loop itself live in ScanEngine.swift — pulled out of this
// SwiftUI/AppKit-bound model so they can be unit-tested directly.

@MainActor
@Observable
final class AppModel {
    var phase: Phase = .chooseFolder
    var libraryRoot: URL?
    var progress = ScanProgress()
    var moves: [PlannedMove] = []
    /// Bumped whenever `moves` is replaced by a new plan, so views rebuild
    /// even when a new layout happens to yield the same move count.
    var planGeneration = 0
    /// Remembered across launches. Changing either re-plans from `planInput`.
    var layout = Layout(
        folders: FolderStyle(rawValue: UserDefaults.standard.string(forKey: "layout.folders") ?? "") ?? .yearMonthCamera,
        names: NameStyle(rawValue: UserDefaults.standard.string(forKey: "layout.names") ?? "") ?? .original
    ) {
        didSet {
            UserDefaults.standard.set(layout.folders.rawValue, forKey: "layout.folders")
            UserDefaults.standard.set(layout.names.rawValue, forKey: "layout.names")
        }
    }
    var splitByType = UserDefaults.standard.bool(forKey: "splitByType") {
        didSet { UserDefaults.standard.set(splitByType, forKey: "splitByType") }
    }
    var isReplanning = false
    /// Advanced by every re-plan and by anything that abandons one, so a
    /// slow re-plan (hashing large videos) can't land on a later plan.
    private var replanGuard = ScanGenerationGuard()
    private var planInput: PlanInput?
    var applyProgress = 0
    var applyTotal = 0
    var applyStartedAt: Date?
    var applyStartProgress = 0
    var errorMessage: String?
    var isExFAT = false

    /// Set once, in `handleApplyOutcome`, when the run that produced the
    /// current `.finished` screen hit a hard abort (a genuine I/O failure, or
    /// a user-requested `cancelApply()`) rather than finishing (even with
    /// skips/ambiguities). Deliberately independent of `errorMessage`:
    /// `undo()`/`undoRun(_:)` clear `errorMessage` the moment they start (to
    /// drop *their own* stale banner), and reusing `errorMessage` here would
    /// let clicking "Undo Everything" right after a failed apply briefly
    /// flip the finished screen back to claiming a clean success before the
    /// undo itself has even run — exactly the false-success bug this flag
    /// exists to rule out. Reset only where a new apply run actually starts.
    var applyFailed = false

    /// Previous runs found on launch whose journal shows the run did not
    /// cleanly finish — see `ApplyEngine.findPreviousRuns`. Populated by
    /// `checkForPreviousRuns()`, never automatically in `init`, so plain
    /// `AppModel()` construction in tests never touches any filesystem. Each
    /// entry's `detail` starts `.unreconciled` (cheap, journal-only) and is
    /// only ever resolved against the filesystem by `reconcileRun(_:)`, once
    /// the user picks that specific run (task 14, finding 5).
    var previousRuns: [PreviousRun] = []
    /// Set by `checkForPreviousRuns()` when it finds runs worth surfacing
    /// but the phase has already moved past `.chooseFolder` (e.g. the user
    /// started a scan before the journal-only check finished). The result is
    /// never silently dropped (task 14, finding 5): `previousRuns` is always
    /// populated, and this flag makes the next return to plain folder choice
    /// — `cancelScan()`, `startOver()`, or a failed scan — route to the
    /// recovery screen instead, rather than requiring the user to somehow
    /// know to look.
    var recoveryPending = false
    /// Runs the user has permanently acknowledged (see `dismissRun(_:)`),
    /// kept reachable rather than forgotten -- the app never deletes a
    /// journal, and dismissing one must not quietly take Undo out of reach
    /// (task 14, round 3, finding 2). Empty and untouched until
    /// `loadDismissedRuns()` is called; unlike `previousRuns`, this is never
    /// populated automatically on launch, so a user who never asks to see it
    /// pays none of its cost.
    var dismissedRuns: [PreviousRun] = []
    /// True once `loadDismissedRuns()` has completed at least once, so the
    /// recovery screen can tell "no dismissed runs" apart from "haven't
    /// checked yet" and show a spinner only for the latter.
    var dismissedRunsLoaded = false
    /// True while an undo triggered from the recovery screen or the
    /// finished screen is in flight. `Executor.undo` has no progress
    /// callback, so this only ever drives an indeterminate spinner — never
    /// a fabricated percentage.
    var isUndoing = false
    /// Set after an undo completes, success or failure, so the recovery
    /// screen can show what happened without leaving `errorMessage` (used
    /// for genuine error banners elsewhere) doing double duty.
    var undoMessage: String?

    /// Moves `Executor.apply` recorded as skipped (source vanished at apply
    /// time) for the run that produced the current `.finished` screen —
    /// whether that run was a fresh apply or a resume. Never hidden: a run
    /// that skipped files and reports plain success would be exactly the
    /// dishonesty this project avoids elsewhere.
    var skippedMoves: [Executor.SkippedMove] = []
    /// Emptied source folders the finished run moved into `_archive/`.
    var archivedFolders = 0
    /// Entries from the current run's journal the filesystem could not
    /// resolve either way — see `Executor.ambiguousEntries`. Surfaced
    /// rather than silently folded into either "moved" or "skipped".
    var ambiguousMoves: [JournalEntry] = []

    /// The journal backing the run currently shown on the apply/finished
    /// screen — set by `startApply()`/`resume(_:)` before the background
    /// work starts, so `undo()` (called from the finished screen, possibly
    /// long after the apply Task itself has returned) always has the right
    /// journal to reverse.
    private var journalURL: URL?

    /// The cancellation flag for whichever apply/resume run is currently in
    /// flight (I6) — set fresh by `runApply(_:journalURL:libraryRoot:dependencies:)`
    /// before the background work starts, mirroring `cancellation` below for
    /// the scan side. `cancelApply()` flips it; `Executor.apply`'s loop
    /// checks it once per move, at a clean boundary, so the run stops
    /// without losing anything already done.
    private var applyCancellation: ApplyCancellation?

    /// Advanced by every `startScan()` and `cancelScan()`. A background
    /// scan's callbacks capture the token current when they were created and
    /// check it before touching model state, so a cancelled scan's
    /// late-arriving updates (the walk keeps running briefly after
    /// cancellation — see `cancelScan()`) are silently dropped instead of
    /// clobbering whatever came after.
    private var generationGuard = ScanGenerationGuard()
    private var cancellation: ScanCancellation?

    /// Test-only hook: called with a scan's generation token once its
    /// `onFinished` callback has been fully processed on the main actor —
    /// after `handleScanFinished` ran, if the generation guard judged it
    /// current, or after it was silently dropped, if not. Lets tests await
    /// a specific scan's real, asynchronous outcome deterministically
    /// (including a superseded scan's dropped one) instead of polling or
    /// sleeping. Never set outside of tests; nil is a no-op in the real app.
    #if DEBUG
    var testDidReceiveFinishCallback: ((Int) -> Void)?
    /// Same idea as `testDidReceiveFinishCallback`, for the apply/resume
    /// path: called once `handleApplyOutcome` has fully updated model state
    /// (`phase == .finished`, `applyProgress`, `skippedMoves`, etc). Lets
    /// tests await a real, asynchronous apply deterministically.
    var testDidFinishApply: (() -> Void)?
    /// Called once an undo Task (`undo()` or `undoRun(_:)`) has fully
    /// updated model state, success or failure.
    var testDidFinishUndo: (() -> Void)?
    /// Called once `checkForPreviousRuns()` has fully updated
    /// `previousRuns`/`phase` (or, if the phase moved on first, set
    /// `recoveryPending` instead).
    var testDidFinishRecoveryCheck: (() -> Void)?
    /// Called once `reconcileRun(_:)` has fully updated the matching run's
    /// `detail` (or removed it from `previousRuns`, for a run reconciliation
    /// finds nothing wrong with).
    var testDidFinishReconcile: (() -> Void)?
    /// Called once `dismissRun(_:)` has fully updated `previousRuns`.
    var testDidFinishDismiss: (() -> Void)?
    /// Called once `loadDismissedRuns()` has fully updated `dismissedRuns`.
    var testDidFinishLoadDismissed: (() -> Void)?
    #endif

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Library"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        libraryRoot = url
        isExFAT = Self.detectExFAT(at: url)
        startScan()
    }

    static func detectExFAT(at url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeTypeNameKey]))?
            .volumeTypeName?.lowercased().contains("exfat") ?? false
    }

    func startScan() {
        startScan(dependencies: ScanEngine.Dependencies())
    }

    /// The real entry point; `startScan()` is a thin call into this with
    /// production dependencies. Exists as a separate, non-private method so
    /// tests (`@testable import`) can inject a temp cache location, a fake
    /// metadata reader, and a zero update throttle — never the real
    /// `~/Library/Application Support/Fotosort/` cache or wall-clock-timed
    /// updates. Returns the generation token this scan was assigned, so
    /// tests can tell its callbacks apart from another scan's.
    @discardableResult
    func startScan(dependencies: ScanEngine.Dependencies) -> Int {
        guard let root = libraryRoot else { return 0 }
        abandonReplan()
        phase = .scanning
        progress = ScanProgress()
        errorMessage = nil

        let generation = generationGuard.advance()
        let cancellation = ScanCancellation()
        self.cancellation = cancellation

        // `self` crosses into the plain (non-actor) closures below. AppModel
        // is @MainActor-isolated, and the compiler accepts it as Sendable
        // because all of its mutable state is isolated to that actor — every
        // actual read or write of it happens inside `Task { @MainActor in
        // ... }`, i.e. only after hopping back onto the actor, never
        // concurrently with the scan thread itself.
        let model = self

        let onUpdate: @Sendable (ScanProgress) -> Void = { snapshot in
            Task { @MainActor in
                guard model.generationGuard.isCurrent(generation) else { return }
                model.progress = snapshot
            }
        }
        let onFinished: @Sendable (ScanOutcome) -> Void = { outcome in
            Task { @MainActor in
                if model.generationGuard.isCurrent(generation) {
                    model.handleScanFinished(outcome)
                }
                #if DEBUG
                model.testDidReceiveFinishCallback?(generation)
                #endif
            }
        }

        // A dedicated Thread, not Task.detached: MetadataReader.readVideo
        // blocks its calling thread on a DispatchSemaphore while it waits on
        // an AVFoundation async load. Doing that inside a Task would block a
        // thread of Swift's cooperative pool once per video, and this scan
        // can run for hours across a couple hundred thousand files — enough
        // to starve the pool the rest of the app (and AVFoundation's own
        // async machinery) depends on. A plain Thread has no such shared
        // budget to exhaust.
        let layout = layout, splitByType = splitByType
        let thread = Thread {
            ScanEngine.run(
                root: root,
                cancellation: cancellation,
                dependencies: dependencies,
                layout: layout,
                splitByType: splitByType,
                onUpdate: onUpdate,
                onFinished: onFinished
            )
        }
        thread.name = "com.fotosort.scan"
        thread.stackSize = 4 << 20
        thread.qualityOfService = .userInitiated
        thread.start()

        return generation
    }

    /// Stops the scan from the UI's point of view immediately: the screen
    /// returns to folder choice and nothing further it shows will change.
    ///
    /// The scan thread checks `cancellation` at every directory entry, so it
    /// ends once the file it is reading is done, instead of walking the rest
    /// of the drive in competition with the next scan. `generationGuard` is
    /// advanced so anything it posts in the meantime is ignored.
    func cancelScan() {
        cancellation?.cancel()
        generationGuard.advance()
        returnToChooseFolder()
    }

    /// Every place in the model that would otherwise unconditionally set
    /// `phase = .chooseFolder` routes through here instead, so a recovery
    /// result found while the user was mid-scan or mid-review
    /// (`recoveryPending`, set by `checkForPreviousRuns()`) is surfaced the
    /// next time the user is back at plain folder choice, instead of the
    /// user having no way to ever see it (task 14, finding 5).
    private func returnToChooseFolder() {
        if recoveryPending && !previousRuns.isEmpty {
            recoveryPending = false
            phase = .recovery
        } else {
            phase = .chooseFolder
        }
    }

    // MARK: - Crash recovery

    /// Looks for journals from past runs that did not cleanly finish and,
    /// if any are found, routes to the recovery screen instead of straight
    /// to folder choice. Called explicitly from the view layer on launch
    /// (never from `init`) so a plain `AppModel()` in tests never touches
    /// the filesystem unless a test calls this itself with an injected
    /// `dependencies.journalDirectory`.
    ///
    /// This runs a cheap, journal-only background read (see
    /// `ApplyEngine.findPreviousRuns`) that could in principle still be in
    /// flight if the user has already moved the app along -- e.g. started a
    /// scan before it finished. The result is never dropped just because of
    /// that (task 14, finding 5): `previousRuns` is always updated, and
    /// `phase` only jumps straight to `.recovery` if still at
    /// `.chooseFolder`; otherwise `recoveryPending` is set so
    /// `returnToChooseFolder()` shows it the next time the user is back
    /// there.
    func checkForPreviousRuns(dependencies: ApplyEngine.Dependencies = ApplyEngine.Dependencies()) {
        let model = self
        Task {
            let runs = await Task.detached(priority: .userInitiated) {
                ApplyEngine.findPreviousRuns(dependencies: dependencies)
            }.value
            // Never silently dropped, even if the user has already moved on
            // (task 14, finding 5) — see `returnToChooseFolder()`.
            model.previousRuns = runs
            if !runs.isEmpty {
                if model.phase == .chooseFolder {
                    model.phase = .recovery
                } else {
                    model.recoveryPending = true
                }
            }
            #if DEBUG
            model.testDidFinishRecoveryCheck?()
            #endif
        }
    }

    /// The user chose not to act on a found previous run right now. Nothing
    /// is deleted or reversed — the journal is untouched and will be found
    /// again by `checkForPreviousRuns()` on the next launch.
    func dismissRecovery() {
        recoveryPending = false
        phase = .chooseFolder
    }

    /// Opens the recovery screen on demand, independent of whether any
    /// undismissed run currently exists (task 14, round 4, finding A). The
    /// automatic path (`checkForPreviousRuns()`, run once at launch) only
    /// ever routes here when `findPreviousRuns` is non-empty, and that
    /// function excludes dismissed journals by design — so once every
    /// nagging run has been dismissed (the expected steady state, since
    /// dismissal exists precisely to stop the nag), nothing in the app could
    /// otherwise reach `RecoveryView` again, taking "Show Dismissed Runs"
    /// out of reach with it: no way left to list, reconcile, or undo a
    /// dismissed journal. This does no filesystem or journal work itself —
    /// `previousRuns` is whatever the last launch check (or a since-updated
    /// dismiss/undo) already left it as, and the recovery screen's own
    /// "Show Dismissed Runs" disclosure lazily loads `dismissedRuns` only
    /// once expanded — so opening this on demand never reintroduces the
    /// eager filesystem probing finding 5 eliminated from the launch path.
    func openRecovery() {
        recoveryPending = false
        phase = .recovery
    }

    /// The expensive, filesystem-reconciled check for one specific run —
    /// what `Executor.remaining`/`Executor.undo` would actually do to it
    /// right now. Called only when the user selects `run` on the recovery
    /// screen, never for every run up front (task 14, finding 5). Never
    /// removes the run even when it reconciles as `.clean`: that
    /// classification most often means the archetypal crash shape (a move
    /// succeeded but its `.done` record never landed), where
    /// `completedCount` can still be positive and `Executor.undo` can still
    /// reverse it — task 14, finding 3 is exactly that the recovery screen
    /// must not hide that just because nothing is outstanding.
    func reconcileRun(_ run: PreviousRun) {
        guard runExists(run.id) else { return }
        setDetail(for: run.id, to: .reconciling)
        let model = self
        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                Result { try ApplyEngine.reconcileRun(run) }
            }.value
            guard model.runExists(run.id) else {
                #if DEBUG
                model.testDidFinishReconcile?()
                #endif
                return
            }
            switch outcome {
            case .success(let summary):
                model.setDetail(for: run.id, to: .reconciled(summary))
            case .failure(let error):
                model.setDetail(for: run.id, to: .unreconciled)
                model.errorMessage = error.localizedDescription
            }
            #if DEBUG
            model.testDidFinishReconcile?()
            #endif
        }
    }

    /// True if `id` is currently tracked in either `previousRuns` or
    /// `dismissedRuns` -- `reconcileRun`/`undoRun` operate on whichever list
    /// actually holds the run, since a dismissed run reached through "Show
    /// Dismissed Runs" is just as real a target for both actions (task 14,
    /// round 3, finding 2) as one still on the nag list.
    private func runExists(_ id: URL) -> Bool {
        previousRuns.contains { $0.id == id } || dismissedRuns.contains { $0.id == id }
    }

    /// Updates `id`'s `detail` in whichever of `previousRuns`/`dismissedRuns`
    /// currently holds it (never both -- `findPreviousRuns` excludes
    /// dismissed runs by construction, so the two lists never overlap).
    private func setDetail(for id: URL, to detail: PreviousRun.Detail) {
        if let index = previousRuns.firstIndex(where: { $0.id == id }) {
            previousRuns[index].detail = detail
        }
        if let index = dismissedRuns.firstIndex(where: { $0.id == id }) {
            dismissedRuns[index].detail = detail
        }
    }

    /// Drops `id` from both lists -- used once an undo has actually
    /// resolved a run, wherever it currently lives.
    private func removeRun(_ id: URL) {
        previousRuns.removeAll { $0.id == id }
        dismissedRuns.removeAll { $0.id == id }
    }

    /// Loads every journal carrying a permanent dismissal marker (task 14,
    /// round 3, finding 2) so a dismissed run stays reachable -- and
    /// genuinely undoable -- through the recovery screen's "Show Dismissed
    /// Runs" disclosure, rather than disappearing the moment it's
    /// acknowledged. Cheap and journal-only, same reasoning as
    /// `checkForPreviousRuns()`; only ever called when the user actually
    /// asks to see this list.
    func loadDismissedRuns(dependencies: ApplyEngine.Dependencies = ApplyEngine.Dependencies()) {
        let model = self
        Task {
            let runs = await Task.detached(priority: .userInitiated) {
                ApplyEngine.findDismissedRuns(dependencies: dependencies)
            }.value
            model.dismissedRuns = runs
            model.dismissedRunsLoaded = true
            #if DEBUG
            model.testDidFinishLoadDismissed?()
            #endif
        }
    }

    /// Permanently acknowledges `run` (must already be reconciled as
    /// terminal -- see `PreviousRun.canDismiss`) so it stops resurfacing at
    /// every launch — see `ApplyEngine.dismissRun`. The app never deletes a
    /// journal, so this appends a marker to it rather than removing
    /// anything, and the run is never simply forgotten: it moves from
    /// `previousRuns` into `dismissedRuns` (immediately, if that list is
    /// already loaded, so the recovery screen never has to be told to
    /// refresh) rather than vanishing from the UI outright (task 14, round
    /// 3, finding 2).
    func dismissRun(_ run: PreviousRun) {
        let model = self
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ApplyEngine.dismissRun(run)
            }.value
            switch result {
            case .success:
                model.previousRuns.removeAll { $0.id == run.id }
                if model.dismissedRunsLoaded && !model.dismissedRuns.contains(where: { $0.id == run.id }) {
                    model.dismissedRuns.insert(run, at: 0)
                }
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
            #if DEBUG
            model.testDidFinishDismiss?()
            #endif
        }
    }

    /// Resumes `run`: reconstructs its outstanding moves straight from its
    /// own journal (no rescan needed — see `ApplyEngine.candidateMoves`)
    /// and applies them through the same `ApplyEngine.apply` path a fresh
    /// run uses, so the same filesystem reconciliation, journaling, and
    /// honest reporting all apply identically to a resume.
    func resume(_ run: PreviousRun, dependencies: ApplyEngine.Dependencies = ApplyEngine.Dependencies()) {
        errorMessage = nil
        applyFailed = false
        skippedMoves = []
        ambiguousMoves = []
        journalURL = run.journalURL

        // The finished screen's "Show in Finder" means this run's library.
        libraryRoot = run.libraryRoot
        guard let candidates = try? ApplyEngine.candidateMoves(for: run) else {
            errorMessage = "Could not read this run's journal — it may be corrupted."
            return
        }

        phase = .applying
        applyProgress = 0
        applyTotal = candidates.count
        // No `libraryRoot` here: this journal already has its own marker
        // from the run being resumed (see `ApplyEngine.apply`'s doc comment),
        // and `model.libraryRoot` may well be `nil` in this session anyway —
        // resume can be triggered straight from the recovery screen, before
        // the user has chosen any folder at all.
        runApply(candidates, journalURL: run.journalURL, libraryRoot: nil, dependencies: dependencies)
    }

    /// Reverses everything currently in effect for `run`'s journal. Used
    /// from the recovery screen, independent of the in-session apply/undo
    /// flow below (that one reverses `journalURL`, the run currently on
    /// screen; this one can reverse any past run the recovery scan found).
    func undoRun(_ run: PreviousRun) {
        isUndoing = true
        undoMessage = nil
        errorMessage = nil
        let model = self
        let url = run.journalURL
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ApplyEngine.undo(journalURL: url)
            }.value
            model.isUndoing = false
            switch result {
            case .success(let restored) where restored > 0:
                model.undoMessage = "Restored \(restored) file\(restored == 1 ? "" : "s") from \(url.lastPathComponent) to their original locations."
                model.removeRun(run.id)
            case .success:
                // Reachable when nothing in this journal is currently
                // standing at its destination -- e.g. the library volume is
                // unmounted, so every `fileExists` check reads false (task
                // 14, minor fix). Nothing was actually resolved, so the row
                // must not be removed, and the message must not read like a
                // (vacuous) success.
                model.undoMessage = "Nothing in \(url.lastPathComponent) needed restoring — is its library volume connected?"
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
            #if DEBUG
            model.testDidFinishUndo?()
            #endif
        }
    }

    // MARK: - Apply

    func startApply() {
        startApply(dependencies: ApplyEngine.Dependencies())
    }

    /// Stops the run currently shown on the apply screen at the next clean
    /// move boundary (I6). Safe by construction: `Executor.apply` only
    /// checks this between moves, never mid-move, so whatever has already
    /// happened is fully journaled and nothing in flight is lost. The run
    /// then reports through the ordinary `.failure` path with
    /// `ExecutorError.cancelled`, phrased by `ApplyEngine.apply` as a stop
    /// rather than an error, and its outstanding moves remain resumable
    /// exactly like any other interrupted run. A no-op if nothing is
    /// currently applying.
    func cancelApply() {
        applyCancellation?.cancel()
    }

    /// The real entry point; `startApply()` is a thin call into this with
    /// production dependencies (mirrors `startScan(dependencies:)`). Tests
    /// inject a temp `journalDirectory` here — never the real
    /// `~/Library/Application Support/Fotosort/`.
    func startApply(dependencies: ApplyEngine.Dependencies) {
        phase = .applying
        applyProgress = 0
        applyTotal = moves.count
        errorMessage = nil
        applyFailed = false
        skippedMoves = []
        ambiguousMoves = []

        let url = ApplyEngine.newJournalURL(dependencies)
        journalURL = url
        runApply(moves, journalURL: url, libraryRoot: libraryRoot, dependencies: dependencies)
    }

    private func runApply(_ moves: [PlannedMove], journalURL: URL, libraryRoot: URL?, dependencies: ApplyEngine.Dependencies) {
        let model = self
        let throttle = ApplyProgressThrottle(minInterval: 0.15)
        let cancellation = ApplyCancellation()
        applyCancellation = cancellation
        applyStartedAt = nil

        Task {
            let outcome = await Task.detached(priority: .userInitiated) {
                ApplyEngine.apply(moves, journalURL: journalURL, libraryRoot: libraryRoot, dependencies: dependencies,
                                   isCancelled: { cancellation.isCancelled }) { completed, total in
                    guard throttle.shouldForward() || completed == total else { return }
                    Task { @MainActor in
                        if model.applyStartedAt == nil {
                            model.applyStartedAt = Date()
                            model.applyStartProgress = completed
                        }
                        model.applyProgress = completed
                        model.applyTotal = total
                    }
                }
            }.value
            model.handleApplyOutcome(outcome)
            #if DEBUG
            model.testDidFinishApply?()
            #endif
        }
    }

    private func handleApplyOutcome(_ outcome: ApplyOutcome) {
        // Previous Runs is otherwise only filled at launch: drop the row a
        // resume just finished, and list a run that stopped partway.
        if let journalURL {
            removeRun(journalURL)
            if case .failure = outcome, FileManager.default.fileExists(atPath: journalURL.path) {
                previousRuns.insert(PreviousRun(journalURL: journalURL, libraryRoot: libraryRoot,
                                                detail: .unreconciled), at: 0)
            }
        }
        switch outcome {
        case .success(let completed, let archived, let skipped, let ambiguous):
            applyProgress = completed
            archivedFolders = archived
            skippedMoves = skipped
            ambiguousMoves = ambiguous
        case .failure(let message, let completed, let skipped, let ambiguous):
            // `completed` is the journal's own honest moved count at the
            // moment of the abort (task 14, minor fix; sourced from
            // `RunSummary.reportedMovedCount` since round 4, finding C) --
            // not whatever the progress throttle last forwarded, which
            // could be stale by however many moves
            // happened in the same throttle window as the failure, and not a
            // filesystem-reconciled count that would read as zero if the
            // volume disappeared mid-run. Skips and ambiguities are surfaced
            // here too (task 14, finding 4): a run that skips files and then
            // hard-aborts must still report those skips, not just the abort.
            errorMessage = message
            applyFailed = true
            applyProgress = completed
            archivedFolders = 0
            skippedMoves = skipped
            ambiguousMoves = ambiguous
        }
        phase = .finished
    }

    /// Reverses everything the run currently on the finished screen did —
    /// whether it was a fresh apply or a resume, both go through
    /// `startApply`/`resume` and so both set `journalURL` first.
    func undo() {
        guard let url = journalURL else { return }
        isUndoing = true
        undoMessage = nil
        errorMessage = nil
        let model = self
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                ApplyEngine.undo(journalURL: url)
            }.value
            model.isUndoing = false
            switch result {
            case .success(let restored) where restored > 0:
                model.undoMessage = "Restored \(restored) file\(restored == 1 ? "" : "s") to their original locations."
                model.removeRun(url)
            case .success:
                // Same honesty fix as `undoRun(_:)`: don't describe a no-op
                // (e.g. the library volume is unmounted) as if it restored
                // anything.
                model.undoMessage = "Nothing needed restoring — is the library volume connected?"
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
            #if DEBUG
            model.testDidFinishUndo?()
            #endif
        }
    }

    /// Rebuilds the plan for the current `layout`/`splitByType` from the
    /// last scan's results, off the main actor. No rescan: only colliding
    /// same-size files are read (to hash them). A result superseded by a
    /// newer choice is dropped.
    func replan() {
        guard let input = planInput, let root = libraryRoot else { return }
        let layout = layout, splitByType = splitByType
        isReplanning = true
        let token = replanGuard.advance()
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try Planner(classifier: Classifier(), libraryRoot: root, layout: layout, splitByType: splitByType)
                        .plan(groups: input.groups, metadata: input.metadata)
                }
            }.value
            guard replanGuard.isCurrent(token) else { return }
            isReplanning = false
            switch result {
            case .success(let newMoves):
                moves = newMoves
                planGeneration += 1
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    private func abandonReplan() {
        replanGuard.advance()
        isReplanning = false
    }

    func startOver() {
        abandonReplan()
        moves = []
        planInput = nil
        applyProgress = 0
        applyTotal = 0
        skippedMoves = []
        ambiguousMoves = []
        archivedFolders = 0
        journalURL = nil
        errorMessage = nil
        applyFailed = false
        undoMessage = nil
        returnToChooseFolder()
    }

    private func handleScanFinished(_ outcome: ScanOutcome) {
        switch outcome {
        case .success(let plannedMoves, let input):
            moves = plannedMoves
            planInput = input
            planGeneration += 1
            phase = .review
        case .cancelled:
            break
        case .failure(let message):
            errorMessage = message
            returnToChooseFolder()
        }
    }
}
