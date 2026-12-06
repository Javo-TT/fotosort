import Foundation
import ImageIO
import AVFoundation

/// The only component that touches Apple's media frameworks. Reads file headers
/// rather than decoding pixels. Never throws: an unreadable file is classified
/// with empty metadata, not skipped.
public enum MetadataReader {

    public static func read(url: URL, kind: MediaKind) -> RawMetadata {
        switch kind {
        case .still, .raw:
            return readStill(url)
        case .video:
            return readVideo(url)
        case .sidecar, .appleDouble:
            return RawMetadata()
        }
    }

    private static func readStill(_ url: URL) -> RawMetadata {
        // No recognised format, or no image size: macOS can't show this file.
        // A healthy photo without EXIF (a screenshot) still has both.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) != nil,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] != nil
        else { return RawMetadata(unreadable: true) }

        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]

        let make = tiff?[kCGImagePropertyTIFFMake] as? String
        let model = tiff?[kCGImagePropertyTIFFModel] as? String
        let software = tiff?[kCGImagePropertyTIFFSoftware] as? String

        // Capture time first; scanners and editors often only write the
        // digitized or TIFF modification time, still better than file mtime.
        let date = [exif?[kCGImagePropertyExifDateTimeOriginal],
                    exif?[kCGImagePropertyExifDateTimeDigitized],
                    tiff?[kCGImagePropertyTIFFDateTime]]
            .lazy
            .compactMap { ($0 as? String).flatMap(exifFormatter.date(from:)) }
            .first(where: isPlausible)

        return RawMetadata(date: date,
                           dateSource: date == nil ? nil : .exif,
                           make: make,
                           model: model,
                           software: software)
    }

    /// Plain reference box carrying the async result back across the semaphore.
    /// Marked `@unchecked Sendable` because access is manually serialized: the
    /// `Task` below writes to it exactly once, then signals; the waiting
    /// thread only reads it after `wait()` returns, so there is no overlap.
    private final class VideoMetadataBox: @unchecked Sendable {
        var date: Date?
        var make: String?
        var model: String?
    }

    private static func readVideo(_ url: URL) -> RawMetadata {
        let asset = AVURLAsset(url: url)
        let box = VideoMetadataBox()

        // Synchronous access is acceptable here: the scan path is single-threaded
        // by design, and `read(url:kind:)` is a plain nonisolated static function
        // — it carries no actor isolation, so it is never invoked as MainActor-
        // isolated code and never runs *on* the main thread by virtue of being
        // called from one. The unstructured `Task` below is scheduled onto
        // Swift's cooperative thread pool, a pool distinct from whatever thread
        // called `read`. Blocking that calling thread on the semaphore cannot
        // starve the pool thread the `Task` needs, and the scan path never has
        // more than one such call in flight at a time, so there is no
        // thread-pool exhaustion path either. If `read` were ever called from
        // an actor-isolated or `@MainActor` context, or concurrently from many
        // callers at once, this pattern would need to change.
        let semaphore = DispatchSemaphore(value: 0)
        Task {
            box.date = try? await asset.load(.creationDate)?.load(.dateValue)
            if let items = try? await asset.load(.metadata) {
                for item in items {
                    guard let key = item.key as? String else { continue }
                    if key.contains("make") { box.make = try? await item.load(.stringValue) }
                    if key.contains("model") { box.model = try? await item.load(.stringValue) }
                }
            }
            semaphore.signal()
        }
        semaphore.wait()

        let date = box.date.flatMap { isPlausible($0) ? $0 : nil }
        return RawMetadata(date: date,
                           dateSource: date == nil ? nil : .quicktime,
                           make: box.make,
                           model: box.model)
    }

    /// Rejects the placeholder dates unset clocks and zeroed headers produce:
    /// a QuickTime creation time of 0 decodes to 1904-01-01, a zeroed Unix
    /// timestamp to 1970-01-01. Both would file a photo under a year it was
    /// never taken; returning nil lets the file fall back to mtime instead,
    /// which the review screen flags. Also rejects dates more than a day in
    /// the future.
    static func isPlausible(_ date: Date) -> Bool {
        date > Date(timeIntervalSince1970: 86_400 * 2)
            && date < Date().addingTimeInterval(86_400)
    }

    /// EXIF dates carry no timezone. They are wall-clock times, so they are
    /// parsed in the current timezone and their year/month components used
    /// as recorded — a photo taken at 23:00 on 30 September stays in september.
    private static let exifFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        f.timeZone = .current
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
