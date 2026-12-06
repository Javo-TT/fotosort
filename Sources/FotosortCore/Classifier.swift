import Foundation

/// Pure: no I/O, no framework types beyond Foundation values. The calendar is
/// injected so tests can pin a timezone.
public struct Classifier: Sendable {
    public let calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public func classify(_ meta: RawMetadata, modificationDate: Date) -> Destination {
        let resolvedDate: Date
        let source: DateSource

        if let embedded = meta.date {
            resolvedDate = embedded
            source = meta.dateSource ?? .exif
        } else {
            resolvedDate = modificationDate
            source = .modificationTime
        }

        let parts = calendar.dateComponents([.year, .month], from: resolvedDate)
        return Destination(
            year: parts.year ?? 1970,
            month: parts.month ?? 1,
            camera: CameraNormalizer.normalize(make: meta.make, model: meta.model),
            dateSource: source,
            date: resolvedDate
        )
    }
}
