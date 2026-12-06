import Testing
import Foundation
@testable import FotosortCore

private func scanPaths(_ root: URL) throws -> [String] {
    var found: [String] = []
    let scanner = Scanner(root: root)
    try scanner.scan { found.append($0.url.lastPathComponent) }
    return found.sorted()
}

@Test func photosLibraryPackageIsNeverEntered() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    try tmp.write("Медиатека Фото.photoslibrary/originals/secret.jpg")
    try tmp.write("Other.photoslibrary/originals/also_secret.HEIC")

    let found = try scanPaths(tmp.url)
    #expect(found == ["keep.jpg"])
    #expect(!found.contains("secret.jpg"))
    #expect(!found.contains("also_secret.HEIC"))
}

@Test func systemAndPackageDirectoriesAreExcluded() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    try tmp.write("System Volume Information/thing.jpg")
    try tmp.write("Some.app/Contents/img.jpg")
    try tmp.write("Thing.bundle/img.jpg")
    try tmp.write(".hidden/img.jpg")

    #expect(try scanPaths(tmp.url) == ["keep.jpg"])
}

@Test func nonMediaFilesAreIgnored() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    try tmp.write("notes.txt")
    try tmp.write("Autorun.inf")
    try tmp.write("doc.pdf")

    #expect(try scanPaths(tmp.url) == ["keep.jpg"])
}

@Test func appleDoubleCompanionsAreScannedNotSkipped() throws {
    let tmp = try TempDir()
    try tmp.write("IMG_1.JPG")
    try tmp.write("._IMG_1.JPG")

    #expect(try scanPaths(tmp.url) == ["._IMG_1.JPG", "IMG_1.JPG"])
}

@Test func dotFilesOtherThanAppleDoubleAreSkipped() throws {
    let tmp = try TempDir()
    try tmp.write("IMG_1.JPG")
    try tmp.write(".DS_Store")

    #expect(try scanPaths(tmp.url) == ["IMG_1.JPG"])
}

@Test func countMatchesScanCount() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg")
    try tmp.write("b/c.mov")
    try tmp.write("b/d.rw2")
    try tmp.write("ignored.txt")

    let scanner = Scanner(root: tmp.url)
    #expect(try scanner.countFiles() == 3)
}

@Test func kindsAreAssignedByExtension() {
    #expect(Scanner.mediaKind(forFilename: "a.HEIC") == .still)
    #expect(Scanner.mediaKind(forFilename: "a.rw2") == .raw)
    #expect(Scanner.mediaKind(forFilename: "a.MOV") == .video)
    #expect(Scanner.mediaKind(forFilename: "a.xmp") == .sidecar)
    #expect(Scanner.mediaKind(forFilename: "._a.HEIC") == .appleDouble)
    #expect(Scanner.mediaKind(forFilename: "a.txt") == nil)
}

@Test func duplicatesFolderIsNeverReScanned() throws {
    // I2: without this exclusion, a second run over an already-sorted
    // library plans `/_duplicates/dump/A.JPG -> /_duplicates/_duplicates/dump/A.JPG`
    // -- not a data loss, but unbounded folder-depth growth on every
    // subsequent run and a review screen full of meaningless moves.
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    try tmp.write("_duplicates/dump/A.JPG")
    try tmp.write("_duplicates/nested/B.HEIC")

    let found = try scanPaths(tmp.url)
    #expect(found == ["keep.jpg"])
    #expect(!found.contains("A.JPG"))
    #expect(!found.contains("B.HEIC"))
}

@Test func photosLibraryPackageNestedUnderPlainDirectoriesIsNeverEntered() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    try tmp.write("a/b/Foo.photoslibrary/originals/x.jpg")

    let found = try scanPaths(tmp.url)
    #expect(found == ["keep.jpg"])
    #expect(!found.contains("x.jpg"))
}

@Test func symlinkedDirectoryIsSkippedAndCounted() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    let realDir = try tmp.makeDirectory("real")
    try tmp.write("real/hidden.jpg")
    let linkURL = tmp.url.appending(path: "link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realDir)

    var skipped: [URL] = []
    var found: [String] = []
    let scanner = Scanner(root: tmp.url)
    try scanner.scan(onFile: { found.append($0.url.lastPathComponent) }, onSkip: { skipped.append($0) })

    #expect(found.sorted() == ["hidden.jpg", "keep.jpg"])
    #expect(skipped.map(\.lastPathComponent) == ["link"])
}

@Test func symlinkedMediaFileIsNotEmitted() throws {
    let tmp = try TempDir()
    let real = try tmp.write("real.jpg", contents: "actual jpeg bytes")
    let linkURL = tmp.url.appending(path: "link.jpg", directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: real)

    var skipped: [URL] = []
    var found: [ScannedFile] = []
    let scanner = Scanner(root: tmp.url)
    try scanner.scan(onFile: { found.append($0) }, onSkip: { skipped.append($0) })

    #expect(found.map(\.url.lastPathComponent) == ["real.jpg"])
    #expect(skipped.map(\.lastPathComponent) == ["link.jpg"])
}

@Test func unreadableDirectoryDoesNotAbortTheScan() throws {
    let tmp = try TempDir()
    try tmp.write("keep.jpg")
    let lockedDir = try tmp.makeDirectory("locked")
    try tmp.write("locked/secret.jpg")
    try tmp.write("after.jpg")

    // Remove read+execute permission so `opendir` fails on this directory,
    // simulating a real permissions hiccup mid-scan. Restore it afterward so
    // TempDir's cleanup can still remove the tree.
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
    }

    var skipped: [URL] = []
    var found: [String] = []
    let scanner = Scanner(root: tmp.url)
    try scanner.scan(onFile: { found.append($0.url.lastPathComponent) }, onSkip: { skipped.append($0) })

    #expect(found.sorted() == ["after.jpg", "keep.jpg"])
    #expect(skipped.map(\.lastPathComponent) == ["locked"])
}

@Test func countFilesAndScanAgreeWithSymlinksAndUnreadableEntries() throws {
    let tmp = try TempDir()
    try tmp.write("a.jpg")
    try tmp.write("b/c.mov")
    let realDir = try tmp.makeDirectory("real")
    try tmp.write("real/d.rw2")
    let linkURL = tmp.url.appending(path: "link", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: realDir)
    let real = try tmp.write("real.png", contents: "png bytes")
    let linkFile = tmp.url.appending(path: "link.png", directoryHint: .notDirectory)
    try FileManager.default.createSymbolicLink(at: linkFile, withDestinationURL: real)

    let scanner = Scanner(root: tmp.url)
    var scannedCount = 0
    try scanner.scan { _ in scannedCount += 1 }

    #expect(try scanner.countFiles() == scannedCount)
    // a.jpg, b/c.mov, real/d.rw2, real.png — the symlinked directory's
    // contents are not double-counted, and link.png is not counted at all.
    #expect(scannedCount == 4)
}
