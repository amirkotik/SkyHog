import AVFoundation
import Accelerate
import AudioToolbox
import CoreAudio
import Foundation

/// Pure, testable adaptive-noise-floor RMS Voice Activity & Silence Trimmer for 16 kHz mono audio.
/// Tuned to catch quiet voices and half-whispers while still rejecting steady ambient room noise.
enum AudioSilenceTrimmer {
    struct Result: Sendable {
        let samples: [Float]
        let hasSpeech: Bool
        let speechDurationSeconds: Double
        let peakRMS: Float
    }

    static func trimAndValidate(
        samples: [Float],
        sampleRate: Double = 16_000,
        frameMs: Int = 20,
        energyThreshold: Float = 0.0028,
        hangoverFrames: Int = 14,
        minSpeechSeconds: Double = 0.14
    ) -> Result {
        guard !samples.isEmpty else {
            return Result(samples: [], hasSpeech: false, speechDurationSeconds: 0, peakRMS: 0)
        }

        let frameSize = max(1, Int(sampleRate * Double(frameMs) / 1000.0))
        let totalFrames = (samples.count + frameSize - 1) / frameSize

        var frameRMS = [Float](repeating: 0, count: totalFrames)
        var peakRMS: Float = 0

        for f in 0..<totalFrames {
            let start = f * frameSize
            let end = min(start + frameSize, samples.count)
            let count = end - start
            guard count > 0 else { continue }
            var meanSquare: Float = 0
            samples.withUnsafeBufferPointer { ptr in
                vDSP_measqv(ptr.baseAddress! + start, 1, &meanSquare, vDSP_Length(count))
            }
            let rms = sqrt(meanSquare)
            frameRMS[f] = rms
            if rms > peakRMS { peakRMS = rms }
        }

        // Estimate ambient room noise floor from the quietest 20% of frames.
        let sortedRMS = frameRMS.sorted()
        let noiseFloor = sortedRMS[min(sortedRMS.count - 1, max(0, sortedRMS.count / 5))]
        let adaptiveThreshold = max(energyThreshold, min(0.015, max(noiseFloor * 2.3, peakRMS * 0.12)))

        var firstSpeechFrame: Int?
        var lastSpeechFrame: Int?
        var speechFrames = 0

        for (idx, rms) in frameRMS.enumerated() where rms >= adaptiveThreshold {
            speechFrames += 1
            if firstSpeechFrame == nil { firstSpeechFrame = idx }
            lastSpeechFrame = idx
        }

        let speechDuration = Double(speechFrames * frameMs) / 1000.0
        guard let first = firstSpeechFrame,
              let last = lastSpeechFrame,
              peakRMS >= energyThreshold,
              speechDuration >= minSpeechSeconds else {
            return Result(samples: [], hasSpeech: false, speechDurationSeconds: speechDuration, peakRMS: peakRMS)
        }

        let trimStartFrame = max(0, first - hangoverFrames)
        let trimEndFrame = min(totalFrames - 1, last + hangoverFrames)
        let startSample = trimStartFrame * frameSize
        let endSample = min(samples.count, (trimEndFrame + 1) * frameSize)

        return Result(
            samples: Array(samples[startSample..<endSample]),
            hasSpeech: true,
            speechDurationSeconds: speechDuration,
            peakRMS: peakRMS
        )
    }
}

