import Testing
import Foundation
@testable import FotosortCore

/// `FileManager.enumerator(at:)` returns fully symlink-resolved paths (e.g.
/// `/private/var/...`), while `root.path` keeps `/var/...` unresolved — a
/// standard Foundation quirk on macOS, where `/var` is itself a symlink.
/// Resolving through `realpath` here keeps the prefix comparison below correct.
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
        let relative = String(url.path.dropFirst(rootPath.count + 1))
        result[relative] = try String(contentsOf: url, encoding: .utf8)
    }
    return result
}

private func move(_ root: URL, _ from: String, _ to: String) -> PlannedMove {
    PlannedMove(from: root.appending(path: from), to: root.appending(path: to),
                dateSource: .exif, resolution: .none)
}

@Test func appliesMovesAndCreatesDestinationFolders() throws {
    let tmp = try TempDir()
    try tmp.write("dump/IMG_1.HEIC", contents: "one")
    let journal = try Journal(url: tmp.url.appending(path: "j.jsonl"))

    try Executor(journal: journal).apply(
        [move(tmp.url, "dump/IMG_1.HEIC", "2025/september/iphone/IMG_1.HEIC")]
    ) { _ in }

    let after = try snapshot(tmp.url)
    #expect(after["2025/september/iphone/IMG_1.HEIC"] == "one")
    #expect(after["dump/IMG_1.HEIC"] == nil)
}

@Test func undoRestoresTheTreeExactly() throws {
    let tmp = try TempDir()
    try tmp.write("dump/IMG_1.HEIC", contents: "one")
    try tmp.write("dump/IMG_1.MOV", contents: "two")
    try tmp.write("old/P1.RW2", contents: "three")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    var before = try snapshot(tmp.url)
    before.removeValue(forKey: "j.jsonl")

    let moves = [
        move(tmp.url, "dump/IMG_1.HEIC", "2025/september/iphone/IMG_1.HEIC"),
        move(tmp.url, "dump/IMG_1.MOV", "2025/september/iphone/IMG_1.MOV"),
        move(tmp.url, "old/P1.RW2", "2016/march/lumix/P1.RW2"),
    ]
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 3)

    var after = try snapshot(tmp.url)
    after.removeValue(forKey: "j.jsonl")
    #expect(after == before)
}

@Test func resumeSkipsAlreadyCompletedMoves() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("b.jpg", contents: "b")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let first = move(tmp.url, "a.jpg", "2025/january/unknown/a.jpg")
    let second = move(tmp.url, "b.jpg", "2025/january/unknown/b.jpg")

    try Executor(journal: try Journal(url: journalURL)).apply([first]) { _ in }

    let remaining = try Executor.remaining([first, second], journalURL: journalURL)
    #expect(remaining.map(\.id) == [second.id])
}

@Test func destinationOccupiedIsSkippedRatherThanAbortingTheWholeRun() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("b.jpg", contents: "b")
    try tmp.write("x/b.jpg", contents: "already there")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let good = move(tmp.url, "a.jpg", "2025/january/unknown/a.jpg")
    let doomed = move(tmp.url, "b.jpg", "x/b.jpg")

    // No throw: the run completes despite one occupied destination.
    try Executor(journal: try Journal(url: journalURL)).apply([good, doomed]) { _ in }

    #expect(try snapshot(tmp.url)["2025/january/unknown/a.jpg"] == "a")
    // Never overwritten -- the destination-existence guard is unchanged;
    // only what happens on a hit (skip instead of abort) is different.
    #expect(try snapshot(tmp.url)["x/b.jpg"] == "already there")
    #expect(try snapshot(tmp.url)["b.jpg"] == "b")

    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(skipped.map(\.id) == [doomed.id])
    #expect(skipped[0].reason.contains("occupied"))

    // The completed move is still undoable, and the run converged: Resume
    // would find nothing genuinely stuck (the skip is retryable).
    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
}

@Test func progressIsReportedPerCompletedMove() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("b.jpg", contents: "b")
    var seen: [Int] = []

    try Executor(journal: try Journal(url: tmp.url.appending(path: "j.jsonl"))).apply([
        move(tmp.url, "a.jpg", "x/a.jpg"),
        move(tmp.url, "b.jpg", "x/b.jpg"),
    ]) { seen.append($0) }

    #expect(seen == [1, 2])
}

@Test func occupiedDestinationIsSkippedAndNeverOverwritten() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("x/a.jpg", contents: "different")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    // No throw -- see C1, fix 2.
    try Executor(journal: try Journal(url: journalURL))
        .apply([move(tmp.url, "a.jpg", "x/a.jpg")]) { _ in }

    // Never overwritten.
    #expect(try snapshot(tmp.url)["x/a.jpg"] == "different")
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")

    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(skipped.count == 1)
    #expect(skipped[0].reason.contains("occupied"))
}

// MARK: - Finding 1: an intent with no done is ambiguous, resolved via the filesystem

