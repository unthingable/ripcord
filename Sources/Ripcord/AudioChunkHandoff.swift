import CoreAudio
import Darwin
import os

/// Bounded timestamped handoff whose producer path performs no allocation.
final class AudioChunkHandoff: @unchecked Sendable {
    struct Drain: Sendable {
        let chunks: [AudioSampleChunk]
        let droppedSamples: Int
        let losses: [Loss]
    }

    struct Loss: Equatable, Sendable {
        enum Reason: Equatable, Sendable {
            case oversizedPrefix
            case sampleEviction
            case descriptorEviction
            case contention
            case invalidTiming
            case metadataOverflow
        }

        /// Absolute, half-open capture frames at 48 kHz, before alignment.
        /// An uncertain range encloses the loss. A nil range cannot exclude any frame.
        let sourceRange: CaptureFrameRange?
        let droppedSamples: Int
        let reason: Reason

        var isUncertain: Bool { sourceRange == nil || reason == .metadataOverflow }
    }

    /// Only the consumer waits. A callback takes and releases the gate with
    /// one CAS each, so it never enters an unfair-lock wake path.
    private final class CallbackGate: @unchecked Sendable {
        private let busy = UnsafeMutablePointer<Int32>.allocate(capacity: 1)

        init() {
            busy.initialize(to: 0)
        }

        deinit {
            busy.deinitialize(count: 1)
            busy.deallocate()
        }

        func tryAcquire() -> Bool { OSAtomicCompareAndSwap32Barrier(0, 1, busy) }

        func release() {
            let released = OSAtomicCompareAndSwap32Barrier(1, 0, busy)
            precondition(released)
        }

        func withTryLock(_ body: () -> Void) -> Bool {
            guard tryAcquire() else { return false }
            defer { release() }
            body()
            return true
        }

        func withLock<Result>(_ body: () -> Result) -> Result {
            while !tryAcquire() { usleep(50) }
            defer { release() }
            return body()
        }
    }

    private struct LossJournal: Sendable {
        private var entries: [Loss?]
        private var count = 0
        private var overflow: Loss?
        private var unlocatedOverflowSamples = 0

        init(capacity: Int) {
            entries = [Loss?](repeating: nil, count: capacity)
        }

        mutating func record(_ loss: Loss) {
            if count < entries.count {
                entries[count] = loss
                count += 1
                return
            }
            guard let range = loss.sourceRange else {
                unlocatedOverflowSamples = Self.addCounts(unlocatedOverflowSamples, loss.droppedSamples)
                return
            }
            guard let previous = overflow, let previousRange = previous.sourceRange else {
                overflow = Loss(sourceRange: range, droppedSamples: loss.droppedSamples,
                                reason: .metadataOverflow)
                return
            }
            let bounds = CaptureFrameRange(min(previousRange.start, range.start), max(previousRange.end, range.end))
            overflow = Loss(sourceRange: bounds,
                            droppedSamples: Self.addCounts(previous.droppedSamples, loss.droppedSamples),
                            reason: .metadataOverflow)
        }

        mutating func drain(into output: inout [Loss]) {
            for index in 0..<count {
                output.append(entries[index]!)
                entries[index] = nil
            }
            if let overflow { output.append(overflow) }
            if unlocatedOverflowSamples > 0 {
                output.append(Loss(sourceRange: nil, droppedSamples: unlocatedOverflowSamples,
                                   reason: .metadataOverflow))
            }
            count = 0
            overflow = nil
            unlocatedOverflowSamples = 0
        }

        static func addCounts(_ first: Int, _ second: Int) -> Int {
            let (total, overflow) = first.addingReportingOverflow(second)
            return overflow ? Int.max : total
        }
    }

    /// The two contention journals normally provide exact ranges. If concurrent
    /// callbacks occupy both, one atomic add still reports the loss. A counter's
    /// bucket provides a conservative range without publishing separate endpoints.
    private final class ContentionOverflow: @unchecked Sendable {
        private static let prefixBucketsStart = 64
        private static let bucketCount = 128
        private static var unknownBucket: Int { bucketCount - 1 }
        private let counts = UnsafeMutablePointer<Int64>.allocate(capacity: bucketCount)
        private let pending = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        // Only the serialized drain mutates the cursor.
        private var reported = [UInt64](repeating: 0, count: bucketCount)

        init() {
            counts.initialize(repeating: 0, count: Self.bucketCount)
            pending.initialize(to: 0)
        }