/// Removes DC offset and applies soft-knee Automatic Gain Control (up to +25 dB)
/// so quiet voices & Bluetooth HFP microphones sound crisp and full-volume to WhisperKit.
enum AudioNormalizer {
    static func normalizeForASR(_ samples: [Float], targetPeak: Float = 0.72, maxGain: Float = 18.0) -> [Float] {
        guard !samples.isEmpty else { return samples }

        // 1. Remove DC offset (common on Bluetooth HFP mics)
        var mean: Float = 0
        vDSP_meanv(samples, 1, &mean, vDSP_Length(samples.count))

        var centered = [Float](repeating: 0, count: samples.count)
        var negMean = -mean
        vDSP_vsadd(samples, 1, &negMean, &centered, 1, vDSP_Length(samples.count))

        // 2. Measure peak and RMS to calculate smooth gain
        var maxAbs: Float = 0
        vDSP_maxmgv(centered, 1, &maxAbs, vDSP_Length(centered.count))
        guard maxAbs > 0.0005 else { return centered }

        var meanSq: Float = 0
        vDSP_measqv(centered, 1, &meanSq, vDSP_Length(centered.count))
        let rms = sqrt(meanSq)

        // Aim for healthy speech RMS (~0.11) while capping peak & max gain so silence never blows up.
        let rmsGain: Float = rms > 0.0005 ? (0.11 / rms) : 1.0
        let peakGain: Float = targetPeak / maxAbs
        let gain = min(maxGain, max(1.0, min(rmsGain, peakGain * 1.45)))

        guard gain > 1.05 else { return centered }

        var output = [Float](repeating: 0, count: centered.count)
        for i in 0..<centered.count {
            let boosted = centered[i] * gain
            // Soft-knee limiter above 0.85 to preserve natural speech dynamics without hard clipping.
            if abs(boosted) > 0.85 {
                output[i] = tanh(boosted)
            } else {
                output[i] = boosted
            }
        }
        return output
    }
}

/// Pure, testable continuous Voice Activity & Utterance Segmenter for Skydive-style always-listening mode.
/// Keeps a lightweight 0.45s pre-speech ring buffer so first syllables are never clipped, rejects short clicks/keystrokes,
/// and emits complete utterances cleanly after a natural 0.85s pause without ever restarting `AVAudioEngine`.
struct ContinuousSpeechSegmenter: Sendable {
    private(set) var isSpeaking: Bool = false
    private(set) var noiseFloorRMS: Float = 0.0025

    private let sampleRate: Double
    private let preRollMaxSamples: Int
    private let minSpeechTriggerRMS: Float
    private let silenceTailSeconds: Double
    private let minUtteranceSeconds: Double
    private let maxUtteranceSamples: Int

    private var preRollBuffer: [Float] = []
    private var utteranceBuffer: [Float] = []
    private var consecutiveSpeechChunks: Int = 0
    private var speechSamplesCount: Int = 0
    private var silenceDurationSeconds: Double = 0

    init(
        sampleRate: Double = 16_000,
        preRollSeconds: Double = 0.45,
        minSpeechTriggerRMS: Float = 0.0085,
        silenceTailSeconds: Double = 0.85,
        minUtteranceSeconds: Double = 0.24,
        maxUtteranceSeconds: Double = 30.0
    ) {
        self.sampleRate = sampleRate
        self.preRollMaxSamples = Int(sampleRate * preRollSeconds)
        self.minSpeechTriggerRMS = minSpeechTriggerRMS
        self.silenceTailSeconds = silenceTailSeconds
        self.minUtteranceSeconds = minUtteranceSeconds
        self.maxUtteranceSamples = Int(sampleRate * maxUtteranceSeconds)
        self.preRollBuffer.reserveCapacity(self.preRollMaxSamples + 1024)
    }

    mutating func reset() {
        isSpeaking = false
        preRollBuffer.removeAll(keepingCapacity: true)
        utteranceBuffer.removeAll(keepingCapacity: true)
        consecutiveSpeechChunks = 0
        speechSamplesCount = 0
        silenceDurationSeconds = 0
    }