@Test func strandedMoveThatDemonstrablyHappenedIsUndoneAndNotReoffered() throws {
    // Simulates a process death between `moveItem` succeeding and `recordDone`
    // being durably written: the journal has an `.intent` but no `.done`, and the
    // file is already sitting at the destination.
    let tmp = try TempDir()
    try tmp.write("x/a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let stranded = move(tmp.url, "a.jpg", "x/a.jpg")
    try Journal(url: journalURL).recordIntent(stranded)

    let remaining = try Executor.remaining([stranded], journalURL: journalURL)
    #expect(remaining.isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)
}

@Test func strandedMoveThatNeverHappenedIsReofferedAndUndoLeavesItAlone() throws {
    // Same shape of journal — an `.intent` with no `.done` — but this time the
    // file is still sitting at the source: the move never actually happened.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let neverHappened = move(tmp.url, "a.jpg", "x/a.jpg")
    try Journal(url: journalURL).recordIntent(neverHappened)

    let remaining = try Executor.remaining([neverHappened], journalURL: journalURL)
    #expect(remaining.map(\.id) == [neverHappened.id])

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
}

@Test func ambiguousStrandedMoveIsSkippedAndSurfacedRatherThanGuessedAt() throws {
    // Neither the source nor the destination exists — e.g. the volume the file
    // lived on is gone. There is no way to tell whether the move happened, so
    // nothing should be moved, and the entry should be surfaced rather than
    // silently dropped.
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let unresolvable = move(tmp.url, "missing-source.jpg", "x/missing-dest.jpg")
    try Journal(url: journalURL).recordIntent(unresolvable)

    let remaining = try Executor.remaining([unresolvable], journalURL: journalURL)
    #expect(remaining.isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)

    let ambiguous = try Executor.ambiguousEntries(journalURL: journalURL)
    #expect(ambiguous.map(\.id) == [unresolvable.id])
}

// MARK: - Finding 2: undo must leave a journal that tells the truth

@Test func undoRecordsReversalsSoRemainingAndStatusReflectReality() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("b.jpg", contents: "b")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let first = move(tmp.url, "a.jpg", "x/a.jpg")
    let second = move(tmp.url, "b.jpg", "x/b.jpg")
    try Executor(journal: try Journal(url: journalURL)).apply([first, second]) { _ in }

    #expect(try Executor.remaining([first, second], journalURL: journalURL).isEmpty)
    #expect(try !Journal.isIncomplete(url: journalURL))

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 2)

    // After undo, both moves must be reported as outstanding again — the files
    // are genuinely back at their original paths.
    let remaining = try Executor.remaining([first, second], journalURL: journalURL)
    #expect(Set(remaining.map(\.id)) == Set([first.id, second.id]))

    let status = try Journal.status(url: journalURL)
    #expect(Set(status.outstandingMoves.map(\.id)) == Set([first.id, second.id]))
    #expect(status.completedMoves.isEmpty)
    #expect(try Journal.isIncomplete(url: journalURL))
}

@Test func aJournalWrittenBeforeTheUndoneStateWasAddedStillReadsCorrectly() throws {
    // Hand-write a journal using only the pre-existing `intent`/`done` vocabulary
    // — exactly what every journal on disk before this change contains — and
    // confirm it still decodes and behaves as a normal completed run.
    let tmp = try TempDir()
    try tmp.write("x/a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let id = UUID()
    let from = tmp.url.appending(path: "a.jpg")
    let to = tmp.url.appending(path: "x/a.jpg")

    func line(_ json: String) -> String { json + "\n" }
    let intentLine = """
    {"id":"\(id.uuidString)","state":"intent","from":"\(from.absoluteString)","to":"\(to.absoluteString)"}
    """
    let doneLine = """
    {"id":"\(id.uuidString)","state":"done"}
    """
    try Data((line(intentLine) + line(doneLine)).utf8).write(to: journalURL)

    let entries = try Journal.read(url: journalURL)
    #expect(entries.count == 2)
    #expect(entries[0].state == .intent)
    #expect(entries[1].state == .done)

    let status = try Journal.status(url: journalURL)
    #expect(status.completedMoves.map(\.id) == [id])
    #expect(status.outstandingMoves.isEmpty)

    let move = PlannedMove(id: id, from: from, to: to, dateSource: .exif, resolution: .none)
    #expect(try Executor.remaining([move], journalURL: journalURL).isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
}

// MARK: - Finding 3: AppleDouble companions move via their own explicit PlannedMove

@Test func appleDoubleCompanionMovesAndRestoresAlongsideItsPrimaryFile() throws {
    // `moveItem` does not carry `._` companions along implicitly — verified
    // empirically during review — so this proves the system-level behavior
    // instead: FileGrouper/Planner give the companion its own explicit
    // PlannedMove, and that move round-trips through apply/undo just like any
    // other file.
    //
    // Note: this checks paths directly with fileExists/contentsOf rather than
    // through the snapshot() helper used elsewhere, because FileManager's
    // directory enumerator silently hides `._` AppleDouble files by
    // convention — confirmed empirically here too — so snapshot() can't see
    // them at all.
    let tmp = try TempDir()
    let primarySource = try tmp.write("dump/IMG_1.HEIC", contents: "primary")
    let companionSource = try tmp.write("dump/._IMG_1.HEIC", contents: "companion")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let primaryDest = tmp.url.appending(path: "2025/september/iphone/IMG_1.HEIC")
    let companionDest = tmp.url.appending(path: "2025/september/iphone/._IMG_1.HEIC")

    let moves = [
        PlannedMove(from: primarySource, to: primaryDest, dateSource: .exif, resolution: .none),
        PlannedMove(from: companionSource, to: companionDest, dateSource: .exif, resolution: .none),
    ]
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }

    #expect(try String(contentsOf: primaryDest, encoding: .utf8) == "primary")
    #expect(try String(contentsOf: companionDest, encoding: .utf8) == "companion")
    #expect(!FileManager.default.fileExists(atPath: primarySource.path))
    #expect(!FileManager.default.fileExists(atPath: companionSource.path))

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 2)

    #expect(try String(contentsOf: primarySource, encoding: .utf8) == "primary")
    #expect(try String(contentsOf: companionSource, encoding: .utf8) == "companion")
    #expect(!FileManager.default.fileExists(atPath: primaryDest.path))
    #expect(!FileManager.default.fileExists(atPath: companionDest.path))
}

