import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

/// `ScanEngine.run` is synchronous and does no threading of its own — it's
/// safe to call it directly from a test body and inspect results the moment
/// it returns, with no actor hops or waiting involved.
private func runScanSynchronously(
    root: URL,
    cancellation: ScanCancellation = ScanCancellation(),
    dependencies: ScanEngine.Dependencies
) -> ScanOutcome {
    final class Box: @unchecked Sendable { var outcome: ScanOutcome? }
    let box = Box()
    ScanEngine.run(
        root: root,
        cancellation: cancellation,
        dependencies: dependencies,
        onUpdate: { _ in },
        onFinished: { box.outcome = $0 }
    )
    guard let outcome = box.outcome else {
        Issue.record("ScanEngine.run returned without calling onFinished")
        return .failure("no outcome")
    }
    return outcome
}

struct ScanEngineCacheReuseTests {
    /// A second scan of an unchanged tree must consult the cache rather than
    /// re-reading metadata for every file — the whole point of `ScanCache`
    /// existing (a 30-45 minute scan should never be repeated for unchanged
    /// files). Verified by counting real reader invocations, not by timing
    /// how long either scan takes.
    @Test func secondScanOfUnchangedTreeReadsNoMetadata() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg")
        try tmp.write("b/c.mov")
        try tmp.write("d.cr2")
        let cacheURL = tmp.url.appending(path: "cache.json")

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }

        let firstReadCount = Counter()
        let firstOutcome = runScanSynchronously(root: tmp.url, dependencies: ScanEngine.Dependencies(
            cacheURL: cacheURL,
            readMetadata: { _, _ in firstReadCount.increment(); return RawMetadata() },
            updateThrottle: 0
        ))
        guard case .success(let firstMoves, _) = firstOutcome else {
            Issue.record("expected first scan to succeed, got \(firstOutcome)")
            return
        }
        #expect(firstReadCount.count == 3, "first scan should read metadata for every one of the 3 files")

        let secondReadCount = Counter()
        let secondOutcome = runScanSynchronously(root: tmp.url, dependencies: ScanEngine.Dependencies(
            cacheURL: cacheURL,
            readMetadata: { _, _ in secondReadCount.increment(); return RawMetadata() },
            updateThrottle: 0
        ))
        guard case .success(let secondMoves, _) = secondOutcome else {
            Issue.record("expected second scan to succeed, got \(secondOutcome)")
            return
        }

        #expect(secondReadCount.count == 0, "second scan of an unchanged tree should hit the cache for every file")
        #expect(secondMoves.count == firstMoves.count)
    }

    /// Touching a file (changing its size, which changes the cache key)
    /// makes it a cache miss again, while its untouched siblings stay hits —
    /// confirms the counting seam actually distinguishes hits from misses
    /// rather than trivially always reporting zero.
    @Test func modifiedFileIsReReadWhileSiblingsStayCached() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg")
        try tmp.write("b.jpg")
        let cacheURL = tmp.url.appending(path: "cache.json")

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }

        _ = runScanSynchronously(root: tmp.url, dependencies: ScanEngine.Dependencies(
            cacheURL: cacheURL,
            readMetadata: { _, _ in RawMetadata() },
            updateThrottle: 0
        ))

        // Grow "a.jpg" so its size (part of the cache key) changes.
        try tmp.write("a.jpg", contents: "now much longer than before")

        let secondReadCount = Counter()
        let outcome = runScanSynchronously(root: tmp.url, dependencies: ScanEngine.Dependencies(
            cacheURL: cacheURL,
            readMetadata: { _, _ in secondReadCount.increment(); return RawMetadata() },
            updateThrottle: 0
        ))
        guard case .success = outcome else {
            Issue.record("expected second scan to succeed, got \(outcome)")
            return
        }
        #expect(secondReadCount.count == 1, "only the modified file should be re-read")
    }
}
