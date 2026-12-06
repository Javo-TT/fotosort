import Foundation

/// Groups files that must travel together: Live Photo HEIC+MOV pairs,
/// RAW+JPEG pairs, `.xmp` sidecars, and AppleDouble `._` companions.
public enum FileGrouper {

    public static func group(_ files: [ScannedFile]) -> [FileGroup] {
        var appleDoubles: [ScannedFile] = []
        var sidecars: [ScannedFile] = []
        var others: [ScannedFile] = []
        for file in files {
            if file.kind == .appleDouble {
                appleDoubles.append(file)
            } else if file.kind == .sidecar {
                sidecars.append(file)
            } else {
                others.append(file)
            }
        }

        // Bucket every plain media file by (directory, stem). `exactNameToBucketKey`
        // additionally records, for every one of these files, which bucket its
        // *exact* full filename landed in -- used below to place AppleDouble
        // companions correctly (I1), and to place `.xmp`/`.aae` sidecars whose
        // name embeds their media file's own extension (I3).
        var buckets: [String: [ScannedFile]] = [:]
        var exactNameToBucketKey: [String: String] = [:]
        for file in others {
            let directory = file.url.deletingLastPathComponent().path
            let stem = primaryStem(for: file.url)
            // NUL separator cannot occur in a path component.
            let key = directory + "\u{0}" + stem
            buckets[key, default: []].append(file)
            exactNameToBucketKey[directory + "\u{0}" + file.url.lastPathComponent] = key
        }

        // `.xmp`/`.aae` sidecars are resolved in a second pass, additively (I3):
        // the darktable/digiKam convention names a sidecar `<name>.<ext>.xmp`
        // (e.g. `A.JPG.xmp`), so we first try an *exact-name* lookup of the
        // single-strip stem (`A.JPG`) against `exactNameToBucketKey`, the same
        // map the AppleDouble pass below uses. Only when that misses do we fall
        // back to treating the single-strip stem itself as a bucket key (e.g.
        // `holiday.2019` for `holiday.2019.xmp`), joining it only if some media
        // file already created that bucket -- never inventing a new one. This
        // keeps `A.JPG.xmp` -> `A.JPG` and `holiday.2019.xmp` -> `holiday.2019.jpg`
        // both working, including when an ambiguous `holiday.jpg` is also
        // present: the fallback bucket key is `holiday.2019`, never `holiday`.
        // A sidecar that matches neither is left ungrouped, exactly like an
        // AppleDouble with no exactly-named parent.
        //
        // Successfully grouped sidecars are also recorded into
        // `exactNameToBucketKey` under their own exact filename, so that an
        // AppleDouble companion of the sidecar itself (e.g. `._A.JPG.xmp`, the
        // I1 x I3 cross case) can still find it in the pass that follows.
        for sidecar in sidecars {
            let directory = sidecar.url.deletingLastPathComponent().path
            let singleStripStem = sidecar.url.deletingPathExtension().lastPathComponent
            // Same computed string, checked against two different maps: first
            // as an exact filename (`exactNameToBucketKey`), then as a bucket
            // key in its own right (`buckets`).
            let candidateKey = directory + "\u{0}" + singleStripStem
            let bucketKey: String?
            if let hit = exactNameToBucketKey[candidateKey] {
                bucketKey = hit
            } else if buckets[candidateKey] != nil {
                bucketKey = candidateKey
            } else {
                bucketKey = nil
            }
            guard let resolvedKey = bucketKey else { continue }
            buckets[resolvedKey, default: []].append(sidecar)
            exactNameToBucketKey[directory + "\u{0}" + sidecar.url.lastPathComponent] = resolvedKey
        }

        // AppleDouble `._X.Y` entries are matched against the exact full
        // name `X.Y`, not the bucket-by-stem rule above (I1). Bucketing by
        // stem alone let `._GX010001.THM` join `GX010001.MP4`'s group purely
        // because they share a stem -- its real parent, `GX010001.THM`, was
        // left behind, silently losing its extended attributes. If no file
        // named exactly `X.Y` is present, the companion is left ungrouped
        // (and therefore not moved) rather than guessed onto some other file
        // that merely shares its stem. This runs after the sidecar pass above
        // so that an AppleDouble of a sidecar (e.g. `._A.JPG.xmp`) can be
        // matched too.
        for double in appleDoubles {
            let directory = double.url.deletingLastPathComponent().path
            var exactName = double.url.lastPathComponent
            exactName.removeFirst(2) // strip "._"
            let lookupKey = directory + "\u{0}" + exactName
            guard let bucketKey = exactNameToBucketKey[lookupKey] else { continue }
            buckets[bucketKey, default: []].append(double)
        }

        var groups: [FileGroup] = []
        for (_, members) in buckets {
            guard let primary = selectPrimary(members) else { continue }
            let companions = members
                .filter { $0.url != primary.url }
                .sorted { $0.url.path < $1.url.path }
            groups.append(FileGroup(primary: primary, companions: companions))
        }
        return groups.sorted { $0.primary.url.path < $1.primary.url.path }
    }

    /// The bucketing key for a plain media file (never a `.xmp`/`.aae`
    /// sidecar or an AppleDouble -- both are resolved in their own passes
    /// above): its name with one extension stripped, e.g. `IMG_1.HEIC` ->
    /// `IMG_1`, so a RAW+JPEG pair or a Live Photo's HEIC+MOV land in the
    /// same bucket.
    private static func primaryStem(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }

    private static func selectPrimary(_ members: [ScannedFile]) -> ScannedFile? {
        let stills = members.filter { $0.kind == .still || $0.kind == .raw }
        if let largestStill = stills.max(by: { ($0.size, $0.url.path) < ($1.size, $1.url.path) }) {
            return largestStill
        }
        let videos = members.filter { $0.kind == .video }
        return videos.max(by: { ($0.size, $0.url.path) < ($1.size, $1.url.path) })
    }
}