// MARK: - Regression: undo's own move+journal write is non-atomic too
//
// The prior fix round added `recordUndone` so `undo` writes its reversals to
// the journal, but that made `undo` do `moveItem` then `recordUndone` as two
// separate steps -- the same shape as `apply`'s `moveItem` then `recordDone`.
// If the process dies (or `recordUndone` throws) in the gap, the journal is
// left with `.intent` + `.done` and no `.undone`, while the file is actually
// back at `from`. These tests extend the same filesystem-probing
// reconciliation that already covers finding 1 (`.intent` with no `.done`)
// to this `.done`-with-no-`.undone` case.

@Test func doneWithoutUndoneButFileActuallyAtSourceIsReofferedAndUndoDoesNotLoseIt() throws {
    // Simulates a crash between `undo`'s `moveItem` succeeding and its
    // `recordUndone` being durably written: the journal says `.done` with no
    // `.undone`, but the file is genuinely back at `from`.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let entry = move(tmp.url, "a.jpg", "x/a.jpg")
    let journal = try Journal(url: journalURL)
    try journal.recordIntent(entry)
    try journal.recordDone(id: entry.id)
    // No recordUndone -- and no file at the destination either, because the
    // move really was reversed; only the journal record didn't catch up.

    // The move must be re-offered rather than silently trusted as done.
    let remaining = try Executor.remaining([entry], journalURL: journalURL)
    #expect(remaining.map(\.id) == [entry.id])

    // A second undo must not silently `continue` past this id into
    // invisibility -- it has nothing to do (the file is already home), so it
    // must neither move anything nor count a phantom restoration.
    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)
}

@Test func doneWithoutUndoneWithFileAtDestinationStillReadsAsDoneAndUndoesNormally() throws {
    // The inverse: `.done` with no `.undone`, and the file genuinely is still
    // at the destination -- the ordinary, overwhelmingly common case. The
    // added filesystem probe must not disturb this.
    let tmp = try TempDir()
    try tmp.write("x/a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let entry = move(tmp.url, "a.jpg", "x/a.jpg")
    let journal = try Journal(url: journalURL)
    try journal.recordIntent(entry)
    try journal.recordDone(id: entry.id)

    let remaining = try Executor.remaining([entry], journalURL: journalURL)
    #expect(remaining.isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)
}

@Test func doneWithoutUndoneAmbiguousWhenBothPathsExistIsSurfacedRatherThanGuessedAt() throws {
    // `.done` with no `.undone`, but both the source and destination paths
    // exist (e.g. something else was later written back to `from`). There is
    // no way to tell whether the move stands or was reversed, so nothing
    // should be touched, and the entry should surface as ambiguous.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "original")
    try tmp.write("x/a.jpg", contents: "moved")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let entry = move(tmp.url, "a.jpg", "x/a.jpg")
    let journal = try Journal(url: journalURL)
    try journal.recordIntent(entry)
    try journal.recordDone(id: entry.id)

    let remaining = try Executor.remaining([entry], journalURL: journalURL)
    #expect(remaining.isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)
    // Neither file was touched -- the ambiguity guard against overwriting.
    #expect(try snapshot(tmp.url)["a.jpg"] == "original")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == "moved")

    let ambiguous = try Executor.ambiguousEntries(journalURL: journalURL)
    #expect(ambiguous.map(\.id) == [entry.id])
}

// MARK: - Adjacent fix: undo must not create a journal that didn't already exist

@Test func undoOnNonexistentJournalDoesNotCreateOne() throws {
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "does-not-exist.jsonl")

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)
    #expect(!FileManager.default.fileExists(atPath: journalURL.path))
}


@Test func sourceMissingDuringApplyIsSkippedAndOtherMovesStillComplete() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let good = move(tmp.url, "a.jpg", "x/a.jpg")
    let vanished = move(tmp.url, "missing.jpg", "x/missing.jpg")

    // No throw: the whole run completes despite one vanished source.
    try Executor(journal: try Journal(url: journalURL)).apply([good, vanished]) { _ in }

    #expect(try snapshot(tmp.url)["x/a.jpg"] == "a")

    // The caller can see which move was skipped, and why -- not merely a count.
    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(skipped.map(\.id) == [vanished.id])
    #expect(skipped[0].from == vanished.from)
    #expect(skipped[0].to == vanished.to)
    #expect(!skipped[0].reason.isEmpty)
}

@Test func skippedMoveStaysInTheJournalAndIsNotReversedByUndoButIsRetryable() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let good = move(tmp.url, "a.jpg", "x/a.jpg")
    let vanished = move(tmp.url, "missing.jpg", "x/missing.jpg")
    try Executor(journal: try Journal(url: journalURL)).apply([good, vanished]) { _ in }

    // A skipped move was never performed, so undo must not try to reverse it --
    // only the one real move should be counted and undone.
    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)

    // It must not silently vanish from the record after undo runs.
    let skippedAfterUndo = try Executor.skippedMoves(journalURL: journalURL)
    #expect(skippedAfterUndo.map(\.id) == [vanished.id])

    // And a resume may legitimately retry it.
    let remaining = try Executor.remaining([vanished], journalURL: journalURL)
    #expect(remaining.map(\.id) == [vanished.id])
}

