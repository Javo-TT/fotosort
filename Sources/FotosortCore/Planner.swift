import Foundation

public struct Planner: Sendable {
    private let classifier: Classifier
    private let libraryRoot: URL
    private let hasher: @Sendable (URL) throws -> String
    private let layout: Layout
    private let splitByType: Bool

    /// `splitByType` adds a last folder per file type (`raw`, `jpg`, `heic`,
    /// `video`…), so a RAW+JPG pair lands in `raw/` and `jpg/` side by side.
    public init(classifier: Classifier,
                libraryRoot: URL,
                layout: Layout = .yearMonthCamera,
                splitByType: Bool = false,
                hasher: @escaping @Sendable (URL) throws -> String = FileHasher.sha256(of:)) {
        self.classifier = classifier
        self.libraryRoot = libraryRoot
        self.layout = layout
        self.splitByType = splitByType
        self.hasher = hasher
    }

    public func plan(groups: [FileGroup], metadata: [URL: RawMetadata]) throws -> [PlannedMove] {
        var moves: [PlannedMove] = []
        /// lowercased destination path -> the source that claimed it
        var claimed: [String: URL] = [:]
        /// Memoized per-file digest so a colliding file already read from disk this
        /// call is never re-hashed. Hashing only happens on collision; this cache
        /// just ensures each URL pays that cost at most once.
        var digestCache: [URL: String] = [:]

        func digest(of url: URL) throws -> String {
            if let cached = digestCache[url] { return cached }
            let value = try hasher(url)
            digestCache[url] = value
            return value
        }

        /// Only same-size files can be identical, so a size mismatch settles a
        /// collision without reading either file from the (slow, spinning) disk.
        var sizes: [URL: Int64] = [:]
        for group in groups { for file in group.all { sizes[file.url] = file.size } }

        let planned = groups
            .sorted(by: { $0.primary.url.path < $1.primary.url.path })
            .map { group -> (group: FileGroup, base: URL, folder: URL, name: String, destination: Destination) in
                let meta = metadata[group.primary.url] ?? RawMetadata()
                let destination = classifier.classify(meta, modificationDate: group.primary.modificationDate)
                let base = libraryRoot.appending(path: layout.folder(for: destination), directoryHint: .isDirectory)
                let name = layout.name(original: group.primary.url.lastPathComponent,
                                       destination: destination, calendar: classifier.calendar)
                return (group, base, folder(for: group.primary, in: group, base: base, metadata: metadata), name, destination)
            }

        // Pass 1: a group already sitting at its destination needs no move,
        // and claims its slots before any incoming file can. Otherwise an
        // incoming file whose source sorts first (`100_MSDCF/`, `!old/`)
        // takes the name and the already-organised file gets renamed or sent
        // to `_duplicates/`. Companions live in the primary's directory
        // (FileGrouper groups per directory), so they stay too.
        // Case-insensitive, like `claimed`: exFAT treats `2015/June/Sony/`
        // and `2015/june/sony/` as one folder (C1, Case B).
        var inPlace: Set<URL> = []
        for item in planned
        where item.group.primary.url.path.lowercased()
                == item.folder.appending(path: item.name, directoryHint: .notDirectory).path.lowercased()
            && item.group.companions.allSatisfy({ folder(for: $0, in: item.group, base: item.base, metadata: metadata) == item.folder }) {
            inPlace.insert(item.group.primary.url)
            for file in item.group.all { claimed[file.url.path.lowercased()] = file.url }
        }

        // Pass 2: everything else.
        for (group, base, folder, name, destination) in planned where !inPlace.contains(group.primary.url) {
            let (target, resolution) = try resolve(
                source: group.primary.url, proposedName: name, in: folder,
                claimed: claimed, sizes: sizes, digest: digest(of:))

            // A suffix can land a file on its own current name (a re-run over
            // a library already flattened with `_1` names): nothing to move.
            if target.path.lowercased() == group.primary.url.path.lowercased() {
                for file in group.all { claimed[file.url.path.lowercased()] = file.url }
                continue
            }

            claimed[target.path.lowercased()] = group.primary.url
            moves.append(PlannedMove(from: group.primary.url, to: target,
                                     dateSource: destination.dateSource, resolution: resolution,
                                     camera: destination.camera, date: destination.date,
                                     unreadable: metadata[group.primary.url]?.unreadable ?? false))
            let oldStem = group.primary.url.deletingPathExtension().lastPathComponent
            let newStem = target.deletingPathExtension().lastPathComponent

            for companion in group.companions {
                let companionTarget: URL
                let companionResolution: CollisionResolution
                if resolution == .duplicate {
                    // The primary's whole group is diverted into _duplicates/;
                    // every companion follows it there directly rather than being
                    // run through the generic claim check against the live
                    // library folder — a companion has no independent chance to
                    // "win" a slot its primary already lost.
                    companionTarget = duplicateURL(for: companion.url)
                    companionResolution = .duplicate
                } else {
                    // The companion takes the primary's final stem (new name and
                    // any suffix), so IMG_1_1.HEIC keeps IMG_1_1.MOV and
                    // IMG_1_1.HEIC.xmp beside it, and a renamed photo keeps its
                    // Live Photo video and `._` file. That proposal is then run
                    // through the same claim check the primary uses: it may itself
                    // collide with an unrelated group's claimed destination, in
                    // which case it is resolved (duplicate or further-suffixed)
                    // independently of the primary's own resolution.
                    let companionProposedName = Layout.companionName(
                        companion.url.lastPathComponent, oldStem: oldStem, newStem: newStem)
                    let (target, res) = try resolve(
                        source: companion.url, proposedName: companionProposedName,
                        in: self.folder(for: companion, in: group, base: base, metadata: metadata),
                        claimed: claimed, sizes: sizes, digest: digest(of:))
                    companionTarget = target
                    companionResolution = res
                }
                claimed[companionTarget.path.lowercased()] = companion.url
                moves.append(PlannedMove(from: companion.url, to: companionTarget,
                                         dateSource: .paired, resolution: companionResolution,
                                         camera: destination.camera, date: destination.date,
                                         unreadable: metadata[companion.url]?.unreadable ?? false))
            }
        }
        return moves
    }

