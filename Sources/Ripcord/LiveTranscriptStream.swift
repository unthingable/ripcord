@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.vibe.ripcord", category: "LiveTranscript")

private enum LiveAudioSource: String, CaseIterable, Sendable {
    case system = "sys"
    case microphone = "mic"

    var audioSource: AudioSource { self == .system ? .system : .microphone }
}

private let maxPendingCaptureFrames = 2 * AudioConstants.sampleRateInt
private let recognitionGapFrames = Int64(AudioConstants.sampleRateInt / 2)
private let maxRetiringJobsPerSource = 2
private let maxDeferredWords = 2_048
private typealias LiveTokenUpdates = AsyncThrowingStream<SlidingWindowTokenUpdate, Error>

private struct CapturePacket: Sendable {
    let chunk: AudioSampleChunk
    let frameCount: Int
}

private struct PendingCapture {
    var packets: [CapturePacket] = []
    var frames = 0
    var overflowed = false

    mutating func append(_ chunk: AudioSampleChunk, before cutoff: Int64?) {
        guard !overflowed else { return }
        let end = min(chunk.endFrame, cutoff ?? chunk.endFrame)
        guard end > chunk.startFrame else { return }
        // Count the retained backing array even when the last packet is clipped.
        guard chunk.frameCount <= maxPendingCaptureFrames - frames else {
            overflowed = true
            return
        }
        frames += chunk.frameCount
        packets.append(CapturePacket(chunk: chunk, frameCount: Int(end - chunk.startFrame)))
    }
}

/// A resampled input block and the capture time it represents. Decoder frames
/// are contiguous, while host frames retain gaps when a source is disabled.
private struct CaptureClockSpan: Sendable {
    let frames: Range<Int>
    let startTime: TimeInterval
    let endTime: TimeInterval

    static func time(at position: Double, in spans: [Self], endBoundary: Bool = false) -> TimeInterval {
        guard let last = spans.last else { return 0 }
        let rounded = position.rounded()
        // Token seconds can round slightly across an exact sample boundary.
        let frame = abs(position - rounded) < 0.000001 ? rounded : position
        let span = spans.first {
            frame < Double($0.frames.upperBound) || (endBoundary && frame == Double($0.frames.upperBound))
        } ?? last
        let fraction = (frame - Double(span.frames.lowerBound)) / Double(span.frames.count)
        return span.startTime + min(1, max(0, fraction)) * (span.endTime - span.startTime)
    }
}

private struct PreviewWindow: Sendable {
    let frames: Range<Int>
    let samples: [Float]
    let clock: [CaptureClockSpan]
}

/// Mutable job state belongs to LiveTranscriptStream's flush queue. The workers
/// receive audio and preview requests in order through the input streams.
private final class LiveSourceJob: @unchecked Sendable {
    let source: LiveAudioSource
    let config: SlidingWindowAsrConfig
    let models: AsrModels
    let manager: SlidingWindowAsrManager
    let previewManager: AsrManager
    let audio = AsyncStream<[Float]>.makeStream()
    let previews = AsyncStream<PreviewWindow>.makeStream(bufferingPolicy: .bufferingNewest(1))

    var setup: Task<LiveTokenUpdates, Error>?
    var worker: Task<Void, Never>?
    var previewWorker: Task<Void, Never>?
    var inputClosed = false
    var failureMessage: String?
    var publishes = false
    var deferredStableWords: [WordTiming] = []
    var submittedFrames = 0
    var recognizedFrames = 0
    private(set) var clock: [CaptureClockSpan] = []

    private let maxInFlightFrames: Int
    private let previewStep: Int
    private let previewContext: Int
    private var nextPreviewFrame: Int
    private var previewBufferStart = 0
    private var previewBuffer: [Float] = []

    var jobID: UUID?
    var ordinal = 0
    var stableCount = 0
    var unstableTokens: [TokenTiming] = []
    var stableEnd: TimeInterval = 0
    var recognizedThrough: TimeInterval = 0
    var confidenceThrough: TimeInterval = 0
    var previewWords: [WordTiming] = []
    var shownHypotheses: [WordTiming] = []