@Test func aMissingSourceAndAnOccupiedDestinationCanBothBeSkippedInTheSameRun() throws {
    // C1, fix 2: a destination conflict no longer aborts the run -- it's an
    // ordinary, retryable skip, exactly like a missing source. Both shapes
    // can coexist in the same run without either one costing the other's
    // progress.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("x/a.jpg", contents: "already there")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let vanished = move(tmp.url, "missing.jpg", "w/missing.jpg")
    let occupied = move(tmp.url, "a.jpg", "x/a.jpg")

    // No throw.
    try Executor(journal: try Journal(url: journalURL)).apply([vanished, occupied]) { _ in }

    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(Set(skipped.map(\.id)) == Set([vanished.id, occupied.id]))
    #expect(skipped.first { $0.id == vanished.id }?.reason.contains("missing") == true)
    #expect(skipped.first { $0.id == occupied.id }?.reason.contains("occupied") == true)
    // The pre-existing destination file is untouched -- never overwritten.
    #expect(try snapshot(tmp.url)["x/a.jpg"] == "already there")
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
}

// MARK: - Regression: the journal is occurrence-aware, not id-aware
//
// Retrying a previously-skipped move through the same journal appends a
// *second* `.intent` for the same id. Before this fix, every reader here
// keyed purely by id: `skippedIDs` kept excluding both `.intent` occurrences
// from the filesystem probe forever (so a retried-and-succeeded move could
// never become `effectivelyDone`), and `skippedMoves`'s
// `Dictionary(uniqueKeysWithValues:)` flatly crashed the instant any id had
// two `.intent` lines. What must matter is only the *most recent* attempt for
// each id.

@Test func skippedThenRetriedAndSucceededIsReconciledCorrectly() throws {
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let move1 = move(tmp.url, "a.jpg", "x/a.jpg")

    // First apply: the source doesn't exist yet, so the move is skipped.
    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }
    #expect(try Executor.skippedMoves(journalURL: journalURL).map(\.id) == [move1.id])

    // The file shows up (e.g. the transient exFAT sidecar reappears), and a
    // resume retries the same move id through the same journal, this time
    // succeeding.
    try tmp.write("a.jpg", contents: "a")
    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }

    // A move skipped once and then successfully retried must stop being
    // offered for retry...
    #expect(try Executor.remaining([move1], journalURL: journalURL).isEmpty)
    // ...must no longer be reported as skipped (its latest attempt succeeded)...
    #expect(try Executor.skippedMoves(journalURL: journalURL).isEmpty)
    // ...and must be reversible by undo, since it really did move.
    #expect(try snapshot(tmp.url)["x/a.jpg"] == "a")
    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)
}

@Test func skippedTwiceInARowIsStillSkippedStillRetryableAndNotUndone() throws {
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let move1 = move(tmp.url, "a.jpg", "x/a.jpg")

    // Skipped on the first attempt (source missing)...
    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }
    // ...and skipped again on a retry (source still missing).
    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }

    // Two `.intent` entries now exist for the same id -- must not crash, and
    // must still report exactly one skip (the latest attempt).
    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(skipped.map(\.id) == [move1.id])

    // Still retryable...
    #expect(try Executor.remaining([move1], journalURL: journalURL).map(\.id) == [move1.id])
    // ...and undo must not try to reverse a move that was never performed.
    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 0)
    #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "x/a.jpg").path))
}

@Test func skippedMovesDoesNotCrashWhenAnIdHasMultipleIntentEntries() throws {
    let tmp = try TempDir()

    // Shape 1: retry succeeded.
    let succeededJournalURL = tmp.url.appending(path: "succeeded.jsonl")
    let succeededMove = move(tmp.url, "s.jpg", "x/s.jpg")
    try Executor(journal: try Journal(url: succeededJournalURL)).apply([succeededMove]) { _ in }
    try tmp.write("s.jpg", contents: "s")
    try Executor(journal: try Journal(url: succeededJournalURL)).apply([succeededMove]) { _ in }
    #expect(try Executor.skippedMoves(journalURL: succeededJournalURL).isEmpty)

    // Shape 2: retry skipped again.
    let reSkippedJournalURL = tmp.url.appending(path: "reskipped.jsonl")
    let reSkippedMove = move(tmp.url, "missing.jpg", "x/missing.jpg")
    try Executor(journal: try Journal(url: reSkippedJournalURL)).apply([reSkippedMove]) { _ in }
    try Executor(journal: try Journal(url: reSkippedJournalURL)).apply([reSkippedMove]) { _ in }
    #expect(try Executor.skippedMoves(journalURL: reSkippedJournalURL).map(\.id) == [reSkippedMove.id])
}

// MARK: - Task 14, findings 1-3: runSummary is the single, reconciled source
// of truth for both a run's counts and its classification -- built from the
// exact same `reconcile` pass `remaining`/`undo` use, so it can never
// describe a different reality than what those two functions actually do.

@Test func runSummaryClassifiesGenuinelyOutstandingWorkAsInterrupted() throws {
    let tmp = try TempDir()
    try tmp.write("x/a.jpg", contents: "a") // already moved for real
    try tmp.write("b.jpg", contents: "b")   // never touched
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)
    let finished = move(tmp.url, "a.jpg", "x/a.jpg")
    let pending = move(tmp.url, "b.jpg", "x/b.jpg")
    try journal.recordIntent(finished)
    try journal.recordDone(id: finished.id)
    try journal.recordIntent(pending)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .interrupted)
    #expect(summary.completedCount == 1)
    #expect(summary.outstandingCount == 1)
    #expect(summary.skipped.isEmpty)
    #expect(summary.ambiguous.isEmpty)
}

