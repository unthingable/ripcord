import AVFoundation
import CoreAudio
import CryptoKit
import FluidAudio
import Foundation
import Observation
import os.log
import SwiftUI
import TranscribeKit

private let logger = Logger(subsystem: "com.vibe.ripcord", category: "RecordingManager")

enum AppState: Equatable {
    case starting
    case buffering
    case recording
    case paused
    case error(String)
}

enum PostRecordingTranscriptionMode: String, CaseIterable {
    case none
    case prompt
    case automatic

    var label: String {
        switch self {
        case .none: "Off"
        case .prompt: "Ask"
        case .automatic: "Auto"
        }
    }

    var helpText: String {
        switch self {
        case .none: "Don't transcribe after recording"
        case .prompt: "Show the transcription popover after recording"
        case .automatic: "Transcribe using saved defaults after recording"
        }
    }
}

enum MicStatus: Equatable {
    case off
    case permissionDenied
    case failed(String)
    case active
}

enum SystemMicMode: Equatable {
    case unavailable
    case standard
    case wideSpectrum
    case voiceIsolation
    case unknown(Int)

    var label: String {
        switch self {
        case .unavailable: "Unavailable"
        case .standard: "Standard"
        case .wideSpectrum: "Wide Spectrum"
        case .voiceIsolation: "Voice Isolation"
        case .unknown(let raw): "Unknown (\(raw))"
        }
    }

    var isVoiceIsolation: Bool {
        self == .voiceIsolation
    }
}

enum SettingsKey {
    static let bufferDuration = "ripcord.bufferDurationSeconds"
    static let outputFormat   = "ripcord.outputFormat"
    static let audioQuality   = "ripcord.audioQuality"
    static let micEnabled     = "ripcord.micEnabled"
    static let systemCaptureEnabled = "ripcord.systemCaptureEnabled"
    static let nativeMicDebugEnabled = "ripcord.nativeMicDebugEnabled"
    static let channelSplit   = "ripcord.channelSplit"
    static let outputDirectory = "ripcord.outputDirectory"
    static let captureDuration = "ripcord.captureDurationSeconds"
    static let launchAtLogin  = "ripcord.launchAtLogin"
    static let selectedMicUID = "ripcord.selectedMicUID"
    static let enableTranscription = "ripcord.enableTranscription"
    static let asrModelVersion = "ripcord.asrModelVersion"
    static let diarizationEnabled = "ripcord.diarizationEnabled"
    static let speakerSensitivity = "ripcord.speakerSensitivity"
    static let expectedSpeakerCount = "ripcord.expectedSpeakerCount"
    static let hasRecordedBefore = "ripcord.hasRecordedBefore"
    static let silenceAutoPauseEnabled = "ripcord.silenceAutoPauseEnabled"
    static let silenceThreshold = "ripcord.silenceThreshold"
    static let silenceTimeoutSeconds = "ripcord.silenceTimeoutSeconds"
    static let silenceAutoStopSeconds = "ripcord.silenceAutoStopSeconds"
    static let transcriptFormat = "ripcord.transcriptFormat"
    static let removeFillerWords = "ripcord.removeFillerWords"
    static let diarizationQuality = "ripcord.diarizationQuality"
    static let speechThreshold = "ripcord.speechThreshold"
    static let minSegmentDuration = "ripcord.minSegmentDuration"
    static let minGapDuration = "ripcord.minGapDuration"
    static let filePrefix = "ripcord.filePrefix"
    static let recordingNameHistory = "ripcord.recordingNameHistory"
    static let appearanceOverride = "ripcord.appearanceOverride"
    static let liveTranscriptEnabled = "ripcord.liveTranscriptEnabled"
    static let autoLiveTranscript = "ripcord.autoLiveTranscript"
    static let liveTranscriptChunkSize = "ripcord.liveTranscriptChunkSize"
    static let liveTranscriptRightContext = "ripcord.liveTranscriptRightContext"
    static let liveTranscriptMinContext = "ripcord.liveTranscriptMinContext"
    static let liveTranscriptConfirmThreshold = "ripcord.liveTranscriptConfirmThreshold"
    static let modelDownloadPromptDismissed = "ripcord.modelDownloadPromptDismissed"
    static let mainPanelRecentsHeight = "ripcord.mainPanelRecentsHeight"
    static let micLatencySettings = "ripcord.micLatencySettings"
    static let pendingMicRestoreUID = "ripcord.pendingMicRestoreUID"
    static let postRecordingTranscriptionMode = "ripcord.postRecordingTranscriptionMode"
}

enum SpeakerSensitivity: String, CaseIterable {
    case low, medium, high

    /// Maps to DiarizerConfig.clusteringThreshold
    var clusteringThreshold: Float {
        switch self {
        case .low: return 0.5
        case .medium: return 0.7
        case .high: return 0.9
        }
    }
}

struct TranscriptionConfig: Equatable {
    var asrModelVersion: ModelVersion = .v3
    var diarizationEnabled: Bool = true
    var diarizationEngine: DiarizationEngine = .offline
    var speakerSensitivity: SpeakerSensitivity = .medium
    var expectedSpeakerCount: Int = -1  // -1 = auto
    var transcriptFormat: OutputFormat = .txt
    var removeFillerWords: Bool = false
    var diarizationQuality: DiarizationQuality = .balanced
    var speechThreshold: Double = 0.5
    var minSegmentDuration: Double = 0.5
    var minGapDuration: Double = 0.0
}

@Observable
final class RecordingManager: @unchecked Sendable {
    private static let recentRecordingsPageSize = 10

    static func sameRecordingURL(_ first: URL, _ second: URL) -> Bool {
        first.resolvingSymlinksInPath().standardizedFileURL
            == second.resolvingSymlinksInPath().standardizedFileURL
    }

    var state: AppState = .starting
    var recordingCaptureWarning: String?
    var autoStopNotice: String?
    private var initialStartupLaunched = false
    @ObservationIgnored private let bufferDurationLock = NSLock()
    @ObservationIgnored private var storedBufferDurationSeconds: Int = 300
    var bufferDurationSeconds: Int {
        get {
            access(keyPath: \.bufferDurationSeconds)
            return bufferDurationLock.withLock { storedBufferDurationSeconds }
        }
        set {
            withMutation(keyPath: \.bufferDurationSeconds) {
                bufferDurationLock.withLock { storedBufferDurationSeconds = newValue }
            }
        }
    }
    var captureDurationSeconds: Int = 300
    var outputFormat: AudioOutputFormat = .wav
    var audioQuality: AudioQuality = .medium
    var micEnabled: Bool {
        get {
            access(keyPath: \.micEnabled)
            return captureSourceLock.withLock { captureSourceState.micEnabled }
        }
        set { setCaptureSourceValue(newValue, at: \.micEnabled, observing: \.micEnabled) }
    }
    var systemCaptureEnabled: Bool {
        get {
            access(keyPath: \.systemCaptureEnabled)
            return captureSourceLock.withLock { captureSourceState.systemCaptureEnabled }
        }
        set { setCaptureSourceValue(newValue, at: \.systemCaptureEnabled, observing: \.systemCaptureEnabled) }
    }
    var nativeMicDebugEnabled: Bool = false
    var channelSplit: Bool = true
    var outputDirectory: URL
    @MainActor private(set) var recentRecordings: [RecordingInfo] = []  // newest first
    var hasMoreRecentRecordings = false
    var isLoadingMoreRecentRecordings = false
    private var recentRecordingsRequestedCount = recentRecordingsPageSize
    private var recentRecordingsLoadGeneration = 0
    var recordingElapsed: TimeInterval = 0
    var micStatus: MicStatus {
        get {
            access(keyPath: \.micStatus)
            return captureSourceLock.withLock { captureSourceState.micStatus }
        }
        set { setCaptureSourceValue(newValue, at: \.micStatus, observing: \.micStatus) }
    }
    var systemMicMode: SystemMicMode = .unavailable
    var waveformAmplitudes: [Float] = Array(repeating: 0, count: 100)
    var waveformBarStates: [BarState] = Array(repeating: .idle, count: 100)
    var filledBarCount: Int = 1
    /// Absolute visible capture window, used by the waveform handles. Values
    /// are snapshots, never array offsets, so a rolling buffer cannot make a
    /// drag select the wrong audio.
    var visibleCaptureRange = CaptureFrameRange(0, 0)
    var pausedSelectionRange: CaptureFrameRange?
    var recordingSelectedRanges: [CaptureFrameRange] = []
    @MainActor private(set) var isEditingLatestRecording = false
    @MainActor private(set) var latestRecordingEditRange: CaptureFrameRange?
    @MainActor private(set) var latestRecordingEditVisibleRange: CaptureFrameRange?
    @MainActor private(set) var latestRecordingEditWaveformAmplitudes: [Float]?
    @MainActor private(set) var latestRecordingEditWaveformStates: [BarState]?
    @MainActor private(set) var latestRecordingEditFilledBarCount: Int?
    @MainActor var hasEditableLatestRecording: Bool { latestFinalizedDescriptor != nil }
    @MainActor var latestRecordingBoundaryRange: CaptureFrameRange? {
        guard let descriptor = latestFinalizedDescriptor,
              let start = descriptor.sourceStart,
              let end = descriptor.sourceEnd else { return nil }
        return CaptureFrameRange(start, end)
    }
    @MainActor private(set) var isApplyingLatestRecordingEdit = false
    @MainActor private(set) var latestRecordingEditError: String?
    var systemLevel: Float = 0
    var micLevel: Float = 0
    var selectedMicUID: String?
    private var pendingMicRestoreUID: String?
    var micLatencyEstimate: AudioLatencyEstimate?
    private var micLatencySettingsByUID: [String: MicLatencySettings] = [:]
    var postRecordingTranscriptionMode: PostRecordingTranscriptionMode = .none
    private(set) var pendingPostRecordingTranscription: RecordingInfo?
    private(set) var postRecordingTranscriptionPromptRequested = false
    private(set) var postRecordingTranscriptionError: String?
    var isFinalizingRecording = false
    private var postRecordingTranscriptionPromptOwner: UUID?
    var transcriptionConfig: TranscriptionConfig = TranscriptionConfig()
    var silenceAutoPauseEnabled: Bool = true
    var silenceThreshold: Float = 0.01
    var silenceTimeoutSeconds: Double = 3.0
    var silenceAutoStopSeconds: Int = 1800
    var isSilencePaused: Bool = false
    var filePrefix: String = "ripcord"
    var recordingName: String = ""
    var nameHistory: [String] = []
    var liveTranscriptEnabled: Bool = false
    var autoLiveTranscript: Bool = false
    var liveTranscriptClientCount: Int = 0
    var liveTranscriptChunkSize: Double = 3.0
    var liveTranscriptRightContext: Double = 1.0
    var liveTranscriptMinContext: Double = 5.0
    var liveTranscriptConfirmThreshold: Double = 0.65
    private var autoLiveTranscriptStartedForRecording = false
    private var skipAutomaticTranscriptionForRecording = false

    let transcriptionService = TranscriptionService()
    private(set) var speakerProfileStore: SpeakerProfileStore
    let deviceEnumerator = AudioDeviceEnumerator()

    private let systemCapture = SystemAudioCapture()
    private let micCapture = MicrophoneCapture()
    private struct CaptureSourceState {
        var micEnabled = true
        var systemCaptureEnabled = true
        var micStatus: MicStatus = .off
    }
    private let captureSourceLock = NSLock()
    @ObservationIgnored private var captureSourceState = CaptureSourceState()
    @ObservationIgnored private var captureSourceTimeline = CaptureSourceTimeline(
        initial: CaptureSourceAvailability(system: true, mic: false)
    )

    private let micChannelModeStore = MicChannelModeStore()
    private let micGainStore = MicGainStore()
    private let micLatencyStore: MicLatencyStore
    private let latencyEstimateQueue = DispatchQueue(label: "com.vibe.ripcord.latencyEstimate", qos: .utility)

    // CoreAudio callbacks write into these pre-allocated handoffs. A normal
    // queue drains them and performs buffering, waveform, recording, and live
    // transcript work so the real-time threads do not take app-level locks.
    private let systemSampleHandoff = AudioChunkHandoff(capacityFrames: AudioConstants.sampleRateInt * 2)
    private let micSampleHandoff = AudioChunkHandoff(capacityFrames: AudioConstants.sampleRateInt * 2)
    private let audioProcessingQueue = DispatchQueue(label: "com.vibe.ripcord.audiohandoff", qos: .userInitiated)
    private var audioProcessingTimer: DispatchSourceTimer?

    // Dual circular buffers for proper mixing
    private var systemBuffer: CircularAudioBuffer
    private var micBuffer: CircularAudioBuffer

    // Shared waveform tracker — both sources feed peaks here; bars commit on a
    // wall-clock cadence so all 100 slots advance together.
    private var waveformTracker: WaveformTracker

    // Audio-processing queue. Distinguish a late fill of a hole from two
    // competing deliveries for the same source frames, including in pre-roll.
    @ObservationIgnored private var receivedSystemRanges = CaptureLossLedger()
    @ObservationIgnored private var receivedMicRanges = CaptureLossLedger()
    private let inputSignalLock = NSLock()
    @ObservationIgnored private var stopInputSignal: DispatchSemaphore?
    private let captureLossLock = NSLock()
    @ObservationIgnored private var systemCaptureLosses = CaptureLossLedger()
    @ObservationIgnored private var micCaptureLosses = CaptureLossLedger()
    // Raw source coordinates used to encode or to prove selected audio silent.
    @ObservationIgnored private var writtenSystemRanges = CaptureLossLedger()
    @ObservationIgnored private var writtenMicRanges = CaptureLossLedger()

    // Live transcript streaming
    private(set) var liveTranscriptStream: LiveTranscriptStream?
    @MainActor private(set) var liveTranscriptSetupInProgress = false
    private var transcriptSocketServer: TranscriptSocketServer?
    // The audio processing queue owns this pointer and the final handoff drain.
    @ObservationIgnored private var liveTranscriptCaptureStream: LiveTranscriptStream?
    @ObservationIgnored @MainActor private var liveTranscriptStarting: LiveTranscriptStream?
    @ObservationIgnored @MainActor private var liveTranscriptStopTask: Task<Void, Never>?
    @ObservationIgnored @MainActor private var liveTranscriptSettingsTask: Task<SlidingWindowAsrConfig, Error>?

    @MainActor
    var liveTranscriptIsActive: Bool {
        liveTranscriptEnabled
            && liveTranscriptStream != nil
            && transcriptState.hasActiveSource(
                systemEnabled: systemCaptureEnabled,
                microphoneAvailable: micEnabled && micStatus == .active
            )
    }

    // App-scoped transcript state — survives window close/open so reopening
    // doesn't replay the backlog word-by-word.
    let transcriptState: TranscriptState

    // Dedicated write queue for off-thread file I/O
    private let writeQueue = DispatchQueue(label: "com.vibe.ripcord.writequeue")
    private let activeOutputLock = NSLock()
    @ObservationIgnored private var activeOutputURL: URL?
    private var writer: AudioFileWriter?  // Only accessed on writeQueue
    private var writeError: Error?         // Only accessed on writeQueue
#if DEBUG
    private var captureLossTotalsForTesting: (gaps: Int, frames: Int, uncertainGaps: Int)?
#endif
    private var writeTimer: DispatchSourceTimer?  // Only accessed on writeQueue

    private var effectiveMicAdvanceFrames = 0
    private var lastObservedDefaultInputID: AudioDeviceID?

    // Channel split snapshot — only accessed on writeQueue
    private var splitEnabled: Bool = true

    // writeQueue. Only the encoder's pass can commit a cut to the file.
    @ObservationIgnored private var encodingFilter: RecordingSilenceFilter?
    @ObservationIgnored private var previewFilter: RecordingSilenceFilter?
    @ObservationIgnored private var publishedSilence: (revision: UInt64, paused: Bool)?

    // Pause tracking
    private var pausedDuration: TimeInterval = 0
    private var pauseStartTime: Date?
    @ObservationIgnored private var selectionTimeline = RecordingSelectionTimeline()
    @ObservationIgnored private var emittedThroughSourceFrame: CaptureFrame = 0
    @ObservationIgnored private var encodedRanges: [CaptureFrameRange] = []
    @ObservationIgnored private var previewRanges: [CaptureFrameRange] = []
    @ObservationIgnored private var previewThrough: CaptureFrame = 0
    @ObservationIgnored private var selectionRevision: UInt64 = 0
    @ObservationIgnored private var previewNeedsReset = false
    @ObservationIgnored private var pendingStopFrame: CaptureFrame?
    private var systemRetentionCursor: CaptureFrame = 0 // writeQueue
    private var micRetentionCursor: CaptureFrame = 0 // writeQueue
    private static let recordingRetentionFrames = 30 * AudioConstants.sampleRateInt
    private static let micRetentionLookbehind = CaptureFrame(AudioConstants.sampleRateInt / 4)
    private let selectionTimelineLock = NSLock()
    private var recordingSplitSnapshot = true
    private var recordingFormatSnapshot: AudioOutputFormat = .wav
    private var recordingQualitySnapshot: AudioQuality = .medium
    @ObservationIgnored private var recordingMicAlignment = FinalizedMicAlignment() // writeQueue
    @MainActor private var latestFinalizedDescriptor: FinalizedRecordingDescriptor?
    @MainActor @ObservationIgnored private var editableDescriptor: FinalizedRecordingDescriptor?
    @MainActor @ObservationIgnored private var frozenEditCapture: FinalizedEditCapture?
    private static let storageMarginSeconds = 2

