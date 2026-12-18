import AppKit
import Foundation
import Observation

@Observable
@MainActor
public final class AppState {
    public static let shared = AppState()

    let settings = SettingsStore.shared
    let permissions = PermissionsManager()

    let authManager = ChatGPTAuthManager()
    let openCodeAuthManager = OpenCodeAuthManager()
    let codexClient: ChatGPTCodexClient
    let openCodeClient: OpenCodeGoClient
    let sttEngine = LocalSTTEngine()
    let audioCapture = AudioCaptureEngine()
    let fnKeyMonitor = FnKeyMonitor()
    let headsetMonitor = HeadsetTriggerMonitor()
    let toolRegistry = ToolRegistry()
    let contextStore = ConversationContextStore()
    let orchestrator: AgentOrchestrator

    // MARK: - Auth & Models State
    var authSession: CodexAuthSession?
    var openCodeSession: OpenCodeAuthSession?
    var chatGPTModels: [CodexModelInfo] = CodexModelInfo.defaultCatalog
    var openCodeModels: [CodexModelInfo] = CodexModelInfo.openCodeGoDefaultCatalog
    var availableModels: [CodexModelInfo] {
        chatGPTModels + openCodeModels
    }
    var isSigningIn: Bool = false
    var isRefreshingModels: Bool = false
    var authErrorMessage: String?
    var openCodeErrorMessage: String?
    var openCodeAPIKeyDraft: String = ""

    // MARK: - Voice & Monitor State
    var sttState: STTLoadState = .notLoaded
    var isEventTapActive: Bool = false
    var isPaused: Bool = false
    var isHandsFreeListening: Bool = false
    var headsetStatusText: String = "Ожидание наушников…"
    var isLearningHeadsetButton: Bool = false
    var learnedButtonSummary: String = ""
    var waveformLevels: [Float] = [Float](repeating: 0.08, count: AudioCaptureEngine.waveformBarCount)
    var cachedModelSizeBytes: Int64 = 0

    // MARK: - Live HUD & Execution State
    var hudPhase: HUDPhase = .hidden
    var currentTranscript: String = ""
    var activeModelSlug: String = ""
    var liveReasoningText: String = ""
    var liveAssistantText: String = ""
    var activeSteps: [AgentStep] = []
    var finalMessage: String = ""
    var lastSTTDurationMs: Int?
    var lastTotalDurationMs: Int?
    var lastSTTEngineLabel: String = ""
    var pendingConfirmation: ConfirmationRequest?
    var isHUDHovered: Bool = false
    var isSecureInputWarning: Bool = false

    // MARK: - History, Conversation Context & UI View State
    var history: [TaskHistoryItem] = []
    var contextTurnsCount: Int = 0
    var lastContextPrompt: String = ""
    var quickPromptText: String = ""
    var selectedSettingsTab: SettingsTab = .general
    var historySearchText: String = ""

    // Internal tasks & continuations
    private var activeExecutionTask: Task<Void, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var didBootstrap = false

    private init() {
        self.codexClient = ChatGPTCodexClient(authManager: authManager)
        self.openCodeClient = OpenCodeGoClient(authManager: openCodeAuthManager)
        self.orchestrator = AgentOrchestrator(
            codexClient: codexClient,
            openCodeClient: openCodeClient,
            toolRegistry: toolRegistry
        )
        self.activeModelSlug = settings.primaryModel
        loadHistoryFromDisk()
        if settings.keepConversationContext && settings.persistContextToDisk {
            contextStore.loadFromDisk(maxTurns: settings.contextMaxTurns)
            syncContextState()
        }
        wireCallbacks()
    }

    // MARK: - Bootstrap

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true

        permissions.refresh()
        applyMonitorSettings()

