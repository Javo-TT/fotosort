import Foundation

/// Maps raw EXIF `Make` / `Model` strings onto the folder token used in the
/// destination path. Raw tags are inconsistent ("NIKON CORPORATION",
/// "Panasonic"), so everything goes through this table.
public enum CameraNormalizer {

    /// `modelContains` nil means the make alone decides.
    private static let table: [(make: String, modelContains: String?, folder: String)] = [
        ("apple", "iphone", "iphone"),
        ("apple", "ipad", "ipad"),
        ("panasonic", nil, "lumix"),
        ("nikon", nil, "nikon"),
        ("sony", nil, "sony"),
        ("canon", nil, "canon"),
        ("dji", nil, "dji"),
        ("gopro", nil, "gopro"),
        ("google", nil, "pixel"),
        ("samsung", nil, "samsung"),
        ("xiaomi", nil, "xiaomi"),
    ]

    public static func normalize(make: String?, model: String?) -> String {
        let trimmed = (make ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "unknown" }

        let lowerMake = trimmed.lowercased()
        let lowerModel = (model ?? "").lowercased()

        for entry in table where lowerMake.hasPrefix(entry.make) {
            guard let needle = entry.modelContains else { return entry.folder }
            if lowerModel.contains(needle) { return entry.folder }
        }
        return slugify(trimmed)
    }

    /// Lowercase, collapse runs of non-alphanumerics to a single dash, trim dashes.
    public static func slugify(_ input: String) -> String {
        var out = ""
        var pendingDash = false
        for character in input.lowercased() {
            if character.isLetter || character.isNumber {
                if pendingDash && !out.isEmpty { out.append("-") }
                pendingDash = false
                out.append(character)
            } else {
                pendingDash = true
            }
        }
        return out.isEmpty ? "unknown" : out
    }
}
