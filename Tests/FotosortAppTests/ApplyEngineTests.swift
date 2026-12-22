import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

private func move(_ root: URL, _ from: String, _ to: String) -> PlannedMove {
    PlannedMove(from: root.appending(path: from), to: root.appending(path: to),
                dateSource: .exif, resolution: .none)
}

/// `ApplyEngine.apply`'s progress closure is `@Sendable` (it crosses actor
/// boundaries in production via `Task.detached`), so a plain captured `var`
/// doesn't compile in a test either -- this locked box gives it somewhere
/// safe to accumulate calls. Calls in these tests are all synchronous and
/// sequential (no real concurrency), so the lock is just to satisfy the
/// compiler's Sendable check, not to guard against genuine races.
private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(Int, Int)] = []

    func record(_ done: Int, _ total: Int) {
        lock.lock(); defer { lock.unlock() }
        calls.append((done, total))
    }

    var all: [(Int, Int)] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }
}

/// `FileManager.enumerator(at:)` returns fully symlink-resolved paths (e.g.
/// `/private/var/...`), while `root.path` keeps `/var/...` unresolved — the
/// same standard Foundation quirk `Tests/FotosortCoreTests/ExecutorTests.swift`
/// works around. `URL.resolvingSymlinksInPath()` does *not* do this
/// resolution for `/tmp`/`/var` (Foundation deliberately special-cases them
/// back to their unresolved, "friendly" form), so a real `realpath` call is
/// what's actually needed here.
private func realPath(_ url: URL) -> String {
    var buffer = [Int8](repeating: 0, count: Int(PATH_MAX))
    guard realpath(url.path, &buffer) != nil else { return url.path }
    let length = buffer.firstIndex(of: 0) ?? buffer.count
    return String(decoding: buffer[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
}

private func snapshot(_ root: URL) throws -> [String: String] {
    var result: [String: String] = [:]
    let rootPath = realPath(root)
    let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])!
    for case let url as URL in enumerator {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == false else { continue }
        result[String(url.path.dropFirst(rootPath.count + 1))] = try String(contentsOf: url, encoding: .utf8)
    }
    return result
}

// MARK: - findPreviousRuns

