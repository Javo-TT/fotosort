import Testing
@testable import FotosortCore

@Test(arguments: [
    ("Apple", "iPhone 15 Pro", "iphone"),
    ("Apple", "iPhone 6s", "iphone"),
    ("Apple", "iPad Air", "ipad"),
    ("Panasonic", "DMC-GX80", "lumix"),
    ("NIKON CORPORATION", "NIKON D750", "nikon"),
    ("SONY", "ILCE-7M3", "sony"),
    ("Canon", "Canon EOS 5D", "canon"),
    ("DJI", "FC3170", "dji"),
    ("GoPro", "HERO8", "gopro"),
    ("Google", "Pixel 7", "pixel"),
    ("samsung", "SM-G991B", "samsung"),
    ("Xiaomi", "Redmi Note 8", "xiaomi"),
])
func normalizesKnownMakes(make: String, model: String, expected: String) {
    #expect(CameraNormalizer.normalize(make: make, model: model) == expected)
}

@Test func unknownMakeIsSlugified() {
    #expect(CameraNormalizer.normalize(make: "Hasselblad X1D", model: nil) == "hasselblad-x1d")
    #expect(CameraNormalizer.normalize(make: "OLYMPUS  IMAGING  CORP.", model: nil) == "olympus-imaging-corp")
}

@Test func appleWithoutRecognizedModelFallsBackToSlug() {
    #expect(CameraNormalizer.normalize(make: "Apple", model: nil) == "apple")
    #expect(CameraNormalizer.normalize(make: "Apple", model: "Macintosh") == "apple")
}

@Test func absentOrEmptyMakeIsUnknown() {
    #expect(CameraNormalizer.normalize(make: nil, model: "iPhone 15") == "unknown")
    #expect(CameraNormalizer.normalize(make: "", model: nil) == "unknown")
    #expect(CameraNormalizer.normalize(make: "   ", model: nil) == "unknown")
}

@Test func matchingIsCaseInsensitiveAndTrimmed() {
    #expect(CameraNormalizer.normalize(make: "  panasonic  ", model: nil) == "lumix")
    #expect(CameraNormalizer.normalize(make: "PANASONIC", model: nil) == "lumix")
}

@Test func slugifyProducesNoLeadingTrailingOrDoubleDashes() {
    #expect(CameraNormalizer.slugify("  --Weird__Make!!  ") == "weird-make")
}
