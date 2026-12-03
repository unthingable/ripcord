import CoreAudio
import Foundation

/// Maps a continuous canonical-rate stream to the host clock. The input is
/// already at 48 kHz; only the small device-clock difference is corrected.
/// The bounded filter history prevents discontinuities at callback boundaries.
final class ClockDriftCorrector {
    private static let radius = 16
    private static let phases = 1024
    private static let coefficients: [Float] = {
        var table = [Float](repeating: 0, count: phases * radius * 2)
        for phase in 0..<phases {
            let fraction = Double(phase) / Double(phases)
            var sum = 0.0
            for tap in 0..<(radius * 2) {
                let x = Double(tap - radius + 1) - fraction
                let angle = Double.pi * x / Double(radius)
                let window = 0.42 + 0.5 * cos(angle) + 0.08 * cos(2 * angle)
                let sinc = x == 0 ? 1 : sin(Double.pi * x) / (Double.pi * x)
                let value = sinc * window
                table[phase * radius * 2 + tap] = Float(value)
                sum += value
            }
            for tap in 0..<(radius * 2) { table[phase * radius * 2 + tap] /= Float(sum) }
        }
        return table
    }()

    private var previous = [Float](repeating: 0, count: radius * 4)
    private var previousCount = 0
    private var previousSampleEnd: Double?
    private var previousStart: (frame: Int64, fraction: Double)?
    private var previousMeasuredStart: (frame: Int64, fraction: Double)?
    private var hasEstimatedScalar = false
    private var intervalTimes = [Double](repeating: 0, count: 32)
    private var intervalFrames = [Double](repeating: 0, count: 32)
    private var intervalIndex = 0
    private var intervalCount = 0
    private var intervalTimeSum = 0.0
    private var intervalFrameSum = 0.0
    private var previousFrames = 0
    private var previousScalar = 1.0
    private var nextFrame: Int64?
    private var outputOriginFrame: Int64?
    private var outputOriginSample: Double?
    private var input = [Float](repeating: 0, count: 65_536)
    private var output = [Float](repeating: 0, count: 65_536)

    init() { _ = Self.coefficients }