    init(source: LiveAudioSource, config: SlidingWindowAsrConfig, models: AsrModels) {
        self.source = source
        self.config = config
        self.models = models
        manager = SlidingWindowAsrManager(config: config)
        previewManager = AsrManager(models: models)
        let rate = Double(ASRConstants.sampleRate)
        // Let one full decode window accumulate, plus a finite allowance for lag.
        maxInFlightFrames = Int((config.chunkSeconds + config.rightContextSeconds + 5) * rate)
        previewStep = Int(config.hypothesisChunkSeconds * rate)
        previewContext = Int(config.leftContextSeconds * rate)
        nextPreviewFrame = previewStep
    }

    func prepare() async throws -> LiveTokenUpdates {
        do {
            try await manager.loadModels(models)
            let updates = await manager.tokenUpdates
            try await manager.startStreaming(source: source.audioSource)
            return updates
        } catch {
            await manager.cancel()
            throw error
        }
    }

    deinit {
        audio.continuation.finish()
        previews.continuation.finish()
        setup?.cancel()
        worker?.cancel()
        previewWorker?.cancel()
    }

    /// The budget covers frames from our queue through FluidAudio's input
    /// queue. streamAudio only enqueues, so only token revisions release credit.
    func feed(_ samples: [Float], from start: TimeInterval, through end: TimeInterval) -> Bool {
        guard samples.count <= maxInFlightFrames - (submittedFrames - recognizedFrames) else {
            return false
        }
        let frames = submittedFrames..<(submittedFrames + samples.count)
        submittedFrames = frames.upperBound
        clock.append(CaptureClockSpan(frames: frames, startTime: start, endTime: end))
        audio.continuation.yield(samples)

        previewBuffer.append(contentsOf: samples)
        let availableEnd = previewBufferStart + previewBuffer.count
        guard availableEnd >= nextPreviewFrame else { return true }

        // Keep only the most recent request if inference is slower than input.
        let end = availableEnd - (availableEnd - nextPreviewFrame) % previewStep
        let start = max(previewBufferStart, end - previewStep - previewContext)
        let framesToPreview = start..<end
        let window = previewBuffer[(start - previewBufferStart)..<(end - previewBufferStart)]
        previews.continuation.yield(PreviewWindow(
            frames: framesToPreview, samples: Array(window),
            clock: clock.filter { $0.frames.overlaps(framesToPreview) }
        ))
        nextPreviewFrame = end + previewStep
        let discard = max(0, end - previewContext - previewBufferStart)
        previewBuffer.removeFirst(discard)
        previewBufferStart += discard
        return true
    }

    func acknowledge(_ frame: Int) {
        recognizedFrames = frame
        // Mapped tokens and preview snapshots already carry their own times.
        // Keep enough history for left context and an end-aligned final decode.
        let decoderHistory = Int(ASRConstants.maxDurationSeconds + 1) * ASRConstants.sampleRate
        let oldestNeeded = min(frame - decoderHistory, previewBufferStart)
        clock.removeAll { $0.frames.upperBound <= oldestNeeded }
    }
}

/// Streams the system and microphone channels to the transcript panel and socket.
final class LiveTranscriptStream: @unchecked Sendable {
    struct ReplacementFailed: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let socketServer: TranscriptSocketServer
    private let output = AsyncStream<LiveTranscriptEvent>.makeStream()
    var wordStream: AsyncStream<LiveTranscriptEvent> { output.stream }

    @MainActor private var transition: Task<Void, Error>?
    @MainActor private var stopping = false
    @MainActor private var models: AsrModels?

    // The audio processing queue appends samples. The flush queue drains them,
    // owns routing and publication, and makes a handoff at one input boundary.
    private let pendingLock = NSLock()
    private var acceptingSamples = true
    private var pending: [LiveAudioSource: PendingCapture] = [:]

