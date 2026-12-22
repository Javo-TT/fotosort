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

    /// Every slot found taken while looking for a free `name`, `name_1`,
    /// `name_2`… in one folder. Slots are never given back during a plan, so
    /// each search resumes where the last one stopped: N files wanting one
    /// name cost O(N) lookups in total, not O(N²).
    private struct Slots {
        var next = 0
        /// Files holding the taken slots, by size: only a same-size file can
        /// be identical, so nothing else is ever read from the (slow) disk.
        var holders: [Int64: [(file: URL, slot: Int)]] = [:]
    }

    /// Where one file ends up. `slotName` is its name there, or for a
    /// duplicate the name of the identical file already in the library.
    private struct Placement {
        var target: URL
        var slotName: String
        var resolution: CollisionResolution
    }

    public func plan(groups: [FileGroup], metadata: [URL: RawMetadata]) throws -> [PlannedMove] {
        /// lowercased destination path -> the source that claimed it.
        /// Lowercased because exFAT treats `2015/June/Sony/` and
        /// `2015/june/sony/` as one folder (C1, Case B).
        var claimed: [String: URL] = [:]
        var slots: [String: Slots] = [:]
        var placed: [URL: Placement] = [:]
        var sizes: [URL: Int64] = [:]
        for group in groups { for file in group.all { sizes[file.url] = file.size } }

        /// Each file is hashed at most once. Nil when it can't be read (a bad
        /// sector, say): it then can't be shown to be a copy of anything, so
        /// it is kept under its own name rather than failing the whole plan.
        var digests: [URL: String?] = [:]
        func digest(_ url: URL) -> String? {
            if let known = digests[url] { return known }
            let value = try? hasher(url)
            digests[url] = .some(value)
            return value
        }

        func place(_ file: URL, at target: URL, slotName: String? = nil, _ resolution: CollisionResolution = .none) {
            claimed[target.path.lowercased()] = file
            placed[file] = Placement(target: target, slotName: slotName ?? target.lastPathComponent, resolution: resolution)
        }

        /// The first free slot for `name` in `folder`, or `_duplicates/` when
        /// a file holding one of the taken slots has the same content.
        func resolve(_ source: URL, name: String, in folder: URL) -> Placement {
            let key = folder.appending(path: name, directoryHint: .notDirectory).path.lowercased()
            var taken = slots[key] ?? Slots()
            var slotName = applySuffix(taken.next, to: name)
            var target = folder.appending(path: slotName, directoryHint: .notDirectory)
            while let holder = claimed[target.path.lowercased()] {
                taken.holders[sizes[holder] ?? -1, default: []].append((holder, taken.next))
                taken.next += 1
                slotName = applySuffix(taken.next, to: name)
                target = folder.appending(path: slotName, directoryHint: .notDirectory)
            }
            slots[key] = taken

            if let sameSize = taken.holders[sizes[source] ?? 0], let mine = digest(source),
               let twin = sameSize.first(where: { digest($0.file) == mine }) {
                return Placement(target: duplicateURL(for: source, claimed: claimed),
                                 slotName: applySuffix(twin.slot, to: name), resolution: .duplicate)
            }
            return Placement(target: target, slotName: slotName, resolution: taken.next == 0 ? .none : .suffixed)
        }

        let planned = groups
            .sorted { $0.primary.url.path < $1.primary.url.path }
            .map { group -> (group: FileGroup, base: URL, folder: URL, name: String, destination: Destination) in
                let destination = classifier.classify(Self.metadata(for: group, in: metadata),
                                                      modificationDate: group.primary.modificationDate)
                let base = libraryRoot.appending(path: layout.folder(for: destination), directoryHint: .isDirectory)
                let name = layout.name(original: group.primary.url.lastPathComponent,
                                       destination: destination, calendar: classifier.calendar)
                return (group, base, folder(for: group.primary, in: group, base: base, metadata: metadata), name, destination)
            }

        // Pass 1: files already where they belong stay, and claim their slots
        // before any incoming file can. Otherwise an incoming file whose
        // source sorts first (`100_MSDCF/`, `!old/`) takes the name and the
        // already-organised file gets renamed or sent to `_duplicates/`.
        // Exact names first, then files an earlier run suffixed (`name_3`),
        // unless such a file turns out to be a copy.
        for suffixed in [false, true] {
            for (group, base, folder, name, _) in planned where placed[group.primary.url] == nil {
                let url = group.primary.url
                guard Self.sameFolder(url, folder), suffixed
                        ? isSuffixed(url.lastPathComponent, from: name)
                            && resolve(url, name: name, in: folder).resolution != .duplicate
                        : url.lastPathComponent.lowercased() == name.lowercased()
                else { continue }
                place(url, at: url)
                for file in group.companions
                where Self.sameFolder(file.url, self.folder(for: file, in: group, base: base, metadata: metadata)) {
                    place(file.url, at: file.url)
                }
            }
        }

        // Pass 2: everything else. Photos and videos first, then sidecars,
        // then `._` files, because the latter two follow the file they
        // describe.
        var moves: [PlannedMove] = []
        for (group, base, folder, name, destination) in planned {
            let primary = group.primary.url
            if placed[primary] == nil {
                let p = resolve(primary, name: name, in: folder)
                place(primary, at: p.target, slotName: p.slotName, p.resolution)
            }
            // Companions take the primary's final stem (new name and any
            // suffix), so IMG_1_1.HEIC keeps IMG_1_1.MOV beside it.
            let oldStem = primary.deletingPathExtension().lastPathComponent
            let newStem = URL(fileURLWithPath: placed[primary]!.slotName).deletingPathExtension().lastPathComponent

            func isMedia(_ file: ScannedFile) -> Bool { file.kind != .sidecar && file.kind != .appleDouble }
            // A photo or video is judged on its own content. Only a file
            // with an identical copy in the library goes to `_duplicates/`:
            // a video whose HEIC is a duplicate joins the HEIC that was kept.
            for file in group.companions where isMedia(file) && placed[file.url] == nil {
                let p = resolve(file.url,
                                name: Layout.companionName(file.url.lastPathComponent, oldStem: oldStem, newStem: newStem),
                                in: self.folder(for: file, in: group, base: base, metadata: metadata))
                place(file.url, at: p.target, slotName: p.slotName, p.resolution)
            }
            for kind in [MediaKind.sidecar, .appleDouble] {
                for file in group.companions where file.kind == kind && placed[file.url] == nil {
                    let described = Self.described(by: file, in: group)
                    let parent = placed[described.url]!
                    if parent.resolution == .duplicate {
                        place(file.url, at: duplicateURL(for: file.url, claimed: claimed), .duplicate)
                        continue
                    }
                    // `P1.JPG.xmp` and `._P1.JPG` carry the whole name of the
                    // file they describe; `P1.xmp` only its stem.
                    let old = file.url.lastPathComponent, parentOld = described.url.lastPathComponent
                    let newName = old.contains(parentOld)
                        ? old.replacingOccurrences(of: parentOld, with: parent.slotName)
                        : Layout.companionName(old, oldStem: oldStem, newStem: newStem)
                    let p = resolve(file.url, name: newName, in: parent.target.deletingLastPathComponent())
                    place(file.url, at: p.target, slotName: p.slotName, p.resolution)
                }
            }

            for file in group.all {
                let p = placed[file.url]!
                guard p.target.path.lowercased() != file.url.path.lowercased() else { continue }
                moves.append(PlannedMove(from: file.url, to: p.target,
                                         dateSource: file.url == primary ? destination.dateSource : .paired,
                                         resolution: p.resolution,
                                         camera: destination.camera, date: destination.date,
                                         unreadable: metadata[file.url]?.unreadable ?? false))
            }
        }
        return moves
    }

    /// The primary's metadata, with a missing date (and camera) taken from
    /// the photo or video beside it: a RAW from a camera macOS doesn't
    /// support yet has a JPG that knows both.
    private static func metadata(for group: FileGroup, in metadata: [URL: RawMetadata]) -> RawMetadata {
        var meta = metadata[group.primary.url] ?? RawMetadata()
        guard meta.date == nil,
              let partner = group.companions.lazy.compactMap({ metadata[$0.url] }).first(where: { $0.date != nil })
        else { return meta }
        meta.date = partner.date
        meta.dateSource = partner.dateSource
        if meta.make == nil { (meta.make, meta.model) = (partner.make, partner.model) }
        return meta
    }

    private static func sameFolder(_ file: URL, _ folder: URL) -> Bool {
        file.deletingLastPathComponent().path.lowercased() == folder.path.lowercased()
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
            return owner(of: described(by: member, in: group), in: group)
        }
    }

    /// The exact member a sidecar or `._` file describes, else the primary.
    private static func described(by member: ScannedFile, in group: FileGroup) -> ScannedFile {
        let name = member.kind == .appleDouble
            ? String(member.url.lastPathComponent.dropFirst(2))
            : member.url.deletingPathExtension().lastPathComponent
        return group.all.first { $0.url != member.url && $0.url.lastPathComponent == name } ?? group.primary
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

    /// `_duplicates/<path relative to the library root>`, preserving the
    /// original layout. `_duplicates/` is never scanned, so what earlier runs
    /// left there is looked up on disk; an occupied slot gets a suffix.
    private func duplicateURL(for source: URL, claimed: [String: URL]) -> URL {
        let rootPath = libraryRoot.path.hasSuffix("/") ? libraryRoot.path : libraryRoot.path + "/"
        let relative = source.path.hasPrefix(rootPath)
            ? String(source.path.dropFirst(rootPath.count))
            : source.lastPathComponent
        let wanted = libraryRoot
            .appending(path: "_duplicates", directoryHint: .isDirectory)
            .appending(path: relative, directoryHint: .notDirectory)
        var target = wanted
        var n = 0
        while claimed[target.path.lowercased()] != nil || FileManager.default.fileExists(atPath: target.path) {
            n += 1
            target = wanted.deletingLastPathComponent()
                .appending(path: applySuffix(n, to: wanted.lastPathComponent), directoryHint: .notDirectory)
        }
        return target
    }

    /// `name` itself for slot 0, else `stem_n.ext`.
    private func applySuffix(_ n: Int, to name: String) -> String {
        guard n > 0 else { return name }
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        return ext.isEmpty ? "\(stem)_\(n)" : "\(stem)_\(n).\(ext)"
    }

    /// Whether `actual` is `name` with a collision suffix from an earlier run.
    private func isSuffixed(_ actual: String, from name: String) -> Bool {
        let stem = URL(fileURLWithPath: actual).deletingPathExtension().lastPathComponent
        guard let n = stem.split(separator: "_").last.flatMap({ Int($0) }), n > 0 else { return false }
        return applySuffix(n, to: name).lowercased() == actual.lowercased()
    }
}
