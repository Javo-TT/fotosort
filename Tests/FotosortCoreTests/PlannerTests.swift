import Testing
import Foundation
@testable import FotosortCore

private let root = URL(fileURLWithPath: "/lib")
private let t = Date(timeIntervalSince1970: 1_600_000_000)

private func utcClassifier() -> Classifier {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return Classifier(calendar: c)
}

private func sf(_ path: String, _ kind: MediaKind, size: Int64 = 100) -> ScannedFile {
    ScannedFile(url: URL(fileURLWithPath: path), size: size, modificationDate: t, kind: kind)
}

private func iso(_ s: String) -> Date {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone(identifier: "UTC")!
    return f.date(from: s)!
}

private let iphoneMeta = RawMetadata(date: iso("2025-09-14T10:00:00Z"), dateSource: .exif,
                                     make: "Apple", model: "iPhone 15")

@Test func plansASingleFileIntoYearMonthCamera() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "h" }
    let group = FileGroup(primary: sf("/lib/dump/IMG_1.HEIC", .still), companions: [])
    let moves = try planner.plan(groups: [group],
                                 metadata: [group.primary.url: iphoneMeta])
    #expect(moves.count == 1)
    #expect(moves[0].to.path == "/lib/2025/september/iphone/IMG_1.HEIC")
    #expect(moves[0].resolution == .none)
    #expect(moves[0].dateSource == .exif)
}

@Test func companionsFollowThePrimaryAndAreMarkedPaired() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "h" }
    let group = FileGroup(primary: sf("/lib/dump/IMG_1.HEIC", .still),
                          companions: [sf("/lib/dump/IMG_1.MOV", .video)])
    let moves = try planner.plan(groups: [group], metadata: [group.primary.url: iphoneMeta])
    #expect(moves.count == 2)
    #expect(moves[1].to.path == "/lib/2025/september/iphone/IMG_1.MOV")
    #expect(moves[1].dateSource == .paired)
}

@Test func identicalContentCollisionBecomesADuplicate() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "same" }
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still), companions: [])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    #expect(moves[0].to.path == "/lib/2025/september/iphone/IMG_1.HEIC")
    #expect(moves[1].resolution == .duplicate)
    #expect(moves[1].to.path == "/lib/_duplicates/b/IMG_1.HEIC")
}

@Test func differentContentCollisionGetsANumericSuffix() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still), companions: [])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    #expect(moves[1].resolution == .suffixed)
    #expect(moves[1].to.path == "/lib/2025/september/iphone/IMG_1_1.HEIC")
}

@Test func suffixIsAppliedToCompanionsToo() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still),
                      companions: [sf("/lib/b/IMG_1.MOV", .video)])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    let paths = moves.map(\.to.path)
    #expect(paths.contains("/lib/2025/september/iphone/IMG_1_1.HEIC"))
    #expect(paths.contains("/lib/2025/september/iphone/IMG_1_1.MOV"))
}

@Test func collisionCheckIsCaseInsensitive() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    let a = FileGroup(primary: sf("/lib/a/IMG_1.JPG", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/img_1.jpg", .still), companions: [])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    #expect(moves[1].resolution == .suffixed)
    #expect(moves[1].to.path == "/lib/2025/september/iphone/img_1_1.jpg")
}

@Test func fileMissingFromMetadataFallsBackToModificationTime() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "h" }
    let group = FileGroup(
        primary: ScannedFile(url: URL(fileURLWithPath: "/lib/x/no_exif.jpg"),
                             size: 10, modificationDate: iso("2018-07-02T00:00:00Z"), kind: .still),
        companions: [])
    let moves = try planner.plan(groups: [group], metadata: [:])
    #expect(moves[0].to.path == "/lib/2018/july/unknown/no_exif.jpg")
    #expect(moves[0].dateSource == .modificationTime)
}