struct ApplyEngineFindPreviousRunsTests {
    @Test func emptyDirectoryHasNoPreviousRuns() throws {
        let tmp = try TempDir()
        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.isEmpty)
    }

    @Test func aCleanlyFinishedRunIsNotSurfaced() throws {
        // A run that applied and finished with every intent matched to a
        // `.done` needs no attention on launch -- see `findPreviousRuns`'s
        // doc comment for why it's excluded rather than shown every time.
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        try tmp.write("a.jpg", contents: "a")

        try Executor(journal: try Journal(url: journalURL))
            .apply([move(tmp.url, "a.jpg", "x/a.jpg")]) { _ in }

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.isEmpty)
    }

    @Test func anInterruptedRunIsSurfacedCheaplyThenPreciselyOnceReconciled() throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        // The first move's file is genuinely at its destination already
        // (not just recorded as such) so the filesystem reconciliation --
        // not just the journal -- confirms it as completed; the second
        // move's source is still at its original location, genuinely
        // outstanding.
        try tmp.write("x/a.jpg", contents: "a")
        try tmp.write("b.jpg", contents: "b")

        // Simulate a crash: only the first move's intent+done are durable.
        let journal = try Journal(url: journalURL)
        let finished = move(tmp.url, "a.jpg", "x/a.jpg")
        let neverStarted = move(tmp.url, "b.jpg", "x/b.jpg")
        try journal.recordIntent(finished)
        try journal.recordDone(id: finished.id)
        try journal.recordIntent(neverStarted)

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.count == 1)
        // Compared by filename, not full URL equality: `Journal.allJournalURLs`
        // reads the directory via `FileManager`, which resolves the temp
        // directory's `/var` symlink to `/private/var`, while `journalURL`
        // here keeps it unresolved -- the same standard Foundation quirk
        // `ExecutorTests.swift`'s `realPath` helper works around.
        #expect(runs[0].journalURL.lastPathComponent == journalURL.lastPathComponent)
        // Cheap, journal-only discovery (task 14, finding 5) never touches
        // the filesystem, so it can only say "might need attention" -- not
        // exact counts.
        #expect(runs[0].detail == .unreconciled)

        // Only reconciling it -- the expensive path, run once the user
        // selects this specific run -- produces the real, honest counts and
        // classification.
        let summary = try ApplyEngine.reconcileRun(runs[0])
        #expect(summary.completedCount == 1)
        #expect(summary.outstandingCount == 1)
        #expect(summary.classification == .interrupted)
        let reconciled = PreviousRun(journalURL: runs[0].journalURL, detail: .reconciled(summary))
        #expect(reconciled.canResume)
        #expect(reconciled.canUndo)
        #expect(!reconciled.canDismiss)
    }

    @Test func aRunWithOnlySkippedMovesReachesATerminalDismissibleState() throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        // Source never created -- apply will find it missing and skip it.
        let skipped = move(tmp.url, "gone.jpg", "x/gone.jpg")

        try Executor(journal: try Journal(url: journalURL)).apply([skipped]) { _ in }

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.count == 1)
        #expect(runs[0].detail == .unreconciled)

        // Reconciling shows this is not ordinary unfinished work -- nothing
        // is genuinely outstanding, only an unresolvable skip -- so it's
        // reported as a terminal state (task 14, finding 1), not offered a
        // Resume that can't converge, and made dismissible instead.
        let summary = try ApplyEngine.reconcileRun(runs[0])
        #expect(summary.classification == .finishedWithSkips)
        #expect(summary.outstandingCount == 0)
        #expect(summary.skipped.map(\.id) == [skipped.id])
        #expect(summary.skipped[0].reason == "source missing at apply time")
        let reconciled = PreviousRun(journalURL: runs[0].journalURL, detail: .reconciled(summary))
        #expect(!reconciled.canResume, "resuming a skip-only run can't converge and must not be offered")
        #expect(reconciled.canDismiss)

        // Dismissing it (the only way to resolve it, since the app never
        // deletes the journal) makes it stop resurfacing at every launch.
        guard case .success = ApplyEngine.dismissRun(reconciled) else {
            Issue.record("expected dismissal to succeed")
            return
        }
        let runsAfterDismissal = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runsAfterDismissal.isEmpty)
    }

    @Test func aStrandedButActuallySucceededMoveReportsAccurateCountsAndOffersUndo() throws {
        // The archetypal crash shape (task 14, finding 3): `moveItem`
        // succeeded but the process died before `recordDone` landed. The
        // journal alone reads this as outstanding (no `.done`), so the
        // cheap pass still surfaces it -- but the filesystem confirms the
        // move actually happened, so reconciling it must report it as
        // completed and must still offer Undo, not hide it just because
        // nothing is left to resume.
        let tmp = try TempDir()
        try tmp.write("x/a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let stranded = move(tmp.url, "a.jpg", "x/a.jpg")
        try Journal(url: journalURL).recordIntent(stranded)

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.count == 1, "journal-only view sees an unmatched intent and still flags this run")

        let summary = try ApplyEngine.reconcileRun(runs[0])
        #expect(summary.completedCount == 1, "the filesystem confirms the move stands, even with no .done record")
        #expect(summary.outstandingCount == 0)
        #expect(summary.classification == .clean)
        let reconciled = PreviousRun(journalURL: runs[0].journalURL, detail: .reconciled(summary))
        #expect(!reconciled.canResume)
        #expect(reconciled.canUndo, "Undo Everything must never be hidden just because completedCount looked like zero before reconciling")
    }

    @Test func findPreviousRunsSurfacesAnUnreadableJournalRatherThanSilentlyDroppingIt() throws {
        // I7: before this fix, `findPreviousRuns`'s `try?` silently excluded
        // a journal it couldn't read at all -- which could mean a run that
        // genuinely needs recovery vanishes from the list outright, exactly
        // the "never report something you can't back" rule being violated
        // by omission.
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        try Journal(url: journalURL).recordIntent(move(tmp.url, "a.jpg", "x/a.jpg"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: journalURL.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: journalURL.path) }

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.count == 1, "an unreadable journal must be surfaced, never silently omitted")
        guard case .unreadable = runs[0].detail else {
            Issue.record("expected .unreadable detail, got \(runs[0].detail)")
            return
        }
    }

    @Test func findPreviousRunsNeverProbesTheFilesystemSoAJournalThatLooksCompleteIsNotCaughtEvenIfAmbiguous() throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("x/a.jpg", contents: "a-moved")

        let entry = move(tmp.url, "a.jpg", "x/a.jpg")
        let journal = try Journal(url: journalURL)
        try journal.recordIntent(entry)
        try journal.recordDone(id: entry.id)

        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.isEmpty, "journal-only status reads this as a clean finish -- catching the ambiguity needs a filesystem probe this pass must not perform")

        // Proof the ambiguity is real and reconciliation-reachable: a direct
        // reconciliation (the expensive path, never run for every journal on
        // launch) does find it.
        let summary = try Executor.runSummary(journalURL: journalURL)
        #expect(summary.ambiguous.map(\.id) == [entry.id])
    }
}