@Test func runSummaryClassifiesASkipOnlyRunAsFinishedWithSkips() throws {
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let vanished = move(tmp.url, "missing.jpg", "x/missing.jpg")
    try Executor(journal: try Journal(url: journalURL)).apply([vanished]) { _ in }

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .finishedWithSkips)
    #expect(summary.completedCount == 0)
    #expect(summary.outstandingCount == 0, "a skip is not ordinary outstanding work -- Resume can't make it converge")
    #expect(summary.skipped.map(\.id) == [vanished.id])
}

@Test func runSummaryClassifiesAFullyUndoneRunAsUndoneNotInterrupted() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let m = move(tmp.url, "a.jpg", "x/a.jpg")
    try Executor(journal: try Journal(url: journalURL)).apply([m]) { _ in }
    #expect(try Executor.undo(journalURL: journalURL) == 1)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .undone)
    #expect(summary.completedCount == 0)
    #expect(summary.outstandingCount == 0)
}

@Test func runSummaryClassifiesTheStrandedButActuallyDoneShapeAsCleanWithNonzeroCompleted() throws {
    // Task 14, finding 3: `moveItem` succeeded but `recordDone` never
    // landed. Nothing is genuinely outstanding once the filesystem is
    // consulted, but `completedCount` must not read zero, or "Undo
    // Everything" would be wrongly hidden for a run `Executor.undo` can
    // still reverse.
    let tmp = try TempDir()
    try tmp.write("x/a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let stranded = move(tmp.url, "a.jpg", "x/a.jpg")
    try Journal(url: journalURL).recordIntent(stranded)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .clean)
    #expect(summary.completedCount == 1)
    #expect(summary.outstandingCount == 0)
}

@Test func doneThenUndoneThenReappliedEndsUpReportedAsDone() throws {
    // The general "most recent attempt wins" rule, exercised without any
    // skip involved at all: done, undone, then a fresh successful attempt
    // through the same journal for the same move id.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let move1 = move(tmp.url, "a.jpg", "x/a.jpg")

    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }
    #expect(try Executor.undo(journalURL: journalURL) == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")

    // Re-applied through the same journal: a second `.intent` for the same id.
    try Executor(journal: try Journal(url: journalURL)).apply([move1]) { _ in }

    #expect(try snapshot(tmp.url)["x/a.jpg"] == "a")
    #expect(try Executor.remaining([move1], journalURL: journalURL).isEmpty)

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 1)
    #expect(try snapshot(tmp.url)["a.jpg"] == "a")
    #expect(try snapshot(tmp.url)["x/a.jpg"] == nil)
}

// MARK: - Task 14, round 3: fixing the six issues the previous round introduced

@Test func aRunWithBothSkippedAndAmbiguousEntriesIsClassifiedNeedsAttentionNotFinishedWithSkips() throws {
    // Round 3, finding 1: on this drive, both are likely together -- a `._`
    // sidecar skipped at the source, and another recreated at a source
    // already moved from. Ambiguity must dominate so this run is never
    // reachable through a one-click Dismiss.
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)

    // Ambiguous: recorded done, but the filesystem shows the file at both
    // its original and its planned location.
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("x/a.jpg", contents: "a-recreated")
    let ambiguousMove = move(tmp.url, "a.jpg", "x/a.jpg")
    try journal.recordIntent(ambiguousMove)
    try journal.recordDone(id: ambiguousMove.id)

    // Skipped: source missing at apply time.
    let skippedMove = move(tmp.url, "missing.jpg", "x/missing.jpg")
    try journal.recordIntent(skippedMove)
    try journal.recordSkipped(id: skippedMove.id, reason: "source missing at apply time")

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .needsAttention,
            "an unresolved ambiguity must never be buried under a dismissible skip classification")
    #expect(summary.ambiguous.map(\.id) == [ambiguousMove.id])
    #expect(summary.skipped.map(\.id) == [skippedMove.id])
}

@Test func runSummaryClassifiesAnAmbiguousOnlyRunAsNeedsAttentionNotInterrupted() throws {
    // Round 3, finding 6: an ambiguous-only run must not say "some moves are
    // still outstanding" next to a `0 remaining` stat -- it needs its own,
    // honest name. This is also exactly the shape reconciling any past run
    // against an unmounted volume produces.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("x/a.jpg", contents: "a-recreated")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)
    let ambiguousMove = move(tmp.url, "a.jpg", "x/a.jpg")
    try journal.recordIntent(ambiguousMove)
    try journal.recordDone(id: ambiguousMove.id)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .needsAttention)
    #expect(summary.outstandingCount == 0)
    #expect(summary.ambiguous.map(\.id) == [ambiguousMove.id])
}

@Test func movedCountStaysHonestWhenTheLibraryVolumeVanishesMidRun() throws {
    // Round 3, finding 4: the headline "moved" count must stay true even
    // when the filesystem can't be probed. Moving the whole "library" out
    // from under the journal after a successful apply is, from the
    // filesystem's point of view, indistinguishable from the volume being
    // unplugged -- every `fileExists` for a path under it now reads false.
    let journalDir = try TempDir() // stands in for the internal disk
    let libraryDir = try TempDir() // stands in for the exFAT volume
    try libraryDir.write("a.jpg", contents: "a")
    try libraryDir.write("b.jpg", contents: "b")
    let journalURL = journalDir.url.appending(path: "j.jsonl")
    let moves = [move(libraryDir.url, "a.jpg", "x/a.jpg"), move(libraryDir.url, "b.jpg", "x/b.jpg")]

    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }
    #expect(FileManager.default.fileExists(atPath: libraryDir.url.appending(path: "x/a.jpg").path),
            "sanity check: both moves really happened before the volume 'vanishes'")

    // Test-only: Sources/ never calls removeItem; this simulates a volume
    // disconnecting, not a deletion the app itself performs.
    try FileManager.default.removeItem(at: libraryDir.url)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.movedCount == 2, "the journal's own .done records are a fact regardless of whether the volume can be probed")
    #expect(summary.completedCount == 0, "the filesystem probe can't confirm anything once the volume is gone")
    #expect(summary.ambiguous.count == 2)
    #expect(summary.classification == .needsAttention)
}

