@preconcurrency import AVFoundation
import FluidAudio
import Foundation
import os

public enum TranscriptionPhase: String, Sendable {
    case preparing
    case transcribing
    case diarizing
    case finalizing
}

public final class Transcriber: @unchecked Sendable {
    /// High threshold avoids merging merely similar voices; this is only for near-identical centroids.
    private static let nearDuplicateSpeakerCosineThreshold: Float = 0.98

    private let lock = NSLock()
    private var asrManager: AsrManager?

    public init() {}

    // MARK: - Model Lifecycle

    public static func modelsExistOnDisk(version: ModelVersion, engine: DiarizationEngine = .offline) -> Bool {
        let asrVersion: AsrModelVersion = version == .v2 ? .v2 : .v3
        let asrDir = AsrModels.defaultCacheDirectory(for: asrVersion)
        guard AsrModels.modelsExist(at: asrDir, version: asrVersion) else { return false }

        switch engine {
        case .offline:
            let diaDir = OfflineDiarizerModels.defaultModelsDirectory()
            guard let contents = try? FileManager.default.contentsOfDirectory(atPath: diaDir.path),
                  !contents.isEmpty
            else { return false }
            return true
        case .lseend:
            let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("FluidAudio/Models")
            let variant = LSEENDVariant.dihard3
            let repo = variant.repo
            let modelFile = variant.fileName(forStep: .step100ms)
            let relativePath = repo.subPath.map { "\($0)/\(modelFile)" } ?? modelFile
            let modelURL = modelsDir
                .appendingPathComponent(repo.folderName)
                .appendingPathComponent(relativePath)
            return FileManager.default.fileExists(atPath: modelURL.path)
        case .sortformer:
            let modelsDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("FluidAudio/Models")
                .appendingPathComponent(Repo.sortformer.folderName)
            return FileManager.default.fileExists(atPath: modelsDir.path)
        }
    }

    public func prepareModels(
        version: ModelVersion,
        engine: DiarizationEngine = .offline,
        progress: @Sendable (Double) -> Void = { _ in }
    ) async throws {
        progress(0.1)

        let asrVersion: AsrModelVersion = version == .v2 ? .v2 : .v3
        let asrModels = try await AsrModels.downloadAndLoad(version: asrVersion)
        let asr = AsrManager()
        try await asr.loadModels(asrModels)

        progress(0.5)

        switch engine {
        case .offline:
            let diarizer = OfflineDiarizerManager()
            try await diarizer.prepareModels()
        case .lseend:
            _ = try await LSEENDModel.loadFromHuggingFace(variant: .dihard3)
            _ = try await DiarizerModels.download()
        case .sortformer:
            _ = try await SortformerModels.loadFromHuggingFace(config: .default)
            _ = try await DiarizerModels.download()
        }

        progress(1.0)

        lock.withLock { self.asrManager = asr }
    }

    public var isReady: Bool {
        lock.withLock { asrManager != nil }
    }

    // MARK: - Transcription

