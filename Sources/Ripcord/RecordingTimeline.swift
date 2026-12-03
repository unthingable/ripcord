import Foundation

struct SourceOutputSpan: Equatable, Sendable {
    let source: CaptureFrameRange
    let outputStart: CaptureFrame

    var outputEnd: CaptureFrame { outputStart + CaptureFrame(source.count) }
}

struct RecordingSelectionTimeline: Equatable, Sendable {
    struct PauseEdit: Equatable, Sendable {
        var out: CaptureFrame
        var `in`: CaptureFrame
        var inPinnedToNow: Bool
        let minimumOut: CaptureFrame
        let commandFrame: CaptureFrame
        var explicitOutStart: CaptureFrame?
        var outWasEdited = false
    }

    private(set) var ranges: [CaptureFrameRange] = []
    private(set) var liveRange: CaptureFrameRange?
    private(set) var pauseEdit: PauseEdit?
    // Keep pre-roll and audio explicitly picked up inside a manual pause.
    // Silence detection applies only to time spent recording live.
    private var unfiltered: [CaptureFrameRange] = []

    mutating func start(with initial: CaptureFrameRange) {
        ranges = []
        liveRange = initial
        pauseEdit = nil
        unfiltered = initial.isEmpty ? [] : [initial]
    }

    mutating func extendLive(to frame: CaptureFrame) {
        guard var liveRange else { return }
        liveRange.end = max(liveRange.end, frame)
        self.liveRange = liveRange
    }

    mutating func rebaseEmptyLive(at frame: CaptureFrame) {
        guard ranges.isEmpty, let liveRange, liveRange.isEmpty else { return }
        let start = max(liveRange.start, frame)
        self.liveRange = CaptureFrameRange(start, start)
    }

    mutating func closeLive(at frame: CaptureFrame) {
        extendLive(to: frame)
        if let liveRange, !liveRange.isEmpty {
            ranges.append(liveRange)
            ranges = Self.coalesced(ranges)
        }
        liveRange = nil
    }

    mutating func beginLive(at frame: CaptureFrame) {
        guard liveRange == nil, pauseEdit == nil else { return }
        liveRange = CaptureFrameRange(frame, frame)
    }

    mutating func pause(at frame: CaptureFrame) {
        if var liveRange, liveRange.end > frame {
            liveRange.end = max(liveRange.start, frame)
            self.liveRange = liveRange
        }
        closeLive(at: frame)
        pauseEdit = PauseEdit(
            out: ranges.last?.end ?? frame,
            in: frame,
            inPinnedToNow: true,
            minimumOut: ranges.last?.start ?? frame,
            commandFrame: frame
        )
    }

    mutating func updatePause(out: CaptureFrame? = nil, in newIn: CaptureFrame? = nil,
                              now: CaptureFrame, visible: CaptureFrameRange,
                              committedThrough: CaptureFrame? = nil, displayedOut: CaptureFrame? = nil) {
        guard var pauseEdit else { return }
        guard committedThrough.map({ now >= $0 }) ?? true else { return }
        if pauseEdit.inPinnedToNow { pauseEdit.in = max(now, pauseEdit.commandFrame, pauseEdit.out) }
        let editableStart = max(visible.start, committedThrough ?? visible.start)
        var minimumIn = displayedOut ?? pauseEdit.out
        if let out, pauseEdit.out >= editableStart {
            let oldOut = minimumIn
            pauseEdit.out = max(
                max(editableStart, pauseEdit.minimumOut),
                min(out, pauseEdit.in)
            )
            if pauseEdit.out > oldOut {
                let keepFrom = min(pauseEdit.explicitOutStart ?? oldOut, oldOut)
                pauseEdit.explicitOutStart = max(keepFrom, editableStart, pauseEdit.minimumOut)
            } else if let start = pauseEdit.explicitOutStart {
                pauseEdit.explicitOutStart = min(start, pauseEdit.out)
            }
            pauseEdit.outWasEdited = true
            minimumIn = pauseEdit.out
        }
        if let newIn, pauseEdit.in >= editableStart, now >= max(minimumIn, editableStart) {
            pauseEdit.inPinnedToNow = false
            pauseEdit.in = min(now, max(newIn, minimumIn, editableStart))
        }
        self.pauseEdit = pauseEdit
    }

    mutating func advancePaused(to now: CaptureFrame) {
        guard var pauseEdit else { return }
        if pauseEdit.inPinnedToNow { pauseEdit.in = max(now, pauseEdit.commandFrame, pauseEdit.out) }
        self.pauseEdit = pauseEdit
    }

    mutating func resume(at frame: CaptureFrame) {
        guard pauseEdit != nil else { return }
        unfiltered = unfilteredRanges(at: frame)
        ranges = selectedRanges(at: frame)
        self.pauseEdit = nil
        liveRange = CaptureFrameRange(frame, frame)
    }

