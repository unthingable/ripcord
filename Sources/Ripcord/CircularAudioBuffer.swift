import Foundation

/// Canonical capture clock. Every audio range in the recording pipeline is
/// expressed as an absolute, half-open `[start, end)` range at 48 kHz.
typealias CaptureFrame = Int64

struct CaptureFrameRange: Equatable, Sendable {
    var start: CaptureFrame
    var end: CaptureFrame

    init(_ start: CaptureFrame, _ end: CaptureFrame) {
        self.start = min(start, end)
        self.end = max(start, end)
    }

    var count: Int { Int(end - start) }
    var isEmpty: Bool { start == end }
    func clamped(to bounds: CaptureFrameRange) -> CaptureFrameRange {
        CaptureFrameRange(max(start, bounds.start), max(max(start, bounds.start), min(end, bounds.end)))
    }
}

struct AudioBufferSnapshot: Sendable {
    let range: CaptureFrameRange
    let samples: [Float]
    var coverage: AudioSnapshotCoverage? = nil
    var missing: [CaptureFrameRange] = []
}

struct AudioSnapshotCoverage: Sendable {
    let words: [UInt64]
    let headFrame: Int
    let capacity: Int
    let end: CaptureFrame

    func covers(_ range: CaptureFrameRange) -> Bool {
        guard capacity > 0 else { return range.isEmpty }
        for frame in range.start..<range.end {
            let distance = end - frame
            guard distance > 0, distance <= CaptureFrame(capacity) else { return false }
            let index = (headFrame - Int(distance) + capacity) % capacity
            if words[index / 64] & (UInt64(1) << (index % 64)) == 0 { return false }
        }
        return true
    }
}

enum RecordingRetentionError: Error, LocalizedError, Equatable, Sendable {
    case inactive
    case overrun(unavailableCapturedFrame: CaptureFrame)
    case discontinuity
    case snapshotTooLarge(maxFrames: Int)
    case unavailableFrame(CaptureFrame)

    var errorDescription: String? {
        switch self {
        case .inactive: "Recording audio retention is unavailable."
        case .overrun: "Recording audio could not be retained because an input fell too far behind."
        case .discontinuity: "Recording audio could not be retained after an input clock changed."
        case .snapshotTooLarge: "Recording audio request exceeded the retained buffer."
        case .unavailableFrame: "Recording audio has a gap that could not be verified."
        }
    }
}

/// Stereo-interleaved ring buffer. Storage remains bounded, but its public
/// boundary is a CaptureFrame range rather than an array-relative offset.
final class CircularAudioBuffer: @unchecked Sendable {
    static let channelsPerFrame = 2

    private struct RetainedFrame {
        var frame: CaptureFrame = 0
        var left: Float = 0
        var right: Float = 0
    }

    // Accessed only under the buffer's lock after installation. Keep the
    // payload in a fixed-size ring so capture never allocates to save a frame.
    private final class RecordingRetention {
        var start: CaptureFrame
        var upperBound: CaptureFrame?
        var failure: RecordingRetentionError?
        private(set) var count = 0
        private var head = 0
        private var frames: [RetainedFrame]
        var capacity: Int { frames.count }

        init(start: CaptureFrame, extraFrames: Int) {
            self.start = start
            frames = Array(repeating: RetainedFrame(), count: extraFrames)
        }

        func retain(frame: CaptureFrame, left: Float, right: Float) {
            if let upperBound, frame >= upperBound { return }
            guard count < frames.count else {
                failure = .overrun(unavailableCapturedFrame: frame)
                return
            }
            frames[(head + count) % frames.count] = RetainedFrame(frame: frame, left: left, right: right)
            count += 1
        }

        func advance(to frame: CaptureFrame) {
            let released = firstOffset(atOrAfter: frame)
            if released > 0 {
                head = (head + released) % frames.count
                count -= released
            }
            start = frame
        }

