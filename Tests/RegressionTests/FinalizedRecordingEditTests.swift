import Foundation
import XCTest
@testable import Ripcord

final class FinalizedRecordingEditTests: XCTestCase {
    func testDisabledMicDoesNotLeakRetainedMarker() throws {
        var sources = CaptureSourceTimeline(initial: .init(system: true, mic: true))
        sources.record(.init(system: true, mic: false), at: 4)
        sources.record(.init(system: true, mic: true), at: 7)
        var micLosses = CaptureLossLedger()
        micLosses.record(CaptureFrameRange(4, 7))
        let capture = frozenCapture(sources: sources, micLosses: micLosses)

        let audio = try capture.extensionAudio(
            in: CaptureFrameRange(3, 8), split: true, recordedMicAdvanceFrames: 0,
            currentMicAdvanceFrames: 0
        )

        XCTAssertEqual(audio.samples, [0.25, 0.75, 0.25, 0, 0.25, 0, 0.25, 0, 0.25, 0.75])
    }

    func testLossChecksSelectedSystemFramesAndShiftedMicFrames() throws {
        let sources = CaptureSourceTimeline(initial: .init(system: true, mic: true))
        var systemLosses = CaptureLossLedger()
        systemLosses.record(CaptureFrameRange(0, 4))
        var micLosses = CaptureLossLedger()
        micLosses.record(CaptureFrameRange(8, 9))
        let capture = frozenCapture(sources: sources, systemLosses: systemLosses, micLosses: micLosses)

        XCTAssertEqual(try capture.extensionAudio(
            in: CaptureFrameRange(4, 6), split: true, recordedMicAdvanceFrames: 2,
            currentMicAdvanceFrames: 2
        ).samples.count, 4)
        assertExtensionError(.captureLoss, in: CaptureFrameRange(3, 6), capture: capture, advance: 2)
        assertExtensionError(.captureLoss, in: CaptureFrameRange(4, 7), capture: capture, advance: 2)
    }

    func testMicAlignmentMayCrossFinalizedBoundaryAndMustRemainInBuffer() throws {
        let sources = CaptureSourceTimeline(initial: .init(system: true, mic: true))
        let capture = FinalizedEditCapture(
            system: AudioBufferSnapshot(range: CaptureFrameRange(0, 10), samples: Array(repeating: 0.25, count: 20)),
            mic: AudioBufferSnapshot(range: CaptureFrameRange(6, 10), samples: Array(repeating: 0.75, count: 8)),
            sources: sources, systemLosses: .init(), micLosses: .init()
        )

        let prefix = try capture.extensionAudio(
            in: CaptureFrameRange(4, 6), split: true, recordedMicAdvanceFrames: 2,
            currentMicAdvanceFrames: 2
        )
        XCTAssertTrue(prefix.usesMicAlignment)
        XCTAssertEqual(prefix.samples, [0.25, 0.75, 0.25, 0.75])
        assertExtensionError(.samplesUnavailable, in: CaptureFrameRange(7, 9), capture: capture, advance: 2)
    }

    func testOffsetChangeAndRevertRetainsUnknownAlignment() throws {
        var alignment = FinalizedMicAlignment(constantAdvanceFrames: 2)
        alignment.record(advanceFrames: 2)
        XCTAssertEqual(alignment.constantAdvanceFrames, 2)
        alignment.record(advanceFrames: 4)
        alignment.record(advanceFrames: 2)
        XCTAssertNil(alignment.constantAdvanceFrames)

        let sources = CaptureSourceTimeline(initial: .init(system: true, mic: true))
        let capture = frozenCapture(sources: sources)
        XCTAssertThrowsError(try capture.extensionAudio(
            in: CaptureFrameRange(4, 6), split: true, recordedMicAdvanceFrames: alignment.constantAdvanceFrames,
            currentMicAdvanceFrames: 2
        )) { error in
            XCTAssertEqual(error as? FinalizedEditCapture.ExtensionError, .micAlignmentChanged)
        }
        XCTAssertThrowsError(try capture.extensionAudio(
            in: CaptureFrameRange(4, 6), split: true, recordedMicAdvanceFrames: 2,
            currentMicAdvanceFrames: 4
        )) { error in
            XCTAssertEqual(error as? FinalizedEditCapture.ExtensionError, .micAlignmentChanged)
        }
        XCTAssertTrue(try capture.extensionAudio(
            in: nil, split: true, recordedMicAdvanceFrames: alignment.constantAdvanceFrames,
            currentMicAdvanceFrames: 2
        ).samples.isEmpty)
    }