    mutating func stop(at frame: CaptureFrame) {
        if pauseEdit != nil {
            unfiltered = unfilteredRanges(at: frame)
            ranges = selectedRanges(at: frame)
            self.pauseEdit = nil
        } else {
            closeLive(at: frame)
        }
        ranges = ranges.compactMap { range in
            guard range.start < frame else { return nil }
            return CaptureFrameRange(range.start, min(range.end, frame))
        }
        liveRange = nil
    }

    func selectedRanges(at now: CaptureFrame) -> [CaptureFrameRange] {
        var result = ranges
        if let liveRange, !liveRange.isEmpty {
            result.append(liveRange)
        }
        guard var pauseEdit else { return Self.coalesced(result) }
        if pauseEdit.inPinnedToNow { pauseEdit.in = now }

        if !result.isEmpty {
            result[result.count - 1].end = max(
                result[result.count - 1].start,
                pauseEdit.out
            )
            if result[result.count - 1].isEmpty { result.removeLast() }
        }
        if pauseEdit.in < now {
            result.append(CaptureFrameRange(pauseEdit.in, now))
        }
        return Self.coalesced(result)
    }

    func outputSpans(at now: CaptureFrame) -> [SourceOutputSpan] {
        var output: CaptureFrame = 0
        return selectedRanges(at: now).map { range in
            defer { output += CaptureFrame(range.count) }
            return SourceOutputSpan(source: range, outputStart: output)
        }
    }

    func selectedSlices(from cursor: CaptureFrame, to cutoff: CaptureFrame,
                        at now: CaptureFrame) -> [CaptureFrameRange] {
        guard cutoff > cursor else { return [] }
        return selectedRanges(at: now).compactMap { selected in
            let start = max(cursor, selected.start)
            let end = min(cutoff, selected.end)
            return end > start ? CaptureFrameRange(start, end) : nil
        }
    }

    struct Slice: Equatable {
        let range: CaptureFrameRange
        let detectSilence: Bool
    }

    func recordingSlices(from cursor: CaptureFrame, to cutoff: CaptureFrame, at now: CaptureFrame) -> [Slice] {
        let keep = unfilteredRanges(at: now)
        var result: [Slice] = []
        for selected in selectedSlices(from: cursor, to: cutoff, at: now) {
            var start = selected.start
            for interval in keep where interval.end > start && interval.start < selected.end {
                if start < interval.start {
                    result.append(Slice(range: CaptureFrameRange(start, interval.start), detectSilence: true))
                }
                let end = min(interval.end, selected.end)
                result.append(Slice(range: CaptureFrameRange(max(start, interval.start), end), detectSilence: false))
                start = end
            }
            if start < selected.end {
                result.append(Slice(range: CaptureFrameRange(start, selected.end), detectSilence: true))
            }
        }
        return result
    }

    private func unfilteredRanges(at now: CaptureFrame) -> [CaptureFrameRange] {
        guard let pauseEdit else { return unfiltered }
        var keep = unfiltered
        if let start = pauseEdit.explicitOutStart, start < pauseEdit.out {
            keep.append(CaptureFrameRange(start, pauseEdit.out))
        }
        let pickup = pauseEdit.inPinnedToNow ? pauseEdit.commandFrame : min(pauseEdit.commandFrame, pauseEdit.in)
        if now > pickup { keep.append(CaptureFrameRange(pickup, now)) }
        return Self.coalesced(keep)
    }

    /// Append in capture order without joining ranges across a cut.
    static func append(_ range: CaptureFrameRange, to ranges: inout [CaptureFrameRange]) {
        guard !range.isEmpty else { return }
        if ranges.last?.end == range.start {
            ranges[ranges.count - 1].end = range.end
        } else {
            ranges.append(range)
        }
    }

    static func coalesced(_ input: [CaptureFrameRange]) -> [CaptureFrameRange] {
        let sorted = input.filter { !$0.isEmpty }.sorted { $0.start < $1.start }
        var result: [CaptureFrameRange] = []
        for range in sorted {
            if let last = result.last, range.start <= last.end {
                result[result.count - 1].end = max(last.end, range.end)
            } else {
                result.append(range)
            }
        }
        return result
    }
}

/// Both the waveform and the encoder use this filter on fully covered, aligned
/// source PCM. Consecutive quiet frames count once, independent of callback size,
/// delivery order, or the number of enabled inputs.
struct RecordingSilenceFilter {
    let threshold: Float
    let timeoutFrames: Int
    private var quietFrames = 0
    var isPaused: Bool { quietFrames >= timeoutFrames }

    init(threshold: Float, timeoutFrames: Int) {
        self.threshold = threshold
        self.timeoutFrames = max(1, timeoutFrames)
    }