    /// Feeds a 16 kHz mono audio chunk and returns a finished utterance if the speaker just paused (or hit max length).
    mutating func processChunk(_ chunk: [Float], chunkRMS: Float) -> (utterance: [Float]?, speakingChanged: Bool) {
        guard !chunk.isEmpty else { return (nil, false) }
        let chunkDuration = Double(chunk.count) / sampleRate
        let wasSpeaking = isSpeaking

        // Track ambient noise floor smoothly when idle
        if !isSpeaking {
            if chunkRMS < noiseFloorRMS * 2.0 {
                noiseFloorRMS = noiseFloorRMS * 0.92 + chunkRMS * 0.08
            } else {
                noiseFloorRMS = noiseFloorRMS * 0.995 + chunkRMS * 0.005
            }
            noiseFloorRMS = min(0.025, max(0.0012, noiseFloorRMS))
        }

        let startThreshold = max(minSpeechTriggerRMS, noiseFloorRMS * 2.6)
        let continueThreshold = max(minSpeechTriggerRMS * 0.65, noiseFloorRMS * 1.9)

        if !isSpeaking {
            appendPreRoll(chunk)
            if chunkRMS >= startThreshold {
                consecutiveSpeechChunks += 1
                // Require ~2 chunks or >=45ms of voice energy so brief mouse clicks / single keystrokes are ignored
                if consecutiveSpeechChunks >= 2 || chunkDuration >= 0.06 {
                    isSpeaking = true
                    utteranceBuffer = preRollBuffer
                    speechSamplesCount = chunk.count
                    silenceDurationSeconds = 0
                    preRollBuffer.removeAll(keepingCapacity: true)
                }
            } else {
                consecutiveSpeechChunks = 0
            }
            return (nil, isSpeaking != wasSpeaking)
        }

        // Currently capturing an utterance
        utteranceBuffer.append(contentsOf: chunk)
        if chunkRMS >= continueThreshold {
            speechSamplesCount += chunk.count
            silenceDurationSeconds = 0
        } else {
            silenceDurationSeconds += chunkDuration
        }

        let hitSilenceTail = silenceDurationSeconds >= silenceTailSeconds
        let hitMaxLength = utteranceBuffer.count >= maxUtteranceSamples

        if hitSilenceTail || hitMaxLength {
            let emitted = finalizeUtterance()
            return (emitted, isSpeaking != wasSpeaking)
        }

        return (nil, isSpeaking != wasSpeaking)
    }

    /// Manually flushes the current in-progress utterance (e.g., when user clicks the waveform pill to send immediately).
    mutating func flushIfSpeaking() -> [Float]? {
        guard isSpeaking else { return nil }
        return finalizeUtterance()
    }

    private mutating func finalizeUtterance() -> [Float]? {
        let speechSec = Double(speechSamplesCount) / sampleRate
        let captured = utteranceBuffer
        utteranceBuffer.removeAll(keepingCapacity: true)
        preRollBuffer.removeAll(keepingCapacity: true)
        isSpeaking = false
        consecutiveSpeechChunks = 0
        speechSamplesCount = 0
        silenceDurationSeconds = 0
        guard speechSec >= minUtteranceSeconds else {
            return nil
        }
        return captured
    }

    private mutating func appendPreRoll(_ chunk: [Float]) {
        preRollBuffer.append(contentsOf: chunk)
        if preRollBuffer.count > preRollMaxSamples {
            preRollBuffer.removeFirst(preRollBuffer.count - preRollMaxSamples)
        }
    }
}

/// CoreAudio helper that prevents macOS from dropping Bluetooth headphones (AirPods, Nothing Headphones, etc.)
/// from Hi-Fi A2DP stereo into low-quality 8/16 kHz HFP/SCO headset mode by routing capture to the Built-in Mac mic.
enum CoreAudioInputRouter {
    static func preferredInputDeviceID(avoidBluetooth: Bool) -> AudioDeviceID? {
        guard avoidBluetooth else { return nil }
        guard let defaultID = defaultInputDeviceID(), isBluetoothDevice(defaultID) else {
            return nil
        }
        return builtInInputDeviceID()
    }

    private static func defaultInputDeviceID() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        return (status == noErr && deviceID != kAudioObjectUnknown) ? deviceID : nil
    }

    private static func transportType(of deviceID: AudioDeviceID) -> UInt32? {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport)
        return status == noErr ? transport : nil
    }

    private static func isBluetoothDevice(_ deviceID: AudioDeviceID) -> Bool {
        guard let transport = transportType(of: deviceID) else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    private static func hasInputChannels(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return false
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, rawPtr) == noErr else {
            return false
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        let totalChannels = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
        return totalChannels > 0
    }

    private static func builtInInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
              size > 0 else {
            return nil
        }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var devices = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &devices) == noErr else {
            return nil
        }

        for deviceID in devices {
            if transportType(of: deviceID) == kAudioDeviceTransportTypeBuiltIn && hasInputChannels(deviceID) {
                return deviceID
            }
        }
        return nil
    }
}

