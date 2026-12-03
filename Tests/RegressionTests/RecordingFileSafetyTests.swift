import Foundation
import XCTest
@testable import Ripcord

final class RecordingFileSafetyTests: XCTestCase {
    func testWriterDoesNotReplaceExistingRecording() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        for format in AudioOutputFormat.allCases {
            let url = directory.appendingPathComponent("existing.\(format.fileExtension)")
            let original = Data("existing recording".utf8)
            try original.write(to: url)
            let writer = AudioFileWriter(url: url, format: format, quality: .medium)
            XCTAssertThrowsError(try writer.open())
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testSameSecondGetsDistinctFilenameAndKeepsSuffixWhenRenamed() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stem = "2026-12-01_15-30-00"
        let first = availableRecordingURL(in: directory, stem: stem, fileExtension: "wav")
        try Data("first".utf8).write(to: first)
        let second = availableRecordingURL(in: directory, stem: stem, fileExtension: "wav")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(second.lastPathComponent, "2026-12-01_15-30-00-1.wav")
        XCTAssertEqual(RecordingManager.parseFilenameParts("2026-12-01_15-30-00-1_meeting").base,
                       "2026-12-01_15-30-00-1")
    }
}