    public func transcribe(
        fileURL: URL,
        diarization: DiarizationConfig? = DiarizationConfig(),
        channelsAreSeparated: Bool = false,
        startTime: Double? = nil,
        endTime: Double? = nil,
        progress: @escaping @Sendable (TranscriptionPhase, Double?) -> Void = { _, _ in }
    ) async throws -> TranscriptionResult {
        guard let asr = lock.withLock({ asrManager }) else {
            throw TranscriberError.modelsNotReady
        }

        progress(.preparing, nil)
        let (processURL, cleanup) = try await AudioPreprocessor.prepareAudio(
            from: fileURL, startTime: startTime, endTime: endTime)
        defer { cleanup() }

        var diarizationURL = processURL
        var hasSeparatedSystemChannel = false
        var diarizationCleanup: (() -> Void)?
        defer { diarizationCleanup?() }
        if Self.shouldUseSplitChannelDiarization(
            channelsAreSeparated: channelsAreSeparated,
            engine: diarization?.engine
        ) {
            do {
                let prepared = try await AudioPreprocessor.prepareAudio(
                    from: fileURL, channel: 0, startTime: startTime, endTime: endTime)
                diarizationURL = prepared.url
                diarizationCleanup = prepared.cleanup
                hasSeparatedSystemChannel = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                os_log(.error, "Could not isolate system channel for diarization: %{public}@",
                       error.localizedDescription)
            }
        }

        let audioDuration = await AudioPreprocessor.getAudioDuration(processURL)
        try Task.checkCancellation()

        progress(.transcribing, 0)
        let progressStream = await asr.transcriptionProgressStream
        let progressTask = Task {
            do {
                for try await fraction in progressStream {
                    progress(.transcribing, fraction)
                }
            } catch is CancellationError {
                // Parent transcription cancellation handles the visible state.
            } catch {
                // The transcription call reports the underlying ASR failure.
            }
        }
        defer { progressTask.cancel() }
        var decoderState = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
        let asrResult = try await asr.transcribe(processURL, decoderState: &decoderState)
        progress(.transcribing, 1)
        let duration = asrResult.duration > 0 ? asrResult.duration : audioDuration

        try Task.checkCancellation()

        // Diarization
        var diarizationResult: DiarizationResult?
        var diarizationWasVerified = false
        if let config = diarization {
            progress(.diarizing, nil)
            if hasSeparatedSystemChannel, config.engine == .offline {
                diarizationResult = try await diarizeSplitChannels(
                    sourceURL: fileURL,
                    systemURL: diarizationURL,
                    config: config,
                    startTime: startTime,
                    endTime: endTime
                )
                diarizationWasVerified = true
            } else {
                switch config.engine {
                case .offline:
                    diarizationResult = try await diarizeOffline(fileURL: diarizationURL, config: config)
                case .lseend:
                    diarizationResult = try await diarizeWithLSEEND(fileURL: diarizationURL)
                case .sortformer:
                    diarizationResult = try await diarizeWithSortformer(fileURL: diarizationURL)
                }
            }
        }

        try Task.checkCancellation()

        // Speaker re-verification: check segment embeddings against speaker profiles
        if let dia = diarizationResult, !diarizationWasVerified {
            diarizationResult = try await verifySpeakerAssignments(
                dia, fileURL: diarizationURL)
        }

        try Task.checkCancellation()

        progress(.finalizing, nil)
        let removeFillers = diarization?.removeFillerWords ?? false
        var segments = mergeResults(
            asrResult: asrResult,
            diarizationResult: diarizationResult,
            removeFillerWords: removeFillers)

        // Offset timestamps back to original file positions
        let offset = startTime ?? 0
        if offset > 0 {
            segments = segments.map {
                TranscriptSegment(start: $0.start + offset, end: $0.end + offset,
                                  text: $0.text, speaker: $0.speaker)
            }
        }

        let speakers: [String]
        if let dia = diarizationResult {
            speakers = Set(dia.segments.map(\.speakerId)).sorted()
        } else {
            speakers = []
        }

        return TranscriptionResult(segments: segments, duration: duration, speakers: speakers, speakerEmbeddings: diarizationResult?.speakerDatabase)
    }

    public func cleanup() async {
        let asr = lock.withLock { () -> AsrManager? in
            let a = asrManager
            asrManager = nil
            return a
        }
        await asr?.cleanup()
    }

    // MARK: - Diarization Engines

    private func diarizeWithLSEEND(fileURL: URL) async throws -> DiarizationResult {
        let model = try await LSEENDModel.loadFromHuggingFace(variant: .dihard3)
        let diarizer = try LSEENDDiarizer(model: model)
        let timeline = try diarizer.processComplete(audioFileURL: fileURL)

        // Extract speaker embeddings using the WeSpeaker model for identification
        let speakerDB = try await extractSpeakerEmbeddings(
            from: fileURL, timeline: timeline)

        return timelineToDiarizationResult(timeline, speakerDatabase: speakerDB)
    }