    func testRejectsUnavailableSourceHistoryAndUnknownLoss() {
        var sources = CaptureSourceTimeline(initial: .init(system: true, mic: true), capacity: 1)
        sources.record(.init(system: true, mic: false), at: 4)
        var systemLosses = CaptureLossLedger()
        systemLosses.record(nil)
        let capture = frozenCapture(sources: sources, systemLosses: systemLosses)

        assertExtensionError(.sourceHistoryUnavailable, in: CaptureFrameRange(3, 6), capture: capture)
        assertExtensionError(.captureLoss, in: CaptureFrameRange(4, 6), capture: capture)
    }

    func testLossInEitherExtensionLeavesOriginalUntouched() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.wav")
        let staging = directory.appendingPathComponent("staged.wav")
        let original = Data("original recording".utf8)
        try original.write(to: target)
        let descriptor = FinalizedRecordingDescriptor(
            recording: RecordingInfo(url: target, duration: 0.1, fileSize: UInt64(original.count)),
            spans: [SourceOutputSpan(source: CaptureFrameRange(4, 8), outputStart: 0)],
            split: true, format: .wav, quality: .medium, micAdvanceFrames: 0,
            fingerprint: try fingerprint(at: target)
        )
        let plan = FinalizedBoundaryEditPlan(selection: CaptureFrameRange(2, 10), descriptor: descriptor)
        let sources = CaptureSourceTimeline(initial: .init(system: true, mic: false))

        for lost in [CaptureFrameRange(2, 3), CaptureFrameRange(9, 10)] {
            var systemLosses = CaptureLossLedger()
            systemLosses.record(lost)
            XCTAssertThrowsError(try RecordingManager.renderLatestRecordingEdit(
                plan: plan, descriptor: descriptor, capture: frozenCapture(sources: sources, systemLosses: systemLosses),
                currentMicAdvanceFrames: 0, to: staging
            )) { error in
                XCTAssertEqual(error as? FinalizedEditCapture.ExtensionError, .captureLoss)
            }
            XCTAssertEqual(try Data(contentsOf: target), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        }
    }

    func testReplacementRechecksFingerprintAndConsumesStageOnlyOnSuccess() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.wav")
        let staging = directory.appendingPathComponent("staged.wav")
        let original = Data("original recording".utf8)
        let intervening = Data("recording changed in another process".utf8)
        let rendered = Data("staged audio".utf8)
        try original.write(to: target)
        let expected = try fingerprint(at: target)

