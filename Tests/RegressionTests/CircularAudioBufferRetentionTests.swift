import Dispatch
import XCTest
@testable import Ripcord

final class CircularAudioBufferRetentionTests: XCTestCase {
    func testBestEffortSnapshotFillsAndIdentifiesMissingFrames() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 8)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 8))
        write(0..<2, to: buffer, at: 100)
        write(4..<6, to: buffer, at: 104)
        let snapshot = try buffer.recordingSnapshot(range: CaptureFrameRange(100, 107), fillMissing: true).get()
        XCTAssertEqual(snapshot.samples, pcm(0..<2) + [0, 0, 0, 0] + pcm(4..<6) + [0, 0])
        XCTAssertEqual(snapshot.missing, [CaptureFrameRange(102, 104), CaptureFrameRange(106, 107)])
    }

    func testStopBoundaryExcludesLaterFramesFromRetentionBudget() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<4, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 2))
        XCTAssertTrue(buffer.advanceRecordingRetention(to: 104))
        XCTAssertTrue(buffer.freezeRecordingRetention(through: 106))
        write(4..<12, to: buffer, at: 104)
        try assertSnapshot(buffer, requested: CaptureFrameRange(104, 106),
                           range: CaptureFrameRange(104, 106), samples: pcm(4..<6))
        XCTAssertTrue(buffer.advanceRecordingRetention(to: 106))
        write(12..<13, to: buffer, at: 1_000)
        XCTAssertNil(buffer.endRecordingRetention())
    }

    func testLateChunkFillsUncapturedGapBeforeItIsRead() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 8)
        write(0..<2, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 8))
        write(4..<6, to: buffer, at: 104)
        assertFailure(buffer, .unavailableFrame(102), range: CaptureFrameRange(100, 106))
        write(2..<4, to: buffer, at: 102)
        try assertSnapshot(buffer, requested: CaptureFrameRange(100, 106),
                           range: CaptureFrameRange(100, 106), samples: pcm(0..<6))
        XCTAssertNil(buffer.endRecordingRetention())
    }

    func testOutOfOrderFirstChunksPreserveEarlierFrames() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 8)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 8))
        write(2..<4, to: buffer, at: 102)
        write(0..<2, to: buffer, at: 100)
        try assertSnapshot(buffer, requested: CaptureFrameRange(100, 104),
                           range: CaptureFrameRange(100, 104), samples: pcm(0..<4))
    }

    func testFrozenCoverageRejectsMissingFramesAndDoesNotChangeLater() {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 8)
        write(0..<2, to: buffer, at: 100)
        write(4..<6, to: buffer, at: 104)
        let frozen = buffer.snapshotWithCoverage()
        XCTAssertEqual(frozen.coverage?.covers(CaptureFrameRange(100, 106)), false)
        write(2..<4, to: buffer, at: 102)
        XCTAssertEqual(frozen.coverage?.covers(CaptureFrameRange(100, 106)), false)
        XCTAssertEqual(buffer.snapshotWithCoverage().coverage?.covers(CaptureFrameRange(100, 106)), true)
    }

    func testForwardSourceRestartKeepsOldAndNewIntervalsSeparate() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<4, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 4))
        buffer.allowRecordingForwardRestart()
        write(4..<6, to: buffer, at: 120)
        try assertSnapshot(buffer, requested: CaptureFrameRange(100, 104),
                           range: CaptureFrameRange(100, 104), samples: pcm(0..<4))
        try assertSnapshot(buffer, requested: CaptureFrameRange(120, 122),
                           range: CaptureFrameRange(120, 122), samples: pcm(4..<6))
        assertFailure(buffer, .unavailableFrame(104), range: CaptureFrameRange(104, 108))
        XCTAssertNil(buffer.endRecordingRetention())
    }

    func testHoldPreservesInitialHistoryAcrossRollingAndRetentionWraps() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<4, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 101, extraFrames: 4))

        write(4..<7, to: buffer, at: 104)
        try assertSnapshot(buffer, requested: CaptureFrameRange(100, 107),
                           range: CaptureFrameRange(101, 107), samples: pcm(1..<7))
        XCTAssertEqual(buffer.visibleRange, CaptureFrameRange(103, 107))
        XCTAssertEqual(buffer.snapshot(range: CaptureFrameRange(100, 106)).samples, pcm(3..<6))

        XCTAssertTrue(buffer.advanceRecordingRetention(to: 103))
        write(7..<10, to: buffer, at: 107)
        XCTAssertTrue(buffer.advanceRecordingRetention(to: 105))
        XCTAssertFalse(buffer.advanceRecordingRetention(to: 104))
        write(10..<13, to: buffer, at: 110)
        try assertSnapshot(buffer, requested: CaptureFrameRange(103, 113),
                           range: CaptureFrameRange(105, 113), samples: pcm(5..<13))
        XCTAssertNil(buffer.endRecordingRetention())
        assertFailure(buffer, .inactive)
        XCTAssertEqual(buffer.visibleRange, CaptureFrameRange(109, 113))
        XCTAssertEqual(buffer.snapshot().samples, pcm(9..<13))
    }

    func testLeadingSourceKeepsPCMWhileCommonWriterCursorWaits() throws {
        let leading = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        let lagging = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        for buffer in [leading, lagging] {
            XCTAssertTrue(buffer.beginRecordingRetention(from: 1_000, extraFrames: 4))
        }
        write(0..<8, to: leading, at: 1_000)
        write(20..<22, to: lagging, at: 1_000)
        XCTAssertEqual(leading.visibleRange, CaptureFrameRange(1_004, 1_008))
        let first = CaptureFrameRange(1_000, 1_002)
        try assertSnapshot(leading, requested: first, range: first, samples: pcm(0..<2))
        try assertSnapshot(lagging, requested: first, range: first, samples: pcm(20..<22))

        for buffer in [leading, lagging] {
            XCTAssertTrue(buffer.advanceRecordingRetention(to: first.end))
        }
        write(8..<10, to: leading, at: 1_008)
        write(22..<26, to: lagging, at: 1_002)
        let second = CaptureFrameRange(1_002, 1_006)
        try assertSnapshot(leading, requested: second, range: second, samples: pcm(2..<6))
        try assertSnapshot(lagging, requested: second, range: second, samples: pcm(22..<26))
    }

    func testAlreadyEvictedPCMAndBudgetExhaustionAreSticky() {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<6, to: buffer, at: 100)
        XCTAssertFalse(buffer.beginRecordingRetention(from: 100, extraFrames: -1))
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 2))
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 101))
        XCTAssertEqual(buffer.endRecordingRetention(), .overrun(unavailableCapturedFrame: 101))

        XCTAssertTrue(buffer.beginRecordingRetention(from: 102, extraFrames: 2))
        XCTAssertFalse(buffer.beginRecordingRetention(from: 106, extraFrames: 10))
        write(6..<8, to: buffer, at: 106)
        XCTAssertNil(buffer.recordingRetentionError)
        write(8..<10, to: buffer, at: 108)
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 104))
        XCTAssertEqual(buffer.snapshot().samples, pcm(6..<10))
        XCTAssertTrue(buffer.advanceRecordingRetention(to: 110))
        write(10..<11, to: buffer, at: 1_000)
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 104))
        XCTAssertEqual(buffer.endRecordingRetention(), .overrun(unavailableCapturedFrame: 104))
        XCTAssertTrue(buffer.beginRecordingRetention(from: 1_000, extraFrames: 0))
        XCTAssertNil(buffer.recordingRetentionError)
        XCTAssertNil(buffer.endRecordingRetention())
        XCTAssertFalse(buffer.advanceRecordingRetention(to: 1_000))
    }

    func testEvictedGapSilenceConsumesNoBudget() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<1, to: buffer, at: 10)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 11, extraFrames: 0))
        [Float(0), 0].withUnsafeBufferPointer { buffer.write($0, startFrame: 14) }
        write(5..<8, to: buffer, at: 15)
        XCTAssertEqual(buffer.visibleRange, CaptureFrameRange(14, 18))
        let gap = CaptureFrameRange(11, 14)
        assertFailure(buffer, .unavailableFrame(11), range: gap)
        let crossing = CaptureFrameRange(12, 16)
        assertFailure(buffer, .unavailableFrame(12), range: crossing)

        assertFailure(buffer, .snapshotTooLarge(maxFrames: 4), range: CaptureFrameRange(11, 18))
        XCTAssertNil(buffer.recordingRetentionError)
        XCTAssertNil(buffer.endRecordingRetention())
        XCTAssertTrue(buffer.beginRecordingRetention(from: 11, extraFrames: 0))
        assertFailure(buffer, .unavailableFrame(11), range: gap)

        write(8..<9, to: buffer, at: 18)
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 14))
    }

    func testOversizedOverlappingWritePreservesTrimmedInputAndEvictedPayload() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<3, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 5))
        write(10..<18, to: buffer, at: 101)
        try assertSnapshot(buffer, requested: CaptureFrameRange(100, 109),
                           range: CaptureFrameRange(100, 109), samples: pcm(0..<3) + pcm(12..<18))
        XCTAssertEqual(buffer.snapshot().samples, pcm(14..<18))
        write(18..<19, to: buffer, at: 109)
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 105))
    }

    func testAbsentSourceAndFutureCursorClipWithoutOverrun() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        let requested = CaptureFrameRange(100, 107)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 1))
        try assertSnapshot(buffer, requested: requested, range: CaptureFrameRange(100, 100), samples: [])
        buffer.resize(durationSeconds: 1, sampleRate: 4)
        write(4..<6, to: buffer, at: 104)
        try assertSnapshot(buffer, requested: requested, range: CaptureFrameRange(104, 106), samples: pcm(4..<6))
        XCTAssertTrue(buffer.advanceRecordingRetention(to: 110))
        write(6..<11, to: buffer, at: 106)
        try assertSnapshot(buffer, requested: requested, range: CaptureFrameRange(110, 110), samples: [])
        try assertSnapshot(buffer, requested: CaptureFrameRange(108, 112),
                           range: CaptureFrameRange(110, 111), samples: pcm(10..<11))
    }

    func testClockRebaseDrainAndResizeInvalidateHold() {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<4, to: buffer, at: 100, endHostTime: 123)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 100, extraFrames: 4))
        write(4..<5, to: buffer, at: 98)
        assertFailure(buffer, .discontinuity)
        XCTAssertEqual(buffer.snapshot().samples, pcm(4..<5))
        XCTAssertNil(buffer.readWithEndHostTime(lastNFrames: 1).endHostTime)
        XCTAssertEqual(buffer.endRecordingRetention(), .discontinuity)

        XCTAssertTrue(buffer.beginRecordingRetention(from: 98, extraFrames: 4))
        XCTAssertEqual(buffer.drain(), pcm(4..<5))
        XCTAssertNil(buffer.visibleRange)
        assertFailure(buffer, .discontinuity)
        buffer.endRecordingRetention()

        write(5..<7, to: buffer, at: 3_000)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 3_000, extraFrames: 4))
        buffer.resize(durationSeconds: 1, sampleRate: 2)
        assertFailure(buffer, .discontinuity)
        XCTAssertNil(buffer.visibleRange)
        XCTAssertEqual(buffer.endRecordingRetention(), .discontinuity)
    }

    func testTimestampArithmeticAtCaptureFrameLimits() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        write(0..<3, to: buffer, at: .min)
        XCTAssertTrue(buffer.beginRecordingRetention(from: .min, extraFrames: 2))
        write(3..<6, to: buffer, at: CaptureFrame.min + 3)
        let range = CaptureFrameRange(.min, CaptureFrame.min + 6)
        try assertSnapshot(buffer, requested: range, range: range, samples: pcm(0..<6))
        XCTAssertEqual(buffer.snapshotLast(Int.max).samples, pcm(2..<6))

        write(6..<8, to: buffer, at: CaptureFrame.max - 2)
        assertFailure(buffer, .discontinuity)
        XCTAssertEqual(buffer.visibleRange, CaptureFrameRange(CaptureFrame.max - 2, .max))
        XCTAssertEqual(buffer.endRecordingRetention(), .discontinuity)
        XCTAssertTrue(buffer.beginRecordingRetention(from: CaptureFrame.max - 2, extraFrames: 2))
        write(8..<9, to: buffer, at: .max)
        assertFailure(buffer, .discontinuity)
        XCTAssertEqual(buffer.snapshot().samples, pcm(6..<8))
    }

    func testCaptureProvenanceAcrossWordBoundariesAndRingWrap() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 67)
        write(0..<62, to: buffer, at: 100)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 161, extraFrames: 8))
        write(67..<74, to: buffer, at: 167)
        write(74..<135, to: buffer, at: 174)
        let held = CaptureFrameRange(161, 235)
        assertFailure(buffer, .unavailableFrame(161), range: held)
        write(135..<142, to: buffer, at: 235)
        assertFailure(buffer, .overrun(unavailableCapturedFrame: 174))
    }

    func testSnapshotsStayConsistentWithConcurrentWrites() throws {
        let buffer = CircularAudioBuffer(durationSeconds: 1, sampleRate: 4)
        let requested = CaptureFrameRange(10, 14)
        let initial = pcm(0..<4)
        let newFrames = (4..<104).map { pcm($0..<($0 + 1)) }
        write(0..<4, to: buffer, at: 10)
        XCTAssertTrue(buffer.beginRecordingRetention(from: 10, extraFrames: newFrames.count))

        DispatchQueue.concurrentPerform(iterations: 2) { task in
            if task == 0 {
                for (offset, frame) in newFrames.enumerated() {
                    frame.withUnsafeBufferPointer { buffer.write($0, startFrame: 14 + CaptureFrame(offset)) }
                }
            } else {
                for _ in newFrames {
                    let snapshot = try? buffer.recordingSnapshot(range: requested).get()
                    XCTAssertEqual(snapshot?.range, requested)
                    XCTAssertEqual(snapshot?.samples, initial)
                }
            }
        }
        try assertSnapshot(buffer, requested: requested, range: requested, samples: initial)
        XCTAssertNil(buffer.endRecordingRetention())
    }

    private func pcm(_ ids: Range<Int>) -> [Float] {
        ids.flatMap { [Float($0 + 1), -Float($0 + 1)] }
    }

    private func write(_ ids: Range<Int>, to buffer: CircularAudioBuffer, at frame: CaptureFrame,
                       endHostTime: UInt64? = nil) {
        pcm(ids).withUnsafeBufferPointer { buffer.write($0, startFrame: frame, endHostTime: endHostTime) }
    }

    private func assertSnapshot(_ buffer: CircularAudioBuffer, requested: CaptureFrameRange,
                                range: CaptureFrameRange, samples: [Float],
                                file: StaticString = #filePath, line: UInt = #line) throws {
        let snapshot = try buffer.recordingSnapshot(range: requested).get()
        XCTAssertEqual(snapshot.range, range, file: file, line: line)
        XCTAssertEqual(snapshot.samples, samples, file: file, line: line)
    }

    private func assertFailure(_ buffer: CircularAudioBuffer, _ error: RecordingRetentionError,
                               range: CaptureFrameRange = CaptureFrameRange(0, 1),
                               file: StaticString = #filePath, line: UInt = #line) {
        switch buffer.recordingSnapshot(range: range) {
        case .success: XCTFail("Expected \(error)", file: file, line: line)
        case .failure(let actual): XCTAssertEqual(actual, error, file: file, line: line)
        }
    }
}
