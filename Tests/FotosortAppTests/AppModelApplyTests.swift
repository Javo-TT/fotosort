import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

/// Deterministically awaits one of `AppModel`'s test-only completion hooks
/// instead of polling or sleeping — the same pattern
/// `AppModelGenerationGuardTests` uses for the scan side via
/// `testDidReceiveFinishCallback`.
@MainActor
private final class Waiter {
    private var continuation: CheckedContinuation<Void, Never>?
    private var fired = false

    func hook() -> () -> Void {
        { [self] in
            if let continuation {
                self.continuation = nil
                continuation.resume()
            } else {
                fired = true
            }
        }
    }

    func wait() async {
        if fired { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }
}

private func move(_ root: URL, _ from: String, _ to: String) -> PlannedMove {
    PlannedMove(from: root.appending(path: from), to: root.appending(path: to),
                dateSource: .exif, resolution: .none)
}

@MainActor
struct AppModelApplyTests {
    @Test func startApplyMovesFilesAndReportsHonestFinishedState() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("b.jpg", contents: "b")

        let model = AppModel()
        model.moves = [move(tmp.url, "a.jpg", "x/a.jpg"), move(tmp.url, "b.jpg", "x/b.jpg")]

        let waiter = Waiter()
        model.testDidFinishApply = waiter.hook()
        model.startApply(dependencies: ApplyEngine.Dependencies(journalDirectory: tmp.url))

        #expect(model.phase == .applying)
        await waiter.wait()

        #expect(model.phase == .finished)
        #expect(model.applyProgress == 2)
        #expect(model.applyTotal == 2)
        #expect(model.skippedMoves.isEmpty)
        #expect(model.ambiguousMoves.isEmpty)
        #expect(model.errorMessage == nil)
    }

    @Test func startApplySurfacesSkippedMovesRatherThanHidingThem() async throws {
        // A vanished source (task 11, finding 3) must never be silently
        // folded into a plain "success" -- the finished screen has to show
        // it.
        let tmp = try TempDir()

        let model = AppModel()
        model.moves = [move(tmp.url, "never-existed.jpg", "x/never-existed.jpg")]

        let waiter = Waiter()
        model.testDidFinishApply = waiter.hook()
        model.startApply(dependencies: ApplyEngine.Dependencies(journalDirectory: tmp.url))
        await waiter.wait()

        #expect(model.phase == .finished)
        #expect(model.applyProgress == 0)
        #expect(model.skippedMoves.count == 1)
        #expect(model.errorMessage == nil, "a skip is not an error -- it must not be reported as one")
    }

    @Test func aHardAbortIsNeverPresentedAsCleanSuccessEvenAfterClickingUndo() async throws {
        // Self-review finding: `handleApplyOutcome`'s `.failure` case set
        // `errorMessage`, and `ApplyView` originally judged "did this run
        // succeed?" by `errorMessage == nil`. `undo()` clears `errorMessage`
        // the instant it starts (to drop its own stale banner) -- so
        // clicking "Undo Everything" right after a failed apply would
        // briefly flip that judgment back to "succeeded", before the undo
        // itself had done anything. `applyFailed` is the fix: a dedicated,
        // sticky flag `undo()` never touches.
        //
        // C1, fix 2 means a destination collision (the original trigger
        // here) is now an ordinary skip, not a hard abort -- so this test
        // needs a genuine, deterministic I/O failure instead. Making the
        // journal directory unwritable means `Journal(url:)` can't create
        // its file, which `ApplyEngine.apply` surfaces as `.failure` before
        // ever touching a move.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tmp.url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmp.url.path) }

        let model = AppModel()
        model.moves = [move(tmp.url, "a.jpg", "x/a.jpg")]

        let applyWaiter = Waiter()
        model.testDidFinishApply = applyWaiter.hook()
        model.startApply(dependencies: ApplyEngine.Dependencies(journalDirectory: tmp.url))
        await applyWaiter.wait()

        #expect(model.phase == .finished)
        #expect(model.applyFailed)
        #expect(model.errorMessage != nil)

        // Clicking Undo clears `errorMessage` synchronously, before its
        // Task has done anything.
        let undoWaiter = Waiter()
        model.testDidFinishUndo = undoWaiter.hook()
        model.undo()
        #expect(model.errorMessage == nil, "undo() clears its own stale banner immediately")
        #expect(model.applyFailed, "but the underlying apply-failed fact must still stand")
        await undoWaiter.wait()
    }

