import CoreAudio
import AudioToolbox
import os.log

private let logger = Logger(subsystem: "com.vibe.ripcord", category: "SysCapture")

final class SystemAudioCapture: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.vibe.ripcord.systemaudio")
    deinit { stop() }

    var onSamples: ((UnsafeBufferPointer<Float>, AudioSampleTiming) -> Void)?

    /// Called before and after route-change restart so the owner can cycle
    /// other audio inputs (e.g. mic AUHAL) and avoid IOState escalation.
    var onWillRestart: (() -> Void)?
    var onDidRestart: (() async -> Void)?
    /// Called immediately when a route change is detected, before debouncing.
    var onRouteChangeDetected: (() -> Void)?

    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var tapFormat: AudioStreamBasicDescription?

    private var resampler: Resampler?

    // Serializes teardown so stop() and restartAfterRouteChange() can't
    // double-destroy the same CoreAudio objects.
    private let resourceLock = NSLock()

    // Route-change handling
    private var routeChangeListener: AudioObjectPropertyListenerBlock?
    private var restartWorkItem: DispatchWorkItem?
    private var restartTask: Task<Void, Never>?

    // Pre-allocated buffers for handleIOBlock (accessed only on serial queue).
    // stereoBuffer: stereo-interleaved at tap rate (after channel projection)
    private var stereoBuffer = [Float](repeating: 0, count: 16384)

    func start() async throws {
        lastOutputEndHostTime = nil
        clockCorrection = ClockDriftCorrector()
        // Get our own PID and translate to AudioObjectID so we can exclude ourselves
        let myPID = ProcessInfo.processInfo.processIdentifier
        let myObjectID = try translatePIDToProcessObject(myPID)

        // Capture system audio as stereo. Recording split mode downmixes later;
        // mixed mode preserves incoming L/R.
        let tapDescription = CATapDescription(stereoGlobalTapButExcludeProcesses: [myObjectID])
        tapDescription.name = "Ripcord System Audio Tap"
        tapDescription.uuid = UUID()
        tapDescription.muteBehavior = .unmuted
        tapDescription.isPrivate = true

        var newTapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(tapDescription, &newTapID)
        guard err == noErr else {
            throw CaptureError.tapCreationFailed(err)
        }
        self.tapID = newTapID

        // Read the tap's audio format
        self.tapFormat = try readTapFormat(tapID: newTapID)

        // Read the tap's UID
        let tapUID = try readTapUID(tapID: newTapID)

        // Create an aggregate device that includes the tap
        let aggregateUID = UUID().uuidString
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Ripcord-Tap",
            kAudioAggregateDeviceUIDKey: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapUIDKey: tapUID
                ]
            ] as [[String: Any]],
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
        ]

        var newDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(description as CFDictionary, &newDeviceID)
        guard err == noErr else {
            throw CaptureError.aggregateDeviceFailed(err)
        }
        self.aggregateDeviceID = newDeviceID

        // Wait for aggregate device to become ready (poll up to 1 second)
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(50))
            if let format = readDeviceInputFormat(deviceID: newDeviceID), format.mSampleRate > 0 {
                break
            }
        }

        // Read the actual input format from the aggregate device (may differ from tap format)
        if let deviceFormat = readDeviceInputFormat(deviceID: newDeviceID) {
            self.tapFormat = deviceFormat
        }

        // Set up resampler if the tap sample rate differs from our target
        if let tapFormat = self.tapFormat, tapFormat.mSampleRate != AudioConstants.sampleRate {
            resampler = try Resampler(sourceRate: tapFormat.mSampleRate)
        }

        // Capture the onSamples callback to avoid concurrent access
        let samplesCallback = self.onSamples

        // Create the I/O proc to receive audio data
        var newProcID: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&newProcID, newDeviceID, queue) {
            [weak self] _, inInputData, inInputTime, _, _ in
            guard let self else { return }
            self.handleIOBlock(inputData: inInputData, inputTime: inInputTime.pointee, callback: samplesCallback)
        }
        guard err == noErr else {
            throw CaptureError.ioProcFailed(err)
        }
        self.ioProcID = newProcID

        // Start the device
        err = AudioDeviceStart(newDeviceID, newProcID)
        guard err == noErr else {
            throw CaptureError.deviceStartFailed(err)
        }

        installRouteChangeListener()
    }

    func stop() {
        restartWorkItem?.cancel()
        restartWorkItem = nil
        restartTask?.cancel()
        restartTask = nil
        removeRouteChangeListener()
        tearDownResources()
    }

    /// Atomically claims and destroys all CoreAudio resources.  Safe to call
    /// from multiple threads — the lock ensures only the first caller tears
    /// down; subsequent callers find everything already nil/unknown.
    private func tearDownResources() {
        resourceLock.lock()
        defer { resourceLock.unlock() }

        if let ioProcID, aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioDeviceStop(aggregateDeviceID, ioProcID)
            _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            self.ioProcID = nil
        }

        if aggregateDeviceID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != kAudioObjectUnknown {
            _ = AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }

        resampler = nil
    }

    // MARK: - Route Change Handling

    private func installRouteChangeListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            self.handleRouteChange()
        }
        routeChangeListener = block

        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block
        )
    }

    private func removeRouteChangeListener() {
        guard let block = routeChangeListener else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, block
        )
        routeChangeListener = nil
    }

    private func handleRouteChange() {
        logger.error("Output device changed, scheduling recycle")
        onRouteChangeDetected?()

        // Do NO CoreAudio calls on main — they can block for 1-2 seconds
        // (AUHAL SelectDevice) and deadlock the main thread.
        // Debounced full teardown + restart off main.
        restartWorkItem?.cancel()
        restartTask?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.restartTask = Task { await self.restartAfterRouteChange() }
        }
        restartWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: work)
    }

    private func restartAfterRouteChange() async {
        // Full teardown runs on the cooperative thread pool, not main.
        guard !Task.isCancelled else { return }

        // Stop other input sessions (mic AUHAL) BEFORE our teardown so that
        // IOState goes through [0, 0] instead of [1, 0] → [2, 0].
        // The [2, 0] escalation blocks VoiceProcessingIO in meeting apps.
        onWillRestart?()
        tearDownResources()

        // Check cancellation before expensive recreation
        guard !Task.isCancelled else { return }

        removeRouteChangeListener()

        do {
            try await start()
            logger.error("System capture restarted after route change")
        } catch {
            logger.error("System capture restart failed: \(error.localizedDescription)")
        }

        // Restart other input sessions after our restart completes
        await onDidRestart?()
    }

    // MARK: - I/O Block Handler

    private var ioBlockCount = 0
    private var lastOutputEndHostTime: UInt64?
    private var clockCorrection = ClockDriftCorrector()

    private func handleIOBlock(inputData: UnsafePointer<AudioBufferList>, inputTime: AudioTimeStamp,
                               callback: ((UnsafeBufferPointer<Float>, AudioSampleTiming) -> Void)?) {
        let bufferList = inputData.pointee
        let buf = bufferList.mBuffers

        guard let data = buf.mData, buf.mDataByteSize > 0 else { return }

        let floatCount = Int(buf.mDataByteSize) / MemoryLayout<Float>.size
        guard floatCount > 0 else { return }

        let floatPtr = data.assumingMemoryBound(to: Float.self)
        let channelCount = max(1, Int(buf.mNumberChannels))
        let frameCount = floatCount / channelCount
        guard frameCount > 0 else { return }

        // Project tap audio onto stereo-interleaved: mono → duplicated L=R;
        // stereo → pass-through; >2 channels → take first two (front L/R of
        // typical surround layouts). We don't trust CoreAudio's downmix policy
        // for the same reasons MicrophoneCapture handles channels itself.
        let stereoSize = frameCount * 2
        if stereoBuffer.count < stereoSize {
            stereoBuffer = [Float](repeating: 0, count: stereoSize)
        }
        if channelCount == 1 {
            for f in 0..<frameCount {
                let s = floatPtr[f]
                stereoBuffer[f * 2]     = s
                stereoBuffer[f * 2 + 1] = s
            }
        } else {
            for f in 0..<frameCount {
                let base = f * channelCount
                stereoBuffer[f * 2]     = floatPtr[base]
                stereoBuffer[f * 2 + 1] = floatPtr[base + 1]
            }
        }
        ioBlockCount += 1
        if ioBlockCount == 1 || ioBlockCount % 500 == 0 {
            var peak: Float = 0
            for i in 0..<stereoSize {
                let a = abs(stereoBuffer[i])
                if a > peak { peak = a }
            }
            logger.error("IOBlock #\(self.ioBlockCount) frames=\(frameCount) ch=\(channelCount) peak=\(peak) converter=\(self.resampler != nil)")
        }

        stereoBuffer.withUnsafeBufferPointer { ptr in
            let stereo = UnsafeBufferPointer(start: ptr.baseAddress, count: stereoSize)
            if let resampler {
                resampler.process(stereo, inputTime: inputTime, callback: callback)
            } else {
                let timing = AudioSampleTiming.from(
                    inputTime, sampleRate: AudioConstants.sampleRate, fallbackHostTime: lastOutputEndHostTime)
                clockCorrection.process(stereo, timing: timing, callback: callback)
                lastOutputEndHostTime = timing.endHostTime(frameCount: frameCount)
            }
        }
    }

    // MARK: - Resampling

    private static func stereoFloat32InterleavedASBD(sampleRate: Double) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
    }

    final class Resampler {
        // An input callback may return an error with zero packets to indicate
        // that this input block ended while the stream itself is still open.
        private static let noMoreInput: OSStatus = 1
        private static let bytesPerFrame = UInt32(2 * MemoryLayout<Float>.size)
        private let converter: AudioConverterRef
        private var timeline: CaptureResamplerTimeline
        private let clockCorrection = ClockDriftCorrector()
        private var needsReset = false
        private var output = [Float](repeating: 0, count: 16384)

        init(sourceRate: Double) throws {
            var inputFormat = SystemAudioCapture.stereoFloat32InterleavedASBD(sampleRate: sourceRate)
            var outputFormat = SystemAudioCapture.stereoFloat32InterleavedASBD(sampleRate: AudioConstants.sampleRate)
            var converter: AudioConverterRef?
            let status = AudioConverterNew(&inputFormat, &outputFormat, &converter)
            guard status == noErr, let converter else { throw CaptureError.resamplerFailed(status) }
            self.converter = converter
            // The default normal priming reads ahead to align the first output
            // sample with the first input sample.
            timeline = CaptureResamplerTimeline(sourceRate: sourceRate)
        }

        deinit { AudioConverterDispose(converter) }

        func process(
            _ input: UnsafeBufferPointer<Float>,
            inputTime: AudioTimeStamp,
            callback: ((UnsafeBufferPointer<Float>, AudioSampleTiming) -> Void)?
        ) {
            let frameCount = input.count / 2
            guard frameCount > 0 else { return }
            if timeline.beginInput(inputTime, frameCount: frameCount) || needsReset {
                let status = AudioConverterReset(converter)
                guard status == noErr else {
                    conversionFailed(status)
                    return
                }
                needsReset = false
            }

            // Include any buffered output from earlier callbacks. Request one
            // extra packet so the converter pulls the entire input block.
            let capacity = max(1, timeline.pendingOutputFrameCount + 1)
            if output.count < capacity * 2 {
                output = [Float](repeating: 0, count: capacity * 2)
            }
            var emittedFrames = UInt32(capacity)
            var inputBuffer = AudioBuffer(
                mNumberChannels: 2,
                mDataByteSize: UInt32(frameCount) * Self.bytesPerFrame,
                mData: UnsafeMutableRawPointer(mutating: input.baseAddress)
            )

            let status = output.withUnsafeMutableBytes { outputPtr in
                var outputBufList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(
                        mNumberChannels: 2,
                        mDataByteSize: UInt32(capacity) * Self.bytesPerFrame,
                        mData: outputPtr.baseAddress
                    )
                )

                return AudioConverterFillComplexBuffer(
                    converter,
                    { _, packets, data, _, context in
                        let source = context?.assumingMemoryBound(to: AudioBuffer.self)
                        guard let source, source.pointee.mDataByteSize > 0 else {
                            packets.pointee = 0
                            return Resampler.noMoreInput
                        }
                        data.pointee.mBuffers = source.pointee
                        packets.pointee = source.pointee.mDataByteSize / Resampler.bytesPerFrame
                        source.pointee.mDataByteSize = 0
                        return noErr
                    },
                    &inputBuffer,
                    &emittedFrames,
                    &outputBufList,
                    nil
                )
            }

            guard (status == noErr || status == Self.noMoreInput), inputBuffer.mDataByteSize == 0 else {
                conversionFailed(status)
                return
            }
            guard emittedFrames > 0 else { return }
            let timing = timeline.emit(frameCount: Int(emittedFrames))
            output.withUnsafeBufferPointer { ptr in
                clockCorrection.process(UnsafeBufferPointer(start: ptr.baseAddress, count: Int(emittedFrames) * 2), timing: timing, callback: callback)
            }
        }

        private func conversionFailed(_ status: OSStatus) {
            logger.error("System audio resampler failed to consume an input block (status \(status))")
            needsReset = true
            timeline.discardSegment()
        }
    }

    // MARK: - Core Audio Helpers

    private func translatePIDToProcessObject(_ pid: pid_t) throws -> AudioObjectID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var processObject: AudioObjectID = 0
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var mutablePID = pid

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            UInt32(MemoryLayout<pid_t>.size),
            &mutablePID,
            &size,
            &processObject
        )

        guard status == noErr, processObject != kAudioObjectUnknown else {
            throw CaptureError.pidTranslationFailed(pid)
        }
        return processObject
    }

    private func readTapFormat(tapID: AudioObjectID) throws -> AudioStreamBasicDescription {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.stride)

        let status = AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format)
        guard status == noErr else {
            throw CaptureError.formatReadFailed(status)
        }
        return format
    }

    private func readTapUID(tapID: AudioObjectID) throws -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)

        let status = withUnsafeMutablePointer(to: &uid) { ptr in
            AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr else {
            throw CaptureError.uidReadFailed(status)
        }
        return uid as String
    }

    private func readDeviceInputFormat(deviceID: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamFormat,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.stride)

        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &format)
        guard status == noErr else { return nil }
        return format
    }

    // MARK: - Errors

    enum CaptureError: Error, LocalizedError {
        case tapCreationFailed(OSStatus)
        case aggregateDeviceFailed(OSStatus)
        case ioProcFailed(OSStatus)
        case deviceStartFailed(OSStatus)
        case pidTranslationFailed(pid_t)
        case formatReadFailed(OSStatus)
        case uidReadFailed(OSStatus)
        case resamplerFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .tapCreationFailed(let s): return "Failed to create audio tap (error \(s)). Grant System Audio Recording permission in System Settings > Privacy & Security."
            case .aggregateDeviceFailed(let s): return "Failed to create aggregate device (error \(s))"
            case .ioProcFailed(let s): return "Failed to create I/O proc (error \(s))"
            case .deviceStartFailed(let s): return "Failed to start audio device (error \(s))"
            case .pidTranslationFailed(let pid): return "Failed to translate PID \(pid) to audio object"
            case .formatReadFailed(let s): return "Failed to read tap format (error \(s))"
            case .uidReadFailed(let s): return "Failed to read tap UID (error \(s))"
            case .resamplerFailed(let s): return "Failed to create audio resampler (error \(s))"
            }
        }
    }
}