    private let flushQueue = DispatchQueue(label: "com.vibe.ripcord.livetranscript.flush")
    private var flushTimer: DispatchSourceTimer?
    private var jobs: [LiveAudioSource: LiveSourceJob] = [:]
    private var publicationTails: [LiveAudioSource: Task<Void, Never>] = [:]
    private var retirementTails: [LiveAudioSource: Task<Void, Never>] = [:]
    private var retirementCounts: [LiveAudioSource: Int] = [:]
    private let epochFrame = AudioSampleTiming.from(nil, sampleRate: AudioConstants.sampleRate).hostFramePosition
    private let audioConverter = AudioConverter()
    private var captureEnd: [LiveAudioSource: Int64] = [:]
    private var confirmedEnd: [LiveAudioSource: TimeInterval] = [:]

    init(socketServer: TranscriptSocketServer) {
        self.socketServer = socketServer
    }

    static func configuration(
        chunkSeconds: Double, rightContextSeconds: Double,
        minContextForConfirmation: Double, confirmationThreshold: Double
    ) throws -> SlidingWindowAsrConfig {
        let maxWindow = ASRConstants.maxDurationSeconds
        guard chunkSeconds.isFinite,
              (ASRConstants.minimumAudioDurationSeconds...maxWindow).contains(chunkSeconds),
              rightContextSeconds.isFinite, (0...(maxWindow - chunkSeconds)).contains(rightContextSeconds),
              minContextForConfirmation.isFinite, minContextForConfirmation >= 0,
              (0...1).contains(confirmationThreshold)
        else {
            throw SlidingWindowAsrError.invalidConfiguration(
                "Chunk and lookahead must fit in a \(Int(maxWindow))-second window. "
                    + "Minimum context must be nonnegative and confirmation must be between 0 and 1."
            )
        }

        // Preserve both controls when their sum leaves less than one chunk of left context.
        let config = SlidingWindowAsrConfig(
            chunkSeconds: chunkSeconds,
            hypothesisChunkSeconds: max(0.5, chunkSeconds / 2),
            leftContextSeconds: min(chunkSeconds, max(0, maxWindow - chunkSeconds - rightContextSeconds)),
            rightContextSeconds: rightContextSeconds,
            minContextForConfirmation: minContextForConfirmation,
            confirmationThreshold: confirmationThreshold
        )
        try config.validate()
        return config
    }

    /// The first configuration starts the stream. Later requests are applied in
    /// order. A stop prevents any in-progress setup from installing new jobs.
    @MainActor
    func configure(_ config: SlidingWindowAsrConfig) async throws {
        guard !stopping else { throw CancellationError() }
        let previous = transition
        let task = Task {
            if let previous { _ = await previous.result }
            try self.checkSetupAllowed()
            try await self.replaceJobs(with: config)
        }
        transition = task
        try await task.value
    }

    @MainActor
    private func checkSetupAllowed() throws {
        guard !stopping else { throw CancellationError() }
        try Task.checkCancellation()
    }

    @MainActor
    private func replaceJobs(with config: SlidingWindowAsrConfig) async throws {
        try config.validate()
        let loadedModels: AsrModels
        if let models {
            loadedModels = models
        } else {
            loadedModels = try await AsrModels.downloadAndLoad()
            try checkSetupAllowed()
            models = loadedModels
        }

        var prepared: [(job: LiveSourceJob, updates: LiveTokenUpdates)] = []
        var installed = false
        do {
            for source in LiveAudioSource.allCases {
                let job = LiveSourceJob(source: source, config: config, models: loadedModels)
                let updates = try await job.prepare()
                prepared.append((job, updates))
                try checkSetupAllowed()
            }

            while !installed {
                let handoff = flushQueue.sync { () -> (installed: Bool, drains: [Task<Void, Never>]) in
                    flushPendingSamples()
                    // A gap handoff may already be finishing. Let it release its
                    // slots before installing a new configuration for both sources.
                    guard retirementTails.isEmpty else {
                        return (false, Array(retirementTails.values))
                    }
                    for replacement in prepared { install(replacement.job, prepared: replacement.updates) }
                    startFlushTimer()
                    return (true, Array(publicationTails.values))
                }
                installed = handoff.installed
                for drain in handoff.drains { await drain.value }
                try checkSetupAllowed()
            }

            try await verifyReplacementHealth()
        } catch {
            if !installed {
                for replacement in prepared { await replacement.job.manager.cancel() }
            }
            throw error
        }
    }

