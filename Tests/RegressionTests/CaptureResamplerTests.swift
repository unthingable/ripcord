import AVFoundation
import CoreAudio
import XCTest
@testable import Ripcord

final class CaptureResamplerTests: XCTestCase {
    private let nativeRate = 44_100.0
    // Close to a 48 kHz frame rounding boundary.
    private let baseNanos: UInt64 = 20_000_010_200
    private let baseSampleTime = 18_375.0
    private typealias Output = (UnsafeBufferPointer<Float>, AudioSampleTiming) -> Void

    private enum Source: CaseIterable {
        case mic
        case system

        func makeResampler(rate: Double) throws -> (UnsafeBufferPointer<Float>, AudioTimeStamp, Output?) -> Void {
            switch self {
            case .mic:
                var resampler = MicrophoneCapture.Resampler(sourceRate: rate)
                return { resampler.process($0, inputTime: $1, callback: $2) }
            case .system:
                let resampler = try SystemAudioCapture.Resampler(sourceRate: rate)
                return { resampler.process($0, inputTime: $1, callback: $2) }
            }
        }
    }

    func testContinuous44100CaptureAcrossThousandsOfCallbacks() throws {
        for source in Source.allCases {
            let fixedWindows = try replay(source, sizes: [512], blocks: 5_000)
            for samples in fixedWindows {
                for format in AudioOutputFormat.allCases {
                    try checkEncodedAudio(samples, format: format)
                }
            }
            let variableWindows = try replay(
                source, sizes: [1, 2, 7, 17, 29, 127, 263, 383, 512, 769, 1024, 63, 511], blocks: 6_000
            )
            for samples in variableWindows {
                for format in AudioOutputFormat.allCases {
                    try checkEncodedAudio(samples, format: format)
                }
            }
        }
    }

    func testForwardJumpRetainsTheGapAndRestartsEachConverter() throws {
        for source in Source.allCases {
            let process = try source.makeResampler(rate: nativeRate)
            let fresh = try source.makeResampler(rate: nativeRate)
            let first = try XCTUnwrap(feed(process, at: timestamp(0), signal: -0.75))
            let raw = timestamp(513)
            let next = try XCTUnwrap(feed(process, at: raw, signal: 0.3))
            let freshNext = try XCTUnwrap(feed(fresh, at: raw, signal: 0.3))
            XCTAssertTrue(next.timing.hostTimeIsReliable, "\(source)")
            XCTAssertEqual(next.startFrame, hostFrame(raw), "\(source)")
            XCTAssertGreaterThan(next.startFrame, first.endFrame, "\(source)")
            XCTAssertEqual(next.samples, freshNext.samples, "\(source)")
            let followUp = try XCTUnwrap(feed(process, at: timestamp(1025), signal: 0.3))
            XCTAssertEqual(followUp.startFrame, next.endFrame, "\(source)")
            XCTAssertTrue(followUp.timing.hostTimeIsReliable, "\(source)")
        }
    }

    func testSampleClockConflictSurvivesAZeroOutputCallback() throws {
        for source in Source.allCases {
            let process = try source.makeResampler(rate: nativeRate)
            _ = try XCTUnwrap(feed(process, at: timestamp(0)))
            XCTAssertNil(feed(process, at: timestamp(512, sampleOffset: 1), frameCount: 1), "\(source)")
            let uncertain = try XCTUnwrap(feed(process, at: timestamp(513, sampleOffset: 1)))
            XCTAssertFalse(uncertain.timing.hostTimeIsReliable, "\(source)")
            let recovered = try XCTUnwrap(feed(process, at: timestamp(1025, sampleOffset: 1)))
            XCTAssertTrue(recovered.timing.hostTimeIsReliable, "\(source)")
            XCTAssertEqual(recovered.startFrame, uncertain.endFrame, "\(source)")
        }
    }