// MARK: - Task 14, round 3: fixing the six issues the previous round introduced

struct ApplyEngineDismissalTests {
    @Test func aRunWithBothSkippedAndAmbiguousEntriesCannotBeDismissed() throws {
        // Round 3, finding 1: ambiguity must dominate skip in classification,
        // so `canDismiss` -- the thing that actually gates the button -- is
        // false for this shape even though a skip alone would make it true.
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let journal = try Journal(url: journalURL)

        try tmp.write("a.jpg", contents: "a")
        try tmp.write("x/a.jpg", contents: "a-recreated")
        let ambiguousMove = move(tmp.url, "a.jpg", "x/a.jpg")
        try journal.recordIntent(ambiguousMove)
        try journal.recordDone(id: ambiguousMove.id)

        let skippedMove = move(tmp.url, "missing.jpg", "x/missing.jpg")
        try journal.recordIntent(skippedMove)
        try journal.recordSkipped(id: skippedMove.id, reason: "source missing at apply time")

        let summary = try Executor.runSummary(journalURL: journalURL)
        let reconciled = PreviousRun(journalURL: journalURL, detail: .reconciled(summary))
        #expect(!reconciled.canDismiss, "unresolved ambiguity must not be reachable via a one-click Dismiss")
        #expect(!reconciled.canResume, "nothing is genuinely outstanding -- Resume has no work to do here either")
    }

    @Test func cleanAndUndoneRunsCanBeDismissedAndStayDismissedAcrossAFreshCheck() throws {
        // Round 3, finding 3: `.clean` and `.undone` are the more common
        // terminal shapes and, before this fix, had no exit at all --
        // every launch offered only "Undo Everything" or "Not Now".
        let tmp = try TempDir()

        let cleanJournalURL = tmp.url.appending(path: "clean.jsonl")
        try tmp.write("x/a.jpg", contents: "a")
        try Journal(url: cleanJournalURL).recordIntent(move(tmp.url, "a.jpg", "x/a.jpg"))
        let cleanSummary = try Executor.runSummary(journalURL: cleanJournalURL)
        #expect(cleanSummary.classification == .clean)
        let cleanRun = PreviousRun(journalURL: cleanJournalURL, detail: .reconciled(cleanSummary))
        #expect(cleanRun.canDismiss)
        guard case .success = ApplyEngine.dismissRun(cleanRun) else {
            Issue.record("expected dismissal to succeed"); return
        }

        let undoneJournalURL = tmp.url.appending(path: "undone.jsonl")
        try tmp.write("b.jpg", contents: "b")
        _ = ApplyEngine.apply([move(tmp.url, "b.jpg", "x/b.jpg")], journalURL: undoneJournalURL) { _, _ in }
        _ = ApplyEngine.undo(journalURL: undoneJournalURL)
        let undoneSummary = try Executor.runSummary(journalURL: undoneJournalURL)
        #expect(undoneSummary.classification == .undone)
        let undoneRun = PreviousRun(journalURL: undoneJournalURL, detail: .reconciled(undoneSummary))
        #expect(undoneRun.canDismiss)
        guard case .success = ApplyEngine.dismissRun(undoneRun) else {
            Issue.record("expected dismissal to succeed"); return
        }

        #expect(ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url)).isEmpty,
                "both must be permanently acknowledged, not just skipped this one time")
    }

    @Test func aDismissedRunRemainsReachableAndUndoableThroughFindDismissedRuns() throws {
        // Round 3, finding 2: dismissing must not be a one-way door that
        // quietly forecloses Undo -- the app never deletes anything, so a
        // dismissed run must stay reachable, and still genuinely undoable,
        // through something other than code that already knows its path.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let moves = [move(tmp.url, "a.jpg", "x/a.jpg"), move(tmp.url, "gone.jpg", "x/gone.jpg")]
        _ = ApplyEngine.apply(moves, journalURL: journalURL) { _, _ in }

        let run = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url)).first!
        let summary = try ApplyEngine.reconcileRun(run)
        #expect(summary.classification == .finishedWithSkips)
        let reconciled = PreviousRun(journalURL: run.journalURL, detail: .reconciled(summary))
        #expect(reconciled.canDismiss)

        guard case .success = ApplyEngine.dismissRun(reconciled) else {
            Issue.record("expected dismissal to succeed"); return
        }
        #expect(ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url)).isEmpty,
                "the nag list must not resurface a dismissed run")

        let dismissed = ApplyEngine.findDismissedRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(dismissed.count == 1)
        #expect(dismissed[0].journalURL.lastPathComponent == journalURL.lastPathComponent)

        let restored = try ApplyEngine.undo(journalURL: dismissed[0].journalURL).get()
        #expect(restored == 1, "the one move that actually completed must still be reversible after dismissal")
        #expect(try String(contentsOf: tmp.url.appending(path: "a.jpg"), encoding: .utf8) == "a")
    }
}

