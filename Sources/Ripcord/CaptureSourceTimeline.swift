import Foundation

struct CaptureSourceAvailability: Equatable, Sendable {
    var system: Bool
    var mic: Bool
}

struct CaptureSourceSegment: Equatable, Sendable {
    let range: CaptureFrameRange
    let availability: CaptureSourceAvailability
}

/// A bounded history used to distinguish captured samples from stale data left
/// in a disabled source's rolling buffer.
struct CaptureSourceTimeline: Sendable {
    private struct Event: Sendable {
        let frame: CaptureFrame
        var availability: CaptureSourceAvailability
    }

    private var events: [Event]
    private let capacity: Int

    init(initial: CaptureSourceAvailability, capacity: Int = 4096) {
        self.capacity = max(1, capacity)
        self.events = [Event(frame: .min, availability: initial)]
    }

    mutating func record(_ availability: CaptureSourceAvailability, at frame: CaptureFrame) {
        guard events.last?.availability != availability else { return }
        let at = max(events.last?.frame ?? frame, frame)
        if events.last?.frame == at {
            events[events.count - 1].availability = availability
        } else {
            events.append(Event(frame: at, availability: availability))
        }
        if events.count > capacity { events.removeFirst(events.count - capacity) }
    }

    /// Returns nil when history was exhausted before the requested frame.
    func segments(in range: CaptureFrameRange) -> [CaptureSourceSegment]? {
        guard !range.isEmpty else { return [] }
        guard let initial = events.lastIndex(where: { $0.frame <= range.start }) else { return nil }
        var result: [CaptureSourceSegment] = []
        var start = range.start
        var availability = events[initial].availability
        for event in events.dropFirst(initial + 1) {
            guard event.frame < range.end else { break }
            if event.frame > start {
                result.append(CaptureSourceSegment(range: CaptureFrameRange(start, event.frame), availability: availability))
            }
            start = event.frame
            availability = event.availability
        }
        if start < range.end {
            result.append(CaptureSourceSegment(range: CaptureFrameRange(start, range.end), availability: availability))
        }
        return result
    }
}
