import CoreAudio
import Foundation

struct AudioSampleTiming: Sendable {
    let hostTime: UInt64
    let sampleTime: Double?
    let sampleRate: Double
    let channelsPerFrame: Int
    var hostTimeIsReliable: Bool = true
    var clockScalar: Double? = nil

    static func from(_ timestamp: AudioTimeStamp?, sampleRate: Double,
                     channelsPerFrame: Int = CircularAudioBuffer.channelsPerFrame,
                     fallbackHostTime: UInt64? = nil) -> AudioSampleTiming {
        let hostTime: UInt64
        if let timestamp, timestamp.mFlags.contains(.hostTimeValid), timestamp.mHostTime > 0 {
            hostTime = timestamp.mHostTime
        } else {
            hostTime = fallbackHostTime ?? AudioGetCurrentHostTime()
        }

        let sampleTime = timestamp.flatMap {
            $0.mFlags.contains(.sampleTimeValid) && $0.mSampleTime.isFinite ? $0.mSampleTime : nil
        }

        return AudioSampleTiming(
            hostTime: hostTime,
            sampleTime: sampleTime,
            sampleRate: sampleRate,
            channelsPerFrame: channelsPerFrame,
            hostTimeIsReliable: timestamp.map { $0.mFlags.contains(.hostTimeValid) && $0.mHostTime > 0 } ?? false,
            clockScalar: timestamp.flatMap {
                $0.mFlags.contains(.rateScalarValid) && $0.mRateScalar.isFinite
                    && (0.5...2).contains($0.mRateScalar)
                    ? $0.mRateScalar : nil
            }
        )
    }

    var hostFramePosition: Int64 {
        let nanos = AudioConvertHostTimeToNanos(hostTime)
        let rate = UInt64(AudioConstants.sampleRateInt)
        let seconds = nanos / 1_000_000_000
        let fractional = ((nanos % 1_000_000_000) * rate + 500_000_000) / 1_000_000_000
        let (whole, overflow) = seconds.multipliedReportingOverflow(by: rate)
        let (frames, tooLarge) = whole.addingReportingOverflow(fractional)
        return overflow || tooLarge ? .max : Int64(clamping: frames)
    }

    static func hostTime(atFrame frame: Int64) -> UInt64 {
        let value = UInt64(max(0, frame))
        let rate = UInt64(AudioConstants.sampleRateInt)
        let (seconds, overflow) = (value / rate).multipliedReportingOverflow(by: 1_000_000_000)
        let fraction = ((value % rate) * 1_000_000_000 + rate / 2) / rate
        let (nanos, tooLarge) = seconds.addingReportingOverflow(fraction)
        return overflow || tooLarge ? UInt64.max : AudioConvertNanosToHostTime(nanos)
    }

    func endHostTime(frameCount: Int) -> UInt64 {
        Self.hostTime(atFrame: hostFramePosition + Int64(frameCount))
    }

    func coalescingResampledStart(expectedHostTime: UInt64?, nativeContiguous: Bool) -> AudioSampleTiming {
        guard hostTimeIsReliable, nativeContiguous, let expectedHostTime else { return self }
        let expected = AudioSampleTiming(hostTime: expectedHostTime, sampleTime: sampleTime,
                                         sampleRate: sampleRate, channelsPerFrame: channelsPerFrame,
                                         hostTimeIsReliable: hostTimeIsReliable, clockScalar: clockScalar)
        let currentFrame = hostFramePosition
        let expectedFrame = expected.hostFramePosition
        guard currentFrame >= expectedFrame - 1 && currentFrame <= expectedFrame + 1 else { return self }
        return expected
    }
}

/// Maps a continuous run of native input onto the 48 kHz host frame grid.
/// A converter may retain input for a later callback. Only frames it emits
/// advance the output position, including when a callback emits zero frames.
struct CaptureResamplerTimeline {
    private let sourceRate: Double
    private var nextSampleTime: Double?
    private var nextHostNanos: Double?
    private var startFrame: Int64?
    private var startSampleTime: Double?
    private var inputFrames = 0
    private var outputFrames = 0
    private var latestReliableEndFrame: Int64?
    private var pendingTimingUncertainty = false
    private var outputHostTime: UInt64?
    private var outputClockScalar: Double?
    private var previousOutputFrames = 0
    private var continuousNativeClock = false