// MARK: - Task 14, round 4: fixing four issues the previous round left open or introduced

struct ApplyEngineRound4Tests {
    @Test func aMountedVolumeAmbiguityCanOnlyBeDismissedOnceTheVolumeHasAnswered() throws {
        // Round 4, finding B: `canDismiss` -- the thing that actually gates
        // the button -- must distinguish the two `.needsAttention` shapes.
        // Nothing reconciled at all (volume never answered) still has no
        // exit; something reconciled (volume answered, and this is a real,
        // standing ambiguity) needs one, or it nags forever.
        let tmp = try TempDir()

        // Shape 1: the whole "volume" is gone -- nothing reconciles.
        let vanishedDir = try TempDir()
        try vanishedDir.write("a.jpg", contents: "a")
        let vanishedJournalURL = tmp.url.appending(path: "vanished.jsonl")
        try Executor(journal: try Journal(url: vanishedJournalURL))
            .apply([move(vanishedDir.url, "a.jpg", "x/a.jpg")]) { _ in }
        try FileManager.default.removeItem(at: vanishedDir.url)
        let vanishedSummary = try Executor.runSummary(journalURL: vanishedJournalURL)
        #expect(vanishedSummary.classification == .needsAttention)
        #expect(vanishedSummary.completedCount == 0)
        let vanishedRun = PreviousRun(journalURL: vanishedJournalURL, detail: .reconciled(vanishedSummary))
        #expect(!vanishedRun.canDismiss, "the volume never answered -- there's nothing yet to acknowledge")

        // Shape 2: the volume answered for one move, but another is
        // genuinely, durably ambiguous (a recreated `._` sidecar).
        try tmp.write("x/confirmed.jpg", contents: "already moved")
        try tmp.write("b.jpg", contents: "b")
        try tmp.write("x/b.jpg", contents: "b-recreated")
        let mountedJournalURL = tmp.url.appending(path: "mounted.jsonl")
        let mountedJournal = try Journal(url: mountedJournalURL)
        try mountedJournal.recordIntent(move(tmp.url, "confirmed.jpg", "x/confirmed.jpg"))
        let ambiguousMove = move(tmp.url, "b.jpg", "x/b.jpg")
        try mountedJournal.recordIntent(ambiguousMove)
        try mountedJournal.recordDone(id: ambiguousMove.id)
        let mountedSummary = try Executor.runSummary(journalURL: mountedJournalURL)
        #expect(mountedSummary.classification == .needsAttention)
        #expect(mountedSummary.completedCount > 0, "the volume answered for the other move")
        let mountedRun = PreviousRun(journalURL: mountedJournalURL, detail: .reconciled(mountedSummary))
        #expect(mountedRun.canDismiss, "a real, standing ambiguity needs an exit or it nags forever")
    }