@Test func runSummaryDescribesAPartiallyUndoneRunHonestly() throws {
    // Round 3, finding 5: `Executor.undo` silently leaves a move alone if
    // its `from` already exists by the time it gets to it -- e.g. a
    // recreated AppleDouble sidecar -- so a run can end up genuinely
    // partially undone with no error at all. The journal shape below is
    // exactly what that produces: one move still standing, one reversed.
    let tmp = try TempDir()
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)

    try tmp.write("x/a.jpg", contents: "a")
    let stillStanding = move(tmp.url, "a.jpg", "x/a.jpg")
    try journal.recordIntent(stillStanding)
    try journal.recordDone(id: stillStanding.id)

    try tmp.write("b.jpg", contents: "b")
    let reversed = move(tmp.url, "b.jpg", "x/b.jpg")
    try journal.recordIntent(reversed)
    try journal.recordDone(id: reversed.id)
    try journal.recordUndone(id: reversed.id)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .undone, "the offered action (Undo Everything / Reapply) is right even though something is still standing")
    #expect(summary.completedCount == 1, "move A genuinely still stands -- must not be described as fully in effect")
    #expect(summary.undoneCount == 1)
}

@Test func cleanAndUndoneClassificationsAreReachedIndependentlyOfSkipsOrAmbiguity() throws {
    // Round 3, finding 3: `.clean` and `.undone` are more common than
    // `.finishedWithSkips` in practice, and both need to be reachable
    // terminal states with nothing skipped/ambiguous muddying them.
    let tmp = try TempDir()

    try tmp.write("x/a.jpg", contents: "a")
    let cleanJournalURL = tmp.url.appending(path: "clean.jsonl")
    try Journal(url: cleanJournalURL).recordIntent(move(tmp.url, "a.jpg", "x/a.jpg"))
    #expect(try Executor.runSummary(journalURL: cleanJournalURL).classification == .clean)

    try tmp.write("b.jpg", contents: "b")
    let undoneJournalURL = tmp.url.appending(path: "undone.jsonl")
    let undoneMove = move(tmp.url, "b.jpg", "x/b.jpg")
    try Executor(journal: try Journal(url: undoneJournalURL)).apply([undoneMove]) { _ in }
    #expect(try Executor.undo(journalURL: undoneJournalURL) == 1)
    #expect(try Executor.runSummary(journalURL: undoneJournalURL).classification == .undone)
}

// MARK: - Task 14, round 4: fixing four issues the previous round left open or introduced

@Test func aMountedVolumeAmbiguityIsDescribedAsAmbiguityNotADisconnectedDrive() throws {
    // Round 4, finding B: `.needsAttention` has two real shapes that must
    // not share one message. When the volume never answers at all, every
    // `fileExists` reads false and `completedCount` stays zero -- that's
    // the disconnected-drive shape. But the likely shape on this drive is
    // 264,769 confirmed moves *and* one genuinely ambiguous recreated `._`
    // sidecar in the same run: the volume plainly answered for the other
    // moves (`completedCount > 0`), so this run's ambiguity is a real,
    // standing fact about specific files, not a disconnected drive.
    let tmp = try TempDir()
    try tmp.write("x/confirmed.jpg", contents: "already moved")
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("x/a.jpg", contents: "a-recreated") // both exist: ambiguous
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)

    let confirmed = move(tmp.url, "confirmed.jpg", "x/confirmed.jpg")
    try journal.recordIntent(confirmed) // no .done -- stranded but standing

    let ambiguousMove = move(tmp.url, "a.jpg", "x/a.jpg")
    try journal.recordIntent(ambiguousMove)
    try journal.recordDone(id: ambiguousMove.id)

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .needsAttention)
    #expect(summary.completedCount > 0, "the volume answered for the other move -- this is not a disconnected drive")
    #expect(summary.ambiguous.map(\.id) == [ambiguousMove.id])
}

@Test func reportedMovedCountIncludesAStrandedButFilesystemConfirmedMove() throws {
    // Round 4, finding C: `movedCount` alone (a `.done` record and nothing
    // else) undercounts the archetypal crash shape -- `moveItem` succeeded
    // but the process died before `recordDone` landed. A user-facing
    // "moved" total must include what the filesystem actually confirms,
    // not just what the journal happened to durably record.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let journal = try Journal(url: journalURL)
    let stranded = move(tmp.url, "a.jpg", "x/a.jpg")
    try journal.recordIntent(stranded)
    try FileManager.default.createDirectory(at: tmp.url.appending(path: "x"), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: tmp.url.appending(path: "a.jpg"), to: tmp.url.appending(path: "x/a.jpg"))
    // `recordDone` deliberately never called -- simulates the crash gap.

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .clean)
    #expect(summary.completedCount == 1)
    #expect(summary.movedCount == 0, "the bare .done-record floor stays honestly zero on its own")
    #expect(summary.reportedMovedCount == 1, "the union is what a user should be shown as \"moved\"")
}

