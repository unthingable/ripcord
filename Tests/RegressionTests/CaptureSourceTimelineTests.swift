import XCTest
@testable import Ripcord

final class CaptureSourceTimelineTests: XCTestCase {
    func testSegmentsExcludeDisabledSourcesWithoutUsingStaleHistory() {
        let off = CaptureSourceAvailability(system: true, mic: false)
        let on = CaptureSourceAvailability(system: true, mic: true)
        var timeline = CaptureSourceTimeline(initial: off)
        timeline.record(on, at: 100)
        timeline.record(off, at: 200)
        XCTAssertEqual(timeline.segments(in: CaptureFrameRange(50, 250)), [
            CaptureSourceSegment(range: CaptureFrameRange(50, 100), availability: off),
            CaptureSourceSegment(range: CaptureFrameRange(100, 200), availability: on),
            CaptureSourceSegment(range: CaptureFrameRange(200, 250), availability: off),
        ])
    }

    func testExhaustedHistoryIsReported() {
        let off = CaptureSourceAvailability(system: false, mic: false)
        let on = CaptureSourceAvailability(system: true, mic: false)
        var timeline = CaptureSourceTimeline(initial: off, capacity: 2)
        timeline.record(on, at: 100)
        timeline.record(off, at: 200)
        XCTAssertNil(timeline.segments(in: CaptureFrameRange(99, 150)))
        XCTAssertEqual(timeline.segments(in: CaptureFrameRange(100, 150))?.first?.availability, on)
    }
}