    @Test func aDismissedRunThatReceivesNewIntentsIsSurfacedAgainInsteadOfStuckDismissed() throws {
        // Round 4, finding D: `dismissRun` is not a one-way door out of the
        // nag list, but resuming (or reapplying) a dismissed run writes
        // fresh `.intent` entries into that same journal, and a crash
        // partway through must not leave it reading as dismissed forever --
        // that would strand however many moves it did make with no path
        // through the app to check or undo them.
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let deps = ApplyEngine.Dependencies(journalDirectory: tmp.url)

        // First run: source missing, so it's skipped -- a dismissible,
        // finished-with-skips shape.
        _ = ApplyEngine.apply([move(tmp.url, "gone.jpg", "x/gone.jpg")], journalURL: journalURL, dependencies: deps) { _, _ in }

        let found = ApplyEngine.findPreviousRuns(dependencies: deps)
        let run = try #require(found.first)
        let summary = try ApplyEngine.reconcileRun(run)
        #expect(summary.classification == .finishedWithSkips)

        guard case .success = ApplyEngine.dismissRun(run) else {
            Issue.record("expected dismissal to succeed"); return
        }
        #expect(ApplyEngine.findPreviousRuns(dependencies: deps).isEmpty)
        #expect(ApplyEngine.findDismissedRuns(dependencies: deps).count == 1)

        // Simulate a crashed re-apply of the dismissed run: a fresh
        // `.intent` lands in the very same journal, for a still-missing
        // source, so the run stays outstanding per the journal-only view.
        _ = ApplyEngine.apply([move(tmp.url, "still-gone.jpg", "x/still-gone.jpg")],
                               journalURL: journalURL, dependencies: deps) { _, _ in }

        #expect(ApplyEngine.findDismissedRuns(dependencies: deps).isEmpty,
                "new activity after the dismissal marker must un-dismiss the journal")
        #expect(ApplyEngine.findPreviousRuns(dependencies: deps).count == 1,
                "the run must be reachable again through the main nag list, not stranded")
    }
}

// MARK: - candidateMoves(for:)

struct ApplyEngineCandidateMovesTests {
    @Test func reconstructsMovesFromBothOutstandingAndCompletedIntents() throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let journal = try Journal(url: journalURL)
        let done = move(tmp.url, "a.jpg", "x/a.jpg")
        let pending = move(tmp.url, "b.jpg", "x/b.jpg")
        try journal.recordIntent(done)
        try journal.recordDone(id: done.id)
        try journal.recordIntent(pending)

        let run = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url)).first!
        let candidates = try ApplyEngine.candidateMoves(for: run)

        #expect(Set(candidates.map(\.id)) == Set([done.id, pending.id]))
        let reconstructedPending = candidates.first { $0.id == pending.id }
        #expect(reconstructedPending?.from == pending.from)
        #expect(reconstructedPending?.to == pending.to)
    }
}

// MARK: - apply (fresh, resume, skip, and failure paths)

struct ApplyEngineApplyTests {
    @Test func freshApplyMovesEverythingAndReportsCleanSuccess() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("b.jpg", contents: "b")
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let moves = [move(tmp.url, "a.jpg", "x/a.jpg"), move(tmp.url, "b.jpg", "x/b.jpg")]

        let progressLog = ProgressLog()
        let outcome = ApplyEngine.apply(moves, journalURL: journalURL) { done, total in
            progressLog.record(done, total)
        }