@Test func reportedMovedCountExcludesADoneMoveReversedOutsideExecutorUndo() throws {
    // Round 4, finding C: a move whose `.done` record still says it
    // happened, but the filesystem now shows it back at `from` (reversed by
    // something other than `Executor.undo`, e.g. by hand), must not be
    // counted as both "moved" and "remaining" for the same file -- the
    // exact double-count `movedCount` alone produced.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let m = move(tmp.url, "a.jpg", "x/a.jpg")
    try Executor(journal: try Journal(url: journalURL)).apply([m]) { _ in }

    // Manually reverse it outside the app -- no `.undone` record written.
    try FileManager.default.moveItem(at: tmp.url.appending(path: "x/a.jpg"), to: tmp.url.appending(path: "a.jpg"))

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.classification == .interrupted)
    #expect(summary.outstandingCount == 1)
    #expect(summary.reportedMovedCount == 0, "the same file must not also read as moved")
    #expect(summary.movedCount == 1, "the bare .done-record floor still reflects the old record on its own -- exactly why it isn't shown to the user")
}

// MARK: - C1, fix 3: a "vacating" move runs before the move that wants its slot

@Test func aVacatingMoveIsOrderedBeforeTheIncomingMoveThatWantsItsSlot() throws {
    // The exact reported trace: a source folder that sorts ahead of the
    // year/month/camera tree (`100_MSDCF`) claims a destination a
    // pre-existing, already-in-place file gets displaced from into
    // `_duplicates/`. Destination-folder order alone runs the incoming move
    // first (`2015/...` sorts before `_duplicates/...`) and finds the slot
    // still occupied. The topological reorder must run the vacating move
    // first so both moves succeed outright, with nothing skipped at all.
    let tmp = try TempDir()
    try tmp.write("100_MSDCF/DSC001.JPG", contents: "incoming")
    try tmp.write("2015/june/sony/DSC001.JPG", contents: "displaced")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let incoming = move(tmp.url, "100_MSDCF/DSC001.JPG", "2015/june/sony/DSC001.JPG")
    let vacating = move(tmp.url, "2015/june/sony/DSC001.JPG", "_duplicates/2015/june/sony/DSC001.JPG")

    // Order in the input array deliberately matches plain destination-folder
    // order (incoming's destination folder sorts before vacating's) -- the
    // exact shape that used to throw before the reorder existed.
    try Executor(journal: try Journal(url: journalURL)).apply([incoming, vacating]) { _ in }

    #expect(try snapshot(tmp.url)["2015/june/sony/DSC001.JPG"] == "incoming")
    #expect(try snapshot(tmp.url)["_duplicates/2015/june/sony/DSC001.JPG"] == "displaced")
    #expect(try Executor.skippedMoves(journalURL: journalURL).isEmpty,
            "the reorder should resolve this cleanly -- nothing should need the fix-2 skip fallback")
}

@Test func planThenApplyEndToEndResolvesTheDisplacedInPlaceFileShape() throws {
    // The integration shape C1 asks for: Planner produces the plan (a
    // source folder sorting ahead of the destination tree claims a slot a
    // pre-existing file occupies), and Executor.apply actually executes it
    // correctly end to end, not just when the two moves are hand-built.
    let tmp = try TempDir()
    try tmp.write("100_MSDCF/DSC001.JPG", contents: "incoming")
    try tmp.write("2015/june/sony/DSC001.JPG", contents: "displaced")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let classifier = Classifier(calendar: calendar)
    let planner = Planner(classifier: classifier, libraryRoot: tmp.url) { _ in "unique" }

    // 2015-06-15 12:00:00 UTC -- lands in "2015/june" either way, so both
    // files' own EXIF metadata (below) genuinely computes to the same
    // "2015/june/sony" folder the occupant is already sitting in.
    let sonyJuneDate = Date(timeIntervalSince1970: 1_434_369_600)
    let sonyMeta = RawMetadata(date: sonyJuneDate, dateSource: .exif, make: "SONY", model: "DSC")

    let files = [
        ScannedFile(url: tmp.url.appending(path: "100_MSDCF/DSC001.JPG"), size: 100,
                    modificationDate: sonyJuneDate, kind: .still),
        ScannedFile(url: tmp.url.appending(path: "2015/june/sony/DSC001.JPG"), size: 100,
                    modificationDate: sonyJuneDate, kind: .still),
    ]
    let groups = FileGrouper.group(files)
    let metadata: [URL: RawMetadata] = [
        tmp.url.appending(path: "100_MSDCF/DSC001.JPG"): sonyMeta,
        tmp.url.appending(path: "2015/june/sony/DSC001.JPG"): sonyMeta,
    ]
    let moves = try planner.plan(groups: groups, metadata: metadata)

    // The file already in its destination keeps its slot (Planner claims
    // in-place groups first); the incoming copy, sorting earlier, is the
    // one diverted. The organised file is never touched at all.
    #expect(moves.count == 1)
    #expect(moves[0].from.path == tmp.url.appending(path: "100_MSDCF/DSC001.JPG").path)
    #expect(moves[0].resolution == .duplicate)

    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }

    #expect(try snapshot(tmp.url)["2015/june/sony/DSC001.JPG"] == "displaced")
    #expect(try snapshot(tmp.url)["_duplicates/100_MSDCF/DSC001.JPG"] == "incoming")
    #expect(try Executor.skippedMoves(journalURL: journalURL).isEmpty)
}

