import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

/// Tracks which scan generations' `onFinished` callbacks have been fully
/// processed by `AppModel` (applied or dropped by the generation guard),
/// and lets a test `await` a specific one deterministically — no matter
/// whether it has already happened, is about to, or is still racing a
/// background thread — instead of polling or sleeping.
///
/// `@MainActor` because it's only ever touched from `AppModel`'s
/// `testDidReceiveFinishCallback` hook (invoked on the main actor) and from
/// this test's own `@MainActor`-isolated body.
@MainActor
private final class ScanFinishRecorder {
    private var seen: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]

    func record(_ generation: Int) {
        seen.insert(generation)
        if let continuation = waiters.removeValue(forKey: generation) {
            continuation.resume()
        }
    }

    func wait(for generation: Int) async {
        if seen.contains(generation) { return }
        await withCheckedContinuation { continuation in
            waiters[generation] = continuation
        }
    }
}

private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); value += 1; defer { lock.unlock() }; return value }
}

/// Finding 2's second requirement: the generation guard. A cancelled scan's
/// results must never land in the model after a restart, even though its
/// abandoned walk keeps running in the background and eventually delivers
/// its own (superseded) outcome.
@MainActor
struct AppModelGenerationGuardTests {
    @Test func cancelledScansStaleOutcomeNeverOverwritesARestartedScan() async throws {
        let tmp = try TempDir()
        try tmp.write("a.jpg")
        try tmp.write("b.jpg")
        try tmp.write("c.jpg")

        let model = AppModel()
        model.libraryRoot = tmp.url

        let recorder = ScanFinishRecorder()
        model.testDidReceiveFinishCallback = { generation in recorder.record(generation) }

        // Scan A: pauses mid-scan so the test can deterministically cancel
        // it before it has processed every file.
        let reachedMidpoint = DispatchSemaphore(value: 0)
        let resumeA = DispatchSemaphore(value: 0)
        let counterA = CallCounter()
        let generationA = model.startScan(dependencies: ScanEngine.Dependencies(
            cacheURL: tmp.url.appending(path: "cache-a.json"),
            readMetadata: { _, _ in
                if counterA.next() == 2 {
                    reachedMidpoint.signal()
                    resumeA.wait()
                }
                return RawMetadata(make: "scan-A")
            },
            updateThrottle: 0
        ))
        #expect(generationA != 0)

        #expect(waitWithTimeout(reachedMidpoint), "scan A never reached its pause point")

        // "Cancel a scan partway": the real cancelScan(), not a synthetic
        // stand-in — flips the shared cancellation flag, advances the
        // generation guard, and returns the UI to folder choice immediately.
        model.cancelScan()
        #expect(model.phase == .chooseFolder)

        // Let A's background thread run to completion. It cannot be
        // interrupted (by design — see AppModel.cancelScan()'s doc comment),
        // so it keeps going even though it's already been superseded.
        resumeA.signal()

        // "Start a second scan on the same root" — the restart.
        let generationB = model.startScan(dependencies: ScanEngine.Dependencies(
            cacheURL: tmp.url.appending(path: "cache-b.json"),
            readMetadata: { _, _ in RawMetadata(make: "scan-B") },
            updateThrottle: 0
        ))
        #expect(generationB != generationA)

        // Wait, deterministically, for B's own finish callback to land.
        await recorder.wait(for: generationB)
        #expect(model.phase == .review)
        #expect(model.moves.count == 3)
        let movesAfterB = model.moves

        // Now wait, just as deterministically, for A's belated, stale
        // outcome to be fully processed by the main actor — whether it
        // already happened, is in flight, or hasn't arrived yet.
        await recorder.wait(for: generationA)

        // The regression check: A's superseded outcome must not have
        // landed. If the generation guard were missing or broken, A's
        // (cancelled) outcome — or in a subtly different bug, a stray
        // success — could revert `phase` or replace `moves` here.
        #expect(model.phase == .review, "scan A's stale outcome must not have reverted the phase after restart")
        #expect(model.moves.count == 3, "scan A's stale outcome must not have replaced scan B's moves")
        #expect(model.moves == movesAfterB, "model state must be unchanged by A's late, superseded callback")
    }
}
