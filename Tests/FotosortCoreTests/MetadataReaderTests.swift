import Testing
import Foundation
import ImageIO
@testable import FotosortCore

private func fixture(_ name: String) -> URL {
    Bundle.module.url(forResource: "Fixtures/" + name, withExtension: nil)!
}

private func components(_ date: Date) -> DateComponents {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c.dateComponents([.year, .month, .day], from: date)
}

private let iphoneExpectedYear = 2024
private let iphoneExpectedMonth = 2
private let lumixExpectedYear = 2024

@Test func readsAppleMakeAndModelFromJpeg() {
    let meta = MetadataReader.read(url: fixture("sample-phone.jpg"), kind: .still)
    #expect(meta.make == "Apple")
    #expect(meta.model?.contains("iPhone") == true)
    #expect(meta.dateSource == .exif)
    let c = components(meta.date!)
    #expect(c.year == iphoneExpectedYear)
    #expect(c.month == iphoneExpectedMonth)
}

@Test func readsPanasonicMakeFromJpeg() {
    let meta = MetadataReader.read(url: fixture("sample-camera.jpg"), kind: .still)
    #expect(meta.make == "Panasonic")
    #expect(components(meta.date!).year == lumixExpectedYear)
}

@Test func strippedExifReturnsEmptyMetadataRatherThanThrowing() {
    let meta = MetadataReader.read(url: fixture("sample-no-exif.jpg"), kind: .still)
    #expect(meta.date == nil)
    #expect(meta.make == nil)
}

@Test func unreadableFileReturnsEmptyMetadataFlaggedUnreadable() {
    let meta = MetadataReader.read(url: URL(fileURLWithPath: "/nonexistent/x.jpg"), kind: .still)
    #expect(meta == RawMetadata(unreadable: true))
}

@Test func readsQuickTimeCreationDateFromVideo() {
    let meta = MetadataReader.read(url: fixture("sample-phone.mov"), kind: .video)
    #expect(meta.dateSource == .quicktime)
    #expect(components(meta.date!).year == 2023)
}

@Test func placeholderDatesAreRejected() {
    #expect(!MetadataReader.isPlausible(Date(timeIntervalSince1970: 0)))
    #expect(!MetadataReader.isPlausible(Date(timeIntervalSinceReferenceDate: -3_061_152_000))) // 1904-01-01
    #expect(!MetadataReader.isPlausible(Date().addingTimeInterval(86_400 * 30)))
    #expect(MetadataReader.isPlausible(Date(timeIntervalSince1970: 1_600_000_000)))
}

@Test func readsTheSoftwareTagAndRecognisesLightroomExports() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "export.jpg")
    let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, [
        kCGImagePropertyTIFFDictionary: [
            kCGImagePropertyTIFFMake: "Panasonic",
            kCGImagePropertyTIFFModel: "DC-S5",
            kCGImagePropertyTIFFSoftware: "Adobe Photoshop Lightroom Classic 15.0 (Macintosh)",
        ],
    ] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))

    let meta = MetadataReader.read(url: url, kind: .still)
    #expect(meta.make == "Panasonic")
    #expect(meta.software == "Adobe Photoshop Lightroom Classic 15.0 (Macintosh)")
    #expect(meta.isEdited)
}

@Test func cameraFirmwareAndPhoneVersionsAreNotEdits() {
    #expect(!RawMetadata(software: "Ver.2.8").isEdited)   // Lumix in-camera JPEG
    #expect(!RawMetadata(software: "18.1").isEdited)      // iPhone
    #expect(!RawMetadata().isEdited)
    #expect(RawMetadata(software: "Adobe Photoshop 26.0 (Macintosh)").isEdited)
}

@Test func aJpegWithoutAnImageHeaderIsFlaggedUnreadable() throws {
    let tmp = try TempDir()
    var bytes = [UInt8](repeating: 0, count: 4096)
    for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 7) }
    bytes[0] = 0xE5; bytes[1] = 0x81
    let url = tmp.url.appending(path: "CORRUPT_SAMPLE.JPG")
    try Data(bytes).write(to: url)
    #expect(MetadataReader.read(url: url, kind: .still).unreadable)
}

@Test func healthyPhotosAreNotFlaggedEvenWithoutExif() {
    for name in ["sample-phone.jpg", "sample-camera.jpg", "sample-no-exif.jpg"] {
        #expect(!MetadataReader.read(url: fixture(name), kind: .still).unreadable, "\(name)")
    }
}