    func testBackwardJumpAndMissingHostTimeHaveUncertainPlacement() throws {
        for source in Source.allCases {
            let process = try source.makeResampler(rate: nativeRate)
            let first = try XCTUnwrap(feed(process, at: timestamp(0)))
            let second = try XCTUnwrap(feed(process, at: timestamp(512)))
            let backwards = try XCTUnwrap(feed(process, at: timestamp(400, sampleOffset: 624)))
            XCTAssertEqual(backwards.startFrame, hostFrame(timestamp(400)), "\(source)")
            XCTAssertLessThan(backwards.startFrame, second.endFrame, "\(source)")
            XCTAssertFalse(backwards.timing.hostTimeIsReliable, "\(source)")
            let overlap = try XCTUnwrap(feed(process, at: timestamp(912, sampleOffset: 624)))
            XCTAssertLessThan(overlap.startFrame, second.endFrame, "\(source)")
            XCTAssertFalse(overlap.timing.hostTimeIsReliable, "\(source)")
            let recovered = try XCTUnwrap(feed(process, at: timestamp(1424, sampleOffset: 624)))
            XCTAssertTrue(recovered.timing.hostTimeIsReliable, "\(source)")
            XCTAssertEqual(recovered.startFrame, overlap.endFrame, "\(source)")

            var missingHost = timestamp(1936, sampleOffset: 624)
            missingHost.mFlags.remove(.hostTimeValid)
            let unreliable = try XCTUnwrap(feed(process, at: missingHost))
            // The correction filter retains a short lookahead; it must not
            // guess its placement when the next timestamp is unreliable.
            XCTAssertGreaterThanOrEqual(unreliable.startFrame, recovered.endFrame, "\(source)")
            XCTAssertLessThanOrEqual(unreliable.startFrame - recovered.endFrame, 32, "\(source)")
            XCTAssertFalse(unreliable.timing.hostTimeIsReliable, "\(source)")
            let trusted = try XCTUnwrap(feed(process, at: timestamp(2448, sampleOffset: 624)))
            XCTAssertTrue(trusted.timing.hostTimeIsReliable, "\(source)")
            XCTAssertEqual(trusted.startFrame, hostFrame(timestamp(2448)), "\(source)")
            XCTAssertEqual(second.startFrame, first.endFrame, "\(source)")
        }
    }

    func testNativeRateScalarKeepsContinuousCallbacksInOneSegment() throws {
        for source in Source.allCases {
            let process = try source.makeResampler(rate: nativeRate)
            let size = 8_192
            let scalar = 1.0002
            let first = try XCTUnwrap(feed(process, at: timestamp(0, rateScalar: scalar), frameCount: size))
            let second = try XCTUnwrap(feed(process, at: timestamp(size, rateScalar: scalar), frameCount: size))
            let third = try XCTUnwrap(feed(process, at: timestamp(2 * size, rateScalar: scalar), frameCount: size))
            XCTAssertEqual(second.startFrame, first.endFrame, "\(source)")
            XCTAssertEqual(third.startFrame, second.endFrame, "\(source)")
            XCTAssertTrue(second.timing.hostTimeIsReliable && third.timing.hostTimeIsReliable, "\(source)")
        }
    }

    func testContinuousDriftWithoutRateScalar() throws {
        for source in Source.allCases {
            for (rate, size) in [(44_100.0, 8_192), (16_000.0, 2_048)] {
                for scalar in [0.9996, 1.0004] {
                    let process = try source.makeResampler(rate: rate)
                    var previousEnd: Int64?
                    for block in 0..<10 {
                        var time = AudioTimeStamp()
                        time.mFlags = [.hostTimeValid, .sampleTimeValid]
                        let offset = block * size
                        time.mHostTime = AudioConvertNanosToHostTime(baseNanos + UInt64(
                            (Double(offset) * 1_000_000_000 / rate * scalar).rounded()))
                        time.mSampleTime = baseSampleTime + Double(offset)
                        let chunk = try XCTUnwrap(feed(process, at: time, frameCount: size))
                        XCTAssertTrue(chunk.timing.hostTimeIsReliable, "\(source), \(rate), \(scalar), block \(block)")
                        if let previousEnd { XCTAssertEqual(chunk.startFrame, previousEnd) }
                        previousEnd = chunk.endFrame
                    }
                }
            }
        }
    }

