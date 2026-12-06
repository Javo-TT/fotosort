import Foundation

/// `DispatchSemaphore.wait(timeout:)` is `noasync` — the compiler refuses to
/// call it directly from an `async` test body (blocking a cooperative-pool
/// thread is generally the wrong move). This module's tests deliberately use
/// semaphores to synchronize with real, non-cooperative-pool `Thread`s (the
/// same kind `AppModel` itself dedicates the scan to), so a bounded block
/// here is the intended tool, not an accident — this plain, non-async
/// wrapper just satisfies the compiler's syntactic check.
///
/// Always called with a timeout, never plain `wait()`: a broken test should
/// fail loudly, not hang the suite.
func waitWithTimeout(_ semaphore: DispatchSemaphore, seconds: Double = 5) -> Bool {
    semaphore.wait(timeout: .now() + seconds) == .success
}