        func firstOffset(atOrAfter frame: CaptureFrame) -> Int {
            var lower = 0
            var upper = count
            while lower < upper {
                let middle = lower + (upper - lower) / 2
                if self[middle].frame < frame { lower = middle + 1 }
                else { upper = middle }
            }
            return lower
        }

        subscript(offset: Int) -> RetainedFrame { frames[(head + offset) % frames.count] }
    }

    private var capacityFrames: Int
    private var buffer: [Float]
    // One bit per physical frame distinguishes captured PCM from gap silence.
    private var capturedWords: [UInt64]
    private var writeHead = 0
    private var totalWritten = 0
    private var oldestFrame: CaptureFrame?
    private var latestFrame: CaptureFrame?
    private var firstCapturedFrame: CaptureFrame?
    private var latestEvictedCapturedFrame: CaptureFrame?
    private var latestEndHostTime: UInt64?
    private var recordingRetention: RecordingRetention?
    private var allowNextForwardRestart = false
    private let lock = NSLock()
    private var meterPeakAccum: Float = 0

    init(durationSeconds: Int, sampleRate: Int = 48000) {
        capacityFrames = durationSeconds * sampleRate
        buffer = [Float](repeating: 0, count: capacityFrames * Self.channelsPerFrame)
        capturedWords = [UInt64](repeating: 0, count: (capacityFrames + 63) / 64)
    }

    var frameCount: Int { lock.withLock { min(totalWritten, capacityFrames) } }
    var visibleRange: CaptureFrameRange? {
        lock.withLock {
            guard let oldestFrame, let latestFrame else { return nil }
            return CaptureFrameRange(oldestFrame, latestFrame)
        }
    }

    /// Begin one hold in this source's capture coordinates. The budget counts
    /// stereo PCM frames after they leave the rolling buffer. Zero is valid.
    /// Returns false for a duplicate hold or an invalid budget. An installed
    /// hold already missing captured history reports an immediate overrun.
    @discardableResult
    func beginRecordingRetention(from frame: CaptureFrame, extraFrames: Int) -> Bool {
        guard extraFrames >= 0, extraFrames <= Int.max / MemoryLayout<RetainedFrame>.stride else { return false }
        let retention = RecordingRetention(start: frame, extraFrames: extraFrames)
        return lock.withLock {
            guard recordingRetention == nil else { return false }
            if let latestEvictedCapturedFrame, latestEvictedCapturedFrame >= frame {
                retention.failure = .overrun(unavailableCapturedFrame: latestEvictedCapturedFrame)
            }
            recordingRetention = retention
            allowNextForwardRestart = false
            return true
        }
    }

    /// Release frames strictly before the writer's committed source cursor.
    /// A hold can only advance, and its first failure remains sticky.
    @discardableResult
    func advanceRecordingRetention(to frame: CaptureFrame) -> Bool {
        lock.withLock {
            guard let recordingRetention, frame >= recordingRetention.start else { return false }
            recordingRetention.advance(to: frame)
            return true
        }
    }

    /// Once Stop is requested, later capture cannot consume the hold budget.
    @discardableResult
    func freezeRecordingRetention(through frame: CaptureFrame) -> Bool {
        lock.withLock {
            guard let recordingRetention else { return false }
            recordingRetention.upperBound = max(frame, recordingRetention.start)
            return true
        }
    }

    /// Marks an intentional source shutdown; an unrelated clock jump is still
    /// treated as a discontinuity.
    func allowRecordingForwardRestart() {
        lock.withLock { if recordingRetention != nil { allowNextForwardRestart = true } }
    }

    /// Nil for a healthy hold, .inactive when no hold is installed.
    var recordingRetentionError: RecordingRetentionError? {
        lock.withLock {
            guard let recordingRetention else { return .inactive }
            return recordingRetention.failure
        }
    }

    /// Release the hold and return its first failure, if any.
    @discardableResult
    func endRecordingRetention() -> RecordingRetentionError? {
        let retention = lock.withLock {
            let retention = recordingRetention
            recordingRetention = nil
            allowNextForwardRestart = false
            return retention
        }
        return retention?.failure
    }

