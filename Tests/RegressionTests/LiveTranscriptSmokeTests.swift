import CoreAudio
import Darwin
import AVFoundation
import FluidAudio
import Foundation
import XCTest
@testable import Ripcord

final class LiveTranscriptSmokeTests: XCTestCase {
    @MainActor
    func testOptInLiveTranscriptIntegrationSmoke() async throws {
        guard ProcessInfo.processInfo.environment["RIPCORD_RUN_ASR_SMOKE"] == "1" else {
            throw XCTSkip("Set RIPCORD_RUN_ASR_SMOKE=1 to run the live ASR integration smoke test.")
        }
        guard let fixturePath = ProcessInfo.processInfo.environment["RIPCORD_ASR_SMOKE_FIXTURE"],
              !fixturePath.isEmpty else {
            throw XCTSkip("Set RIPCORD_ASR_SMOKE_FIXTURE to a local audio recording.")
        }

        let fixtureURL = URL(fileURLWithPath: fixturePath)
        let input = try AVAudioFile(forReading: fixtureURL)
        let sourceRate = input.processingFormat.sampleRate
        let prefixSeconds = 28.0
        let frameCount = min(Int64(sourceRate * prefixSeconds), input.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(
                pcmFormat: input.processingFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
              ) else {
            XCTFail("The fixture has no readable audio frames.")
            return
        }
        try input.read(into: buffer, frameCount: AVAudioFrameCount(frameCount))
        let captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioConstants.sampleRate,
            channels: 1,
            interleaved: false
        )!
        let audio = try AudioConverter(targetFormat: captureFormat).resampleBuffer(buffer)
        XCTAssertGreaterThan(audio.count, AudioConstants.sampleRateInt * 10, "Fixture prefix must contain at least 10 seconds of audio.")

        let socketPath = "/tmp/ripcord-asr-smoke-\(UUID().uuidString).sock"
        let socket = TranscriptSocketServer(path: socketPath, replayCapacity: 10_000)
        try socket.start()
        defer { socket.stop() }

        let stream = LiveTranscriptStream(socketServer: socket)
        let baseFrame = AudioSampleTiming.from(nil, sampleRate: AudioConstants.sampleRate).hostFramePosition
        let initialConfig = try LiveTranscriptStream.configuration(
            chunkSeconds: 3, rightContextSeconds: 1,
            minContextForConfirmation: 0, confirmationThreshold: 0
        )
        try await stream.configure(initialConfig)

        let collector = LiveTranscriptEventCollector()
        let collectTask = Task {
            for await event in stream.wordStream { collector.append(event) }
        }

        let chunkFrames = AudioConstants.sampleRateInt / 2
        let gapStartFrame = AudioConstants.sampleRateInt * 16
        let gapFrames = AudioConstants.sampleRateInt * 3
        var micGapInserted = false
        var reconfigured = false
        var sampleOffset = 0

        while sampleOffset < audio.count {
            let end = min(audio.count, sampleOffset + chunkFrames)
            let samples = Array(audio[sampleOffset..<end])
            let startFrame = baseFrame + Int64(sampleOffset)
            let timing = AudioSampleTiming(
                hostTime: hostTime(forFrame: startFrame),
                sampleTime: Double(startFrame),
                sampleRate: AudioConstants.sampleRate,
                channelsPerFrame: 1
            )
            let chunk = AudioSampleChunk(samples: samples, timing: timing)
            stream.feedSystemAudio(chunk, before: nil)

            let micOffset = sampleOffset >= gapStartFrame && !micGapInserted
                ? sampleOffset + gapFrames
                : sampleOffset + (micGapInserted ? gapFrames : 0)
            if sampleOffset >= gapStartFrame { micGapInserted = true }
            let micTiming = AudioSampleTiming(
                hostTime: hostTime(forFrame: baseFrame + Int64(micOffset)),
                sampleTime: Double(baseFrame + Int64(micOffset)),
                sampleRate: AudioConstants.sampleRate,
                channelsPerFrame: 1
            )
            let micChunk = AudioSampleChunk(samples: samples, timing: micTiming)
            stream.feedMicAudio(micChunk, before: nil)

            sampleOffset = end
            if !reconfigured && sampleOffset >= AudioConstants.sampleRateInt * 9 {
                let updatedConfig = try LiveTranscriptStream.configuration(
                    chunkSeconds: 4, rightContextSeconds: 0.5,
                    minContextForConfirmation: 0, confirmationThreshold: 0.1
                )
                try await stream.configure(updatedConfig)
                reconfigured = true
            }
            try await Task.sleep(for: .milliseconds(450))
        }

        XCTAssertTrue(reconfigured, "Settings were reconfigured while audio was being fed.")
        XCTAssertTrue(micGapInserted, "The microphone feed resumed after the planned gap.")
        try await Task.sleep(for: .seconds(1))
        let wordsBeforeStop = collector.stableWords

        let stopped = StopCompletion()
        Task {
            await stream.stop()
            stopped.finish()
        }
        let deadline = ContinuousClock.now + .seconds(90)
        while !stopped.isFinished && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(stopped.isFinished, "Live transcript stop must complete within 90 seconds.")
        guard stopped.isFinished else { return }
        await collectTask.value

        let stableWords = collector.stableWords
        let stableAfterStop = stableWords.filter { word in
            !wordsBeforeStop.contains(where: { sameWord($0, word) })
        }
        for source in ["sys", "mic"] {
            XCTAssertTrue(
                stableAfterStop.contains(where: { $0.source == source }),
                "Stopping must publish terminal stable words from pending \(source) audio."
            )
        }
        XCTAssertTrue(collector.sourceErrors.isEmpty, "Audio sources must not report errors: \(collector.sourceErrors)")

        let sourceTags = Set(stableWords.map(\.source))
        XCTAssertTrue(sourceTags.contains("sys"), "System audio must publish stable words.")
        XCTAssertTrue(sourceTags.contains("mic"), "Microphone audio must publish stable words.")

        let keys = stableWords.map(StableWordKey.init)
        XCTAssertEqual(Set(keys).count, keys.count, "Stable words must not be duplicated across settings reconfiguration.")

        let micBeforeGap = stableWords.filter { $0.source == "mic" && $0.start < 16.0 }
        let micAfterGap = stableWords.filter { $0.source == "mic" && $0.start >= 19.0 }
        XCTAssertFalse(micBeforeGap.isEmpty, "Microphone words must appear before the feed gap.")
        XCTAssertFalse(micAfterGap.isEmpty, "Microphone words must appear after the feed resumes.")
        if let lastBeforeGap = micBeforeGap.map(\.end).max(),
           let firstAfterGap = micAfterGap.map(\.start).min() {
            XCTAssertGreaterThanOrEqual(
                firstAfterGap - lastBeforeGap,
                2.5,
                "Microphone timestamps must retain the three-second capture gap."
            )
        }

        let jsonLines = try readSocketReplay(path: socketPath)
        XCTAssertFalse(jsonLines.isEmpty, "The transcript socket must replay published JSON lines.")
        let parsed = try jsonLines.map { line in
            try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                "Each socket line must contain a JSON object."
            )
        }
        let socketWords = parsed.filter { $0["word"] is String }
        let socketSources = Set(socketWords.compactMap { $0["src"] as? String })
        XCTAssertTrue(socketSources.contains("sys"))
        XCTAssertTrue(socketSources.contains("mic"))

