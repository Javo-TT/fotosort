import Testing
import Foundation
@testable import FotosortCore

private func move(_ tmp: TempDir, _ from: String, _ to: String) throws -> PlannedMove {
    let m = PlannedMove(from: tmp.url.appending(path: from), to: tmp.url.appending(path: to),
                        dateSource: .exif, resolution: .none)
    try FileManager.default.createDirectory(at: m.to.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.moveItem(at: m.from, to: m.to)
    return m
}

@Test func emptiedSourceFoldersAreArchivedAndUndoRestoresThem() throws {
    let tmp = try TempDir()
    try tmp.write("old/2024-06-30/a.jpg")
    try tmp.write("old/2024-06-30/.DS_Store")
    try tmp.write("old/notes.txt")
    try tmp.write("mixed/b.jpg")
    try tmp.write("mixed/stays.jpg")
    let moves = [try move(tmp, "old/2024-06-30/a.jpg", "2024/june/lumix/a.jpg"),
                 try move(tmp, "mixed/b.jpg", "2024/june/lumix/b.jpg")]

    let archive = Archiver.moves(after: moves, libraryRoot: tmp.url)

    // Topmost spent folder only; `mixed` still holds media; the root and the
    // destination tree are never candidates.
    #expect(archive.map(\.from.lastPathComponent) == ["old"])
    #expect(archive[0].to.path == tmp.url.appending(path: "_archive/old").path)

    // Through the real executor + journal, then undo: everything is back.
    let journalURL = tmp.url.appending(path: "j.jsonl")
    try Executor(journal: try Journal(url: journalURL)).apply(archive) { _ in }
    #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "_archive/old/notes.txt").path))
    #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "_archive/old/2024-06-30/.DS_Store").path))
    #expect(!FileManager.default.fileExists(atPath: tmp.url.appending(path: "old").path))

    try Executor.undo(journalURL: journalURL)
    #expect(FileManager.default.fileExists(atPath: tmp.url.appending(path: "old/notes.txt").path))
}

@Test func secondArchiveOfTheSameNameGetsASuffix() throws {
    let tmp = try TempDir()
    try tmp.makeDirectory("_archive/old")
    try tmp.write("old/a.jpg")
    let moves = [try move(tmp, "old/a.jpg", "2024/june/lumix/a.jpg")]
    #expect(Archiver.moves(after: moves, libraryRoot: tmp.url)[0].to.path
            == tmp.url.appending(path: "_archive/old_1").path)
}

@Test func archiveAndDuplicatesAreExcludedFromScans() {
    #expect(Scanner.isExcludedDirectory("_archive"))
    #expect(Scanner.isExcludedDirectory("_duplicates"))
}

@Test func untouchedSubfoldersDecideByWhatTheyHold() throws {
    let tmp = try TempDir()
    try tmp.write("a/x.jpg")
    try tmp.write("a/previews/cache.db")      // no media: does not block `a`
    try tmp.write("b/y.jpg")
    try tmp.write("b/kept/z.jpg")             // media no move touched: blocks `b`
    try tmp.write("c/d/e/w.jpg")              // deep chain, archived as `c`
    let moves = [try move(tmp, "a/x.jpg", "2024/x.jpg"),
                 try move(tmp, "b/y.jpg", "2024/y.jpg"),
                 try move(tmp, "c/d/e/w.jpg", "2024/w.jpg")]
    #expect(Archiver.moves(after: moves, libraryRoot: tmp.url).map(\.from.lastPathComponent) == ["a", "c"])
}