@Test func planThenApplyEndToEndResolvesTheCaseInsensitiveSelfMoveShape() throws {
    // Case B: a pre-existing `2015/June/Sony/` folder (common in a
    // hand-organised library) differs only in case from what `Classifier`
    // computes (`2015/june/sony/`). Before the Planner fix, the in-place
    // short-circuit's case-sensitive `==` failed to recognise this file as
    // already home, planning a move of the file onto itself -- which
    // `Executor.apply` cannot perform (source and destination are the same
    // path). After the fix, no move is planned for it at all.
    let tmp = try TempDir()
    try tmp.write("2015/June/Sony/DSC001.JPG", contents: "already home")

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let classifier = Classifier(calendar: calendar)
    let planner = Planner(classifier: classifier, libraryRoot: tmp.url) { _ in "unique" }

    // 2015-06-15 12:00:00 UTC -- computes to "2015/june", matching
    // "2015/June" case-insensitively.
    let sonyJuneDate = Date(timeIntervalSince1970: 1_434_369_600)
    let fileURL = tmp.url.appending(path: "2015/June/Sony/DSC001.JPG")
    let file = ScannedFile(url: fileURL, size: 100, modificationDate: sonyJuneDate, kind: .still)
    let groups = FileGrouper.group([file])
    let metadata: [URL: RawMetadata] = [
        fileURL: RawMetadata(date: sonyJuneDate, dateSource: .exif, make: "SONY", model: "DSC"),
    ]
    let moves = try planner.plan(groups: groups, metadata: metadata)

    #expect(moves.isEmpty, "the file is already home (modulo case) -- no move, and certainly no self-move, should be planned")
}

@Test func aTrueTwoFileSwapCannotBeFullyOrderedButNeitherFileIsLostOrOverwritten() throws {
    // A genuine cycle: two files whose planned destinations are each other's
    // current location. `topologicallyOrdered` can't fully order this (each
    // node depends on the other), so it falls back to base order for both
    // rather than hang or crash. Either way, this app cannot perform an
    // actual swap without ever overwriting or deleting a file: each
    // destination is occupied by the *other* file from the very first
    // moment `apply` looks at it, regardless of order, so both moves are
    // safely skipped (fix 2) and nothing moves at all -- not a partial,
    // data-losing swap.
    let tmp = try TempDir()
    try tmp.write("p.jpg", contents: "at-p")
    try tmp.write("q.jpg", contents: "at-q")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let pToQ = move(tmp.url, "p.jpg", "q.jpg")
    let qToP = move(tmp.url, "q.jpg", "p.jpg")

    // Must not hang, crash, or throw an uncaught error.
    try Executor(journal: try Journal(url: journalURL)).apply([pToQ, qToP]) { _ in }

    // Neither file moved, and neither was overwritten.
    let after = try snapshot(tmp.url)
    #expect(after["p.jpg"] == "at-p")
    #expect(after["q.jpg"] == "at-q")

    // Both are on record as skipped, not silently lost.
    let skipped = try Executor.skippedMoves(journalURL: journalURL)
    #expect(Set(skipped.map(\.id)) == Set([pToQ.id, qToP.id]))
    #expect(skipped.allSatisfy { $0.reason.contains("occupied") })
}

@Test func topologicalOrderingIsANoOpWhenNoMoveDependsOnAnother() throws {
    // The common case -- no move's `from` is another move's `to` -- must
    // still order purely by destination folder, exactly as before this fix
    // (locality matters on exFAT).
    let a = move(URL(fileURLWithPath: "/lib"), "a.jpg", "z/a.jpg")
    let b = move(URL(fileURLWithPath: "/lib"), "b.jpg", "m/b.jpg")
    let c = move(URL(fileURLWithPath: "/lib"), "c.jpg", "a/c.jpg")

    let ordered = Executor.topologicallyOrdered([a, b, c])
    #expect(ordered.map(\.id) == [c.id, b.id, a.id])
}

// MARK: - I6: a caller-supplied cancellation flag stops the run at a clean boundary

@Test func cancellationStopsTheRunBeforeTheNextMoveWithoutLosingAnything() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    try tmp.write("b.jpg", contents: "b")
    try tmp.write("c.jpg", contents: "c")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    let moves = [
        move(tmp.url, "a.jpg", "x/a.jpg"),
        move(tmp.url, "b.jpg", "x/b.jpg"),
        move(tmp.url, "c.jpg", "x/c.jpg"),
    ]

    var completed = 0
    #expect(throws: ExecutorError.cancelled) {
        try Executor(journal: try Journal(url: journalURL)).apply(moves, isCancelled: { completed >= 1 }) { done in
            completed = done
        }
    }

    // Exactly one move happened before the cancellation was observed at the
    // next clean boundary; the rest are untouched, not partially moved.
    #expect(completed == 1)
    let snap = try snapshot(tmp.url)
    let movedCount = [snap["x/a.jpg"], snap["x/b.jpg"], snap["x/c.jpg"]].compactMap { $0 }.count
    #expect(movedCount == 1)

    // Everything is safely resumable: the moved one reads as effectively
    // done, and the rest are genuinely outstanding, exactly like any other
    // interrupted run.
    let remaining = try Executor.remaining(moves, journalURL: journalURL)
    #expect(remaining.count == 2)
}

@Test func defaultIsCancelledNeverStopsARun() throws {
    // Every existing caller (and every other test in this file) calls
    // `apply` without `isCancelled` at all -- the default must behave
    // exactly as if cancellation didn't exist.
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "a")
    let journalURL = tmp.url.appending(path: "j.jsonl")

    try Executor(journal: try Journal(url: journalURL))
        .apply([move(tmp.url, "a.jpg", "x/a.jpg")]) { _ in }

    #expect(try snapshot(tmp.url)["x/a.jpg"] == "a")
}