    private let captureFrameNow: @Sendable () -> CaptureFrame
    private let stopCoverageTimeout: TimeInterval
    private let defaults: UserDefaults

    // Inline peak tracking for level meters (works during recording too)
    private var systemPeakAccum: Float = 0
    private var micPeakAccum: Float = 0
    private let meterLock = NSLock()

    // Silence auto-stop failsafe state (shared between main thread and audioProcessingQueue)
    @ObservationIgnored private let silenceFailsafeLock = NSLock()
    @ObservationIgnored private var lastAudibleFrame: CaptureFrame?
    @ObservationIgnored private var pausedAtFrame: CaptureFrame?
    @ObservationIgnored private var isActivelyRecording: Bool = false
    @ObservationIgnored private var silenceThresholdSnapshot: Float = 0.01

    // Elapsed timer — only accessed from main thread
    private var recordingStartTime: Date?
    private var elapsedTimer: Timer?
    private var waveformTimer: Timer?

    // Directory monitor for recent recordings
    private var directoryMonitorSource: DispatchSourceFileSystemObject?
    private var directoryMonitorFD: Int32 = -1

    // Signal handlers for clean shutdown on kill
    private var signalSources: [DispatchSourceSignal] = []

    init(defaults: UserDefaults = .standard, startCaptureServices: Bool = true,
         stopCoverageTimeout: TimeInterval = 5,
         captureFrameNow: @escaping @Sendable () -> CaptureFrame = {
             AudioSampleTiming.from(nil, sampleRate: AudioConstants.sampleRate).hostFramePosition
         }) {
        self.defaults = defaults
        self.captureFrameNow = captureFrameNow
        self.stopCoverageTimeout = stopCoverageTimeout
        self.micLatencyStore = MicLatencyStore(key: SettingsKey.micLatencySettings, defaults: defaults)
        let defaultDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents")
            .appendingPathComponent("Ripcord")

        defaults.register(defaults: [
            SettingsKey.bufferDuration: 300,
            SettingsKey.captureDuration: 300,
            SettingsKey.outputFormat: AudioOutputFormat.wav.rawValue,
            SettingsKey.audioQuality: AudioQuality.medium.rawValue,
            SettingsKey.micEnabled: true,
            SettingsKey.systemCaptureEnabled: true,
            SettingsKey.channelSplit: true,
            SettingsKey.outputDirectory: defaultDir.path,
            SettingsKey.launchAtLogin: false,
        ])

        let savedDuration = defaults.integer(forKey: SettingsKey.bufferDuration)
        let duration = savedDuration > 0 ? savedDuration : 300

        // Init buffers first (required before accessing self properties with @Observable)
        systemBuffer = CircularAudioBuffer(
            durationSeconds: duration + Self.storageMarginSeconds,
            sampleRate: AudioConstants.sampleRateInt
        )
        micBuffer = CircularAudioBuffer(
            durationSeconds: duration + Self.storageMarginSeconds,
            sampleRate: AudioConstants.sampleRateInt
        )
        waveformTracker = WaveformTracker(durationSeconds: duration)

        transcriptState = MainActor.assumeIsolated { TranscriptState() }

        let resolvedDir: URL
        if let dirPath = defaults.string(forKey: SettingsKey.outputDirectory), !dirPath.isEmpty {
            resolvedDir = URL(fileURLWithPath: dirPath, isDirectory: true)
        } else {
            resolvedDir = defaultDir
        }
        outputDirectory = resolvedDir

        speakerProfileStore = SpeakerProfileStore(directory: resolvedDir)
        transcriptionService.speakerProfileStore = speakerProfileStore

        bufferDurationSeconds = duration

        let savedCapture = defaults.integer(forKey: SettingsKey.captureDuration)
        captureDurationSeconds = savedCapture > 0 ? min(savedCapture, duration) : duration

        if let formatStr = defaults.string(forKey: SettingsKey.outputFormat),
           let fmt = AudioOutputFormat(rawValue: formatStr) {
            outputFormat = fmt
        }

        if let qualStr = defaults.string(forKey: SettingsKey.audioQuality),
           let q = AudioQuality(rawValue: qualStr) {
            audioQuality = q
        }

        micEnabled = defaults.bool(forKey: SettingsKey.micEnabled)
        systemCaptureEnabled = defaults.bool(forKey: SettingsKey.systemCaptureEnabled)
        nativeMicDebugEnabled = defaults.bool(forKey: SettingsKey.nativeMicDebugEnabled)
        channelSplit = defaults.bool(forKey: SettingsKey.channelSplit)
        selectedMicUID = defaults.string(forKey: SettingsKey.selectedMicUID)
        pendingMicRestoreUID = defaults.string(forKey: SettingsKey.pendingMicRestoreUID)
        micLatencySettingsByUID = micLatencyStore.allSettings()
        if let rawMode = defaults.string(forKey: SettingsKey.postRecordingTranscriptionMode),
           let mode = PostRecordingTranscriptionMode(rawValue: rawMode) {
            postRecordingTranscriptionMode = mode
        } else if defaults.object(forKey: SettingsKey.enableTranscription) != nil {
            // Preserve the old boolean setting for existing installations.
            postRecordingTranscriptionMode = defaults.bool(forKey: SettingsKey.enableTranscription)
                ? .automatic
                : .none
        }

        // Load silence auto-pause and auto-stop settings
        if defaults.object(forKey: SettingsKey.silenceAutoPauseEnabled) != nil {
            silenceAutoPauseEnabled = defaults.bool(forKey: SettingsKey.silenceAutoPauseEnabled)
        }
        let savedThreshold = defaults.float(forKey: SettingsKey.silenceThreshold)
        if savedThreshold > 0 {
            silenceThreshold = savedThreshold
        }
        silenceFailsafeLock.withLock {
            silenceThresholdSnapshot = silenceThreshold
        }
        let savedTimeout = defaults.double(forKey: SettingsKey.silenceTimeoutSeconds)
        if savedTimeout > 0 {
            silenceTimeoutSeconds = savedTimeout
        }
        if defaults.object(forKey: SettingsKey.silenceAutoStopSeconds) != nil {
            silenceAutoStopSeconds = max(0, defaults.integer(forKey: SettingsKey.silenceAutoStopSeconds))
        }

        // Load transcription config
        if let asrStr = defaults.string(forKey: SettingsKey.asrModelVersion),
           let asr = ModelVersion(rawValue: asrStr) {
            transcriptionConfig.asrModelVersion = asr
        }
        if defaults.object(forKey: SettingsKey.diarizationEnabled) != nil {
            transcriptionConfig.diarizationEnabled = defaults.bool(forKey: SettingsKey.diarizationEnabled)
        }
        if let sensStr = defaults.string(forKey: SettingsKey.speakerSensitivity),
           let sens = SpeakerSensitivity(rawValue: sensStr) {
            transcriptionConfig.speakerSensitivity = sens
        }
        let savedSpeakerCount = defaults.integer(forKey: SettingsKey.expectedSpeakerCount)
        if defaults.object(forKey: SettingsKey.expectedSpeakerCount) != nil {
            transcriptionConfig.expectedSpeakerCount = savedSpeakerCount
        }
        if let fmtStr = defaults.string(forKey: SettingsKey.transcriptFormat),
           let fmt = OutputFormat(rawValue: fmtStr) {
            transcriptionConfig.transcriptFormat = fmt
        }
        if defaults.object(forKey: SettingsKey.removeFillerWords) != nil {
            transcriptionConfig.removeFillerWords = defaults.bool(forKey: SettingsKey.removeFillerWords)
        }
        if let qualStr = defaults.string(forKey: SettingsKey.diarizationQuality),
           let qual = DiarizationQuality(rawValue: qualStr) {
            transcriptionConfig.diarizationQuality = qual
        }
        if defaults.object(forKey: SettingsKey.speechThreshold) != nil {
            transcriptionConfig.speechThreshold = defaults.double(forKey: SettingsKey.speechThreshold)
        }
        if defaults.object(forKey: SettingsKey.minSegmentDuration) != nil {
            transcriptionConfig.minSegmentDuration = defaults.double(forKey: SettingsKey.minSegmentDuration)
        }
        if defaults.object(forKey: SettingsKey.minGapDuration) != nil {
            transcriptionConfig.minGapDuration = defaults.double(forKey: SettingsKey.minGapDuration)
        }

        // Load file prefix and name history
        if let savedPrefix = defaults.string(forKey: SettingsKey.filePrefix) {
            filePrefix = savedPrefix
        }
        nameHistory = (defaults.stringArray(forKey: SettingsKey.recordingNameHistory) ?? [])

        // Live transcript
        liveTranscriptEnabled = defaults.bool(forKey: SettingsKey.liveTranscriptEnabled)
        autoLiveTranscript = defaults.bool(forKey: SettingsKey.autoLiveTranscript)
        let savedChunk = (defaults.object(forKey: SettingsKey.liveTranscriptChunkSize) as? Double) ?? 3.0
        let savedRC = (defaults.object(forKey: SettingsKey.liveTranscriptRightContext) as? Double) ?? 1.0
        let savedMinCtx = (defaults.object(forKey: SettingsKey.liveTranscriptMinContext) as? Double) ?? 5.0
        let savedThresh = (defaults.object(forKey: SettingsKey.liveTranscriptConfirmThreshold) as? Double) ?? 0.65
        if (try? LiveTranscriptStream.configuration(
            chunkSeconds: savedChunk, rightContextSeconds: savedRC,
            minContextForConfirmation: savedMinCtx, confirmationThreshold: savedThresh
        )) != nil {
            liveTranscriptChunkSize = savedChunk
            liveTranscriptRightContext = savedRC
            liveTranscriptMinContext = savedMinCtx
            liveTranscriptConfirmThreshold = savedThresh
        }

        guard startCaptureServices else { return }
        refreshSystemMicMode()
        deviceEnumerator.onDevicesChanged = { [weak self] devices in
            self?.handleInputDevicesChanged(devices)
        }
        lastObservedDefaultInputID = deviceEnumerator.defaultInputDeviceID
        handleInputDevicesChanged(deviceEnumerator.inputDevices)
        refreshCurrentMicLatencyEstimate()
        installSignalHandlers()
        startAudioProcessingTimer()
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.shutdown()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    deinit {
        audioProcessingTimer?.cancel()
        writeTimer?.cancel()
        elapsedTimer?.invalidate()
        waveformTimer?.invalidate()
    }

    // MARK: - Public Interface

    /// Called once from ContentView.onAppear; guards against duplicate launches
    /// when MenuBarExtra recreates the view during permission dialogs.
    func startBufferingOnce() async {
        guard !initialStartupLaunched else { return }
        initialStartupLaunched = true
        await startBuffering()
    }

    func startBuffering() async {
        // Snapshot config from @Observable properties on MainActor before doing async work
        let wantsMic = await MainActor.run { micEnabled }

        // Request mic permission upfront BEFORE system capture. On macOS 15,
        // aggregate device creation can trigger an unexpected mic permission dialog.
        // By requesting here first, the permission is already granted by the time
        // system capture (and later startMic) runs — avoiding duplicate prompts.
        var micGranted = false
        if wantsMic {
            micGranted = await MicrophoneCapture.requestPermission()
            if !micGranted {
                await MainActor.run { self.micStatus = .permissionDenied }
            }
        }

        // Set up audio callbacks
        systemCapture.onSamples = { [weak self] samples, timing in
            self?.systemSampleHandoff.write(samples, timing: timing)
        }
        micCapture.onSamples = { [weak self] samples, timing in
            self?.micSampleHandoff.write(samples, timing: timing)
        }

        // Coordinate mic AUHAL with system capture restarts.
        // When the system capture's aggregate device restarts (output device
        // change), we must also cycle the mic AUHAL so both input sessions
        // tear down together. Otherwise IOState escalates from [1, 0] to
        // [2, 0] which blocks VoiceProcessingIO in meeting apps.
        //
        // Suppress the mic's independent restart immediately when a route
        // change is detected — before the 2s debounce. This prevents the
        // mic from restarting on its own (via its default-input listener)
        // before the coordinated cycle runs.
        systemCapture.onRouteChangeDetected = { [weak self] in
            self?.micCapture.suppressRestart()
        }
        systemCapture.onWillRestart = { [weak self] in
            self?.micCapture.stop()
        }
        systemCapture.onDidRestart = { [weak self] in
            guard let self else { return }
            self.micCapture.unsuppressRestart()
            let wantsMic = await MainActor.run { self.micEnabled }
            guard wantsMic else { return }
            await self.startMic()
        }

        let wantsSystemCapture = await MainActor.run { systemCaptureEnabled }
        if wantsSystemCapture {
            do {
                try await systemCapture.start()
            } catch {
                await MainActor.run {
                    self.state = .error("System audio: \(error.localizedDescription)")
                }
                return
            }
        } else {
            logger.error("System audio capture disabled by \(SettingsKey.systemCaptureEnabled, privacy: .public)")
        }

        // Start mic capture if enabled and permission was granted
        if micGranted {
            await startMic()
        }

        await MainActor.run {
            self.state = .buffering
        }

        // Ensure output directory exists before loading recordings or monitoring it
        let dir = await MainActor.run { outputDirectory }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        await loadRecentRecordings(reset: true)
        await MainActor.run {
            transcriptionService.loadPendingSpeakers(in: outputDirectory)
            startDirectoryMonitor()
        }

        // Start the control/transcript socket server (always on for remote control)
        await startControlSocket()

        if !transcriptionService.modelsReady
            && TranscriptionService.modelsExistOnDisk(config: transcriptionConfig) {
            Task {
                await transcriptionService.prepareModels(config: transcriptionConfig, fromCache: true)
                // Auto-start live transcript if enabled and models are now ready
                if await MainActor.run(body: { self.liveTranscriptEnabled })
                    && transcriptionService.modelsReady {
                    await startLiveTranscript()
                }
            }
        } else if transcriptionService.modelsReady && liveTranscriptEnabled {
            Task { await startLiveTranscript() }
        }
    }

    private func loadRecentRecordings(reset: Bool = false) async {
        let request = await MainActor.run { () -> (URL, Int, Int, [URL: RecordingInfo]) in
            if reset {
                recentRecordingsRequestedCount = Self.recentRecordingsPageSize
            }
            recentRecordingsLoadGeneration += 1
            return (
                outputDirectory,
                recentRecordingsRequestedCount,
                recentRecordingsLoadGeneration,
                Dictionary(uniqueKeysWithValues: recentRecordings.map { ($0.url, $0) })
            )
        }
        let (dir, requestedCount, generation, existingByURL) = request
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let audioExtensions: Set<String> = ["wav", "m4a"]
        let activeURL = activeOutputLock.withLock { activeOutputURL?.resolvingSymlinksInPath().standardizedFileURL }
        let recordings: [(url: URL, size: UInt64, created: Date)] = files
            .filter { audioExtensions.contains($0.pathExtension.lowercased())
                && $0.resolvingSymlinksInPath().standardizedFileURL != activeURL
                && !$0.lastPathComponent.hasSuffix(".native.wav") }
            .compactMap { url in
                guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                      let size = attrs[.size] as? UInt64,
                      let created = attrs[.creationDate] as? Date else { return nil }
                return (url, size, created)
            }
            .sorted { $0.created > $1.created }
        let loaded = recordings.prefix(requestedCount).map { candidate in
            if let existing = existingByURL[candidate.url], existing.fileSize == candidate.size {
                return existing
            }
            let duration = Self.audioDuration(url: candidate.url) ?? 0
            return RecordingInfo(
                url: candidate.url,
                duration: duration,
                fileSize: candidate.size,
                channelsAreSplit: Self.readChannelSplit(for: candidate.url)
            )
        }

        await MainActor.run {
            guard outputDirectory == dir, recentRecordingsLoadGeneration == generation else { return }
            let currentActiveURL = activeOutputLock.withLock { activeOutputURL?.resolvingSymlinksInPath().standardizedFileURL }
            recentRecordings = loaded.filter { $0.url.resolvingSymlinksInPath().standardizedFileURL != currentActiveURL }
            hasMoreRecentRecordings = recordings.count > loaded.count
        }
    }

    func loadMoreRecentRecordings() async {
        let shouldLoad = await MainActor.run { () -> Bool in
            guard hasMoreRecentRecordings, !isLoadingMoreRecentRecordings else { return false }
            isLoadingMoreRecentRecordings = true
            recentRecordingsRequestedCount += Self.recentRecordingsPageSize
            return true
        }
        guard shouldLoad else { return }
        await loadRecentRecordings()
        await MainActor.run {
            isLoadingMoreRecentRecordings = false
        }
    }

    private func startDirectoryMonitor() {
        stopDirectoryMonitor()
        let dir = outputDirectory
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        directoryMonitorFD = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename], queue: .main
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // Skip reload while recording — stopRecording handles list insertion itself,
            // and the file write/finalize events would cause stale or duplicate entries.
            if self.state == .recording || self.state == .paused || self.isFinalizingRecording { return }
            Task { await self.loadRecentRecordings() }
        }
        source.setCancelHandler { close(fd) }
        directoryMonitorSource = source
        source.resume()
    }

    private func stopDirectoryMonitor() {
        directoryMonitorSource?.cancel()
        directoryMonitorSource = nil
        directoryMonitorFD = -1
    }

    private static func audioDuration(url: URL) -> Double? {
        if let audioFile = try? AVAudioFile(forReading: url) {
            let sampleRate = audioFile.processingFormat.sampleRate
            guard sampleRate > 0 else { return nil }
            return Double(audioFile.length) / sampleRate
        }
        // Fall back to AVAsset for video/media containers
        let asset = AVURLAsset(url: url)
        let d = asset.duration  // sync property deprecated but async load() unusable from sync context
        guard d.timescale > 0 else { return nil }
        let s = CMTimeGetSeconds(d)
        return s.isFinite ? s : nil
    }

    private struct RecordingChannelMetadata: Codable {
        let version: Int
        let channelsAreSplit: Bool
    }

    private static func recordingChannelMetadataURL(for recordingURL: URL) -> URL {
        let directory = recordingURL.deletingLastPathComponent()
        let stem = recordingURL.deletingPathExtension().lastPathComponent
        return directory.appendingPathComponent(".\(stem).ripcord.json")
    }

    private static func readChannelSplit(for recordingURL: URL) -> Bool? {
        let metadataURL = recordingChannelMetadataURL(for: recordingURL)
        guard let data = try? Data(contentsOf: metadataURL),
              let metadata = try? JSONDecoder().decode(RecordingChannelMetadata.self, from: data),
              metadata.version == 1 else { return nil }
        return metadata.channelsAreSplit
    }

    private static func writeChannelSplit(_ split: Bool, for recordingURL: URL) {
        let metadata = RecordingChannelMetadata(version: 1, channelsAreSplit: split)
        guard let data = try? JSONEncoder().encode(metadata) else { return }
        try? data.write(to: recordingChannelMetadataURL(for: recordingURL), options: .atomic)
    }

    static func fingerprint(for url: URL) -> FinalizedRecordingDescriptor.Fingerprint? {
        var fileStat = stat()
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? UInt64,
              let modificationDate = attributes[.modificationDate] as? Date,
              lstat(url.path, &fileStat) == 0 else { return nil }
        return FinalizedRecordingDescriptor.Fingerprint(
            size: size,
            modificationDate: modificationDate,
            device: Int64(fileStat.st_dev), inode: fileStat.st_ino,
            changeSeconds: Int64(fileStat.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(fileStat.st_ctimespec.tv_nsec)
        )
    }

    private static func synchronizeFile(at url: URL) throws {
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func synchronizeDirectory(containing url: URL) {
        let descriptor = open(url.deletingLastPathComponent().path, O_RDONLY)
        guard descriptor >= 0 else { return }
        _ = fsync(descriptor)
        close(descriptor)
    }

    func transcriptURLs(for audioURL: URL) -> [URL] {
        let directory = audioURL.deletingLastPathComponent()
        let stem = audioURL.deletingPathExtension().lastPathComponent
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let extensions = Set(OutputFormat.allCases.map(\.rawValue))
        return files.filter { url in
            guard extensions.contains(url.pathExtension.lowercased()) else { return false }
            let candidate = url.deletingPathExtension().lastPathComponent
            guard candidate == stem || candidate.hasPrefix(stem + "-") else { return false }
            if candidate == stem { return true }
            return Int(candidate.dropFirst(stem.count + 1)) != nil
        }
    }

    @MainActor
    func startRecording() {
        guard state == .buffering, !isEditingLatestRecording, !isApplyingLatestRecordingEdit,
              !isFinalizingRecording else { return }
        recordingCaptureWarning = nil
        autoStopNotice = nil
        let commandFrame = captureFrameNow()
        let sources = captureSourceLock.withLock { captureSourceState }
        guard sources.systemCaptureEnabled || (sources.micEnabled && sources.micStatus == .active) else {
            state = .error("No active audio input is available for recording.")
            return
        }
        logger.error("Recording started")
        postRecordingTranscriptionPromptRequested = false
        postRecordingTranscriptionError = nil
        pendingPostRecordingTranscription = nil
        postRecordingTranscriptionPromptOwner = nil
        refreshSystemMicMode()
        if systemMicMode.isVoiceIsolation {
            logger.error("Recording while macOS Mic Mode is Voice Isolation; non-voice USB inputs may be attenuated")
        }
        let skipAutomaticTranscription = shouldSkipAutomaticTranscriptionForCurrentInput()
        skipAutomaticTranscriptionForRecording = skipAutomaticTranscription
        autoLiveTranscriptStartedForRecording = false
        if skipAutomaticTranscription, let device = currentSelectedMicDevice() {
            logger.info("Skipping automatic transcription for USB audio input: \(device.name, privacy: .public)")
        }

        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "T", with: "_")
            .prefix(19)

        var parts: [String] = []
        let trimmedPrefix = filePrefix.trimmingCharacters(in: .whitespaces)
        if !trimmedPrefix.isEmpty {
            parts.append(trimmedPrefix)
        }
        parts.append(String(timestamp))
        let stem = parts.joined(separator: "_")

        let outputDir = outputDirectory

        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            state = .error("Cannot create output directory: \(error.localizedDescription)")
            return
        }

        let fileURL = availableRecordingURL(in: outputDir, stem: stem, fileExtension: outputFormat.fileExtension)
        let newWriter = AudioFileWriter(url: fileURL, format: outputFormat, quality: audioQuality)

        do {
            try newWriter.open()
        } catch {
            state = .error("Failed to create recording: \(error)")
            return
        }
        activeOutputLock.withLock { activeOutputURL = fileURL }

        if nativeMicDebugEnabled {
            let nativeDebugURL = fileURL
                .deletingPathExtension()
                .appendingPathExtension("native.wav")
            do {
                try micCapture.startNativeDebugRecording(url: nativeDebugURL)
            } catch {
                logger.error("Native mic debug recording could not start: \(error.localizedDescription)")
            }
        }

        // Select buffered audio on the canonical capture timeline. It remains
        // unwritten while it is visible, which is what makes later Out edits
        // reversible without truncating WAV/M4A files.
        let captureFrames = captureDurationSeconds * AudioConstants.sampleRateInt
        let micAdvanceFrames = currentEffectiveMicLatencyFrames()
        let (systemHoldStart, micHoldStart, holdsReady) = audioProcessingQueue.sync {
            flushAudioHandoffs()
            let visible = initialRecordingCaptureRange()
            let end = visible.isEmpty ? commandFrame : min(visible.end, commandFrame)
            let desiredStart = end - CaptureFrame(captureFrames)
            let knownStart = visible.isEmpty ? end : min(end, max(visible.start, desiredStart))
            let lostStart = earliestRelevantCaptureLoss(in: CaptureFrameRange(desiredStart, knownStart),
                                                        micAdvanceFrames: micAdvanceFrames)
            let initialStart = min(knownStart, lostStart ?? knownStart)
            // A second source can first deliver the middle of pre-roll. Leave
            // room for the missing prefix when its capture history requires it.
            let initial = CaptureFrameRange(initialStart, max(end, initialStart + 1))
            let inputs = requiredRecordingInputs(in: initial, micAdvanceFrames: micAdvanceFrames) ?? []
            let systemVisibleStart = max(initialStart, systemBuffer.visibleRange?.start ?? initialStart)
            let systemStart = min(systemVisibleStart, inputs.first(where: { $0.source == .system })?.raw.start ?? systemVisibleStart)
            let micWanted = initialStart - Self.micRetentionLookbehind
            let micVisibleStart = max(micWanted, micBuffer.visibleRange?.start ?? micWanted)
            let micStart = min(micVisibleStart, inputs.first(where: { $0.source == .mic })?.raw.start ?? micVisibleStart)
            let systemReady = systemBuffer.beginRecordingRetention(from: systemStart, extraFrames: Self.recordingRetentionFrames)
            let micReady = micBuffer.beginRecordingRetention(from: micStart, extraFrames: Self.recordingRetentionFrames)
            if !systemReady || !micReady {
                if systemReady { systemBuffer.endRecordingRetention() }
                if micReady { micBuffer.endRecordingRetention() }
            } else {
                captureLossLock.withLock {
                    writtenSystemRanges = CaptureLossLedger()
                    writtenMicRanges = CaptureLossLedger()
                }
                selectionTimelineLock.withLock {
                    selectionTimeline.start(with: CaptureFrameRange(initialStart, end))
                    emittedThroughSourceFrame = initialStart
                    encodedRanges.removeAll()
                    previewRanges.removeAll()
                    previewThrough = initialStart
                    selectionRevision &+= 1
                    previewNeedsReset = false
                    pendingStopFrame = nil
                }
            }
            return (systemStart, micStart, systemReady && micReady)
        }
        guard holdsReady else {
            _ = try? newWriter.finalize()
            activeOutputLock.withLock { activeOutputURL = nil }
            state = .error("Could not retain audio for the recording.")
            return
        }
        recordingSelectedRanges = selectionTimelineLock.withLock {
            selectionTimeline.selectedRanges(at: commandFrame)
        }
        latestFinalizedDescriptor = nil
        recordingSplitSnapshot = channelSplit
        recordingFormatSnapshot = outputFormat
        recordingQualitySnapshot = audioQuality

        // Mark back-record bars as recorded and set state for new bars
        let barsInCapture = min(100, captureDurationSeconds * 100 / max(1, bufferDurationSeconds))
        waveformTracker.markRecentBars(barsInCapture, state: .recorded)
        waveformTracker.setBarState(.recorded)

        // Snapshot settings for writeQueue (read from main thread before dispatch)
        let split = channelSplit
        let silenceOn = silenceAutoPauseEnabled
        let silenceThresh = silenceThreshold
        let silenceTimeout = silenceTimeoutSeconds

        writeQueue.async { [weak self] in
            guard let self else { return }
            self.writer = newWriter
            self.writeError = nil
            self.systemRetentionCursor = systemHoldStart
            self.micRetentionCursor = micHoldStart
            self.effectiveMicAdvanceFrames = micAdvanceFrames
            self.recordingMicAlignment = FinalizedMicAlignment(constantAdvanceFrames: micAdvanceFrames)
            self.splitEnabled = split
            self.encodingFilter = silenceOn ? RecordingSilenceFilter(
                threshold: silenceThresh, timeoutFrames: Int(silenceTimeout * AudioConstants.sampleRate)
            ) : nil
            self.previewFilter = self.encodingFilter

            // Start write timer (fires every 50ms on writeQueue)
            let timer = DispatchSource.makeTimerSource(queue: self.writeQueue)
            timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in
                self?.updateRecordingWriter()
            }
            timer.resume()
            self.writeTimer = timer
        }

        // Update state and start elapsed timer
        silenceFailsafeLock.withLock {
            lastAudibleFrame = commandFrame
            pausedAtFrame = nil
            isActivelyRecording = true
            silenceThresholdSnapshot = silenceThreshold
        }
        state = .recording
        isSilencePaused = false
        recordingStartTime = Date()
        recordingElapsed = 0
        pausedDuration = 0
        pauseStartTime = nil
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let start = self.recordingStartTime else { return }
                if self.checkSilenceAutoStopIfNeeded() { return }
                guard self.state != .paused else { return }
                self.recordingElapsed = Date().timeIntervalSince(start) - self.pausedDuration
            }
        }

        if autoLiveTranscript && !liveTranscriptEnabled && !skipAutomaticTranscription {
            autoLiveTranscriptStartedForRecording = true
            Task { @MainActor [weak self] in
                guard let self, self.autoLiveTranscriptStartedForRecording,
                      self.state == .recording || self.state == .paused else { return }
                await self.setLiveTranscriptEnabled(true)
            }
        }
    }

    @MainActor
    @discardableResult
    func checkSilenceAutoStopIfNeeded() -> Bool {
        guard silenceAutoStopSeconds > 0,
              (state == .recording || state == .paused),
              !isFinalizingRecording else { return false }
        // A callback may already have published speech while its handoff is
        // still waiting for the audio-processing queue. Drain before deciding.
        if state == .recording { audioProcessingQueue.sync { flushAudioHandoffs() } }
        guard silenceAutoStopSeconds > 0,
              (state == .recording || state == .paused),
              !isFinalizingRecording else { return false }
        let timeoutFrames = CaptureFrame(silenceAutoStopSeconds) * CaptureFrame(AudioConstants.sampleRateInt)
        let now = captureFrameNow()
        let (lastAudible, pausedAt) = silenceFailsafeLock.withLock {
            (lastAudibleFrame, pausedAtFrame)
        }
        if state == .recording, let ref = lastAudible, now - ref >= timeoutFrames {
            logger.error("Auto-stopping recording after \(self.silenceAutoStopSeconds)s of silence")
            autoStopNotice = "Recording auto-stopped after \(Self.formatAutoStopDuration(silenceAutoStopSeconds)) of silence."
            stopRecording(suppressTranscriptionPrompt: true)
            return true
        }
        if state == .paused, let ref = pausedAt, now - ref >= timeoutFrames {
            logger.error("Auto-stopping recording after \(self.silenceAutoStopSeconds)s paused")
            autoStopNotice = "Recording auto-stopped after \(Self.formatAutoStopDuration(silenceAutoStopSeconds)) paused."
            stopRecording(suppressTranscriptionPrompt: true)
            return true
        }
        return false
    }

    static func formatAutoStopDuration(_ seconds: Int) -> String {
        if seconds >= 3600 && seconds % 3600 == 0 {
            return "\(seconds / 3600) hr"
        }
        if seconds >= 60 && seconds % 60 == 0 {
            return "\(seconds / 60) min"
        }
        return "\(seconds)s"
    }

    func stopRecording(promptHostID: UUID? = nil, suppressTranscriptionPrompt: Bool = false) {
        guard (state == .recording || state == .paused), !isFinalizingRecording else { return }
        logger.error("Recording stopping")
        silenceFailsafeLock.withLock {
            lastAudibleFrame = nil
            pausedAtFrame = nil
            isActivelyRecording = false
        }
        let coverageDeadline = DispatchTime.now() + stopCoverageTimeout
        let stopFrame = selectionTimelineLock.withLock {
            let frame = captureFrameNow()
            if nativeMicDebugEnabled { micCapture.stopNativeDebugRecording() }
            pendingStopFrame = frame
            selectionTimeline.stop(at: frame)
            selectionRevision &+= 1
            return frame
        }
        _ = systemBuffer.freezeRecordingRetention(through: stopFrame)
        _ = micBuffer.freezeRecordingRetention(through: stopFrame + Self.micRetentionLookbehind)

        if autoLiveTranscriptStartedForRecording && liveTranscriptEnabled {
            Task { await setLiveTranscriptEnabled(false) }
        }
        autoLiveTranscriptStartedForRecording = false
        let skipAutomaticTranscription = skipAutomaticTranscriptionForRecording
        skipAutomaticTranscriptionForRecording = false
        let transcriptionMode = postRecordingTranscriptionMode
        let shouldPrompt = !suppressTranscriptionPrompt
            && transcriptionService.modelsReady
            && !skipAutomaticTranscription
            && transcriptionMode == .prompt
        postRecordingTranscriptionPromptRequested = shouldPrompt
        postRecordingTranscriptionError = nil
        pendingPostRecordingTranscription = nil
        postRecordingTranscriptionPromptOwner = shouldPrompt ? promptHostID : nil

        // Finalize any ongoing pause
        if let pauseStart = pauseStartTime {
            pausedDuration += Date().timeIntervalSince(pauseStart)
            pauseStartTime = nil
        }

        // Stop elapsed timer (main thread)
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartTime = nil
        recordingElapsed = 0
        isSilencePaused = false
        pausedSelectionRange = nil
        recordingSelectedRanges = []

        // Dim recorded/paused bars to prior variants, set new bars to idle
        waveformTracker.dimAllBars()
        waveformTracker.setBarState(.idle)

        // Publish the stopped state before finalization so the UI can present the
        // transcription controls while the file is still being finalized.
        isFinalizingRecording = true
        state = .buffering

        // Apply recording name (user may have typed it during recording)
        let sanitizedName = Self.sanitizeRecordingName(recordingName)
        addToNameHistory(sanitizedName)
        recordingName = ""

        // Flush remaining samples, cancel the timer, and finalize the writer off
        // the main thread. The completion returns to the main queue only after
        // the file is complete.
        writeQueue.async { [weak self] in
            guard let self else { return }
            var finalizedInfo: RecordingInfo?
            var failureMessage: String?

            self.writeTimer?.cancel()
            self.writeTimer = nil
            // Freezing the manual selection does not seal the input. Keep servicing
            // callbacks until every selected interval, including automatic silence
            // cuts, has exact PCM coverage from all required sources.
            let signal = DispatchSemaphore(value: 0)
            self.inputSignalLock.withLock { self.stopInputSignal = signal }
            self.audioProcessingQueue.sync { self.flushAudioHandoffs() }
            while !self.processRecording(through: stopFrame, at: stopFrame, preview: false) {
                if DispatchTime.now() >= coverageDeadline || signal.wait(timeout: coverageDeadline) == .timedOut {
                    self.audioProcessingQueue.sync { self.flushAudioHandoffs() }
                    if !self.processRecording(through: stopFrame, at: stopFrame, preview: false, fillMissing: true) {
                        self.writeError = RecordingError.inputNotCaughtUp
                    }
                    break
                }
            }
            self.inputSignalLock.withLock { self.stopInputSignal = nil }
            let finalizedSpans = self.selectionTimelineLock.withLock {
                var output: CaptureFrame = 0
                return self.encodedRanges.map { range in
                    defer { output += CaptureFrame(range.count) }
                    return SourceOutputSpan(source: range, outputStart: output)
                }
            }
            if finalizedSpans.isEmpty, self.writeError == nil { self.writeError = RecordingError.noSelectedAudio }
            if let writer = self.writer {
                do {
                    finalizedInfo = try writer.finalize()
                } catch {
                    failureMessage = error.localizedDescription
                }
            } else {
                failureMessage = RecordingError.noWriter.localizedDescription
            }

            // Seal after the codec has flushed. Check even the ranges that the
            // encoder skipped as silence, in the same drain that releases the holds.
            var captureWarning: String?
            let captureError: Error? = self.audioProcessingQueue.sync {
                self.flushAudioHandoffs()
                let totals = self.captureLossLock.withLock {
                    var total = 0
                    var count = 0
                    var uncertain = 0
                    for (written, losses) in [(self.writtenSystemRanges, self.systemCaptureLosses), (self.writtenMicRanges, self.micCaptureLosses)] {
                        var selected = CaptureLossLedger()
                        for range in written.ranges.compactMap({ $0 }) {
                            for overlap in losses.overlapsWithCertainty(in: range) {
                                selected.record(overlap.range, isUncertain: overlap.isUncertain)
                            }
                        }
                        for range in selected.ranges.compactMap({ $0 }) {
                            count += 1
                            total += range.count
                        }
                        for _ in selected.uncertainRanges {
                            uncertain += 1
                            // Uncertain bounds are deliberately excluded from exact duration totals.
                        }
                    }
                    return (count, total, uncertain)
                }
#if DEBUG
                self.captureLossTotalsForTesting = (totals.0, totals.1, totals.2)
#endif
                if totals.0 > 0 || totals.2 > 0 {
                    let exact = totals.0 > 0
                        ? String(format: "%d exact gap(s), %.2f seconds total", totals.0, Double(totals.1) / AudioConstants.sampleRate)
                        : "no exact duration available"
                    let approximate = totals.2 > 0 ? "; plus \(totals.2) uncertain/overflow bound(s)" : ""
                    captureWarning = "Audio capture loss: \(exact)\(approximate)."
                }
                let systemError = self.systemBuffer.endRecordingRetention()
                let micError = self.micBuffer.endRecordingRetention()
                return systemError ?? micError
            }
            if let error = self.writeError ?? captureError {
                failureMessage = error.localizedDescription
                finalizedInfo = nil
            }

            let finalizedMicAdvanceFrames = self.recordingMicAlignment.constantAdvanceFrames
            let partialFileURL = self.writer?.url
            self.writer = nil
            self.writeError = nil

            if failureMessage != nil, let fileURL = partialFileURL, FileManager.default.fileExists(atPath: fileURL.path) {
                let partialURL = availableRecordingURL(
                    in: fileURL.deletingLastPathComponent(), stem: fileURL.lastPathComponent,
                    fileExtension: "incomplete"
                )
                do {
                    try FileManager.default.moveItem(at: fileURL, to: partialURL)
                    failureMessage! += " Partial file: \(partialURL.lastPathComponent)"
                } catch {
                    failureMessage! += " Partial file could not be renamed: \(fileURL.lastPathComponent)"
                }
            }
            if var info = finalizedInfo, !sanitizedName.isEmpty {
                let ext = info.url.pathExtension
                let stem = info.url.deletingPathExtension().lastPathComponent
                let newFilename = stem + "_" + sanitizedName + "." + ext
                let newURL = info.url.deletingLastPathComponent().appendingPathComponent(newFilename)
                do {
                    try FileManager.default.moveItem(at: info.url, to: newURL)
                    info.url = newURL
                    finalizedInfo = info
                } catch {
                    // Rename failed; keep original filename
                }
            }

            self.activeOutputLock.withLock { self.activeOutputURL = nil }

            DispatchQueue.main.async { [weak self] in
                self?.finishStoppingRecording(
                    info: finalizedInfo,
                    failureMessage: failureMessage,
                    finalizedSpans: finalizedSpans,
                    finalizedMicAdvanceFrames: finalizedMicAdvanceFrames,
                    captureWarning: captureWarning,
                    skipAutomaticTranscription: skipAutomaticTranscription,
                    transcriptionMode: transcriptionMode
                )
            }
        }
    }

    @MainActor
    private func finishStoppingRecording(
        info: RecordingInfo?,
        failureMessage: String?,
        finalizedSpans: [SourceOutputSpan],
        finalizedMicAdvanceFrames: Int?,
        captureWarning: String?,
        skipAutomaticTranscription: Bool,
        transcriptionMode: PostRecordingTranscriptionMode
    ) {
        isFinalizingRecording = false

        guard var info else {
            let message = failureMessage ?? "Unknown recording error"
            logger.error("Recording failed: \(message)")
            state = .error("Recording failed: \(message)")
            cancelPendingPostRecordingTranscription()
            return
        }

        info.channelsAreSplit = recordingSplitSnapshot
        Self.writeChannelSplit(recordingSplitSnapshot, for: info.url)

        logger.error("Recording stopped: \(info.url.lastPathComponent) (\(info.formattedDuration), \(info.formattedSize))")
        recentRecordings.removeAll { $0.url == info.url }
        recentRecordings.insert(info, at: 0)
        defaults.set(true, forKey: SettingsKey.hasRecordedBefore)
        if let fingerprint = Self.fingerprint(for: info.url) {
            latestFinalizedDescriptor = FinalizedRecordingDescriptor(
                recording: info,
                spans: finalizedSpans,
                split: recordingSplitSnapshot,
                format: recordingFormatSnapshot,
                quality: recordingQualitySnapshot,
                micAdvanceFrames: finalizedMicAdvanceFrames,
                fingerprint: fingerprint
            )
        } else {
            latestFinalizedDescriptor = nil
        }
        state = .buffering
        recordingCaptureWarning = captureWarning
        postRecordingTranscriptionError = nil
        if transcriptionService.modelsReady && !skipAutomaticTranscription {
            switch transcriptionMode {
            case .none:
                break
            case .prompt:
                if postRecordingTranscriptionPromptRequested {
                    pendingPostRecordingTranscription = info
                }
            case .automatic:
                transcribeRecording(info)
            }
        }
    }

    func cancelPendingPostRecordingTranscription() {
        postRecordingTranscriptionPromptRequested = false
        postRecordingTranscriptionError = nil
        pendingPostRecordingTranscription = nil
        postRecordingTranscriptionPromptOwner = nil
    }

    func pauseRecording() {
        guard state == .recording else { return }
        logger.error("Recording paused")
        let pauseFrame: CaptureFrame
        (pausedSelectionRange, pauseFrame) = selectionTimelineLock.withLock {
            let frame = captureFrameNow()
            if nativeMicDebugEnabled { micCapture.stopNativeDebugRecording() }
            selectionTimeline.pause(at: frame)
            selectionRevision &+= 1
            return (selectionTimeline.pauseEdit.map { CaptureFrameRange(displayedPauseOut($0), $0.in) }, frame)
        }
        silenceFailsafeLock.withLock {
            pausedAtFrame = pauseFrame
            isActivelyRecording = false
        }
        waveformTracker.setBarState(.paused)
        pauseStartTime = Date()
        isSilencePaused = false
        state = .paused
    }

    func updatePausedSelection(out: CaptureFrame? = nil, in: CaptureFrame? = nil) {
        guard state == .paused else { return }
        let visible = currentVisibleCaptureRange()
        pausedSelectionRange = selectionTimelineLock.withLock {
            let previous = selectionTimeline.pauseEdit
            selectionTimeline.updatePause(
                out: out,
                in: `in`,
                now: min(visible.end, captureFrameNow()),
                visible: visible,
                committedThrough: emittedThroughSourceFrame,
                displayedOut: previous.map(displayedPauseOut)
            )
            if selectionTimeline.pauseEdit != previous {
                selectionRevision &+= 1
                previewNeedsReset = true
            }
            return selectionTimeline.pauseEdit.map { CaptureFrameRange(displayedPauseOut($0), $0.in) }
        }
    }

    func resumeRecording() {
        guard state == .paused else { return }
        logger.error("Recording resumed")
        let resumeFrame = captureFrameNow()
        selectionTimelineLock.withLock {
            selectionTimeline.resume(at: resumeFrame)
            selectionRevision &+= 1
        }
        silenceFailsafeLock.withLock {
            lastAudibleFrame = resumeFrame
            pausedAtFrame = nil
            isActivelyRecording = true
        }

        // Accumulate paused duration
        if let pauseStart = pauseStartTime {
            pausedDuration += Date().timeIntervalSince(pauseStart)
            pauseStartTime = nil
        }

        // Update bar states to recorded
        waveformTracker.setBarState(.recorded)

        // Update elapsed immediately so the display doesn't lag for up to 1 second
        if let start = recordingStartTime {
            recordingElapsed = Date().timeIntervalSince(start) - pausedDuration
        }

        state = .recording
        pausedSelectionRange = nil
    }

    func setMicEnabled(_ enabled: Bool) async {
        micEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: SettingsKey.micEnabled)
        if enabled {
            await startMic()
        } else {
            micCapture.stop()
            audioProcessingQueue.sync {
                flushAudioHandoffs()
                micBuffer.allowRecordingForwardRestart()
            }
            micStatus = .off
        }
    }

    private func setCaptureSourceValue<Value: Equatable>(
        _ value: Value, at keyPath: WritableKeyPath<CaptureSourceState, Value>,
        observing property: KeyPath<RecordingManager, Value>
    ) {
        guard captureSourceLock.withLock({ captureSourceState[keyPath: keyPath] != value }) else { return }
        // Observation can call back into a getter, so notify outside the state lock.
        withMutation(keyPath: property) {
            captureSourceLock.withLock {
                captureSourceState[keyPath: keyPath] = value
                captureSourceTimeline.record(
                    CaptureSourceAvailability(system: captureSourceState.systemCaptureEnabled,
                                              mic: captureSourceState.micEnabled && captureSourceState.micStatus == .active),
                    at: captureFrameNow()
                )
            }
        }
        inputSignalLock.withLock { _ = stopInputSignal?.signal() }
    }

    func updateChannelSplit(_ enabled: Bool) {
        channelSplit = enabled
        UserDefaults.standard.set(enabled, forKey: SettingsKey.channelSplit)
    }

    @MainActor
    func updateBufferDuration(_ seconds: Int) {
        guard state != .recording && state != .paused && !isFinalizingRecording else { return }
        if isEditingLatestRecording { cancelLatestRecordingEdit() }
        latestFinalizedDescriptor = nil
        bufferDurationSeconds = seconds
        UserDefaults.standard.set(seconds, forKey: SettingsKey.bufferDuration)
        systemBuffer.resize(
            durationSeconds: seconds + Self.storageMarginSeconds,
            sampleRate: AudioConstants.sampleRateInt
        )
        micBuffer.resize(
            durationSeconds: seconds + Self.storageMarginSeconds,
            sampleRate: AudioConstants.sampleRateInt
        )
        waveformTracker.resize(durationSeconds: seconds)
        // Clamp capture duration to not exceed new buffer size
        if captureDurationSeconds > seconds {
            updateCaptureDuration(seconds)
        }
    }

    func updateCaptureDuration(_ seconds: Int) {
        captureDurationSeconds = max(5, min(seconds, bufferDurationSeconds))
        UserDefaults.standard.set(captureDurationSeconds, forKey: SettingsKey.captureDuration)
    }

    @MainActor
    func updateLatestRecordingEdit(start: CaptureFrame? = nil, end: CaptureFrame? = nil) {
        guard state == .buffering, !isApplyingLatestRecordingEdit,
              let descriptor = latestFinalizedDescriptor,
              let recentURL = recentRecordings.first?.url,
              Self.sameRecordingURL(descriptor.recording.url, recentURL) else { return }
        if !isEditingLatestRecording {
            guard !visibleCaptureRange.isEmpty else { return }
            frozenEditCapture = audioProcessingQueue.sync {
                let sources = captureSourceLock.withLock { captureSourceTimeline }
                let (systemLosses, micLosses) = captureLossLock.withLock {
                    (systemCaptureLosses, micCaptureLosses)
                }
                return FinalizedEditCapture(
                    system: systemBuffer.snapshotWithCoverage(),
                    mic: micBuffer.snapshotWithCoverage(),
                    sources: sources,
                    systemLosses: systemLosses,
                    micLosses: micLosses
                )
            }
            latestRecordingEditError = nil
            editableDescriptor = descriptor
            latestRecordingEditVisibleRange = visibleCaptureRange
            latestRecordingEditWaveformAmplitudes = waveformAmplitudes
            latestRecordingEditWaveformStates = waveformBarStates
            latestRecordingEditFilledBarCount = filledBarCount
            latestRecordingEditRange = latestRecordingBoundaryRange
            isEditingLatestRecording = true
        }
        guard var range = latestRecordingEditRange,
              let visible = latestRecordingEditVisibleRange else { return }
        if let start {
            range.start = max(visible.start, min(start, range.end))
        }
        if let end {
            range.end = min(visible.end, max(end, range.start))
        }
        latestRecordingEditRange = range
    }

    @MainActor
    func cancelLatestRecordingEdit() {
        isEditingLatestRecording = false
        latestRecordingEditError = nil
        editableDescriptor = nil
        latestRecordingEditRange = nil
        latestRecordingEditVisibleRange = nil
        latestRecordingEditWaveformAmplitudes = nil
        latestRecordingEditWaveformStates = nil
        latestRecordingEditFilledBarCount = nil
        frozenEditCapture = nil
    }

    @MainActor
    func applyLatestRecordingEdit() async {
        guard !isApplyingLatestRecordingEdit, isEditingLatestRecording,
              let descriptor = editableDescriptor,
              let range = latestRecordingEditRange, !range.isEmpty,
              let visible = latestRecordingEditVisibleRange,
              let capture = frozenEditCapture else { return }
        isApplyingLatestRecordingEdit = true
        latestRecordingEditError = nil
        defer { isApplyingLatestRecordingEdit = false }

        let plan = FinalizedBoundaryEditPlan(selection: range, descriptor: descriptor)
        guard plan.extensionsAreRetained(in: visible) else {
            latestRecordingEditError = FinalizedEditCapture.ExtensionError.samplesUnavailable.localizedDescription
            return
        }
        let recording = descriptor.recording
        let micAdvanceFrames = currentEffectiveMicLatencyFrames()
        let staging = recording.url.deletingLastPathComponent().appendingPathComponent(
            ".\(recording.url.deletingPathExtension().lastPathComponent).ripcord-edit-\(UUID().uuidString).\(descriptor.format.fileExtension)"
        )
        guard !FileManager.default.fileExists(atPath: staging.path) else { return }
        var retainStaging = false
        defer { if !retainStaging { try? FileManager.default.removeItem(at: staging) } }
        do {
            let (rendered, usesMicAlignment) = try await Task.detached(priority: .userInitiated) {
                try Self.renderLatestRecordingEdit(
                    plan: plan, descriptor: descriptor, capture: capture,
                    currentMicAdvanceFrames: micAdvanceFrames, to: staging
                )
            }.value
            guard isEditingLatestRecording else { return }
            try Task.checkCancellation()
            await transcriptionService.cancelTranscriptionAndWait(for: recording.url)
            guard isEditingLatestRecording else { return }
            try Task.checkCancellation()
            guard latestFinalizedDescriptor?.recording.url == recording.url,
                  latestFinalizedDescriptor?.fingerprint == descriptor.fingerprint else {
                throw AudioEditRenderer.RenderError.targetChanged
            }
            if usesMicAlignment, micAdvanceFrames != currentEffectiveMicLatencyFrames() {
                throw FinalizedEditCapture.ExtensionError.micAlignmentChanged
            }
            try await Task.detached(priority: .userInitiated) {
                try Self.replaceEditedRecording(at: recording.url, with: staging, expected: descriptor.fingerprint)
            }.value
            Self.synchronizeDirectory(containing: recording.url)
            var updated = rendered
            updated.url = recording.url
            updated.channelsAreSplit = descriptor.split
            Self.writeChannelSplit(descriptor.split, for: recording.url)
            recentRecordingsLoadGeneration += 1
            recentRecordings.removeAll { Self.sameRecordingURL($0.url, recording.url) }
            recentRecordings.insert(updated, at: 0)
            let newRanges = RecordingSelectionTimeline.coalesced(
                descriptor.spans.compactMap { span -> CaptureFrameRange? in
                    let start = max(range.start, span.source.start)
                    let end = min(range.end, span.source.end)
                    return end > start ? CaptureFrameRange(start, end) : nil
                } + [plan.prefixRange, plan.suffixRange].compactMap { $0 }
            )
            var output: CaptureFrame = 0
            let newSpans = newRanges.map { source -> SourceOutputSpan in
                defer { output += CaptureFrame(source.count) }
                return SourceOutputSpan(source: source, outputStart: output)
            }
            if let fingerprint = Self.fingerprint(for: recording.url) {
                latestFinalizedDescriptor = FinalizedRecordingDescriptor(
                    recording: updated,
                    spans: newSpans,
                    split: descriptor.split,
                    format: descriptor.format,
                    quality: descriptor.quality,
                    micAdvanceFrames: descriptor.micAdvanceFrames,
                    fingerprint: fingerprint
                )
            } else {
                latestFinalizedDescriptor = nil
            }
            cancelLatestRecordingEdit()
        } catch {
            if let conflict = error as? EditReplacementConflict, conflict.preservedURL == staging {
                retainStaging = true
            }
            guard isEditingLatestRecording, !(error is CancellationError) else { return }
            latestRecordingEditError = error.localizedDescription
            logger.error("Could not apply recording edit: \(error.localizedDescription)")
        }
    }

    static func renderLatestRecordingEdit(
        plan: FinalizedBoundaryEditPlan, descriptor: FinalizedRecordingDescriptor,
        capture: FinalizedEditCapture, currentMicAdvanceFrames: Int, to staging: URL
    ) throws -> (RecordingInfo, Bool) {
        let target = descriptor.recording.url
        guard fingerprint(for: target) == descriptor.fingerprint else {
            throw AudioEditRenderer.RenderError.targetChanged
        }
        let prefix = try capture.extensionAudio(
            in: plan.prefixRange, split: descriptor.split, recordedMicAdvanceFrames: descriptor.micAdvanceFrames,
            currentMicAdvanceFrames: currentMicAdvanceFrames
        )
        let suffix = try capture.extensionAudio(
            in: plan.suffixRange, split: descriptor.split, recordedMicAdvanceFrames: descriptor.micAdvanceFrames,
            currentMicAdvanceFrames: currentMicAdvanceFrames
        )
        let expectedDuration =
            Double(prefix.samples.count / 2 + suffix.samples.count / 2) / AudioConstants.sampleRate
            + (plan.originalCrop.map { $0.upperBound - $0.lowerBound } ?? 0)
        let rendered = try AudioEditRenderer.render(
            from: target, originalCrop: plan.originalCrop, prefix: prefix.samples, suffix: suffix.samples,
            to: staging, format: descriptor.format, quality: descriptor.quality
        )
        guard let stagedFile = try? AVAudioFile(forReading: staging),
              stagedFile.processingFormat.channelCount == 2,
              stagedFile.processingFormat.sampleRate > 0,
              abs(Double(stagedFile.length) / stagedFile.processingFormat.sampleRate - expectedDuration)
                  < max(0.15, expectedDuration * 0.01),
              rendered.fileSize > 0 else {
            throw AudioEditRenderer.RenderError.verificationFailed
        }
        // Preserve the original metadata on the staged file while keeping the
        // new modification time used to detect stale transcripts.
        let flags = copyfile_flags_t(COPYFILE_METADATA | COPYFILE_NOFOLLOW)
        guard copyfile(target.path, staging.path, nil, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: staging.path)
        try synchronizeFile(at: staging)
        return (rendered, prefix.usesMicAlignment || suffix.usesMicAlignment)
    }

    struct EditReplacementConflict: LocalizedError {
        let preservedURL: URL
        let originalRestored: Bool
        var errorDescription: String? {
            let result = originalRestored ? "The displaced file was restored to the original path." : "The edited audio is at the original path."
            return "The recording changed during replacement. \(result) The other file was preserved at \(preservedURL.path)."
        }
    }

    static func replaceEditedRecording(
        at target: URL, with staging: URL, expected: FinalizedRecordingDescriptor.Fingerprint,
        beforeSwap: () -> Void = {}
    ) throws {
        guard fingerprint(for: target) == expected else {
            throw AudioEditRenderer.RenderError.targetChanged
        }
        let originalDigest = try recordingDigest(at: target)
        guard fingerprint(for: target) == expected else {
            throw AudioEditRenderer.RenderError.targetChanged
        }
        beforeSwap()
        guard renamex_np(staging.path, target.path, UInt32(RENAME_SWAP)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if let displaced = fingerprint(for: staging),
           displaced.device == expected.device, displaced.inode == expected.inode,
           displaced.size == expected.size, displaced.modificationDate == expected.modificationDate,
           (try? recordingDigest(at: staging)) == originalDigest {
            try FileManager.default.removeItem(at: staging)
            return
        }
        let restored = renamex_np(staging.path, target.path, UInt32(RENAME_SWAP)) == 0
        let recovered = target.deletingLastPathComponent().appendingPathComponent(
            "\(target.deletingPathExtension().lastPathComponent)-recovered-\(UUID().uuidString).\(target.pathExtension)"
        )
        let preserved = renamex_np(staging.path, recovered.path, UInt32(RENAME_EXCL)) == 0 ? recovered : staging
        throw EditReplacementConflict(preservedURL: preserved, originalRestored: restored)
    }

    private static func recordingDigest(at url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
        return hash.finalize()
    }

    func transcriptIsStale(for recording: RecordingInfo) -> Bool {
        let audioDate = (try? recording.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        guard let audioDate else { return false }
        guard let transcriptDate = transcriptURLs(for: recording.url).compactMap({
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }).max() else { return false }
        return transcriptDate < audioDate
    }

    func updateOutputFormat(_ format: AudioOutputFormat) {
        guard state != .recording && state != .paused else { return }
        outputFormat = format
        UserDefaults.standard.set(format.rawValue, forKey: SettingsKey.outputFormat)
    }

    func updateAudioQuality(_ quality: AudioQuality) {
        guard state != .recording && state != .paused else { return }
        audioQuality = quality
        UserDefaults.standard.set(quality.rawValue, forKey: SettingsKey.audioQuality)
    }

    @MainActor
    func updateOutputDirectory(_ url: URL) {
        if isEditingLatestRecording { cancelLatestRecordingEdit() }
        latestFinalizedDescriptor = nil
        outputDirectory = url
        UserDefaults.standard.set(url.path, forKey: SettingsKey.outputDirectory)
        speakerProfileStore = SpeakerProfileStore(directory: url)
        transcriptionService.speakerProfileStore = speakerProfileStore
        transcriptionService.loadPendingSpeakers(in: url)
        startDirectoryMonitor()
        Task { await loadRecentRecordings(reset: true) }
    }

    func updatePostRecordingTranscriptionMode(_ mode: PostRecordingTranscriptionMode) {
        postRecordingTranscriptionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: SettingsKey.postRecordingTranscriptionMode)
    }

    func claimPostRecordingTranscriptionPrompt(for hostID: UUID) -> Bool {
        guard postRecordingTranscriptionPromptRequested else { return false }
        if let owner = postRecordingTranscriptionPromptOwner {
            return owner == hostID
        }
        postRecordingTranscriptionPromptOwner = hostID
        return true
    }

    func consumePendingPostRecordingTranscription(for hostID: UUID) -> RecordingInfo? {
        if let owner = postRecordingTranscriptionPromptOwner {
            guard owner == hostID else { return nil }
        } else {
            postRecordingTranscriptionPromptOwner = hostID
        }
        let target = pendingPostRecordingTranscription
        pendingPostRecordingTranscription = nil
        postRecordingTranscriptionPromptRequested = false
        postRecordingTranscriptionError = nil
        return target
    }

    func updateSilenceAutoPause(enabled: Bool) {
        silenceAutoPauseEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: SettingsKey.silenceAutoPauseEnabled)
    }

    func updateSilenceThreshold(_ value: Float) {
        silenceThreshold = value
        silenceFailsafeLock.withLock {
            silenceThresholdSnapshot = value
        }
        writeQueue.sync {
            self.encodingFilter = Self.rethreshold(self.encodingFilter, to: value)
            self.previewFilter = Self.rethreshold(self.previewFilter, to: value)
        }
        defaults.set(value, forKey: SettingsKey.silenceThreshold)
    }

    private static func rethreshold(_ filter: RecordingSilenceFilter?, to threshold: Float) -> RecordingSilenceFilter? {
        guard let filter else { return nil }
        var updated = RecordingSilenceFilter(threshold: threshold, timeoutFrames: filter.timeoutFrames)
        if filter.isPaused {
            let count = filter.timeoutFrames
            let silence = [Float](repeating: 0, count: count * CircularAudioBuffer.channelsPerFrame)
            _ = updated.keptRanges(in: CaptureFrameRange(0, CaptureFrame(count)), system: silence, mic: silence)
        }
        return updated
    }

    func updateSilenceTimeout(_ value: Double) {
        silenceTimeoutSeconds = value
        defaults.set(value, forKey: SettingsKey.silenceTimeoutSeconds)
    }

    func updateSilenceAutoStopSeconds(_ seconds: Int) {
        let clamped = max(0, seconds)
        silenceAutoStopSeconds = clamped
        defaults.set(clamped, forKey: SettingsKey.silenceAutoStopSeconds)
    }

    func transcriptionConfigBinding<T>(_ keyPath: WritableKeyPath<TranscriptionConfig, T>) -> Binding<T> {
        nonisolated(unsafe) let kp = keyPath
        return Binding(
            get: { self.transcriptionConfig[keyPath: kp] },
            set: { value in
                var config = self.transcriptionConfig
                config[keyPath: kp] = value
                self.updateTranscriptionConfig(config)
            }
        )
    }

    func downloadTranscriptionModels() {
        Task {
            await transcriptionService.prepareModels(config: transcriptionConfig)
            // Default to automatic transcription after the first successful
            // download when no transcription preference exists yet.
            await MainActor.run {
                let defaults = UserDefaults.standard
                let hasSavedMode = defaults.object(forKey: SettingsKey.postRecordingTranscriptionMode) != nil
                    || defaults.object(forKey: SettingsKey.enableTranscription) != nil
                if transcriptionService.modelsReady && !hasSavedMode {
                    updatePostRecordingTranscriptionMode(.automatic)
                }
            }
        }
    }

    func updateTranscriptionConfig(_ config: TranscriptionConfig) {
        let oldConfig = transcriptionConfig
        transcriptionConfig = config

        let defaults = UserDefaults.standard
        defaults.set(config.asrModelVersion.rawValue, forKey: SettingsKey.asrModelVersion)
        defaults.set(config.diarizationEnabled, forKey: SettingsKey.diarizationEnabled)
        defaults.set(config.speakerSensitivity.rawValue, forKey: SettingsKey.speakerSensitivity)
        defaults.set(config.expectedSpeakerCount, forKey: SettingsKey.expectedSpeakerCount)
        defaults.set(config.transcriptFormat.rawValue, forKey: SettingsKey.transcriptFormat)
        defaults.set(config.removeFillerWords, forKey: SettingsKey.removeFillerWords)
        defaults.set(config.diarizationQuality.rawValue, forKey: SettingsKey.diarizationQuality)
        defaults.set(config.speechThreshold, forKey: SettingsKey.speechThreshold)
        defaults.set(config.minSegmentDuration, forKey: SettingsKey.minSegmentDuration)
        defaults.set(config.minGapDuration, forKey: SettingsKey.minGapDuration)

        // Re-prepare models if ASR version changed
        if transcriptionService.modelsReady
            && config.asrModelVersion != oldConfig.asrModelVersion
        {
            Task { await transcriptionService.prepareModels(config: config) }
        }
    }

    @MainActor
    func transcribeRecording(_ recording: RecordingInfo, config: TranscriptionConfig? = nil, overwrite: Bool = false) {
        guard transcriptionService.modelsReady else { return }
        if isApplyingLatestRecordingEdit, let editingURL = editableDescriptor?.recording.url,
           Self.sameRecordingURL(editingURL, recording.url) { return }
        let effectiveConfig = config ?? transcriptionConfig
        let channelsAreSplit: Bool
        if let savedValue = recording.channelsAreSplit {
            channelsAreSplit = savedValue
        } else if let descriptor = latestFinalizedDescriptor,
                  Self.sameRecordingURL(descriptor.recording.url, recording.url) {
            channelsAreSplit = descriptor.split
        } else {
            channelsAreSplit = false
        }
        transcriptionService.startTranscription(
            fileURL: recording.url,
            audioDuration: recording.duration,
            config: effectiveConfig,
            overwrite: overwrite,
            channelsAreSplit: channelsAreSplit
        )
    }

    @MainActor
    func transcribeFile(_ url: URL, config: TranscriptionConfig? = nil, overwrite: Bool = false) {
        // If already in list, just transcribe it
        if let existing = recentRecordings.first(where: { Self.sameRecordingURL($0.url, url) }) {
            transcribeRecording(existing, config: config, overwrite: overwrite)
            return
        }
        // Build RecordingInfo from file attributes and add to recent list
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = attrs?[.size] as? UInt64 ?? 0
        let duration = Self.audioDuration(url: url) ?? 0
        let info = RecordingInfo(
            url: url,
            duration: duration,
            fileSize: size,
            channelsAreSplit: Self.readChannelSplit(for: url)
        )
        recentRecordings.insert(info, at: 0)
        transcribeRecording(info, config: config, overwrite: overwrite)
    }

    func updateSelectedMic(_ uid: String?) async {
        selectedMicUID = uid
        pendingMicRestoreUID = nil
        UserDefaults.standard.removeObject(forKey: SettingsKey.pendingMicRestoreUID)
        if let uid {
            UserDefaults.standard.set(uid, forKey: SettingsKey.selectedMicUID)
        } else {
            UserDefaults.standard.removeObject(forKey: SettingsKey.selectedMicUID)
        }
        // Restart mic if active to pick up the new device
        if micCapture.isRunning {
            micCapture.stop()
            await startMic()
        }
        refreshCurrentMicLatencyEstimate()
    }

    private func handleInputDevicesChanged(_ devices: [AudioInputDevice]) {
        let currentDefaultID = deviceEnumerator.defaultInputDeviceID
        let defaultChanged = currentDefaultID != lastObservedDefaultInputID
        lastObservedDefaultInputID = currentDefaultID

        if let pendingMicRestoreUID,
           devices.contains(where: { $0.uid == pendingMicRestoreUID }) {
            selectedMicUID = pendingMicRestoreUID
            self.pendingMicRestoreUID = nil
            UserDefaults.standard.set(pendingMicRestoreUID, forKey: SettingsKey.selectedMicUID)
            UserDefaults.standard.removeObject(forKey: SettingsKey.pendingMicRestoreUID)
            Task { await restartMicIfDesired() }
            refreshCurrentMicLatencyEstimate()
            return
        }

        if selectedMicUID == nil, defaultChanged, micEnabled {
            Task { await restartMicIfDesired() }
        }

        guard let selectedMicUID,
              !devices.contains(where: { $0.uid == selectedMicUID }) else {
            return
        }

        pendingMicRestoreUID = selectedMicUID
        self.selectedMicUID = nil
        UserDefaults.standard.removeObject(forKey: SettingsKey.selectedMicUID)
        UserDefaults.standard.set(selectedMicUID, forKey: SettingsKey.pendingMicRestoreUID)
        Task { await restartMicIfDesired() }
        refreshCurrentMicLatencyEstimate()
    }

    private func restartMicIfDesired() async {
        guard micEnabled else { return }
        if micCapture.isRunning { micCapture.stop() }
        await startMic()
    }

    /// Returns the persisted channel mode for the currently selected mic
    /// (or system default, identified by its current device ID's UID).
    /// Returns nil when no mic is selected and no system default exists.
    func currentMicChannelMode() -> MicChannelMode? {
        guard let device = currentSelectedMicDevice() else { return nil }
        return micChannelModeStore.mode(forUID: device.uid, channelCount: device.inputChannelCount)
    }

    /// Resolves the currently selected mic to an AudioInputDevice (the user's
    /// pinned UID, or the system default if no pin).
    func currentSelectedMicDevice() -> AudioInputDevice? {
        let devices = deviceEnumerator.inputDevices
        if let uid = selectedMicUID {
            return devices.first(where: { $0.uid == uid })
        }
        if let defaultID = deviceEnumerator.defaultInputDeviceID {
            return devices.first(where: { $0.id == defaultID })
        }
        return nil
    }

    private func shouldSkipAutomaticTranscriptionForCurrentInput() -> Bool {
        guard micEnabled, let device = currentSelectedMicDevice() else { return false }
        return device.shouldSkipAutomaticTranscription
    }

    /// Persist channel mode for a specific device UID and restart mic if
    /// it's the currently active device.
    func updateMicChannelMode(_ mode: MicChannelMode, forUID uid: String) async {
        micChannelModeStore.setMode(mode, forUID: uid)
        let currentUID = currentSelectedMicDevice()?.uid
        if currentUID == uid, micCapture.isRunning {
            micCapture.stop()
            await startMic()
        }
    }

    /// Per-device input gain in dB. 0 = unity. USB instrument/line inputs
    /// commonly need +20..+60 dB because they skip the mic-preamp stage that
    /// audio interfaces apply before the ADC.
    func currentMicGainDB() -> Double {
        guard let device = currentSelectedMicDevice() else { return 0 }
        return micGainStore.gainDB(forUID: device.uid)
    }

    /// Live-update gain without restarting capture if it's the active device.
    func updateMicGainDB(_ dB: Double, forUID uid: String) {
        let clamped = max(-60, min(80, dB))
        micGainStore.setGainDB(clamped, forUID: uid)
        if currentSelectedMicDevice()?.uid == uid {
            micCapture.setInputGain(dB: clamped)
        }
    }

    func currentMicLatencySettings() -> MicLatencySettings {
        guard let device = currentSelectedMicDevice() else { return MicLatencySettings() }
        return micLatencySettingsByUID[device.uid] ?? MicLatencySettings()
    }

    func currentMicLatencyEstimate() -> AudioLatencyEstimate? {
        micLatencyEstimate
    }

    func refreshCurrentMicLatencyEstimate() {
        let inputID = currentSelectedMicDevice()?.id
        let selectedUID = currentSelectedMicDevice()?.uid
        latencyEstimateQueue.async { [weak self] in
            let estimate = AudioLatencyEstimator.estimate(inputDeviceID: inputID)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.currentSelectedMicDevice()?.uid == selectedUID {
                    self.micLatencyEstimate = estimate
                    self.refreshWriteLatencyOffsetIfNeeded(uid: selectedUID ?? "")
                }
            }
        }
    }

    func currentEffectiveMicLatencyOffsetMs() -> Double {
        let settings = currentMicLatencySettings()
        if settings.autoEnabled {
            return MicLatencyStore.clamp((currentMicLatencyEstimate()?.totalMs ?? 0) + settings.manualTrimMs)
        }
        return settings.manualOffsetMs
    }

    func updateMicLatencyAutoEnabled(_ enabled: Bool, forUID uid: String) {
        var settings = micLatencySettingsByUID[uid] ?? MicLatencySettings()
        settings.autoEnabled = enabled
        setMicLatencySettings(settings, forUID: uid)
        refreshWriteLatencyOffsetIfNeeded(uid: uid)
    }

    func updateMicLatencyManualOffsetMs(_ value: Double, forUID uid: String) {
        var settings = micLatencySettingsByUID[uid] ?? MicLatencySettings()
        settings.manualOffsetMs = MicLatencyStore.clamp(value)
        setMicLatencySettings(settings, forUID: uid)
        refreshWriteLatencyOffsetIfNeeded(uid: uid)
    }

    func updateMicLatencyManualTrimMs(_ value: Double, forUID uid: String) {
        var settings = micLatencySettingsByUID[uid] ?? MicLatencySettings()
        settings.manualTrimMs = MicLatencyStore.clamp(value)
        setMicLatencySettings(settings, forUID: uid)
        refreshWriteLatencyOffsetIfNeeded(uid: uid)
    }

    private func setMicLatencySettings(_ settings: MicLatencySettings, forUID uid: String) {
        micLatencySettingsByUID[uid] = settings
        micLatencyStore.setSettings(settings, forUID: uid)
    }

    private func currentEffectiveMicLatencyFrames() -> Int {
        Int((currentEffectiveMicLatencyOffsetMs() * AudioConstants.sampleRate / 1000.0).rounded())
    }

    private func refreshWriteLatencyOffsetIfNeeded(uid: String) {
        guard currentSelectedMicDevice()?.uid == uid else { return }
        let frames = currentEffectiveMicLatencyFrames()
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.effectiveMicAdvanceFrames = frames
            if self.writer != nil {
                self.recordingMicAlignment.record(advanceFrames: frames)
                self.selectionTimelineLock.withLock {
                    self.selectionRevision &+= 1
                    self.previewNeedsReset = true
                }
            }
        }
    }

    func refreshSystemMicMode() {
        guard #available(macOS 12.0, *) else {
            systemMicMode = .unavailable
            return
        }

        let mode = AVCaptureDevice.activeMicrophoneMode
        switch mode {
        case .standard:
            systemMicMode = .standard
        case .wideSpectrum:
            systemMicMode = .wideSpectrum
        case .voiceIsolation:
            systemMicMode = .voiceIsolation
        @unknown default:
            systemMicMode = .unknown(mode.rawValue)
        }
    }

    func openSystemMicModePicker() {
        guard #available(macOS 12.0, *) else { return }
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.refreshSystemMicMode()
        }
    }

    func updateFilePrefix(_ prefix: String) {
        filePrefix = prefix
        UserDefaults.standard.set(prefix, forKey: SettingsKey.filePrefix)
    }

    func updateAutoLiveTranscript(_ enabled: Bool) {
        autoLiveTranscript = enabled
        UserDefaults.standard.set(enabled, forKey: SettingsKey.autoLiveTranscript)
    }

    @MainActor
    func setLiveTranscriptEnabled(_ enabled: Bool) async {
        liveTranscriptEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: SettingsKey.liveTranscriptEnabled)
        if enabled {
            await startLiveTranscript()
        } else {
            await stopLiveTranscript()
        }
    }

    @MainActor
    func renameRecording(_ recording: RecordingInfo, to newName: String) {
        guard !transcriptionService.isTranscribing else { return }
        let sanitized = Self.sanitizeRecordingName(newName)
        let oldURL = recording.url
        let isLatestRecording = latestFinalizedDescriptor.map {
            Self.sameRecordingURL($0.recording.url, oldURL)
        } ?? false
        let dir = oldURL.deletingLastPathComponent()
        let ext = oldURL.pathExtension

        // Parse existing filename to extract prefix+timestamp portion
        let oldStem = oldURL.deletingPathExtension().lastPathComponent
        let (basePart, _) = Self.parseFilenameParts(oldStem)

        // Build new stem
        var newStem = basePart
        if !sanitized.isEmpty {
            newStem += "_\(sanitized)"
        }

        let newURL = dir.appendingPathComponent(newStem + ".\(ext)")
        guard newURL != oldURL else { return }

        let fm = FileManager.default
        do {
            try fm.moveItem(at: oldURL, to: newURL)
        } catch {
            return
        }

        let oldMetadataURL = Self.recordingChannelMetadataURL(for: oldURL)
        let newMetadataURL = Self.recordingChannelMetadataURL(for: newURL)
        if fm.fileExists(atPath: oldMetadataURL.path) {
            try? fm.moveItem(at: oldMetadataURL, to: newMetadataURL)
        }
        if let split = recording.channelsAreSplit {
            Self.writeChannelSplit(split, for: newURL)
        } else if let descriptor = latestFinalizedDescriptor, isLatestRecording {
            Self.writeChannelSplit(descriptor.split, for: newURL)
        }

        // Rename associated transcript files (including -1, -2, etc. variants)
        let transcriptExtensions = OutputFormat.allCases.map(\.rawValue)
        for tExt in transcriptExtensions {
            let oldTranscript = dir.appendingPathComponent(oldStem + ".\(tExt)")
            let newTranscript = dir.appendingPathComponent(newStem + ".\(tExt)")
            if fm.fileExists(atPath: oldTranscript.path) {
                try? fm.moveItem(at: oldTranscript, to: newTranscript)
            }
            // Numbered variants: stem-1.txt, stem-2.txt, ...
            var i = 1
            while true {
                let oldNumbered = dir.appendingPathComponent("\(oldStem)-\(i).\(tExt)")
                guard fm.fileExists(atPath: oldNumbered.path) else { break }
                let newNumbered = dir.appendingPathComponent("\(newStem)-\(i).\(tExt)")
                try? fm.moveItem(at: oldNumbered, to: newNumbered)
                i += 1
            }
        }

        // Update entry in recentRecordings
        if let idx = recentRecordings.firstIndex(where: { $0.url == oldURL }) {
            recentRecordings[idx].url = newURL
        }
        if var descriptor = latestFinalizedDescriptor, isLatestRecording {
            descriptor.recording.url = newURL
            if let fingerprint = Self.fingerprint(for: newURL) {
                latestFinalizedDescriptor = FinalizedRecordingDescriptor(
                    recording: descriptor.recording,
                    spans: descriptor.spans,
                    split: descriptor.split,
                    format: descriptor.format,
                    quality: descriptor.quality,
                    micAdvanceFrames: descriptor.micAdvanceFrames,
                    fingerprint: fingerprint
                )
            } else {
                latestFinalizedDescriptor = nil
            }
        }

        addToNameHistory(sanitized)
    }

    private func addToNameHistory(_ name: String) {
        guard !name.isEmpty else { return }
        nameHistory.removeAll { $0.caseInsensitiveCompare(name) == .orderedSame }
        nameHistory.insert(name, at: 0)
        if nameHistory.count > 50 { nameHistory = Array(nameHistory.prefix(50)) }
        defaults.set(nameHistory, forKey: SettingsKey.recordingNameHistory)
    }

    func nameSuggestions(for input: String) -> [String] {
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nameHistory }
        return nameHistory.filter {
            $0.localizedCaseInsensitiveContains(trimmed) && $0.caseInsensitiveCompare(trimmed) != .orderedSame
        }
    }

    /// Parses a filename stem into (prefix+timestamp, name) components.
    /// E.g. "ripcord_2024-01-01_12-00-00_episode-42" → ("ripcord_2024-01-01_12-00-00", "episode-42")
    /// E.g. "2024-01-01_12-00-00_meeting" → ("2024-01-01_12-00-00", "meeting")
    static func parseFilenameParts(_ stem: String) -> (base: String, name: String) {
        // Match timestamp pattern: YYYY-MM-DD_HH-MM-SS
        let pattern = #"\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2}(?:-\d+)?"#
        guard let range = stem.range(of: pattern, options: .regularExpression) else {
            return (stem, "")
        }
        let tsEnd = range.upperBound
        let base = String(stem[stem.startIndex..<tsEnd])
        // Everything after the timestamp (skip leading underscore)
        let remainder = stem[tsEnd...]
        if remainder.hasPrefix("_") {
            return (base, String(remainder.dropFirst()))
        }
        return (base, "")
    }

    static func sanitizeRecordingName(_ name: String) -> String {
        var s = name.trimmingCharacters(in: .whitespaces)
        s = s.replacingOccurrences(of: " ", with: "-")
        // Strip path-unsafe characters
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        s = String(s.unicodeScalars.filter { allowed.contains($0) })
        if s.count > 80 { s = String(s.prefix(80)) }
        return s
    }

    var bufferFillSeconds: Int {
        max(systemBuffer.frameCount, micBuffer.frameCount) / AudioConstants.sampleRateInt
    }

    private func updateFilledBarCount() {
        filledBarCount = min(100, waveformTracker.committedCount + 1) // +1 for live bar
    }

    func shutdown() {
        logger.error("Shutdown (state: \(String(describing: self.state)))")
        if state == .recording || state == .paused {
            stopRecording()
        }
        writeQueue.sync {
            self.writeTimer?.cancel()
            self.writeTimer = nil
        }
        if nativeMicDebugEnabled {
            micCapture.stopNativeDebugRecording()
        }
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        waveformTimer?.invalidate()
        waveformTimer = nil
        micCapture.stop()
        systemCapture.stop()
    }

    // MARK: - Stereo Packing
    //
    // Inputs `system` and `mic` are stereo-interleaved (2 floats per frame).
    // Outputs are 2-ch stereo-interleaved suitable for AudioFileWriter.
    //
    // - Split mode: each source downmixed to mono; sys → L, mic → R.
    // - Mixed mode: each source's L/R preserved; sum sysL+micL → L, sysR+micR → R.

    private static let ch = CircularAudioBuffer.channelsPerFrame

    /// Split mode: downmix each source to mono, then route sys→L, mic→R.
    static func interleave(_ system: [Float], _ mic: [Float]) -> [Float] {
        let sysFrames = system.count / ch
        let micFrames = mic.count / ch
        let frames = max(sysFrames, micFrames)
        guard frames > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: frames * 2) { buffer, count in
            for f in 0..<frames {
                let sysMono: Float = f < sysFrames
                    ? (system[f * ch] + system[f * ch + 1]) * 0.5
                    : 0
                let micMono: Float = f < micFrames
                    ? (mic[f * ch] + mic[f * ch + 1]) * 0.5
                    : 0
                buffer[f * 2]     = sysMono  // L
                buffer[f * 2 + 1] = micMono  // R
            }
            count = frames * 2
        }
    }

    /// Mixed mode: preserve stereo per source, sum L+L and R+R per frame.
    static func mixStereo(_ system: [Float], _ mic: [Float]) -> [Float] {
        let sysFrames = system.count / ch
        let micFrames = mic.count / ch
        let frames = max(sysFrames, micFrames)
        guard frames > 0 else { return [] }
        return [Float](unsafeUninitializedCapacity: frames * 2) { buffer, count in
            for f in 0..<frames {
                let sysL: Float = f < sysFrames ? system[f * ch]     : 0
                let sysR: Float = f < sysFrames ? system[f * ch + 1] : 0
                let micL: Float = f < micFrames ? mic[f * ch]        : 0
                let micR: Float = f < micFrames ? mic[f * ch + 1]    : 0
                buffer[f * 2]     = sysL + micL
                buffer[f * 2 + 1] = sysR + micR
            }
            count = frames * 2
        }
    }

    // MARK: - Control Socket

    private func startControlSocket() async {
        let server = TranscriptSocketServer()
        server.commandHandler = { [weak self] jsonLine, respond in
            guard let self else { return }
            Task { await self.handleRemoteCommand(jsonLine, respond: respond) }
        }
        do {
            try server.start()
            transcriptSocketServer = server
        } catch {
            logger.error("Control socket failed: \(error.localizedDescription)")
        }
    }

    private func handleRemoteCommand(
        _ jsonLine: String, respond: @Sendable @escaping (String) -> Void
    ) async {
        guard let data = jsonLine.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cmd = obj["cmd"] as? String else {
            respond("{\"type\":\"error\",\"message\":\"Invalid command\"}")
            return
        }

        switch cmd {
        case "status":
            let stateStr: String
            switch state {
            case .starting: stateStr = "starting"
            case .buffering: stateStr = "buffering"
            case .recording: stateStr = "recording"
            case .paused: stateStr = "paused"
            case .error(let msg): stateStr = "error: \(msg)"
            }
            let status: [String: Any] = [
                "type": "response", "cmd": "status",
                "state": stateStr,
                "liveTranscript": liveTranscriptEnabled,
                "mic": micEnabled,
                "channelSplit": channelSplit,
                "chunkSize": liveTranscriptChunkSize,
                "rightContext": liveTranscriptRightContext,
                "minContext": liveTranscriptMinContext,
                "confirmThreshold": liveTranscriptConfirmThreshold,
                "modelsReady": transcriptionService.modelsReady,
                "clients": transcriptSocketServer?.connectedClientCount ?? 0,
            ]
            if let json = try? JSONSerialization.data(withJSONObject: status),
               let str = String(data: json, encoding: .utf8) {
                respond(str)
            }

        case "start":
            await setLiveTranscriptEnabled(true)
            respond("{\"type\":\"response\",\"cmd\":\"start\",\"ok\":true}")

        case "stop":
            await setLiveTranscriptEnabled(false)
            respond("{\"type\":\"response\",\"cmd\":\"stop\",\"ok\":true}")

        case "configure":
            do {
                let config = try await updateLiveTranscriptConfiguration(
                    chunk: obj["chunkSize"] as? Double,
                    lookahead: obj["rightContext"] as? Double,
                    minContext: obj["minContext"] as? Double,
                    confirmation: obj["confirmThreshold"] as? Double
                )
                respond("{\"type\":\"response\",\"cmd\":\"configure\",\"ok\":true,\"chunkSize\":\(config.chunkSeconds),\"rightContext\":\(config.rightContextSeconds),\"minContext\":\(config.minContextForConfirmation),\"confirmThreshold\":\(config.confirmationThreshold)}")
            } catch {
                let response = ["type": "error", "cmd": "configure", "message": error.localizedDescription]
                if let data = try? JSONSerialization.data(withJSONObject: response),
                   let line = String(data: data, encoding: .utf8) {
                    respond(line)
                }
            }

        case "setMic":
            if let enabled = obj["enabled"] as? Bool {
                await setMicEnabled(enabled)
                respond("{\"type\":\"response\",\"cmd\":\"setMic\",\"ok\":true,\"enabled\":\(enabled)}")
            } else {
                respond("{\"type\":\"error\",\"cmd\":\"setMic\",\"message\":\"Missing 'enabled'\"}")
            }

        case "setChannelSplit":
            if let enabled = obj["enabled"] as? Bool {
                updateChannelSplit(enabled)
                respond("{\"type\":\"response\",\"cmd\":\"setChannelSplit\",\"ok\":true,\"enabled\":\(enabled)}")
            } else {
                respond("{\"type\":\"error\",\"cmd\":\"setChannelSplit\",\"message\":\"Missing 'enabled'\"}")
            }

        default:
            respond("{\"type\":\"error\",\"message\":\"Unknown command: \(cmd)\"}")
        }
    }

    // MARK: - Live Transcript

    @MainActor
    func startLiveTranscript() async {
        if let liveTranscriptStopTask { await liveTranscriptStopTask.value }
        guard liveTranscriptEnabled, let server = transcriptSocketServer,
              liveTranscriptStarting == nil, liveTranscriptStream == nil else { return }

        let stream = LiveTranscriptStream(socketServer: server)
        liveTranscriptStarting = stream
        liveTranscriptSetupInProgress = true
        do {
            let config = try LiveTranscriptStream.configuration(
                chunkSeconds: liveTranscriptChunkSize, rightContextSeconds: liveTranscriptRightContext,
                minContextForConfirmation: liveTranscriptMinContext,
                confirmationThreshold: liveTranscriptConfirmThreshold
            )
            try await stream.configure(config)
        } catch {
            guard liveTranscriptStarting === stream else { return }
            liveTranscriptSetupInProgress = false
            await stopLiveTranscript()
            if liveTranscriptEnabled, liveTranscriptStarting == nil, liveTranscriptStream == nil {
                reportLiveTranscriptError(error)
            }
            return
        }

        guard liveTranscriptStarting === stream else { return }
        liveTranscriptStarting = nil
        liveTranscriptSetupInProgress = false
        transcriptState.clear()
        transcriptState.startConsuming(stream.wordStream)
        audioProcessingQueue.sync { liveTranscriptCaptureStream = stream }
        liveTranscriptStream = stream
        liveTranscriptClientCount = server.connectedClientCount
    }

    @MainActor
    func stopLiveTranscript() async {
        if let liveTranscriptStopTask {
            await liveTranscriptStopTask.value
            return
        }
        let stream = liveTranscriptStream ?? liveTranscriptStarting
        liveTranscriptStarting = nil
        liveTranscriptSetupInProgress = false
        liveTranscriptClientCount = 0
        guard let stream else { return }

        // Choose the cutoff on the same queue that feeds the stream. Drain
        // queued capture up to this host frame before removing its destination.
        audioProcessingQueue.sync {
            guard liveTranscriptCaptureStream != nil else { return }
            let cutoff = AudioSampleTiming.from(nil, sampleRate: AudioConstants.sampleRate).hostFramePosition
            flushAudioHandoffs(liveTranscriptCutoff: cutoff)
            liveTranscriptCaptureStream = nil
        }
        liveTranscriptStream = nil

        let task = Task {
            await stream.stop()
            await transcriptState.finishConsuming()
            liveTranscriptStopTask = nil
        }
        liveTranscriptStopTask = task
        await task.value
    }

    @MainActor
    func setLiveTranscriptChunkSize(_ size: Double) async {
        do { _ = try await updateLiveTranscriptConfiguration(chunk: size) }
        catch { reportLiveTranscriptError(error) }
    }

    @MainActor
    func setLiveTranscriptRightContext(_ value: Double) async {
        do { _ = try await updateLiveTranscriptConfiguration(lookahead: value) }
        catch { reportLiveTranscriptError(error) }
    }

    @MainActor
    func setLiveTranscriptMinContext(_ value: Double) async {
        do { _ = try await updateLiveTranscriptConfiguration(minContext: value) }
        catch { reportLiveTranscriptError(error) }
    }

    @MainActor
    func setLiveTranscriptConfirmThreshold(_ value: Double) async {
        do { _ = try await updateLiveTranscriptConfiguration(confirmation: value) }
        catch { reportLiveTranscriptError(error) }
    }

    @MainActor
    private func updateLiveTranscriptConfiguration(
        chunk: Double? = nil, lookahead: Double? = nil,
        minContext: Double? = nil, confirmation: Double? = nil
    ) async throws -> SlidingWindowAsrConfig {
        let previous = liveTranscriptSettingsTask
        let task = Task {
            if let previous { _ = await previous.result }
            if let liveTranscriptStopTask { await liveTranscriptStopTask.value }
            let config = try LiveTranscriptStream.configuration(
                chunkSeconds: chunk ?? liveTranscriptChunkSize,
                rightContextSeconds: lookahead ?? liveTranscriptRightContext,
                minContextForConfirmation: minContext ?? liveTranscriptMinContext,
                confirmationThreshold: confirmation ?? liveTranscriptConfirmThreshold
            )
            guard chunk != nil || lookahead != nil || minContext != nil || confirmation != nil else { return config }

            if let stream = liveTranscriptStream ?? liveTranscriptStarting {
                do {
                    try await stream.configure(config)
                } catch let error as LiveTranscriptStream.ReplacementFailed {
                    // The previous jobs have drained and cannot be restored.
                    // Close the failed configuration and keep the applied settings.
                    if liveTranscriptStream === stream || liveTranscriptStarting === stream {
                        await stopLiveTranscript()
                    }
                    throw error
                }
                guard liveTranscriptStream === stream || liveTranscriptStarting === stream else {
                    throw CancellationError()
                }
            }
            saveLiveTranscriptConfiguration(config)
            return config
        }
        liveTranscriptSettingsTask = task
        return try await task.value
    }

    @MainActor
    private func saveLiveTranscriptConfiguration(_ config: SlidingWindowAsrConfig) {
        liveTranscriptChunkSize = config.chunkSeconds
        liveTranscriptRightContext = config.rightContextSeconds
        liveTranscriptMinContext = config.minContextForConfirmation
        liveTranscriptConfirmThreshold = config.confirmationThreshold
        let defaults = UserDefaults.standard
        defaults.set(liveTranscriptChunkSize, forKey: SettingsKey.liveTranscriptChunkSize)
        defaults.set(liveTranscriptRightContext, forKey: SettingsKey.liveTranscriptRightContext)
        defaults.set(liveTranscriptMinContext, forKey: SettingsKey.liveTranscriptMinContext)
        defaults.set(liveTranscriptConfirmThreshold, forKey: SettingsKey.liveTranscriptConfirmThreshold)
    }

    @MainActor
    private func reportLiveTranscriptError(_ error: Error) {
        guard !(error is CancellationError) else { return }
        logger.error("Live transcript setup failed: \(error.localizedDescription)")
        if state != .recording && state != .paused {
            state = .error("Live transcript: \(error.localizedDescription)")
        }
    }

    // MARK: - Private

    // Audio always flows to the rolling buffers and the independent live transcript.

    private func startAudioProcessingTimer() {
        let timer = DispatchSource.makeTimerSource(queue: audioProcessingQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            self?.flushAudioHandoffs()
        }
        timer.resume()
        audioProcessingTimer = timer
    }

    private func flushAudioHandoffs(liveTranscriptCutoff: Int64? = nil) {
        let sysDrain = systemSampleHandoff.drain()
        if sysDrain.droppedSamples > 0 {
            logger.error("System audio handoff dropped \(sysDrain.droppedSamples) samples")
            let drainedThrough = captureFrameNow()
            captureLossLock.withLock {
                if sysDrain.losses.isEmpty { systemCaptureLosses.recordUnlocated(through: drainedThrough) }
                for loss in sysDrain.losses {
                    logger.error("Capture loss source=system reason=\(String(describing: loss.reason)) range=\(String(describing: loss.sourceRange)) samples=\(loss.droppedSamples)")
                    if let range = loss.sourceRange { systemCaptureLosses.record(range, isUncertain: loss.isUncertain) }
                    else { systemCaptureLosses.recordUnlocated(through: drainedThrough) }
                }
            }
        }
        if !sysDrain.chunks.isEmpty {
            processSystemChunks(sysDrain.chunks, liveTranscriptCutoff: liveTranscriptCutoff)
        }

        let micDrain = micSampleHandoff.drain()
        if micDrain.droppedSamples > 0 {
            logger.error("Mic audio handoff dropped \(micDrain.droppedSamples) samples")
            let drainedThrough = captureFrameNow()
            captureLossLock.withLock {
                if micDrain.losses.isEmpty { micCaptureLosses.recordUnlocated(through: drainedThrough) }
                for loss in micDrain.losses {
                    logger.error("Capture loss source=mic reason=\(String(describing: loss.reason)) range=\(String(describing: loss.sourceRange)) samples=\(loss.droppedSamples)")
                    if let range = loss.sourceRange { micCaptureLosses.record(range, isUncertain: loss.isUncertain) }
                    else { micCaptureLosses.recordUnlocated(through: drainedThrough) }
                }
            }
        }
        if !micDrain.chunks.isEmpty {
            processMicChunks(micDrain.chunks, liveTranscriptCutoff: liveTranscriptCutoff)
        }
        if !sysDrain.chunks.isEmpty || !micDrain.chunks.isEmpty || sysDrain.droppedSamples > 0 || micDrain.droppedSamples > 0 {
            inputSignalLock.withLock { _ = stopInputSignal?.signal() }
        }
        // Retain pre-roll loss history while recording holds are installed.
        // Outside a recording, discard only losses older than the rolling data.
        if systemBuffer.recordingRetentionError == .inactive,
           micBuffer.recordingRetentionError == .inactive {
            let retentionFrames = CaptureFrame((bufferDurationSeconds + Self.storageMarginSeconds) * AudioConstants.sampleRateInt)
            let systemStart = systemBuffer.visibleRange.map { $0.end - retentionFrames }
            let micStart = micBuffer.visibleRange.map { $0.end - retentionFrames }
            captureLossLock.withLock {
                if let systemStart { systemCaptureLosses.discardKnown(before: systemStart) }
                if let micStart { micCaptureLosses.discardKnown(before: micStart - Self.micRetentionLookbehind) }
            }
        }
    }

    private func processSystemChunks(_ chunks: [AudioSampleChunk], liveTranscriptCutoff: Int64?) {
        recordUncertainChunkTiming(chunks, source: .system)
        routeChunks(chunks, source: .system)
        if let stream = liveTranscriptCaptureStream {
            for chunk in chunks { stream.feedSystemAudio(chunk, before: liveTranscriptCutoff) }
        }
    }

    private func processMicChunks(_ chunks: [AudioSampleChunk], liveTranscriptCutoff: Int64?) {
        recordUncertainChunkTiming(chunks, source: .mic)
        routeChunks(chunks, source: .mic)
        if let stream = liveTranscriptCaptureStream {
            for chunk in chunks { stream.feedMicAudio(chunk, before: liveTranscriptCutoff) }
        }
    }

    private enum CaptureSource { case system, mic }

    private struct RecordingInputRange {
        let source: CaptureSource
        let raw: CaptureFrameRange
        let logicalStart: CaptureFrame
    }

    private func requiredRecordingInputs(in range: CaptureFrameRange, micAdvanceFrames: Int) -> [RecordingInputRange]? {
        let history = captureSourceLock.withLock { captureSourceTimeline }
        guard let segments = history.segments(in: range) else { return nil }
        var inputs: [RecordingInputRange] = []
        let advance = CaptureFrame(micAdvanceFrames)
        for segment in segments {
            if segment.availability.system {
                inputs.append(RecordingInputRange(source: .system, raw: segment.range, logicalStart: segment.range.start))
            }
            if segment.availability.mic {
                let raw = CaptureFrameRange(segment.range.start + advance, segment.range.end + advance)
                guard let rawSegments = history.segments(in: raw) else { return nil }
                for rawSegment in rawSegments where rawSegment.availability.mic {
                    inputs.append(RecordingInputRange(source: .mic, raw: rawSegment.range,
                                                      logicalStart: rawSegment.range.start - advance))
                }
            }
        }
        return inputs
    }

    private func earliestRelevantCaptureLoss(in range: CaptureFrameRange, micAdvanceFrames: Int) -> CaptureFrame? {
        guard !range.isEmpty else { return nil }
        guard let inputs = requiredRecordingInputs(in: range, micAdvanceFrames: micAdvanceFrames) else { return range.start }
        return captureLossLock.withLock {
            inputs.compactMap { input -> CaptureFrame? in
                let losses = input.source == .system ? systemCaptureLosses : micCaptureLosses
                return losses.earliestOverlap(in: input.raw).map { input.logicalStart + ($0 - input.raw.start) }
            }.min()
        }
    }

    private func recordUncertainChunkTiming(_ chunks: [AudioSampleChunk], source: CaptureSource) {
        guard chunks.contains(where: { !$0.timing.hostTimeIsReliable }) else { return }
        // The synthesized position is the best available local estimate; it
        // must not invalidate unrelated audio from the start of the session.
        captureLossLock.withLock {
            for chunk in chunks where !chunk.timing.hostTimeIsReliable {
                let range = CaptureFrameRange(chunk.startFrame, chunk.endFrame)
                logger.error("Capture loss source=\(String(describing: source)) reason=uncertainTiming range=\(String(describing: range))")
                switch source {
                case .system: systemCaptureLosses.record(range)
                case .mic: micCaptureLosses.record(range)
                }
            }
        }
    }

    private func routeChunks(_ chunks: [AudioSampleChunk], source: CaptureSource) {
        // A synthesized capture time cannot prove whether audio belongs on
        // either side of Pause or Stop. It remains available to the independent
        // live transcript, but must never enter a recording or its partial file.
        let chunks = chunks.filter { $0.timing.hostTimeIsReliable }
        guard !chunks.isEmpty else { return }
        var peak: Float = 0
        for chunk in chunks {
            for sample in chunk.samples {
                let a = abs(sample)
                if a > peak { peak = a }
            }
        }
        meterLock.withLock {
            switch source {
            case .system: systemPeakAccum = max(systemPeakAccum, peak)
            case .mic: micPeakAccum = max(micPeakAccum, peak)
            }
        }

        if peak > 0 {
            let sourceEnabled = captureSourceLock.withLock {
                switch source {
                case .system: captureSourceState.systemCaptureEnabled
                case .mic: captureSourceState.micEnabled && captureSourceState.micStatus == .active
                }
            }
            if sourceEnabled, let maxEnd = chunks.map(\.endFrame).max() {
                silenceFailsafeLock.withLock {
                    if isActivelyRecording && peak >= silenceThresholdSnapshot {
                        lastAudibleFrame = max(lastAudibleFrame ?? maxEnd, maxEnd)
                    }
                }
            }
        }

        waveformTracker.feedPeak(peak)

        let buffer = source == .system ? systemBuffer : micBuffer
        for chunk in chunks {
            switch source {
            case .system: recordOverlaps(of: chunk, in: buffer, received: &receivedSystemRanges, source: source)
            case .mic: recordOverlaps(of: chunk, in: buffer, received: &receivedMicRanges, source: source)
            }
            let nanos = UInt64(max(0, Double(chunk.endFrame) * 1_000_000_000.0
                / AudioConstants.sampleRate))
            let endHostTime = AudioConvertNanosToHostTime(nanos)
            chunk.samples.withUnsafeBufferPointer {
                buffer.write($0, startFrame: chunk.startFrame, endHostTime: endHostTime)
            }
        }

    }

    private func recordOverlaps(of chunk: AudioSampleChunk, in buffer: CircularAudioBuffer,
                                received: inout CaptureLossLedger, source: CaptureSource) {
        let incoming = CaptureFrameRange(chunk.startFrame, chunk.endFrame)
        for previous in received.ranges {
            guard let previous else { continue }
            let start = max(incoming.start, previous.start)
            let end = min(incoming.end, previous.end)
            guard start < end else { continue }
            let overlap = CaptureFrameRange(start, end)
            // The ring keeps the first delivery for a frame. An identical retry is
            // harmless. Conflicting or no-longer-comparable PCM is ambiguous.
            let prior = buffer.snapshot(range: overlap)
            let offset = Int(start - incoming.start) * Self.ch
            let count = overlap.count * Self.ch
            if prior.range != overlap || !prior.samples.elementsEqual(chunk.samples[offset..<(offset + count)]) {
                logger.error("Capture loss source=\(String(describing: source)) reason=overlappingPCM range=\(String(describing: overlap))")
                captureLossLock.withLock {
                    if source == .system { systemCaptureLosses.record(overlap) }
                    else { micCaptureLosses.record(overlap) }
                }
            }
        }
        received.record(incoming)
        if buffer.recordingRetentionError == .inactive, let oldest = buffer.visibleRange?.start {
            received.discardKnown(before: oldest)
        }
    }

    private struct RetainedRecordingAudio {
        var system: [Float]
        var mic: [Float]
        var systemReads: [CaptureFrameRange] = []
        var micReads: [CaptureFrameRange] = []
    }

    /// Both silence detection and packing see the same aligned source frames.
    /// A snapshot can be clipped at either end or have an interior hole.
    private func retainedRecordingAudio(in range: CaptureFrameRange, fillMissing: Bool) throws -> RetainedRecordingAudio {
        guard let inputs = requiredRecordingInputs(in: range, micAdvanceFrames: effectiveMicAdvanceFrames) else {
            throw RecordingError.inputNotCaughtUp
        }
        let zeros = [Float](repeating: 0, count: range.count * Self.ch)
        var audio = RetainedRecordingAudio(system: zeros, mic: zeros)
        for input in inputs {
            let fromSystem = input.source == .system
            let buffer = fromSystem ? systemBuffer : micBuffer
            let losses = captureLossLock.withLock { (fromSystem ? systemCaptureLosses : micCaptureLosses).overlaps(in: input.raw) }
            let visible = buffer.visibleRange
            // Once the entire block has left the rolling window, late input
            // cannot fill its holes in that window. Release the writer rather
            // than letting retained PCM accumulate until the hold overruns.
            let agedOut = visible.map { input.raw.end <= $0.start } ?? false
            let staleAfterFrames = CaptureFrame(AudioConstants.sampleRateInt)
            let now = captureFrameNow()
            let staleDeadline = input.raw.end.addingReportingOverflow(staleAfterFrames)
            let sourceStale = (visible?.end ?? 0) < input.raw.end
                && !staleDeadline.overflow && now >= staleDeadline.partialValue
            let canFill = fillMissing || agedOut || sourceStale || (!losses.isEmpty && (visible?.end ?? 0) >= input.raw.end)
            let snapshot = try buffer.recordingSnapshot(range: input.raw, fillMissing: canFill).get()
            guard snapshot.range == input.raw else { throw RecordingError.inputNotCaughtUp }
            if !snapshot.missing.isEmpty {
                captureLossLock.withLock {
                    for missing in snapshot.missing {
                        logger.error("Capture loss source=\(String(describing: input.source)) reason=missingPCM range=\(String(describing: missing))")
                        if fromSystem { systemCaptureLosses.record(missing) } else { micCaptureLosses.record(missing) }
                    }
                }
            }
            // Loss ranges can be conservative, or a later delivery can have
            // filled the lost frames. The snapshot already silences only frames
            // without captured PCM; keep its valid samples while retaining the
            // loss ledger for the warning.
            let samples = snapshot.samples
            let start = Int(input.logicalStart - range.start) * Self.ch
            let destination = start..<(start + samples.count)
            if fromSystem {
                audio.system.replaceSubrange(destination, with: samples)
                audio.systemReads.append(input.raw)
            } else {
                audio.mic.replaceSubrange(destination, with: samples)
                audio.micReads.append(input.raw)
            }
        }
        return audio
    }

    private struct RecordingBlock {
        var kept: [CaptureFrameRange] = []
        var samples: [Float] = []
        var systemReads: [CaptureFrameRange] = []
        var micReads: [CaptureFrameRange] = []
    }

    private func prepareRecordingBlock(_ slice: RecordingSelectionTimeline.Slice?,
                                       filter: inout RecordingSilenceFilter?, preview: Bool, fillMissing: Bool) throws -> RecordingBlock {
        guard let slice else { return RecordingBlock() }
        let range = slice.range
        if preview && !slice.detectSilence { return RecordingBlock(kept: [range]) }
        let audio = try retainedRecordingAudio(in: range, fillMissing: fillMissing)
        let kept = slice.detectSilence
            ? filter?.keptRanges(in: range, system: audio.system, mic: audio.mic) ?? [range]
            : [range]
        guard !preview else { return RecordingBlock(kept: kept) }
        // Include silence-filter inputs: missing audio can affect the filter's
        // decision even when it did not appear in the encoded output.
        var block = RecordingBlock(kept: kept, systemReads: audio.systemReads, micReads: audio.micReads)
        guard !kept.isEmpty else { return block }
        let packed = splitEnabled ? Self.interleave(audio.system, audio.mic) : Self.mixStereo(audio.system, audio.mic)
        if kept == [range] {
            block.samples = packed
        } else {
            for part in kept {
                let lower = Int(part.start - range.start) * Self.ch
                let upper = Int(part.end - range.start) * Self.ch
                block.samples.append(contentsOf: packed[lower..<upper])
            }
        }
        return block
    }

    /// Runs on writeQueue. A missing frame leaves the cursor and filter state
    /// untouched. Capture can fill that hole even after Pause, Resume, or Stop.
    /// The preview is disposable. Only the encoder can reserve a source interval.
    @discardableResult
    private func processRecording(through cutoff: CaptureFrame, at now: CaptureFrame, preview: Bool, fillMissing: Bool = false) -> Bool {
        guard let writer, writeError == nil else { return true }
        while true {
            let plan = selectionTimelineLock.withLock {
                if preview && (previewNeedsReset || previewThrough < emittedThroughSourceFrame) {
                    previewRanges.removeAll(keepingCapacity: true)
                    previewThrough = emittedThroughSourceFrame
                    previewFilter = encodingFilter
                    previewNeedsReset = false
                }
                let start = preview ? previewThrough : emittedThroughSourceFrame
                let end = min(cutoff, pendingStopFrame ?? cutoff, start + CaptureFrame(AudioConstants.sampleRateInt))
                return (start: start, end: end, revision: selectionRevision, timeline: selectionTimeline)
            }
            guard plan.end > plan.start else { return true }
            let slice = plan.timeline.recordingSlices(from: plan.start, to: plan.end, at: now).first
            let end = slice?.range.end ?? plan.end
            var filter = preview ? previewFilter : encodingFilter
            let block: RecordingBlock
            do {
                block = try prepareRecordingBlock(slice, filter: &filter, preview: preview, fillMissing: fillMissing)
            } catch {
                if selectionTimelineLock.withLock({ selectionRevision != plan.revision }) { continue }
                if preview { return false }
                switch error {
                case RecordingRetentionError.unavailableFrame, RecordingError.inputNotCaughtUp: return false
                default: writeError = error; return true
                }
            }
            let reserved = selectionTimelineLock.withLock {
                guard plan.revision == selectionRevision else { return false }
                if preview {
                    for range in block.kept { RecordingSelectionTimeline.append(range, to: &previewRanges) }
                    previewThrough = end
                } else {
                    // Bound subsequent handle edits before appending these samples.
                    emittedThroughSourceFrame = end
                    for range in block.kept { RecordingSelectionTimeline.append(range, to: &encodedRanges) }
                    if let first = previewRanges.first, first.end <= end {
                        previewRanges.removeFirst(previewRanges.prefix { $0.end <= end }.count)
                    }
                }
                return true
            }
            guard reserved else { continue }
            if preview {
                previewFilter = filter
                continue
            }
            encodingFilter = filter
            captureLossLock.withLock {
                for range in block.systemReads { writtenSystemRanges.record(range) }
                for range in block.micReads { writtenMicRanges.record(range) }
            }
            do {
                if !block.samples.isEmpty { try writer.append(samples: block.samples) }
                systemRetentionCursor = max(systemRetentionCursor, end)
                micRetentionCursor = max(micRetentionCursor, end - Self.micRetentionLookbehind)
                guard systemBuffer.advanceRecordingRetention(to: systemRetentionCursor),
                      micBuffer.advanceRecordingRetention(to: micRetentionCursor) else { throw RecordingRetentionError.inactive }
            } catch {
                writeError = error
                return true
            }
        }
    }

    private func updateRecordingWriter() {
        guard writer != nil, writeError == nil else { return }
        let visible = currentVisibleCaptureRange()
        let sources = captureSourceLock.withLock { captureSourceState }
        let sourceEnds = [
            sources.systemCaptureEnabled ? systemBuffer.visibleRange?.end : nil,
            sources.micEnabled && sources.micStatus == .active ? micBuffer.visibleRange?.end : nil,
        ].compactMap { $0 }
        let progressEnd = sourceEnds.max() ?? visible.end
        let sourceGap = (sourceEnds.max() ?? 0) - (sourceEnds.min() ?? 0)
        let staleSourceProgress = sourceEnds.count > 1
            && sourceGap > CaptureFrame(AudioConstants.sampleRateInt)
            ? max(visible.start, progressEnd - CaptureFrame(bufferDurationSeconds * AudioConstants.sampleRateInt))
            : visible.start
        let writerThrough = staleSourceProgress
        let sample: (now: CaptureFrame, revision: UInt64)? = selectionTimelineLock.withLock {
            guard pendingStopFrame == nil else { return nil }
            let now = min(captureFrameNow(), max(visible.end, writerThrough))
            selectionTimeline.extendLive(to: now)
            selectionTimeline.advancePaused(to: max(now, emittedThroughSourceFrame))
            return (now, selectionRevision)
        }
        guard let sample else { return }
        processRecording(through: min(writerThrough, sample.now), at: sample.now, preview: false)
        if writeError != nil {
            // Stop on the main thread through the normal finalization path. The
            // write queue keeps the original error for partial-file handling.
            writeTimer?.cancel()
            writeTimer = nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state == .recording || self.state == .paused else { return }
                self.stopRecording()
            }
            return
        }
        guard encodingFilter != nil else { return }
        let covered = processRecording(through: sample.now, at: sample.now, preview: true)
        let silent = covered && previewFilter?.isPaused == true
        if publishedSilence?.revision == sample.revision, publishedSilence?.paused == silent { return }
        publishedSilence = (sample.revision, silent)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.state == .recording,
                  self.selectionTimelineLock.withLock({ self.selectionRevision == sample.revision }) else { return }
            if self.isSilencePaused != silent { self.isSilencePaused = silent }
        }
    }

    /// Called with selectionTimelineLock held. The encoded prefix is final.
    /// Only the editable tail uses the provisional silence decisions.
    private func displayedRecordingRanges(at now: CaptureFrame) -> [CaptureFrameRange] {
        var ranges = encodedRanges
        var cursor = emittedThroughSourceFrame
        if !previewNeedsReset, previewThrough > cursor, now > cursor {
            for part in previewRanges where part.end > cursor && part.start < now {
                RecordingSelectionTimeline.append(CaptureFrameRange(max(cursor, part.start), min(now, part.end)), to: &ranges)
            }
            cursor = previewThrough
        }
        for range in selectionTimeline.selectedSlices(from: cursor, to: now, at: now) {
            RecordingSelectionTimeline.append(range, to: &ranges)
        }
        return ranges
    }

    /// An Out drag can restore the quiet tail after the last audible segment.
    /// The implicit Out remains the command frame until delayed input is known.
    private func displayedPauseOut(_ edit: RecordingSelectionTimeline.PauseEdit) -> CaptureFrame {
        let frame = min(edit.out, edit.in)
        guard !edit.outWasEdited, !previewNeedsReset,
              max(previewThrough, emittedThroughSourceFrame) >= edit.commandFrame else { return frame }
        if let part = previewRanges.last(where: { $0.start < frame && $0.end > emittedThroughSourceFrame }) {
            return min(frame, part.end)
        }
        return encodedRanges.last(where: { $0.start < frame }).map { min(frame, $0.end) } ?? edit.minimumOut
    }