@Test func fileAlreadyInPlaceProducesNoMove() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "h" }
    let group = FileGroup(primary: sf("/lib/2025/september/iphone/IMG_1.HEIC", .still), companions: [])
    let moves = try planner.plan(groups: [group], metadata: [group.primary.url: iphoneMeta])
    #expect(moves.isEmpty)
}

// MARK: - Review fix: companion destinations must go through collision detection

/// The exact reported trace: a bare video (Group X) claims a destination that a
/// second group's Live Photo companion (Group Y) also computes, purely by
/// coincidence of camera counter reuse. The companion must not silently land on
/// X's slot — it has to be detected as a collision and flagged, just like a
/// primary would be.
@Test func companionCollidingWithUnrelatedGroupsDestinationIsFlaggedNotOverwritten() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    // Group X: a bare video, no companion.
    let x = FileGroup(primary: sf("/lib/cardA/IMG_0001.MOV", .video), companions: [])
    // Group Y: a HEIC + its Live Photo companion, which happens to share X's video name.
    let y = FileGroup(primary: sf("/lib/cardB/IMG_0001.HEIC", .still),
                      companions: [sf("/lib/cardB/IMG_0001.MOV", .video)])
    let moves = try planner.plan(groups: [x, y],
                                 metadata: [x.primary.url: iphoneMeta, y.primary.url: iphoneMeta])

    let xMove = try #require(moves.first { $0.from == x.primary.url })
    let yCompanionMove = try #require(moves.first { $0.from == y.companions[0].url })

    #expect(xMove.to.path == "/lib/2025/september/iphone/IMG_0001.MOV")
    // The two different videos must never resolve to the same destination path.
    #expect(yCompanionMove.to.path != xMove.to.path)
    // Content differs (different source paths under the path-echoing hasher stub),
    // so the collision resolves to a numeric suffix.
    #expect(yCompanionMove.resolution == .suffixed)
    #expect(yCompanionMove.to.path == "/lib/2025/september/iphone/IMG_0001_1.MOV")
}

/// Same collision shape as above, but the companion's bytes are byte-identical to
/// the file already occupying that destination — the claim check must resolve it
/// to a duplicate, not a suffix, and not a silent overwrite.
@Test func companionCollidingWithIdenticalContentBecomesADuplicate() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "same" }
    let x = FileGroup(primary: sf("/lib/cardA/IMG_0001.MOV", .video), companions: [])
    let y = FileGroup(primary: sf("/lib/cardB/IMG_0001.HEIC", .still),
                      companions: [sf("/lib/cardB/IMG_0001.MOV", .video)])
    let moves = try planner.plan(groups: [x, y],
                                 metadata: [x.primary.url: iphoneMeta, y.primary.url: iphoneMeta])

    let yCompanionMove = try #require(moves.first { $0.from == y.companions[0].url })
    #expect(yCompanionMove.resolution == .duplicate)
    #expect(yCompanionMove.to.path == "/lib/_duplicates/cardB/IMG_0001.MOV")
}

