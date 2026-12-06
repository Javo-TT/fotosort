import Foundation

public enum DateSource: String, Sendable, Codable, Equatable {
    case exif
    case quicktime
    case modificationTime
    case paired
}

public enum MediaKind: String, Sendable, Codable, Equatable {
    case still
    case raw
    case video
    case sidecar
    case appleDouble
}

public struct RawMetadata: Sendable, Codable, Equatable {
    public var date: Date?
    public var dateSource: DateSource?
    public var make: String?
    public var model: String?
    /// TIFF `Software`: the program that wrote the file, e.g. "Adobe
    /// Photoshop Lightroom Classic 15.0 (Macintosh)" or camera firmware.
    public var software: String?
    /// macOS could not decode the file as an image: no recognised format, or
    /// no image size. Damaged files (e.g. a JPEG whose blocks hold another
    /// file's data) read this way, as do formats macOS doesn't support.
    public var unreadable: Bool

    public init(date: Date? = nil, dateSource: DateSource? = nil,
                make: String? = nil, model: String? = nil, software: String? = nil,
                unreadable: Bool = false) {
        self.date = date
        self.dateSource = dateSource
        self.make = make
        self.model = model
        self.software = software
        self.unreadable = unreadable
    }

    /// Exported from a photo editor rather than straight from a camera.
    /// Editors keep the camera's make, model and date on export, so the
    /// software tag is the only reliable sign.
    /// ponytail: name list, extend it when another editor's exports show up.
    public var isEdited: Bool {
        guard let software = software?.lowercased() else { return false }
        return ["lightroom", "photoshop", "capture one", "darktable", "dxo", "luminar",
                "affinity photo", "pixelmator", "on1 photo"].contains { software.contains($0) }
    }
}

public struct ScannedFile: Sendable, Equatable {
    public var url: URL
    public var size: Int64
    public var modificationDate: Date
    public var kind: MediaKind

    public init(url: URL, size: Int64, modificationDate: Date, kind: MediaKind) {
        self.url = url
        self.size = size
        self.modificationDate = modificationDate
        self.kind = kind
    }
}

public struct FileGroup: Sendable, Equatable {
    public var primary: ScannedFile
    public var companions: [ScannedFile]

    public init(primary: ScannedFile, companions: [ScannedFile]) {
        self.primary = primary
        self.companions = companions
    }

    public var all: [ScannedFile] { [primary] + companions }
}

public struct Destination: Sendable, Equatable {
    public var year: Int
    public var month: Int
    public var camera: String
    public var dateSource: DateSource
    /// The resolved capture (or fallback) date, for date-based file names.
    public var date: Date

    public init(year: Int, month: Int, camera: String, dateSource: DateSource,
                date: Date = Date(timeIntervalSince1970: 0)) {
        self.year = year
        self.month = month
        self.camera = camera
        self.dateSource = dateSource
        self.date = date
    }

    public var relativePath: String {
        "\(year)/\(MonthNames.english[month - 1])/\(camera)"
    }
}

public enum CollisionResolution: String, Sendable, Codable, Equatable {
    case none
    case suffixed
    case duplicate
}

public struct PlannedMove: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var from: URL
    public var to: URL
    public var dateSource: DateSource
    public var resolution: CollisionResolution
    /// The camera folder token the planner chose (`unknown` included). Nil
    /// for moves rebuilt from a journal or made by hand.
    public var camera: String?
    /// The date that decided the destination, shown on review tiles. Nil
    /// for moves rebuilt from a journal or made by hand.
    public var date: Date?
    /// The source file could not be opened as an image (see
    /// `RawMetadata.unreadable`); flagged for review, still moved by date.
    public var unreadable: Bool

    public init(id: UUID = UUID(), from: URL, to: URL,
                dateSource: DateSource, resolution: CollisionResolution,
                camera: String? = nil, date: Date? = nil, unreadable: Bool = false) {
        self.id = id
        self.from = from
        self.to = to
        self.dateSource = dateSource
        self.resolution = resolution
        self.camera = camera
        self.date = date
        self.unreadable = unreadable
    }
}
