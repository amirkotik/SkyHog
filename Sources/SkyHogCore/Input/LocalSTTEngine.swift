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
    private var cachedAppleContextualStrings: [String]?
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

    /// Initializes fast native macOS on-device Apple Speech recognition (zero RAM overhead, zero laptop heating, ~80-200ms).
    /// Intentionally avoids compiling/running heavy 632 MB WhisperKit CoreML models on fanless MacBooks.
    func prepareModel(preset: STTModelPreset, idleUnloadMinutes: Int) async {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            _ = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { status in
                    cont.resume(returning: status)
                }
            }
        }
        stateHandler?(.ready(modelName: "Apple Speech"))
        SkyHogLogger.info("STT ready: Apple Speech (native on-device, zero-heat).")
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

        // Instant, zero-heat native Apple Speech recognizer with contextual macOS & app vocabulary.
        let rawText = try await transcribeWithAppleSpeech(
            samples: normalizedSamples,
            languageMode: languageMode
        )
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - started) * 1000)
        return TranscriptionOutput(
            text: Self.sanitizeTranscript(rawText),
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
        stateHandler?(.ready(modelName: "Apple Speech"))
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
            SkyHogLogger.info("WhisperKit ANE reloaded from SSD: \(preset.displayName)")
            stateHandler?(.ready(modelName: preset.displayName))
        } catch {
            SkyHogLogger.error("WhisperKit reload failed: \(error.localizedDescription)")
            stateHandler?(.fallbackAppleSpeech(reason: error.localizedDescription))
        }
    }

    /// Verifies that a cached WhisperKit folder contains ALL required CoreML & config artifacts
    /// (prevents partial/interrupted downloads containing only `AudioEncoder.mlmodelc` from causing silent Apple Speech fallback).
    static func isCompleteModelFolder(at url: URL) -> Bool {
        let fm = FileManager.default
        let required = [
            "AudioEncoder.mlmodelc",
            "TextDecoder.mlmodelc",
            "MelSpectrogram.mlmodelc",
            "config.json"
        ]
        for item in required {
            let path = url.appendingPathComponent(item).path
            guard fm.fileExists(atPath: path) else { return false }
        }
        return true
    }

    private func findCachedModelFolder(for preset: STTModelPreset) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: modelsRootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }

        var incompleteFolders: [URL] = []
        for case let url as URL in enumerator {
            if url.lastPathComponent.contains(preset.rawValue) {
                if Self.isCompleteModelFolder(at: url) {
                    return url
                } else {
                    incompleteFolders.append(url)
                }
            }
        }
        // Clean up corrupt/partial download folders so WhisperKit re-downloads cleanly instead of failing forever.
        for bad in incompleteFolders {
            SkyHogLogger.info("Removing incomplete WhisperKit cache folder: \(bad.lastPathComponent)")
            try? fm.removeItem(at: bad)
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

    private func buildAppleContextualStrings() -> [String] {
        if let cached = cachedAppleContextualStrings {
            return cached
        }
        let installed = NativeActions.discoverInstalledAppNames()
        let base: [String] = [
            "OpenCode", "Amphetamine", "SkyHog", "Skydive", "ChatGPT", "DeepSeek",
            "Telegram", "YouTube", "Safari", "Chrome", "Finder", "Terminal", "Kleki", "Spotify",
            "AmneziaVPN", "Discord", "VS Code", "Cursor", "Notion", "Obsidian",
            "буфер обмена", "скриншот", "Загрузки", "домашняя папка", "стикмен", "кисть", "непрозрачность",
            "новый диалог", "сбрось контекст", "стоп", "пауза", "дальше", "продолжай", "отбой", "закройся", "замьють"
        ]
        var merged: [String] = []
        var seen: Set<String> = []
        for term in base + installed {
            let key = term.lowercased()
            guard !seen.contains(key), term.count <= 28 else { continue }
            seen.insert(key)
            merged.append(term)
            if merged.count >= 80 { break }
        }
        cachedAppleContextualStrings = merged
        return merged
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
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        request.contextualStrings = buildAppleContextualStrings()
        request.append(pcmBuffer)
        request.endAudio()

        return try await withCheckedThrowingContinuation { continuation in
            final class CompletionBox: @unchecked Sendable {
                private let lock = NSLock()
                private var completed = false
                private var bestPartial: String = ""
                var task: SFSpeechRecognitionTask?
                private let continuation: CheckedContinuation<String, Error>

                init(_ continuation: CheckedContinuation<String, Error>) {
                    self.continuation = continuation
                }

                func recordPartial(_ text: String) {
                    lock.lock()
                    if !text.isEmpty {
                        bestPartial = text
                    }
                    lock.unlock()
                }

                func currentBestPartial() -> String {
                    lock.withLock { bestPartial }
                }

                func finish(_ result: Result<String, Error>) {
                    lock.lock()
                    guard !completed else {
                        lock.unlock()
                        return
                    }
                    completed = true
                    let t = task
                    task = nil
                    lock.unlock()
                    t?.cancel()
                    continuation.resume(with: result)
                }
            }

            let box = CompletionBox(continuation)
            box.task = recognizer.recognitionTask(with: request) { result, error in
                if let result {
                    let transcript = result.bestTranscription.formattedString
                    box.recordPartial(transcript)
                    if result.isFinal {
                        box.finish(.success(transcript))
                        return
                    }
                }
                if let error {
                    let nsErr = error as NSError
                    let desc = nsErr.localizedDescription.lowercased()
                    // Ignore routine non-speech / cancelled errors so background noise in live mode never throws.
                    let isBenignNoSpeech = nsErr.code == 1110
                        || nsErr.code == 203
                        || nsErr.code == 216
                        || desc.contains("no speech")
                        || desc.contains("canceled")
                        || desc.contains("cancelled")
                    if isBenignNoSpeech {
                        box.finish(.success(box.currentBestPartial()))
                    } else {
                        let partial = box.currentBestPartial()
                        if !partial.isEmpty {
                            box.finish(.success(partial))
                        } else {
                            box.finish(.failure(error))
                        }
                    }
                }
            }

            // Safety timeout (4.5s) so Apple Speech can never stall the live Skydive loop.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 4.5) {
                box.finish(.success(box.currentBestPartial()))
            }
        }
    }
}