    @MainActor
    private func verifyReplacementHealth() async throws {
        while true {
            // Capture can resume across a long gap during a settings change.
            // Validate the jobs that are actually receiving audio at completion.
            let active = flushQueue.sync { jobs.mapValues { (job: $0, setup: $0.setup) } }
            var setupFailures: [LiveAudioSource: String] = [:]
            for (source, snapshot) in active {
                if let setup = snapshot.setup, case .failure(let error) = await setup.result {
                    setupFailures[source] = error.localizedDescription
                }
            }
            try checkSetupAllowed()
            let result = flushQueue.sync { () -> (changed: Bool, failure: String?) in
                for source in LiveAudioSource.allCases {
                    guard let job = jobs[source] else {
                        return (false, "A replacement live transcription source is missing.")
                    }
                    guard active[source]?.job === job else { return (true, nil) }
                    if job.inputClosed || setupFailures[source] != nil {
                        return (false, job.failureMessage ?? setupFailures[source]
                            ?? "A replacement live transcription source stopped.")
                    }
                }
                return (false, nil)
            }
            if let failure = result.failure { throw ReplacementFailed(message: failure) }
            if !result.changed { return }
        }
    }

    /// The new job takes audio immediately. Only its output waits for the
    /// previous job's terminal revision. Each source owns its own ordering.
    private func install(_ job: LiveSourceJob, prepared: LiveTokenUpdates? = nil) {
        let source = job.source
        let retired = jobs.updateValue(job, forKey: source)
        if let retired {
            closeInput(retired)
            let publicationPredecessor = publicationTails[source]
            let cleanupPredecessor = retirementTails[source]
            retirementCounts[source, default: 0] += 1
            let publication = Task { [weak self] in
                await publicationPredecessor?.value
                await retired.worker?.value
                guard let self else { return }
                self.flushQueue.sync {
                    self.openPublication(for: job)
                }
            }
            publicationTails[source] = publication

            retirementTails[source] = Task { [weak self] in
                await cleanupPredecessor?.value
                await publication.value
                await retired.previewWorker?.value
                guard let self else { return }
                self.flushQueue.sync {
                    let remaining = retirementCounts[source, default: 1] - 1
                    if remaining == 0 {
                        retirementCounts.removeValue(forKey: source)
                        retirementTails.removeValue(forKey: source)
                    } else {
                        retirementCounts[source] = remaining
                    }
                }
            }
        } else {
            openPublication(for: job)
        }
        startWorkers(for: job, prepared: prepared)
    }

    @MainActor
    func stop() async {
        stopping = true
        transition?.cancel()
        pendingLock.withLock { acceptingSamples = false }
        let (active, retirements) = flushQueue.sync {
            flushTimer?.cancel()
            flushTimer = nil
            flushPendingSamples()
            jobs.values.forEach { closeInput($0) }
            return (jobs, Array(retirementTails.values))
        }

        if let transition { _ = await transition.result }
        transition = nil
        for retirement in retirements { await retirement.value }
        await Self.drain(active)
        flushQueue.sync { jobs.removeAll() }
        models = nil
        output.continuation.finish()
    }

    /// Call only after the jobs have stopped receiving input. Their worker
    /// handles finish and consumes the terminal revision before exiting.
    private static func drain(_ jobs: [LiveAudioSource: LiveSourceJob]) async {
        for job in jobs.values {
            await job.worker?.value
            await job.previewWorker?.value
        }
    }

    // MARK: - Audio input and routing

    func feedSystemAudio(_ chunk: AudioSampleChunk, before cutoff: Int64?) {
        feed(chunk, from: .system, before: cutoff)
    }

    func feedMicAudio(_ chunk: AudioSampleChunk, before cutoff: Int64?) {
        feed(chunk, from: .microphone, before: cutoff)
    }