    @Test func undoAfterApplyRestoresFilesAndReportsCount() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")

        let model = AppModel()
        model.moves = [move(tmp.url, "a.jpg", "x/a.jpg")]

        let applyWaiter = Waiter()
        model.testDidFinishApply = applyWaiter.hook()
        model.startApply(dependencies: ApplyEngine.Dependencies(journalDirectory: tmp.url))
        await applyWaiter.wait()
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/a.jpg").path))

        let undoWaiter = Waiter()
        model.testDidFinishUndo = undoWaiter.hook()
        model.undo()
        await undoWaiter.wait()

        #expect(model.undoMessage?.contains("Restored 1 file") == true)
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "a.jpg").path))
        #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/a.jpg").path))
    }

    @Test func cancelApplyStopsTheRunAtACleanBoundaryWithoutLosingAnything() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")

        let model = AppModel()
        model.moves = [move(tmp.url, "a.jpg", "x/a.jpg")]

        let waiter = Waiter()
        model.testDidFinishApply = waiter.hook()
        model.startApply(dependencies: ApplyEngine.Dependencies(journalDirectory: tmp.url))
        model.cancelApply()
        await waiter.wait()

        #expect(model.phase == .finished)
        // Either outcome is safe and honestly reported: the move happened
        // to complete before cancellation was observed (an ordinary clean
        // finish), or it was genuinely stopped first (surfaced as a
        // failure/stop, never as a silent "Done").
        if model.applyFailed {
            #expect(model.errorMessage != nil)
            #expect(model.applyProgress == 0)
            #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/a.jpg").path))
        } else {
            #expect(model.applyProgress == 1)
            #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/a.jpg").path))
        }
    }

    @Test func checkForPreviousRunsRoutesToRecoveryOnlyWhenSomethingIsActionable() async throws {
        let tmp = try TempDir()
        // No journals at all yet.
        let model = AppModel()

        let waiter1 = Waiter()
        model.testDidFinishRecoveryCheck = waiter1.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await waiter1.wait()
        #expect(model.phase == .chooseFolder)
        #expect(model.previousRuns.isEmpty)

        // Now leave an interrupted journal behind and check again.
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let journal = try Journal(url: journalURL)
        try journal.recordIntent(move(tmp.url, "a.jpg", "x/a.jpg"))

        let waiter2 = Waiter()
        model.testDidFinishRecoveryCheck = waiter2.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await waiter2.wait()

        #expect(model.phase == .recovery)
        #expect(model.previousRuns.count == 1)
        // Cheap, journal-only discovery never probes the filesystem (task
        // 14, finding 5) -- the run starts unreconciled, with no counts yet.
        #expect(model.previousRuns[0].detail == .unreconciled)

        // Only once the user selects it does the expensive, filesystem-
        // reconciled check run, and only then are real counts and buttons
        // available.
        let reconcileWaiter = Waiter()
        model.testDidFinishReconcile = reconcileWaiter.hook()
        model.reconcileRun(model.previousRuns[0])
        await reconcileWaiter.wait()

        guard case .reconciled(let summary) = model.previousRuns[0].detail else {
            Issue.record("expected reconciled detail")
            return
        }
        #expect(summary.outstandingCount == 1)
        #expect(summary.classification == .interrupted)
        #expect(model.previousRuns[0].canResume)
    }

    @Test func dismissRecoveryProceedsWithoutActingOnAnything() throws {
        let model = AppModel()
        model.phase = .recovery
        model.previousRuns = [PreviousRun(journalURL: URL(filePath: "/tmp/x.jsonl"), detail: .unreconciled)]

        model.dismissRecovery()

        #expect(model.phase == .chooseFolder)
        // Nothing about the (fake, unreachable) journal was touched --
        // dismissing is a pure phase change.
        #expect(model.previousRuns.count == 1)
    }

    @Test func resumeAppliesOnlyTheOutstandingMovesFromThePreviousRunsJournal() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        try tmp.write("b.jpg", contents: "b")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")

        let journal = try Journal(url: journalURL)
        let first = move(tmp.url, "a.jpg", "x/a.jpg")
        let second = move(tmp.url, "b.jpg", "x/b.jpg")
        try Executor(journal: journal).apply([first]) { _ in }
        try journal.recordIntent(second)

        let model = AppModel()
        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()
        #expect(model.phase == .recovery)
        let run = try #require(model.previousRuns.first)

        let applyWaiter = Waiter()
        model.testDidFinishApply = applyWaiter.hook()
        model.resume(run, dependencies: .init(journalDirectory: tmp.url))
        #expect(model.phase == .applying)
        #expect(model.applyTotal == 2, "resume knows its total upfront from the journal's own recorded intents")
        await applyWaiter.wait()

        #expect(model.phase == .finished)
        #expect(model.applyProgress == 2)
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/b.jpg").path))
    }

    @Test func undoRunFromRecoveryScreenRemovesItFromTheList() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        let journal = try Journal(url: journalURL)
        let done = move(tmp.url, "a.jpg", "x/a.jpg")
        let pending = move(tmp.url, "b.jpg", "x/b.jpg")
        try Executor(journal: journal).apply([done]) { _ in }
        try journal.recordIntent(pending)

        let model = AppModel()
        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()
        let run = try #require(model.previousRuns.first)

        let undoWaiter = Waiter()
        model.testDidFinishUndo = undoWaiter.hook()
        model.undoRun(run)
        await undoWaiter.wait()

        #expect(model.previousRuns.isEmpty)
        #expect(model.undoMessage?.contains("Restored 1 file") == true)
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "a.jpg").path))
    }

    @Test func checkForPreviousRunsNeverDropsItsResultWhenTheUserHasAlreadyMovedOn() async throws {
        // Task 14, finding 5: a recovery result found while the user is
        // mid-scan (or mid-review, mid-apply) must not be silently lost.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        try Journal(url: journalURL).recordIntent(move(tmp.url, "a.jpg", "x/a.jpg"))

        let model = AppModel()
        // Simulate the user already having started a scan before the
        // journal-only check finishes.
        model.phase = .scanning

        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()

        // Not dropped: still recorded, just not forced onto the screen the
        // user is actively looking at.
        #expect(model.phase == .scanning)
        #expect(model.previousRuns.count == 1)

        // The next time the user is back at plain folder choice --
        // cancelling the scan, in this case -- the pending recovery is
        // finally shown instead of being lost forever.
        model.cancelScan()
        #expect(model.phase == .recovery)
    }

    @Test func dismissRunStopsItFromResurfacingOnANewCheck() async throws {
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        // Source never created -- apply finds it missing and skips it,
        // leaving a run whose only outstanding item is an unresolvable skip.
        try Executor(journal: try Journal(url: journalURL))
            .apply([move(tmp.url, "gone.jpg", "x/gone.jpg")]) { _ in }

        let model = AppModel()
        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()
        let run = try #require(model.previousRuns.first)

        let reconcileWaiter = Waiter()
        model.testDidFinishReconcile = reconcileWaiter.hook()
        model.reconcileRun(run)
        await reconcileWaiter.wait()
        guard case .reconciled(let summary) = model.previousRuns[0].detail,
              summary.classification == .finishedWithSkips else {
            Issue.record("expected a finished-with-skips classification")
            return
        }

        let dismissWaiter = Waiter()
        model.testDidFinishDismiss = dismissWaiter.hook()
        model.dismissRun(model.previousRuns[0])
        await dismissWaiter.wait()
        #expect(model.previousRuns.isEmpty)

        // A fresh check must not find it again -- the app never deletes the
        // journal, so this proves the dismissal marker itself, not just the
        // in-memory list, is what's keeping it away.
        let recheckWaiter = Waiter()
        model.testDidFinishRecoveryCheck = recheckWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await recheckWaiter.wait()
        #expect(model.previousRuns.isEmpty)
    }

    @Test func dismissedRunsStayReachableAndUndoableThroughTheModel() async throws {
        // Task 14, round 3, finding 2: dismissing a run must not quietly
        // take Undo out of reach -- it must stay reachable through the UI
        // (here, `loadDismissedRuns()`/`dismissedRuns`, the model-level
        // counterpart of the recovery screen's "Show Dismissed Runs"), and
        // still genuinely undoable from there.
        let tmp = try TempDir()
        try tmp.write("a.jpg", contents: "a")
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        try Executor(journal: try Journal(url: journalURL))
            .apply([move(tmp.url, "a.jpg", "x/a.jpg"), move(tmp.url, "gone.jpg", "x/gone.jpg")]) { _ in }

        let model = AppModel()
        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()
        let run = try #require(model.previousRuns.first)

        let reconcileWaiter = Waiter()
        model.testDidFinishReconcile = reconcileWaiter.hook()
        model.reconcileRun(run)
        await reconcileWaiter.wait()
        let reconciledRun = model.previousRuns[0]
        #expect(reconciledRun.canDismiss)

        let dismissWaiter = Waiter()
        model.testDidFinishDismiss = dismissWaiter.hook()
        model.dismissRun(reconciledRun)
        await dismissWaiter.wait()
        #expect(model.previousRuns.isEmpty)

        let loadWaiter = Waiter()
        model.testDidFinishLoadDismissed = loadWaiter.hook()
        model.loadDismissedRuns(dependencies: .init(journalDirectory: tmp.url))
        await loadWaiter.wait()
        #expect(model.dismissedRuns.count == 1, "the dismissed run must still be findable, not forgotten")

        let undoWaiter = Waiter()
        model.testDidFinishUndo = undoWaiter.hook()
        model.undoRun(model.dismissedRuns[0])
        await undoWaiter.wait()

        #expect(model.undoMessage?.contains("Restored 1 file") == true)
        #expect(model.dismissedRuns.isEmpty, "resolved by undo, so it drops from the dismissed list too")
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "a.jpg").path))
    }

    @Test func openRecoveryReachesPreviousRunsEvenWhenEveryRunIsDismissed() async throws {
        // Task 14, round 4, finding A: `RecoveryView` was only ever reached
        // when `checkForPreviousRuns()` found something undismissed --
        // exactly the condition that stops being true the moment the user
        // dismisses the last nagging run, which is the expected steady
        // state (dismissal exists to stop the nag). Without a way to open
        // recovery on demand, a dismissed journal (and "Show Dismissed
        // Runs" alongside it) becomes permanently unreachable. `openRecovery()`
        // is the on-demand entry point the folder-choosing screen offers.
        let tmp = try TempDir()
        let journalURL = tmp.url.appending(path: "journal-20260101-000000.jsonl")
        // Source never created -- apply finds it missing and skips it,
        // leaving a dismissible, finished-with-skips run.
        try Executor(journal: try Journal(url: journalURL))
            .apply([move(tmp.url, "gone.jpg", "x/gone.jpg")]) { _ in }

        let model = AppModel()
        let checkWaiter = Waiter()
        model.testDidFinishRecoveryCheck = checkWaiter.hook()
        model.checkForPreviousRuns(dependencies: .init(journalDirectory: tmp.url))
        await checkWaiter.wait()
        #expect(model.phase == .recovery, "the automatic launch path still works while something is undismissed")

        let reconcileWaiter = Waiter()
        model.testDidFinishReconcile = reconcileWaiter.hook()
        model.reconcileRun(model.previousRuns[0])
        await reconcileWaiter.wait()

        let dismissWaiter = Waiter()
        model.testDidFinishDismiss = dismissWaiter.hook()
        model.dismissRun(model.previousRuns[0])
        await dismissWaiter.wait()
        #expect(model.previousRuns.isEmpty)

        // Once every run is dismissed, the app would normally sit at plain
        // folder choice with no automatic route back to recovery.
        model.phase = .chooseFolder

        model.openRecovery()
        #expect(model.phase == .recovery, "recovery must be reachable on demand, not only via the automatic launch check")

        let loadWaiter = Waiter()
        model.testDidFinishLoadDismissed = loadWaiter.hook()
        model.loadDismissedRuns(dependencies: .init(journalDirectory: tmp.url))
        await loadWaiter.wait()
        #expect(model.dismissedRuns.count == 1, "the dismissed run must still be listable, resolvable, and undoable from here")
    }
}