        guard case .success(let completed, _, let skipped, let ambiguous) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 2)
        #expect(skipped.isEmpty)
        #expect(ambiguous.isEmpty)
        #expect(progressLog.all.last?.0 == 2)
        #expect(progressLog.all.allSatisfy { $0.1 == 2 })
        #expect(try snapshot(tmp.url)["x/a.jpg"] == "a")
    }

    @Test func emptiedSourceFolderIsArchivedAndUndoPutsEverythingBack() throws {
        let tmp = try TempDir()
        try tmp.write("import/2024-06-30/a.jpg", contents: "a")
        try tmp.write("import/2024-06-30/.DS_Store", contents: "ds")
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let moves = [move(tmp.url, "import/2024-06-30/a.jpg", "2024/june/lumix/a.jpg")]

        let outcome = ApplyEngine.apply(moves, journalURL: journalURL, libraryRoot: tmp.url) { _, _ in }
        guard case .success(let completed, let archived, let skipped, _) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 1)
        #expect(archived == 1)
        #expect(skipped.isEmpty)
        #expect(try snapshot(tmp.url)["_archive/import/2024-06-30/.DS_Store"] == "ds")
        #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "import").path))

        guard case .success = ApplyEngine.undo(journalURL: journalURL) else {
            Issue.record("expected undo to succeed")
            return
        }
        #expect(try snapshot(tmp.url)["import/2024-06-30/a.jpg"] == "a")
        #expect(try snapshot(tmp.url)["import/2024-06-30/.DS_Store"] == "ds")
        #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "_archive/import").path))
    }

    @Test func applyRecordsTheLibraryRootOnceForAFreshRunAndLeavesAResumesUntouched() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let libraryRoot = tmp.url.appending(path: "library")

        _ = ApplyEngine.apply([move(tmp.url, "a.jpg", "x/a.jpg")], journalURL: journalURL, libraryRoot: libraryRoot) { _, _ in }
        let entries = try Journal.read(url: journalURL)
        #expect(Journal.libraryRoot(entries: entries) == libraryRoot)

        // A "resume" that passes no library root (as `AppModel.resume` does)
        // must not clobber the one already recorded.
        _ = ApplyEngine.apply([], journalURL: journalURL, libraryRoot: nil) { _, _ in }
        #expect(Journal.libraryRoot(entries: try Journal.read(url: journalURL)) == libraryRoot)
    }

    @Test func applyingAnAlreadyCompletedJournalAgainRetriesNothing() throws {
        // Simulates resuming a run that, per the filesystem, already fully
        // finished: `apply` must not attempt to move files that are no
        // longer at their recorded source.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let moves = [move(tmp.url, "a.jpg", "x/a.jpg")]

        _ = ApplyEngine.apply(moves, journalURL: journalURL) { _, _ in }
        let progressLog = ProgressLog()
        let outcome = ApplyEngine.apply(moves, journalURL: journalURL) { done, total in
            progressLog.record(done, total)
        }

        guard case .success(let completed, _, _, _) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 1)
        // The only call is the upfront "already done" report; the
        // underlying Executor.apply is never invoked since `remaining` is empty.
        #expect(progressLog.all.count == 1)
        #expect(progressLog.all.first?.0 == 1)
        #expect(progressLog.all.first?.1 == 1)
    }

    @Test func aMissingSourceIsSkippedNotThrown() throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let moves = [move(tmp.url, "never-existed.jpg", "x/never-existed.jpg")]

        let outcome = ApplyEngine.apply(moves, journalURL: journalURL) { _, _ in }

        guard case .success(let completed, _, let skipped, let ambiguous) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 0)
        #expect(skipped.count == 1)
        #expect(ambiguous.isEmpty)
    }

    @Test func aDestinationCollisionIsSkippedAsPartOfAnOrdinarySuccessNotAFailure() throws {
        // C1, fix 2: an occupied destination no longer aborts the run -- it's
        // reported through the ordinary `.success` path exactly like a
        // vanished source already was, not as a failure.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("x/a.jpg", contents: "different")
        let journalURL = tmp.url.appending(path: "j.jsonl")

        let outcome = ApplyEngine.apply([move(tmp.url, "a.jpg", "x/a.jpg")], journalURL: journalURL) { _, _ in }

        guard case .success(let completed, _, let skipped, let ambiguous) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 0)
        #expect(skipped.count == 1)
        #expect(ambiguous.isEmpty)
        #expect(try snapshot(tmp.url)["x/a.jpg"] == "different", "never overwritten")
    }

    @Test func aMissingSourceAndAnOccupiedDestinationCanBothBeSkippedInOneSuccessfulRun() throws {
        // Both shapes are ordinary, retryable skips now -- neither aborts
        // the run, and both are reported together in the same `.success`.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("x/a.jpg", contents: "already there")
        let journalURL = tmp.url.appending(path: "j.jsonl")

        let vanished = move(tmp.url, "missing.jpg", "w/missing.jpg")
        let occupied = move(tmp.url, "a.jpg", "x/a.jpg")

        let outcome = ApplyEngine.apply([vanished, occupied], journalURL: journalURL) { _, _ in }

        guard case .success(let completed, _, let skipped, let ambiguous) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 0)
        #expect(Set(skipped.map(\.id)) == Set([vanished.id, occupied.id]))
        #expect(ambiguous.isEmpty)
    }

    @Test func skipsAreStillReportedWhenARunIsStoppedByCancellationAfterOne() throws {
        // Task 14, finding 4 (a run that skips files and then hard-aborts
        // must still report those skips, not just the abort) still matters
        // now that the realistic abort trigger is a user-requested
        // cancellation (I6) rather than a destination collision.
        let tmp = try TempDir()
        try tmp.write("good.jpg", contents: "good")
        try tmp.write("unreached.jpg", contents: "unreached")
        let journalURL = tmp.url.appending(path: "j.jsonl")

        let vanished = move(tmp.url, "missing.jpg", "w/missing.jpg")
        let good = move(tmp.url, "good.jpg", "x/good.jpg")
        let unreached = move(tmp.url, "unreached.jpg", "y/unreached.jpg")

        // `isCancelled`/`onProgress` are both `@Sendable`, so a plain `var`
        // can't be captured by both -- `ApplyCancellation` is the same
        // locked box `AppModel` itself uses for this (I6).
        let stop = ApplyCancellation()
        let outcome = ApplyEngine.apply([vanished, good, unreached], journalURL: journalURL,
                                         isCancelled: { stop.isCancelled }) { done, _ in
            if done == 1 { stop.cancel() }
        }

        guard case .failure(let message, let completed, let skipped, let ambiguous) = outcome else {
            Issue.record("expected failure, got \(outcome)")
            return
        }
        #expect(!message.isEmpty)
        #expect(completed == 1)
        #expect(skipped.map(\.id) == [vanished.id])
        #expect(ambiguous.isEmpty)
    }

    @Test func resumingAPartiallyAppliedRunFinishesOnlyWhatsLeft() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("b.jpg", contents: "b")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")

        // First "session": the first move completes normally; the second
        // only gets its `.intent` recorded (a crash right after, before
        // `moveItem`/`recordDone` — the same shape used throughout
        // ExecutorTests, e.g. `strandedMoveThatNeverHappenedIsReofferedAndUndoLeavesItAlone`).
        let journal = try Journal(url: journalURL)
        let first = move(tmp.url, "a.jpg", "x/a.jpg")
        let second = move(tmp.url, "b.jpg", "x/b.jpg")
        try Executor(journal: journal).apply([first]) { _ in }
        try journal.recordIntent(second)

        let run = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url)).first!
        let summary = try ApplyEngine.reconcileRun(run)
        #expect(summary.outstandingCount == 1)
        let candidates = try ApplyEngine.candidateMoves(for: run)

        let outcome = ApplyEngine.apply(candidates, journalURL: journalURL) { _, _ in }
        guard case .success(let completed, _, let skipped, let ambiguous) = outcome else {
            Issue.record("expected success, got \(outcome)")
            return
        }
        #expect(completed == 2)
        #expect(skipped.isEmpty)
        #expect(ambiguous.isEmpty)
        #expect(try snapshot(tmp.url)["x/b.jpg"] == "b")
    }
}