    private func feed(_ chunk: AudioSampleChunk, from source: LiveAudioSource, before cutoff: Int64?) {
        pendingLock.withLock {
            guard acceptingSamples else { return }
            pending[source, default: PendingCapture()].append(chunk, before: cutoff)
        }
    }

    private func startFlushTimer() {
        guard flushTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: flushQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in self?.flushPendingSamples() }
        flushTimer = timer
        timer.resume()
    }

    private func flushPendingSamples() {
        let batches = pendingLock.withLock {
            let batches = pending
            pending.removeAll(keepingCapacity: true)
            return batches
        }
        for (source, batch) in batches { route(batch, to: source) }
    }

    private func route(_ batch: PendingCapture, to source: LiveAudioSource) {
        guard var job = jobs[source], !job.inputClosed else { return }
        var samples: [Float] = []
        var batchStart: Int64 = 0
        var lastFrame = captureEnd[source] ?? epochFrame

        func submit() -> Bool {
            guard !samples.isEmpty else { return true }
            defer { samples.removeAll(keepingCapacity: true) }
            do {
                // Feed native-rate audio so the acknowledgement count and
                // the number of frames enqueued in FluidAudio are identical.
                let converted = try audioConverter.resample(samples, from: AudioConstants.sampleRate)
                guard !converted.isEmpty else { return true }
                let start = Double(batchStart - epochFrame) / AudioConstants.sampleRate
                let end = Double(lastFrame - epochFrame) / AudioConstants.sampleRate
                guard job.feed(converted, from: start, through: end) else {
                    fail(job, message: "Live transcription stopped because recognition fell behind.")
                    return false
                }
                return true
            } catch {
                logger.error("Live audio conversion failed: \(error.localizedDescription, privacy: .public)")
                fail(job, message: "Live transcription stopped because audio conversion failed.")
                return false
            }
        }

        for packet in batch.packets {
            let chunk = packet.chunk
            let start = max(lastFrame, chunk.startFrame)
            let end = chunk.startFrame + Int64(packet.frameCount)
            guard start < end else { continue }
            let frames = Int(end - start)
            let gap = start - lastFrame
            if gap >= recognitionGapFrames, job.submittedFrames > 0 || !samples.isEmpty {
                guard submit() else { return }
                guard retirementCounts[source, default: 0] < maxRetiringJobsPerSource else {
                    fail(job, message: "Live transcription stopped because earlier audio was still finishing.")
                    return
                }
                // Finish the old decoder and discard its previews. The new
                // job receives the resumed packets on the same capture clock.
                let replacement = LiveSourceJob(source: source, config: job.config, models: job.models)
                install(replacement)
                job = replacement
            }
            // Bridge small timestamp gaps without compressing time. A larger
            // gap starts a new clock span without allocating seconds of silence.
            let smallGap = gap <= Int64(AudioConstants.sampleRateInt / 50)
            if !samples.isEmpty,
               !smallGap || Int64(samples.count + frames) + gap > Int64(maxPendingCaptureFrames) {
                guard submit() else { return }
            }
            if samples.isEmpty {
                batchStart = start
            } else if gap > 0 {
                samples.append(contentsOf: repeatElement(Float.zero, count: Int(gap)))
            }

            let channels = max(1, chunk.timing.channelsPerFrame)
            let offset = Int(start - chunk.startFrame)
            for frame in offset..<(offset + frames) {
                let index = frame * channels
                let first = chunk.samples[index]
                samples.append(channels == 1 ? first : (first + chunk.samples[index + 1]) * 0.5)
            }
            lastFrame = end
            captureEnd[source] = lastFrame
        }

        guard submit() else { return }
        if batch.overflowed {
            fail(job, message: "Live transcription stopped because capture input fell behind.")
        }
    }

    private func closeInput(_ job: LiveSourceJob) {
        guard !job.inputClosed else { return }
        job.inputClosed = true
        job.audio.continuation.finish()
        job.previews.continuation.finish()
        job.previewWorker?.cancel()
        retractHypotheses(for: job)
    }

    private static let bufferFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: Double(ASRConstants.sampleRate),
        channels: 1,
        interleaved: false
    )!

    private static func makeBuffer(_ samples: [Float]) -> AVAudioPCMBuffer? {
        let frameCount = AVAudioFrameCount(samples.count)
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: bufferFormat, frameCapacity: frameCount),
              let channelData = buffer.floatChannelData else { return nil }
        samples.withUnsafeBufferPointer { src in
            channelData[0].update(from: src.baseAddress!, count: samples.count)
        }
        buffer.frameLength = frameCount
        return buffer
    }

    // MARK: - Workers

    private func startWorkers(for job: LiveSourceJob, prepared: LiveTokenUpdates?) {
        let manager = job.manager
        let input = job.audio.stream

        let setup: Task<LiveTokenUpdates, Error>?
        if prepared == nil {
            setup = Task { try await job.prepare() }
        } else {
            setup = nil
        }
        job.setup = setup

        job.worker = Task { [weak self, weak job] in
            let updates: LiveTokenUpdates
            do {
                if let prepared {
                    updates = prepared
                } else if let setup {
                    updates = try await setup.value
                } else {
                    return
                }
            } catch {
                if !Task.isCancelled, let self, let job {
                    logger.error("Live decoder setup failed: \(error.localizedDescription, privacy: .public)")
                    self.flushQueue.sync { self.fail(job) }
                }
                return
            }

            await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    for await samples in input {
                        guard !Task.isCancelled else { return false }
                        guard let buffer = Self.makeBuffer(samples) else { return true }
                        await manager.streamAudio(buffer)
                    }
                    guard !Task.isCancelled else { return false }
                    _ = try? await manager.finish()
                    return false
                }
                group.addTask { [weak self, weak job] in
                    do {
                        for try await update in updates {
                            guard !Task.isCancelled else { return false }
                            guard let self, let job else { return true }
                            try self.flushQueue.sync { try self.apply(update, to: job) }
                            if update.revision.isTerminal { return false }
                        }
                        return !Task.isCancelled
                    } catch {
                        if !Task.isCancelled {
                            logger.error("Live token stream failed: \(error.localizedDescription, privacy: .public)")
                        }
                        return !Task.isCancelled
                    }
                }

                for await failed in group where failed {
                    if let self, let job {
                        self.flushQueue.sync { self.fail(job) }
                    }
                    group.cancelAll()
                    await manager.cancel()
                    break
                }
            }
            if Task.isCancelled { await manager.cancel() }
        }

        guard !job.inputClosed else { return }
        let previewManager = job.previewManager
        let previews = job.previews.stream
        job.previewWorker = Task { [weak self, weak job] in
            let layers = await previewManager.decoderLayerCount
            for await window in previews {
                guard !Task.isCancelled else { return }
                do {
                    var decoder = TdtDecoderState.make(decoderLayers: layers)
                    let result = try await previewManager.transcribe(window.samples, decoderState: &decoder)
                    guard !Task.isCancelled, let self, let job else { return }
                    self.flushQueue.sync {
                        guard !job.inputClosed else { return }
                        self.applyPreview(result.tokenTimings ?? [], window: window, to: job)
                    }
                } catch {
                    if !Task.isCancelled {
                        logger.debug("Live preview failed: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }
    }

    private func fail(_ job: LiveSourceJob, message: String = "Live transcription stopped for this source.") {
        guard job.failureMessage == nil else { return }
        job.failureMessage = message
        closeInput(job)
        if job.publishes { publishSourceHealth(for: job) }
    }

    private func publishSourceHealth(for job: LiveSourceJob) {
        guard jobs[job.source] === job else { return }
        let source = job.source.rawValue
        output.continuation.yield(.sourceError(source: source, message: job.failureMessage))
        if let message = job.failureMessage {
            socketServer.broadcast("{\"type\":\"error\",\"src\":\"\(source)\",\"message\":\"\(message)\"}")
        }
    }

    // MARK: - Token revisions and publication

    private func apply(_ update: SlidingWindowTokenUpdate, to job: LiveSourceJob) throws {
        let revision = update.revision
        guard (job.jobID == nil || job.jobID == revision.jobID),
              revision.ordinal == job.ordinal + 1,
              revision.previousTokenCount == job.stableCount + job.unstableTokens.count,
              (job.recognizedFrames...job.submittedFrames).contains(revision.center.upperBound),
              (job.stableCount...revision.previousTokenCount).contains(revision.retainedTokenCount),
              (job.stableCount...(revision.retainedTokenCount + update.tokens.count)).contains(revision.stableTokenCount)
        else { throw SlidingWindowTokenStreamError.invalidLineage }

        let retained = revision.retainedTokenCount - job.stableCount
        let mapped = Self.mapTokens(update.tokens, through: job.clock)
        let suffix = Array(job.unstableTokens.prefix(retained)) + mapped
        let advanced = revision.stableTokenCount - job.stableCount
        let stableWords = Self.words(Array(suffix.prefix(advanced)))
        job.unstableTokens = Array(suffix.dropFirst(advanced))
        job.stableCount = revision.stableTokenCount
        job.jobID = revision.jobID
        job.ordinal = revision.ordinal

        job.recognizedThrough = CaptureClockSpan.time(
            at: Double(revision.center.upperBound), in: job.clock, endBoundary: true
        )
        job.acknowledge(revision.center.upperBound)
        if let end = stableWords.map(\.endTime).max() { job.stableEnd = max(job.stableEnd, end) }
        if update.isConfirmed {
            let end = suffix.map(\.endTime).max() ?? job.stableEnd
            job.confidenceThrough = max(job.confidenceThrough, end)
        }

        if !job.publishes {
            guard stableWords.count <= maxDeferredWords - job.deferredStableWords.count else {
                fail(job, message: "Live transcription stopped because earlier output was still finishing.")
                throw SlidingWindowAsrError.bufferOverflow
            }
            job.deferredStableWords.append(contentsOf: stableWords)
            // Retire obsolete previews even while publication is gated.
            refreshHypotheses(for: job)
            return
        }

        if !stableWords.isEmpty { retractHypotheses(for: job) }
        publishConfirmation(for: job)
        for word in stableWords { emit(word, for: job, isHypothesis: false) }
        if !revision.isTerminal {
            publishHypotheses(for: job)
        } else {
            retractHypotheses(for: job)
        }
    }

    private static func mapTokens(
        _ tokens: [TokenTiming], through clock: [CaptureClockSpan], offset: Int = 0
    ) -> [TokenTiming] {
        let rate = Double(ASRConstants.sampleRate)
        return tokens.map { token in
            let start = CaptureClockSpan.time(at: Double(offset) + token.startTime * rate, in: clock)
            let end = CaptureClockSpan.time(
                at: Double(offset) + token.endTime * rate, in: clock, endBoundary: true
            )
            return TokenTiming(
                token: token.token, tokenId: token.tokenId,
                startTime: start, endTime: max(start, end), confidence: token.confidence
            )
        }
    }

    private func applyPreview(_ tokens: [TokenTiming], window: PreviewWindow, to job: LiveSourceJob) {
        let from = CaptureClockSpan.time(at: Double(window.frames.lowerBound), in: window.clock)
        let through = CaptureClockSpan.time(
            at: Double(window.frames.upperBound), in: window.clock, endBoundary: true
        )
        guard through > job.recognizedThrough else { return }

        // Keep predictions whose words started outside this decode's coverage.
        // The next authoritative revision retires them when it covers their audio.
        job.previewWords.removeAll { $0.startTime >= from && $0.startTime < through }
        let retainedEnd = job.previewWords.last(where: { $0.startTime < from })?.endTime ?? 0
        let replacement = Self.words(Self.mapTokens(tokens, through: window.clock, offset: window.frames.lowerBound))
        job.previewWords.append(contentsOf: replacement.filter {
            $0.startTime >= max(from, retainedEnd) && $0.startTime < through
        }.map {
            WordTiming(word: $0.word, startTime: $0.startTime, endTime: min($0.endTime, through))
        })
        job.previewWords.sort { $0.startTime < $1.startTime }
        publishHypotheses(for: job)
    }

    private static func words(_ tokens: [TokenTiming]) -> [WordTiming] {
        buildWordTimings(from: tokens.filter { $0.token != "<unk>" })
    }

    private func openPublication(for job: LiveSourceJob) {
        job.publishes = true
        publishConfirmation(for: job)
        for word in job.deferredStableWords { emit(word, for: job, isHypothesis: false) }
        job.deferredStableWords.removeAll()
        publishSourceHealth(for: job)
        publishHypotheses(for: job)
    }

    @discardableResult
    private func refreshHypotheses(for job: LiveSourceJob) -> [WordTiming] {
        let authoritative = Self.words(job.unstableTokens)
        let previewStart = max(job.recognizedThrough, job.stableEnd, authoritative.map(\.endTime).max() ?? 0)
        job.previewWords.removeAll { $0.startTime < previewStart }
        return (authoritative + job.previewWords).sorted { $0.startTime < $1.startTime }
    }

    private func publishHypotheses(for job: LiveSourceJob) {
        guard !job.inputClosed else { return }
        let words = refreshHypotheses(for: job)
        guard job.publishes else { return }
        var retained = zip(words, job.shownHypotheses).prefix {
            $0.word == $1.word && $0.startTime == $1.startTime && $0.endTime == $1.endTime
        }.count

        if retained < job.shownHypotheses.count {
            var from = job.shownHypotheses[retained].startTime
            // UI retraction tolerates one centisecond, and the socket rounds to
            // that precision. Re-emit matching words in the affected boundary.
            while retained > 0 && job.shownHypotheses[retained - 1].startTime >= from - 0.01 {
                retained -= 1
                from = job.shownHypotheses[retained].startTime
            }
            emitRetraction(for: job, from: from)
        }

        job.shownHypotheses = words
        for word in words.dropFirst(retained) { emit(word, for: job, isHypothesis: true) }
    }

    private func retractHypotheses(for job: LiveSourceJob) {
        guard let first = job.shownHypotheses.first else { return }
        emitRetraction(for: job, from: first.startTime)
        job.shownHypotheses.removeAll()
    }

    private func emitRetraction(for job: LiveSourceJob, from start: TimeInterval) {
        let source = job.source.rawValue
        socketServer.broadcast("{\"type\":\"retract\",\"src\":\"\(source)\",\"from\":\(String(format: "%.2f", start))}")
        output.continuation.yield(.retractHypotheses(source: source, from: start))
    }

    private func publishConfirmation(for job: LiveSourceJob) {
        let end = min(job.stableEnd, job.confidenceThrough)
        guard end > 0 else { return }
        guard end > (confirmedEnd[job.source] ?? 0) else { return }
        confirmedEnd[job.source] = end
        let source = job.source.rawValue
        socketServer.broadcast("{\"type\":\"confirm\",\"src\":\"\(source)\",\"end\":\(String(format: "%.2f", end))}")
        output.continuation.yield(.confirm(source: source, through: end))
    }

    private func emit(_ word: WordTiming, for job: LiveSourceJob, isHypothesis: Bool) {
        let source = job.source.rawValue
        let start = word.startTime
        let end = word.endTime
        let confirmation = confirmedEnd[job.source] ?? 0
        let escaped = word.word
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        var line = """
            {"t":\(String(format: "%.2f", start)),"end":\(String(format: "%.2f", end)),\
            "word":"\(escaped)","src":"\(source)","conf":\(String(format: "%.2f", confirmation))
            """
        line += isHypothesis ? ",\"hyp\":true}" : "}"
        socketServer.broadcast(line)
        output.continuation.yield(.word(TranscriptWord(
            word: word.word, start: start, end: end, source: source,
            confirmedThrough: confirmation, isHypothesis: isHypothesis
        )))
    }
}
