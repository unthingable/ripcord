import AVFoundation
import XCTest
@testable import Ripcord

#if DEBUG
@MainActor
final class SilenceAutoStopTests: XCTestCase {

    // 1. Default silenceAutoStopSeconds == 1800 and UserDefaults persistence.
    func testDefaultAndUserDefaultsPersistence() throws {
        let suite = "RipcordAutoStopPersistence." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let initial = RecordingManager(defaults: defaults, startCaptureServices: false)
        XCTAssertTrue(initial.silenceAutoPauseEnabled)
        XCTAssertEqual(initial.silenceAutoStopSeconds, 1800)

        initial.updateSilenceAutoStopSeconds(900)
        XCTAssertEqual(initial.silenceAutoStopSeconds, 900)
        XCTAssertEqual(defaults.integer(forKey: SettingsKey.silenceAutoStopSeconds), 900)

        let reloaded = RecordingManager(defaults: defaults, startCaptureServices: false)
        XCTAssertEqual(reloaded.silenceAutoStopSeconds, 900)

        // Setting 0 (Off) persists and does not fall back to default 1800.
        reloaded.updateSilenceAutoStopSeconds(0)
        XCTAssertEqual(reloaded.silenceAutoStopSeconds, 0)
        let reloadedOff = RecordingManager(defaults: defaults, startCaptureServices: false)
        XCTAssertEqual(reloadedOff.silenceAutoStopSeconds, 0)

        // Negative values clamp to 0.
        reloadedOff.updateSilenceAutoStopSeconds(-42)
        XCTAssertEqual(reloadedOff.silenceAutoStopSeconds, 0)
        XCTAssertEqual(defaults.integer(forKey: SettingsKey.silenceAutoStopSeconds), 0)

        // Verify duration formatting helper.
        XCTAssertEqual(RecordingManager.formatAutoStopDuration(5), "5s")
        XCTAssertEqual(RecordingManager.formatAutoStopDuration(300), "5 min")
        XCTAssertEqual(RecordingManager.formatAutoStopDuration(1800), "30 min")
        XCTAssertEqual(RecordingManager.formatAutoStopDuration(3600), "1 hr")
        XCTAssertEqual(RecordingManager.formatAutoStopDuration(7200), "2 hr")
    }

    // 2. Auto-stop after prolonged silence with silenceAutoPauseEnabled = false
    //    saves a valid file, returns to .buffering, and sets autoStopNotice.
    func testAutoStopAfterSilenceWithoutAutoPauseSavesFileAndSetsNotice() async throws {
        let f = try Fixture()
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceAutoStopSeconds(2)

        f.start()
        // Send 1 second of silence — not yet at 2s timeout.
        f.send(0..<48_000)
        f.clock.set(48_000)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .recording)
        XCTAssertNil(f.manager.autoStopNotice)