    init(sourceRate: Double) {
        self.sourceRate = sourceRate
    }

    /// Returns true if retained converter input must be dropped before this
    /// callback. Compare the native clocks independently so a jump in either
    /// clock cannot be mistaken for converter buffering.
    mutating func beginInput(_ timestamp: AudioTimeStamp, frameCount: Int) -> Bool {
        let fallback = startFrame.map { AudioSampleTiming.hostTime(atFrame: $0 + Int64(outputFrames)) }
        let timing = AudioSampleTiming.from(timestamp, sampleRate: sourceRate, fallbackHostTime: fallback)
        let nanos = Double(AudioConvertHostTimeToNanos(timing.hostTime))
        let rateScalar = timing.clockScalar ?? 1
        // The scalar describes the native clock. The converters themselves
        // produce audio at the nominal rate for each continuous segment.
        let nanosPerInputFrame = 1_000_000_000.0 / sourceRate * rateScalar
        let hostError = timing.hostTimeIsReliable ? nextHostNanos.map { nanos - $0 } : nil
        let sampleError: Double?
        if let sampleTime = timing.sampleTime, let nextSampleTime {
            sampleError = sampleTime - nextSampleTime
        } else {
            sampleError = nil
        }
        let sampleJump = sampleError.map { abs($0) >= 0.5 } ?? false
        let hasContinuousSampleClock = sampleError.map { abs($0) < 0.5 } ?? false
        let hostToleranceNanos = hasContinuousSampleClock
            ? max(2 * nanosPerInputFrame, Double(frameCount) * nanosPerInputFrame * 0.001)
            : nanosPerInputFrame / 2
        let hostJump = hostError.map { abs($0) >= hostToleranceNanos } ?? false
        let hostReliabilityChanged = (nextHostNanos != nil) != timing.hostTimeIsReliable
        let resetConverter = startFrame != nil && (hostJump || sampleJump || hostReliabilityChanged)
        continuousNativeClock = hasContinuousSampleClock && !resetConverter
        if startFrame == nil || resetConverter {
            startFrame = timing.hostFramePosition
            startSampleTime = timing.sampleTime.map { $0 * AudioConstants.sampleRate / sourceRate }
            inputFrames = 0
            outputFrames = 0
        }
        let backlogFrames = Double(inputFrames) * AudioConstants.sampleRate / sourceRate - Double(outputFrames)
        let backlogNanos = Int64((backlogFrames * 1_000_000_000.0 / AudioConstants.sampleRate * rateScalar).rounded())
        if let anchor = Int64(exactly: AudioConvertHostTimeToNanos(timing.hostTime)) {
            let (start, overflow) = anchor.subtractingReportingOverflow(backlogNanos)
            outputHostTime = !overflow && start >= 0 ? AudioConvertNanosToHostTime(UInt64(start)) : nil
        } else {
            outputHostTime = nil
        }
        outputClockScalar = timing.clockScalar
        inputFrames += frameCount
        nextSampleTime = timing.sampleTime.map { $0 + Double(frameCount) }
        nextHostNanos = timing.hostTimeIsReliable ? nanos + Double(frameCount) * nanosPerInputFrame : nil
        // A forward host gap can represent lost samples only if it leaves
        // space on the output grid and accounts for the native sample jump.
        // Carry unresolved timing through calls that emit no output.
        if hostJump || sampleJump {
            let forwardHostGap = hostJump && (hostError ?? 0) > 0
                && latestReliableEndFrame.map { timing.hostFramePosition > $0 } == true
            let missingInputNanos = max(0, sampleError ?? 0) * nanosPerInputFrame
            let explainsSampleLoss = !sampleJump
                || (hostError ?? 0) + hostToleranceNanos >= missingInputNanos
            pendingTimingUncertainty = pendingTimingUncertainty || !forwardHostGap || !explainsSampleLoss
        }
        pendingTimingUncertainty = pendingTimingUncertainty || !timing.hostTimeIsReliable
        return resetConverter
    }