#if DEBUG
    // Exercise the real timestamped handoff, retention, selection and writer
    // without starting capture devices or installing process signal handlers.
    func deliverRecordingInputForTesting(_ chunk: AudioSampleChunk, microphone: Bool = false) {
        audioProcessingQueue.sync {
            chunk.samples.withUnsafeBufferPointer {
                (microphone ? micSampleHandoff : systemSampleHandoff).write($0, timing: chunk.timing)
            }
            flushAudioHandoffs()
        }
    }

    func queueRecordingInputForTesting(_ chunk: AudioSampleChunk, microphone: Bool = false) {
        audioProcessingQueue.sync {
            chunk.samples.withUnsafeBufferPointer {
                (microphone ? micSampleHandoff : systemSampleHandoff).write($0, timing: chunk.timing)
            }
        }
    }

    func recordCaptureLossForTesting(_ range: CaptureFrameRange, uncertain: Bool) {
        captureLossLock.withLock { systemCaptureLosses.record(range, isUncertain: uncertain) }
    }

    func updateRecordingWriterForTesting() {
        writeQueue.sync { updateRecordingWriter() }
    }

    func failRecordingAppendForTesting(_ error: Error) {
        writeQueue.sync { writer?.appendErrorForTesting = error }
    }

    func recordingCaptureLossTotalsForTesting() -> (gaps: Int, frames: Int, uncertainGaps: Int)? {
        writeQueue.sync { captureLossTotalsForTesting }
    }

    func reloadRecordingsForTesting() async {
        await loadRecentRecordings(reset: true)
    }