/// Captures 16 kHz mono Float32 PCM audio for WhisperKit while emitting live 18-band waveform bars.
/// Crucially creates `AVAudioEngine` ONLY during active recording and deallocates it immediately on stop,
/// keeping ZERO CoreAudio handles open while idle so Bluetooth A2DP headphones never degrade!
final class AudioCaptureEngine: @unchecked Sendable {
    static let targetSampleRate: Double = 16_000
    static let waveformBarCount: Int = 18

    var onWaveformLevels: (@Sendable ([Float]) -> Void)?
    var onAutoSilenceStop: (@Sendable () -> Void)?
    var onUtteranceCaptured: (@Sendable ([Float]) -> Void)?
    var onSpeechActivityChanged: (@Sendable (Bool) -> Void)?

    private var engine: AVAudioEngine?
    private let bufferLock = NSLock()
    private var samples: [Float] = []
    private var isCapturing: Bool = false
    private var continuousMode: Bool = false
    private var segmenter = ContinuousSpeechSegmenter()
    private var vadMutedUntil: CFAbsoluteTime = 0
    private var autoStopEnabled: Bool = false
    private var captureStartedAt: CFAbsoluteTime = 0
    private var sawSpeechInSession: Bool = false
    private var lastSpeechDetectedAt: CFAbsoluteTime = 0
    private var didFireAutoStop: Bool = false
    private var smoothedBars = [Float](repeating: 0.08, count: waveformBarCount)
    private var lastUIEmit: CFAbsoluteTime = 0

    var isRunningContinuous: Bool {
        bufferLock.withLock { isCapturing && continuousMode }
    }

    /// Briefly gates continuous VAD (e.g. for 280ms when SkyHog plays a subtle chime) so it never hears itself.
    func muteVADBriefly(seconds: Double = 0.28) {
        bufferLock.lock()
        vadMutedUntil = max(vadMutedUntil, CFAbsoluteTimeGetCurrent() + seconds)
        bufferLock.unlock()
    }

    /// Starts Skydive-style always-listening capture: keeps one lightweight 16 kHz audio stream open,
    /// emitting finished utterances via `onUtteranceCaptured` after natural pauses until stopped/muted.
    func startContinuousCapture(avoidBluetoothMicSwitch: Bool = false) throws {
        bufferLock.lock()
        if isCapturing && continuousMode {
            bufferLock.unlock()
            return
        }
        let existingEngine = engine
        engine = nil
        isCapturing = false
        bufferLock.unlock()
        if let existingEngine {
            tearDownEngine(existingEngine)
        }

        try startEngineInternal(
            avoidBluetoothMicSwitch: avoidBluetoothMicSwitch,
            autoStopOnSilence: false,
            continuous: true
        )
    }

    /// Immediately flushes any currently spoken utterance in continuous mode without stopping the mic.
    func flushContinuousUtterance() -> [Float]? {
        bufferLock.lock()
        guard isCapturing, continuousMode else {
            bufferLock.unlock()
            return nil
        }
        let flushed = segmenter.flushIfSpeaking()
        bufferLock.unlock()
        if flushed != nil {
            onSpeechActivityChanged?(false)
        }
        return flushed
    }

    func startCapture(avoidBluetoothMicSwitch: Bool = false, autoStopOnSilence: Bool = false) throws {
        try startEngineInternal(
            avoidBluetoothMicSwitch: avoidBluetoothMicSwitch,
            autoStopOnSilence: autoStopOnSilence,
            continuous: false
        )
    }

