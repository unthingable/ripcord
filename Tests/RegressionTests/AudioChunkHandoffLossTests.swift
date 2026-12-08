import CoreAudio
import Dispatch
import Darwin
import XCTest
@testable import Ripcord

final class AudioChunkHandoffLossTests: XCTestCase {
    func testWritingWhileDetachedBufferIsDrainingDoesNotDropAudio() {
        let handoff = AudioChunkHandoff(capacityFrames: 8)
        Self.write(handoff, at: 100, frames: 2, value: 1)
        let first = handoff.drain {
            Self.write(handoff, at: 102, frames: 2, value: 2)
        }
        let second = handoff.drain()
        XCTAssertEqual(first.droppedSamples, 0)
        XCTAssertEqual(second.droppedSamples, 0)
        XCTAssertEqual(first.chunks.flatMap(\.samples), [1, 1, 1, 1])
        XCTAssertEqual(second.chunks.flatMap(\.samples), [2, 2, 2, 2])
    }

    func testEvictedSynthesizedHostTimeProducesUnknownLossRange() {
        let handoff = AudioChunkHandoff(capacityFrames: 1)
        Self.write(handoff, at: 100)
        var timing = Self.timing(at: 101)
        timing.hostTimeIsReliable = false
        [Float(1), 1].withUnsafeBufferPointer { handoff.write($0, timing: timing) }
        let result = handoff.drain()
        XCTAssertEqual(result.droppedSamples, 2)
        XCTAssertNil(result.losses.first?.sourceRange)
        XCTAssertEqual(result.chunks.map(\.startFrame), [100])
    }
    func testOversizedPrefixEndsWhereTheRetainedSuffixStarts() throws {
        let handoff = AudioChunkHandoff(capacityFrames: 3)
        let timing = AudioSampleTiming(
            hostTime: AudioConvertNanosToHostTime(2_093_749),
            sampleTime: 50, sampleRate: AudioConstants.sampleRate, channelsPerFrame: 2
        )
        let samples = (0..<14).map(Float.init)
        samples.withUnsafeBufferPointer { handoff.write($0, timing: timing) }

        let drained = handoff.drain()
        let loss = try XCTUnwrap(drained.losses.first)
        let suffix = try XCTUnwrap(drained.chunks.first)
        XCTAssertEqual(drained.droppedSamples, 8)
        XCTAssertEqual(drained.losses.count, 1)
        XCTAssertEqual(loss.reason, .oversizedPrefix)
        XCTAssertEqual(loss.sourceRange, CaptureFrameRange(timing.hostFramePosition, suffix.startFrame))
        XCTAssertEqual(suffix.startFrame, timing.hostFramePosition + 4)
        XCTAssertEqual(suffix.timing.sampleTime, 54)
        XCTAssertEqual(suffix.samples, Array(samples.suffix(6)))
        XCTAssertFalse(loss.isUncertain)
    }

