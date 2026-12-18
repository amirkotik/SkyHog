import AVFoundation
import CoreML
import Foundation
import Speech
import WhisperKit

struct TranscriptionOutput: Sendable {
    let text: String
    let durationMs: Int
    let engineLabel: String
}

/// Manages local on-device speech recognition powered by WhisperKit (CoreML on Apple Neural Engine),
/// with live download progress, 16 GB RAM memory-pressure & idle unloading, and hallucination filtering.
actor LocalSTTEngine {
    private var whisperKit: WhisperKit?
    private var loadedPreset: STTModelPreset?
    private var localModelFolder: URL?
    private var cachedPromptTokens: [Int]?
    private var lastActivityDate: Date = Date()
    private var idleTask: Task<Void, Never>?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var isPreparing: Bool = false

    private var stateHandler: (@Sendable (STTLoadState) -> Void)?

    private static let hallucinationBlacklist: Set<String> = [
        "субтитры делал dimatorzok",
        "субтитры создавал dimatorzok",
        "субтитры подогнал",
        "спасибо за просмотр",
        "продолжение следует",
        "подписывайтесь на канал",
        "thank you for watching",
        "thanks for watching",
        "subtitles by",
        "you",
        "blank_audio",
        "music",
        "музыка",
        "silence",
        "тишина",
        "аплодисменты"
    ]

    init() {
        Task { await self.setupMemoryPressureMonitor() }
    }

    func setStateHandler(_ handler: @escaping @Sendable (STTLoadState) -> Void) {
        self.stateHandler = handler
    }

    private var modelsRootDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("Models", isDirectory: true)
    }

    private func setupMemoryPressureMonitor() {
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { await self?.unloadForMemoryRelief() }
        }
        source.resume()
        self.memoryPressureSource = source
    }

    /// Downloads (if needed) and prewarms the selected WhisperKit CoreML model on the Apple Neural Engine.
    func prepareModel(preset: STTModelPreset, idleUnloadMinutes: Int) async {
        if loadedPreset == preset, whisperKit != nil {
            stateHandler?(.ready(modelName: preset.displayName))
            scheduleIdleUnload(minutes: idleUnloadMinutes)
            return
        }
        guard !isPreparing else { return }
        isPreparing = true
        defer { isPreparing = false }

        do {
            try FileManager.default.createDirectory(at: modelsRootDirectory, withIntermediateDirectories: true)

            // Check if already cached locally to avoid redundant Hub requests.
            let cachedFolder = findCachedModelFolder(for: preset)
            let resolvedFolder: URL

            if let cachedFolder {
                resolvedFolder = cachedFolder
                stateHandler?(.loading(status: "Прогрев \(preset.displayName) на Neural Engine…"))
            } else {
                stateHandler?(.downloading(progress: 0.02, status: "Загрузка \(preset.displayName)…"))
                resolvedFolder = try await WhisperKit.download(
                    variant: preset.rawValue,
                    downloadBase: modelsRootDirectory,
                    from: "argmaxinc/whisperkit-coreml",
                    progressCallback: { [weak self] progress in
                        let frac = min(0.99, max(0.01, progress.fractionCompleted))
                        Task { await self?.emitDownloading(progress: frac, preset: preset) }
                    }
                )
                stateHandler?(.loading(status: "Компиляция CoreML на Apple Neural Engine…"))
            }

            // Release any previously loaded preset before allocating the new one.
            if let existing = whisperKit {
                await existing.unloadModels()
                whisperKit = nil
            }

            let computeOptions = ModelComputeOptions(
                melCompute: .cpuAndGPU,
                audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine,
                prefillCompute: .cpuOnly
            )

            let config = WhisperKitConfig(
                modelFolder: resolvedFolder.path,
                computeOptions: computeOptions,
                verbose: false,
                logLevel: .error,
                prewarm: true,
                load: true,
                download: false
            )

            let kit = try await WhisperKit(config)

            // Run a tiny 0.4s silent warmup pass so CoreML/ANE pipelines are completely hot.
            let warmupSamples = [Float](repeating: 0, count: 6_400)
            let warmupOptions = DecodingOptions(
                verbose: false,
                task: .transcribe,
                temperature: 0.0,
                temperatureFallbackCount: 0,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                wordTimestamps: false
            )
            _ = try? await kit.transcribe(audioArray: warmupSamples, decodeOptions: warmupOptions)

            self.whisperKit = kit
            self.loadedPreset = preset
            self.localModelFolder = resolvedFolder
            self.cachedPromptTokens = buildVocabularyPromptTokens(using: kit.tokenizer)
            self.lastActivityDate = Date()

            stateHandler?(.ready(modelName: preset.displayName))
            scheduleIdleUnload(minutes: idleUnloadMinutes)
        } catch {
            stateHandler?(.fallbackAppleSpeech(reason: error.localizedDescription))
        }
    }

    private func emitDownloading(progress: Double, preset: STTModelPreset) {
        let pct = Int(progress * 100)
        stateHandler?(.downloading(progress: progress, status: "Загрузка \(preset.displayName) — \(pct)%"))
    }

    func transcribe(
        samples: [Float],
        preset: STTModelPreset,
        languageMode: STTLanguageMode,
        idleUnloadMinutes: Int
    ) async throws -> TranscriptionOutput {
        let started = CFAbsoluteTimeGetCurrent()
        lastActivityDate = Date()

        // Trim silence with quiet-voice sensitivity and boost quiet speech via soft-knee AGC.
        let trimmed = AudioSilenceTrimmer.trimAndValidate(samples: samples)
        guard trimmed.hasSpeech else {
            return TranscriptionOutput(text: "", durationMs: 0, engineLabel: "VAD")
        }
        let normalizedSamples = AudioNormalizer.normalizeForASR(trimmed.samples)

        // Reload quickly from SSD cache if unloaded during idle.
        if whisperKit == nil || loadedPreset != preset {
            if let cached = localModelFolder ?? findCachedModelFolder(for: preset) {
                await reloadFromCachedFolder(cached, preset: preset)
            }
        }

        if let kit = whisperKit {
            if cachedPromptTokens == nil {
                cachedPromptTokens = buildVocabularyPromptTokens(using: kit.tokenizer)
            }
            let options = DecodingOptions(
                verbose: false,
                task: .transcribe,
                language: languageMode.whisperCode,
                temperature: 0.0,
                temperatureIncrementOnFallback: 0.2,
                temperatureFallbackCount: 0,
                sampleLength: 128,
                usePrefillPrompt: true,
                usePrefillCache: true,
                detectLanguage: languageMode == .auto,
                skipSpecialTokens: true,
                withoutTimestamps: true,
                wordTimestamps: false,
                promptTokens: cachedPromptTokens,
                suppressBlank: true,
                compressionRatioThreshold: 2.2,
                logProbThreshold: -1.0,
                noSpeechThreshold: 0.72,
                concurrentWorkerCount: 1,
                chunkingStrategy: nil
            )

            let results: [TranscriptionResult] = try await kit.transcribe(
                audioArray: normalizedSamples,
                decodeOptions: options
            )
            let rawText = results.map(\.text).joined(separator: " ")
            let cleaned = Self.sanitizeTranscript(rawText)
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)

            scheduleIdleUnload(minutes: idleUnloadMinutes)
            return TranscriptionOutput(
                text: cleaned,
                durationMs: elapsedMs,
                engineLabel: "WhisperKit ANE"
            )
        }

        // Seamless fallback to Apple SFSpeechRecognizer while WhisperKit downloads.
        let fallbackText = try await transcribeWithAppleSpeech(
            samples: normalizedSamples,
            languageMode: languageMode
        )
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        return TranscriptionOutput(
            text: Self.sanitizeTranscript(fallbackText),
            durationMs: elapsedMs,
            engineLabel: "Apple Speech"
        )
    }

    func unloadForMemoryRelief() async {
        guard let kit = whisperKit else { return }
        await kit.unloadModels()
        whisperKit = nil
        stateHandler?(.unloadedIdle)
    }

    func cachedModelsSizeBytes() -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: modelsRootDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    func clearModelCache() async {
        await unloadForMemoryRelief()
        localModelFolder = nil
        loadedPreset = nil
        try? FileManager.default.removeItem(at: modelsRootDirectory)
        stateHandler?(.notLoaded)
    }

    // MARK: - Internal Helpers

    private func reloadFromCachedFolder(_ folder: URL, preset: STTModelPreset) async {
        do {
            stateHandler?(.loading(status: "Быстрая загрузка с SSD…"))
            let computeOptions = ModelComputeOptions(
                melCompute: .cpuAndGPU,
                audioEncoderCompute: .cpuAndNeuralEngine,
                textDecoderCompute: .cpuAndNeuralEngine,
                prefillCompute: .cpuOnly
            )
            let config = WhisperKitConfig(
                modelFolder: folder.path,
                computeOptions: computeOptions,
                verbose: false,
                logLevel: .error,
                prewarm: false,
                load: true,
                download: false
            )
            let kit = try await WhisperKit(config)
            self.whisperKit = kit
            self.loadedPreset = preset
            self.localModelFolder = folder
            self.cachedPromptTokens = buildVocabularyPromptTokens(using: kit.tokenizer)
            stateHandler?(.ready(modelName: preset.displayName))
        } catch {
            stateHandler?(.fallbackAppleSpeech(reason: error.localizedDescription))
        }
    }

    private func findCachedModelFolder(for preset: STTModelPreset) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: modelsRootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        for case let url as URL in enumerator {
            if url.lastPathComponent.contains(preset.rawValue) {
                let encoder = url.appendingPathComponent("AudioEncoder.mlmodelc")
                if fm.fileExists(atPath: encoder.path) {
                    return url
                }
            }
        }
        return nil
    }

    private func scheduleIdleUnload(minutes: Int) {
        idleTask?.cancel()
        guard minutes > 0 else { return }
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(minutes) * 60.0))
            guard !Task.isCancelled else { return }
            await self?.checkAndUnloadIfIdle(minutes: minutes)
        }
    }

    private func checkAndUnloadIfIdle(minutes: Int) async {
        if Date().timeIntervalSince(lastActivityDate) >= Double(minutes) * 60.0 - 1.0 {
            await unloadForMemoryRelief()
        }
    }

    /// Builds a compact Whisper `promptTokens` bias from apps actually installed on this Mac + common dev/CLI terms,
    /// so English app names ("OpenCode", "Amphetamine", "Telegram", "AmneziaVPN", etc.) are spelled accurately inside Russian speech.
    private func buildVocabularyPromptTokens(using tokenizer: WhisperTokenizer?) -> [Int]? {
        guard let tokenizer else { return nil }
        let installed = NativeActions.discoverInstalledAppNames()
        let coreTerms = [
            "OpenCode", "Amphetamine", "Codex", "SkyHog", "ChatGPT", "YouTube", "GitHub",
            "Telegram", "Safari", "Chrome", "Terminal", "VS Code", "Spotify", "Discord", "Finder"
        ]

        var merged: [String] = []
        var seen: Set<String> = []
        for item in coreTerms + installed {
            let key = item.lowercased()
            guard !seen.contains(key), item.count <= 26 else { continue }
            seen.insert(key)
            merged.append(item)
            if merged.count >= 28 { break }
        }

        let promptText = " Команды macOS: " + merged.joined(separator: ", ") + "."
        let rawTokens = tokenizer.encode(text: promptText)
        let cleanTokens = rawTokens.filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        guard !cleanTokens.isEmpty else { return nil }
        return Array(cleanTokens.prefix(96))
    }

    private static let phoneticCorrections: [(pattern: String, replacement: String)] = [
        (#"(?i)\b(опен\s*код|опенкод|опэн\s*код|опен\s*кот|open\s*code)\b"#, "OpenCode"),
        (#"(?i)\b(амфетамин\w*|амфитамин\w*)\b"#, "Amphetamine"),
        (#"(?i)\b(скай\s*хог|скайхог)\b"#, "SkyHog"),
        (#"(?i)\b(чат\s*гпт|чат\s*жпт|чат\s*джипити)\b"#, "ChatGPT"),
        (#"(?i)\b(амнезия\s*впн|амнезиа\s*впн)\b"#, "AmneziaVPN")
    ]

    static func sanitizeTranscript(_ raw: String) -> String {
        // Strip Whisper timestamp / special angle-bracket tags and bracketed non-speech markers.
        var stripped = raw
            .replacingOccurrences(of: #"<\|[^|]+\|>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\[(BLANK_AUDIO|SILENCE|MUSIC|МУЗЫКА|ТИШИНА)\]"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let loweredRaw = stripped.lowercased()
        let loweredTrimmed = loweredRaw.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        if loweredTrimmed.isEmpty
            || hallucinationBlacklist.contains(loweredRaw)
            || hallucinationBlacklist.contains(loweredTrimmed) {
            return ""
        }

        for rule in phoneticCorrections {
            stripped = stripped.replacingOccurrences(
                of: rule.pattern,
                with: rule.replacement,
                options: .regularExpression
            )
        }
        return stripped
    }

    private func transcribeWithAppleSpeech(
        samples: [Float],
        languageMode: STTLanguageMode
    ) async throws -> String {
        let localeId: String = (languageMode == .english) ? "en-US" : "ru-RU"
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeId)),
              recognizer.isAvailable else {
            return ""
        }

        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: AudioCaptureEngine.targetSampleRate,
            channels: 1,
            interleaved: false
        )!
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return ""
        }
        pcmBuffer.frameLength = AVAudioFrameCount(samples.count)
        if let dst = pcmBuffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                dst.update(from: src.baseAddress!, count: samples.count)
            }
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.append(pcmBuffer)
        request.endAudio()

        return try await withCheckedThrowingContinuation { continuation in
            var completed = false
            recognizer.recognitionTask(with: request) { result, error in
                guard !completed else { return }
                if let error {
                    completed = true
                    continuation.resume(throwing: error)
                } else if let result, result.isFinal {
                    completed = true
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }
    }
}
