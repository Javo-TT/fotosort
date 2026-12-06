import Foundation

/// After a run, source folders the moves left without any photo or video are
/// moved — never deleted — into `_archive/`, keeping their path under the
/// library root and anything else still inside them (`.DS_Store`, orphaned
/// sidecars, documents). Returned as ordinary `PlannedMove`s so the journal
/// records them like any file move: undo replays newest-first, so a folder
/// comes back before the files that return into it.
public enum Archiver {
    public static let folderName = "_archive"

    /// Topmost folders, between the sources of `moves` and `libraryRoot`
    /// (exclusive), that now hold no media at any depth. Reads the
    /// filesystem as it is now, so call this after the moves ran: a folder a
    /// skipped move left media in is never archived.
    public static func moves(after moves: [PlannedMove], libraryRoot: URL,
                             fileManager: FileManager = .default) -> [PlannedMove] {
        let root = libraryRoot.standardizedFileURL.path
        let reserved = [Archiver.folderName, "_duplicates"].map { root + "/" + $0 }

        var candidates: Set<String> = []
        for move in moves {
            var dir = move.from.deletingLastPathComponent().standardizedFileURL.path
            while dir.hasPrefix(root + "/"), candidates.insert(dir).inserted {
                dir = (dir as NSString).deletingLastPathComponent
            }
        }

        var spent: [String: Bool] = [:]
        for dir in candidates.sorted(by: { depth($0) > depth($1) }) {
            if reserved.contains(where: { dir == $0 || dir.hasPrefix($0 + "/") }) { continue }
            spent[dir] = isSpent(dir, candidates: candidates, spent: spent, fileManager: fileManager)
        }

        // Topmost spent folders only: one whose parent is also spent moves
        // with it. Parents sort before children in ascending path order.
        var archived: [String] = []
        var archivedSet: Set<String> = []
        for dir in candidates.sorted() where spent[dir] == true {
            var ancestor = (dir as NSString).deletingLastPathComponent
            var covered = false
            while ancestor.hasPrefix(root + "/") {
                if archivedSet.contains(ancestor) { covered = true; break }
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            if !covered { archived.append(dir); archivedSet.insert(dir) }
        }

        return archived.map { dir in
            let relative = String(dir.dropFirst(root.count + 1))
            return PlannedMove(from: URL(fileURLWithPath: dir, isDirectory: true),
                               to: freeURL(root + "/" + Archiver.folderName + "/" + relative, fileManager: fileManager),
                               dateSource: .modificationTime, resolution: .none)
        }
    }

    private static func depth(_ path: String) -> Int { path.reduce(0) { $1 == "/" ? $0 + 1 : $0 } }

    private static func isMedia(_ name: String) -> Bool {
        switch Scanner.mediaKind(forFilename: name) {
        case .still, .raw, .video: return true
        default: return false
        }
    }

    /// Missing or unreadable counts as not spent, so it is left alone.
    private static func isSpent(_ dir: String, candidates: Set<String>, spent: [String: Bool],
                                fileManager: FileManager) -> Bool {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let children = try? fileManager.contentsOfDirectory(
            at: URL(fileURLWithPath: dir, isDirectory: true), includingPropertiesForKeys: keys) else { return false }
        for child in children {
            let values = try? child.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true { continue } // moving a link moves no media
            if values?.isDirectory == true {
                let path = dir + "/" + child.lastPathComponent
                let childSpent = candidates.contains(path)
                    ? spent[path] ?? false
                    : !containsMedia(path, fileManager: fileManager)
                if !childSpent { return false }
            } else if isMedia(child.lastPathComponent) {
                return false
            }
        }
        return true
    }

    /// Any still/raw/video file anywhere below `dir`. An unreadable folder
    /// counts as holding media, so it is left where it is.
    private static func containsMedia(_ dir: String, fileManager: FileManager) -> Bool {
        guard let entries = fileManager.enumerator(atPath: dir) else { return true }
        for case let path as String in entries where isMedia((path as NSString).lastPathComponent) {
            return true
        }
        return false
    }

    /// `path`, or `path_1`, `path_2`… when an earlier run already archived a
    /// folder of the same name.
    private static func freeURL(_ path: String, fileManager: FileManager) -> URL {
        var candidate = path
        var n = 1
        while fileManager.fileExists(atPath: candidate) {
            candidate = "\(path)_\(n)"
            n += 1
        }
        return URL(fileURLWithPath: candidate, isDirectory: true)
    }
}