    /// Copy the requested part of this source's held range, with its exact
    /// capture coordinates. Uncaptured leading and trailing time is clipped.
    /// Short timestamp gaps remain silence. A failed hold returns its error
    /// atomically with the read so callers can distinguish silence from loss.
    /// Read long stretches of gap silence in batches if the clipped range
    /// exceeds the rolling capacity plus the extra-frame budget.
    func recordingSnapshot(range requested: CaptureFrameRange, fillMissing: Bool = false) -> Result<AudioBufferSnapshot, RecordingRetentionError> {
        lock.withLock {
            guard let recordingRetention else { return .failure(.inactive) }
            if !fillMissing, let failure = recordingRetention.failure { return .failure(failure) }
            if fillMissing {
                guard requested.start >= recordingRetention.start else { return .failure(.unavailableFrame(requested.start)) }
                let bytesPerFrame = MemoryLayout<Float>.stride * Self.channelsPerFrame
                let maxFrames = min(capacityFrames + recordingRetention.capacity, Int.max / bytesPerFrame)
                guard requested.count <= maxFrames else { return .failure(.snapshotTooLarge(maxFrames: maxFrames)) }
                var samples = [Float](repeating: 0, count: requested.count * Self.channelsPerFrame)
                var missing: [CaptureFrameRange] = []
                let visible = visibleRangeLocked
                var offset = recordingRetention.firstOffset(atOrAfter: requested.start)
                for frame in requested.start..<requested.end {
                    let index = Int(frame - requested.start) * Self.channelsPerFrame
                    var found = false
                    if let visible, frame >= visible.start, frame < visible.end {
                        let physical = visibleSampleIndexLocked(at: frame, end: visible.end) / Self.channelsPerFrame
                        if capturedWords[physical / 64] & (UInt64(1) << (physical % 64)) != 0 {
                            samples[index] = buffer[physical * Self.channelsPerFrame]
                            samples[index + 1] = buffer[physical * Self.channelsPerFrame + 1]
                            found = true
                        }
                    } else if offset < recordingRetention.count, recordingRetention[offset].frame == frame {
                        let retained = recordingRetention[offset]
                        samples[index] = retained.left
                        samples[index + 1] = retained.right
                        offset += 1
                        found = true
                    }
                    if !found {
                        if let last = missing.indices.last, missing[last].end == frame {
                            missing[last].end += 1
                        } else {
                            missing.append(CaptureFrameRange(frame, frame + 1))
                        }
                    }
                }
                return .success(AudioBufferSnapshot(range: requested, samples: samples, missing: missing))
            }
            guard let firstCapturedFrame, let visible = visibleRangeLocked else {
                let start = max(recordingRetention.start, requested.start)
                return .success(AudioBufferSnapshot(range: CaptureFrameRange(start, start), samples: []))
            }
            let start = max(recordingRetention.start, firstCapturedFrame)
            let end = min(visible.end, recordingRetention.upperBound ?? visible.end)
            let range = requested.clamped(to: CaptureFrameRange(start, max(start, end)))
            let bytesPerFrame = MemoryLayout<Float>.stride * Self.channelsPerFrame
            let maxFrames = min(capacityFrames + recordingRetention.capacity, Int.max / bytesPerFrame)
            let (count, overflow) = range.end.subtractingReportingOverflow(range.start)
            guard !overflow, count <= maxFrames else { return .failure(.snapshotTooLarge(maxFrames: maxFrames)) }
            var samples = [Float](repeating: 0, count: Int(count) * Self.channelsPerFrame)
            if !range.isEmpty {
                let olderEnd = min(range.end, visible.start)
                if range.start < olderEnd {
                    let startOffset = recordingRetention.firstOffset(atOrAfter: range.start)
                    let endOffset = recordingRetention.firstOffset(atOrAfter: olderEnd)
                    if CaptureFrame(endOffset - startOffset) != olderEnd - range.start {
                        return .failure(.unavailableFrame(range.start))
                    }
                    for offset in startOffset..<endOffset {
                        let frame = recordingRetention[offset]
                        let index = Int(frame.frame - range.start) * Self.channelsPerFrame
                        samples[index] = frame.left
                        samples[index + 1] = frame.right
                    }
                }
                let visibleStart = max(range.start, visible.start)
                let visibleEnd = min(range.end, visible.end)
                if visibleStart < visibleEnd {
                    for frame in visibleStart..<visibleEnd {
                        let index = visibleSampleIndexLocked(at: frame, end: visible.end) / Self.channelsPerFrame
                        if capturedWords[index / 64] & (UInt64(1) << (index % 64)) == 0 {
                            return .failure(.unavailableFrame(frame))
                        }
                    }
                }
                copyVisibleLocked(range: range, visible: visible, into: &samples)
            }
            return .success(AudioBufferSnapshot(range: range, samples: samples))
        }
    }

