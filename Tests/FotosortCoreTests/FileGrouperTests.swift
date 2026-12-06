import Testing
import Foundation
@testable import FotosortCore

private let t = Date(timeIntervalSince1970: 1_600_000_000)

private func file(_ path: String, _ kind: MediaKind, size: Int64 = 100) -> ScannedFile {
    ScannedFile(url: URL(fileURLWithPath: path), size: size, modificationDate: t, kind: kind)
}

@Test func livePhotoPairIsOneGroupLedByTheStill() {
    let groups = FileGrouper.group([
        file("/lib/a/IMG_1234.HEIC", .still, size: 3_000_000),
        file("/lib/a/IMG_1234.MOV", .video, size: 8_000_000),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "IMG_1234.HEIC")
    #expect(groups[0].companions.map { $0.url.lastPathComponent } == ["IMG_1234.MOV"])
}

@Test func rawPlusJpegPicksTheLargerStillAsPrimary() {
    let groups = FileGrouper.group([
        file("/lib/RAW_SAMPLE.JPG", .still, size: 4_000_000),
        file("/lib/RAW_SAMPLE.RW2", .raw, size: 20_000_000),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "RAW_SAMPLE.RW2")
}

@Test func sidecarsAndAppleDoublesJoinTheirParent() {
    let groups = FileGrouper.group([
        file("/lib/IMG_1.JPG", .still, size: 500),
        file("/lib/IMG_1.xmp", .sidecar, size: 10),
        file("/lib/._IMG_1.JPG", .appleDouble, size: 82),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "IMG_1.JPG")
    #expect(groups[0].companions.count == 2)
}

@Test func videoOnlyGroupUsesLargestVideo() {
    let groups = FileGrouper.group([
        file("/lib/clip.MP4", .video, size: 900),
        file("/lib/clip.xmp", .sidecar, size: 10),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "clip.MP4")
}

@Test func orphanSidecarIsDroppedNotMoved() {
    let groups = FileGrouper.group([file("/lib/lonely.xmp", .sidecar)])
    #expect(groups.isEmpty)
}

@Test func sameBasenameInDifferentDirectoriesAreSeparateGroups() {
    let groups = FileGrouper.group([
        file("/lib/a/IMG_1.JPG", .still),
        file("/lib/b/IMG_1.JPG", .still),
    ])
    #expect(groups.count == 2)
}

@Test func resultIsSortedByPrimaryPathForDeterminism() {
    let groups = FileGrouper.group([
        file("/lib/z.JPG", .still),
        file("/lib/a.JPG", .still),
    ])
    #expect(groups.map { $0.primary.url.lastPathComponent } == ["a.JPG", "z.JPG"])
}

// MARK: - I1: an AppleDouble is matched by its exact full name, not just its stem

@Test func appleDoubleOfAnUnrelatedExtensionIsLeftBehindRatherThanJoiningAStemMatch() {
    // The exact reported trace: GoPro's `.THM` extension isn't a recognised
    // media type, so `GX010001.THM` is never scanned at all, but its `._`
    // AppleDouble companion *is* scanned (Scanner special-cases any `._`
    // name). Before this fix, bucketing by stem alone let
    // `._GX010001.THM` join `GX010001.MP4`'s group purely because they share
    // the stem "GX010001" -- silently moving the wrong file's metadata
    // alongside an unrelated video and leaving the real parent (never
    // scanned, so not even represented here) with no companion at all.
    let groups = FileGrouper.group([
        file("/lib/GX010001.MP4", .video, size: 900),
        file("/lib/._GX010001.THM", .appleDouble, size: 82),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "GX010001.MP4")
    #expect(groups[0].companions.isEmpty,
            "no file named exactly GX010001.THM exists in this scan -- the AppleDouble must be left ungrouped, not guessed onto the MP4")
}

@Test func appleDoubleStillJoinsItsExactNamedParentWithinAMultiMemberGroup() {
    // Sanity/regression check for the positive path: when a file with the
    // AppleDouble's exact full name genuinely is in the scan, it must still
    // join that group correctly even when the group also contains another
    // member (here, the still that wins primary per `selectPrimary`'s
    // existing, unrelated rule).
    let groups = FileGrouper.group([
        file("/lib/IMG_1.JPG", .still, size: 500),
        file("/lib/IMG_1.MOV", .video, size: 8_000_000),
        file("/lib/._IMG_1.MOV", .appleDouble, size: 82),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "IMG_1.JPG",
            "the still wins primary over the video per selectPrimary's existing rule")
    let companionNames = Set(groups[0].companions.map { $0.url.lastPathComponent })
    #expect(companionNames == Set(["IMG_1.MOV", "._IMG_1.MOV"]))
}

@Test func appleDoubleIsNotMovedWhenNoFileWithItsExactNameExistsInTheScan() {
    let groups = FileGrouper.group([
        file("/lib/keep.JPG", .still),
        file("/lib/._orphan.JPG", .appleDouble),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "keep.JPG")
    #expect(groups[0].companions.isEmpty)
}

// MARK: - I3: "<name>.<ext>.xmp" sidecars (darktable/digiKam convention)

@Test func nameDotExtDotXmpSidecarJoinsItsExactNamedParent() {
    // `A.JPG.xmp`'s stem after stripping ".xmp" is "A.JPG", which itself
    // still carries an extension -- without a second strip this never
    // matches "A.JPG"'s own bucket key ("A") and the sidecar was silently
    // stranded.
    let groups = FileGrouper.group([
        file("/lib/A.JPG", .still),
        file("/lib/A.JPG.xmp", .sidecar),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "A.JPG")
    #expect(groups[0].companions.map { $0.url.lastPathComponent } == ["A.JPG.xmp"])
}

@Test func nameDotExtDotAaeSidecarJoinsItsExactNamedParent() {
    let groups = FileGrouper.group([
        file("/lib/B.HEIC", .still),
        file("/lib/B.HEIC.aae", .sidecar),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].companions.map { $0.url.lastPathComponent } == ["B.HEIC.aae"])
}

@Test func plainNameDotXmpSidecarIsUnaffectedByTheDoubleStrip() {
    // Regression guard: a plain `A.xmp` (no embedded extension) must keep
    // working exactly as before -- stripping a second, nonexistent
    // extension off "A" is a no-op.
    let groups = FileGrouper.group([
        file("/lib/A.JPG", .still),
        file("/lib/A.xmp", .sidecar),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].companions.map { $0.url.lastPathComponent } == ["A.xmp"])
}

@Test func appleDoubleOfASidecarStillReachesTheSidecarsGroup() {
    // I1 x I3 cross case: the AppleDouble companion targets the sidecar's
    // own exact filename (`A.JPG.xmp`), not the media file's. This only
    // resolves because grouped sidecars register their own exact filename
    // into `exactNameToBucketKey` before the AppleDouble pass runs.
    let groups = FileGrouper.group([
        file("/lib/A.JPG", .still, size: 500),
        file("/lib/A.JPG.xmp", .sidecar, size: 10),
        file("/lib/._A.JPG.xmp", .appleDouble, size: 82),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "A.JPG")
    let companionNames = Set(groups[0].companions.map { $0.url.lastPathComponent })
    #expect(companionNames == Set(["A.JPG.xmp", "._A.JPG.xmp"]))
}

// MARK: - Regression: dotted media basenames must not be double-stripped

@Test func dottedBasenameMediaFileGroupsWithItsSidecar() {
    // Regression for the fix-wave bug: `primaryStem` used to strip a second
    // extension off `.xmp`/`.aae` sidecars *unconditionally*, so
    // `holiday.2019.xmp` bucketed to "holiday" instead of "holiday.2019" --
    // a bucket with no still/video member, silently dropped by
    // `selectPrimary`. The fix falls back to the sidecar's own single-strip
    // stem when the exact-name lookup misses, so this must group correctly.
    let groups = FileGrouper.group([
        file("/lib/holiday.2019.jpg", .still, size: 500),
        file("/lib/holiday.2019.xmp", .sidecar, size: 10),
    ])
    #expect(groups.count == 1)
    #expect(groups[0].primary.url.lastPathComponent == "holiday.2019.jpg")
    #expect(groups[0].companions.map { $0.url.lastPathComponent } == ["holiday.2019.xmp"])
}

@Test func dottedBasenameSidecarAttachesToItsOwnMediaFileNotAShorterNamesake() {
    // The ambiguous shape: both `holiday.jpg` and `holiday.2019.jpg` exist
    // alongside `holiday.2019.xmp`. The sidecar's fallback bucket key is
    // its own single-strip stem ("holiday.2019"), which only matches the
    // bucket `holiday.2019.jpg` created -- never the unrelated "holiday"
    // bucket, even though "holiday" is a prefix of the sidecar's stem.
    let groups = FileGrouper.group([
        file("/lib/holiday.jpg", .still, size: 300),
        file("/lib/holiday.2019.jpg", .still, size: 500),
        file("/lib/holiday.2019.xmp", .sidecar, size: 10),
    ])
    #expect(groups.count == 2)
    let holidayGroup = groups.first { $0.primary.url.lastPathComponent == "holiday.jpg" }
    let holiday2019Group = groups.first { $0.primary.url.lastPathComponent == "holiday.2019.jpg" }
    #expect(holidayGroup?.companions.isEmpty == true,
            "the sidecar must not attach to the shorter namesake")
    #expect(holiday2019Group?.companions.map { $0.url.lastPathComponent } == ["holiday.2019.xmp"])
}
