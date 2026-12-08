import Foundation

/// A bounded record of source-frame intervals known, or conservatively
/// suspected, to be unavailable. A nil range means its time is unknown.
struct CaptureLossLedger: Sendable {
    private(set) var ranges: [CaptureFrameRange?] = []
    private let capacity: Int

    init(capacity: Int = 4096) { self.capacity = max(1, capacity) }

    /// A callback already drained cannot contain audio captured after this
    /// host-clock observation. Its beginning remains unknown.
    mutating func recordUnlocated(through frame: CaptureFrame) {
        guard frame >= 0 else { record(nil); return }
        record(CaptureFrameRange(0, frame == .max ? frame : frame + 1))
    }

    mutating func record(_ range: CaptureFrameRange?) {
        if let range, range.isEmpty { return }
        if var merged = range {
            // Writer reads arrive in adjacent blocks. Coalesce only touching
            // or overlapping intervals so an excluded pause stays excluded.
            var index = 0
            while index < ranges.count {
                if let existing = ranges[index],
                   existing.start <= merged.end, merged.start <= existing.end {
                    merged = CaptureFrameRange(min(existing.start, merged.start), max(existing.end, merged.end))
                    ranges.remove(at: index)
                    index = 0
                } else {
                    index += 1
                }
            }
            ranges.append(merged)
        } else {
            ranges.append(nil)
        }
        guard ranges.count > capacity else { return }
        guard ranges.allSatisfy({ $0 != nil }) else {
            ranges = [nil]
            return
        }
        let known = ranges.compactMap { $0 }
        ranges = [CaptureFrameRange(known.map(\.start).min()!, known.map(\.end).max()!)]
    }

    mutating func discardKnown(before frame: CaptureFrame) {
        ranges.removeAll { $0.map { $0.end <= frame } ?? false }
    }

    func intersects(_ range: CaptureFrameRange) -> Bool {
        guard !range.isEmpty else { return false }
        return ranges.contains { loss in
            guard let loss else { return true }
            return loss.start < range.end && range.start < loss.end
        }
    }

    func overlaps(in range: CaptureFrameRange) -> [CaptureFrameRange] {
        guard !range.isEmpty else { return [] }
        return ranges.compactMap { loss in
            guard let loss else { return range }
            let start = max(loss.start, range.start)
            let end = min(loss.end, range.end)
            return start < end ? CaptureFrameRange(start, end) : nil
        }
    }

    func earliestOverlap(in range: CaptureFrameRange) -> CaptureFrame? {
        guard !range.isEmpty else { return nil }
        var earliest: CaptureFrame?
        for loss in ranges {
            guard let loss else { return range.start }
            guard loss.start < range.end, range.start < loss.end else { continue }
            let overlapStart = max(range.start, loss.start)
            earliest = min(earliest ?? overlapStart, overlapStart)
        }
        return earliest
    }
}