    mutating func keptRanges(in range: CaptureFrameRange, system: [Float], mic: [Float]) -> [CaptureFrameRange] {
        var result: [CaptureFrameRange] = []
        var keptStart: CaptureFrame?
        for frame in 0..<range.count {
            let i = frame * CircularAudioBuffer.channelsPerFrame
            let quiet = abs(system[i]) < threshold && abs(system[i + 1]) < threshold
                && abs(mic[i]) < threshold && abs(mic[i + 1]) < threshold
            let keep = !quiet || !isPaused
            quietFrames = quiet ? min(timeoutFrames, quietFrames + 1) : 0
            let at = range.start + CaptureFrame(frame)
            if keep {
                if keptStart == nil { keptStart = at }
            } else if let start = keptStart {
                result.append(CaptureFrameRange(start, at))
                keptStart = nil
            }
        }
        if let start = keptStart { result.append(CaptureFrameRange(start, range.end)) }
        return result
    }
}

struct FinalizedRecordingDescriptor: Sendable {
    struct Fingerprint: Equatable, Sendable {
        let size: UInt64
        let modificationDate: Date
        var device: Int64 = 0
        var inode: UInt64 = 0
        var changeSeconds: Int64 = 0
        var changeNanoseconds: Int64 = 0
    }

    var recording: RecordingInfo
    let spans: [SourceOutputSpan]
    let split: Bool
    let format: AudioOutputFormat
    let quality: AudioQuality
    /// Nil when the writer used more than one microphone offset.
    let micAdvanceFrames: Int?
    let fingerprint: Fingerprint

    var sourceStart: CaptureFrame? { spans.first?.source.start }
    var sourceEnd: CaptureFrame? { spans.last?.source.end }
    var outputFrames: CaptureFrame { spans.last?.outputEnd ?? 0 }
}

/// Frames shown by the old display that are still present in the frozen sources.
func retainedEditRange(displayed: CaptureFrameRange, system: CaptureFrameRange,
                       mic: CaptureFrameRange, systemEnabled: Bool, micEnabled: Bool,
                       micAdvanceFrames: Int) -> CaptureFrameRange? {
    let shiftedMic = CaptureFrameRange(mic.start - CaptureFrame(micAdvanceFrames),
                                       mic.end - CaptureFrame(micAdvanceFrames))
    let systemRange = systemEnabled && !system.isEmpty ? system : nil
    let micRange = micEnabled && !mic.isEmpty ? shiftedMic : nil
    let retained: CaptureFrameRange
    switch (systemRange, micRange) {
    case let (.some(a), .some(b)):
        guard max(a.start, b.start) < min(a.end, b.end) else { return nil }
        retained = CaptureFrameRange(max(a.start, b.start), min(a.end, b.end))
    case let (.some(a), .none): retained = a
    case let (.none, .some(b)): retained = b
    case (.none, .none):
        if !system.isEmpty { retained = system }
        else if !mic.isEmpty { retained = shiftedMic }
        else { return nil }
    }
    let start = max(displayed.start, retained.start)
    let end = min(displayed.end, retained.end)
    return start < end ? CaptureFrameRange(start, end) : nil
}

struct FinalizedBoundaryEditPlan: Equatable, Sendable {
    let prefixRange: CaptureFrameRange?
    let originalCrop: ClosedRange<Double>?
    let suffixRange: CaptureFrameRange?

    func extensionsAreRetained(in retained: CaptureFrameRange) -> Bool {
        [prefixRange, suffixRange].compactMap { $0 }.allSatisfy {
            $0.start >= retained.start && $0.end <= retained.end
        }
    }

    init(selection: CaptureFrameRange, descriptor: FinalizedRecordingDescriptor) {
        guard let sourceStart = descriptor.sourceStart,
              let sourceEnd = descriptor.sourceEnd else {
            prefixRange = nil
            originalCrop = nil
            suffixRange = nil
            return
        }

        prefixRange = selection.start < sourceStart
            ? CaptureFrameRange(selection.start, min(selection.end, sourceStart))
            : nil
        suffixRange = selection.end > sourceEnd
            ? CaptureFrameRange(max(selection.start, sourceEnd), selection.end)
            : nil

        let cropStart = Self.outputFrame(
            for: max(selection.start, sourceStart),
            spans: descriptor.spans,
            trimmingStart: true
        )
        let cropEnd = Self.outputFrame(
            for: min(selection.end, sourceEnd),
            spans: descriptor.spans,
            trimmingStart: false
        )
        if cropEnd > cropStart {
            originalCrop = (
                Double(cropStart) / AudioConstants.sampleRate
            )...(
                Double(cropEnd) / AudioConstants.sampleRate
            )
        } else {
            originalCrop = nil
        }
    }

