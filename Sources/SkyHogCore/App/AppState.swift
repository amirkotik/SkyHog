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
    var isPaused: Bool = false {
        didSet {
            fnKeyMonitor.setAppPaused(isPaused)
            if isPaused && isLiveSessionActive {
                endLiveSession()
            }
        }
    }
    var isHandsFreeListening: Bool = false
    var isLiveSessionActive: Bool = false
    var isLiveMicActive: Bool = false
    var isUserCurrentlySpeaking: Bool = false
    var commandBarWantsKeyboardFocus: Bool = false
    var headsetStatusText: String = "Ожидание наушников…"
    var isLearningHeadsetButton: Bool = false
    var learnedButtonSummary: String = ""
    var waveformLevels: [Float] = [Float](repeating: 0.08, count: AudioCaptureEngine.waveformBarCount)
    var cachedModelSizeBytes: Int64 = 0

    // MARK: - Live HUD & Execution State
    var hudPhase: HUDPhase = .hidden
    var activeOperationMode: AgentOperationMode = .action
    var commandInputText: String = ""
    var hasActiveAnnotations: Bool = false
    var showDoubleEscHint: Bool = false
    var lastCacheHitSummary: String = ""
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

    // MARK: - MCP State
    var mcpServers: [MCPServerConfig] = []
    var mcpTools: [MCPToolDescriptor] = []
    var mcpConnectedServers: Set<String> = []
    var isReloadingMCP: Bool = false

    // MARK: - History, Conversation Context & UI View State
    var history: [TaskHistoryItem] = []
    var contextTurnsCount: Int = 0
    var lastContextPrompt: String = ""
    var quickPromptText: String = ""
    var selectedSettingsTab: SettingsTab = .general
    var historySearchText: String = ""

    // Internal tasks & continuations
    private var activeExecutionTask: Task<Void, Never>?
    private var liveUtteranceTask: Task<Void, Never>?
    private var activeRuntime: AgentRuntimeController?
    private var speculativeCaptureTask: Task<VisualObservation?, Never>?
    private var autoDismissTask: Task<Void, Never>?
    private var escHintTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var phaseBeforeSteering: HUDPhase = .executing
    private var isSteeringVoiceCapture: Bool = false
    private var previousAppBeforeCommandBar: NSRunningApplication?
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
        self.activeOperationMode = settings.operationMode
        loadHistoryFromDisk()
        if settings.keepConversationContext && settings.persistContextToDisk {
            contextStore.loadFromDisk(maxTurns: settings.contextMaxTurns)
            syncContextState()
        }
        ActionOverlayController.shared.isAICursorEnabled = settings.showAICursor
        toolRegistry.inputInjector.mouseSpeed = settings.mouseSpeed
        ActionOverlayController.shared.onAnnotationsChanged = { [weak self] active in
            self?.hasActiveAnnotations = active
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
            await reloadMCPServers()

            // Start global Option+Space monitor if Accessibility is granted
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

            // Initialize instant native Apple Speech (zero download, zero heating).
            if settings.hasCompletedOnboarding {
                await prepareSelectedSTTModel()
                if settings.autoStartLiveListening && permissions.status.microphone && !isPaused {
                    startLiveSession(focusTextField: false)
                }
            }
        }
    }

    func applyMonitorSettings() {
        fnKeyMonitor.configure(
            holdThresholdMs: settings.optionSpaceHoldThresholdMs,
            mouseTakeoverEnabled: settings.mouseTakeoverKillSwitch,
            doubleEscapeToStop: settings.doubleEscapeToStop
        )
        headsetMonitor.configure(
            enabled: settings.headsetButtonEnabled,
            learnedCommandHex: settings.learnedHeadsetCommandHex
        )
        ActionOverlayController.shared.isAICursorEnabled = settings.showAICursor
        toolRegistry.inputInjector.mouseSpeed = settings.mouseSpeed
    }

    func reloadMCPServers() async {
        guard !isReloadingMCP else { return }
        isReloadingMCP = true
        defer { isReloadingMCP = false }
        let res = await toolRegistry.mcpManager.reloadAndConnect(enabled: settings.mcpEnabled)
        self.mcpServers = res.servers
        self.mcpTools = res.tools
        self.mcpConnectedServers = res.connected
    }

    func clearScreenAnnotations() {
        ActionOverlayController.shared.clearAnnotations()
        hasActiveAnnotations = false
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

        audioCapture.onSpeechActivityChanged = { [weak self] speaking in
            Task { @MainActor [weak self] in
                self?.isUserCurrentlySpeaking = speaking
            }
        }

        audioCapture.onUtteranceCaptured = { [weak self] samples in
            Task { @MainActor [weak self] in
                self?.handleContinuousUtterance(samples)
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
                self.playSound(.done)
            }
        }

        fnKeyMonitor.onTapStatusChange = { [weak self] active in
            Task { @MainActor [weak self] in
                self?.isEventTapActive = active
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

        fnKeyMonitor.onMidTaskVoiceStart = { [weak self] in
            Task { @MainActor [weak self] in
                self?.startMidTaskVoiceSteering(handsFree: false)
            }
        }

        fnKeyMonitor.onMidTaskVoiceAbort = { [weak self] in
            Task { @MainActor [weak self] in
                self?.abortMidTaskVoiceSteering()
            }
        }

        fnKeyMonitor.onMidTaskVoiceRelease = { [weak self] in
            Task { @MainActor [weak self] in
                self?.finishMidTaskVoiceSteering()
            }
        }

        fnKeyMonitor.onCommandBarToggle = { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleCommandBar()
            }
        }

        fnKeyMonitor.onToggleVoiceInCommandBar = { [weak self] in
            Task { @MainActor [weak self] in
                self?.toggleVoiceInCommandBar()
            }
        }

        fnKeyMonitor.onMousePause = { [weak self] in
            Task { @MainActor [weak self] in
                self?.pauseActiveTask(reason: "Мышь перехвачена")
            }
        }

        fnKeyMonitor.onEscapeHint = { [weak self] in
            Task { @MainActor [weak self] in
                self?.showDoubleEscHintBriefly()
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
            if openCodeSession != nil,
               let preferredGo = openCodeModels.first(where: { $0.slug == "opencode-go/deepseek-v4.1-flash-fast" })
                ?? openCodeModels.first(where: { $0.supportsImages })
                ?? openCodeModels.first {
                settings.primaryModel = preferredGo.slug
            } else if authSession != nil,
                      let preferred = chatGPTModels.first(where: { $0.slug == "gpt-6.2-sol" }) ?? chatGPTModels.first {
                settings.primaryModel = preferred.slug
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

    // MARK: - Floating Skydive Live Pill & Always-Listening Session (`⌥Space`, `⌘D`)

    private func playSound(_ sound: SubtleSoundFeedback.Cue) {
        if isLiveMicActive {
            audioCapture.muteVADBriefly(seconds: 0.32)
        }
        SubtleSoundFeedback.play(sound, enabled: settings.subtleSoundFeedback)
    }

    private func syncEventTapState() {
        let running = activeRuntime != nil
        let paused = activeRuntime?.isPaused ?? false
        let confirming = (hudPhase == .awaitingConfirmation)
        // Only intercept global Esc / Cmd+D when the Command Pill actually has keyboard focus!
        let cmdFocused = (hudPhase == .commandInput && commandBarWantsKeyboardFocus)
        fnKeyMonitor.setAgentState(
            running: running,
            paused: paused,
            awaitingConfirmation: confirming,
            commandBarOpen: cmdFocused
        )
    }

    private func returnToIdleOrLivePill() {
        if isLiveSessionActive && !isPaused {
            commandBarWantsKeyboardFocus = false
            hudPhase = .commandInput
            if isLiveMicActive && !audioCapture.isRunningContinuous {
                enableLiveMic()
            }
        } else {
            commandBarWantsKeyboardFocus = false
            hudPhase = .hidden
        }
        syncEventTapState()
    }

    private func restorePreviousAppIfNeeded() {
        guard let prev = previousAppBeforeCommandBar else { return }
        previousAppBeforeCommandBar = nil
        if !prev.isTerminated, prev.bundleIdentifier != Bundle.main.bundleIdentifier {
            prev.activate(options: [])
        }
    }

    /// Starts a Skydive-style persistent Always-Listening Live Session:
    /// one lightweight 16 kHz mic stream stays open across unlimited commands & live voice Barge-In,
    /// and tears down cleanly the instant the user mutes or closes the pill (preserving Bluetooth A2DP stereo).
    func startLiveSession(focusTextField: Bool = false) {
        guard !isPaused else { return }
        autoDismissTask?.cancel()

        isLiveSessionActive = true
        activeOperationMode = settings.operationMode
        commandBarWantsKeyboardFocus = focusTextField
        enableLiveMic()

        if activeRuntime == nil {
            hudPhase = .commandInput
        }
        syncEventTapState()
        playSound(.listenStart)

        let targetProvider = activePrimaryProvider
        Task { [weak self] in
            if targetProvider == .openCodeGo {
                await self?.openCodeClient.prewarmConnection()
            } else {
                await self?.codexClient.prewarmConnection()
            }
        }
        SkyHogLogger.info("Skydive Live Session started (mic=\(isLiveMicActive), focus=\(focusTextField)).")
    }

    func enableLiveMic() {
        permissions.refresh()
        guard permissions.status.microphone else {
            isLiveMicActive = false
            SkyHogLogger.error("Cannot start live mic: microphone permission not granted.")
            return
        }
        do {
            try audioCapture.startContinuousCapture(avoidBluetoothMicSwitch: settings.avoidBluetoothMicSwitch)
            isLiveMicActive = true
            isUserCurrentlySpeaking = false
            waveformLevels = [Float](repeating: 0.08, count: AudioCaptureEngine.waveformBarCount)
        } catch {
            isLiveMicActive = false
            SkyHogLogger.error("Continuous audio capture failed: \(error.localizedDescription)")
        }
    }

    func muteLiveMic() {
        liveUtteranceTask?.cancel()
        liveUtteranceTask = nil
        audioCapture.abortCapture()
        isLiveMicActive = false
        isUserCurrentlySpeaking = false
        waveformLevels = [Float](repeating: 0.08, count: AudioCaptureEngine.waveformBarCount)
        SkyHogLogger.info("Skydive Live Mic muted (audio engine released).")
    }

    func toggleLiveMic() {
        guard !isPaused else { return }
        if isLiveMicActive {
            muteLiveMic()
        } else {
            isLiveSessionActive = true
            enableLiveMic()
            if isLiveMicActive {
                playSound(.listenStart)
            }
        }
    }

    func endLiveSession() {
        autoDismissTask?.cancel()
        liveUtteranceTask?.cancel()
        liveUtteranceTask = nil
        isLiveSessionActive = false
        isLiveMicActive = false
        isUserCurrentlySpeaking = false
        commandBarWantsKeyboardFocus = false
        commandInputText = ""

        if activeRuntime != nil || activeExecutionTask != nil || hudPhase == .listening || hudPhase == .steering {
            stopCurrentTask(keepLiveSession: false)
        } else {
            audioCapture.abortCapture()
            hudPhase = .hidden
            syncEventTapState()
        }
        restorePreviousAppIfNeeded()
        SkyHogLogger.info("Skydive Live Session ended.")
    }

    func setCommandFieldFocused(_ focused: Bool) {
        if focused {
            if previousAppBeforeCommandBar == nil,
               let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier != Bundle.main.bundleIdentifier {
                previousAppBeforeCommandBar = front
            }
        }
        commandBarWantsKeyboardFocus = focused
        syncEventTapState()
    }

    private func handleContinuousUtterance(_ samples: [Float]) {
        guard !isPaused, isLiveSessionActive, isLiveMicActive else { return }
        guard !samples.isEmpty, !isSteeringVoiceCapture else { return }
        // Don't interrupt if the user is actively typing text into the pill
        if hudPhase == .commandInput && !commandInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return
        }

        let preset = settings.sttPreset
        let lang = settings.sttLanguage
        let idleMin = settings.idleUnloadMinutes

        liveUtteranceTask?.cancel()
        liveUtteranceTask = Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await self.sttEngine.transcribe(
                    samples: samples,
                    preset: preset,
                    languageMode: lang,
                    idleUnloadMinutes: idleMin
                )
                guard !Task.isCancelled else { return }

                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                SkyHogLogger.info("STT Live [\(output.engineLabel)] \(output.durationMs)ms chars=\(text.count)")
                guard text.count >= 2 else { return }

                self.lastSTTDurationMs = output.durationMs
                self.lastSTTEngineLabel = output.engineLabel

                let cleanLower = text.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))

                // 1. Voice approval/rejection while a SafetyGate confirmation card is visible
                if self.hudPhase == .awaitingConfirmation {
                    let approvePhrases: Set<String> = ["да", "выполнить", "подтверждаю", "подтвердить", "разрешаю", "ок", "окей", "yes", "confirm", "approve"]
                    let denyPhrases: Set<String> = ["нет", "отмена", "отменить", "стоп", "не надо", "no", "cancel", "stop"]
                    if approvePhrases.contains(cleanLower) {
                        self.resolveConfirmation(approved: true)
                    } else if denyPhrases.contains(cleanLower) {
                        self.resolveConfirmation(approved: false)
                    }
                    return
                }

                // 2. Live Voice Barge-In while the agent is actively executing or paused
                if let runtime = self.activeRuntime {
                    let stopPhrases: Set<String> = ["стоп", "хватит", "отмена", "остановись", "прекрати", "stop", "cancel"]
                    let pausePhrases: Set<String> = ["пауза", "подожди", "стой", "pause", "wait"]
                    let resumePhrases: Set<String> = ["дальше", "продолжай", "поехали", "resume", "continue"]
                    let endSessionPhrases: Set<String> = ["отбой", "закройся", "выключись", "выключайся", "завершить сессию", "close skydive"]

                    if stopPhrases.contains(cleanLower) {
                        self.stopCurrentTask(keepLiveSession: true)
                        return
                    }
                    if pausePhrases.contains(cleanLower) {
                        self.pauseActiveTask(reason: "Пауза (голосом)")
                        return
                    }
                    if resumePhrases.contains(cleanLower) {
                        self.resumeActiveTask()
                        return
                    }
                    if endSessionPhrases.contains(cleanLower) {
                        self.endLiveSession()
                        return
                    }

                    SkyHogLogger.info("Live voice barge-in steering: \(text)")
                    self.commandBarWantsKeyboardFocus = false
                    self.hudPhase = .executing
                    self.syncEventTapState()
                    runtime.enqueueSteering(text)
                    self.playSound(.confirm)
                    return
                }

                // 3. Idle inside Live Session — session controls or immediate new command!
                let endSessionPhrases: Set<String> = ["отбой", "закройся", "выключись", "выключайся", "завершить сессию", "стоп сессия", "close skydive"]
                if endSessionPhrases.contains(cleanLower) {
                    self.endLiveSession()
                    return
                }

                let mutePhrases: Set<String> = ["выключи микрофон", "замьють", "тихо", "без микрофона", "mute"]
                if mutePhrases.contains(cleanLower) {
                    self.muteLiveMic()
                    return
                }

                // Ignore stray stop/cancel words when no task is running
                if cleanLower == "стоп" || cleanLower == "отмена" || cleanLower == "stop" || cleanLower == "cancel" {
                    return
                }

                self.autoDismissTask?.cancel()
                self.commandBarWantsKeyboardFocus = false
                self.restorePreviousAppIfNeeded()
                self.activeExecutionTask?.cancel()
                self.activeExecutionTask = Task { [weak self] in
                    await self?.executePromptInternal(text, sttDurationMs: output.durationMs, preCapturedObservation: nil)
                }
            } catch {
                SkyHogLogger.info("STT Live ignored transient error: \(error.localizedDescription)")
            }
        }
    }

    func toggleCommandBar() {
        guard !isPaused else { return }
        autoDismissTask?.cancel()

        if hudPhase == .commandInput {
            commandInputText = ""
            commandBarWantsKeyboardFocus = false
            restorePreviousAppIfNeeded()
            if let runtime = activeRuntime {
                hudPhase = runtime.isPaused ? .paused : .executing
                syncEventTapState()
            } else if isLiveSessionActive {
                endLiveSession()
            } else {
                hudPhase = .hidden
                syncEventTapState()
            }
            return
        }

        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            previousAppBeforeCommandBar = front
        }

        if let runtime = activeRuntime, (hudPhase == .thinking || hudPhase == .executing) {
            runtime.pause()
        }

        if activeRuntime == nil && settings.alwaysListenInSession {
            startLiveSession(focusTextField: true)
            return
        }

        activeOperationMode = settings.operationMode
        commandInputText = ""
        commandBarWantsKeyboardFocus = true
        hudPhase = .commandInput
        syncEventTapState()
        playSound(.listenStart)
    }

    func toggleVoiceInCommandBar() {
        guard !isPaused else { return }

        if isLiveSessionActive {
            if isLiveMicActive && isUserCurrentlySpeaking {
                if let flushed = audioCapture.flushContinuousUtterance() {
                    handleContinuousUtterance(flushed)
                }
            } else {
                toggleLiveMic()
            }
            return
        }

        commandInputText = ""
        commandBarWantsKeyboardFocus = false
        restorePreviousAppIfNeeded()
        if activeRuntime != nil {
            startMidTaskVoiceSteering(handsFree: true)
        } else if settings.alwaysListenInSession {
            startLiveSession(focusTextField: false)
        } else {
            syncEventTapState()
            startVoiceListening(handsFree: true)
        }
    }

    func submitCommandBarPrompt() {
        let prompt = commandInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        commandInputText = ""
        commandBarWantsKeyboardFocus = false
        let hadPreviousApp = (previousAppBeforeCommandBar != nil)
        restorePreviousAppIfNeeded()

        if let runtime = activeRuntime {
            // Mid-Task Text Steering!
            hudPhase = .executing
            syncEventTapState()
            runtime.enqueueSteering(prompt, modeOverride: settings.operationMode)
            playSound(.confirm)
            return
        }

        syncEventTapState()
        if hadPreviousApp {
            autoDismissTask?.cancel()
            activeRuntime?.cancel()
            activeExecutionTask?.cancel()
            lastSTTDurationMs = nil
            lastSTTEngineLabel = ""
            activeExecutionTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(70))
                guard !Task.isCancelled else { return }
                await self?.executePromptInternal(prompt, sttDurationMs: nil, preCapturedObservation: nil)
            }
        } else {
            runTextCommand(prompt)
        }
    }

    // MARK: - Soft Pause & Mid-Task Voice Steering (Barge-In)

    func pauseActiveTask(reason: String = "Пауза") {
        guard let runtime = activeRuntime else { return }
        guard hudPhase == .thinking || hudPhase == .executing else { return }
        runtime.pause()
        liveReasoningText = reason
        hudPhase = .paused
        syncEventTapState()
        ActionOverlayController.shared.hideAICursor()
        playSound(.cancel)
        SkyHogLogger.info("Task soft-paused: \(reason)")
    }

    func resumeActiveTask() {
        guard let runtime = activeRuntime else {
            returnToIdleOrLivePill()
            return
        }
        hudPhase = .executing
        syncEventTapState()
        runtime.resume()
        playSound(.listenStart)
        SkyHogLogger.info("Task resumed by user.")
    }

    func startMidTaskVoiceSteering(handsFree: Bool = false) {
        guard !isPaused, let runtime = activeRuntime else { return }

        // In an active Live Session, continuous mic already captures Barge-In without tearing down audio!
        if isLiveSessionActive {
            if isLiveMicActive {
                if isUserCurrentlySpeaking, let flushed = audioCapture.flushContinuousUtterance() {
                    handleContinuousUtterance(flushed)
                } else if handsFree {
                    muteLiveMic()
                }
            } else {
                enableLiveMic()
                if isLiveMicActive { playSound(.listenStart) }
            }
            return
        }

        restorePreviousAppIfNeeded()
        commandInputText = ""
        commandBarWantsKeyboardFocus = false
        permissions.refresh()
        guard permissions.status.microphone else { return }

        phaseBeforeSteering = (hudPhase == .paused || hudPhase == .commandInput) ? .paused : .executing
        runtime.pause()

        do {
            try audioCapture.startCapture(
                avoidBluetoothMicSwitch: settings.avoidBluetoothMicSwitch,
                autoStopOnSilence: handsFree
            )
        } catch {
            if phaseBeforeSteering == .executing { runtime.resume() }
            hudPhase = phaseBeforeSteering
            syncEventTapState()
            return
        }

        isSteeringVoiceCapture = true
        isHandsFreeListening = handsFree
        waveformLevels = [Float](repeating: 0.14, count: AudioCaptureEngine.waveformBarCount)
        hudPhase = .steering
        syncEventTapState()
        playSound(.listenStart)
    }

    func abortMidTaskVoiceSteering() {
        guard isSteeringVoiceCapture else { return }
        isSteeringVoiceCapture = false
        isHandsFreeListening = false
        audioCapture.abortCapture()
        if let runtime = activeRuntime {
            if phaseBeforeSteering == .executing {
                hudPhase = .executing
                runtime.resume()
            } else {
                hudPhase = .paused
            }
            syncEventTapState()
        } else {
            returnToIdleOrLivePill()
        }
    }

    func finishMidTaskVoiceSteering() {
        if !isSteeringVoiceCapture {
            if isLiveSessionActive && isLiveMicActive, let flushed = audioCapture.flushContinuousUtterance() {
                handleContinuousUtterance(flushed)
            }
            return
        }
        isSteeringVoiceCapture = false
        isHandsFreeListening = false
        let samples = audioCapture.stopCaptureAndRetrieveSamples()
        guard let runtime = activeRuntime else {
            returnToIdleOrLivePill()
            return
        }
        guard !samples.isEmpty else {
            if phaseBeforeSteering == .executing {
                hudPhase = .executing
                runtime.resume()
            } else {
                hudPhase = .paused
            }
            syncEventTapState()
            return
        }

        let preset = settings.sttPreset
        let lang = settings.sttLanguage
        let idleMin = settings.idleUnloadMinutes
        liveReasoningText = "Распознаю правку…"
        hudPhase = .executing

        Task { [weak self] in
            guard let self else { return }
            do {
                let output = try await self.sttEngine.transcribe(
                    samples: samples,
                    preset: preset,
                    languageMode: lang,
                    idleUnloadMinutes: idleMin
                )
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    if self.phaseBeforeSteering == .paused {
                        self.hudPhase = .paused
                    } else {
                        runtime.resume()
                    }
                    self.syncEventTapState()
                    return
                }
                let lower = text.lowercased()
                if lower == "стоп" || lower == "хватит" || lower == "отмена" || lower == "stop" {
                    self.stopCurrentTask(keepLiveSession: self.isLiveSessionActive)
                    return
                }
                self.syncEventTapState()
                runtime.enqueueSteering(text)
            } catch {
                self.syncEventTapState()
                runtime.resume()
            }
        }
    }

    private func showDoubleEscHintBriefly() {
        escHintTask?.cancel()
        showDoubleEscHint = true
        escHintTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                self?.showDoubleEscHint = false
            }
        }
    }

    // MARK: - Voice Trigger Lifecycle

    private func handleTriggerStart() {
        if isLiveSessionActive {
            if !isLiveMicActive {
                enableLiveMic()
                if isLiveMicActive { playSound(.listenStart) }
            }
            return
        }
        startVoiceListening(handsFree: false)
    }

    private func handleHeadsetButtonTrigger(source: HeadsetTriggerSource) {
        guard !isPaused else { return }
        SkyHogLogger.info("Headset button trigger received via \(source.rawValue)")

        if isSteeringVoiceCapture {
            finishMidTaskVoiceSteering()
            return
        }
        if hudPhase == .listening {
            handleTriggerRelease()
            return
        }
        if activeRuntime != nil {
            if isLiveSessionActive && isLiveMicActive && isUserCurrentlySpeaking,
               let flushed = audioCapture.flushContinuousUtterance() {
                handleContinuousUtterance(flushed)
                return
            }
            if hudPhase == .paused && !isLiveMicActive {
                startMidTaskVoiceSteering(handsFree: true)
                return
            }
            stopCurrentTask(keepLiveSession: isLiveSessionActive)
            return
        }
        if isLiveSessionActive {
            if isLiveMicActive && isUserCurrentlySpeaking,
               let flushed = audioCapture.flushContinuousUtterance() {
                handleContinuousUtterance(flushed)
            } else {
                endLiveSession()
            }
            return
        }

        if settings.alwaysListenInSession {
            startLiveSession(focusTextField: false)
        } else {
            startVoiceListening(handsFree: true)
        }
    }

    private func startVoiceListening(handsFree: Bool) {
        guard !isPaused else { return }
        autoDismissTask?.cancel()
        restorePreviousAppIfNeeded()
        commandInputText = ""
        commandBarWantsKeyboardFocus = false
        syncEventTapState()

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

        isSteeringVoiceCapture = false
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

        playSound(.listenStart)

        // Speculatively pre-warm TLS + start live SCStream + capture Turn 0 screen WHILE user speaks (~0ms Turn 0 latency!).
        let targetProvider = activePrimaryProvider
        let obsCfg = ObservationConfig(
            useSetOfMark: settings.useSetOfMark,
            speedMode: settings.speedMode,
            privacyExcludedApps: settings.privacyExcludedApps
        )
        speculativeCaptureTask?.cancel()
        speculativeCaptureTask = Task { [weak self] in
            guard let self else { return nil }
            await self.toolRegistry.startLiveCaptureSession(config: obsCfg)
            try? await Task.sleep(for: .milliseconds(90))
            guard !Task.isCancelled else { return nil }
            return await self.toolRegistry.captureObservation(useSetOfMark: obsCfg.useSetOfMark, maxElements: 55, config: obsCfg)
        }

        Task { [weak self] in
            if targetProvider == .openCodeGo {
                await self?.openCodeClient.prewarmConnection()
            } else {
                await self?.codexClient.prewarmConnection()
            }
        }
    }

    private func handleTriggerAbort() {
        if isLiveSessionActive && isLiveMicActive {
            return
        }
        audioCapture.abortCapture()
        isHandsFreeListening = false
        speculativeCaptureTask?.cancel()
        speculativeCaptureTask = nil
        Task { [weak self] in
            await self?.toolRegistry.stopLiveCaptureSession()
        }
        if hudPhase == .listening {
            returnToIdleOrLivePill()
        }
    }

    func finishActiveListeningFromUI() {
        if isSteeringVoiceCapture {
            finishMidTaskVoiceSteering()
        } else if hudPhase == .listening {
            handleTriggerRelease()
        } else if isLiveSessionActive && isLiveMicActive,
                  let flushed = audioCapture.flushContinuousUtterance() {
            handleContinuousUtterance(flushed)
        }
    }

    private func handleTriggerRelease() {
        if isSteeringVoiceCapture {
            finishMidTaskVoiceSteering()
            return
        }
        if isLiveSessionActive && isLiveMicActive && hudPhase != .listening {
            if let flushed = audioCapture.flushContinuousUtterance() {
                handleContinuousUtterance(flushed)
            }
            return
        }
        let samples = audioCapture.stopCaptureAndRetrieveSamples()
        isHandsFreeListening = false
        guard hudPhase == .listening else { return }

        guard !samples.isEmpty else {
            speculativeCaptureTask?.cancel()
            speculativeCaptureTask = nil
            Task { [weak self] in await self?.toolRegistry.stopLiveCaptureSession() }
            returnToIdleOrLivePill()
            return
        }

        hudPhase = .transcribing
        let preset = settings.sttPreset
        let lang = settings.sttLanguage
        let idleMin = settings.idleUnloadMinutes
        let preTask = speculativeCaptureTask
        speculativeCaptureTask = nil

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
                SkyHogLogger.info("STT [\(output.engineLabel)] \(output.durationMs)ms chars=\(text.count)")
                guard !text.isEmpty else {
                    await self.toolRegistry.stopLiveCaptureSession()
                    self.returnToIdleOrLivePill()
                    return
                }

                self.lastSTTDurationMs = output.durationMs
                self.lastSTTEngineLabel = output.engineLabel
                let preCaptured = await preTask?.value
                await self.executePromptInternal(text, sttDurationMs: output.durationMs, preCapturedObservation: preCaptured)
            } catch is CancellationError {
                await self.toolRegistry.stopLiveCaptureSession()
                self.returnToIdleOrLivePill()
            } catch {
                await self.toolRegistry.stopLiveCaptureSession()
                self.showError("Ошибка распознавания: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Programmatic / Quick Text Command Execution

    func runTextCommand(_ rawPrompt: String) {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }

        autoDismissTask?.cancel()
        activeRuntime?.cancel()
        activeExecutionTask?.cancel()
        lastSTTDurationMs = nil
        lastSTTEngineLabel = ""

        activeExecutionTask = Task { [weak self] in
            await self?.executePromptInternal(prompt, sttDurationMs: nil, preCapturedObservation: nil)
        }
    }

    private func executePromptInternal(
        _ prompt: String,
        sttDurationMs: Int?,
        preCapturedObservation: VisualObservation?
    ) async {
        // Explicit short voice/text command to start a fresh dialogue ("новый диалог", "сбрось контекст", etc.)
        if ConversationContextResetMatcher.isResetCommand(prompt) {
            await toolRegistry.stopLiveCaptureSession()
            clearConversationContext(showToast: true)
            return
        }

        // Verify active provider session (OpenCode Go OR ChatGPT Plus)
        let primaryProvider = CodexModelInfo.provider(forModelSlug: settings.primaryModel)
        switch primaryProvider {
        case .chatGPTPlus:
            if authSession == nil {
                authSession = await authManager.loadOrImportSession(autoSyncCodex: settings.autoSyncCodexCLI)
            }
            guard authSession != nil else {
                await toolRegistry.stopLiveCaptureSession()
                showError("Не подключён аккаунт ChatGPT Plus. Войдите в Настройках или выберите модель OpenCode Go.")
                return
            }
        case .openCodeGo:
            if openCodeSession == nil {
                openCodeSession = await openCodeAuthManager.loadOrImportSession(autoSyncCLI: settings.autoSyncOpenCodeCLI)
            }
            guard openCodeSession != nil else {
                await toolRegistry.stopLiveCaptureSession()
                showError("Не подключена подписка OpenCode Go. Подключите OpenCode CLI или API-ключ в Настройках.")
                return
            }
        }

        // Ensure escalation model targets a connected provider (defaults to kimi-k3.1-pro-fast inside OpenCode Go).
        let effectiveEscalation: String = {
            let escProvider = CodexModelInfo.provider(forModelSlug: settings.escalationModel)
            let escConnected = (escProvider == .chatGPTPlus && authSession != nil)
                || (escProvider == .openCodeGo && openCodeSession != nil)
            if escConnected { return settings.escalationModel }
            if primaryProvider == .openCodeGo {
                return openCodeModels.first(where: { $0.slug == "opencode-go/kimi-k3.1-pro-fast" })?.slug
                    ?? openCodeModels.first(where: { $0.slug == "opencode-go/kimi-k3.1-pro" })?.slug
                    ?? settings.primaryModel
            }
            return settings.primaryModel
        }()

        let runtime = AgentRuntimeController()
        activeRuntime = runtime
        currentTranscript = prompt
        activeModelSlug = settings.primaryModel
        activeOperationMode = GuideModeIntentDetector.resolveEffectiveMode(for: prompt, preferredMode: settings.operationMode)
        liveReasoningText = ""
        liveAssistantText = ""
        activeSteps = []
        finalMessage = ""
        pendingConfirmation = nil
        showDoubleEscHint = false
        commandBarWantsKeyboardFocus = false
        hudPhase = .thinking
        syncEventTapState()

        let callbacks = AgentRunCallbacks(
            onModelChanged: { [weak self] slug in
                Task { @MainActor [weak self] in
                    self?.activeModelSlug = slug
                }
            },
            onModeChanged: { [weak self] mode in
                Task { @MainActor [weak self] in
                    self?.activeOperationMode = mode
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
                    if self.hudPhase != .paused && self.hudPhase != .steering && self.hudPhase != .commandInput {
                        self.hudPhase = .executing
                    }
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
            onSteeringApplied: { [weak self] text in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.currentTranscript = text
                    self.liveReasoningText = "Правка принята…"
                }
            },
            onRequestConfirmation: { [weak self] request in
                guard let self else { return false }
                return await self.awaitUserConfirmation(request)
            }
        )

        let priorConversation: [CodexInputItem] = settings.keepConversationContext
            ? contextStore.buildPriorCodexItems(maxTurns: min(settings.contextMaxTurns, 8), maxTotalChars: 8_000)
            : []

        let result = await orchestrator.executeTask(
            prompt: prompt,
            priorConversation: priorConversation,
            modelCatalog: availableModels,
            primaryModel: settings.primaryModel,
            escalationModel: effectiveEscalation,
            reasoningEffort: settings.reasoningEffort,
            speedMode: settings.speedMode,
            operationMode: settings.operationMode,
            toolPolicy: settings.toolPolicy,
            safetyMode: settings.safetyMode,
            maxSteps: settings.maxStepsPerTask,
            useSetOfMark: settings.useSetOfMark,
            privacyExcludedApps: settings.privacyExcludedApps,
            preCapturedObservation: preCapturedObservation,
            runtime: runtime,
            callbacks: callbacks
        )

        if activeRuntime === runtime {
            activeRuntime = nil
        }
        pendingConfirmation = nil
        showDoubleEscHint = false
        syncEventTapState()
        lastTotalDurationMs = result.totalDurationMs
        finalMessage = result.finalAnswer
        if result.totalPromptTokens > 0 {
            let pct = Int(round(Double(result.totalCachedTokens) * 100.0 / Double(result.totalPromptTokens)))
            lastCacheHitSummary = "KV-кэш: \(pct)%"
        } else {
            lastCacheHitSummary = ""
        }

        // Persist completed turn into multi-turn conversation memory.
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
            playSound(.done)
            let hasAnswer = !result.finalAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            // In Guide Mode OR pure questions (0 steps), display the clean Liquid Glass explanation card.
            // In Action Mode with executed GUI actions, vanish smoothly (or return to passive Skydive Live Pill!).
            if hasAnswer && (result.steps.isEmpty || result.modeUsed == .guide) {
                hudPhase = .completed
                scheduleAutoDismiss(after: result.modeUsed == .guide ? 7.0 : 4.5)
            } else {
                try? await Task.sleep(for: .milliseconds(220))
                if hudPhase == .executing || hudPhase == .thinking {
                    returnToIdleOrLivePill()
                }
            }
        case .cancelled:
            playSound(.cancel)
            returnToIdleOrLivePill()
        case .failed:
            hudPhase = .error
            playSound(.cancel)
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
            playSound(.done)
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
        syncEventTapState()
        playSound(.confirm)

        return await withCheckedContinuation { continuation in
            self.confirmationContinuation = continuation
        }
    }

    func resolveConfirmation(approved: Bool) {
        guard let continuation = confirmationContinuation else { return }
        confirmationContinuation = nil
        pendingConfirmation = nil
        hudPhase = .executing
        syncEventTapState()
        continuation.resume(returning: approved)
    }

    func stopCurrentTask(reasonText: String = "", keepLiveSession: Bool = true) {
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            pendingConfirmation = nil
            cont.resume(returning: false)
        }
        isSteeringVoiceCapture = false
        showDoubleEscHint = false
        activeRuntime?.cancel()
        activeRuntime = nil
        activeExecutionTask?.cancel()
        activeExecutionTask = nil
        speculativeCaptureTask?.cancel()
        speculativeCaptureTask = nil

        let preserveContinuousMic = keepLiveSession && isLiveSessionActive && isLiveMicActive
        if !preserveContinuousMic {
            audioCapture.abortCapture()
        }

        ActionOverlayController.shared.hideAICursor()
        Task { [weak self] in
            await self?.toolRegistry.stopLiveCaptureSession()
        }

        if hudPhase != .hidden {
            playSound(.cancel)
        }
        if keepLiveSession && isLiveSessionActive {
            returnToIdleOrLivePill()
        } else {
            hudPhase = .hidden
            syncEventTapState()
        }
    }

    private func handleKillSwitch(_ reason: KillSwitchReason) {
        switch reason {
        case .escapeKey:
            SkyHogLogger.info("Kill-switch triggered via Escape key.")
            stopCurrentTask(keepLiveSession: isLiveSessionActive)
        case .mouseTakeover:
            SkyHogLogger.info("Soft pause triggered via physical mouse takeover.")
            pauseActiveTask(reason: "Мышь перехвачена")
        }
    }

    func dismissHUD() {
        autoDismissTask?.cancel()
        if hudPhase == .commandInput {
            if activeRuntime != nil {
                toggleCommandBar()
            } else {
                endLiveSession()
            }
            return
        }
        if hudPhase == .listening || hudPhase == .steering || hudPhase == .thinking || hudPhase == .executing || hudPhase == .paused || hudPhase == .awaitingConfirmation {
            stopCurrentTask(keepLiveSession: isLiveSessionActive)
            return
        }
        returnToIdleOrLivePill()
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
        syncEventTapState()
        playSound(.cancel)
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
                    self.returnToIdleOrLivePill()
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