    private func startEngineInternal(
        avoidBluetoothMicSwitch: Bool,
        autoStopOnSilence: Bool,
        continuous: Bool
    ) throws {
        bufferLock.lock()
        if isCapturing {
            bufferLock.unlock()
            return
        }
        samples.removeAll(keepingCapacity: true)
        if !continuous {
            samples.reserveCapacity(Int(Self.targetSampleRate * 12))
        }
        segmenter.reset()
        smoothedBars = [Float](repeating: 0.08, count: Self.waveformBarCount)
        isCapturing = true
        continuousMode = continuous
        autoStopEnabled = autoStopOnSilence
        captureStartedAt = CFAbsoluteTimeGetCurrent()
        vadMutedUntil = captureStartedAt + 0.16
        sawSpeechInSession = false
        lastSpeechDetectedAt = captureStartedAt
        didFireAutoStop = false
        bufferLock.unlock()

        let newEngine = AVAudioEngine()
        let inputNode = newEngine.inputNode

        // If default mic is Bluetooth (e.g. Nothing Headphones / AirPods), route capture to Built-in Mac mic
        // BEFORE querying formats or starting the engine so Bluetooth headphones stay in Hi-Fi A2DP mode!
        if let builtInID = CoreAudioInputRouter.preferredInputDeviceID(avoidBluetooth: avoidBluetoothMicSwitch),
           let audioUnit = inputNode.audioUnit {
            var deviceID = builtInID
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status == noErr {
                SkyHogLogger.info("Audio capture routed to Built-in Mac mic (id=\(builtInID)) to preserve Bluetooth A2DP quality.")
            }
        }

        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            tearDownEngine(newEngine)
            bufferLock.lock()
            isCapturing = false
            bufferLock.unlock()
            throw NSError(domain: "SkyHog.Audio", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "Микрофон недоступен или не выбран."
            ])
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            tearDownEngine(newEngine)
            bufferLock.lock()
            isCapturing = false
            bufferLock.unlock()
            throw NSError(domain: "SkyHog.Audio", code: -2, userInfo: [
                NSLocalizedDescriptionKey: "Не удалось инициализировать аудио-конвертер 16 кГц."
            ])
        }

        inputNode.removeTap(onBus: 0)
        let bufferSize: AVAudioFrameCount = 1024

        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: inputFormat) { [weak self] buffer, _ in
            self?.processIncomingBuffer(buffer, converter: converter, targetFormat: targetFormat)
        }

        newEngine.prepare()
        do {
            try newEngine.start()
            bufferLock.lock()
            self.engine = newEngine
            bufferLock.unlock()
        } catch {
            tearDownEngine(newEngine)
            bufferLock.lock()
            isCapturing = false
            bufferLock.unlock()
            throw error
        }
    }

    func stopCaptureAndRetrieveSamples() -> [Float] {
        bufferLock.lock()
        let activeEngine = engine
        engine = nil
        isCapturing = false
        continuousMode = false
        segmenter.reset()
        let captured = samples
        samples.removeAll(keepingCapacity: false)
        bufferLock.unlock()

        if let activeEngine {
            tearDownEngine(activeEngine)
        }
        return captured
    }

    func abortCapture() {
        _ = stopCaptureAndRetrieveSamples()
    }

    private func tearDownEngine(_ activeEngine: AVAudioEngine) {
        activeEngine.inputNode.removeTap(onBus: 0)
        activeEngine.stop()
        activeEngine.reset()
        // Releasing the last reference deallocates AUHAL immediately so macOS never holds mic/SCO open.
    }

    // MARK: - Resampling & Reactive Waveform

    private func processIncomingBuffer(
        _ buffer: AVAudioPCMBuffer,
        converter: AVAudioConverter,
        targetFormat: AVAudioFormat
    ) {
        let chunk: UnsafeBufferPointer<Float>
        var convertedHolder: AVAudioPCMBuffer?

        // Direct zero-conversion fast-path when input is already 16 kHz mono Float32 (e.g. Bluetooth HFP headphones).
        if buffer.format.sampleRate == Self.targetSampleRate,
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatFloat32,
           !buffer.format.isInterleaved,
           let directData = buffer.floatChannelData?[0],
           buffer.frameLength > 0 {
            chunk = UnsafeBufferPointer(start: directData, count: Int(buffer.frameLength))
        } else {
            let ratio = Self.targetSampleRate / buffer.format.sampleRate
            let outputFrameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let convertedBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat,
                frameCapacity: outputFrameCapacity
            ) else { return }

            var error: NSError?
            var inputConsumed = false
            let inputBlock: AVAudioConverterInputBlock = { _, outStatus in
                if inputConsumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inputConsumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            let status = converter.convert(to: convertedBuffer, error: &error, withInputFrom: inputBlock)
            guard status != .error, error == nil,
                  let channelData = convertedBuffer.floatChannelData?[0],
                  convertedBuffer.frameLength > 0 else {
                return
            }
            convertedHolder = convertedBuffer
            chunk = UnsafeBufferPointer(start: channelData, count: Int(convertedBuffer.frameLength))
        }
        let count = chunk.count
        _ = convertedHolder

        var chunkMS: Float = 0
        vDSP_measqv(chunk.baseAddress!, 1, &chunkMS, vDSP_Length(count))
        let chunkRMS = sqrt(chunkMS)
        let nowTS = CFAbsoluteTimeGetCurrent()

        // Append samples safely OR run continuous Skydive utterance segmenter
        var emittedUtterance: [Float]? = nil
        var speechStateUpdate: Bool? = nil
        var shouldAutoStopNow = false

        bufferLock.lock()
        guard isCapturing else {
            bufferLock.unlock()
            return
        }

        if continuousMode {
            if nowTS >= vadMutedUntil {
                let res = segmenter.processChunk(Array(chunk), chunkRMS: chunkRMS)
                emittedUtterance = res.utterance
                if res.speakingChanged {
                    speechStateUpdate = segmenter.isSpeaking
                }
            }
        } else {
            if samples.count < Int(Self.targetSampleRate * 90) {
                samples.append(contentsOf: chunk)
            }

            // Real-time hands-free VAD auto-stop (used for one-shot hands-free mode).
            if autoStopEnabled && !didFireAutoStop {
                if chunkRMS >= 0.0055 {
                    sawSpeechInSession = true
                    lastSpeechDetectedAt = nowTS
                } else if sawSpeechInSession && (nowTS - lastSpeechDetectedAt) >= 0.95 {
                    didFireAutoStop = true
                    shouldAutoStopNow = true
                } else if !sawSpeechInSession && (nowTS - captureStartedAt) >= 6.5 {
                    didFireAutoStop = true
                    shouldAutoStopNow = true
                }
            }
        }

        let shouldEmitUI = (nowTS - lastUIEmit) >= (1.0 / 35.0)
        if shouldEmitUI {
            lastUIEmit = nowTS
            let newBars = computeReactiveBars(from: chunk, count: count)
            for i in 0..<Self.waveformBarCount {
                let target = newBars[i]
                let current = smoothedBars[i]
                let alpha: Float = target > current ? 0.55 : 0.25
                smoothedBars[i] = current + (target - current) * alpha
            }
            let snapshot = smoothedBars
            bufferLock.unlock()
            onWaveformLevels?(snapshot)
        } else {
            bufferLock.unlock()
        }

        if let speaking = speechStateUpdate {
            onSpeechActivityChanged?(speaking)
        }
        if let utterance = emittedUtterance {
            onUtteranceCaptured?(utterance)
        }
        if shouldAutoStopNow {
            onAutoSilenceStop?()
        }
    }

    private func computeReactiveBars(from chunk: UnsafeBufferPointer<Float>, count: Int) -> [Float] {
        let barCount = Self.waveformBarCount
        let sliceSize = max(1, count / barCount)
        var bars = [Float](repeating: 0.08, count: barCount)

        for i in 0..<barCount {
            let start = min(count - 1, i * sliceSize)
            let end = min(count, start + sliceSize)
            let len = end - start
            guard len > 0 else { continue }

            var ms: Float = 0
            vDSP_measqv(chunk.baseAddress! + start, 1, &ms, vDSP_Length(len))
            let rms = sqrt(ms)
            let centerDist = abs(Float(i) - Float(barCount - 1) / 2.0) / (Float(barCount) / 2.0)
            let envelope = 1.0 - 0.35 * centerDist * centerDist
            let normalized = min(1.0, max(0.08, pow(rms * 11.5, 0.65) * envelope))
            bars[i] = normalized
        }
        return bars
    }
}