    private static func outputFrame(for sourceFrame: CaptureFrame,
                                    spans: [SourceOutputSpan],
                                    trimmingStart: Bool) -> CaptureFrame {
        for span in spans {
            if sourceFrame < span.source.start {
                return trimmingStart ? span.outputStart : max(0, span.outputStart)
            }
            if sourceFrame <= span.source.end {
                return span.outputStart + max(0, min(
                    CaptureFrame(span.source.count),
                    sourceFrame - span.source.start
                ))
            }
        }
        return spans.last?.outputEnd ?? 0
    }
}

/// Tracks whether a single offset can describe microphone alignment in the
/// finished file. Returning to the original setting does not restore certainty.
struct FinalizedMicAlignment {
    private(set) var constantAdvanceFrames: Int?

    mutating func record(advanceFrames: Int) {
        if advanceFrames != constantAdvanceFrames { constantAdvanceFrames = nil }
    }
}

struct FinalizedEditCapture: Sendable {
    let system: AudioBufferSnapshot
    let mic: AudioBufferSnapshot
    let sources: CaptureSourceTimeline
    let systemLosses: CaptureLossLedger
    let micLosses: CaptureLossLedger

    struct ExtensionAudio {
        var samples: [Float] = []
        var usesMicAlignment = false
    }

    enum ExtensionError: LocalizedError, Equatable {
        case sourceHistoryUnavailable
        case samplesUnavailable
        case captureLoss
        case micAlignmentChanged

        var errorDescription: String? {
            switch self {
            case .sourceHistoryUnavailable: "The audio input history for this extension is unavailable."
            case .samplesUnavailable: "The audio needed for this extension is no longer in the buffer."
            case .captureLoss: "Audio was lost during capture in the selected extension."
            case .micAlignmentChanged: "Microphone latency changed. This recording can be trimmed, but the selected microphone audio cannot be added."
            }
        }
    }

    func extensionAudio(
        in range: CaptureFrameRange?, split: Bool,
        recordedMicAdvanceFrames: Int?, currentMicAdvanceFrames: Int
    ) throws -> ExtensionAudio {
        guard let range else { return ExtensionAudio() }
        guard let segments = sources.segments(in: range) else { throw ExtensionError.sourceHistoryUnavailable }
        var result = ExtensionAudio()
        let channels = CircularAudioBuffer.channelsPerFrame
        result.samples.reserveCapacity(range.count * channels)
        for segment in segments {
            var start = segment.range.start
            while start < segment.range.end {
                let end = min(segment.range.end, start + CaptureFrame(AudioConstants.sampleRateInt))
                let part = CaptureFrameRange(start, end)
                let silence = [Float](repeating: 0, count: part.count * channels)
                let systemSamples = segment.availability.system
                    ? try Self.samples(in: part, from: system, losses: systemLosses)
                    : silence
                var micSamples = silence
                if segment.availability.mic {
                    guard let recordedMicAdvanceFrames,
                          recordedMicAdvanceFrames == currentMicAdvanceFrames else {
                        throw ExtensionError.micAlignmentChanged
                    }
                    result.usesMicAlignment = true
                    let advance = CaptureFrame(recordedMicAdvanceFrames)
                    let raw = CaptureFrameRange(start + advance, end + advance)
                    guard let rawSegments = sources.segments(in: raw) else {
                        throw ExtensionError.sourceHistoryUnavailable
                    }
                    for segment in rawSegments where segment.availability.mic {
                        let samples = try Self.samples(in: segment.range, from: mic, losses: micLosses)
                        let offset = Int(segment.range.start - raw.start) * channels
                        micSamples.replaceSubrange(offset..<(offset + samples.count), with: samples)
                    }
                }
                let packed = split
                    ? RecordingManager.interleave(systemSamples, micSamples)
                    : RecordingManager.mixStereo(systemSamples, micSamples)
                result.samples.append(contentsOf: packed)
                start = end
            }
        }
        return result
    }

    private static func samples(in range: CaptureFrameRange, from snapshot: AudioBufferSnapshot,
                                losses: CaptureLossLedger) throws -> [Float] {
        guard !losses.intersects(range) else { throw ExtensionError.captureLoss }
        guard range.start >= snapshot.range.start, range.end <= snapshot.range.end else {
            throw ExtensionError.samplesUnavailable
        }
        guard snapshot.coverage?.covers(range) ?? true else { throw ExtensionError.samplesUnavailable }
        let channels = CircularAudioBuffer.channelsPerFrame
        let start = Int(range.start - snapshot.range.start) * channels
        let end = start + range.count * channels
        guard end <= snapshot.samples.count else { throw ExtensionError.samplesUnavailable }
        return Array(snapshot.samples[start..<end])
    }
}