    /// `base/edited` for a file exported from a photo editor (see
    /// `RawMetadata.isEdited`), else `base/<type>` when splitting by type,
    /// else `base`. Decided by the file a member belongs to, so a sidecar
    /// or `._` file lands beside its own photo: a RAW and its Lightroom
    /// export side by side split into the tree and `edited/`.
    private func folder(for member: ScannedFile, in group: FileGroup, base: URL,
                        metadata: [URL: RawMetadata]) -> URL {
        let owner = Self.owner(of: member, in: group)
        if metadata[owner.url]?.isEdited == true {
            return base.appending(path: "edited", directoryHint: .isDirectory)
        }
        return splitByType ? base.appending(path: Self.typeFolder(of: owner), directoryHint: .isDirectory) : base
    }

    /// The photo or video a member travels with: itself for a still, RAW or
    /// lone video; the primary for a Live Photo's video; for a sidecar or
    /// `._` file, the exact member it describes (`IMG_1.RW2.xmp` -> the RAW,
    /// `._IMG_1.JPG` -> the JPG), else the primary.
    static func owner(of member: ScannedFile, in group: FileGroup) -> ScannedFile {
        switch member.kind {
        case .raw, .still:
            return member
        case .video:
            return member.url == group.primary.url ? member : owner(of: group.primary, in: group)
        case .sidecar, .appleDouble:
            let name = member.kind == .appleDouble
                ? String(member.url.lastPathComponent.dropFirst(2))
                : member.url.deletingPathExtension().lastPathComponent
            let described = group.all.first { $0.url != member.url && $0.url.lastPathComponent == name } ?? group.primary
            return described.url == member.url ? member : owner(of: described, in: group)
        }
    }

    /// `raw`, `video`, or a still's normalised extension (`jpg`, `heic`, `png`…).
    static func typeFolder(of file: ScannedFile) -> String {
        switch file.kind {
        case .raw: return "raw"
        case .video: return "video"
        case .still:
            let ext = file.url.pathExtension.lowercased()
            return ["jpeg": "jpg", "tif": "tiff", "heif": "heic"][ext] ?? ext
        case .sidecar, .appleDouble: return "other"
        }
    }

    /// The shared claim check: does `proposedName` in `folder` collide with
    /// something already claimed? If not, it's free. If so, and the sizes
    /// match, hash both files
    /// (via the memoizing `digest` closure) — equal content becomes a
    /// `.duplicate` relocated under `_duplicates/`; different content is
    /// `.suffixed` to the next free numeric suffix. Used identically for a
    /// group's primary and for each of its companions.
    private func resolve(source: URL, proposedName: String, in folder: URL,
                         claimed: [String: URL], sizes: [URL: Int64],
                         digest: (URL) throws -> String) throws -> (target: URL, resolution: CollisionResolution) {
        let proposedTarget = folder.appending(path: proposedName, directoryHint: .notDirectory)
        guard let incumbent = claimed[proposedTarget.path.lowercased()] else {
            return (proposedTarget, .none)
        }
        if sizes[incumbent] == sizes[source], try digest(incumbent) == digest(source) {
            return (duplicateURL(for: source), .duplicate)
        }
        return (freeSuffixedURL(in: folder, name: proposedName, claimed: claimed), .suffixed)
    }

    /// `_duplicates/<path relative to the library root>`, preserving the original layout.
    private func duplicateURL(for source: URL) -> URL {
        let rootPath = libraryRoot.path.hasSuffix("/") ? libraryRoot.path : libraryRoot.path + "/"
        let relative = source.path.hasPrefix(rootPath)
            ? String(source.path.dropFirst(rootPath.count))
            : source.lastPathComponent
        return libraryRoot
            .appending(path: "_duplicates", directoryHint: .isDirectory)
            .appending(path: relative, directoryHint: .notDirectory)
    }

    private func freeSuffixedURL(in folder: URL, name: String,
                                 claimed: [String: URL]) -> URL {
        // ponytail: linear probe from _1, so N same-name files cost O(N²)
        // lookups; fine for bursts, cache the next free n per name if a
        // folder ever holds thousands of one name.
        var n = 1
        while true {
            let candidate = folder.appending(path: applySuffix(n, to: name), directoryHint: .notDirectory)
            if claimed[candidate.path.lowercased()] == nil { return candidate }
            n += 1
        }
    }

    private func applySuffix(_ n: Int, to name: String) -> String {
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return ext.isEmpty ? "\(stem)_\(n)" : "\(stem)_\(n).\(ext)"
    }
}
