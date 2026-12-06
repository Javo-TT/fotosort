import Testing
import Foundation
@testable import FotosortCore

private func move(from: String, to: String) -> PlannedMove {
    PlannedMove(from: URL(fileURLWithPath: from), to: URL(fileURLWithPath: to),
                dateSource: .exif, resolution: .none)
}

@Test func writesIntentThenDoneAsSeparateLines() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/2025/september/iphone/a.jpg")

    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)

    let entries = try Journal.read(url: url)
    #expect(entries.count == 2)
    #expect(entries[0].state == .intent)
    #expect(entries[0].from?.path == "/lib/a.jpg")
    #expect(entries[1].state == .done)
    #expect(entries[1].id == m.id)
}

@Test func survivesBeingReopened() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let first = try Journal(url: url)
    let m1 = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try first.recordIntent(m1)
    try first.recordDone(id: m1.id)

    let second = try Journal(url: url)
    let m2 = move(from: "/lib/b.jpg", to: "/lib/x/b.jpg")
    try second.recordIntent(m2)

    #expect(try Journal.read(url: url).count == 3)
}

@Test func readingAbsentJournalGivesNoEntries() throws {
    let tmp = try TempDir()
    #expect(try Journal.read(url: tmp.url.appending(path: "none.jsonl")).isEmpty)
}

@Test func aTruncatedFinalLineIsIgnoredRatherThanFailing() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try journal.recordIntent(m)

    // Simulate a crash mid-write.
    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"id":"broken"#.utf8))
    try handle.close()

    let entries = try Journal.read(url: url)
    #expect(entries.count == 1)
    #expect(entries[0].state == .intent)
}

@Test func journalDefaultsToApplicationSupportNotTheLibraryVolume() {
    let path = Journal.defaultURL().path
    #expect(path.contains("Application Support/Fotosort"))
    #expect(!path.hasPrefix("/Volumes"))
}

// MARK: - Crash recovery

@Test func aRunWithAnUnmatchedIntentIsIncomplete() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let finished = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    let stillGoing = move(from: "/lib/b.jpg", to: "/lib/x/b.jpg")
    try journal.recordIntent(finished)
    try journal.recordDone(id: finished.id)
    try journal.recordIntent(stillGoing)

    #expect(try Journal.isIncomplete(url: url))
}

@Test func aRunWhereEveryIntentHasADoneIsNotIncomplete() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)

    #expect(try !Journal.isIncomplete(url: url))
}

@Test func outstandingMovesAreExactlyThoseWithoutAMatchingDone() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let finished = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    let pending = move(from: "/lib/b.jpg", to: "/lib/x/b.jpg")
    try journal.recordIntent(finished)
    try journal.recordDone(id: finished.id)
    try journal.recordIntent(pending)

    let status = try Journal.status(url: url)
    #expect(status.outstandingMoves.map(\.id) == [pending.id])
    #expect(status.completedMoves.map(\.id) == [finished.id])
}

// MARK: - Occurrence-aware status (retried ids)
//
// `Journal.status` used to compute `doneIDs.subtracting(undoneIDs)` and
// `doneIDs` as plain id sets, then filter *all* `.intent` entries by
// membership -- correct only if each id appears at most once. A retried id
// (undo-then-redo, or skip-then-retry) appears twice, and the old logic
// misclassified both intents together instead of judging only the most
// recent attempt. These two tests reproduce the exact sequences called out
// as broken and pin the fixed, occurrence-aware behavior.

@Test func retriedIDAfterUndoIsReportedAsCompletedNotOutstanding() throws {
    // intent + done + undone + intent + done: the id was moved, undone, and
    // redone. The old set-based logic put the id in `undoneIDs`, subtracted
    // it out of `doneIDs`, and landed *both* intents in `outstandingMoves` --
    // reporting a fully completed move as unfinished (a false "interrupted
    // run" prompt on relaunch). The fix judges only the most recent attempt,
    // whose outcome is `.done`.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")

    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)
    try journal.recordUndone(id: m.id)
    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)

    let status = try Journal.status(url: url)
    #expect(status.completedMoves.count == 1)
    #expect(status.completedMoves.map(\.id) == [m.id])
    #expect(status.outstandingMoves.isEmpty)
    #expect(!status.isIncomplete)
}