    func testSampleEvictionUsesTheRetainedSuffixRangeAndPreservesWrappedSamples() {
        let handoff = AudioChunkHandoff(capacityFrames: 4)
        Self.write(handoff, at: 98, frames: 2)
        _ = handoff.drain()
        Self.write(handoff, at: 100, frames: 6, value: 1)
        Self.write(handoff, at: 106, frames: 3, value: 2)
        Self.write(handoff, at: 109, frames: 1, value: 3)

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 12)
        XCTAssertEqual(drained.losses.map(\.reason), [.oversizedPrefix, .sampleEviction, .sampleEviction])
        XCTAssertEqual(drained.losses.map(\.sourceRange), [
            CaptureFrameRange(100, 102), CaptureFrameRange(106, 109), CaptureFrameRange(109, 110)
        ])
        XCTAssertEqual(drained.chunks.map(\.startFrame), [102])
        XCTAssertEqual(drained.chunks.flatMap(\.samples), [1, 1, 1, 1, 1, 1, 1, 1])
        XCTAssertEqual(handoff.drain().droppedSamples, 0)
    }

    func testDescriptorEvictionReportsOnlyTheEvictedChunk() {
        let handoff = AudioChunkHandoff(capacityFrames: 10, descriptorCapacity: 2)
        Self.write(handoff, at: 110)
        Self.write(handoff, at: 250)
        Self.write(handoff, at: 300)

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 2)
        XCTAssertEqual(drained.losses.map(\.reason), [.descriptorEviction])
        XCTAssertEqual(drained.losses.map(\.sourceRange), [CaptureFrameRange(300, 301)])
        XCTAssertEqual(drained.chunks.map(\.startFrame), [110, 250])
    }

    func testMetadataSaturationEnclosesOutOfOrderLossAndResetsAfterDrain() {
        let handoff = AudioChunkHandoff(capacityFrames: 1, lossCapacity: 1)
        Self.write(handoff, at: 30)
        Self.write(handoff, at: 80)
        Self.write(handoff, at: 20)
        Self.write(handoff, at: 120)

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 6)
        XCTAssertEqual(drained.losses.map(\.sourceRange), [CaptureFrameRange(80, 81), CaptureFrameRange(16, 32), CaptureFrameRange(64, 128)])
        XCTAssertEqual(drained.losses.map(\.isUncertain), [false, true, true])
        XCTAssertEqual(drained.losses.map(\.droppedSamples), [2, 2, 2])
        XCTAssertEqual(drained.chunks.map(\.startFrame), [30])
        XCTAssertTrue(handoff.drain().losses.isEmpty)

        Self.write(handoff, at: 121, frames: 2)
        let next = handoff.drain()
        XCTAssertEqual(next.losses.map(\.sourceRange), [CaptureFrameRange(121, 122)])
        XCTAssertEqual(next.losses.map(\.isUncertain), [false])
    }

    func testUnusableClockOrIncompleteFrameCannotSupplyASelectiveRange() {
        let handoff = AudioChunkHandoff(capacityFrames: 2, lossCapacity: 1)
        Self.write(handoff, at: 99)
        Self.write(handoff, at: 100, frames: 2)
        Self.write(handoff, at: 102, frames: 2)
        let invalid = AudioSampleTiming(
            hostTime: 0, sampleTime: 42, sampleRate: AudioConstants.sampleRate, channelsPerFrame: 2
        )
        [Float(1), 2].withUnsafeBufferPointer { handoff.write($0, timing: invalid) }

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 10)
        XCTAssertEqual(drained.losses.map(\.sourceRange), [
            CaptureFrameRange(100, 102), CaptureFrameRange(64, 128), nil
        ])
        XCTAssertEqual(drained.losses.last?.reason, .metadataOverflow)
        XCTAssertEqual(drained.losses.last?.isUncertain, true)
        XCTAssertEqual(drained.chunks.map(\.startFrame), [99])

        [Float(1)].withUnsafeBufferPointer { handoff.write($0, timing: Self.timing(at: 104)) }
        let incomplete = handoff.drain()
        XCTAssertEqual(incomplete.droppedSamples, 1)
        XCTAssertEqual(incomplete.losses.map(\.reason), [.invalidTiming])
        XCTAssertNil(incomplete.losses.first?.sourceRange)
        XCTAssertTrue(incomplete.chunks.isEmpty)
    }

    func testUnrepresentableShiftDropsEntireInputWithItsKnownRange() {
        let handoff = AudioChunkHandoff(capacityFrames: 1)
        let timing = AudioSampleTiming(
            hostTime: AudioConvertNanosToHostTime(UInt64.max - 500_000),
            sampleTime: nil, sampleRate: AudioConstants.sampleRate, channelsPerFrame: 2
        )
        [Float](repeating: 1, count: 128).withUnsafeBufferPointer { handoff.write($0, timing: timing) }

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 128)
        XCTAssertEqual(drained.losses.map(\.sourceRange), [
            CaptureFrameRange(timing.hostFramePosition, timing.hostFramePosition + 64)
        ])
        XCTAssertTrue(drained.chunks.isEmpty)
    }