    var pendingOutputFrameCount: Int {
        Int(ceil(Double(inputFrames) * AudioConstants.sampleRate / sourceRate)) - outputFrames
    }

    mutating func emit(frameCount: Int) -> AudioSampleTiming {
        let hostTime = outputHostTime ?? AudioSampleTiming.hostTime(atFrame: startFrame! + Int64(outputFrames))
        let sampleTime = startSampleTime.map { $0 + Double(outputFrames) }
        outputFrames += frameCount
        let currentFrame = AudioSampleTiming(hostTime: hostTime, sampleTime: nil,
            sampleRate: AudioConstants.sampleRate, channelsPerFrame: CircularAudioBuffer.channelsPerFrame).hostFramePosition
        // With no reported scalar, a continuous native sample clock still
        // permits the same bounded drift accepted by beginInput. The drift
        // corrector estimates the actual scalar from successive host times.
        let drift = outputClockScalar.map { abs($0 - 1) } ?? (continuousNativeClock ? 0.001 : 0)
        let allowedRounding = 2 + Int64(ceil(Double(previousOutputFrames) * drift))
        let reliable = !pendingTimingUncertainty && outputHostTime != nil
            && latestReliableEndFrame.map { currentFrame >= $0 - allowedRounding } != false
        pendingTimingUncertainty = false
        if reliable {
            latestReliableEndFrame = currentFrame + Int64(frameCount)
        }
        previousOutputFrames = frameCount
        return AudioSampleTiming(
            hostTime: hostTime,
            sampleTime: sampleTime,
            sampleRate: AudioConstants.sampleRate,
            channelsPerFrame: CircularAudioBuffer.channelsPerFrame,
            hostTimeIsReliable: reliable,
            clockScalar: outputClockScalar
        )
    }

    /// A failed conversion consumes an unknown amount of input. The next
    /// successful block must anchor to its own native timestamp.
    mutating func discardSegment() {
        startFrame = nil
        pendingTimingUncertainty = true
    }
}

struct AudioSampleChunk: Sendable {
    var samples: [Float]
    var timing: AudioSampleTiming

    var frameCount: Int {
        samples.count / max(1, timing.channelsPerFrame)
    }

    var startFrame: Int64 {
        timing.hostFramePosition
    }

    var endFrame: Int64 {
        startFrame + Int64(frameCount)
    }

    func shiftedStart(by frames: Int64) -> AudioSampleChunk {
        var copy = self
        let shiftedHostFrame = startFrame + frames
        copy.timing = AudioSampleTiming(
            hostTime: AudioSampleTiming.hostTime(atFrame: max(0, shiftedHostFrame)),
            sampleTime: timing.sampleTime.map { $0 + Double(frames) },
            sampleRate: timing.sampleRate,
            channelsPerFrame: timing.channelsPerFrame,
            hostTimeIsReliable: timing.hostTimeIsReliable,
            clockScalar: timing.clockScalar
        )
        return copy
    }

    func trimming(before frame: Int64) -> AudioSampleChunk? {
        guard frame > startFrame else { return self }
        guard frame < endFrame else { return nil }
        let dropFrames = Int(frame - startFrame)
        let ch = max(1, timing.channelsPerFrame)
        let dropSamples = min(samples.count, dropFrames * ch)
        var copy = self
        copy.samples = Array(samples.dropFirst(dropSamples))
        copy.timing = AudioSampleTiming(
            hostTime: AudioSampleTiming.hostTime(atFrame: frame),
            sampleTime: timing.sampleTime.map { $0 + Double(dropFrames) },
            sampleRate: timing.sampleRate,
            channelsPerFrame: timing.channelsPerFrame,
            hostTimeIsReliable: timing.hostTimeIsReliable,
            clockScalar: timing.clockScalar
        )
        return copy
    }

    func trimming(after frame: Int64) -> AudioSampleChunk? {
        guard frame < endFrame else { return self }
        guard frame > startFrame else { return nil }
        var copy = self
        copy.samples = Array(samples.prefix(Int(frame - startFrame) * max(1, timing.channelsPerFrame)))
        return copy
    }
}
