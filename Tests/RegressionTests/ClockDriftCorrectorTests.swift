import CoreAudio
import XCTest
@testable import Ripcord

final class ClockDriftCorrectorTests: XCTestCase {
    func testContinuousDriftPreservesTimingAndSignal() {
        for providesScalar in [true, false] {
        for scalar in [0.9998, 1.0002] {
            for frequency in [1_000.0, 8_000.0, 16_000.0] {
                let corrector = ClockDriftCorrector()
                let base: Int64 = 480_000
                var expectedStart: Int64?
                var squaredError = 0.0
                var sampleCount = 0
                for block in 0..<300 {
                    let nativeStart = block * 512
                    let startNanos = UInt64((10_000_000_000.0 + Double(nativeStart) * scalar * 1e9 / 48_000).rounded())
                    let timing = AudioSampleTiming(hostTime: AudioConvertNanosToHostTime(startNanos),
                        sampleTime: Double(nativeStart), sampleRate: 48_000, channelsPerFrame: 2,
                        clockScalar: providesScalar ? scalar : nil)
                    let pcm = (0..<512).flatMap { index -> [Float] in
                        let value = Float(sin(2 * .pi * frequency * Double(nativeStart + index) * scalar / 48_000))
                        return [value, value]
                    }
                    pcm.withUnsafeBufferPointer { input in
                        corrector.process(input, timing: timing) { samples, result in
                            XCTAssertTrue(result.hostTimeIsReliable)
                            if let expectedStart { XCTAssertEqual(result.hostFramePosition, expectedStart) }
                            expectedStart = result.hostFramePosition + Int64(samples.count / 2)
                            for frame in 0..<(samples.count / 2) where block > 0 {
                                let hostFrame = result.hostFramePosition + Int64(frame) - base
                                let ideal = sin(2 * .pi * frequency * Double(hostFrame) / 48_000)
                                let error = Double(samples[frame * 2]) - ideal
                                squaredError += error * error
                                sampleCount += 1
                            }
                        }
                    }
                }
                XCTAssertGreaterThan(sampleCount, 140_000)
                // Without a rate scalar, the first two callbacks estimate it.
                let maximumError = providesScalar ? 0.005 : 0.025
                XCTAssertLessThan(sqrt(squaredError / Double(sampleCount)), maximumError,
                                  "frequency \(frequency), scalar \(scalar), provided \(providesScalar)")
            }
        }
        }
    }

    func testConflictingSampleAndHostClocksAreNotAccepted() {
        let corrector = ClockDriftCorrector()
        let pcm = [Float](repeating: 0.5, count: 1_024)
        let first = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: 480_000),
                                      sampleTime: 0, sampleRate: 48_000, channelsPerFrame: 2)
        let conflicting = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: 480_512),
                                            sampleTime: 1_024, sampleRate: 48_000, channelsPerFrame: 2)
        pcm.withUnsafeBufferPointer { corrector.process($0, timing: first) { _, result in
            XCTAssertTrue(result.hostTimeIsReliable)
        } }
        pcm.withUnsafeBufferPointer { corrector.process($0, timing: conflicting) { _, result in
            XCTAssertFalse(result.hostTimeIsReliable)
        } }
    }

    func testUnlocatedGapIsNotSilentlyCorrected() {
        let corrector = ClockDriftCorrector()
        let pcm = [Float](repeating: 0.5, count: 1_024)
        let first = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: 480_000),
                                      sampleTime: nil, sampleRate: 48_000, channelsPerFrame: 2,
                                      clockScalar: 1)
        let next = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: 480_513),
                                     sampleTime: nil, sampleRate: 48_000, channelsPerFrame: 2,
                                     clockScalar: 1)
        pcm.withUnsafeBufferPointer { corrector.process($0, timing: first) { _, _ in } }
        pcm.withUnsafeBufferPointer { corrector.process($0, timing: next) { _, result in
            XCTAssertFalse(result.hostTimeIsReliable)
        } }
    }

    func testHostTimestampJitterDoesNotModulateSteadyAudio() {
        for providesScalar in [true, false] {
        let corrector = ClockDriftCorrector(), scalar = 1.0002, frequency = 8_000.0
        let base: Int64 = 480_000
        var squaredError = 0.0, sampleCount = 0
        var expectedStart: Int64?
        for block in 0..<300 {
            let nativeStart = block * 512
            let jitter = block.isMultiple(of: 2) ? -0.2 : 0.2
            let nanos = UInt64((10_000_000_000.0 + (Double(nativeStart) * scalar + jitter) * 1e9 / 48_000).rounded())
            let timing = AudioSampleTiming(hostTime: AudioConvertNanosToHostTime(nanos),
                sampleTime: Double(nativeStart), sampleRate: 48_000, channelsPerFrame: 2,
                clockScalar: providesScalar ? scalar : nil)
            let pcm = (0..<512).flatMap { index -> [Float] in
                let value = Float(sin(2 * .pi * frequency * Double(nativeStart + index) * scalar / 48_000))
                return [value, value]
            }
            pcm.withUnsafeBufferPointer { input in
                corrector.process(input, timing: timing) { samples, result in
                    XCTAssertTrue(result.hostTimeIsReliable)
                    if let expectedStart { XCTAssertEqual(result.hostFramePosition, expectedStart) }
                    expectedStart = result.hostFramePosition + Int64(samples.count / 2)
                    if block > 200 {
                        for frame in 0..<(samples.count / 2) {
                            let hostFrame = result.hostFramePosition + Int64(frame) - base
                            let ideal = sin(2 * .pi * frequency * Double(hostFrame) / 48_000)
                            let error = Double(samples[frame * 2]) - ideal
                            squaredError += error * error
                            sampleCount += 1
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(sampleCount, 40_000)
        XCTAssertLessThan(sqrt(squaredError / Double(sampleCount)), 0.01)
        }
    }
}
