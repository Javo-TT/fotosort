import Foundation

public final class ScanCache: @unchecked Sendable {
    private var entries: [String: RawMetadata]
    private let url: URL
    private let lock = NSLock()

    public init(url: URL, entries: [String: RawMetadata] = [:]) {
        self.url = url
        self.entries = entries
    }

    /// Bumped whenever `RawMetadata` gains a field an older entry can't
    /// answer (v2: `software`, v3: `unreadable`). Older files are left on
    /// disk unused and files are read once more.
    public static func defaultURL(forVolumeNamed name: String) -> URL {
        supportDirectory().appending(path: "scan-v3-\(name).json", directoryHint: .notDirectory)
    }

    public static func supportDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appending(path: "Fotosort", directoryHint: .isDirectory)
    }

    /// Name, size and mtime, deliberately not the folder: a move within the
    /// volume keeps all three, so entries survive an apply, an undo, or the
    /// user reorganising by hand, and a re-scan after sorting stays cheap
    /// instead of re-reading every file for hours.
    /// ponytail: two different files sharing name, byte size and mtime second
    /// would share an entry; include a content hash if that ever shows up.
    private static func key(for file: ScannedFile) -> String {
        "\(file.url.lastPathComponent)|\(file.size)|\(Int(file.modificationDate.timeIntervalSince1970))"
    }

    public func metadata(for file: ScannedFile) -> RawMetadata? {
        lock.lock(); defer { lock.unlock() }
        return entries[Self.key(for: file)]
    }

    public func store(_ metadata: RawMetadata, for file: ScannedFile) {
        lock.lock(); defer { lock.unlock() }
        entries[Self.key(for: file)] = metadata
    }

    public func save() throws {
        lock.lock()
        let snapshot = entries
        lock.unlock()

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(snapshot)
        try data.write(to: url, options: .atomic)
    }

    public static func load(url: URL) throws -> ScanCache {
        guard let data = try? Data(contentsOf: url) else { return ScanCache(url: url) }
        let entries = (try? JSONDecoder().decode([String: RawMetadata].self, from: data)) ?? [:]
        return ScanCache(url: url, entries: entries)
    }
}