    func write(_ samples: UnsafeBufferPointer<Float>, startFrame: CaptureFrame? = nil,
               endHostTime: UInt64? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let frames = samples.count / Self.channelsPerFrame
        guard frames > 0, capacityFrames > 0 else { return }
        let incomingStart = startFrame ?? latestFrame ?? 0
        let (incomingEnd, endOverflow) = incomingStart.addingReportingOverflow(CaptureFrame(frames))
        guard !endOverflow else {
            noteRecordingDiscontinuityLocked()
            return
        }

        var gap = 0
        var appendStart = incomingStart
        if let latestFrame {
            let (delta, deltaOverflow) = incomingStart.subtractingReportingOverflow(latestFrame)
            if !deltaOverflow && delta >= CaptureFrame(capacityFrames) && allowNextForwardRestart {
                // A source can be switched off and later return on the same
                // clock. Preserve held PCM, but leave the intervening interval
                // unavailable rather than attributing old samples to it.
                let first = firstCapturedFrame
                preserveEvictedHistoryLocked(before: latestFrame)
                clearHistoryLocked()
                if recordingRetention != nil { firstCapturedFrame = first }
            } else if deltaOverflow || delta >= CaptureFrame(capacityFrames) || delta <= -CaptureFrame(capacityFrames) {
                // A route/device restart can jump to an unrelated clock epoch.
                // Rebase instead of letting absolute-frame math diverge from ring storage.
                noteRecordingDiscontinuityLocked()
                clearHistoryLocked()
            } else if delta > 0 {
                gap = Int(delta)
            } else if delta < 0 {
                prependLateInputLocked(samples, start: incomingStart, end: incomingEnd)
                fillUncapturedOverlapLocked(samples, start: incomingStart, end: incomingEnd)
                guard incomingEnd > latestFrame else { return }
                appendStart = latestFrame
            }
        }
        allowNextForwardRestart = false

        if firstCapturedFrame == nil { firstCapturedFrame = incomingStart }
        let framesToWrite = Int(incomingEnd - appendStart)
        let writtenAfterAppend = totalWritten + min(capacityFrames - totalWritten, gap + framesToWrite)
        let newOldest = incomingEnd - CaptureFrame(writtenAfterAppend)
        preserveEvictedHistoryLocked(before: newOldest)
        if appendStart < newOldest {
            // A write larger than the ring can evict part of its own input.
            preserveEvictedInputLocked(samples, from: appendStart, to: newOldest, inputStart: incomingStart)
        }
        if gap > 0 { appendSilenceLocked(frames: gap) }
        appendSamplesLocked(
            samples,
            sourceOffsetFrames: Int(appendStart - incomingStart),
            frameCount: framesToWrite
        )
        totalWritten = writtenAfterAppend
        latestFrame = incomingEnd
        oldestFrame = newOldest
        if let endHostTime { latestEndHostTime = endHostTime }
    }