        // Send another second of silence — reaches 2s timeout.
        f.send(48_000..<96_000)
        f.clock.set(96_000)
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())

        let info = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.state, .buffering)
        XCTAssertGreaterThan(info.duration, 0)
        XCTAssertEqual(f.manager.autoStopNotice, "Recording auto-stopped after 2s of silence.")
    }

    // 3. Auto-stop with silenceAutoPauseEnabled = true (auto-pause activates first,
    //    then auto-stop fires cleanly and saves).
    func testAutoStopWithAutoPauseEnabledSavesCleanly() async throws {
        let f = try Fixture()
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = true
        f.manager.silenceTimeoutSeconds = 0.2
        f.manager.updateSilenceAutoStopSeconds(2)

        f.start()
        // Deliver silence beyond auto-pause timeout (0.2s) so auto-pause activates.
        f.send(0..<24_000)
        f.clock.set(24_000)
        f.manager.updateRecordingWriterForTesting()
        try await f.waitForCondition { f.manager.isSilencePaused }
        XCTAssertTrue(f.manager.isSilencePaused)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())

        // Continue silence until auto-stop threshold (2s).
        f.send(24_000..<96_000)
        f.clock.set(96_000)
        f.manager.updateRecordingWriterForTesting()
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())

        let info = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.state, .buffering)
        XCTAssertFalse(f.manager.isSilencePaused)
        XCTAssertGreaterThan(info.duration, 0)
        XCTAssertEqual(f.manager.autoStopNotice, "Recording auto-stopped after 2s of silence.")
    }

    // 4. Audible audio above silenceThreshold resets the timer and prevents auto-stop
    //    (including when mic is off and only system audio is active).
    func testAudibleAudioResetsTimerAndPreventsAutoStop() async throws {
        let f = try Fixture(mic: false)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceThreshold(0.05)
        f.manager.updateSilenceAutoStopSeconds(2)

        f.start()
        // 1.5s of silence, then 0.5s of audible system audio (above 0.05 threshold).
        f.send(0..<72_000)
        f.send(72_000..<96_000, tone: 800, amplitude: 0.2)
        f.clock.set(96_000)
        // Even though total elapsed is 2s, audible audio ended at frame 96_000.
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .recording)

        // 1.5s more silence (to frame 168_000) — still < 2s since last audible (96_000).
        f.send(96_000..<168_000, tone: 800, amplitude: 0.01) // below 0.05 threshold
        f.clock.set(168_000)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .recording)

        // Raise threshold mid-recording and verify it takes effect immediately:
        // send audio at 0.2 amplitude when threshold is now 0.5 -> treated as silent.
        f.manager.updateSilenceThreshold(0.5)
        f.send(168_000..<192_000, tone: 800, amplitude: 0.2)
        f.clock.set(192_000) // 96_000 frames (2s) since lastAudibleFrame (96_000)
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())

        let info = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.state, .buffering)
        XCTAssertGreaterThan(info.duration, 0)
    }

    func testThresholdChangesKeepAutoPauseAndAutoStopInAgreement() async throws {
        let f = try Fixture(mic: false)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = true
        f.manager.silenceTimeoutSeconds = 0.2
        f.manager.updateSilenceAutoStopSeconds(2)
        f.manager.updateSilenceThreshold(0.5)
        f.start()

        // This level is audible at the lowered threshold and resets both timers.
        f.manager.updateSilenceThreshold(0.05)
        f.send(0..<48_000, tone: 800, amplitude: 0.2)
        f.clock.set(48_000)
        f.manager.updateRecordingWriterForTesting()
        XCTAssertFalse(f.manager.isSilencePaused)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())

        // Raising the threshold makes the same level silent to both systems.
        f.manager.updateSilenceThreshold(0.5)
        f.send(48_000..<72_000, tone: 800, amplitude: 0.2)
        f.clock.set(72_000)
        f.manager.updateRecordingWriterForTesting()
        try await f.waitForCondition { f.manager.isSilencePaused }
        XCTAssertTrue(f.manager.isSilencePaused)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())

        f.send(72_000..<144_000, tone: 800, amplitude: 0.2)
        f.clock.set(144_000)
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())
        _ = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.state, .buffering)
    }

    func testPendingAudibleHandoffIsDrainedBeforeAutoStopDecision() async throws {
        let f = try Fixture(mic: false)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceAutoStopSeconds(2)
        f.start()
        f.send(0..<96_000)
        f.clock.set(96_000)
        f.manager.updateRecordingWriterForTesting()
        f.clock.set(191_999)
        let pending = f.makeChunk(191_500..<192_000, tone: 800, amplitude: 0.4)
        f.manager.queueRecordingInputForTesting(pending)
        f.clock.set(192_000)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .recording)
        f.manager.stopRecording()
        _ = try await f.waitForSavedRecording()
    }

    func testUncertainOverflowBoundsDoNotBecomeExactLostSeconds() async throws {
        let f = try Fixture(mic: false)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.start()
        f.send(0..<48_000, tone: 800, amplitude: 0.2)
        // Keep exact, valid PCM while adding an overflow-style conservative bound.
        f.manager.recordCaptureLossForTesting(CaptureFrameRange(0, 1_000_000_000), uncertain: true)
        f.clock.set(48_000)
        f.manager.stopRecording()
        _ = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.recordingCaptureWarning,
                       "Audio capture loss: no exact duration available; plus 1 uncertain/overflow bound(s).")
    }

    // 5. Manual .paused state auto-stops after silenceAutoStopSeconds and sets the paused notice.
    func testManualPausedStateAutoStopsAndSetsPausedNotice() async throws {
        let f = try Fixture()
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceAutoStopSeconds(2)

        f.start()
        f.send(0..<24_000, tone: 800, amplitude: 0.5)
        f.clock.set(24_000)
        f.manager.pauseRecording()
        XCTAssertEqual(f.manager.state, .paused)

        // Even if loud audio arrives while paused, paused timer is based on pausedAtFrame.
        f.send(24_000..<72_000, tone: 800, amplitude: 0.8)
        f.clock.set(72_000) // 1s paused
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .paused)

        f.send(72_000..<120_000, tone: 800, amplitude: 0.8)
        f.clock.set(120_000) // 2s paused
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())

        let info = try await f.waitForSavedRecording()
        XCTAssertEqual(f.manager.state, .buffering)
        XCTAssertGreaterThan(info.duration, 0)
        XCTAssertEqual(f.manager.autoStopNotice, "Recording auto-stopped after 2s paused.")
    }

    // 6. silenceAutoStopSeconds == 0 (Off) never auto-stops.
    func testAutoStopOffNeverTriggers() async throws {
        let f = try Fixture()
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceAutoStopSeconds(0)

        f.start()
        f.send(0..<48_000)
        // Advance clock far into the future (2 hours) while recording.
        f.clock.set(2 * 3600 * 48_000)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .recording)
        XCTAssertNil(f.manager.autoStopNotice)

        // Pause at the delivered frame so finalization doesn't try to fill 2 hours of gap.
        f.clock.set(48_000)
        f.manager.pauseRecording()
        f.clock.set(4 * 3600 * 48_000)
        XCTAssertFalse(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertEqual(f.manager.state, .paused)
        XCTAssertNil(f.manager.autoStopNotice)

        f.manager.stopRecording()
        let info = try await f.waitForSavedRecording()
        XCTAssertGreaterThan(info.duration, 0)
    }

    // 7. Auto-stop suppresses postRecordingTranscriptionPromptRequested in .prompt mode;
    //    starting a new recording clears autoStopNotice.
    func testAutoStopSuppressesTranscriptionPromptAndNextRecordingClearsNotice() async throws {
        let f = try Fixture()
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.manager.updateSilenceAutoStopSeconds(2)
        f.manager.postRecordingTranscriptionMode = .prompt
        f.manager.transcriptionService.state = .ready

        f.start()
        f.send(0..<96_000)
        f.clock.set(96_000)
        XCTAssertTrue(f.manager.checkSilenceAutoStopIfNeeded())
        XCTAssertFalse(f.manager.postRecordingTranscriptionPromptRequested)

        _ = try await f.waitForSavedRecording()
        XCTAssertFalse(f.manager.postRecordingTranscriptionPromptRequested)
        XCTAssertNil(f.manager.pendingPostRecordingTranscription)
        XCTAssertNotNil(f.manager.autoStopNotice)

        // Starting a new recording clears autoStopNotice.
        f.send(96_000..<100_800, tone: 400, amplitude: 0.3)
        f.clock.set(100_800)
        f.manager.startRecording()
        XCTAssertEqual(f.manager.state, .recording)
        XCTAssertNil(f.manager.autoStopNotice)

        // Manual stop in .prompt mode still requests the prompt.
        f.send(100_800..<110_400, tone: 400, amplitude: 0.3)
        f.clock.set(110_400)
        f.manager.stopRecording()
        XCTAssertTrue(f.manager.postRecordingTranscriptionPromptRequested)
        try await f.waitForFinalization()
    }

    // MARK: - Helpers

    private final class CaptureClock: @unchecked Sendable {
        static let base: Int64 = 4_800_000
        private let lock = NSLock()
        private var value = base - 48_000
        func now() -> Int64 { lock.withLock { value } }
        func set(_ offset: Int) { lock.withLock { value = Self.base + Int64(offset) } }
    }

    @MainActor private final class Fixture {
        let clock = CaptureClock()
        let manager: RecordingManager
        private let directory: URL
        private let defaults: UserDefaults
        private let suite = "RipcordAutoStopTests." + UUID().uuidString
        private let mic: Bool

        init(mic: Bool = false) throws {
            self.mic = mic
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defaults.set(directory.path, forKey: SettingsKey.outputDirectory)
            defaults.set(1, forKey: SettingsKey.bufferDuration)
            defaults.set(1, forKey: SettingsKey.captureDuration)
            defaults.set(mic, forKey: SettingsKey.micEnabled)
            defaults.set(true, forKey: SettingsKey.systemCaptureEnabled)
            let clock = self.clock
            manager = RecordingManager(
                defaults: defaults,
                startCaptureServices: false,
                stopCoverageTimeout: 3,
                captureFrameNow: { clock.now() }
            )
            manager.state = .buffering
            manager.outputFormat = .wav
            manager.audioQuality = .high
            manager.channelSplit = true
            manager.updateSilenceThreshold(0.01)
            if mic {
                manager.micStatus = .active
            }
        }

        func at(_ offset: Int) -> Int64 { CaptureClock.base + Int64(offset) }

        func start(preRoll: Int = 4_800) {
            send(-preRoll..<0, tone: 300, amplitude: 0.12)
            if mic { send(-preRoll..<0, mic: true) }
            clock.set(0)
            manager.startRecording()
            XCTAssertEqual(manager.state, .recording)
        }

        func send(
            _ range: Range<Int>,
            tone: Double = 0,
            amplitude: Double = 0.7,
            mic: Bool = false,
            reliable: Bool = true
        ) {
            for first in stride(from: range.lowerBound, to: range.upperBound, by: 512) {
                let end = min(first + 512, range.upperBound)
                var samples = [Float]()
                samples.reserveCapacity((end - first) * 2)
                for frame in first..<end {
                    let value = Float(amplitude * sin(2 * .pi * tone * Double(frame) / 48_000))
                    samples.append(value)
                    samples.append(value)
                }
                let timing = AudioSampleTiming(
                    hostTime: AudioSampleTiming.hostTime(atFrame: at(first)),
                    sampleTime: Double(at(first)),
                    sampleRate: 48_000,
                    channelsPerFrame: 2,
                    hostTimeIsReliable: reliable
                )
                manager.deliverRecordingInputForTesting(
                    AudioSampleChunk(samples: samples, timing: timing),
                    microphone: mic
                )
            }
        }

        func makeChunk(_ range: Range<Int>, tone: Double, amplitude: Double) -> AudioSampleChunk {
            var samples = [Float]()
            for frame in range {
                let value = Float(amplitude * sin(2 * .pi * tone * Double(frame) / 48_000))
                samples.append(value)
                samples.append(value)
            }
            let timing = AudioSampleTiming(
                hostTime: AudioSampleTiming.hostTime(atFrame: at(range.lowerBound)),
                sampleTime: Double(at(range.lowerBound)), sampleRate: 48_000, channelsPerFrame: 2
            )
            return AudioSampleChunk(samples: samples, timing: timing)
        }

        func waitForCondition(_ predicate: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !predicate() && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func waitForFinalization() async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while manager.isFinalizingRecording && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(manager.isFinalizingRecording)
        }

        func waitForSavedRecording() async throws -> RecordingInfo {
            try await waitForFinalization()
            XCTAssertEqual(manager.state, .buffering)
            let info = try XCTUnwrap(manager.recentRecordings.first)
            let file = try AVAudioFile(forReading: info.url)
            XCTAssertGreaterThan(file.length, 0)
            return info
        }

        func removeFiles() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
    }
}
#endif