/// The related subtlety called out in the finding: a companion that inherits its
/// primary's suffix (e.g. IMG_1_1.MOV, because the primary became IMG_1_1.HEIC)
/// must still be checked for its own collision — that suffixed name might itself
/// already be taken by something unrelated.
@Test func companionInheritedSuffixIsStillCheckedForItsOwnCollision() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    // Sorted first: claims the base name, forcing B's primary to suffix.
    let base = FileGroup(primary: sf("/lib/1/IMG_1.HEIC", .still), companions: [])
    // Sorted second: an unrelated bare video that happens to already occupy the
    // exact suffixed slot B's companion would naively reuse.
    let preclaimed = FileGroup(primary: sf("/lib/2/IMG_1_1.MOV", .video), companions: [])
    // Sorted last: collides with `base` on the HEIC name (different content ->
    // suffixed to IMG_1_1.HEIC), and its companion would naively become
    // IMG_1_1.MOV, colliding with `preclaimed`.
    let b = FileGroup(primary: sf("/lib/3/IMG_1.HEIC", .still),
                      companions: [sf("/lib/3/IMG_1.MOV", .video)])

    let moves = try planner.plan(
        groups: [base, preclaimed, b],
        metadata: [base.primary.url: iphoneMeta, preclaimed.primary.url: iphoneMeta, b.primary.url: iphoneMeta])

    let bPrimaryMove = try #require(moves.first { $0.from == b.primary.url })
    let bCompanionMove = try #require(moves.first { $0.from == b.companions[0].url })
    let preclaimedMove = try #require(moves.first { $0.from == preclaimed.primary.url })

    #expect(bPrimaryMove.to.path == "/lib/2025/september/iphone/IMG_1_1.HEIC")
    // Must not collide with the unrelated group that already claimed IMG_1_1.MOV.
    #expect(bCompanionMove.to.path != preclaimedMove.to.path)
    #expect(bCompanionMove.resolution == .suffixed)
}

// MARK: - Regression: companions must follow a duplicate-resolved primary

/// Group A is a bare `IMG_1.HEIC` that wins the slot. Group B is a
/// byte-identical `IMG_1.HEIC` (becomes `.duplicate`) plus a companion
/// `IMG_1.MOV` whose name has NO independent collision with anything in the
/// live library — the bug this guards against routed such a companion
/// straight into the live library with `resolution: .none` instead of
/// following its primary into `_duplicates/`.
@Test func companionFollowsADuplicatePrimaryIntoDuplicatesEvenWithoutItsOwnCollision() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "same" }
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still),
                      companions: [sf("/lib/b/IMG_1.MOV", .video)])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])

    let bPrimaryMove = try #require(moves.first { $0.from == b.primary.url })
    let bCompanionMove = try #require(moves.first { $0.from == b.companions[0].url })

    #expect(bPrimaryMove.resolution == .duplicate)
    #expect(bPrimaryMove.to.path == "/lib/_duplicates/b/IMG_1.HEIC")
    // The companion has no independent collision in the live library, yet it
    // must still be diverted alongside its primary, not planned into the
    // live library.
    #expect(bCompanionMove.resolution == .duplicate)
    #expect(bCompanionMove.dateSource == .paired)
    #expect(bCompanionMove.to.path == "/lib/_duplicates/b/IMG_1.MOV")
}

// MARK: - Review fix: hashing is memoized per plan() call

/// Counts invocations of the injected hasher per URL so tests can assert on the
/// exact number of times a given file was read from disk.
private final class CountingHasher: @unchecked Sendable {
    private(set) var calls: [URL: Int] = [:]

    func hash(_ url: URL) -> String {
        calls[url, default: 0] += 1
        // Path-as-content stub: distinct source paths hash as distinct content.
        return url.path
    }
}

@Test func noCollisionsMeansZeroHashCalls() throws {
    let counter = CountingHasher()
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, hasher: counter.hash)
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still),
                      companions: [sf("/lib/a/IMG_1.MOV", .video)])
    let b = FileGroup(primary: sf("/lib/b/IMG_2.HEIC", .still), companions: [])
    _ = try planner.plan(groups: [a, b],
                         metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    #expect(counter.calls.isEmpty)
}

@Test func noUrlIsHashedMoreThanOnceAcrossMultipleCollisionsOnOneName() throws {
    let counter = CountingHasher()
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, hasher: counter.hash)
    // Three groups all classify to the same folder and share the primary's base
    // name, so B and C each independently collide against A's already-claimed
    // slot. Without memoization, A would be re-read from disk once per collision.
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still), companions: [])
    let c = FileGroup(primary: sf("/lib/c/IMG_1.HEIC", .still), companions: [])
    _ = try planner.plan(
        groups: [a, b, c],
        metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta, c.primary.url: iphoneMeta])

    #expect(counter.calls[a.primary.url] == 1)
    for url in counter.calls.keys {
        #expect(counter.calls[url] == 1)
    }
}