        deinit {
            counts.deinitialize(count: Self.bucketCount)
            counts.deallocate()
            pending.deinitialize(count: 1)
            pending.deallocate()
        }

        func record(_ loss: Loss) {
            let bucket: Int
            if let range = loss.sourceRange {
                let lastFrame = range.end - 1
                let exponent = 63 - lastFrame.leadingZeroBitCount
                if exponent < 0 {
                    bucket = 0
                } else {
                    let lower = Int64(1) << exponent
                    bucket = range.start >= lower ? 1 + exponent : Self.prefixBucketsStart + exponent
                }
            } else {
                bucket = Self.unknownBucket
            }
            // macOS 14 has no Swift Synchronization.Atomic. Use stable, aligned
            // storage, with exclusively atomic accesses after initialization.
            OSAtomicAdd64Barrier(Int64(loss.droppedSamples), counts + bucket)
            OSAtomicCompareAndSwap32Barrier(0, 1, pending)
        }

        func drain(into output: inout [Loss]) {
            // Count first, publish second. A count observed ahead of publication
            // advances its cursor once. The later publication only wakes a scan.
            guard OSAtomicCompareAndSwap32Barrier(1, 0, pending) else { return }
            for bucket in 0..<Self.bucketCount {
                let total = UInt64(bitPattern: OSAtomicAdd64Barrier(0, counts + bucket))
                let delta = total &- reported[bucket]
                guard delta > 0 else { continue }
                reported[bucket] = total
                output.append(Loss(sourceRange: Self.range(for: bucket),
                                   droppedSamples: Int(clamping: delta), reason: .metadataOverflow))
            }
        }

        private static func range(for bucket: Int) -> CaptureFrameRange? {
            if bucket == unknownBucket { return nil }
            if bucket == 0 { return CaptureFrameRange(0, 1) }
            let isPrefix = bucket >= prefixBucketsStart
            let exponent = isPrefix ? bucket - prefixBucketsStart : bucket - 1
            let lower = isPrefix ? 0 : Int64(1) << exponent
            let upper = exponent == 62 ? Int64.max : Int64(1) << (exponent + 1)
            return CaptureFrameRange(lower, upper)
        }
    }

    private struct Descriptor {
        let sampleIndex: Int
        let sampleCount: Int
        let timing: AudioSampleTiming
        let sourceFrame: CaptureFrame
    }

    private let producerGate = CallbackGate()
    private let drainLock = OSAllocatedUnfairLock()
    private let channelsPerFrame: Int
    private let maxHostTime: UInt64
    private let maxHostNanos: UInt64
    private let sampleCapacity: Int
    private let descriptorCapacity: Int
    private let lossCapacity: Int
    private let samples: UnsafeMutablePointer<Float>
    private let descriptors: UnsafeMutablePointer<Descriptor?>
    private let lossEntries: UnsafeMutablePointer<Loss?>
    // All accesses to these aligned counters are atomic. The producer gate
    // serializes callbacks; only drainLock serializes consumers.
    private let positions: UnsafeMutablePointer<Int64>
    private var sampleWrite: UnsafeMutablePointer<Int64> { positions }
    private var sampleRead: UnsafeMutablePointer<Int64> { positions + 1 }
    private var descWrite: UnsafeMutablePointer<Int64> { positions + 2 }
    private var descRead: UnsafeMutablePointer<Int64> { positions + 3 }
    private var lossWrite: UnsafeMutablePointer<Int64> { positions + 4 }
    private var lossRead: UnsafeMutablePointer<Int64> { positions + 5 }
    private let contentionLock = CallbackGate()
    private var contentionLosses: LossJournal
    private let spareContentionLock = CallbackGate()
    private var spareContentionLosses: LossJournal
    private let contentionOverflow = ContentionOverflow()

    private func load(_ position: UnsafeMutablePointer<Int64>) -> Int64 {
        OSAtomicAdd64Barrier(0, position)
    }

    private func advance(_ position: UnsafeMutablePointer<Int64>, by count: Int) {
        OSAtomicAdd64Barrier(Int64(count), position)
    }

