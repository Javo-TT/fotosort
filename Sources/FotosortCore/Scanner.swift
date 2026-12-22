import Foundation

public struct Scanner: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    private static let stillExtensions: Set<String> =
        ["jpg", "jpeg", "png", "heic", "heif", "tiff", "tif", "gif", "webp", "bmp", "avif", "jxl"]
    private static let rawExtensions: Set<String> =
        ["raw", "dng", "crw", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2", "rw2", "rwl", "orf", "raf", "srw", "pef",
         "3fr", "fff", "iiq", "x3f", "gpr"]
    private static let videoExtensions: Set<String> =
        ["mov", "mp4", "m4v", "avi", "mpg", "mpeg", "3gp", "mts", "m2ts", "mkv", "webm", "wmv"]
    private static let sidecarExtensions: Set<String> = ["xmp", "aae"]

    // `_duplicates` is Planner's own output folder (I2): without this, a
    // second run over an already-sorted library re-scans it, plans
    // `/_duplicates/dump/A.JPG -> /_duplicates/_duplicates/dump/A.JPG`, and
    // nests one level deeper on every subsequent run -- not a data loss, but
    // unbounded depth growth and a review screen full of meaningless moves.
    private static let excludedDirectoryNames: Set<String> = ["System Volume Information", "_duplicates", Archiver.folderName]
    private static let packageExtensions: Set<String> = ["photoslibrary", "app", "bundle", "framework"]

    public static func isExcludedDirectory(_ name: String) -> Bool {
        if name.hasPrefix(".") { return true }
        if excludedDirectoryNames.contains(name) { return true }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return packageExtensions.contains(ext)
    }

    public static func mediaKind(forFilename name: String) -> MediaKind? {
        if name.hasPrefix("._") { return .appleDouble }
        if name.hasPrefix(".") { return nil }
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        if stillExtensions.contains(ext) { return .still }
        if rawExtensions.contains(ext) { return .raw }
        if videoExtensions.contains(ext) { return .video }
        if sidecarExtensions.contains(ext) { return .sidecar }
        return nil
    }

    /// Fast pass with no metadata reads, used for an accurate progress denominator.
    ///
    /// `onSkip`, if provided, is called once for every entry the walk could not
    /// stat and for every symlink it deliberately did not follow (see `walk`'s
    /// doc comment) — a way for a caller to learn that entries were skipped and
    /// how many, without the walk aborting on a bad entry.
    public func countFiles(onSkip: ((URL) -> Void)? = nil) throws -> Int {
        var count = 0
        walk(onSkip: onSkip) { _, name, _ in
            if Scanner.mediaKind(forFilename: name) != nil { count += 1 }
        }
        return count
    }

    /// `onSkip`, if provided, is called once for every entry the walk could not
    /// stat and for every symlink it deliberately did not follow (see `walk`'s
    /// doc comment) — a way for a caller to learn that entries were skipped and
    /// how many, without the walk aborting on a bad entry.
    ///
    /// `shouldStop`, checked at every directory entry, ends the walk early.
    public func scan(onFile: (ScannedFile) -> Void, onSkip: ((URL) -> Void)? = nil,
                     shouldStop: () -> Bool = { false }) throws {
        walk(onSkip: onSkip, shouldStop: shouldStop) { url, name, values in
            guard let kind = Scanner.mediaKind(forFilename: name) else { return }
            onFile(ScannedFile(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate ?? .distantPast,
                kind: kind
            ))
        }
    }

    private func walk(
        onSkip: ((URL) -> Void)?,
        shouldStop: () -> Bool = { false },
        body: (URL, String, URLResourceValues) -> Void
    ) {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .nameKey,
        ]
        walkDirectory(root, keys: keys, onSkip: onSkip, shouldStop: shouldStop, body: body)
    }

    private func walkDirectory(
        _ directory: URL,
        keys: Set<URLResourceKey>,
        onSkip: ((URL) -> Void)?,
        shouldStop: () -> Bool,
        body: (URL, String, URLResourceValues) -> Void
    ) {
        guard let handle = opendir(directory.path) else {
            onSkip?(directory)
            return
        }
        defer { closedir(handle) }

        while !shouldStop(), let entry = readdir(handle) {
            var rawName = entry.pointee.d_name
            let name = withUnsafeBytes(of: &rawName) { raw -> String in
                String(cString: raw.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            if name == "." || name == ".." { continue }

            let childURL = directory.appendingPathComponent(name)
            let values: URLResourceValues
            do {
                values = try childURL.resourceValues(forKeys: keys)
            } catch {
                onSkip?(childURL)
                continue
            }
            let resolvedName = values.name ?? name

            if values.isSymbolicLink == true {
                // Never follow symlinks — see the "Symlink policy" note above.
                onSkip?(childURL)
                continue
            }

            if values.isDirectory == true {
                if !Scanner.isExcludedDirectory(resolvedName) {
                    walkDirectory(childURL, keys: keys, onSkip: onSkip, shouldStop: shouldStop, body: body)
                }
                continue
            }
            body(childURL, resolvedName, values)
        }
    }
}