    private func prependLateInputLocked(_ samples: UnsafeBufferPointer<Float>,
                                        start: CaptureFrame, end: CaptureFrame) {
        guard let visible = visibleRangeLocked, start < visible.start else { return }
        let spare = capacityFrames - totalWritten
        let newStart = max(start, visible.start - CaptureFrame(spare))
        if start < newStart, let retention = recordingRetention, retention.failure == nil,
           end > retention.start, start < (retention.upperBound ?? end) {
            retention.failure = .overrun(unavailableCapturedFrame: max(start, retention.start))
        }
        guard newStart < visible.start else { return }
        for frame in newStart..<visible.start {
            let index = visibleSampleIndexLocked(at: frame, end: visible.end) / Self.channelsPerFrame
            let mask = UInt64(1) << (index % 64)
            if frame >= start && frame < end {
                let source = Int(frame - start) * Self.channelsPerFrame
                buffer[index * Self.channelsPerFrame] = samples[source]
                buffer[index * Self.channelsPerFrame + 1] = samples[source + 1]
                capturedWords[index / 64] |= mask
            } else {
                buffer[index * Self.channelsPerFrame] = 0
                buffer[index * Self.channelsPerFrame + 1] = 0
                capturedWords[index / 64] &= ~mask
            }
        }
        totalWritten += Int(visible.start - newStart)
        oldestFrame = newStart
        if newStart < min(end, visible.start) {
            firstCapturedFrame = min(firstCapturedFrame ?? newStart, newStart)
        }
    }

    private func fillUncapturedOverlapLocked(_ samples: UnsafeBufferPointer<Float>,
                                             start: CaptureFrame, end: CaptureFrame) {
        guard let visible = visibleRangeLocked else { return }
        let overlapStart = max(start, visible.start)
        let overlapEnd = min(end, visible.end)
        guard overlapStart < overlapEnd else { return }
        for frame in overlapStart..<overlapEnd {
            let index = visibleSampleIndexLocked(at: frame, end: visible.end) / Self.channelsPerFrame
            let mask = UInt64(1) << (index % 64)
            guard capturedWords[index / 64] & mask == 0 else { continue }
            let source = Int(frame - start) * Self.channelsPerFrame
            buffer[index * Self.channelsPerFrame] = samples[source]
            buffer[index * Self.channelsPerFrame + 1] = samples[source + 1]
            capturedWords[index / 64] |= mask
        }
    }

    private func noteRecordingDiscontinuityLocked() {
        if let recordingRetention, recordingRetention.failure == nil {
            if let upperBound = recordingRetention.upperBound, recordingRetention.start >= upperBound { return }
            recordingRetention.failure = .discontinuity
        }
    }

    private func clearHistoryLocked() {
        writeHead = 0
        totalWritten = 0
        oldestFrame = nil
        latestFrame = nil
        firstCapturedFrame = nil
        latestEvictedCapturedFrame = nil
        latestEndHostTime = nil
    }

    private func preserveEvictedHistoryLocked(before frame: CaptureFrame) {
        guard let visible = visibleRangeLocked, frame > visible.start else { return }
        let count = Int(min(frame, visible.end) - visible.start)
        let start = visibleSampleIndexLocked(at: visible.start, end: visible.end) / Self.channelsPerFrame
        let first = min(count, capacityFrames - start)
        preserveEvictedHistoryLocked(in: start..<(start + first), from: visible.start)
        if first < count {
            preserveEvictedHistoryLocked(in: 0..<(count - first), from: visible.start + CaptureFrame(first))
        }
    }

