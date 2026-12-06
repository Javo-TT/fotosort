import Testing
import Foundation
@testable import FotosortCore

@Test func monthNamesAreLowercaseEnglishAndTwelveLong() {
    #expect(MonthNames.english.count == 12)
    #expect(MonthNames.english[0] == "january")
    #expect(MonthNames.english[8] == "september")
    #expect(MonthNames.english[11] == "december")
}

@Test func destinationBuildsRelativePath() {
    let d = Destination(year: 2025, month: 9, camera: "iphone", dateSource: .exif)
    #expect(d.relativePath == "2025/september/iphone")
}

private func utcCalendar() -> Calendar {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "UTC")!
    return c
}

private func date(_ iso: String) -> Date {
    let f = ISO8601DateFormatter()
    f.timeZone = TimeZone(identifier: "UTC")!
    return f.date(from: iso)!
}

@Test func exifDateWinsOverModificationTime() {
    let c = Classifier(calendar: utcCalendar())
    let meta = RawMetadata(date: date("2019-06-14T10:00:00Z"), dateSource: .exif,
                           make: "Apple", model: "iPhone X")
    let d = c.classify(meta, modificationDate: date("2024-01-02T00:00:00Z"))
    #expect(d.relativePath == "2019/june/iphone")
    #expect(d.dateSource == .exif)
}

@Test func missingDateFallsBackToModificationTime() {
    let c = Classifier(calendar: utcCalendar())
    let meta = RawMetadata(make: "Panasonic", model: "DMC-GX80")
    let d = c.classify(meta, modificationDate: date("2016-03-09T12:00:00Z"))
    #expect(d.relativePath == "2016/march/lumix")
    #expect(d.dateSource == .modificationTime)
}

@Test func missingMakeGivesUnknownButStillSorts() {
    let c = Classifier(calendar: utcCalendar())
    let d = c.classify(RawMetadata(date: date("2021-05-04T09:00:00Z"), dateSource: .exif),
                       modificationDate: date("2021-05-04T09:00:00Z"))
    #expect(d.relativePath == "2021/may/unknown")
}

@Test func quicktimeDateSourceIsPreserved() {
    let c = Classifier(calendar: utcCalendar())
    let meta = RawMetadata(date: date("2020-12-31T23:30:00Z"), dateSource: .quicktime,
                           make: "Apple", model: "iPhone 11")
    let d = c.classify(meta, modificationDate: date("2022-01-01T00:00:00Z"))
    #expect(d.relativePath == "2020/december/iphone")
    #expect(d.dateSource == .quicktime)
}

@Test func januaryAndDecemberBoundariesLandInTheRightYear() {
    let c = Classifier(calendar: utcCalendar())
    let jan = c.classify(RawMetadata(date: date("2023-01-01T00:00:00Z"), dateSource: .exif),
                         modificationDate: date("2023-01-01T00:00:00Z"))
    #expect(jan.relativePath == "2023/january/unknown")

    let dec = c.classify(RawMetadata(date: date("2023-12-31T23:59:59Z"), dateSource: .exif),
                         modificationDate: date("2023-12-31T23:59:59Z"))
    #expect(dec.relativePath == "2023/december/unknown")
}
