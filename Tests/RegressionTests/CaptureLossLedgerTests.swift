import XCTest
@testable import Ripcord

final class CaptureLossLedgerTests: XCTestCase {
    func testOnlyOverlappingHalfOpenRangesFail() {
        var ledger = CaptureLossLedger()
        ledger.record(CaptureFrameRange(100, 200))
        XCTAssertFalse(ledger.intersects(CaptureFrameRange(0, 100)))
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(199, 201)))
        XCTAssertFalse(ledger.intersects(CaptureFrameRange(200, 300)))
        XCTAssertEqual(ledger.earliestOverlap(in: CaptureFrameRange(150, 300)), 150)
        XCTAssertNil(ledger.earliestOverlap(in: CaptureFrameRange(200, 300)))
    }

    func testSaturationRemainsConservativeAndUnknownNeverDisappears() {
        var ledger = CaptureLossLedger(capacity: 2)
        ledger.record(CaptureFrameRange(10, 20))
        ledger.record(CaptureFrameRange(30, 40))
        ledger.record(CaptureFrameRange(50, 60))
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(25, 26)))
        ledger.record(nil)
        ledger.discardKnown(before: 100)
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(1000, 1001)))
    }

    func testAdjacentWriterBlocksDoNotBridgePausedInterval() {
        var ledger = CaptureLossLedger(capacity: 4)
        for frame in 0..<5000 {
            ledger.record(CaptureFrameRange(CaptureFrame(frame), CaptureFrame(frame + 1)))
        }
        ledger.record(CaptureFrameRange(6000, 7000))
        XCTAssertFalse(ledger.intersects(CaptureFrameRange(5000, 6000)))
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(4999, 5000)))
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(6000, 6001)))
    }

    func testUnlocatedDrainedLossExpiresOnlyAfterItsObservation() {
        var ledger = CaptureLossLedger()
        ledger.recordUnlocated(through: 100)
        XCTAssertTrue(ledger.intersects(CaptureFrameRange(100, 101)))
        XCTAssertFalse(ledger.intersects(CaptureFrameRange(101, 102)))
        ledger.discardKnown(before: 101)
        XCTAssertTrue(ledger.ranges.isEmpty)
        XCTAssertTrue(ledger.uncertainRanges.isEmpty)
    }

    func testUncertainRecordsRespectCapacityAndDeduplicateNil() {
        var ledger = CaptureLossLedger(capacity: 2)
        ledger.record(CaptureFrameRange(10, 20), isUncertain: true)
        ledger.record(CaptureFrameRange(30, 40), isUncertain: true)
        ledger.record(CaptureFrameRange(50, 60), isUncertain: true)
        XCTAssertEqual(ledger.uncertainRanges.count, 1)
        XCTAssertEqual(ledger.uncertainRanges.first ?? nil, CaptureFrameRange(10, 60))

        ledger.record(nil, isUncertain: true)
        ledger.record(nil, isUncertain: true)
        XCTAssertEqual(ledger.uncertainRanges.filter { $0 == nil }.count, 1)
    }
}