// MARK: - In-place files claim first; size short-circuits hashing

@Test func inPlaceFileKeepsItsNameWhenAnEarlierSortingSourceWantsIt() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    // "/lib/!dump" sorts before "/lib/2025", so the old single pass let the
    // incoming file claim IMG_1.HEIC and renamed the already-sorted one.
    let incoming = FileGroup(primary: sf("/lib/!dump/IMG_1.HEIC", .still), companions: [])
    let sorted = FileGroup(primary: sf("/lib/2025/september/iphone/IMG_1.HEIC", .still),
                           companions: [sf("/lib/2025/september/iphone/IMG_1.MOV", .video)])
    let moves = try planner.plan(groups: [incoming, sorted],
                                 metadata: [incoming.primary.url: iphoneMeta, sorted.primary.url: iphoneMeta])
    #expect(moves.count == 1)
    #expect(moves[0].from == incoming.primary.url)
    #expect(moves[0].to.path == "/lib/2025/september/iphone/IMG_1_1.HEIC")
}

@Test func inPlaceCompanionSlotIsClaimedToo() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { url in url.path }
    let sorted = FileGroup(primary: sf("/lib/2025/september/iphone/IMG_1.HEIC", .still),
                           companions: [sf("/lib/2025/september/iphone/IMG_1.MOV", .video)])
    let incoming = FileGroup(primary: sf("/lib/dump/IMG_1.MOV", .video), companions: [])
    let moves = try planner.plan(groups: [sorted, incoming],
                                 metadata: [incoming.primary.url: iphoneMeta, sorted.primary.url: iphoneMeta])
    #expect(moves.count == 1)
    #expect(moves[0].to.path == "/lib/2025/september/iphone/IMG_1_1.MOV")
}

@Test func differentSizesCollideWithoutHashing() throws {
    let counter = CountingHasher()
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, hasher: counter.hash)
    let a = FileGroup(primary: sf("/lib/a/IMG_1.HEIC", .still, size: 100), companions: [])
    let b = FileGroup(primary: sf("/lib/b/IMG_1.HEIC", .still, size: 200), companions: [])
    let moves = try planner.plan(groups: [a, b],
                                 metadata: [a.primary.url: iphoneMeta, b.primary.url: iphoneMeta])
    #expect(counter.calls.isEmpty)
    #expect(moves[1].resolution == .suffixed)
}

// MARK: - Flat layouts and split by type

private let lumixMeta = RawMetadata(date: iso("2025-09-14T10:32:05Z"), dateSource: .exif,
                                    make: "Panasonic", model: "DC-S5")

@Test func flatLayoutRenamesByDateAndCameraAndCompanionsFollow() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearDateTimeCamera) { _ in "h" }
    let group = FileGroup(primary: sf("/lib/dump/IMG_1.HEIC", .still),
                          companions: [sf("/lib/dump/IMG_1.MOV", .video),
                                       sf("/lib/dump/IMG_1.HEIC.xmp", .sidecar),
                                       sf("/lib/dump/._IMG_1.HEIC", .appleDouble)])
    let moves = try planner.plan(groups: [group], metadata: [group.primary.url: iphoneMeta])
    #expect(moves.map(\.to.path) == [
        "/lib/2025/2025-09-14 10.00.00 iphone.HEIC",
        "/lib/2025/2025-09-14 10.00.00 iphone.MOV",
        "/lib/2025/2025-09-14 10.00.00 iphone.HEIC.xmp",
        "/lib/2025/._2025-09-14 10.00.00 iphone.HEIC",
    ])
}