    func process(_ samples: UnsafeBufferPointer<Float>, timing: AudioSampleTiming,
                 callback: ((UnsafeBufferPointer<Float>, AudioSampleTiming) -> Void)?) {
        let frames = samples.count / 2
        guard frames > 0 else { return }
        guard timing.hostTimeIsReliable, timing.channelsPerFrame == 2,
              samples.count + previous.count <= input.count,
              Double(frames) * 1.005 + Double(Self.radius * 2) < Double(output.count / 2) else {
            reset()
            var uncertain = timing
            uncertain.hostTimeIsReliable = false
            callback?(samples, uncertain)
            return
        }

        let measuredStart = Self.position(timing.hostTime)
        let elapsed = previousStart.map { Double(measuredStart.frame - $0.frame) + measuredStart.fraction - $0.fraction }
        let sampleDelta = timing.sampleTime.flatMap { current in previousSampleEnd.map { current - $0 } }
        let expected = Double(previousFrames) * previousScalar
        if previousStart != nil, sampleDelta == nil,
           let elapsed, abs(elapsed - expected) > 0.5 {
            // Without a sample clock, a larger jump could be an actual drop;
            // do not silently interpolate over it.
            reset()
            var uncertain = timing
            uncertain.hostTimeIsReliable = false
            callback?(samples, uncertain)
            return
        }
        let closeHostTime = elapsed.map { abs($0 - expected) <= max(8, expected * 0.003) } ?? true
        let hostGap = elapsed.map { $0 - expected }
        let explainedGap = sampleDelta.map { missing in
            missing >= 0.5 && (hostGap ?? 0) >= max(0.5, missing - 1)
        } ?? false
        if let sampleDelta, abs(sampleDelta) >= 0.5, closeHostTime, !explainedGap {
            reset()
            var uncertain = timing
            uncertain.hostTimeIsReliable = false
            callback?(samples, uncertain)
            return
        }
        let contiguous = previousStart != nil && closeHostTime && (sampleDelta.map { abs($0) < 0.5 } ?? true)
        if !contiguous {
            hasEstimatedScalar = false
            intervalIndex = 0; intervalCount = 0; intervalTimeSum = 0; intervalFrameSum = 0
        }
        let measuredElapsed = previousMeasuredStart.map {
            Double(measuredStart.frame - $0.frame) + measuredStart.fraction - $0.fraction
        }
        if contiguous, let measuredElapsed, previousFrames > 0 {
            if intervalCount == intervalTimes.count {
                intervalTimeSum -= intervalTimes[intervalIndex]
                intervalFrameSum -= intervalFrames[intervalIndex]
            } else {
                intervalCount += 1
            }
            intervalTimes[intervalIndex] = measuredElapsed
            intervalFrames[intervalIndex] = Double(previousFrames)
            intervalTimeSum += measuredElapsed
            intervalFrameSum += Double(previousFrames)
            intervalIndex = (intervalIndex + 1) % intervalTimes.count
        }
        let inferred = intervalCount >= 2 && intervalFrameSum > 0 ? intervalTimeSum / intervalFrameSum : nil
        let firstEstimate = timing.clockScalar == nil && inferred != nil && !hasEstimatedScalar
        let scalar = timing.clockScalar ?? inferred.map {
            hasEstimatedScalar ? previousScalar + ($0 - previousScalar) * 0.1 : $0
        } ?? 1
        if inferred != nil { hasEstimatedScalar = true }
        var start = measuredStart
        if contiguous, let previousStart {
            // Preserve sample-clock continuity and follow host-clock changes
            // gradually instead of turning timestamp jitter into audio jitter.
            let priorScalar = firstEstimate ? scalar : previousScalar
            let predicted = Self.advance(previousStart, by: Double(previousFrames) * priorScalar)
            let phaseError = Double(measuredStart.frame - predicted.frame) + measuredStart.fraction - predicted.fraction
            let maximumAdjustment = firstEstimate ? 2.0 : 0.01
            let gain = firstEstimate ? 1.0 : 0.02
            start = Self.advance(predicted, by: max(-maximumAdjustment, min(maximumAdjustment, phaseError * gain)))
        }
        if !contiguous {
            previousCount = 0
            nextFrame = start.frame + (start.fraction > 0 ? 1 : 0)
            outputOriginFrame = nextFrame
            outputOriginSample = timing.sampleTime
        }

        guard scalar.isFinite, (0.995...1.005).contains(scalar) else {
            reset()
            var uncertain = timing
            uncertain.hostTimeIsReliable = false
            callback?(samples, uncertain)
            return
        }
        let prefix = previousCount
        input.withUnsafeMutableBufferPointer { destination in
            previous.withUnsafeBufferPointer { source in
                if prefix > 0 { destination.baseAddress!.update(from: source.baseAddress!, count: prefix * 2) }
            }
            destination.baseAddress!.advanced(by: prefix * 2).update(from: samples.baseAddress!, count: frames * 2)
        }

        let outputStart = nextFrame!
        let firstPosition = (Double(outputStart - start.frame) - start.fraction) / scalar
        if Int(floor(firstPosition)) < -prefix {
            reset()
            var uncertain = timing
            uncertain.hostTimeIsReliable = false
            callback?(samples, uncertain)
            return
        }
        var frame = outputStart
        var count = 0
        while count * 2 + 1 < output.count {
            let position = (Double(frame - start.frame) - start.fraction) / scalar
            let index = Int(floor(position))
            guard index + Self.radius < frames else { break }
            guard index >= -prefix else { break }
            let fraction = position - Double(index)
            let phase = min(Self.phases - 1, Int(fraction * Double(Self.phases)))
            let kernel = phase * Self.radius * 2
            var left: Float = 0, right: Float = 0
            for tap in 0..<(Self.radius * 2) {
                let source = max(0, min(prefix + frames - 1, prefix + index - Self.radius + 1 + tap))
                let weight = Self.coefficients[kernel + tap]
                left += input[source * 2] * weight
                right += input[source * 2 + 1] * weight
            }
            output[count * 2] = left
            output[count * 2 + 1] = right
            count += 1
            frame += 1
        }
        nextFrame = frame
        let keep = min(Self.radius * 2, prefix + frames)
        let first = prefix + frames - keep
        for index in 0..<(keep * 2) { previous[index] = input[first * 2 + index] }
        previousCount = keep
        previousStart = start
        previousMeasuredStart = measuredStart
        previousFrames = frames
        previousSampleEnd = timing.sampleTime.map { $0 + Double(frames) }
        previousScalar = scalar
        guard count > 0 else { return }
        let outputSample = outputOriginSample.flatMap { origin in
            outputOriginFrame.map { origin + Double(outputStart - $0) }
        }
        let result = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: outputStart),
                                       sampleTime: outputSample, sampleRate: AudioConstants.sampleRate,
                                       channelsPerFrame: 2, hostTimeIsReliable: true)
        output.withUnsafeBufferPointer { callback?(UnsafeBufferPointer(start: $0.baseAddress, count: count * 2), result) }
    }

    private func reset() {
        previousCount = 0
        previousSampleEnd = nil
        previousStart = nil
        previousMeasuredStart = nil
        hasEstimatedScalar = false
        intervalIndex = 0; intervalCount = 0; intervalTimeSum = 0; intervalFrameSum = 0
        previousFrames = 0
        previousScalar = 1
        nextFrame = nil
        outputOriginFrame = nil
        outputOriginSample = nil
    }

    private static func position(_ hostTime: UInt64) -> (frame: Int64, fraction: Double) {
        let nanos = AudioConvertHostTimeToNanos(hostTime)
        let part = (nanos % 1_000_000_000) * UInt64(AudioConstants.sampleRateInt)
        let frame = (nanos / 1_000_000_000) * UInt64(AudioConstants.sampleRateInt) + part / 1_000_000_000
        return (Int64(clamping: frame), Double(part % 1_000_000_000) / 1_000_000_000)
    }

    private static func advance(_ position: (frame: Int64, fraction: Double), by frames: Double)
        -> (frame: Int64, fraction: Double) {
        let value = position.fraction + frames
        let whole = floor(value)
        return (position.frame + Int64(whole), value - whole)
    }
}