// MARK: - undo

struct ApplyEngineUndoTests {
    @Test func undoRestoresFilesAndTheRunIsClassifiedAsUndoneNotInterrupted() throws {
        // Task 14, finding 2: a fully undone run must never be presented as
        // "did not finish cleanly" with a default Resume that would re-apply
        // what the user deliberately reversed.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        _ = ApplyEngine.apply([move(tmp.url, "a.jpg", "x/a.jpg")], journalURL: journalURL) { _, _ in }

        let result = ApplyEngine.undo(journalURL: journalURL)
        guard case .success(let restored) = result else {
            Issue.record("expected success")
            return
        }
        #expect(restored == 1)
        #expect(try snapshot(tmp.url)["a.jpg"] == "a")

        // The journal-only view still can't tell "undone" apart from any
        // other non-`.done` latest attempt, so the cheap pass still surfaces
        // it -- but reconciling it now must classify it honestly as
        // deliberately undone, not as ordinary outstanding work.
        let runs = ApplyEngine.findPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        #expect(runs.count == 1)

        let summary = try ApplyEngine.reconcileRun(runs[0])
        #expect(summary.classification == .undone)
        #expect(summary.completedCount == 0)
        let reconciled = PreviousRun(journalURL: runs[0].journalURL, detail: .reconciled(summary))
        #expect(!reconciled.canResume, "re-applying a deliberately undone run must not be the default action")
        #expect(!reconciled.canUndo, "nothing currently stands, so there is nothing left to undo")
    }
}