    private func replay(_ source: Source, sizes: [Int], blocks: Int) throws -> [[Float]] {
        let process = try source.makeResampler(rate: nativeRate)
        let first = hostFrame(timestamp(0))
        let firstOffset = Double(baseNanos % 1_000_000_000) * AudioConstants.sampleRate / 1_000_000_000
            - Double(first % Int64(AudioConstants.sampleRateInt))
        var firstOutput: Int64?
        var nativeFrame = 0
        var emittedFrames = 0
        var maximumSignalError: Float = 0
        var windows = [[Float](), [Float]()]
        let windowRanges = [3_840..<27_840, 181_440..<205_440]
        var input = [Float](repeating: 0, count: 2 * (sizes.max() ?? 0))
        for block in 0..<blocks {
            let size = sizes[block % sizes.count]
            for frame in 0..<size {
                let time = Double(nativeFrame + frame) / nativeRate
                input[frame * 2] = left(time)
                input[frame * 2 + 1] = right(time)
            }
            input.withUnsafeBufferPointer { ptr in
                process(UnsafeBufferPointer(start: ptr.baseAddress, count: size * 2), timestamp(nativeFrame)) {
                    [self] samples, timing in
                    if firstOutput == nil {
                        firstOutput = timing.hostFramePosition
                        XCTAssertLessThanOrEqual(abs(timing.hostFramePosition - first), 1, "\(source)")
                    }
                    XCTAssertEqual(timing.hostFramePosition, firstOutput! + Int64(emittedFrames), "\(source) block \(block)")
                    XCTAssertTrue(timing.hostTimeIsReliable, "\(source) block \(block)")
                    XCTAssertEqual(timing.sampleTime, baseSampleTime * AudioConstants.sampleRate / nativeRate
                        + Double(emittedFrames), "\(source) block \(block)")
                    let frames = samples.count / 2
                    for frame in [0, frames / 2, frames - 1] where emittedFrames + frame >= 64 {
                        let time = (Double(timing.hostFramePosition - first + Int64(frame)) - firstOffset)
                            / AudioConstants.sampleRate
                        maximumSignalError = max(maximumSignalError, abs(samples[frame * 2] - left(time)),
                                                 abs(samples[frame * 2 + 1] - right(time)))
                    }
                    for (index, window) in windowRanges.enumerated() {
                        let start = max(window.lowerBound, emittedFrames)
                        let end = min(window.upperBound, emittedFrames + frames)
                        if start < end {
                            windows[index].append(contentsOf: samples[(start - emittedFrames) * 2..<(end - emittedFrames) * 2])
                        }
                    }
                    emittedFrames += frames
                }
            }
            nativeFrame += size
        }
        let unproduced = Int(ceil(Double(nativeFrame) * AudioConstants.sampleRate / nativeRate)) - emittedFrames
        XCTAssertTrue((0...64).contains(unproduced), "\(source) retained \(unproduced) output frames")
        XCTAssertLessThan(maximumSignalError, 0.012, "\(source)")
        XCTAssertEqual(windows.map(\.count), windowRanges.map { $0.count * 2 }, "\(source)")
        return windows
    }

    private func timestamp(_ offset: Int, sampleOffset: Int = 0, rateScalar: Double = 1) -> AudioTimeStamp {
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = [.hostTimeValid, .sampleTimeValid, .rateScalarValid]
        timestamp.mHostTime = AudioConvertNanosToHostTime(
            baseNanos + UInt64((Double(offset) * 1_000_000_000.0 / nativeRate * rateScalar).rounded())
        )
        timestamp.mSampleTime = baseSampleTime + Double(offset + sampleOffset)
        timestamp.mRateScalar = rateScalar
        return timestamp
    }

    private func hostFrame(_ timestamp: AudioTimeStamp) -> Int64 {
        AudioSampleTiming.from(timestamp, sampleRate: nativeRate).hostFramePosition
    }

    private func feed(
        _ process: (UnsafeBufferPointer<Float>, AudioTimeStamp, Output?) -> Void,
        at timestamp: AudioTimeStamp,
        frameCount: Int = 512,
        signal: Float = 0.3
    ) -> AudioSampleChunk? {
        var chunk: AudioSampleChunk?
        [Float](repeating: signal, count: frameCount * 2).withUnsafeBufferPointer { input in
            process(input, timestamp) { output, timing in
                chunk = AudioSampleChunk(samples: Array(output), timing: timing)
            }
        }
        return chunk
    }

    private func left(_ time: Double) -> Float { 0.60 * Float(sin(2 * .pi * 440 * time)) }
    private func right(_ time: Double) -> Float { 0.35 * Float(sin(2 * .pi * 1067 * time + 0.5)) }

    private func checkEncodedAudio(_ samples: [Float], format: AudioOutputFormat) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("audio").appendingPathExtension(format.fileExtension)
        let writer = AudioFileWriter(url: url, format: format, quality: .high)
        try writer.open()
        try writer.append(samples: samples)
        _ = try writer.finalize()

        let decoded = try AVAudioFile(forReading: url)
        let expectedFrames = Double(samples.count / 2) * decoded.processingFormat.sampleRate / AudioConstants.sampleRate
        XCTAssertEqual(Double(decoded.length), expectedFrames, accuracy: 1, "\(format)")
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: decoded.processingFormat,
                                                frameCapacity: AVAudioFrameCount(decoded.length)))
        try decoded.read(into: pcm)
        let channels = try XCTUnwrap(pcm.floatChannelData)
        let stride = AudioConstants.sampleRate / decoded.processingFormat.sampleRate
        for channel in 0..<2 {
            var referencePower: Float = 0
            var errorPower: Float = 0
            // Skip the finite-file encoder/decoder edge transients.
            for frame in 512..<(Int(pcm.frameLength) - 512) {
                let reference = samples[Int(Double(frame) * stride) * 2 + channel]
                let error = reference - channels[channel][frame]
                referencePower += reference * reference
                errorPower += error * error
            }
            XCTAssertGreaterThan(referencePower, 0)
            XCTAssertLessThan(sqrt(errorPower / referencePower), 0.04, "\(format) channel \(channel)")
        }
    }
}
