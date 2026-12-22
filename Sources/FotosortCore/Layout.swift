import Foundation

/// Which folders files land in.
public enum FolderStyle: String, CaseIterable, Sendable, Codable, Identifiable {
    case yearMonthCamera
    case year

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .yearMonthCamera: return "Year / Month / Camera"
        case .year: return "Year"
        }
    }
}

/// What files are called once they land.
public enum NameStyle: String, CaseIterable, Sendable, Codable, Identifiable {
    case original
    case dateTimeCamera
    case dateTime
    case dateCameraOriginal

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .original: return "Original name"
        case .dateTimeCamera: return "Date, time and camera"
        case .dateTime: return "Date and time"
        case .dateCameraOriginal: return "Date, camera and original name"
        }
    }
}

/// Where a file lands and what it is called: folders and names chosen
/// independently, so date-based names work in the year/month/camera tree as
/// well as in flat year folders. Renamed files sort by capture time in Finder.
public struct Layout: Sendable, Codable, Hashable {
    public var folders: FolderStyle
    public var names: NameStyle

    public init(folders: FolderStyle, names: NameStyle) {
        self.folders = folders
        self.names = names
    }

    public static let yearMonthCamera = Layout(folders: .yearMonthCamera, names: .original)
    public static let yearDateTimeCamera = Layout(folders: .year, names: .dateTimeCamera)
    public static let yearDateTime = Layout(folders: .year, names: .dateTime)
    public static let yearDateCameraOriginal = Layout(folders: .year, names: .dateCameraOriginal)
    public static let yearOriginal = Layout(folders: .year, names: .original)

    public var renames: Bool { names != .original }

    /// One destination path in this layout, for the picker and the Apply
    /// confirmation. `typeFolder` is shown when splitting by type.
    public func example(splitByType: Bool) -> String {
        let folder = folders == .yearMonthCamera ? "2025/september/iphone" : "2025"
        let type = splitByType ? "/heic" : ""
        let name: String
        switch names {
        case .original: name = "IMG_1234.HEIC"
        case .dateTimeCamera: name = "2025-09-14 10.32.05 iphone.HEIC"
        case .dateTime: name = "2025-09-14 10.32.05.HEIC"
        case .dateCameraOriginal: name = "2025-09-14 iphone IMG_1234.HEIC"
        }
        return "\(folder)\(type)/\(name)"
    }

    func folder(for destination: Destination) -> String {
        folders == .yearMonthCamera ? destination.relativePath : String(destination.year)
    }

    /// The new file name, keeping the original extension. Colons are not
    /// used in times: Finder shows them as slashes. An `unknown` camera is
    /// left out of the name rather than spelled out.
    func name(original: String, destination: Destination, calendar: Calendar) -> String {
        let originalURL = URL(fileURLWithPath: original)
        let ext = originalURL.pathExtension
        let originalStem = originalURL.deletingPathExtension().lastPathComponent
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: destination.date)
        let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let time = String(format: "%02d.%02d.%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let camera = destination.camera == "unknown" ? nil : destination.camera

        let parts: [String?]
        switch names {
        case .original: return original
        case .dateTimeCamera: parts = [day, time, camera]
        case .dateTime: parts = [day, time]
        case .dateCameraOriginal:
            // Already named this way by an earlier run: don't prefix it again.
            let prefix = [day, camera].compactMap { $0 }.joined(separator: " ") + " "
            if originalStem.hasPrefix(prefix) { return original }
            parts = [day, camera, originalStem]
        }
        let stem = parts.compactMap { $0 }.joined(separator: " ")
        let name = ext.isEmpty ? stem : "\(stem).\(ext)"
        // exFAT and APFS cap a name at 255 UTF-16 units / bytes; a move to a
        // longer one fails and stops the run, so keep the original instead.
        // 250 leaves room for a `_12` collision suffix.
        return name.utf8.count > 250 ? original : name
    }

    /// A companion's name after its primary was renamed from `oldStem` to
    /// `newStem`: `IMG_1.MOV` -> `<new>.MOV`, `._IMG_1.HEIC` -> `._<new>.HEIC`,
    /// `IMG_1.HEIC.xmp` -> `<new>.HEIC.xmp`. FileGrouper only groups names
    /// that start with the primary's stem, so the fallback (keep the name)
    /// is defensive only.
    static func companionName(_ name: String, oldStem: String, newStem: String) -> String {
        let prefix = name.hasPrefix("._") ? "._" : ""
        let rest = name.dropFirst(prefix.count)
        guard rest.hasPrefix(oldStem) else { return name }
        return prefix + newStem + rest.dropFirst(oldStem.count)
    }
}