@Test func flatLayoutNameVariants() throws {
    let file = FileGroup(primary: sf("/lib/dump/IMG_1234.HEIC", .still), companions: [])
    func target(_ layout: Layout, _ meta: RawMetadata = iphoneMeta) throws -> String {
        try Planner(classifier: utcClassifier(), libraryRoot: root, layout: layout) { _ in "h" }
            .plan(groups: [file], metadata: [file.primary.url: meta])[0].to.path
    }
    #expect(try target(.yearDateTime) == "/lib/2025/2025-09-14 10.00.00.HEIC")
    #expect(try target(.yearDateCameraOriginal) == "/lib/2025/2025-09-14 iphone IMG_1234.HEIC")
    #expect(try target(.yearOriginal) == "/lib/2025/IMG_1234.HEIC")
    // An unknown camera is left out of the name, not spelled "unknown".
    #expect(try target(.yearDateTimeCamera, RawMetadata(date: iso("2025-09-14T10:00:00Z"), dateSource: .exif))
            == "/lib/2025/2025-09-14 10.00.00.HEIC")
}

@Test func sameSecondBurstGetsSuffixesAndARerunMovesNothing() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearDateTimeCamera) { url in url.path }
    let a = FileGroup(primary: sf("/lib/dump/P1.JPG", .still, size: 100), companions: [])
    let b = FileGroup(primary: sf("/lib/dump/P2.JPG", .still, size: 200), companions: [])
    let moves = try planner.plan(groups: [a, b], metadata: [a.primary.url: lumixMeta, b.primary.url: lumixMeta])
    #expect(moves.map(\.to.lastPathComponent) == ["2025-09-14 10.32.05 lumix.JPG", "2025-09-14 10.32.05 lumix_1.JPG"])

    // Re-plan the result: both already where the plan would put them.
    let a2 = FileGroup(primary: sf(moves[0].to.path, .still, size: 100), companions: [])
    let b2 = FileGroup(primary: sf(moves[1].to.path, .still, size: 200), companions: [])
    #expect(try planner.plan(groups: [a2, b2], metadata: [a2.primary.url: lumixMeta, b2.primary.url: lumixMeta]).isEmpty)
}

@Test func splitByTypeSeparatesRawAndJpgButKeepsLivePhotoTogether() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearDateTimeCamera,
                          splitByType: true) { _ in "h" }
    let pair = FileGroup(primary: sf("/lib/dump/P1.RW2", .raw, size: 300),
                         companions: [sf("/lib/dump/P1.JPG", .still),
                                      sf("/lib/dump/P1.RW2.xmp", .sidecar),
                                      sf("/lib/dump/._P1.JPG", .appleDouble)])
    let live = FileGroup(primary: sf("/lib/dump/IMG_1.HEIC", .still),
                         companions: [sf("/lib/dump/IMG_1.MOV", .video)])
    let clip = FileGroup(primary: sf("/lib/dump/CLIP.MP4", .video), companions: [])
    let moves = try planner.plan(groups: [pair, live, clip], metadata: [
        pair.primary.url: lumixMeta, live.primary.url: iphoneMeta, clip.primary.url: lumixMeta])
    let to = Dictionary(uniqueKeysWithValues: moves.map { ($0.from.lastPathComponent, $0.to.path) })
    #expect(to["P1.RW2"] == "/lib/2025/raw/2025-09-14 10.32.05 lumix.RW2")
    #expect(to["P1.JPG"] == "/lib/2025/jpg/2025-09-14 10.32.05 lumix.JPG")
    #expect(to["P1.RW2.xmp"] == "/lib/2025/raw/2025-09-14 10.32.05 lumix.RW2.xmp")
    #expect(to["._P1.JPG"] == "/lib/2025/jpg/._2025-09-14 10.32.05 lumix.JPG")
    #expect(to["IMG_1.HEIC"] == "/lib/2025/heic/2025-09-14 10.00.00 iphone.HEIC")
    #expect(to["IMG_1.MOV"] == "/lib/2025/heic/2025-09-14 10.00.00 iphone.MOV")
    #expect(to["CLIP.MP4"] == "/lib/2025/video/2025-09-14 10.32.05 lumix.MP4")
}

