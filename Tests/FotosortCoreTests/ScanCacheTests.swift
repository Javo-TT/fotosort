import Testing
import Foundation
@testable import FotosortCore

private let t = Date(timeIntervalSince1970: 1_600_000_000)

private func sf(_ path: String, size: Int64 = 100, date: Date = t) -> ScannedFile {
    ScannedFile(url: URL(fileURLWithPath: path), size: size, modificationDate: date, kind: .still)
}

@Test func storesAndRetrievesMetadata() throws {
    let tmp = try TempDir()
    let cache = ScanCache(url: tmp.url.appending(path: "cache.json"))
    let file = sf("/lib/a.jpg")
    cache.store(RawMetadata(make: "Apple"), for: file)
    #expect(cache.metadata(for: file)?.make == "Apple")
}

@Test func cacheMissWhenSizeChanges() throws {
    let tmp = try TempDir()
    let cache = ScanCache(url: tmp.url.appending(path: "cache.json"))
    cache.store(RawMetadata(make: "Apple"), for: sf("/lib/a.jpg", size: 100))
    #expect(cache.metadata(for: sf("/lib/a.jpg", size: 200)) == nil)
}

@Test func cacheMissWhenModificationDateChanges() throws {
    let tmp = try TempDir()
    let cache = ScanCache(url: tmp.url.appending(path: "cache.json"))
    cache.store(RawMetadata(make: "Apple"), for: sf("/lib/a.jpg", date: t))
    #expect(cache.metadata(for: sf("/lib/a.jpg", date: t.addingTimeInterval(60))) == nil)
}

@Test func survivesSaveAndLoadRoundTrip() throws {
    let tmp = try TempDir()
    let url = tmp.url.appending(path: "cache.json")
    let cache = ScanCache(url: url)
    cache.store(RawMetadata(make: "Panasonic", model: "DMC-GX80"), for: sf("/lib/a.jpg"))
    try cache.save()

    let reloaded = try ScanCache.load(url: url)
    #expect(reloaded.metadata(for: sf("/lib/a.jpg"))?.model == "DMC-GX80")
}

@Test func loadingMissingFileGivesEmptyCache() throws {
    let tmp = try TempDir()
    let cache = try ScanCache.load(url: tmp.url.appending(path: "absent.json"))
    #expect(cache.metadata(for: sf("/lib/a.jpg")) == nil)
}

@Test func entrySurvivesAMoveToAnotherFolder() throws {
    let tmp = try TempDir()
    let cache = ScanCache(url: tmp.url.appending(path: "cache.json"))
    cache.store(RawMetadata(make: "Apple"), for: sf("/lib/dump/a.jpg"))
    #expect(cache.metadata(for: sf("/lib/2025/september/iphone/a.jpg"))?.make == "Apple")
    #expect(cache.metadata(for: sf("/lib/dump/b.jpg")) == nil)
}