    private func preserveEvictedHistoryLocked(in indices: Range<Int>, from frame: CaptureFrame) {
        var index = indices.lowerBound
        while index < indices.upperBound {
            let word = index / 64
            let base = word * 64
            let end = min(indices.upperBound, base + 64)
            var captured = capturedWords[word] & Self.captureMask(at: index - base, count: end - index)
            if captured != 0 {
                let last = base + (63 - captured.leadingZeroBitCount)
                let lastFrame = frame + CaptureFrame(last - indices.lowerBound)
                latestEvictedCapturedFrame = lastFrame
                if let recordingRetention, recordingRetention.failure == nil, lastFrame >= recordingRetention.start {
                    while captured != 0 {
                        let capturedIndex = base + captured.trailingZeroBitCount
                        captured &= captured - 1
                        let captureFrame = frame + CaptureFrame(capturedIndex - indices.lowerBound)
                        guard captureFrame >= recordingRetention.start else { continue }
                        let sample = capturedIndex * Self.channelsPerFrame
                        recordingRetention.retain(frame: captureFrame, left: buffer[sample], right: buffer[sample + 1])
                        if recordingRetention.failure != nil { break }
                    }
                }
            }
            index = end
        }
    }

    private func preserveEvictedInputLocked(_ samples: UnsafeBufferPointer<Float>, from start: CaptureFrame,
                                           to end: CaptureFrame, inputStart: CaptureFrame) {
        latestEvictedCapturedFrame = end - 1
        guard let recordingRetention, recordingRetention.failure == nil else { return }
        let first = max(start, recordingRetention.start)
        let last = min(end, recordingRetention.upperBound ?? end)
        guard first < last else { return }
        for frame in first..<last {
            let index = Int(frame - inputStart) * Self.channelsPerFrame
            recordingRetention.retain(frame: frame, left: samples[index], right: samples[index + 1])
            if recordingRetention.failure != nil { break }
        }
    }

    private static func captureMask(at offset: Int, count: Int) -> UInt64 {
        (UInt64.max >> (64 - count)) << offset
    }

    private func markCaptureLocked(frames: Int, captured: Bool) {
        let start = writeHead / Self.channelsPerFrame
        let first = min(frames, capacityFrames - start)
        markCaptureLocked(in: start..<(start + first), captured: captured)
        markCaptureLocked(in: 0..<min(frames - first, capacityFrames), captured: captured)
    }

    private func markCaptureLocked(in indices: Range<Int>, captured: Bool) {
        var index = indices.lowerBound
        while index < indices.upperBound {
            let word = index / 64
            let base = word * 64
            let end = min(indices.upperBound, base + 64)
            let mask = Self.captureMask(at: index - base, count: end - index)
            if captured { capturedWords[word] |= mask }
            else { capturedWords[word] &= ~mask }
            index = end
        }
    }

    private func appendSamplesLocked(
        _ samples: UnsafeBufferPointer<Float>,
        sourceOffsetFrames: Int,
        frameCount: Int
    ) {
        markCaptureLocked(frames: frameCount, captured: true)
        let capacitySamples = buffer.count
        let startSample = sourceOffsetFrames * Self.channelsPerFrame
        let sampleCount = frameCount * Self.channelsPerFrame
        for index in startSample..<(startSample + sampleCount) {
            buffer[writeHead] = samples[index]
            writeHead = (writeHead + 1) % capacitySamples
            meterPeakAccum = max(meterPeakAccum, abs(samples[index]))
        }
    }

    private func appendSilenceLocked(frames: Int) {
        markCaptureLocked(frames: frames, captured: false)
        let capacitySamples = buffer.count
        let sampleCount = frames * Self.channelsPerFrame
        let first = min(sampleCount, capacitySamples - writeHead)
        // The range is already initialized. Fill the wrapped pieces in place.
        buffer.withUnsafeMutableBufferPointer { destination in
            let base = destination.baseAddress!
            (base + writeHead).update(repeating: 0, count: first)
            base.update(repeating: 0, count: sampleCount - first)
        }
        writeHead = (writeHead + sampleCount) % capacitySamples
    }

    /// Chronological snapshot for an absolute range. Requests outside the
    /// visible window are clipped; callers can use `range` to see precisely
    /// what was retained.
    func snapshot(range requested: CaptureFrameRange? = nil) -> AudioBufferSnapshot {
        lock.withLock { snapshotLocked(range: requested) }
    }

