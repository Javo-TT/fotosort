import Testing
import Foundation
import Darwin
@testable import FotosortCore

final class ExFATVolume {
    let mountPoint: URL
    private let imagePath: String
    private let device: String

    init?() {
        guard let (name, candidateMountPoint) = ExFATVolume.reserveUnusedName() else { return nil }
        mountPoint = candidateMountPoint
        imagePath = NSTemporaryDirectory() + name + ".dmg"

        guard ExFATVolume.run("/usr/bin/hdiutil",
                              ["create", "-size", "40m", "-fs", "exfat",
                               "-volname", name, "-type", "UDIF", "-quiet", imagePath])
        else { return nil }

        guard let attachedDevice = ExFATVolume.attach(imagePath: imagePath, expectedMountPoint: mountPoint) else {
            try? FileManager.default.removeItem(atPath: imagePath)
            return nil
        }
        device = attachedDevice
    }

    deinit {
        // Detach targets the exact device node this instance's own attach
        // produced (captured in `init` from `hdiutil`'s plist output) — never
        // the mount path, which a stale or concurrent mount could make
        // resolve to a volume this instance did not create.
        _ = ExFATVolume.run("/usr/bin/hdiutil", ["detach", "-quiet", device])
        try? FileManager.default.removeItem(atPath: imagePath)
    }

    /// Generates a UUID-derived, 11-character-or-under volume name and
    /// confirms no mount already sits at the corresponding `/Volumes/<name>`
    /// path — guarding against both a same-run collision and a stale mount
    /// leaked by an earlier crashed test run, before `hdiutil create` is ever
    /// invoked for that name.
    private static func reserveUnusedName() -> (name: String, mountPoint: URL)? {
        for _ in 0..<5 {
            let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let name = "f" + hex.prefix(10) // 11 chars total, well under the limit's boundary.
            let candidate = URL(fileURLWithPath: "/Volumes/" + name)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return (name, candidate)
            }
        }
        return nil
    }

    /// Attaches `imagePath` and parses `hdiutil`'s own `-plist` report —
    /// rather than trusting a `FileManager.fileExists` path check — to confirm
    /// this specific attach produced a system entity mounted at exactly
    /// `expectedMountPoint`, and to capture its exact `dev-entry` for a
    /// precise later detach. Returns `nil` (and best-effort detaches whatever
    /// *did* get attached, so nothing leaks) if no entity matches.
    private static func attach(imagePath: String, expectedMountPoint: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = ["attach", "-plist", "-nobrowse", imagePath]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do { try process.run() } catch { return nil }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }

        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]]
        else { return nil }

        var matchedDevice: String?
        for entity in entities {
            guard let devEntry = entity["dev-entry"] as? String else { continue }
            if let mountPointString = entity["mount-point"] as? String,
               mountPointString == expectedMountPoint.path {
                matchedDevice = devEntry
            }
        }

        guard let matchedDevice else {
            // Something attached but not where expected (e.g. auto-suffixed
            // because the path was already taken despite the pre-check above,
            // or the image has no mountable filesystem entity). Detach
            // whichever whole disk this attach produced so it doesn't leak,
            // then report failure.
            let wholeDisks = Set(entities.compactMap { entity -> String? in
                guard let devEntry = entity["dev-entry"] as? String,
                      let range = devEntry.range(of: #"^/dev/disk\d+"#, options: .regularExpression)
                else { return nil }
                return String(devEntry[range])
            })
            for disk in wholeDisks {
                _ = run("/usr/bin/hdiutil", ["detach", "-quiet", disk])
            }
            return nil
        }
        return matchedDevice
    }

    @discardableResult
    static func run(_ launchPath: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}

@discardableResult
private func write(_ url: URL, _ contents: String) throws -> URL {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    try Data(contents.utf8).write(to: url)
    return url
}

@Test func roundTripOnRealExFATVolume() throws {
    guard let volume = ExFATVolume() else {
        withKnownIssue("hdiutil could not create an exFAT volume here") { Issue.record() }
        return
    }
    let root = volume.mountPoint
    try write(root.appending(path: "dump/IMG_1.HEIC"), "photo")
    try write(root.appending(path: "dump/IMG_1.MOV"), "video")

    // The journal lives on the internal disk, per its own design (exFAT has no
    // filesystem journal of its own to lean on) — never on the volume under test.
    let journalURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "exfat-journal-\(UUID().uuidString).jsonl")

    // This machine's exFAT mount auto-attaches a `com.apple.provenance` xattr
    // to every freshly created file (and directory) — confirmed empirically —
    // and since exFAT can't store xattrs natively, that surfaces as a real,
    // OS-generated `._` AppleDouble companion the OS creates on its own.
    // Filtered out here so this test stays about round-trip mechanics for the
    // two real media files; the dedicated
    // `appleDoubleSidecarIsRealOnExFATAndRoundTripsThroughApplyAndUndo` test
    // below is the one that runs a real OS-generated companion through
    // apply/undo end to end (task 11, finding 2).
    var scanned: [ScannedFile] = []
    try Scanner(root: root).scan { scanned.append($0) }
    let mediaOnly = scanned.filter { $0.kind != .appleDouble }
    #expect(mediaOnly.count == 2)

    let groups = FileGrouper.group(mediaOnly)
    #expect(groups.count == 1) // HEIC + MOV share a stem: one primary, one companion.

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let planner = Planner(classifier: Classifier(calendar: calendar), libraryRoot: root)
    let moves = try planner.plan(groups: groups, metadata: [:])
    #expect(moves.count == 2)

    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }
    #expect(FileManager.default.fileExists(atPath: moves[0].to.path))
    #expect(FileManager.default.fileExists(atPath: moves[1].to.path))

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == 2)
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "dump/IMG_1.HEIC").path))
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "dump/IMG_1.MOV").path))

    try? FileManager.default.removeItem(at: journalURL)
}

