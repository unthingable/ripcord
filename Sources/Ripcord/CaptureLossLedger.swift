import Foundation

/// A bounded record of source-frame intervals known, or conservatively
/// suspected, to be unavailable. A nil range means its time is unknown.
struct CaptureLossLedger: Sendable {
    struct Overlap: Sendable {
        let range: CaptureFrameRange
        let isUncertain: Bool
    }

    /// Exact intervals remain available to callers that need a proven bound.
    private(set) var ranges: [CaptureFrameRange?] = []
    /// Conservative intervals are kept separately so their bounds are never
    /// mistaken for exact lost-audio durations.
    private(set) var uncertainRanges: [CaptureFrameRange?] = []
    private let capacity: Int

    init(capacity: Int = 4096) { self.capacity = max(1, capacity) }

    /// A callback already drained cannot contain audio captured after this
    /// host-clock observation. Its beginning remains unknown.
    mutating func recordUnlocated(through frame: CaptureFrame) {
        guard frame >= 0 else { record(nil, isUncertain: true); return }
        record(CaptureFrameRange(0, frame == .max ? frame : frame + 1), isUncertain: true)
    }

    mutating func record(_ range: CaptureFrameRange?, isUncertain: Bool = false) {
        if let range, range.isEmpty { return }
        if isUncertain || range == nil {
            Self.merge(range, into: &uncertainRanges)
        } else {
            Self.merge(range, into: &ranges)
        }
        guard ranges.count + uncertainRanges.count > capacity else { return }
        let allRanges = ranges + uncertainRanges
        let hadUnknown = allRanges.contains { $0 == nil }
        let known = allRanges.compactMap { $0 }
        ranges.removeAll(keepingCapacity: true)
        guard !hadUnknown else {
            uncertainRanges = [nil]
            return
        }
        uncertainRanges = known.isEmpty ? [nil] : [CaptureFrameRange(known.map(\.start).min()!, known.map(\.end).max()!)]
    }

    private static func merge(_ range: CaptureFrameRange?, into target: inout [CaptureFrameRange?]) {
        if var merged = range {
            var index = 0
            while index < target.count {
                if let existing = target[index], existing.start <= merged.end, merged.start <= existing.end {
                    merged = CaptureFrameRange(min(existing.start, merged.start), max(existing.end, merged.end))
                    target.remove(at: index)
                    index = 0
                } else { index += 1 }
            }
            target.append(merged)
        } else if !target.contains(where: { $0 == nil }) {
            target.append(nil)
        }
    }

    mutating func discardKnown(before frame: CaptureFrame) {
        ranges.removeAll { $0.map { $0.end <= frame } ?? false }
        uncertainRanges.removeAll { $0.map { $0.end <= frame } ?? false }
    }

    func intersects(_ range: CaptureFrameRange) -> Bool {
        guard !range.isEmpty else { return false }
        return (ranges + uncertainRanges).contains { loss in
            guard let loss else { return true }
            return loss.start < range.end && range.start < loss.end
        }
    }

    func overlaps(in range: CaptureFrameRange) -> [CaptureFrameRange] {
        guard !range.isEmpty else { return [] }
        return (ranges + uncertainRanges).compactMap { loss in
            guard let loss else { return range }
            let start = max(loss.start, range.start)
            let end = min(loss.end, range.end)
            return start < end ? CaptureFrameRange(start, end) : nil
        }
    }

    func overlapsWithCertainty(in range: CaptureFrameRange) -> [Overlap] {
        func clipped(_ source: [CaptureFrameRange?], uncertain: Bool) -> [Overlap] {
            source.compactMap { loss in
                guard let loss else { return Overlap(range: range, isUncertain: true) }
                let start = max(loss.start, range.start)
                let end = min(loss.end, range.end)
                return start < end ? Overlap(range: CaptureFrameRange(start, end), isUncertain: uncertain) : nil
            }
        }
        return clipped(ranges, uncertain: false) + clipped(uncertainRanges, uncertain: true)
    }

    func earliestOverlap(in range: CaptureFrameRange) -> CaptureFrame? {
        guard !range.isEmpty else { return nil }
        var earliest: CaptureFrame?
        for loss in ranges + uncertainRanges {
            guard let loss else { return range.start }
            guard loss.start < range.end, range.start < loss.end else { continue }
            let overlapStart = max(range.start, loss.start)
            earliest = min(earliest ?? overlapStart, overlapStart)
        }
        return earliest
    }
}