        for word in stableWords {
            XCTAssertTrue(socketWords.contains { row in
                row["src"] as? String == word.source
                    && row["word"] as? String == word.word
                    && abs((row["t"] as? Double ?? -.infinity) - word.start) < 0.011
                    && row["hyp"] as? Bool != true
            }, "Socket replay must retain stable word \(word.word) from \(word.source).")
        }
    }

    private func hostTime(forFrame frame: Int64) -> UInt64 {
        let nanos = UInt64(max(0, Double(frame) * 1_000_000_000 / AudioConstants.sampleRate))
        return AudioConvertNanosToHostTime(nanos)
    }

    private func sameWord(_ lhs: TranscriptWord, _ rhs: TranscriptWord) -> Bool {
        lhs.source == rhs.source && lhs.word == rhs.word
            && abs(lhs.start - rhs.start) < 0.000_001
            && abs(lhs.end - rhs.end) < 0.000_001
    }

    private func readSocketReplay(path: String) throws -> [String] {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw NSError(domain: "LiveTranscriptSmokeTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Socket path is too long."])
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: bytes.count) { destination in
                for index in bytes.indices { destination[index] = bytes[index] }
            }
        }
        let connectResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var bytesRead = [UInt8](repeating: 0, count: 16_384)
        var data = Data()
        while true {
            let count = read(fd, &bytesRead, bytesRead.count)
            guard count > 0 else { break }
            data.append(contentsOf: bytesRead.prefix(count))
        }
        return String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
    }
}

private struct StableWordKey: Hashable {
    let source: String
    let word: String
    let start: Int
    let end: Int

    init(_ word: TranscriptWord) {
        source = word.source
        self.word = word.word
        start = Int((word.start * 100).rounded())
        end = Int((word.end * 100).rounded())
    }
}

private final class LiveTranscriptEventCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [LiveTranscriptEvent] = []

    func append(_ event: LiveTranscriptEvent) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    var stableWords: [TranscriptWord] {
        lock.lock()
        defer { lock.unlock() }
        return events.compactMap { event in
            guard case .word(let word) = event, !word.isHypothesis else { return nil }
            return word
        }
    }

    var sourceErrors: [String] {
        lock.lock()
        defer { lock.unlock() }
        return events.compactMap { event in
            guard case .sourceError(let source, let message) = event, let message else { return nil }
            return "\(source): \(message)"
        }
    }
}

private final class StopCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false

    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    var isFinished: Bool {
        lock.lock()
        defer { lock.unlock() }
        return finished
    }
}