    private func diarizeOffline(fileURL: URL, config: DiarizationConfig) async throws -> DiarizationResult {
        var diarizerConfig = OfflineDiarizerConfig()

        switch config.speakerCount {
        case .auto:
            break
        case .exactly(let n):
            diarizerConfig = diarizerConfig.withSpeakers(exactly: n)
        case .range(let min, let max):
            diarizerConfig = diarizerConfig.withSpeakers(min: min, max: max)
        }

        // The pinned fork used cosine similarity; v0.18.3 expects Euclidean
        // distance between normalized embeddings. Translate the stored setting
        // so Low / Medium / High keep their existing speaker-count behavior.
        let similarityThreshold = min(1, max(0, config.clusteringThreshold ?? 0.75))
        // At sensitivity 1 the old cut was zero. Use the smallest valid
        // positive distance so the CLI can still request that endpoint.
        diarizerConfig.clustering.threshold = max(Double.leastNonzeroMagnitude, sqrt(2 - 2 * similarityThreshold))
        // v0.18.2 changed this default. Keep the old exclusive output during
        // the compatibility spike so transcript attribution remains comparable.
        diarizerConfig.postProcessing.exclusiveSegments = true
        if let t = config.speechThreshold {
            diarizerConfig.segmentation.speechOnsetThreshold = t
            diarizerConfig.segmentation.speechOffsetThreshold = t
        }

        switch config.quality {
        case .balanced:
            diarizerConfig.segmentation.stepRatio = 0.05
        case .fast:
            break
        }

        diarizerConfig.embedding.minSegmentDurationSeconds = config.minSegmentDuration ?? 0.5
        if let g = config.minGapDuration {
            diarizerConfig.postProcessing.minGapDurationSeconds = g
        }

        let diarizer = OfflineDiarizerManager(config: diarizerConfig)
        try await diarizer.prepareModels()
        return try await diarizer.process(fileURL)
    }