    init(capacityFrames: Int, channelsPerFrame: Int = CircularAudioBuffer.channelsPerFrame,
         descriptorCapacity: Int = 1024, lossCapacity: Int = 1024) {
        precondition(channelsPerFrame > 0 && descriptorCapacity > 0 && lossCapacity > 0)
        self.channelsPerFrame = channelsPerFrame
        sampleCapacity = max(1, capacityFrames) * channelsPerFrame
        self.descriptorCapacity = descriptorCapacity
        self.lossCapacity = lossCapacity
        samples = .allocate(capacity: sampleCapacity)
        samples.initialize(repeating: 0, count: sampleCapacity)
        descriptors = .allocate(capacity: descriptorCapacity)
        descriptors.initialize(repeating: nil, count: descriptorCapacity)
        lossEntries = .allocate(capacity: lossCapacity)
        lossEntries.initialize(repeating: nil, count: lossCapacity)
        positions = .allocate(capacity: 6)
        positions.initialize(repeating: 0, count: 6)
        contentionLosses = LossJournal(capacity: lossCapacity)
        spareContentionLosses = LossJournal(capacity: lossCapacity)

        var timebase = mach_timebase_info_data_t()
        if mach_timebase_info(&timebase) == KERN_SUCCESS && timebase.numer > 0 && timebase.denom > 0 {
            maxHostTime = Self.maximumConvertibleInput(multiplier: timebase.numer, divisor: timebase.denom)
            maxHostNanos = Self.maximumConvertibleInput(multiplier: timebase.denom, divisor: timebase.numer)
        } else {
            maxHostTime = 0
            maxHostNanos = 0
        }
    }

    deinit {
        samples.deinitialize(count: sampleCapacity); samples.deallocate()
        descriptors.deinitialize(count: descriptorCapacity); descriptors.deallocate()
        lossEntries.deinitialize(count: lossCapacity); lossEntries.deallocate()
        positions.deinitialize(count: 6); positions.deallocate()
    }

    // Only the producer writes this queue. Saturation retains conservative
    // bounds and counts through the atomic fallback.
    private func recordLoss(_ loss: Loss) {
        let write = load(lossWrite)
        if write - load(lossRead) < Int64(lossCapacity) {
            lossEntries[Int(write % Int64(lossCapacity))] = loss
            advance(lossWrite, by: 1)
        } else {
            contentionOverflow.record(loss)
        }
    }

    func write(_ input: UnsafeBufferPointer<Float>, timing: AudioSampleTiming) {
        guard input.count > 0, let base = input.baseAddress else { return }
        guard producerGate.tryAcquire() else {
            let loss = Loss(sourceRange: timing.hostTimeIsReliable ? sourceRange(for: timing, sampleCount: input.count) : nil,
                            droppedSamples: input.count, reason: .contention)
            if contentionLock.withTryLock({ contentionLosses.record(loss) }) { return }
            if spareContentionLock.withTryLock({ spareContentionLosses.record(loss) }) { return }
            contentionOverflow.record(loss)
            return
        }
        defer { producerGate.release() }
        guard let inputRange = sourceRange(for: timing, sampleCount: input.count) else {
            recordLoss(Loss(sourceRange: nil, droppedSamples: input.count, reason: .invalidTiming))
            return
        }
        let keptCount = min(input.count, sampleCapacity)
        let sourceOffset = input.count - keptCount
        let keptFrame = inputRange.start + Int64(sourceOffset / channelsPerFrame)
        let keptTiming: AudioSampleTiming
        if sourceOffset > 0 {
            guard let shifted = shiftedTiming(timing, to: keptFrame, sampleOffset: sourceOffset) else {
                recordLoss(Loss(sourceRange: timing.hostTimeIsReliable ? inputRange : nil,
                                droppedSamples: input.count, reason: .invalidTiming))
                return
            }
            keptTiming = shifted
            recordLoss(Loss(sourceRange: timing.hostTimeIsReliable ? CaptureFrameRange(inputRange.start, keptFrame) : nil,
                            droppedSamples: sourceOffset, reason: .oversizedPrefix))
        } else {
            keptTiming = timing
        }
        let sw = load(sampleWrite)
        let dw = load(descWrite)
        let reason: Loss.Reason?
        if sw - load(sampleRead) > Int64(sampleCapacity - keptCount) {
            reason = .sampleEviction
        } else if dw - load(descRead) >= Int64(descriptorCapacity) {
            reason = .descriptorEviction
        } else {
            reason = nil
        }
        if let reason {
            recordLoss(Loss(sourceRange: timing.hostTimeIsReliable ? CaptureFrameRange(keptFrame, inputRange.end) : nil,
                            droppedSamples: keptCount, reason: reason))
            return
        }
        let index = Int(sw % Int64(sampleCapacity))
        let first = min(keptCount, sampleCapacity - index)
        samples.advanced(by: index).update(from: base.advanced(by: sourceOffset), count: first)
        if keptCount > first {
            samples.update(from: base.advanced(by: sourceOffset + first), count: keptCount - first)
        }
        descriptors[Int(dw % Int64(descriptorCapacity))] = Descriptor(
            sampleIndex: index, sampleCount: keptCount, timing: keptTiming, sourceFrame: keptFrame)
        advance(sampleWrite, by: keptCount)
        advance(descWrite, by: 1) // Publishes samples and descriptor together.
    }

