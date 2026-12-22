import Testing
import Foundation
import FotosortCore
@testable import FotosortApp

// Regressions found in the December 2026 code review: each one failed before
// its fix.

private func mv(_ root: URL, _ from: String, _ to: String) -> PlannedMove {
    PlannedMove(from: root.appending(path: from), to: root.appending(path: to), dateSource: .exif, resolution: .none)
}

private func exists(_ root: URL, _ path: String) -> Bool {
    FileManager.default.fileExists(atPath: root.appending(path: path).path)
}

struct ReviewRegressionTests {
    /// `_archive/` sorts before `_duplicates/`, so replaying the recorded
    /// folder move with the file moves archived a file still waiting to go.
    @Test func reapplyingAnUndoneRunArchivesFoldersOnlyAfterTheirFiles() throws {
        let support = try TempDir(), tmp = try TempDir()
        try tmp.write("dump/a.jpg", contents: "a")
        try tmp.write("dump/b.jpg", contents: "b")
        let journalURL = support.url.appending(path: "journal-1.jsonl")
        let moves = [mv(tmp.url, "dump/a.jpg", "2025/a.jpg"), mv(tmp.url, "dump/b.jpg", "_duplicates/dump/b.jpg")]
        _ = ApplyEngine.apply(moves, journalURL: journalURL, libraryRoot: tmp.url) { _, _ in }
        #expect(exists(tmp.url, "_archive/dump"))
        guard case .success = ApplyEngine.undo(journalURL: journalURL) else { Issue.record("undo failed"); return }

        let run = PreviousRun(journalURL: journalURL, libraryRoot: tmp.url, detail: .unreconciled)
        let outcome = ApplyEngine.apply(try ApplyEngine.candidateMoves(for: run), journalURL: journalURL) { _, _ in }
        guard case .success(let completed, let archived, let skipped, _) = outcome else {
            Issue.record("expected success, got \(outcome)"); return
        }
        #expect(completed == 2)
        #expect(archived == 1)
        #expect(skipped.isEmpty)
        #expect(exists(tmp.url, "_duplicates/dump/b.jpg"))
        #expect(try Executor.runSummary(journalURL: journalURL).classification == .clean)
    }

    @Test func sidecarsAreNeverReadAndUnreadableResultsAreNeverCached() throws {
        let tmp = try TempDir(), support = try TempDir()
        for name in ["a.jpg", "a.xmp", "._a.jpg", "bad.jpg"] { try tmp.write(name) }
        final class Reads: @unchecked Sendable {
            let lock = NSLock(); var names: [String] = []
            func add(_ n: String) { lock.lock(); names.append(n); lock.unlock() }
        }
        func scan() -> [String] {
            let reads = Reads(), finished = DispatchSemaphore(value: 0)
            ScanEngine.run(root: tmp.url, cancellation: ScanCancellation(), dependencies: .init(
                cacheURL: support.url.appending(path: "cache.json"),
                readMetadata: { url, _ in
                    reads.add(url.lastPathComponent)
                    return RawMetadata(unreadable: url.lastPathComponent == "bad.jpg")
                })) { _ in } onFinished: { _ in finished.signal() }
            _ = waitWithTimeout(finished)
            return reads.names.sorted()
        }
        #expect(scan() == ["a.jpg", "bad.jpg"])
        // A cable glitch reads as "can't be opened"; the next scan must retry.
        #expect(scan() == ["bad.jpg"])
    }

    /// A slow re-plan of the old folder finishing late must not replace the
    /// plan (or lack of one) the user has since moved on to.
    @MainActor @Test func aReplanAbandonedByStartOverIsDropped() async throws {
        let tmp = try TempDir(), support = try TempDir()
        try tmp.write("dump/a.jpg")
        let model = AppModel()
        model.libraryRoot = tmp.url
        await withCheckedContinuation { done in
            model.testDidReceiveFinishCallback = { _ in done.resume() }
            model.startScan(dependencies: .init(cacheURL: support.url.appending(path: "c.json"),
                                                readMetadata: { _, _ in RawMetadata() }))
        }
        #expect(model.moves.count == 1)
        model.replan()
        model.startOver()
        #expect(!model.isReplanning)
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.moves.isEmpty)
    }

    @MainActor @Test func aFailedRunIsListedUnderPreviousRunsWithoutARelaunch() async throws {
        let tmp = try TempDir(), support = try TempDir()
        try tmp.write("a.jpg")
        try tmp.write("x") // a file where the plan needs a folder
        let model = AppModel()
        func apply(_ start: () -> Void) async {
            await withCheckedContinuation { done in
                model.testDidFinishApply = { done.resume() }
                start()
            }
        }
        model.moves = [mv(tmp.url, "a.jpg", "x/a.jpg")]
        await apply { model.startApply(dependencies: .init(journalDirectory: support.url)) }
        #expect(model.applyFailed)
        let run = try #require(model.previousRuns.first)

        // Fixed by the user, then resumed from that row: it must leave the list.
        try FileManager.default.moveItem(at: tmp.url.appending(path: "x"), to: tmp.url.appending(path: "was-x"))
        await apply { model.resume(run, dependencies: .init(journalDirectory: support.url)) }
        #expect(!model.applyFailed)
        #expect(exists(tmp.url, "x/a.jpg"))
        #expect(model.previousRuns.isEmpty)
    }
}
