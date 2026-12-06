import Foundation

/// Builds a throwaway directory tree for filesystem tests and removes it on
/// deinit. Mirrors `Tests/FotosortCoreTests/Support/TempDir.swift`; kept as
/// a separate copy because SwiftPM test targets can't share sources without
/// a dedicated library target for it, and this one file isn't worth that.
///
/// `removeItem` here is test-only cleanup (the repo's Sources/ ban on it
/// does not apply to Tests/), and it only ever touches paths under
/// `NSTemporaryDirectory()` that this class itself created — never anything
/// resembling the real photo library.
final class TempDir {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appending(path: "fotosort-app-tests-" + UUID().uuidString, directoryHint: .isDirectory)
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
}
