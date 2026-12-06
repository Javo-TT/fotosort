import Testing
import Foundation
@testable import FotosortApp
@testable import FotosortCore

struct EndToEndDemoPipelineTests {
    /// `Tests/FotosortCoreTests/Fixtures` isn't a resource of this test
    /// target (only `FotosortCoreTests` declares that resource copy in
    /// `Package.swift`), so it's located relative to this source file
    /// instead — fine for a local checkout, which is the only place this
    /// suite ever runs.
    private static var fixturesDirectory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // EndToEndDemoPipelineTests.swift
            .deletingLastPathComponent() // Tests/FotosortAppTests
            .appending(path: "FotosortCoreTests/Fixtures", directoryHint: .isDirectory)
    }

    private static func runScanSynchronously(root: URL, dependencies: ScanEngine.Dependencies) -> ScanOutcome {
        final class Box: @unchecked Sendable { var outcome: ScanOutcome? }
        let box = Box()
        ScanEngine.run(root: root, cancellation: ScanCancellation(), dependencies: dependencies,
                       onUpdate: { _ in }, onFinished: { box.outcome = $0 })
        guard let outcome = box.outcome else {
            Issue.record("ScanEngine.run returned without calling onFinished")
            return .failure("no outcome")
        }
        return outcome
    }

    @Test func scanPlanApplyAndUndoRoundTripOnGeneratedMedia() throws {
        let fixtures = Self.fixturesDirectory
        let names = ["sample-phone.jpg", "sample-phone.mov", "sample-camera.jpg", "sample-no-exif.jpg"]
        #expect(names.allSatisfy { FileManager.default.fileExists(atPath: fixtures.appending(path: $0).path) },
                "fixture files moved or renamed -- update this test's expectations")

        let tmp = try TempDir()
        for name in names {
            try FileManager.default.copyItem(at: fixtures.appending(path: name),
                                              to: tmp.url.appending(path: name))
        }

        // 1. Scan -- the same call `AppModel.startScan` makes, pointed at a
        // temp cache location so the real Application Support cache is
        // never touched.
        let outcome = Self.runScanSynchronously(
            root: tmp.url,
            dependencies: ScanEngine.Dependencies(cacheURL: tmp.url.appending(path: "cache.json"))
        )
        guard case .success(let moves, _) = outcome else {
            Issue.record("expected a successful scan, got \(outcome)")
            return
        }
        // Every planned move must land the file inside the temp root, in a
        // year/month/camera-shaped path -- this is what PlanReviewView's
        // tree would show as the plan.
        #expect(moves.count == names.count)
        for move in moves {
            #expect(move.to.path.hasPrefix(tmp.url.path))
            let relative = move.to.path.dropFirst(tmp.url.path.count + 1)
            #expect(relative.split(separator: "/").count >= 3,
                    "\(move.to.path) doesn't look like year/month/camera/filename")
        }

        // 2. Apply -- the same call `AppModel.startApply` makes, against a
        // journal in the temp directory rather than the real
        // ~/Library/Application Support/Fotosort/.
        let journalURL = tmp.url.appending(path: "journal-test.jsonl")
        let applyOutcome = ApplyEngine.apply(moves, journalURL: journalURL) { _, _ in }
        guard case .success(let completed, let archived, let skipped, let ambiguous) = applyOutcome else {
            Issue.record("expected a successful apply, got \(applyOutcome)")
            return
        }
        #expect(completed == names.count)
        #expect(archived == 0) // sources sit at the root: no folder emptied
        #expect(skipped.isEmpty)
        #expect(ambiguous.isEmpty)
        for move in moves {
            #expect(FileManager.default.fileExists(atPath: move.to.path),
                    "\(move.to.path) should exist after apply")
            #expect(!FileManager.default.fileExists(atPath: move.from.path),
                    "\(move.from.path) should no longer exist after apply")
        }

        // 3. Undo -- the same call the finished screen's "Undo Everything"
        // button makes. Every file must land back exactly where it started.
        let undoResult = ApplyEngine.undo(journalURL: journalURL)
        guard case .success(let restored) = undoResult else {
            Issue.record("expected a successful undo")
            return
        }
        #expect(restored == names.count)
        for name in names {
            #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: name).path),
                    "\(name) should be back at the library root after undo")
        }
        for move in moves {
            #expect(!FileManager.default.fileExists(atPath: move.to.path),
                    "\(move.to.path) should no longer exist after undo")
        }
    }

    @Test func flatSplitLayoutRoundTripOnGeneratedMedia() throws {
        let fixtures = Self.fixturesDirectory
        let names = ["sample-phone.jpg", "sample-phone.mov", "sample-camera.jpg", "sample-no-exif.jpg"]
        let tmp = try TempDir()
        try FileManager.default.createDirectory(at: tmp.url.appending(path: "card"), withIntermediateDirectories: true)
        for name in names {
            try FileManager.default.copyItem(at: fixtures.appending(path: name),
                                              to: tmp.url.appending(path: "card/" + name))
        }
        final class Box: @unchecked Sendable { var outcome: ScanOutcome? }
        let box = Box()
        ScanEngine.run(root: tmp.url, cancellation: ScanCancellation(),
                       dependencies: ScanEngine.Dependencies(cacheURL: tmp.url.appending(path: "cache.json")),
                       layout: .yearDateTimeCamera, splitByType: true,
                       onUpdate: { _ in }, onFinished: { box.outcome = $0 })
        guard case .success(let moves, _)? = box.outcome else {
            Issue.record("expected a successful scan, got \(String(describing: box.outcome))")
            return
        }
        // year/<type>/<date time camera>.<ext>: three path components below the root.
        for move in moves {
            let parts = move.to.path.dropFirst(tmp.url.path.count + 1).split(separator: "/")
            #expect(parts.count == 3, "\(move.to.path)")
            #expect(["jpg", "video"].contains(String(parts[1])), "\(move.to.path)")
        }
        #expect(moves.contains { $0.from.lastPathComponent == "sample-camera.jpg" && $0.to.lastPathComponent.hasSuffix(" lumix.jpg") })

        let journalURL = tmp.url.appending(path: "journal-test.jsonl")
        guard case .success(let completed, let archived, let skipped, _) =
                ApplyEngine.apply(moves, journalURL: journalURL, libraryRoot: tmp.url, onProgress: { _, _ in }) else {
            Issue.record("expected a successful apply")
            return
        }
        #expect(completed == names.count)
        #expect(archived == 1) // the emptied `card/` folder
        #expect(skipped.isEmpty)
        #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "_archive/card").path))

        guard case .success = ApplyEngine.undo(journalURL: journalURL) else {
            Issue.record("expected a successful undo")
            return
        }
        for name in names {
            #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "card/" + name).path))
        }
    }
}
