import Testing
import Foundation
@testable import FotosortCore

// Regressions found in the December 2026 code review: each one failed before
// its fix.

private let lib = URL(fileURLWithPath: "/lib")
private let shot = Date(timeIntervalSince1970: 1_757_845_925) // 2025-09-14 10:32:05 UTC

private func utc() -> Classifier {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return Classifier(calendar: c)
}

private func file(_ path: String, _ kind: MediaKind = .still, size: Int64 = 100) -> ScannedFile {
    ScannedFile(url: URL(fileURLWithPath: path), size: size, modificationDate: shot, kind: kind)
}

private let lumix = RawMetadata(date: shot, dateSource: .exif, make: "Panasonic", model: "DC-S5")

/// Plans `files` (grouped the way a scan groups them), all shot by one camera
/// in the same second unless `metadata` says otherwise.
private func plan(_ files: [ScannedFile], root: URL = lib, layout: Layout = .yearMonthCamera,
                  metadata extra: [String: RawMetadata] = [:],
                  hasher: @escaping @Sendable (URL) throws -> String = { $0.path }) throws -> [String: PlannedMove] {
    var metadata: [URL: RawMetadata] = [:]
    for f in files where f.kind != .sidecar && f.kind != .appleDouble {
        metadata[f.url] = extra[f.url.path] ?? lumix
    }
    let moves = try Planner(classifier: utc(), libraryRoot: root, layout: layout, hasher: hasher)
        .plan(groups: FileGrouper.group(files), metadata: metadata)
    return Dictionary(uniqueKeysWithValues: moves.map { ($0.from.path, $0) })
}

private func mv(_ root: URL, _ from: String, _ to: String) -> PlannedMove {
    PlannedMove(from: root.appending(path: from), to: root.appending(path: to), dateSource: .exif, resolution: .none)
}

private func text(_ root: URL, _ path: String) -> String? {
    try? String(contentsOf: root.appending(path: path), encoding: .utf8)
}

// MARK: - Planner

@Test func aCopyOfAnAlreadySuffixedFileIsADuplicateNotAnotherSuffix() throws {
    let moves = try plan([file("/lib/2025/september/lumix/P1.JPG"),
                          file("/lib/2025/september/lumix/P1_1.JPG"),
                          file("/lib/dump/P1.JPG")]) { $0.path.contains("P1_1") || $0.path.contains("dump") ? "b" : "a" }
    #expect(moves.count == 1)
    #expect(moves["/lib/dump/P1.JPG"]?.resolution == .duplicate)
}

@Test func aDuplicateNeverTargetsASlotAnEarlierRunFilled() throws {
    let tmp = try TempDir()
    try tmp.write("_duplicates/dump/P1.JPG")
    let root = tmp.url.path
    let moves = try plan([file(root + "/2025/september/lumix/P1.JPG"), file(root + "/dump/P1.JPG")],
                         root: tmp.url) { _ in "same" }
    let move = try #require(moves[root + "/dump/P1.JPG"])
    #expect(move.resolution == .duplicate)
    #expect(move.to.path == root + "/_duplicates/dump/P1_1.JPG")
}

@Test func anUnreadableCollidingFileDoesNotFailTheWholePlan() throws {
    let moves = try plan([file("/lib/a/P1.JPG"), file("/lib/b/P1.JPG")]) { _ in throw CocoaError(.fileReadCorruptFile) }
    #expect(moves.count == 2)
    #expect(moves["/lib/b/P1.JPG"]?.resolution == .suffixed)
}

@Test func dateCameraOriginalNamesDoNotGrowOnARerun() throws {
    let first = try plan([file("/lib/dump/P1.JPG")], layout: .yearDateCameraOriginal)
    let sorted = try #require(first["/lib/dump/P1.JPG"]).to.path
    #expect(sorted == "/lib/2025/2025-09-14 lumix P1.JPG")
    #expect(try plan([file(sorted)], layout: .yearDateCameraOriginal).isEmpty)
}

@Test func aSortedBurstKeepsItsNamesWhenMoreArrives() throws {
    let base = "/lib/2025/2025-09-14 10.32.05 lumix"
    let burst = [file(base + ".JPG")] + (1...11).map { file("\(base)_\($0).JPG") }
    #expect(try plan(burst, layout: .yearDateTimeCamera).isEmpty)

    // `!new` sorts ahead of `2025`, so it is planned first.
    let moves = try plan(burst + [file("/lib/!new/P9.JPG")], layout: .yearDateTimeCamera)
    #expect(moves.count == 1)
    #expect(moves["/lib/!new/P9.JPG"]?.to.path == base + "_12.JPG")
}

