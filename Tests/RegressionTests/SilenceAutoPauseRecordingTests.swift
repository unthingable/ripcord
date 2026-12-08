import AVFoundation
import XCTest
@testable import Ripcord

#if DEBUG
@MainActor
final class SilenceAutoPauseRecordingTests: XCTestCase {
    private static let formats: [AudioOutputFormat] = [.wav, .m4a]

    func testStopPreservesInteriorSpeechRegardlessOfDeliveryOrder() async throws {
        for format in Self.formats {
            var control: Decoded?
            for delivery in [Delivery.inOrder, .afterStop, .tailFirst] {
                let f = try Fixture(format)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<24_000)
                f.clock.set(24_000)
                f.manager.updateRecordingWriterForTesting()
                f.clock.set(36_000)
                if delivery == .inOrder {
                    f.send(24_000..<31_200, tone: 800)
                    f.send(31_200..<36_000)
                }
                f.manager.stopRecording()
                if delivery == .tailFirst {
                    f.send(31_200..<36_000)
                    try await f.expectWaiting()
                }
                if delivery != .inOrder {
                    f.send(24_000..<31_200, tone: 800)
                    if delivery == .afterStop { f.send(31_200..<36_000) }
                }
                let saved = try await f.decoded()
                XCTAssertGreaterThan(saved.tone(800), 0.4)
                XCTAssertEqual(saved.inputFrames, 4_800 + 4_800 + 7_200 + 4_800, accuracy: 3)
                if let control { saved.assertMatches(control) } else { control = saved }
            }
        }
    }

    func testDelayedPrePauseSpeechSurvivesPauseStopAndResumeWithoutIncludingPrivateAudio() async throws {
        for format in Self.formats {
            for delivery in [PauseDelivery.whilePaused, .afterStop, .afterResume] {
                let resume = delivery == .afterResume
                let f = try Fixture(format)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<24_000)
                f.clock.set(31_200)
                f.manager.updateRecordingWriterForTesting()
                f.manager.liveTranscriptEnabled = true
                f.manager.pauseRecording()
                XCTAssertTrue(f.manager.liveTranscriptEnabled)
                if delivery == .whilePaused { f.send(24_000..<31_200, tone: 800) }
                f.send(31_200..<43_200, tone: 2_400) // Paused audio is still arriving on the same handoff.
                f.clock.set(43_200)
                if resume {
                    f.manager.resumeRecording()
                    f.send(24_000..<31_200, tone: 800)
                    f.send(43_200..<50_400, tone: 1_200)
                    f.clock.set(50_400)
                }
                f.manager.stopRecording()
                if delivery == .afterStop {
                    try await f.expectWaiting()
                    f.send(24_000..<31_200, tone: 800)
                }
                let saved = try await f.decoded()
                XCTAssertGreaterThan(saved.tone(800), 0.4)
                XCTAssertLessThan(saved.tone(2_400), 0.045)
                XCTAssertEqual(saved.inputFrames, 16_800 + (resume ? 7_200 : 0), accuracy: 3)
                if resume { XCTAssertGreaterThan(saved.tone(1_200), 0.4) }
            }
        }
    }

    func testManualOutAndInSelectTheLatePrefixAndExplicitSilentPickup() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.start()
            f.send(0..<24_000)
            f.clock.set(31_200)
            f.manager.updateRecordingWriterForTesting()
            f.manager.pauseRecording()
            f.clock.set(60_000)
            // The interval between Out and In is deliberately unavailable.
            // The explicit pickup lasts well beyond the automatic silence timeout.
            f.send(36_000..<55_200)
            f.send(55_200..<60_000, tone: 1_200)
            f.manager.updatePausedSelection(out: f.at(27_600), in: f.at(36_000))
            f.manager.stopRecording()
            f.send(24_000..<27_600, tone: 800)
            let saved = try await f.decoded()
            XCTAssertEqual(saved.inputFrames, 4_800 + 4_800 + 3_600 + 24_000, accuracy: 3)
            XCTAssertGreaterThan(saved.tone(800), 0.4)
            XCTAssertGreaterThan(saved.tone(1_200), 0.4)
        }
    }

    func testUnfilledInteriorOnOneEnabledInputIsSavedWithWarning() async throws {
        for format in Self.formats {
            let f = try Fixture(format, mic: true, timeout: 0.15)
            defer { f.removeFiles() }
            f.start()
            f.send(0..<36_000)
            f.send(0..<21_000, mic: true)
            f.send(21_001..<36_000, mic: true)
            f.clock.set(36_000)
            f.manager.stopRecording()
            _ = try await f.decoded()
            XCTAssertNotNil(f.manager.recordingCaptureWarning)
        }
    }

    func testTwoCaptureGapsReportExactDurationAndStillSave() async throws {
        let f = try Fixture(.wav, mic: true, timeout: 0.15)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.start()
        f.send(0..<36_000, tone: 800)
        f.send(0..<9_600, mic: true)
        f.send(12_000..<21_600, mic: true)
        f.send(24_000..<36_000, mic: true)
        f.clock.set(36_000)
        f.manager.stopRecording()
        let saved = try await f.decoded()
        XCTAssertEqual(saved.inputFrames, 40_800, accuracy: 3)
        let totals = try XCTUnwrap(f.manager.recordingCaptureLossTotalsForTesting())
        XCTAssertEqual(totals.gaps, 2)
        XCTAssertEqual(totals.frames, 4_800)
        XCTAssertEqual(f.manager.recordingCaptureWarning,
                       "Audio capture loss: 2 exact gap(s), 0.10 seconds total.")
    }

    func testFatalAppendErrorStopsRecordingAndSurfacesFailure() async throws {
        let f = try Fixture(.wav)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.start()
        f.manager.failRecordingAppendForTesting(NSError(
            domain: "RecordingWriterTest", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Injected writer failure"]
        ))
        f.send(0..<96_000, tone: 800)
        f.clock.set(96_000)
        f.manager.updateRecordingWriterForTesting()
        let deadline = ContinuousClock.now + .seconds(3)
        while f.manager.state == .recording && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNotEqual(f.manager.state, .recording)
        try await f.assertFailed(containing: "Injected writer failure")
    }

    func testAgedOutUnreportedGapDoesNotStallStreamingWriter() async throws {
        let f = try Fixture(.wav)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.start()
        f.send(0..<4_800, tone: 800)
        f.send(4_801..<240_000, tone: 800)
        f.clock.set(240_000)
        f.manager.updateRecordingWriterForTesting()
        f.manager.stopRecording()
        let saved = try await f.decoded()
        XCTAssertEqual(saved.inputFrames, 244_800, accuracy: 1)
        XCTAssertGreaterThan(saved.tone(800), 0.4)
        XCTAssertNotNil(f.manager.recordingCaptureWarning)
    }

    func testStalledRequiredInputDoesNotExhaustHealthyInputsRetention() async throws {
        let f = try Fixture(.wav, mic: true, timeout: 0.15)
        defer { f.removeFiles() }
        f.manager.silenceAutoPauseEnabled = false
        f.start()
        // The microphone delivers only pre-roll. System audio continues beyond
        // the ring's 30-second retention horizon.
        f.send(0..<1_500_000, tone: 800)
        f.clock.set(1_500_000)
        f.manager.updateRecordingWriterForTesting()
        f.manager.stopRecording()
        let saved = try await f.decoded()
        XCTAssertGreaterThan(saved.inputFrames, 1_400_000)
        XCTAssertGreaterThan(saved.tone(800, channel: 0), 0.4)
        XCTAssertNotNil(f.manager.recordingCaptureWarning)
        XCTAssertEqual(f.manager.state, .buffering)
    }

    func testLateBeginningOfTheSecondInputCanCompleteSelectedPreRoll() async throws {
        for format in Self.formats {
            for lateMic in [true, false] {
                let f = try Fixture(format, mic: true, timeout: 0.5)
                defer { f.removeFiles() }
                f.send(-4_800..<0, mic: !lateMic)
                f.send(-2_400..<0, mic: lateMic)
                f.clock.set(0)
                f.manager.startRecording()
                f.manager.stopRecording()
                try await f.expectWaiting()
                f.send(-4_800 ..< -2_400, tone: 800, mic: lateMic)
                let saved = try await f.decoded()
                XCTAssertEqual(saved.inputFrames, 4_800, accuracy: 1)
                XCTAssertGreaterThan(saved.tone(800, channel: lateMic ? 1 : 0), 0.4)
            }
        }
    }

    func testMovingAnOutOrInHandleIntoVerifiedAutoSilenceRestoresTheRequestedFrames() async throws {
        for format in Self.formats {
            for moveOut in [true, false] {
                let f = try Fixture(format)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<24_000)
                f.clock.set(24_000)
                f.manager.updateRecordingWriterForTesting()
                f.manager.pauseRecording()
                XCTAssertEqual(f.manager.pausedSelectionRange?.start, f.at(4_800))
                f.clock.set(36_000)
                f.send(24_000..<30_000)
                f.send(30_000..<36_000, tone: 2_400)
                if moveOut { f.manager.updatePausedSelection(out: f.at(30_000)) }
                else { f.manager.updatePausedSelection(in: f.at(18_000)) }
                f.manager.stopRecording()
                let saved = try await f.decoded()
                XCTAssertEqual(saved.inputFrames, moveOut ? 34_800 : 27_600, accuracy: 1)
                if moveOut { XCTAssertLessThan(saved.tone(2_400), 0.045) }
                else { XCTAssertGreaterThan(saved.tone(2_400), 0.4) }
            }
        }
    }

    func testDisabledAutoPauseKeepsQuietAndClipsACallbackAcrossManualBoundaries() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.manager.silenceAutoPauseEnabled = false
            f.start()
            f.clock.set(20_123)
            f.manager.pauseRecording()
            f.clock.set(29_119)
            f.manager.resumeRecording()
            f.clock.set(40_027)
            f.manager.stopRecording()
            // Neither command falls on a callback boundary.
            f.send(0..<20_480)
            f.send(20_480..<28_672, tone: 2_400)
            f.send(28_672..<41_000, tone: 800)
            let saved = try await f.decoded()
            XCTAssertEqual(saved.inputFrames, 4_800 + 20_123 + 40_027 - 29_119, accuracy: 1)
            XCTAssertLessThan(saved.tone(2_400), 0.045)
            XCTAssertGreaterThan(saved.tone(800), 0.4)
        }
    }

    func testAmbiguousAudioInsideAnAutomaticCutWarns() async throws {
        for format in Self.formats {
            for reliable in [true, false] {
                let f = try Fixture(format)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<36_000)
                // Competing PCM at identical source frames, or an unreliable
                // capture stamp. Neither can prove these frames were silent.
                f.send(24_000..<27_600, tone: 800, reliable: reliable)
                f.clock.set(36_000)
                f.manager.stopRecording()
                _ = try await f.decoded()
                XCTAssertNotNil(f.manager.recordingCaptureWarning)
            }
        }
    }

    func testSilenceUsesTheSameMicrophoneAdvanceAsTheEncoder() async throws {
        for format in Self.formats {
            for pause in [false, true] {
                let f = try Fixture(format, mic: true, advanceMs: 100)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<30_000)
                f.send(0..<30_000, mic: true)
                f.clock.set(30_000)
                if pause {
                    f.manager.pauseRecording()
                    f.clock.set(42_000)
                }
                f.manager.stopRecording()
                f.send(34_800..<42_000, tone: 2_400, mic: true)
                try await f.expectWaiting()
                // Only this raw interval maps to the final 100 ms before the command.
                f.send(30_000..<34_800, tone: 800, mic: true)
                let saved = try await f.decoded()
                XCTAssertLessThan(saved.tone(800), 0.045)
                XCTAssertGreaterThan(saved.tone(800, channel: 1), 0.4)
                XCTAssertLessThan(saved.tone(2_400, channel: 1), 0.045)
                XCTAssertEqual(saved.inputFrames, 4_800 + 4_800 + 4_800, accuracy: 3)
            }
        }
    }

    func testFinalizedEditMapsACropAcrossAnAutomaticSilenceCut() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.start()
            f.send(0..<12_000, tone: 800)
            f.send(12_000..<28_800)
            f.send(28_800..<36_000, tone: 1_200)
            f.clock.set(36_000)
            f.manager.stopRecording()
            let original = try await f.decoded()
            XCTAssertGreaterThan(original.tone(800), 0.4)
            XCTAssertGreaterThan(original.tone(1_200), 0.4)

            f.manager.startWaveformTimer(isVisible: { true })
            f.manager.updateLatestRecordingEdit(start: f.at(24_000))
            await f.manager.applyLatestRecordingEdit()
            XCTAssertNil(f.manager.latestRecordingEditError)
            let cropped = try await f.decoded()
            XCTAssertLessThan(cropped.tone(800), 0.045)
            XCTAssertGreaterThan(cropped.tone(1_200), 0.4)
            XCTAssertEqual(cropped.inputFrames, 7_200, accuracy: 16)
        }
    }

    func testFinalizedEditSurvivesDirectoryAliasReloadAndRename() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.start()
            f.send(0..<9_600, tone: 800)
            f.clock.set(9_600)
            f.manager.stopRecording()
            _ = try await f.decoded()
            let originalDirectory = f.manager.outputDirectory
            let alias = originalDirectory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: originalDirectory)
            defer { try? FileManager.default.removeItem(at: alias) }
            f.manager.outputDirectory = alias
            await f.manager.reloadRecordingsForTesting()
            f.manager.startWaveformTimer(isVisible: { true })
            f.manager.updateLatestRecordingEdit(start: f.at(2_400))
            XCTAssertTrue(f.manager.isEditingLatestRecording)
            f.manager.cancelLatestRecordingEdit()
            f.manager.renameRecording(try XCTUnwrap(f.manager.recentRecordings.first), to: "renamed")
            XCTAssertTrue(f.manager.hasEditableLatestRecording)
            f.manager.updateLatestRecordingEdit(start: f.at(2_400))
            XCTAssertTrue(f.manager.isEditingLatestRecording)
            f.manager.cancelLatestRecordingEdit()
        }
    }

    func testExpiredUnlocatedHandoffLossDoesNotFailCleanRecording() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.clock.set(-120_000)
            let timing = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: f.at(-216_001)),
                                           sampleTime: nil, sampleRate: 48_000,
                                           channelsPerFrame: 2, hostTimeIsReliable: false)
            f.manager.deliverRecordingInputForTesting(AudioSampleChunk(
                samples: [Float](repeating: 0, count: 96_001 * 2), timing: timing))
            f.send(-110_000 ..< -4_800, tone: 800)
            f.start()
            f.send(0..<4_800, tone: 800)
            f.clock.set(4_800)
            f.manager.stopRecording()
            let saved = try await f.decoded()
            XCTAssertGreaterThan(saved.tone(800), 0.4)
        }
    }

    func testUnlocatedHandoffLossInsideSelectionWarns() async throws {
        for format in Self.formats {
            let f = try Fixture(format)
            defer { f.removeFiles() }
            f.start()
            f.clock.set(4_800)
            let timing = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: f.at(-91_201)),
                                           sampleTime: nil, sampleRate: 48_000,
                                           channelsPerFrame: 2, hostTimeIsReliable: false)
            f.manager.deliverRecordingInputForTesting(AudioSampleChunk(
                samples: [Float](repeating: 0, count: 96_001 * 2), timing: timing))
            f.send(0..<4_800, tone: 800)
            f.manager.stopRecording()
            let saved = try await f.decoded()
            XCTAssertGreaterThan(saved.tone(800), 0.4)
            XCTAssertNotNil(f.manager.recordingCaptureWarning)
        }
    }

    func testNegativeMicrophoneOffsetUsesTheLogicalStopBoundary() async throws {
        for format in Self.formats {
            let f = try Fixture(format, mic: true, advanceMs: -100)
            defer { f.removeFiles() }
            f.start(preRoll: 60_000)
            f.send(0..<30_000)
            f.send(0..<20_400, mic: true)
            f.send(25_200..<30_000, tone: 2_400, mic: true) // Maps entirely after Stop.
            f.clock.set(30_000)
            f.manager.stopRecording()
            try await f.expectWaiting()
            f.send(20_400..<25_200, tone: 800, mic: true)
            let saved = try await f.decoded()
            XCTAssertGreaterThan(saved.tone(800, channel: 1), 0.4)
            XCTAssertLessThan(saved.tone(2_400, channel: 1), 0.045)
            XCTAssertEqual(saved.inputFrames, 48_000 + 4_800 + 4_800, accuracy: 3)
        }
    }

    func testStreamingWriterRetriesHolesAndRejectsLateConflictingSilence() async throws {
        for format in Self.formats {
            for conflict in [false, true] {
                let f = try Fixture(format)
                defer { f.removeFiles() }
                f.start()
                f.send(0..<24_000)
                f.send(31_200..<115_200)
                f.clock.set(115_200)
                // The hole is already outside the one-second editable window.
                f.manager.updateRecordingWriterForTesting()
                f.send(24_000..<31_200, tone: 800)
                f.manager.updateRecordingWriterForTesting()
                // An identical retry is harmless after an encoder decision too.
                f.send(24_000..<26_400, tone: 800)
                if conflict { f.send(48_000..<50_400, tone: 2_400) }
                f.manager.stopRecording()
                if conflict {
                    _ = try await f.decoded()
                    XCTAssertNotNil(f.manager.recordingCaptureWarning)
                } else {
                    let saved = try await f.decoded()
                    XCTAssertGreaterThan(saved.tone(800), 0.4)
                    XCTAssertEqual(saved.inputFrames, 4_800 + 4_800 + 7_200 + 4_800, accuracy: 3)
                }
            }
        }
    }

    private enum Delivery { case inOrder, afterStop, tailFirst }
    private enum PauseDelivery { case whilePaused, afterStop, afterResume }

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
        private let suite = "RipcordSilenceTests." + UUID().uuidString
        private let mic: Bool

        init(_ format: AudioOutputFormat, mic: Bool = false, advanceMs: Double = 0, timeout: Double = 3) throws {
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
            manager = RecordingManager(defaults: defaults, startCaptureServices: false,
                                       stopCoverageTimeout: timeout, captureFrameNow: { clock.now() })
            manager.state = .buffering
            manager.outputFormat = format
            manager.audioQuality = .high
            manager.channelSplit = true
            manager.silenceAutoPauseEnabled = true
            manager.silenceThreshold = 0.01
            manager.silenceTimeoutSeconds = 0.1
            if mic {
                manager.micStatus = .active
                let uid = "silence-regression-fixture"
                manager.deviceEnumerator.inputDevices = [AudioInputDevice(id: 0, uid: uid, name: "Fixture",
                                                                         inputChannelCount: 2, transportType: nil)]
                manager.selectedMicUID = uid
                manager.updateMicLatencyManualOffsetMs(advanceMs, forUID: uid)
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

        func send(_ range: Range<Int>, tone: Double = 0, amplitude: Double = 0.7,
                  mic: Bool = false, reliable: Bool = true) {
            for first in stride(from: range.lowerBound, to: range.upperBound, by: 512) {
                let end = min(first + 512, range.upperBound)
                var samples = [Float]()
                samples.reserveCapacity((end - first) * 2)
                for frame in first..<end {
                    let value = Float(amplitude * sin(2 * .pi * tone * Double(frame) / 48_000))
                    samples.append(value)
                    samples.append(value)
                }
                let timing = AudioSampleTiming(hostTime: AudioSampleTiming.hostTime(atFrame: at(first)),
                                               sampleTime: Double(at(first)), sampleRate: 48_000,
                                               channelsPerFrame: 2, hostTimeIsReliable: reliable)
                manager.deliverRecordingInputForTesting(AudioSampleChunk(samples: samples, timing: timing), microphone: mic)
            }
        }

        func expectWaiting() async throws {
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertTrue(manager.isFinalizingRecording, "Stop completed with selected input still outstanding")
        }

        private func finish() async throws {
            let deadline = ContinuousClock.now + .seconds(6)
            while manager.isFinalizingRecording && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertFalse(manager.isFinalizingRecording)
        }

        func decoded() async throws -> Decoded {
            try await finish()
            XCTAssertEqual(manager.state, .buffering)
            let info = try XCTUnwrap(manager.recentRecordings.first)
            let file = try AVAudioFile(forReading: info.url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                       frameCapacity: AVAudioFrameCount(file.length + 4096)))
            try file.read(into: buffer)
            let channels = try XCTUnwrap(buffer.floatChannelData)
            let pcm = (0..<2).map { Array(UnsafeBufferPointer(start: channels[$0], count: Int(buffer.frameLength))) }
            return Decoded(inputFrames: info.duration * 48_000, rate: file.processingFormat.sampleRate, pcm: pcm)
        }

        func assertFailed(containing reason: String) async throws {
            try await finish()
            guard case .error(let message) = manager.state else { return XCTFail("Unexpected success: \(manager.state)") }
            XCTAssertTrue(message.contains(reason), message)
            XCTAssertTrue(manager.recentRecordings.isEmpty)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.map(\.pathExtension), ["incomplete"])
        }

        func removeFiles() {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suite)
        }
    }

    private struct Decoded {
        let inputFrames: Double
        let rate: Double
        let pcm: [[Float]]

        // Largest tone amplitude in a 10 ms piece of the decoded output.
        func tone(_ frequency: Double, channel: Int = 0) -> Double {
            let count = Int(rate / 100)
            let angular = 2 * Double.pi * frequency / rate
            let cosine = (0..<count).map { cos(angular * Double($0)) }
            let sine = (0..<count).map { sin(angular * Double($0)) }
            let samples = pcm[channel]
            var peak = 0.0
            for start in stride(from: 0, through: samples.count - count, by: count) {
                var x = 0.0
                var y = 0.0
                for i in 0..<count {
                    x += Double(samples[start + i]) * cosine[i]
                    y += Double(samples[start + i]) * sine[i]
                }
                peak = max(peak, 2 * hypot(x, y) / Double(count))
            }
            return peak
        }

        func assertMatches(_ other: Decoded) {
            XCTAssertEqual(inputFrames, other.inputFrames)
            XCTAssertEqual(rate, other.rate)
            for (a, b) in zip(pcm, other.pcm) {
                XCTAssertEqual(a.count, b.count)
                let error = zip(a, b).reduce(Float.zero) { max($0, abs($1.0 - $1.1)) }
                XCTAssertLessThan(error, 0.002)
            }
        }
    }
}
#endif