@Test func retriedIDAfterSkipIsReportedOnceNotTwice() throws {
    // intent + skipped + intent + done: the first attempt found its source
    // missing and was skipped; the retry succeeded. The old logic put the id
    // in `doneIDs` (present at all) and landed *both* intents in
    // `completedMoves` -- a caller reversing them (e.g. `undo`) would attempt
    // the same reversal twice. The fix reports only the most recent attempt.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")

    try journal.recordIntent(m)
    try journal.recordSkipped(id: m.id, reason: "source missing at apply time")
    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)

    let status = try Journal.status(url: url)
    #expect(status.completedMoves.count == 1)
    #expect(status.completedMoves.map(\.id) == [m.id])
    #expect(status.outstandingMoves.isEmpty)
    #expect(!status.isIncomplete)
}

// MARK: - Task 14: run-level markers (dismissal, library root)

@Test func aDismissedRunReadsAsCompleteEvenWithAnOutstandingSkip() throws {
    // Task 14, finding 1: the only way to stop a terminal, skip-only run
    // from resurfacing forever (the app never deletes a journal) is a
    // permanent, in-journal acknowledgment. `Journal.status` must honour it
    // directly -- `isIncomplete` becomes false the moment it's recorded,
    // even though the underlying skip is still, on its own, not a `.done`.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try journal.recordIntent(m)
    try journal.recordSkipped(id: m.id, reason: "source missing at apply time")

    #expect(try Journal.isIncomplete(url: url))

    try journal.recordDismissal()

    let status = try Journal.status(url: url)
    #expect(status.dismissed)
    #expect(!status.isIncomplete)
    #expect(try !Journal.isIncomplete(url: url))
    // The underlying classification of the move itself is untouched --
    // dismissal only changes how the *run* is reported, never what's
    // actually recorded about the move.
    #expect(status.outstandingMoves.map(\.id) == [m.id])
}

@Test func aDismissalMarkerDoesNotCrashOrCorruptPerMoveReadersOnceAppended() throws {
    // The marker's `id` is a fresh random UUID that never matches a real
    // move -- confirms `Journal.latestAttempts`/`Executor.reconcile`'s
    // per-move readers simply ignore it rather than misinterpreting it as an
    // attempt or an outcome for some other id.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let done = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try journal.recordIntent(done)
    try journal.recordDone(id: done.id)
    try journal.recordDismissal()
    try journal.recordLibraryRoot(URL(fileURLWithPath: "/Volumes/ExampleTestDisk"))

    let status = try Journal.status(url: url)
    #expect(status.completedMoves.map(\.id) == [done.id])
    #expect(status.outstandingMoves.isEmpty)
}

@Test func aDismissalIsScopedToItsPositionAndNewIntentsUnDismissIt() throws {
    // Task 14, round 4, finding D: a dismissed run is actionable (a
    // dismissed `.undone` row offers "Reapply This Run"; a dismissed row
    // that reconciles to `.interrupted` offers Resume), and both write
    // fresh `.intent` entries into the very same journal, never a fresh
    // file. If `wasDismissed` only asked "does a `.dismissed` line appear
    // anywhere," a crash partway through such a re-apply would leave the
    // journal reading as dismissed forever -- no recovery screen, and no
    // path through the app to undo the moves it did make. Scoping the
    // marker to its position -- dismissed only if nothing has happened
    // since -- fixes that: new activity un-dismisses it.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let m = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    try journal.recordIntent(m)
    try journal.recordDone(id: m.id)
    try journal.recordDismissal()

    #expect(Journal.wasDismissed(entries: try Journal.read(url: url)))

    // A resumed, previously-dismissed run writes a fresh `.intent` for the
    // work it's redoing -- simulated directly here rather than through
    // `Executor`, since the point under test is `wasDismissed`'s own rule.
    let m2 = move(from: "/lib/b.jpg", to: "/lib/x/b.jpg")
    try journal.recordIntent(m2)

    #expect(!Journal.wasDismissed(entries: try Journal.read(url: url)),
            "new activity after the dismissal marker must un-dismiss the journal")
}

@Test func libraryRootIsRecordedAndReadableAndNilWhenNeverSet() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let libraryRoot = URL(fileURLWithPath: "/Volumes/ExampleTestDisk")

    #expect(Journal.libraryRoot(entries: try Journal.read(url: url)) == nil)

    try journal.recordLibraryRoot(libraryRoot)
    #expect(Journal.libraryRoot(entries: try Journal.read(url: url)) == libraryRoot)
}