        XCTAssertThrowsError(try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: expected))
        XCTAssertEqual(try Data(contentsOf: target), original)

        try rendered.write(to: staging)
        try intervening.write(to: target)

        XCTAssertThrowsError(try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: expected))
        XCTAssertEqual(try Data(contentsOf: target), intervening)
        XCTAssertEqual(try Data(contentsOf: staging), rendered)

        try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: fingerprint(at: target))
        XCTAssertEqual(try Data(contentsOf: target), rendered)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testReplacementPreservesFileSwappedInAfterFingerprintCheck() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.wav")
        let staging = directory.appendingPathComponent("staged.wav")
        let replacement = directory.appendingPathComponent("replacement.wav")
        try Data("original".utf8).write(to: target)
        try Data("edited".utf8).write(to: staging)
        try Data("other app".utf8).write(to: replacement)
        let expected = try fingerprint(at: target)
        XCTAssertThrowsError(try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: expected) {
            XCTAssertEqual(rename(replacement.path, target.path), 0)
        }) { error in
            guard let conflict = error as? RecordingManager.EditReplacementConflict else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(conflict.originalRestored)
            XCTAssertEqual(try? Data(contentsOf: conflict.preservedURL), Data("edited".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("other app".utf8))
    }

    func testReplacementPreservesInPlaceChangesWithRestoredModificationTime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.wav")
        let staging = directory.appendingPathComponent("staged.wav")
        try Data("original".utf8).write(to: target)
        try Data("edited".utf8).write(to: staging)
        let expected = try fingerprint(at: target)
        XCTAssertThrowsError(try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: expected) {
            do {
                try Data("altered!".utf8).write(to: target)
                try FileManager.default.setAttributes([.modificationDate: expected.modificationDate], ofItemAtPath: target.path)
            } catch { XCTFail("Could not create concurrent edit: \(error)") }
        }) { error in
            XCTAssertTrue(error is RecordingManager.EditReplacementConflict)
        }
        XCTAssertEqual(try Data(contentsOf: target), Data("altered!".utf8))
    }

    @MainActor
    func testOffActorRenderPreservesOriginalUntilCommit() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("original.wav")
        let staging = directory.appendingPathComponent("staged.wav")
        let writer = AudioFileWriter(url: target, format: .wav, quality: .medium)
        try writer.open()
        try writer.append(samples: Array(repeating: 0.125, count: 4_800 * 2))
        let recording = try writer.finalize()
        let creationDate = Date(timeIntervalSince1970: 1_600_000_000)
        let originalAttributes: [FileAttributeKey: Any] = [
            .creationDate: creationDate, .modificationDate: creationDate, .posixPermissions: 0o640,
        ]
        try FileManager.default.setAttributes(originalAttributes, ofItemAtPath: target.path)
        let original = try Data(contentsOf: target)
        let descriptor = FinalizedRecordingDescriptor(
            recording: recording, spans: [SourceOutputSpan(source: CaptureFrameRange(0, 4_800), outputStart: 0)],
            split: true, format: .wav, quality: .medium, micAdvanceFrames: nil, fingerprint: try fingerprint(at: target)
        )
        let plan = FinalizedBoundaryEditPlan(selection: CaptureFrameRange(0, 7_200), descriptor: descriptor)
        let sources = CaptureSourceTimeline(initial: .init(system: true, mic: false))
        let capture = frozenCapture(sources: sources, frames: 7_200)

        let (rendered, usesMicAlignment) = try await Task.detached {
            try RecordingManager.renderLatestRecordingEdit(
                plan: plan, descriptor: descriptor, capture: capture, currentMicAdvanceFrames: 0, to: staging
            )
        }.value
        XCTAssertEqual(rendered.duration, 0.15, accuracy: 0.001)
        XCTAssertFalse(usesMicAlignment)
        XCTAssertEqual(try Data(contentsOf: target), original)

        let attributes = try FileManager.default.attributesOfItem(atPath: staging.path)
        XCTAssertEqual(attributes[.creationDate] as? Date, creationDate)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o640)
        XCTAssertGreaterThan(try XCTUnwrap(attributes[.modificationDate] as? Date), creationDate)
        try RecordingManager.replaceEditedRecording(at: target, with: staging, expected: descriptor.fingerprint)
        XCTAssertEqual((try Data(contentsOf: target)).count, Int(rendered.fileSize))
    }

    private func frozenCapture(
        sources: CaptureSourceTimeline, systemLosses: CaptureLossLedger = .init(),
        micLosses: CaptureLossLedger = .init(), frames: Int = 12
    ) -> FinalizedEditCapture {
        let range = CaptureFrameRange(0, CaptureFrame(frames))
        return FinalizedEditCapture(
            system: AudioBufferSnapshot(range: range, samples: Array(repeating: 0.25, count: frames * 2)),
            mic: AudioBufferSnapshot(range: range, samples: Array(repeating: 0.75, count: frames * 2)),
            sources: sources, systemLosses: systemLosses, micLosses: micLosses
        )
    }

    private func assertExtensionError(
        _ expected: FinalizedEditCapture.ExtensionError, in range: CaptureFrameRange,
        capture: FinalizedEditCapture, advance: Int = 0, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try capture.extensionAudio(
            in: range, split: true, recordedMicAdvanceFrames: advance, currentMicAdvanceFrames: advance
        ), file: file, line: line) { error in
            XCTAssertEqual(error as? FinalizedEditCapture.ExtensionError, expected, file: file, line: line)
        }
    }

    private func fingerprint(at url: URL) throws -> FinalizedRecordingDescriptor.Fingerprint {
        try XCTUnwrap(RecordingManager.fingerprint(for: url))
    }
}