@Test func flatUnknownCameraIsStillFlaggedForReview() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearDateTime) { _ in "h" }
    let g = FileGroup(primary: sf("/lib/dump/a.png", .still), companions: [])
    let moves = try planner.plan(groups: [g], metadata: [g.primary.url: RawMetadata(date: iso("2025-01-01T00:00:00Z"), dateSource: .exif)])
    #expect(moves[0].warningCategories.contains(.unknownCamera))
}

@Test func overlongFlatNameFallsBackToTheOriginal() throws {
    let long = String(repeating: "x", count: 240) + ".JPG"
    let g = FileGroup(primary: sf("/lib/dump/" + long, .still), companions: [])
    let moves = try Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearDateCameraOriginal) { _ in "h" }
        .plan(groups: [g], metadata: [g.primary.url: iphoneMeta])
    #expect(moves[0].to.lastPathComponent == long)
}

@Test func dateNamesWorkInsideTheYearMonthCameraTree() throws {
    let g = FileGroup(primary: sf("/lib/dump/IMG_1.HEIC", .still), companions: [])
    let moves = try Planner(classifier: utcClassifier(), libraryRoot: root,
                            layout: Layout(folders: .yearMonthCamera, names: .dateTimeCamera)) { _ in "h" }
        .plan(groups: [g], metadata: [g.primary.url: iphoneMeta])
    #expect(moves[0].to.path == "/lib/2025/september/iphone/2025-09-14 10.00.00 iphone.HEIC")
    #expect(moves[0].date == iso("2025-09-14T10:00:00Z"))
}

// MARK: - Edited exports

private let lightroomMeta = RawMetadata(date: iso("2025-09-14T10:32:05Z"), dateSource: .exif,
                                        make: "Panasonic", model: "DC-S5",
                                        software: "Adobe Photoshop Lightroom Classic 15.0 (Macintosh)")

@Test func editedExportGoesToAnEditedFolderWhileItsRawStays() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root) { _ in "h" }
    let pair = FileGroup(primary: sf("/lib/dump/P1.RW2", .raw, size: 300),
                         companions: [sf("/lib/dump/P1.JPG", .still),
                                      sf("/lib/dump/._P1.JPG", .appleDouble),
                                      sf("/lib/dump/P1.RW2.xmp", .sidecar)])
    let moves = try planner.plan(groups: [pair], metadata: [
        pair.primary.url: lumixMeta, URL(fileURLWithPath: "/lib/dump/P1.JPG"): lightroomMeta])
    let to = Dictionary(uniqueKeysWithValues: moves.map { ($0.from.lastPathComponent, $0.to.path) })
    #expect(to["P1.RW2"] == "/lib/2025/september/lumix/P1.RW2")
    #expect(to["P1.RW2.xmp"] == "/lib/2025/september/lumix/P1.RW2.xmp")
    #expect(to["P1.JPG"] == "/lib/2025/september/lumix/edited/P1.JPG")
    #expect(to["._P1.JPG"] == "/lib/2025/september/lumix/edited/._P1.JPG")
}

@Test func editedFolderWinsOverTheTypeSplitInFlatLayouts() throws {
    let planner = Planner(classifier: utcClassifier(), libraryRoot: root, layout: .yearOriginal,
                          splitByType: true) { _ in "h" }
    let export = FileGroup(primary: sf("/lib/lr/Panasonic-130.jpg", .still), companions: [])
    let camera = FileGroup(primary: sf("/lib/card/P2.JPG", .still), companions: [])
    let moves = try planner.plan(groups: [export, camera], metadata: [
        export.primary.url: lightroomMeta, camera.primary.url: lumixMeta])
    #expect(moves.map(\.to.path).sorted() == ["/lib/2025/edited/Panasonic-130.jpg", "/lib/2025/jpg/P2.JPG"])
}