@Test func statusEntriesOverloadMatchesTheURLBasedOneOverASingleSharedRead() throws {
    // Task 14, finding 5: callers that need more than one view of a journal
    // (e.g. `ApplyEngine.findPreviousRuns`) must be able to decode it once
    // and share the result rather than re-reading the file per check.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    let finished = move(from: "/lib/a.jpg", to: "/lib/x/a.jpg")
    let pending = move(from: "/lib/b.jpg", to: "/lib/x/b.jpg")
    try journal.recordIntent(finished)
    try journal.recordDone(id: finished.id)
    try journal.recordIntent(pending)

    let entries = try Journal.read(url: url)
    let fromEntries = Journal.status(entries: entries)
    let fromURL = try Journal.status(url: url)
    #expect(fromEntries.completedMoves.map(\.id) == fromURL.completedMoves.map(\.id))
    #expect(fromEntries.outstandingMoves.map(\.id) == fromURL.outstandingMoves.map(\.id))
    #expect(fromEntries.isIncomplete == fromURL.isIncomplete)
}

// MARK: - I7: an unreadable journal is distinguishable from an absent one

@Test func readingAPresentButUnreadableJournalThrowsRatherThanReadingAsEmpty() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    try journal.recordIntent(move(from: "/lib/a.jpg", to: "/lib/x/a.jpg"))

    // Remove all permissions so the file exists but can't be opened for
    // reading -- distinct from the file simply being absent.
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path) }

    #expect(throws: (any Error).self) {
        try Journal.read(url: url)
    }
}

@Test func readingAnAbsentJournalStillReturnsNoEntriesRatherThanThrowing() throws {
    // The other half of the distinction I7 asks for: "file absent" must
    // stay a non-error, exactly as before -- only "file present but
    // unreadable" is new.
    let tmp = try TempDir()
    #expect(try Journal.read(url: tmp.url.appending(path: "does-not-exist.jsonl")).isEmpty)
}

@Test func undecodableLinesInTheMiddleAreCountedButATruncatedFinalLineIsNot() throws {
    // Hand-written directly (rather than mixing `Journal`'s own append with
    // a second, independent `FileHandle`, whose file offset wouldn't know
    // about the other's writes and would silently clobber them) -- the same
    // technique `aJournalWrittenBeforeTheUndoneStateWasAddedStillReadsCorrectly`
    // above uses. Layout: a well-formed line, a corrupt line strictly in the
    // middle (genuine corruption), then a second well-formed line, so the
    // corruption is unambiguously "in the middle," not this test's own
    // truncated tail.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let firstID = UUID()
    let secondID = UUID()
    let goodLine1 = #"{"id":"\#(firstID.uuidString)","state":"intent","from":"file:///lib/a.jpg","to":"file:///lib/x/a.jpg"}"#
    let corruptLine = "not valid json at all"
    let goodLine2 = #"{"id":"\#(secondID.uuidString)","state":"intent","from":"file:///lib/b.jpg","to":"file:///lib/x/b.jpg"}"#
    let content = [goodLine1, corruptLine, goodLine2].joined(separator: "\n") + "\n"
    try Data(content.utf8).write(to: url)

    let result = try Journal.readWithDiagnostics(url: url)
    #expect(result.entries.map(\.id) == [firstID, secondID])
    #expect(result.undecodableCount == 1, "the mid-file garbage line is real corruption and must be counted")
}

@Test func aTruncatedFinalLineIsToleratedAndNeverCountedAsUndecodable() throws {
    // Mirrors `aTruncatedFinalLineIsIgnoredRatherThanFailing` above, but
    // through the diagnostics entry point: a crash mid-write is a legitimate
    // artifact, not corruption, so it must not inflate `undecodableCount`.
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "journal.jsonl")
    let journal = try Journal(url: url)
    try journal.recordIntent(move(from: "/lib/a.jpg", to: "/lib/x/a.jpg"))

    let handle = try FileHandle(forWritingTo: url)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"id":"broken"#.utf8))
    try handle.close()

    let result = try Journal.readWithDiagnostics(url: url)
    #expect(result.entries.count == 1)
    #expect(result.undecodableCount == 0)
}

@Test func allJournalURLsEnumeratesNewestFirstFromAGivenDirectory() throws {
    let tmp = try TempDir()
    _ = try Journal(url: tmp.url.appending(path: "journal-20260101-000000.jsonl"))
    _ = try Journal(url: tmp.url.appending(path: "journal-20260601-120000.jsonl"))
    _ = try Journal(url: tmp.url.appending(path: "journal-20260301-000000.jsonl"))

    let found = Journal.allJournalURLs(in: tmp.url)
    #expect(found.map(\.lastPathComponent) == [
        "journal-20260601-120000.jsonl",
        "journal-20260301-000000.jsonl",
        "journal-20260101-000000.jsonl",
    ])
}