    func snapshotWithCoverage() -> AudioBufferSnapshot {
        lock.withLock {
            var snapshot = snapshotLocked(range: nil)
            if let visible = visibleRangeLocked {
                snapshot.coverage = AudioSnapshotCoverage(words: capturedWords,
                    headFrame: writeHead / Self.channelsPerFrame, capacity: capacityFrames, end: visible.end)
            }
            return snapshot
        }
    }

    func drain() -> [Float] {
        lock.lock()
        defer { lock.unlock() }
        guard let visible = visibleRangeLocked else { return [] }
        let result = snapshotLocked(range: visible)
        noteRecordingDiscontinuityLocked()
        clearHistoryLocked()
        return result.samples
    }

    func read(lastNFrames count: Int) -> [Float] { snapshotLast(count).samples }
    func readWithEndHostTime(lastNFrames count: Int) -> (samples: [Float], endHostTime: UInt64?) {
        lock.withLock { (snapshotLastLocked(count).samples, latestEndHostTime) }
    }
    func snapshotLast(_ count: Int) -> AudioBufferSnapshot { lock.withLock { snapshotLastLocked(count) } }

    private var visibleRangeLocked: CaptureFrameRange? {
        guard let oldestFrame, let latestFrame else { return nil }
        return CaptureFrameRange(oldestFrame, latestFrame)
    }
    private func snapshotLastLocked(_ count: Int) -> AudioBufferSnapshot {
        guard let visible = visibleRangeLocked else { return AudioBufferSnapshot(range: CaptureFrameRange(0, 0), samples: []) }
        let frames = min(totalWritten, max(0, count))
        return snapshotLocked(range: CaptureFrameRange(visible.end - CaptureFrame(frames), visible.end))
    }
    private func snapshotLocked(range requested: CaptureFrameRange?) -> AudioBufferSnapshot {
        guard let visible = visibleRangeLocked else { return AudioBufferSnapshot(range: CaptureFrameRange(0, 0), samples: []) }
        let range = (requested ?? visible).clamped(to: visible)
        var samples = [Float](repeating: 0, count: range.count * Self.channelsPerFrame)
        copyVisibleLocked(range: range, visible: visible, into: &samples)
        return AudioBufferSnapshot(range: range, samples: samples)
    }

    private func visibleSampleIndexLocked(at frame: CaptureFrame, end: CaptureFrame) -> Int {
        let index = writeHead - Int(end - frame) * Self.channelsPerFrame
        return index < 0 ? index + buffer.count : index
    }

    private func copyVisibleLocked(range: CaptureFrameRange, visible: CaptureFrameRange, into samples: inout [Float]) {
        let clipped = range.clamped(to: visible)
        guard !clipped.isEmpty else { return }
        let offset = Int(clipped.start - range.start) * Self.channelsPerFrame
        let count = clipped.count * Self.channelsPerFrame
        let start = visibleSampleIndexLocked(at: clipped.start, end: visible.end)
        let first = min(count, buffer.count - start)
        buffer.withUnsafeBufferPointer { source in
            samples.withUnsafeMutableBufferPointer { destination in
                let src = source.baseAddress!
                let dst = destination.baseAddress! + offset
                dst.update(from: src + start, count: first)
                (dst + first).update(from: src, count: count - first)
            }
        }
    }

    func consumeMeterPeak() -> Float { lock.withLock { defer { meterPeakAccum = 0 }; return meterPeakAccum } }
    func resize(durationSeconds: Int, sampleRate: Int = 48000) {
        lock.withLock {
            if firstCapturedFrame != nil { noteRecordingDiscontinuityLocked() }
            clearHistoryLocked()
            capacityFrames = durationSeconds * sampleRate
            buffer = [Float](repeating: 0, count: capacityFrames * Self.channelsPerFrame)
            capturedWords = [UInt64](repeating: 0, count: (capacityFrames + 63) / 64)
            meterPeakAccum = 0
        }
    }
}