    /// A snapshot bounds this drain; racing writes appear in this or the next drain.
    func drain(afterSwap: () -> Void = {}) -> Drain {
        drainLock.lock()
        defer { drainLock.unlock() }
        let end = load(descWrite)
        let lossEnd = load(lossWrite)
        afterSwap()
        var output: [AudioSampleChunk] = []
        var read = load(descRead)
        output.reserveCapacity(Int(end - read))
        while read < end {
            let index = Int(read % Int64(descriptorCapacity))
            let chunk = descriptors[index]!
            var copied = [Float](repeating: 0, count: chunk.sampleCount)
            let first = min(chunk.sampleCount, sampleCapacity - chunk.sampleIndex)
            copied.withUnsafeMutableBufferPointer { destination in
                destination.baseAddress!.update(from: samples.advanced(by: chunk.sampleIndex), count: first)
                if chunk.sampleCount > first {
                    destination.baseAddress!.advanced(by: first).update(from: samples, count: chunk.sampleCount - first)
                }
            }
            output.append(AudioSampleChunk(samples: copied, timing: chunk.timing))
            descriptors[index] = nil
            advance(sampleRead, by: chunk.sampleCount)
            advance(descRead, by: 1)
            read += 1
        }
        var losses: [Loss] = []
        var lr = load(lossRead)
        while lr < lossEnd {
            let index = Int(lr % Int64(lossCapacity))
            losses.append(lossEntries[index]!)
            lossEntries[index] = nil
            advance(lossRead, by: 1)
            lr += 1
        }
        contentionLock.withLock { contentionLosses.drain(into: &losses) }
        spareContentionLock.withLock { spareContentionLosses.drain(into: &losses) }
        contentionOverflow.drain(into: &losses)
        let dropped = losses.reduce(0) { LossJournal.addCounts($0, $1.droppedSamples) }
        return Drain(chunks: output, droppedSamples: dropped, losses: losses)
    }

    private func sourceRange(for timing: AudioSampleTiming, sampleCount: Int) -> CaptureFrameRange? {
        guard timing.channelsPerFrame == channelsPerFrame, sampleCount % channelsPerFrame == 0,
              timing.sampleRate == AudioConstants.sampleRate,
              timing.hostTime > 0, timing.hostTime <= maxHostTime else { return nil }
        let start = timing.hostFramePosition
        let (end, overflow) = start.addingReportingOverflow(Int64(sampleCount / channelsPerFrame))
        guard !overflow else { return nil }
        return CaptureFrameRange(start, end)
    }

    private func shiftedTiming(_ timing: AudioSampleTiming, to frame: CaptureFrame,
                               sampleOffset: Int) -> AudioSampleTiming? {
        // Rebase the suffix on the same integer grid as the lost prefix, so
        // rounding host ticks cannot create a one-frame gap or intersection.
        let nanos = (Double(frame) * 1_000_000_000.0 / timing.sampleRate).rounded()
        guard let hostNanos = UInt64(exactly: nanos), hostNanos <= maxHostNanos else { return nil }
        let shifted = AudioSampleTiming(
            hostTime: AudioConvertNanosToHostTime(hostNanos),
            sampleTime: timing.sampleTime.map { $0 + Double(sampleOffset / channelsPerFrame) },
            sampleRate: timing.sampleRate,
            channelsPerFrame: timing.channelsPerFrame,
            hostTimeIsReliable: timing.hostTimeIsReliable
        )
        guard shifted.hostTime <= maxHostTime, shifted.hostFramePosition == frame else { return nil }
        return shifted
    }

    private static func maximumConvertibleInput(multiplier: UInt32, divisor: UInt32) -> UInt64 {
        guard multiplier > divisor else { return UInt64.max }
        let product = UInt64.max.multipliedFullWidth(by: UInt64(divisor))
        return UInt64(multiplier).dividingFullWidth(product).quotient
    }

#if DEBUG
    func withWriteContentionForTesting(blockContentionJournals: Bool = false, _ body: () -> Void) {
        producerGate.withLock {
            if blockContentionJournals {
                contentionLock.withLock {
                    spareContentionLock.withLock { body() }
                }
            } else {
                body()
            }
        }
    }
#endif
}
