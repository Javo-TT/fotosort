import Foundation

/// Builds a throwaway directory tree for filesystem tests and removes it on deinit.
final class TempDir {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "fotosort-tests-" + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ relativePath: String, contents: String = "x") throws -> URL {
        let target = url.appending(path: relativePath, directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: target)
        return target
    }

    func makeDirectory(_ relativePath: String) throws -> URL {
        let target = url.appending(path: relativePath, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }
}