#if DEBUG
    func testLastContendedCallbackIsReportedWithoutAnotherWrite() {
        let handoff = AudioChunkHandoff(capacityFrames: 16)
        Self.write(handoff, at: 500, frames: 2)
        handoff.withWriteContentionForTesting {
            DispatchQueue.global().sync {
                Self.write(handoff, at: 502, frames: 4)
            }
        }

        let drained = handoff.drain()
        XCTAssertEqual(drained.chunks.map(\.endFrame), [502])
        XCTAssertEqual(drained.losses.map(\.sourceRange), [CaptureFrameRange(502, 506)])
        XCTAssertEqual(drained.losses.map(\.reason), [.contention])
        XCTAssertEqual(drained.droppedSamples, 8)
        XCTAssertTrue(handoff.drain().losses.isEmpty)
    }

    func testContentionJournalSaturationKeepsBoundsAndSampleCounts() {
        let handoff = AudioChunkHandoff(capacityFrames: 1, lossCapacity: 1)
        handoff.withWriteContentionForTesting {
            DispatchQueue.global().sync {
                Self.write(handoff, at: 800, frames: 2)
                Self.write(handoff, at: 900, frames: 3)
                Self.write(handoff, at: 850, frames: 4)
            }
        }

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 18)
        XCTAssertEqual(drained.losses.map(\.reason), [.contention, .metadataOverflow])
        XCTAssertEqual(drained.losses.map(\.sourceRange), [CaptureFrameRange(800, 802), CaptureFrameRange(850, 903)])
        XCTAssertEqual(drained.losses.map(\.isUncertain), [false, true])
        XCTAssertTrue(drained.chunks.isEmpty)
    }

    func testConcurrentAtomicFallbackKeepsAllCountsAndEnclosesEachLoss() {
        let handoff = AudioChunkHandoff(capacityFrames: 1)
        handoff.withWriteContentionForTesting(blockContentionJournals: true) {
            DispatchQueue.concurrentPerform(iterations: 100) { index in
                Self.write(handoff, at: 1_000 + Int64(index), frames: 2)
            }
        }

        let drained = handoff.drain()
        XCTAssertEqual(drained.droppedSamples, 400)
        XCTAssertTrue(drained.losses.allSatisfy(\.isUncertain))
        XCTAssertTrue(drained.chunks.isEmpty)
        for start in Int64(1_000)..<1_100 {
            XCTAssertTrue(drained.losses.contains { loss in
                guard let range = loss.sourceRange else { return false }
                return range.start <= start && range.end >= start + 2
            })
        }
        XCTAssertTrue(handoff.drain().losses.isEmpty)
    }