#endif

    private func consumeMeterPeaks() -> (system: Float, mic: Float) {
        meterLock.lock()
        let sys = systemPeakAccum
        let mic = micPeakAccum
        systemPeakAccum = 0
        micPeakAccum = 0
        meterLock.unlock()
        return (sys, mic)
    }

    @MainActor
    func startWaveformTimer(isVisible: @escaping @MainActor () -> Bool) {
        // All MenuBarExtra hosts share this timer. One host disappearing must
        // not stop updates for another host that remains visible.
        guard waveformTimer == nil else {
            updateWaveformDisplay(isVisible: isVisible())
            return
        }
        updateWaveformDisplay(isVisible: isVisible())
        waveformTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateWaveformDisplay(isVisible: isVisible())
            }
        }
    }

    private func updateWaveformDisplay(isVisible: Bool) {
        guard isVisible, state == .buffering || state == .recording || state == .paused else { return }
        updateWaveformFromBuffers()
    }

    private func updateWaveformFromBuffers() {
        // Level meters: consume peaks tracked inline in audio callbacks
        let meterPeaks = consumeMeterPeaks()
        systemLevel = max(systemLevel * 0.6, meterPeaks.system)
        micLevel = max(micLevel * 0.6, meterPeaks.mic)

        // Waveform from shared tracker — peaks are already merged across sources
        // and bars commit on a single wall-clock cadence.
        let (peaks, states) = waveformTracker.getBarPeaks()
        waveformAmplitudes = peaks
        waveformBarStates = states
        visibleCaptureRange = currentVisibleCaptureRange()
        if state == .paused {
            selectionTimelineLock.withLock {
                selectionTimeline.advancePaused(to: max(min(visibleCaptureRange.end, captureFrameNow()), emittedThroughSourceFrame))
                if let edit = selectionTimeline.pauseEdit {
                    pausedSelectionRange = CaptureFrameRange(displayedPauseOut(edit), edit.in)
                }
                recordingSelectedRanges = displayedRecordingRanges(at: min(visibleCaptureRange.end, captureFrameNow()))
            }
        } else if state == .recording {
            recordingSelectedRanges = selectionTimelineLock.withLock {
                displayedRecordingRanges(at: min(visibleCaptureRange.end, captureFrameNow()))
            }
        }
        updateFilledBarCount()
    }

    private func currentVisibleCaptureRange() -> CaptureFrameRange {
        let system = systemBuffer.visibleRange
        let mic = micBuffer.visibleRange
        let sources = captureSourceLock.withLock { captureSourceState }
        let storageRange: CaptureFrameRange
        switch (
            sources.systemCaptureEnabled ? system : nil,
            sources.micEnabled && sources.micStatus == .active ? mic : nil
        ) {
        case let (.some(a), .some(b)): storageRange = commonRange(a, b)
        case let (.some(a), .none): storageRange = a
        case let (.none, .some(b)): storageRange = b
        case (.none, .none):
            if let system { storageRange = system }
            else if let mic { storageRange = mic }
            else { return CaptureFrameRange(0, 0) }
        }
        let visibleFrames = CaptureFrame(bufferDurationSeconds * AudioConstants.sampleRateInt)
        return CaptureFrameRange(
            max(storageRange.start, storageRange.end - visibleFrames),
            storageRange.end
        )
    }

    private func initialRecordingCaptureRange() -> CaptureFrameRange {
        let sources = captureSourceLock.withLock { captureSourceState }
        let ranges = [
            sources.systemCaptureEnabled ? systemBuffer.visibleRange : nil,
            sources.micEnabled && sources.micStatus == .active ? micBuffer.visibleRange : nil,
        ].compactMap { $0 }
        guard let start = ranges.map(\.start).min(), let end = ranges.map(\.end).max() else {
            return CaptureFrameRange(0, 0)
        }
        let frames = CaptureFrame(bufferDurationSeconds * AudioConstants.sampleRateInt)
        return CaptureFrameRange(max(start, end - frames), end)
    }

    private func visibleRange(system: CaptureFrameRange, mic: CaptureFrameRange) -> CaptureFrameRange {
        if system.isEmpty { return mic }
        if mic.isEmpty { return system }
        return commonRange(system, mic)
    }

    private func commonRange(_ a: CaptureFrameRange, _ b: CaptureFrameRange) -> CaptureFrameRange {
        let start = max(a.start, b.start)
        return CaptureFrameRange(start, max(start, min(a.end, b.end)))
    }

    private func startMic() async {
        let granted = await MicrophoneCapture.requestPermission()
        guard granted else {
            await MainActor.run {
                self.micStatus = .permissionDenied
            }
            return
        }
        do {
            let resolvedID = selectedMicUID.flatMap { deviceEnumerator.deviceID(forUID: $0) }
            let mode = currentMicChannelMode() ?? .monoDevice
            let gainDB = currentMicGainDB()
            try micCapture.start(deviceID: resolvedID, channelMode: mode, gainDB: gainDB)
            await MainActor.run {
                self.micStatus = .active
            }
        } catch {
            await MainActor.run {
                self.micStatus = .failed(error.localizedDescription)
            }
        }
    }

    // MARK: - Errors

    private enum RecordingError: Error, LocalizedError {
        case noWriter
        case captureLoss
        case inputNotCaughtUp
        case noSelectedAudio

        var errorDescription: String? {
            switch self {
            case .noWriter: return "No active writer"
            case .captureLoss: return "Some selected audio was lost or has ambiguous capture timestamps."
            case .inputNotCaughtUp: return "An audio input did not provide the selected recording before the capture deadline."
            case .noSelectedAudio: return "No audio was captured in the selected recording range."
            }
        }
    }
}
