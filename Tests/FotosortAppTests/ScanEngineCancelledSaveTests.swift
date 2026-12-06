import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

/// Finding 1's regression: an abandoned, cancelled scan's directory walk
/// cannot be interrupted and keeps running to completion in the background.
/// Before the fix, it called `cache.save()` unconditionally at the end,
/// overwriting whatever a newer, more-complete scan on the same root had
/// already saved with its own stale, smaller snapshot.
///
/// Deterministic via a `DispatchSemaphore` pair injected through
/// `ScanEngine.Dependencies.readMetadata`, not via sleeping or wall-clock
/// timing: the test pauses scan A's background thread at an exact,
/// known point (partway through its file list), cancels it there, lets a
/// full scan B run to completion on the same root/cache, and only then lets
/// A's walk finish — mirroring the real "cancel, restart, abandoned walk
/// finishes later" sequence exactly, with no race on timing.
struct ScanEngineCancelledSaveTests {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); value += 1; defer { lock.unlock() }; return value }
    }

    private final class OutcomeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ScanOutcome?
        func set(_ outcome: ScanOutcome) { lock.lock(); value = outcome; lock.unlock() }
        var outcome: ScanOutcome? { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test func cancelledScansAbandonedWalkDoesNotOverwriteANewerScansSave() throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg")
        try tmp.write("b.jpg")
        try tmp.write("c.jpg")
        try tmp.write("d.jpg")
        let cacheURL = tmp.url.appending(path: "cache.json")

        let reachedMidpoint = DispatchSemaphore(value: 0)
        let resumeA = DispatchSemaphore(value: 0)
        let doneA = DispatchSemaphore(value: 0)
        let counter = Counter()
        let outcomeA = OutcomeBox()

        // Scan A: pauses right after starting on its 2nd file (of 4), so the
        // test can deterministically cancel it mid-flight before it's had a
        // chance to process every file.
        let dependenciesA = ScanEngine.Dependencies(
            cacheURL: cacheURL,
            readMetadata: { _, _ in
                if counter.next() == 2 {
                    reachedMidpoint.signal()
                    resumeA.wait()
                }
                return RawMetadata(make: "scan-A-stale")
            },
            updateThrottle: 0
        )
        let cancellationA = ScanCancellation()

        let threadA = Thread {
            ScanEngine.run(
                root: tmp.url,
                cancellation: cancellationA,
                dependencies: dependenciesA,
                onUpdate: { _ in },
                onFinished: { outcome in
                    outcomeA.set(outcome)
                    doneA.signal()
                }
            )
        }
        threadA.start()

        // Wait for A to be blocked mid-scan, then cancel it right there —
        // exactly "cancel a scan partway".
        #expect(reachedMidpoint.wait(timeout: .now() + 5) == .success, "scan A never reached its pause point")
        cancellationA.cancel()

        // Let A's blocked metadata read return. Its per-file guard will now
        // see the cancellation flag on every subsequent file and skip them,
        // but the walk itself keeps running to completion in the
        // background — it cannot be interrupted. Do NOT wait for it yet.
        resumeA.signal()

        // "Start a second scan on the same root": run scan B to full
        // completion on the same root and cache, racing against A's
        // still-finishing walk.
        let outcomeBBox = OutcomeBox()
        ScanEngine.run(
            root: tmp.url,
            cancellation: ScanCancellation(),
            dependencies: ScanEngine.Dependencies(
                cacheURL: cacheURL,
                readMetadata: { _, _ in RawMetadata(make: "scan-B-fresh") },
                updateThrottle: 0
            ),
            onUpdate: { _ in },
            onFinished: { outcomeBBox.set($0) }
        )

        guard case .success(let movesB, _) = outcomeBBox.outcome else {
            Issue.record("expected scan B to succeed, got \(String(describing: outcomeBBox.outcome))")
            return
        }
        #expect(movesB.count == 4)

        // Now "let the abandoned walk finish".
        #expect(doneA.wait(timeout: .now() + 5) == .success, "scan A's abandoned walk never finished")
        guard case .cancelled = outcomeA.outcome else {
            Issue.record("expected scan A to report .cancelled, got \(String(describing: outcomeA.outcome))")
            return
        }

        // The regression check: the on-disk cache must still reflect scan
        // B's complete, fresh save — not have been clobbered by scan A's
        // stale, partial one arriving later.
        let finalCache = try ScanCache.load(url: cacheURL)
        for name in ["a.jpg", "b.jpg", "c.jpg", "d.jpg"] {
            let file = try scannedFile(tmp.url.appending(path: name))
            #expect(
                finalCache.metadata(for: file)?.make == "scan-B-fresh",
                "\(name) should carry scan B's metadata, not be missing or stale from cancelled scan A"
            )
        }
    }

    private func scannedFile(_ url: URL) throws -> ScannedFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return ScannedFile(
            url: url,
            size: Int64(values.fileSize ?? 0),
            modificationDate: values.contentModificationDate ?? .distantPast,
            kind: .still
        )
    }
}