        Task { [weak self] in
            guard let self else { return }
            await self.sttEngine.setStateHandler { [weak self] newState in
                Task { @MainActor [weak self] in
                    self?.sttState = newState
                    if case .ready = newState {
                        await self?.refreshCachedModelSize()
                    }
                }
            }

            // Load existing Keychain sessions or auto-import ~/.codex/auth.json & OpenCode CLI DB
            let session = await authManager.loadOrImportSession(autoSyncCodex: settings.autoSyncCodexCLI)
            self.authSession = session

            let ocSession = await openCodeAuthManager.loadOrImportSession(autoSyncCLI: settings.autoSyncOpenCodeCLI)
            self.openCodeSession = ocSession

            await refreshAvailableModels()

            await refreshCachedModelSize()

            // Start global Fn monitor if Accessibility is granted
            if permissions.status.accessibility {
                fnKeyMonitor.start()
            }

            // Start Nothing Headphone (1) NT LINK + Bluetooth HFP AT+BVRA button monitor
            headsetMonitor.configure(
                enabled: settings.headsetButtonEnabled,
                learnedCommandHex: settings.learnedHeadsetCommandHex
            )
            if settings.headsetButtonEnabled {
                headsetMonitor.start()
            }

            // Warm up WhisperKit if onboarding was completed (otherwise user starts download in Onboarding)
            if settings.hasCompletedOnboarding {
                await prepareSelectedSTTModel()
            }
        }
    }

    func applyMonitorSettings() {
        fnKeyMonitor.configure(
            triggerMode: settings.triggerMode,
            holdThresholdMs: settings.fnHoldThresholdMs,
            mouseTakeoverEnabled: settings.mouseTakeoverKillSwitch
        )
        headsetMonitor.configure(
            enabled: settings.headsetButtonEnabled,
            learnedCommandHex: settings.learnedHeadsetCommandHex
        )
    }

    func toggleHeadsetButtonLearning() {
        isLearningHeadsetButton.toggle()
        headsetMonitor.setLearningMode(isLearningHeadsetButton)
    }

    func resetLearnedHeadsetButton() {
        isLearningHeadsetButton = false
        learnedButtonSummary = ""
        settings.learnedHeadsetCommandHex = ""
        headsetMonitor.setLearningMode(false)
        applyMonitorSettings()
    }

    func ensureMonitorRunning() {
        permissions.refresh()
        if permissions.status.accessibility && !isEventTapActive {
            fnKeyMonitor.start()
        }
    }

    // MARK: - Callbacks Wiring

    private func wireCallbacks() {
        audioCapture.onWaveformLevels = { [weak self] levels in
            Task { @MainActor [weak self] in
                self?.waveformLevels = levels
            }
        }

        audioCapture.onAutoSilenceStop = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleTriggerRelease()
            }
        }

        headsetMonitor.onStatusChange = { [weak self] status in
            Task { @MainActor [weak self] in
                self?.headsetStatusText = status
            }
        }

        headsetMonitor.onTrigger = { [weak self] source in
            Task { @MainActor [weak self] in
                self?.handleHeadsetButtonTrigger(source: source)
            }
        }

        headsetMonitor.onLearnedCommand = { [weak self] hex, summary in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLearningHeadsetButton = false
                self.learnedButtonSummary = summary
                self.settings.learnedHeadsetCommandHex = hex
                self.applyMonitorSettings()
                SubtleSoundFeedback.play(.done, enabled: self.settings.subtleSoundFeedback)
            }
        }

        fnKeyMonitor.onTapStatusChange = { [weak self] active in
            Task { @MainActor [weak self] in
                self?.isEventTapActive = active
            }
        }

        fnKeyMonitor.onPreCaptureStart = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handlePreCaptureStart()
            }
        }

        fnKeyMonitor.onTriggerStart = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleTriggerStart()
            }
        }

        fnKeyMonitor.onTriggerAbort = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleTriggerAbort()
            }
        }

        fnKeyMonitor.onTriggerRelease = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleTriggerRelease()
            }
        }

        fnKeyMonitor.onKillSwitch = { [weak self] reason in
            Task { @MainActor [weak self] in
                self?.handleKillSwitch(reason)
            }
        }

        fnKeyMonitor.onConfirmationKey = { [weak self] approved in
            Task { @MainActor [weak self] in
                self?.resolveConfirmation(approved: approved)
            }
        }
    }

    // MARK: - Auth Actions

    func signInWithChatGPT() async {
        guard !isSigningIn else { return }
        isSigningIn = true
        authErrorMessage = nil
        defer { isSigningIn = false }

        do {
            let session = try await authManager.signInWithChatGPT()
            authSession = session
            await refreshAvailableModels()
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    func importFromCodexCLI() async {
        authErrorMessage = nil
        do {
            let session = try await authManager.importFromCodexCLI()
            authSession = session
            await refreshAvailableModels()
        } catch {
            authErrorMessage = error.localizedDescription
        }
    }

    func signOut() async {
        await authManager.signOut()
        authSession = nil
        authErrorMessage = nil
    }

    // MARK: - OpenCode Go Auth Actions

    func importOpenCodeGoFromCLI() async {
        openCodeErrorMessage = nil
        do {
            let session = try await openCodeAuthManager.importFromOpenCodeCLI()
            openCodeSession = session
            await refreshAvailableModels()
        } catch {
            openCodeErrorMessage = error.localizedDescription
        }
    }

    func saveOpenCodeGoAPIKey() async {
        openCodeErrorMessage = nil
        do {
            let session = try await openCodeAuthManager.saveAPIKey(openCodeAPIKeyDraft)
            openCodeSession = session
            openCodeAPIKeyDraft = ""
            await refreshAvailableModels()
        } catch {
            openCodeErrorMessage = error.localizedDescription
        }
    }

    func signOutOpenCodeGo() async {
        await openCodeAuthManager.signOut()
        openCodeSession = nil
        openCodeErrorMessage = nil
    }

    var hasAnyProviderConnected: Bool {
        authSession != nil || openCodeSession != nil
    }

    var activePrimaryProvider: AIProviderKind {
        CodexModelInfo.provider(forModelSlug: settings.primaryModel)
    }

    var isPrimaryProviderConnected: Bool {
        switch activePrimaryProvider {
        case .chatGPTPlus: return authSession != nil
        case .openCodeGo: return openCodeSession != nil
        }
    }

    func refreshAvailableModels() async {
        guard !isRefreshingModels else { return }
        isRefreshingModels = true
        defer { isRefreshingModels = false }

        if authSession != nil {
            do {
                let fetched = try await codexClient.fetchAvailableModels()
                if !fetched.isEmpty {
                    chatGPTModels = fetched
                }
            } catch {
                // Keep curated ChatGPT Plus defaults silently if offline
            }
        }

        do {
            let fetchedGo = try await openCodeClient.fetchAvailableModels()
            if !fetchedGo.isEmpty {
                openCodeModels = fetchedGo
            }
        } catch {
            // Keep curated OpenCode Go defaults silently if offline
        }

        // Only auto-fallback if primary model isn't in either catalog at all.
        let combined = availableModels
        if !combined.contains(where: { $0.slug == settings.primaryModel }) {
            if authSession != nil,
               let preferred = chatGPTModels.first(where: { $0.slug == "gpt-6.2-sol" }) ?? chatGPTModels.first {
                settings.primaryModel = preferred.slug
            } else if openCodeSession != nil,
                      let preferredGo = openCodeModels.first(where: { $0.supportsImages }) ?? openCodeModels.first {
                settings.primaryModel = preferredGo.slug
            }
        }
    }

    // MARK: - STT Actions

    func prepareSelectedSTTModel() async {
        await sttEngine.prepareModel(
            preset: settings.sttPreset,
            idleUnloadMinutes: settings.idleUnloadMinutes
        )
        await refreshCachedModelSize()
    }

    func unloadSTTModel() async {
        await sttEngine.unloadForMemoryRelief()
    }

    func clearSTTCache() async {
        await sttEngine.clearModelCache()
        await refreshCachedModelSize()
    }

    func refreshCachedModelSize() async {
        cachedModelSizeBytes = await sttEngine.cachedModelsSizeBytes()
    }

    // MARK: - Voice Trigger Lifecycle

    private func handlePreCaptureStart() {
        // Intentionally do NOT open the microphone on short Fn taps (<150ms),
        // so switching language / Fn+Arrows never wakes CoreAudio or Bluetooth HFP.
    }

    private func handleTriggerStart() {
        startVoiceListening(handsFree: false)
    }

    private func handleHeadsetButtonTrigger(source: HeadsetTriggerSource) {
        guard !isPaused else { return }
        SkyHogLogger.info("Headset button trigger received via \(source.rawValue)")

        // Toggle behavior: if already listening, finish & transcribe immediately; if agent running, stop it.
        if hudPhase == .listening {
            handleTriggerRelease()
            return
        }
        if hudPhase == .thinking || hudPhase == .executing || hudPhase == .awaitingConfirmation {
            stopCurrentTask()
            return
        }

        startVoiceListening(handsFree: true)
    }

    private func startVoiceListening(handsFree: Bool) {
        guard !isPaused else { return }
        autoDismissTask?.cancel()

        permissions.refresh()
        guard permissions.status.microphone else {
            showError("Нужен доступ к микрофону. Разрешите его в Настройках SkyHog.")
            return
        }

        do {
            try audioCapture.startCapture(
                avoidBluetoothMicSwitch: settings.avoidBluetoothMicSwitch,
                autoStopOnSilence: handsFree
            )
        } catch {
            showError(error.localizedDescription)
            return
        }

        isHandsFreeListening = handsFree
        isSecureInputWarning = FnKeyMonitor.isSecureInputActive
        waveformLevels = [Float](repeating: 0.12, count: AudioCaptureEngine.waveformBarCount)
        currentTranscript = ""
        liveReasoningText = ""
        liveAssistantText = ""
        activeSteps = []
        finalMessage = ""
        pendingConfirmation = nil
        hudPhase = .listening

        SubtleSoundFeedback.play(.listenStart, enabled: settings.subtleSoundFeedback)

        // Pre-warm TCP+TLS connection to the active provider while user speaks so inference starts with 0ms handshake lag.
        let targetProvider = activePrimaryProvider
        Task { [weak self] in
            if targetProvider == .openCodeGo {
                await self?.openCodeClient.prewarmConnection()
            } else {
                await self?.codexClient.prewarmConnection()
            }
        }
    }

    private func handleTriggerAbort() {
        audioCapture.abortCapture()
        isHandsFreeListening = false
        if hudPhase == .listening {
            hudPhase = .hidden
        }
    }

    private func handleTriggerRelease() {
        let samples = audioCapture.stopCaptureAndRetrieveSamples()
        isHandsFreeListening = false
        guard hudPhase == .listening else { return }

        guard !samples.isEmpty else {
            hudPhase = .hidden
            return
        }

        hudPhase = .transcribing
        let preset = settings.sttPreset
        let lang = settings.sttLanguage
        let idleMin = settings.idleUnloadMinutes

        activeExecutionTask?.cancel()
        activeExecutionTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await self.sttEngine.transcribe(
                    samples: samples,
                    preset: preset,
                    languageMode: lang,
                    idleUnloadMinutes: idleMin
                )
                try Task.checkCancellation()

                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else {
                    self.hudPhase = .hidden
                    return
                }

                self.lastSTTDurationMs = output.durationMs
                self.lastSTTEngineLabel = output.engineLabel
                await self.executePromptInternal(text, sttDurationMs: output.durationMs)
            } catch is CancellationError {
                self.hudPhase = .hidden
            } catch {
                self.showError("Ошибка распознавания: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Programmatic / Quick Text Command Execution

    func runTextCommand(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        autoDismissTask?.cancel()
        activeExecutionTask?.cancel()
        lastSTTDurationMs = nil
        lastSTTEngineLabel = ""

        activeExecutionTask = Task { [weak self] in
            await self?.executePromptInternal(prompt, sttDurationMs: nil)
        }
    }

    private func executePromptInternal(_ prompt: String, sttDurationMs: Int?) async {
        // Explicit short voice/text command to start a fresh dialogue ("новый диалог", "сбрось контекст", etc.)
        if ConversationContextResetMatcher.isResetCommand(prompt) {
            clearConversationContext(showToast: true)
            return
        }

        // Verify active provider session (ChatGPT Plus OR OpenCode Go)
        let primaryProvider = CodexModelInfo.provider(forModelSlug: settings.primaryModel)
        switch primaryProvider {
        case .chatGPTPlus:
            if authSession == nil {
                authSession = await authManager.loadOrImportSession(autoSyncCodex: settings.autoSyncCodexCLI)
            }
            guard authSession != nil else {
                showError("Не подключён аккаунт ChatGPT Plus. Войдите в Настройках или выберите модель OpenCode Go.")
                return
            }
        case .openCodeGo:
            if openCodeSession == nil {
                openCodeSession = await openCodeAuthManager.loadOrImportSession(autoSyncCLI: settings.autoSyncOpenCodeCLI)
            }
            guard openCodeSession != nil else {
                showError("Не подключена подписка OpenCode Go. Подключите OpenCode CLI или API-ключ в Настройках.")
                return
            }
        }

        // Ensure escalation model only targets a connected provider (avoid failing mid-task on unconnected provider).
        let effectiveEscalation: String = {
            let escProvider = CodexModelInfo.provider(forModelSlug: settings.escalationModel)
            let escConnected = (escProvider == .chatGPTPlus && authSession != nil)
                || (escProvider == .openCodeGo && openCodeSession != nil)
            if escConnected { return settings.escalationModel }
            if primaryProvider == .openCodeGo {
                return openCodeModels.first(where: { $0.slug == "opencode-go/kimi-k3.1-pro" })?.slug ?? settings.primaryModel
            }
            return settings.primaryModel
        }()

        currentTranscript = prompt
        activeModelSlug = settings.primaryModel
        liveReasoningText = ""
        liveAssistantText = ""
        activeSteps = []
        finalMessage = ""
        pendingConfirmation = nil
        hudPhase = .thinking
        fnKeyMonitor.setAgentState(running: true, awaitingConfirmation: false)

        let callbacks = AgentRunCallbacks(
            onModelChanged: { [weak self] slug in
                Task { @MainActor [weak self] in
                    self?.activeModelSlug = slug
                }
            },
            onReasoningUpdate: { [weak self] text in
                Task { @MainActor [weak self] in
                    self?.liveReasoningText = text
                }
            },
            onAssistantDelta: { [weak self] text in
                Task { @MainActor [weak self] in
                    self?.liveAssistantText = text
                }
            },
            onStepStarted: { [weak self] step in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hudPhase = .executing
                    self.activeSteps.append(step)
                }
            },
            onStepUpdated: { [weak self] step in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let idx = self.activeSteps.firstIndex(where: { $0.id == step.id }) {
                        self.activeSteps[idx] = step
                    }
                }
            },
            onRequestConfirmation: { [weak self] request in
                guard let self else { return false }
                return await self.awaitUserConfirmation(request)
            }
        )

        let priorConversation: [CodexInputItem] = settings.keepConversationContext
            ? contextStore.buildPriorCodexItems(maxTurns: settings.contextMaxTurns)
            : []

        let result = await orchestrator.executeTask(
            prompt: prompt,
            priorConversation: priorConversation,
            modelCatalog: availableModels,
            primaryModel: settings.primaryModel,
            escalationModel: effectiveEscalation,
            reasoningEffort: settings.reasoningEffort,
            safetyMode: settings.safetyMode,
            maxSteps: settings.maxStepsPerTask,
            useSetOfMark: settings.useSetOfMark,
            callbacks: callbacks
        )

        fnKeyMonitor.setAgentState(running: false, awaitingConfirmation: false)
        pendingConfirmation = nil
        lastTotalDurationMs = result.totalDurationMs
        finalMessage = result.finalAnswer

        // Persist completed turn into multi-turn conversation memory (even partial steps if meaningful).
        if settings.keepConversationContext && (result.outcome == .succeeded || !result.actionNotes.isEmpty || !result.finalAnswer.isEmpty) && result.outcome != .cancelled {
            let turn = ConversationTurn(
                userPrompt: prompt,
                actions: result.actionNotes,
                assistantAnswer: result.finalAnswer,
                frontmostAppAfter: result.frontmostAppAfter,
                outcome: result.outcome
            )
            contextStore.append(
                turn,
                maxTurns: settings.contextMaxTurns,
                persistToDisk: settings.persistContextToDisk
            )
            syncContextState()
        }

        let historyEntry = TaskHistoryItem(
            prompt: prompt,
            modelSlug: result.modelUsed,
            steps: result.steps,
            finalAnswer: result.finalAnswer.isEmpty ? "Выполнено (\(result.steps.count) шагов)" : result.finalAnswer,
            outcome: result.outcome,
            sttDurationMs: sttDurationMs,
            totalDurationMs: result.totalDurationMs
        )
        appendHistory(historyEntry)

        switch result.outcome {
        case .succeeded:
            SubtleSoundFeedback.play(.done, enabled: settings.subtleSoundFeedback)
            // Skydive-style: NO lingering green banner when actions were performed — vanish cleanly!
            // Only show a neutral Apple glass card if the user asked a pure question (0 steps) that has text to read.
            if result.steps.isEmpty && !result.finalAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hudPhase = .completed
                scheduleAutoDismiss(after: 4.5)
            } else {
                try? await Task.sleep(for: .milliseconds(220))
                if hudPhase == .executing || hudPhase == .thinking {
                    hudPhase = .hidden
                }
            }
        case .cancelled:
            SubtleSoundFeedback.play(.cancel, enabled: settings.subtleSoundFeedback)
            hudPhase = .hidden
        case .failed:
            hudPhase = .error
            SubtleSoundFeedback.play(.cancel, enabled: settings.subtleSoundFeedback)
            scheduleAutoDismiss(after: 4.5)
        }
    }

    func clearConversationContext(showToast: Bool = false) {
        contextStore.clear(removeDiskFile: true)
        syncContextState()
        Task { [weak self] in
            await self?.openCodeClient.resetRoutingSession()
        }
        SkyHogLogger.info("Conversation context cleared by user.")
        if showToast {
            finalMessage = "Новый диалог"
            hudPhase = .notice
            SubtleSoundFeedback.play(.done, enabled: settings.subtleSoundFeedback)
            scheduleAutoDismiss(after: 1.4)
        }
    }

    func syncContextState() {
        contextTurnsCount = contextStore.turnCount
        lastContextPrompt = contextStore.latestPromptPreview
    }

    // MARK: - Confirmation & Kill-Switch

    private func awaitUserConfirmation(_ request: ConfirmationRequest) async -> Bool {
        pendingConfirmation = request
        hudPhase = .awaitingConfirmation
        fnKeyMonitor.setAgentState(running: true, awaitingConfirmation: true)
        SubtleSoundFeedback.play(.confirm, enabled: settings.subtleSoundFeedback)

        return await withCheckedContinuation { continuation in
            self.confirmationContinuation = continuation
        }
    }

    func resolveConfirmation(approved: Bool) {
        guard let continuation = confirmationContinuation else { return }
        confirmationContinuation = nil
        pendingConfirmation = nil
        hudPhase = .executing
        fnKeyMonitor.setAgentState(running: true, awaitingConfirmation: false)
        continuation.resume(returning: approved)
    }

    func stopCurrentTask(reasonText: String = "") {
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            pendingConfirmation = nil
            cont.resume(returning: false)
        }
        activeExecutionTask?.cancel()
        activeExecutionTask = nil
        audioCapture.abortCapture()
        fnKeyMonitor.setAgentState(running: false, awaitingConfirmation: false)

        if hudPhase != .hidden {
            SubtleSoundFeedback.play(.cancel, enabled: settings.subtleSoundFeedback)
            hudPhase = .hidden
        }
    }

    private func handleKillSwitch(_ reason: KillSwitchReason) {
        switch reason {
        case .escapeKey:
            SkyHogLogger.info("Kill-switch triggered via Escape key.")
            stopCurrentTask()
        case .mouseTakeover:
            SkyHogLogger.info("Kill-switch triggered via physical mouse takeover.")
            stopCurrentTask()
        }
    }

    func dismissHUD() {
        autoDismissTask?.cancel()
        if hudPhase == .listening || hudPhase == .thinking || hudPhase == .executing || hudPhase == .awaitingConfirmation {
            stopCurrentTask()
        }
        hudPhase = .hidden
    }

    func setHUDHovered(_ hovered: Bool) {
        isHUDHovered = hovered
        if hovered {
            autoDismissTask?.cancel()
        } else if hudPhase == .completed || hudPhase == .error || hudPhase == .notice {
            scheduleAutoDismiss(after: 2.0)
        }
    }

    private func showError(_ message: String) {
        finalMessage = message
        hudPhase = .error
        fnKeyMonitor.setAgentState(running: false, awaitingConfirmation: false)
        SubtleSoundFeedback.play(.cancel, enabled: settings.subtleSoundFeedback)
        scheduleAutoDismiss(after: 5.5)
    }

    private func scheduleAutoDismiss(after seconds: Double) {
        autoDismissTask?.cancel()
        autoDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, !self.isHUDHovered else { return }
                if self.hudPhase == .completed || self.hudPhase == .error || self.hudPhase == .notice {
                    self.hudPhase = .hidden
                }
            }
        }
    }

    // MARK: - History Persistence

    private var historyFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    private func appendHistory(_ item: TaskHistoryItem) {
        history.insert(item, at: 0)
        if history.count > 100 {
            history = Array(history.prefix(100))
        }
        saveHistoryToDisk()
    }

    func clearHistory() {
        history.removeAll()
        try? FileManager.default.removeItem(at: historyFileURL)
    }

    private func saveHistoryToDisk() {
        let dir = historyFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: historyFileURL, options: .atomic)
        }
    }

    private func loadHistoryFromDisk() {
        guard let data = try? Data(contentsOf: historyFileURL),
              let decoded = try? JSONDecoder().decode([TaskHistoryItem].self, from: data) else {
            return
        }
        history = decoded
    }

    func displayName(forModelSlug slug: String) -> String {
        availableModels.first(where: { $0.slug == slug })?.displayName ?? slug
    }
}