@Test func caseInsensitiveCollisionIsDetectedOnExFAT() throws {
    guard let volume = ExFATVolume() else {
        withKnownIssue("hdiutil could not create an exFAT volume here") { Issue.record() }
        return
    }
    let root = volume.mountPoint
    try write(root.appending(path: "a/IMG_1.JPG"), "one")
    try write(root.appending(path: "b/img_1.jpg"), "two")

    // See the comment in roundTripOnRealExFATVolume: this machine's exFAT mount
    // auto-generates transient `._` AppleDouble companions for every created
    // file/directory (a `com.apple.provenance` xattr with nowhere native to
    // live), which is exercised deliberately and separately below. Filtered
    // out here so this test isolates the case-folding collision behavior it's
    // actually named for.
    var scanned: [ScannedFile] = []
    try Scanner(root: root).scan { scanned.append($0) }
    let mediaOnly = scanned.filter { $0.kind != .appleDouble }
    #expect(mediaOnly.count == 2)

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let planner = Planner(classifier: Classifier(calendar: calendar), libraryRoot: root)
    let moves = try planner.plan(groups: FileGrouper.group(mediaOnly), metadata: [:])

    // Both resolve to the same destination folder with names that differ only
    // by case; the second must be suffixed, not silently planned to overwrite,
    // because exFAT (unlike a case-sensitive filesystem) treats the two names
    // as equal.
    #expect(moves.count == 2)
    #expect(moves[1].resolution == .suffixed)

    // Prove it end-to-end on the real volume, not just in the planner's own
    // lowercase bookkeeping: apply the plan and confirm both files actually
    // land as two distinct entries with their original contents intact. If
    // the suffixing above were skipped, the second `moveItem` would fold onto
    // the first's case-insensitive name on this filesystem and silently
    // destroy its content — which is exactly what plain APFS case-insensitive
    // volumes would also do, so this exercises the real exFAT mount, not a
    // filesystem-independent assumption.
    let journalURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "exfat-journal-\(UUID().uuidString).jsonl")
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }

    #expect(FileManager.default.fileExists(atPath: moves[0].to.path))
    #expect(FileManager.default.fileExists(atPath: moves[1].to.path))
    #expect(moves[0].to.path.lowercased() != moves[1].to.path.lowercased())
    #expect(try String(contentsOf: moves[0].to, encoding: .utf8) == "one")
    #expect(try String(contentsOf: moves[1].to, encoding: .utf8) == "two")

    try? FileManager.default.removeItem(at: journalURL)
}

@Test func appleDoubleSidecarIsRealOnExFATAndRoundTripsThroughApplyAndUndo() throws {
    guard let volume = ExFATVolume() else {
        withKnownIssue("hdiutil could not create an exFAT volume here") { Issue.record() }
        return
    }
    let root = volume.mountPoint
    let target = try write(root.appending(path: "dump/IMG_1.HEIC"), "photo")

    let attrName = "com.apple.fotosort.test"
    let attrValue = "marker"
    let result = attrValue.withCString { valuePtr in
        setxattr(target.path, attrName, valuePtr, attrValue.utf8.count, 0, 0)
    }
    #expect(result == 0)

    let sidecar = root.appending(path: "dump/._IMG_1.HEIC")
    #expect(FileManager.default.fileExists(atPath: sidecar.path))

    var scanned: [ScannedFile] = []
    try Scanner(root: root).scan { scanned.append($0) }
    let sidecarScan = scanned.first { $0.url.lastPathComponent == "._IMG_1.HEIC" }
    #expect(sidecarScan != nil)
    #expect(sidecarScan?.kind == .appleDouble)

    let groups = FileGrouper.group(scanned)
    #expect(groups.count == 1)
    #expect(groups[0].companions.map(\.url.lastPathComponent) == ["._IMG_1.HEIC"])

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    let planner = Planner(classifier: Classifier(calendar: calendar), libraryRoot: root)
    let moves = try planner.plan(groups: groups, metadata: [:])
    #expect(moves.count == 2) // primary + companion, each its own explicit PlannedMove

    let journalURL = URL(fileURLWithPath: NSTemporaryDirectory())
        .appending(path: "exfat-journal-\(UUID().uuidString).jsonl")
    try Executor(journal: try Journal(url: journalURL)).apply(moves) { _ in }

    // Every move must either have actually landed at its destination, or be
    // on record as skipped (see the doc comment above for why a companion can
    // legitimately vanish here). Nothing may be neither: that would mean a
    // real companion that was present got silently dropped on the floor.
    let skippedIDs = Set(try Executor.skippedMoves(journalURL: journalURL).map(\.id))
    for move in moves where !skippedIDs.contains(move.id) {
        #expect(FileManager.default.fileExists(atPath: move.to.path),
                "\(move.from.lastPathComponent) was neither moved nor recorded as skipped")
    }

    // Called out explicitly, since it's the companion this test exists to prove:
    // if it was still present at apply time (i.e. not skipped), it must have
    // moved alongside its primary file, not been left behind.
    let companionMove = try #require(moves.first { $0.from.lastPathComponent == "._IMG_1.HEIC" })
    if !skippedIDs.contains(companionMove.id) {
        #expect(FileManager.default.fileExists(atPath: companionMove.to.path))
    }

    let restored = try Executor.undo(journalURL: journalURL)
    #expect(restored == moves.count - skippedIDs.count)
    for move in moves where !skippedIDs.contains(move.id) {
        #expect(FileManager.default.fileExists(atPath: move.from.path))
    }

    try? FileManager.default.removeItem(at: journalURL)
}