#endif

    func testConcurrentWritesAndDrainsAccountForEverySampleOnce() {
        let handoff = AudioChunkHandoff(capacityFrames: 16, descriptorCapacity: 8, lossCapacity: 4)
        let writers = DispatchGroup()
        for worker in 0..<4 {
            DispatchQueue.global().async(group: writers) {
                for index in 0..<500 {
                    Self.write(handoff, at: 20_000 + Int64(worker * 500 + index))
                }
            }
        }

        var count = 0
        repeat {
            let drained = handoff.drain()
            XCTAssertEqual(drained.droppedSamples, drained.losses.reduce(0) { $0 + $1.droppedSamples })
            count += drained.chunks.reduce(drained.droppedSamples) { $0 + $1.samples.count }
        } while writers.wait(timeout: .now() + .milliseconds(1)) == .timedOut
        let last = handoff.drain()
        count += last.chunks.reduce(last.droppedSamples) { $0 + $1.samples.count }
        XCTAssertEqual(count, 4_000)
        XCTAssertTrue(handoff.drain().losses.isEmpty)
    }

    func testConcurrentProducerAndConsumerPreserveEveryChunk() {
        let count = 10_000
        let handoff = AudioChunkHandoff(capacityFrames: count * 2, descriptorCapacity: count)
        let done = DispatchGroup()
        DispatchQueue.global().async(group: done) {
            for index in 0..<count {
                Self.write(handoff, at: 40_000 + Int64(index * 2), frames: 2, value: Float(index))
            }
        }
        var chunks: [AudioSampleChunk] = []
        var dropped = 0
        repeat {
            let result = handoff.drain()
            chunks.append(contentsOf: result.chunks)
            dropped += result.droppedSamples
            XCTAssertFalse(result.losses.contains { $0.reason == .contention })
        } while done.wait(timeout: .now()) == .timedOut
        let last = handoff.drain()
        chunks.append(contentsOf: last.chunks)
        dropped += last.droppedSamples
        XCTAssertEqual(dropped, 0)
        XCTAssertTrue(last.losses.isEmpty)
        XCTAssertEqual(chunks.count, count)
        for (index, chunk) in chunks.enumerated() {
            XCTAssertEqual(chunk.startFrame, 40_000 + Int64(index * 2))
            XCTAssertEqual(chunk.samples, [Float](repeating: Float(index), count: 4))
        }
    }

    func testSmallSPSCBufferWrapsWithPayloadIntegrityAndExactAccounting() {
        let count = 20_000
        let handoff = AudioChunkHandoff(capacityFrames: 8, descriptorCapacity: 4, lossCapacity: 64)
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            for index in 0..<count {
                Self.writePattern(handoff, index: index)
                if index.isMultiple(of: 3) { sched_yield() }
            }
            done.signal()
        }

        var seen = Set<Int>()
        var accepted = 0
        var rejected = 0
        var lastIndex = -1
        while done.wait(timeout: .now()) == .timedOut {
            let drained = handoff.drain()
            rejected += drained.droppedSamples / 4
            for chunk in drained.chunks {
                let index = Int((chunk.startFrame - 100_000) / 2)
                XCTAssertGreaterThan(index, lastIndex)
                XCTAssertTrue(seen.insert(index).inserted)
                XCTAssertEqual(chunk.samples, Self.pattern(index: index))
                lastIndex = index
                accepted += 1
            }
            sched_yield()
        }
        let final = handoff.drain()
        rejected += final.droppedSamples / 4
        for chunk in final.chunks {
            let index = Int((chunk.startFrame - 100_000) / 2)
            XCTAssertGreaterThan(index, lastIndex)
            XCTAssertTrue(seen.insert(index).inserted)
            XCTAssertEqual(chunk.samples, Self.pattern(index: index))
            lastIndex = index
            accepted += 1
        }
        XCTAssertEqual(accepted + rejected, count)
        XCTAssertEqual(seen.count, accepted)
        XCTAssertTrue(handoff.drain().losses.isEmpty)
    }

    private static func writePattern(_ handoff: AudioChunkHandoff, index: Int) {
        pattern(index: index).withUnsafeBufferPointer {
            handoff.write($0, timing: timing(at: 100_000 + Int64(index * 2)))
        }
    }

    private static func pattern(index: Int) -> [Float] {
        [Float(index), -Float(index), Float(index) + 0.25, -Float(index) - 0.25]
    }

    private static func write(_ handoff: AudioChunkHandoff, at frame: Int64,
                              frames: Int = 1, value: Float = 1) {
        [Float](repeating: value, count: frames * 2).withUnsafeBufferPointer {
            handoff.write($0, timing: timing(at: frame))
        }
    }

    private static func timing(at frame: Int64) -> AudioSampleTiming {
        AudioSampleTiming(
            hostTime: AudioConvertNanosToHostTime(UInt64((Double(frame) * 1_000_000_000 / AudioConstants.sampleRate).rounded())),
            sampleTime: nil, sampleRate: AudioConstants.sampleRate, channelsPerFrame: 2
        )
    }
}