    private func diarizeSplitChannels(
        sourceURL: URL,
        systemURL: URL,
        config: DiarizationConfig,
        startTime: Double?,
        endTime: Double?
    ) async throws -> DiarizationResult {
        var localResult: DiarizationResult?
        var microphoneChannelHadVerifiedSpeech = false
        do {
            let localAudio = try await AudioPreprocessor.prepareAudio(
                from: sourceURL,
                channel: 1,
                normalize: false,
                startTime: startTime,
                endTime: endTime
            )
            defer { localAudio.cleanup() }

            if try await AudioPreprocessor.hasMeaningfulSignal(in: localAudio.url) {
                var localConfig = config
                localConfig.speakerCount = .exactly(1)
                localConfig.minSegmentDuration = min(config.minSegmentDuration ?? 0.5, 0.15)
                let detectedLocal = try await diarizeOffline(fileURL: localAudio.url, config: localConfig)

                var signalVerifiedSegments: [TimedSpeakerSegment] = []
                for segment in detectedLocal.segments {
                    let hasSignal = try await AudioPreprocessor.hasMeaningfulSignal(
                        in: localAudio.url,
                        startTime: Double(segment.startTimeSeconds),
                        endTime: Double(segment.endTimeSeconds)
                    )
                    if hasSignal {
                        signalVerifiedSegments.append(segment)
                    }
                }
                microphoneChannelHadVerifiedSpeech = !signalVerifiedSegments.isEmpty

                if signalVerifiedSegments.count != detectedLocal.segments.count {
                    os_log(.info,
                           "Split-channel microphone signal filter: retained %d/%d segments",
                           signalVerifiedSegments.count, detectedLocal.segments.count)
                }
                if !signalVerifiedSegments.isEmpty {
                    localResult = DiarizationResult(
                        segments: signalVerifiedSegments,
                        speakerDatabase: detectedLocal.speakerDatabase
                    )
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            os_log(.error, "Could not diarize microphone channel separately: %{public}@",
                   error.localizedDescription)
        }

        var systemConfig = config
        if microphoneChannelHadVerifiedSpeech {
            switch config.speakerCount {
            case .auto:
                break
            case .exactly(let count):
                systemConfig.speakerCount = .exactly(max(1, count - 1))
            case .range(let min, let max):
                systemConfig.speakerCount = .range(
                    min: min.map { Swift.max(1, $0 - 1) },
                    max: max.map { Swift.max(1, $0 - 1) }
                )
            }
        }

        let systemResult: DiarizationResult?
        do {
            systemResult = try await diarizeOffline(fileURL: systemURL, config: systemConfig)
        } catch {
            guard Self.shouldUseMicrophoneOnlyFallback(
                for: error,
                microphoneResult: localResult
            ) else {
                throw error
            }
            systemResult = nil
            os_log(.info, "System channel has no speech; using microphone-channel diarization")
        }

        let verifiedSystem: DiarizationResult?
        if let systemResult, !systemResult.segments.isEmpty {
            verifiedSystem = try await verifySpeakerAssignments(systemResult, fileURL: systemURL)
        } else {
            verifiedSystem = systemResult
        }
        let combined = Self.combineSplitChannelResults(
            system: verifiedSystem,
            microphone: localResult
        )

        let systemSpeakerCount = Set(verifiedSystem?.segments.map(\.speakerId) ?? []).count
        let localSegmentCount = localResult?.segments.count ?? 0
        os_log(.info,
               "Split-channel diarization: system speakers=%d, mic segments=%d",
               systemSpeakerCount, localSegmentCount)
        return combined
    }

    static func shouldUseSplitChannelDiarization(
        channelsAreSeparated: Bool,
        engine: DiarizationEngine?
    ) -> Bool {
        channelsAreSeparated && engine == .offline
    }

    static func shouldUseMicrophoneOnlyFallback(
        for error: Error,
        microphoneResult: DiarizationResult?
    ) -> Bool {
        guard let diarizationError = error as? OfflineDiarizationError,
              case .noSpeechDetected = diarizationError,
              let microphoneResult,
              !microphoneResult.segments.isEmpty
        else {
            return false
        }
        return true
    }

    static func combineSplitChannelResults(
        system: DiarizationResult?,
        microphone: DiarizationResult?
    ) -> DiarizationResult {
        var segments = system?.segments ?? []
        var speakerDatabase = system?.speakerDatabase ?? [:]

        if let microphone, !microphone.segments.isEmpty {
            segments.append(contentsOf: microphone.segments.map { segment in
                TimedSpeakerSegment(
                    speakerId: "LOCAL",
                    embedding: segment.embedding,
                    startTimeSeconds: segment.startTimeSeconds,
                    endTimeSeconds: segment.endTimeSeconds,
                    qualityScore: segment.qualityScore
                )
            })

            let localSpeakers = Set(microphone.segments.map(\.speakerId))
            if let embedding = microphone.speakerDatabase?
                .filter({ localSpeakers.contains($0.key) })
                .sorted(by: { $0.key < $1.key })
                .first?.value {
                speakerDatabase["LOCAL"] = embedding
            }
        }

        segments.sort { $0.startTimeSeconds < $1.startTimeSeconds }
        return removingUnassignedSpeakerProfiles(
            from: DiarizationResult(segments: segments, speakerDatabase: speakerDatabase)
        )
    }

    private func diarizeWithSortformer(fileURL: URL) async throws -> DiarizationResult {
        let models = try await SortformerModels.loadFromHuggingFace(config: .default)
        let diarizer = SortformerDiarizer()
        diarizer.initialize(models: models)

        let converter = AudioConverter(sampleRate: 16000)
        let audio = try converter.resampleAudioFile(fileURL)
        let timeline = try diarizer.processComplete(audio, sourceSampleRate: 16000)

        let speakerDB = try await extractSpeakerEmbeddings(
            from: fileURL, timeline: timeline)

        return timelineToDiarizationResult(timeline, speakerDatabase: speakerDB)
    }

    /// Convert LS-EEND DiarizerTimeline to the DiarizationResult format consumed by the merge pipeline.
    private func timelineToDiarizationResult(
        _ timeline: DiarizerTimeline,
        speakerDatabase: [String: [Float]]? = nil
    ) -> DiarizationResult {
        var segments: [TimedSpeakerSegment] = []
        for (_, speaker) in timeline.speakers {
            let speakerId = speaker.name ?? "SPEAKER_\(speaker.index)"
            for seg in speaker.finalizedSegments {
                segments.append(TimedSpeakerSegment(
                    speakerId: speakerId,
                    embedding: [],
                    startTimeSeconds: seg.startTime,
                    endTimeSeconds: seg.endTime,
                    qualityScore: seg.activity))
            }
        }
        segments.sort { $0.startTimeSeconds < $1.startTimeSeconds }
        return DiarizationResult(segments: segments, speakerDatabase: speakerDatabase)
    }

    /// Extract 256-dim WeSpeaker embeddings for each speaker using LS-EEND segments.
    ///
    /// For each speaker, collects their longest segments (up to 10s of audio),
    /// loads the corresponding audio, and runs the WeSpeaker embedding model.
    private func extractSpeakerEmbeddings(
        from fileURL: URL,
        timeline: DiarizerTimeline
    ) async throws -> [String: [Float]] {
        let models = try await DiarizerModels.download()
        let diarizerManager = DiarizerManager()
        diarizerManager.initialize(models: models)

        let converter = AudioConverter(sampleRate: 16000)
        let audio16k = try converter.resampleAudioFile(fileURL)

        var speakerDB: [String: [Float]] = [:]
        let maxSamples = 160_000  // 10s at 16kHz — model's input window

        for (_, speaker) in timeline.speakers {
            let speakerId = speaker.name ?? "SPEAKER_\(speaker.index)"
            let segments = speaker.finalizedSegments.sorted { $0.duration > $1.duration }
            guard !segments.isEmpty else { continue }

            // Collect audio from longest segments up to 10s
            var collected: [Float] = []
            for seg in segments {
                guard collected.count < maxSamples else { break }
                let startSample = max(0, Int(seg.startTime * 16000))
                let endSample = min(audio16k.count, Int(seg.endTime * 16000))
                guard endSample > startSample else { continue }
                let remaining = maxSamples - collected.count
                let take = min(endSample - startSample, remaining)
                collected.append(contentsOf: audio16k[startSample..<(startSample + take)])
            }

            guard collected.count >= 8000 else { continue } // need at least 0.5s

            let embedding = try diarizerManager.extractSpeakerEmbedding(from: collected)
            speakerDB[speakerId] = embedding
        }

        diarizerManager.cleanup()
        return speakerDB
    }

    // MARK: - Speaker Re-Verification

    /// Re-verify diarization speaker assignments by extracting fresh embeddings for each segment
    /// and comparing against speaker profiles built from the longest, highest-confidence segments.
    ///
    /// The offline diarizer's VBx clustering operates globally and can misassign segments,
    /// especially near turn boundaries or during rapid speaker exchanges. This pass extracts
    /// WeSpeaker embeddings at segment granularity and flips assignments where the embedding
    /// clearly matches a different speaker's profile.
    private func verifySpeakerAssignments(
        _ result: DiarizationResult,
        fileURL: URL
    ) async throws -> DiarizationResult {
        let result = Self.removingUnassignedSpeakerProfiles(from: result)
        let segments = result.segments
        let speakerIds = Array(Set(segments.map(\.speakerId)).sorted())
        guard speakerIds.count >= 2 else {
            return Self.mergingNearDuplicateSpeakerProfiles(from: result)
        }

        let models = try await DiarizerModels.download()
        let diarizerManager = DiarizerManager()
        diarizerManager.initialize(models: models)
        defer { diarizerManager.cleanup() }

        let converter = AudioConverter(sampleRate: 16000)
        let audio16k = try converter.resampleAudioFile(fileURL)

        let minSamples = 8000  // 0.5s minimum for reliable embedding
        let profileMaxSamples = 160_000  // 10s for speaker profiles

        // Step 1: Extract embeddings for all segments that are long enough
        struct SegmentEmbedding {
            let index: Int
            let embedding: [Float]
            let duration: Float
        }

        var segEmbeddings: [SegmentEmbedding] = []
        for (idx, seg) in segments.enumerated() {
            let startSample = max(0, Int(Double(seg.startTimeSeconds) * 16000))
            let endSample = min(audio16k.count, Int(Double(seg.endTimeSeconds) * 16000))
            guard endSample - startSample >= minSamples else { continue }

            let slice = Array(audio16k[startSample..<endSample])
            let embedding = try diarizerManager.extractSpeakerEmbedding(from: slice)
            segEmbeddings.append(SegmentEmbedding(
                index: idx, embedding: embedding, duration: seg.durationSeconds))
        }

        guard segEmbeddings.count >= 2 else {
            return Self.mergingNearDuplicateSpeakerProfiles(from: result)
        }

        // Step 2: Build speaker profiles from the longest segments per speaker
        var profiles: [String: [Float]] = [:]
        for speakerId in speakerIds {
            let speakerSegs = segEmbeddings
                .filter { segments[$0.index].speakerId == speakerId }
                .sorted { $0.duration > $1.duration }
            guard !speakerSegs.isEmpty else { continue }

            // Use top segments up to profileMaxSamples worth of audio
            var totalDuration: Float = 0
            var selectedEmbeddings: [([Float], Float)] = []
            for se in speakerSegs {
                guard totalDuration < Float(profileMaxSamples) / 16000.0 else { break }
                selectedEmbeddings.append((se.embedding, se.duration))
                totalDuration += se.duration
            }

            // Duration-weighted average embedding
            let totalWeight = selectedEmbeddings.reduce(Float(0)) { $0 + $1.1 }
            let dim = selectedEmbeddings[0].0.count
            var centroid = [Float](repeating: 0, count: dim)
            for (emb, dur) in selectedEmbeddings {
                let w = dur / totalWeight
                for i in 0..<dim { centroid[i] += emb[i] * w }
            }
            // L2 normalize
            let norm = sqrt(centroid.reduce(Float(0)) { $0 + $1 * $1 })
            if norm > 0 { centroid = centroid.map { $0 / norm } }
            profiles[speakerId] = centroid
        }

        guard profiles.count >= 2 else {
            return Self.mergingNearDuplicateSpeakerProfiles(from: result)
        }

        // Step 3: Re-verify each segment's assignment
        var corrected = segments
        var flips = 0
        for se in segEmbeddings {
            let seg = segments[se.index]
            let assignedId = seg.speakerId

            // Cosine similarity (embeddings are L2-normalized, so dot product = cosine sim)
            var bestId = assignedId
            var bestSim: Float = -1
            var assignedSim: Float = -1

            for (speakerId, profile) in profiles {
                var sim: Float = 0
                for i in 0..<se.embedding.count {
                    sim += se.embedding[i] * profile[i]
                }
                if speakerId == assignedId { assignedSim = sim }
                if sim > bestSim {
                    bestSim = sim
                    bestId = speakerId
                }
            }

            // Flip if a different speaker is clearly better
            let margin = bestSim - assignedSim
            if bestId != assignedId && margin > 0.20 {
                corrected[se.index] = TimedSpeakerSegment(
                    speakerId: bestId,
                    embedding: seg.embedding,
                    startTimeSeconds: seg.startTimeSeconds,
                    endTimeSeconds: seg.endTimeSeconds,
                    qualityScore: seg.qualityScore)
                flips += 1
            }
        }

        if flips > 0 {
            os_log(.info, "Speaker re-verification: flipped %d/%d segments", flips, segEmbeddings.count)
        }

        let correctedResult = DiarizationResult(
            segments: corrected,
            speakerDatabase: result.speakerDatabase
        )
        let cleanedResult = Self.removingUnassignedSpeakerProfiles(from: correctedResult)
        return Self.mergingNearDuplicateSpeakerProfiles(from: cleanedResult)
    }

    static func removingUnassignedSpeakerProfiles(from result: DiarizationResult) -> DiarizationResult {
        guard let speakerDatabase = result.speakerDatabase else { return result }
        let assignedSpeakers = Set(result.segments.map(\.speakerId))
        let retained = speakerDatabase.filter { assignedSpeakers.contains($0.key) }
        return DiarizationResult(
            segments: result.segments,
            speakerDatabase: retained.isEmpty ? nil : retained
        )
    }

    static func mergingNearDuplicateSpeakerProfiles(from result: DiarizationResult) -> DiarizationResult {
        let result = removingUnassignedSpeakerProfiles(from: result)
        guard let speakerDatabase = result.speakerDatabase, speakerDatabase.count > 1 else {
            return result
        }

        let speakerIDs = speakerDatabase.keys.sorted()
        var clusters = speakerIDs.map { [$0] }
        var didMerge = true
        while didMerge {
            didMerge = false
            mergeLoop: for leftIndex in clusters.indices {
                guard leftIndex + 1 < clusters.count else { continue }
                for rightIndex in (leftIndex + 1)..<clusters.count {
                    let isDuplicate = clusters[leftIndex].allSatisfy { leftID in
                        clusters[rightIndex].allSatisfy { rightID in
                            guard let similarity = Self.cosineSimilarity(
                                speakerDatabase[leftID] ?? [], speakerDatabase[rightID] ?? [])
                            else { return false }
                            return similarity >= Self.nearDuplicateSpeakerCosineThreshold
                        }
                    }
                    guard isDuplicate else { continue }
                    clusters[leftIndex].append(contentsOf: clusters[rightIndex])
                    clusters[leftIndex].sort()
                    clusters.remove(at: rightIndex)
                    didMerge = true
                    break mergeLoop
                }
            }
        }

        guard clusters.contains(where: { $0.count > 1 }) else { return result }

        var speakerMapping: [String: String] = [:]
        var mergedDatabase: [String: [Float]] = [:]
        let durationBySpeaker = result.segments.reduce(into: [String: Double]()) { totals, segment in
            totals[segment.speakerId, default: 0] += Double(segment.durationSeconds)
        }

        for cluster in clusters {
            let canonicalID = cluster.sorted {
                let leftDuration = durationBySpeaker[$0, default: 0]
                let rightDuration = durationBySpeaker[$1, default: 0]
                return leftDuration == rightDuration ? $0 < $1 : leftDuration > rightDuration
            }.first!
            for speakerID in cluster { speakerMapping[speakerID] = canonicalID }

            if cluster.count == 1, let embedding = speakerDatabase[canonicalID] {
                mergedDatabase[canonicalID] = embedding
            } else if let embedding = Self.centroid(
                for: cluster, embeddings: speakerDatabase, weights: durationBySpeaker) {
                mergedDatabase[canonicalID] = embedding
            }
        }

        let mergedSegments = result.segments.map { segment in
            TimedSpeakerSegment(
                speakerId: speakerMapping[segment.speakerId] ?? segment.speakerId,
                embedding: segment.embedding,
                startTimeSeconds: segment.startTimeSeconds,
                endTimeSeconds: segment.endTimeSeconds,
                qualityScore: segment.qualityScore
            )
        }
        let mergedResult = DiarizationResult(
            segments: mergedSegments,
            speakerDatabase: mergedDatabase.isEmpty ? nil : mergedDatabase
        )
        let originalCount = Set(result.segments.map(\.speakerId)).count
        let mergedCount = Set(mergedSegments.map(\.speakerId)).count
        if mergedCount < originalCount {
            os_log(.info, "Merged near-identical speaker profiles: %d to %d",
                   originalCount, mergedCount)
        }
        return mergedResult
    }

    private static func cosineSimilarity(_ lhs: [Float], _ rhs: [Float]) -> Float? {
        guard lhs.count == rhs.count, !lhs.isEmpty else { return nil }
        var dot: Double = 0
        var lhsNorm: Double = 0
        var rhsNorm: Double = 0
        for (left, right) in zip(lhs, rhs) {
            guard left.isFinite, right.isFinite else { return nil }
            dot += Double(left) * Double(right)
            lhsNorm += Double(left) * Double(left)
            rhsNorm += Double(right) * Double(right)
        }
        guard lhsNorm > 0, rhsNorm > 0 else { return nil }
        return Float(dot / (sqrt(lhsNorm) * sqrt(rhsNorm)))
    }

    private static func centroid(
        for speakerIDs: [String],
        embeddings: [String: [Float]],
        weights: [String: Double]
    ) -> [Float]? {
        guard let firstID = speakerIDs.first,
              let firstEmbedding = embeddings[firstID],
              !firstEmbedding.isEmpty else { return nil }
        let dimension = firstEmbedding.count
        guard speakerIDs.allSatisfy({ embeddings[$0]?.count == dimension }) else { return nil }

        var centroid = [Double](repeating: 0, count: dimension)
        var totalWeight: Double = 0
        for speakerID in speakerIDs {
            guard let embedding = embeddings[speakerID] else { continue }
            let weight = max(weights[speakerID, default: 0], 0.001)
            totalWeight += weight
            for index in 0..<dimension {
                centroid[index] += Double(embedding[index]) * weight
            }
        }
        guard totalWeight > 0 else { return nil }
        let norm = sqrt(centroid.reduce(0.0) { $0 + $1 * $1 })
        guard norm > 0 else { return nil }
        return centroid.map { Float($0 / norm) }
    }

    // MARK: - Errors

    public enum TranscriberError: Error, LocalizedError {
        case modelsNotReady

        public var errorDescription: String? {
            switch self {
            case .modelsNotReady: return "Transcription models not loaded"
            }
        }
    }
}