@Test func anExportBesideAnAlreadySortedRawStillGoesToEdited() throws {
    let export = RawMetadata(date: shot, dateSource: .exif, make: "Panasonic", model: "DC-S5",
                             software: "Adobe Photoshop Lightroom Classic 15.0")
    let dir = "/lib/2025/september/lumix/"
    let moves = try plan([file(dir + "P1.RW2", .raw, size: 300), file(dir + "P1.JPG")],
                         metadata: [dir + "P1.JPG": export])
    #expect(moves.count == 1)
    #expect(moves[dir + "P1.JPG"]?.to.path == dir + "edited/P1.JPG")
}

/// `_duplicates/` is what the user is told they can delete, so a file with no
/// other copy must not land there because its partner has one.
@Test func aUniquePartnerOfADuplicateJoinsTheKeptCopy() throws {
    let moves = try plan([file("/lib/a/P1.HEIC"), file("/lib/b/P1.HEIC"), file("/lib/b/P1.MOV", .video, size: 900),
                          file("/lib/b/._P1.HEIC", .appleDouble), file("/lib/b/._P1.MOV", .appleDouble)]) { _ in "same" }
    #expect(moves["/lib/b/P1.HEIC"]?.to.path == "/lib/_duplicates/b/P1.HEIC")
    #expect(moves["/lib/b/._P1.HEIC"]?.to.path == "/lib/_duplicates/b/._P1.HEIC")
    #expect(moves["/lib/b/P1.MOV"]?.to.path == "/lib/2025/september/lumix/P1.MOV")
    #expect(moves["/lib/b/P1.MOV"]?.resolution == CollisionResolution.none)
    #expect(moves["/lib/b/._P1.MOV"]?.to.path == "/lib/2025/september/lumix/._P1.MOV")
}

@Test func aRawMacOSCannotReadUsesItsJpegsDateAndCamera() throws {
    let moves = try plan([file("/lib/dump/P1.RW2", .raw, size: 300), file("/lib/dump/P1.JPG")],
                         metadata: ["/lib/dump/P1.RW2": RawMetadata(unreadable: true)])
    let raw = try #require(moves["/lib/dump/P1.RW2"])
    #expect(raw.to.path == "/lib/2025/september/lumix/P1.RW2")
    #expect(raw.dateSource == .exif)
    #expect(raw.unreadable)
}

// MARK: - Executor and journal

@Test func aRunWhereOneMoveFillsAnothersOldSlotIsCleanAndFullyUndoable() throws {
    let tmp = try TempDir()
    try tmp.write("x.jpg", contents: "X")
    try tmp.write("y.jpg", contents: "Y")
    try tmp.write("z.jpg", contents: "Z")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    // z -> y -> x -> w: each lands where the next one was.
    let moves = [mv(tmp.url, "z.jpg", "y.jpg"), mv(tmp.url, "y.jpg", "x.jpg"), mv(tmp.url, "x.jpg", "w.jpg")]
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }
    #expect(text(tmp.url, "w.jpg") == "X")

    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.ambiguous.isEmpty)
    #expect(summary.classification == .clean)

    #expect(try Executor.undo(journalURL: journalURL) == 3)
    #expect(text(tmp.url, "x.jpg") == "X")
    #expect(text(tmp.url, "y.jpg") == "Y")
    #expect(text(tmp.url, "z.jpg") == "Z")
}

/// The journal alone has to know the whole plan: after a relaunch nothing
/// else does.
@Test func aStoppedRunsJournalKnowsEveryMoveItDidNotReach() throws {
    for stopAfter in 0...2 {
        let tmp = try TempDir()
        try tmp.write("x.jpg", contents: "X")
        try tmp.write("y.jpg", contents: "Y")
        try tmp.write("z.jpg", contents: "Z")
        let journalURL = tmp.url.appending(path: "j.jsonl")
        let moves = [mv(tmp.url, "z.jpg", "y.jpg"), mv(tmp.url, "y.jpg", "x.jpg"), mv(tmp.url, "x.jpg", "w.jpg")]
        var done = 0
        #expect(throws: ExecutorError.cancelled) {
            try Executor(journal: try Journal(url: journalURL)).apply(moves, isCancelled: { done >= stopAfter }) { done = $0 }
        }
        let summary = try Executor.runSummary(journalURL: journalURL)
        #expect(summary.classification == .interrupted)
        #expect(summary.completedCount == stopAfter)
        #expect(summary.outstandingCount == 3 - stopAfter)
        #expect(summary.ambiguous.isEmpty)
        #expect(try Journal.status(url: journalURL).isIncomplete)
    }
}

@Test func anEntryAppendedAfterATornLineIsNotLost() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg", contents: "A")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    try Data(#"{"id":"3F2504E0-4F89-11D3-9A0C-0305E82C3301","state":"skipped","reason":"é"#.utf8.dropLast())
        .write(to: journalURL) // crash mid-write, inside a two-byte character
    try Executor(journal: try Journal(url: journalURL)).apply([mv(tmp.url, "a.jpg", "x/a.jpg")]) { _ in }
    #expect(try Executor.undo(journalURL: journalURL) == 1)
    #expect(text(tmp.url, "a.jpg") == "A")
}

