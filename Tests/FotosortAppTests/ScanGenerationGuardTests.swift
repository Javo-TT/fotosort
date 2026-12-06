import Testing
@testable import FotosortApp

/// `ScanGenerationGuard` is the pure counter `AppModel` uses to drop a
/// superseded scan's late-arriving callbacks. Fully deterministic — no
/// threads, no actors, no time.
struct ScanGenerationGuardTests {
    @Test func freshGuardHasNotIssuedAnyRealScanToken() {
        // `advance()` never returns 0 (it starts counting at 1), so no real
        // scan can ever hold this guard's un-advanced starting value as its
        // token — a scan that never called `advance()` cannot exist.
        let guardValue = ScanGenerationGuard()
        #expect(guardValue.isCurrent(1) == false)
        #expect(guardValue.isCurrent(2) == false)
    }

    @Test func tokenIsCurrentUntilTheNextAdvance() {
        var guardValue = ScanGenerationGuard()
        let first = guardValue.advance()
        #expect(guardValue.isCurrent(first))
    }

    @Test func advancingSupersedesThePreviousToken() {
        var guardValue = ScanGenerationGuard()
        let first = guardValue.advance()
        let second = guardValue.advance()

        #expect(first != second)
        #expect(guardValue.isCurrent(first) == false)
        #expect(guardValue.isCurrent(second))
    }

    @Test func repeatedAdvancesEachSupersedeTheLast() {
        var guardValue = ScanGenerationGuard()
        var tokens: [Int] = []
        for _ in 0..<5 { tokens.append(guardValue.advance()) }

        for token in tokens.dropLast() {
            #expect(guardValue.isCurrent(token) == false)
        }
        #expect(guardValue.isCurrent(tokens.last!))
    }
}