@Test func aLockedFileIsSkippedAndDoesNotBlockTheRunOrItsUndo() throws {
    let tmp = try TempDir()
    let locked = try tmp.write("a.jpg", contents: "A")
    try tmp.write("b.jpg", contents: "B")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    func lock(_ url: URL, _ on: Bool) throws {
        try FileManager.default.setAttributes([.immutable: on], ofItemAtPath: url.path)
    }
    try lock(locked, true)
    defer { try? lock(locked, false) }

    let moves = [mv(tmp.url, "a.jpg", "x/a.jpg"), mv(tmp.url, "b.jpg", "x/b.jpg")]
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }
    #expect(text(tmp.url, "x/b.jpg") == "B")
    #expect(try Executor.skippedMoves(journalURL: journalURL).map(\.id) == [moves[0].id])

    // Now lock a file the run did move: undo restores the rest and says so.
    try lock(locked, false)
    let second = tmp.url.appending(path: "k.jsonl")
    try tmp.write("c.jpg", contents: "C")
    try Executor(journal: try Journal(url: second)).apply(
        [mv(tmp.url, "a.jpg", "x/a.jpg"), mv(tmp.url, "c.jpg", "x/c.jpg")]) { _ in }
    let movedC = tmp.url.appending(path: "x/c.jpg")
    try lock(movedC, true)
    defer { try? lock(movedC, false) }
    #expect(throws: (any Error).self) { try Executor.undo(journalURL: second) }
    #expect(text(tmp.url, "a.jpg") == "A")
    try lock(movedC, false)
    #expect(try Executor.undo(journalURL: second) == 1)
    #expect(text(tmp.url, "c.jpg") == "C")
}

@Test func aDriveUnpluggedMidRunStopsItResumablyInsteadOfSkippingTheRest() throws {
    let tmp = try TempDir()
    for name in ["a", "b", "c"] { try tmp.write("drive/\(name).jpg", contents: name) }
    let drive = tmp.url.appending(path: "drive"), away = tmp.url.appending(path: "unplugged")
    let journalURL = tmp.url.appending(path: "j.jsonl")
    let moves = ["a", "b", "c"].map { mv(drive, "\($0).jpg", "x/\($0).jpg") }
    #expect(throws: (any Error).self) {
        try Executor(journal: try Journal(url: journalURL)).apply(moves) { done in
            if done == 1 { try? FileManager.default.moveItem(at: drive, to: away) }
        }
    }
    try FileManager.default.moveItem(at: away, to: drive)
    let summary = try Executor.runSummary(journalURL: journalURL)
    #expect(summary.skipped.isEmpty)
    #expect(summary.classification == .interrupted)
    #expect(summary.outstandingCount == 2)
}

// MARK: - Review tree

@Test func monthsAreListedInCalendarOrder() {
    let moves = ["april", "january", "september", "edited"].map { mv(lib, "\($0).jpg", "2025/\($0)/lumix/\($0).jpg") }
    #expect(PlanTree.build(from: moves, libraryRoot: lib)[0].children.map(\.name)
            == ["january", "april", "september", "edited"])
}

// MARK: - Dates and scanning

@Test func aTimeSkippedByTheClockChangeIsStillACaptureDate() throws {
    let amsterdam = try #require(TimeZone(identifier: "Europe/Amsterdam"))
    let date = try #require(MetadataReader.exifDate("2025:03:30 02:30:00", timeZone: amsterdam))
    #expect(date == Date(timeIntervalSince1970: 1_743_298_200)) // 03:30 CEST
    #expect(MetadataReader.exifDate("0000:00:00 00:00:00").map(MetadataReader.isPlausible) != true)
    #expect(MetadataReader.exifDate("2025:13:45 99:00:00") == nil)
}

@Test func aStoppedScanLeavesTheRestOfTheTreeUnread() throws {
    let tmp = try TempDir()
    for i in 0..<20 { try tmp.write("d\(i)/a.jpg") }
    var seen = 0
    try Scanner(root: tmp.url).scan(onFile: { _ in seen += 1 }, shouldStop: { seen >= 1 })
    #expect(seen == 1)
}

/// Both halves of the collision work are linear: this took minutes when every
/// file probed `_1`, `_2`… from the start.
@Test func thousandsOfFilesWantingOneNamePlanQuickly() throws {
    let files = (0..<20_000).map { file("/lib/dump/P\($0).JPG", size: Int64($0)) }
    let started = Date()
    let moves = try plan(files, layout: .yearDateTimeCamera)
    #expect(Set(moves.values.map(\.to)).count == 20_000)
    #expect(Date().timeIntervalSince(started) < 20)
}
