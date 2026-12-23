import AppKit
import Foundation

struct AgentRunCallbacks: Sendable {
    let onModelChanged: @Sendable (String) async -> Void
    let onModeChanged: @Sendable (AgentOperationMode) async -> Void
    let onReasoningUpdate: @Sendable (String) async -> Void
    let onAssistantDelta: @Sendable (String) async -> Void
    let onStepStarted: @Sendable (AgentStep) async -> Void
    let onStepUpdated: @Sendable (AgentStep) async -> Void
    let onSteeringApplied: @Sendable (String) async -> Void
    let onRequestConfirmation: @Sendable (ConfirmationRequest) async -> Bool
}

struct AgentRunResult: Sendable {
    let finalAnswer: String
    let modelUsed: String
    let modeUsed: AgentOperationMode
    let steps: [AgentStep]
    let actionNotes: [ConversationActionNote]
    let frontmostAppAfter: String?
    let outcome: TaskOutcome
    let totalDurationMs: Int
    let totalCachedTokens: Int
    let totalPromptTokens: Int
}

/// Detects when a user explicitly requests a terminal/CLI/developer/file-system operation
/// so that in default Skydive Visual Mode (`ToolExecutionPolicy.skydiveVisual`), `run_shell` & `run_applescript`
/// are kept completely out of the tool schema during normal visual macOS GUI tasks.
enum ShellIntentDetector {
    private static let explicitShellSubstrings: [String] = [
        "терминал", "консол", "командн", "в шелл", "в bash", "в zsh",
        "shell", "bash", "zsh", "terminal", "applescript", "osascript",
        "коммит", "репозитор", "homebrew", "docker", "kubectl", "killall",
        "убей процесс", "закрой процесс", "какой порт",
        "место на диске", "свободное место", "ip-адрес", "ip адрес",
        "разархивир", "распакуй", "заархивир",
        "переименуй файл", "удали файл", "удали папк", "найди файл", "список файл",
        "создай папку", "собери проект", "запусти тест", "run tests", "run script", "скрипт"
    ]

    private static let explicitShellWordTokens: Set<String> = [
        "git", "commit", "push", "pull", "brew", "npm", "pnpm", "yarn", "npx",
        "pip", "python", "python3", "cargo", "swift", "ssh", "scp", "curl", "wget", "ping",
        "zip", "tar", "порт", "процесс", "процессы"
    ]

    static func shouldExposeShellTools(for prompt: String, policy: ToolExecutionPolicy) -> Bool {
        if policy == .extendedWithShell {
            return true
        }
        let lower = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return false }
        if explicitShellSubstrings.contains(where: { lower.contains($0) }) {
            return true
        }
        let words = lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return words.contains(where: { explicitShellWordTokens.contains($0) })
    }
}

/// Detects when a user explicitly asks for visual guidance ("покажи где…", "обведи…") vs direct action ("сделай сам").
enum GuideModeIntentDetector {
    private static let guidePrefixes: [String] = [
        "покажи где", "покажи, где", "подскажи где", "подскажи, где",
        "подскажи куда нажать", "покажи куда нажать", "покажи на экране",
        "обведи", "выдели на экране", "отметь на экране",
        "где находится кнопка", "где здесь кнопка", "где кнопка",
        "show me where", "point to ", "circle the ", "highlight where"
    ]

    private static let actionOverridePhrases: [String] = [
        "сделай сам", "нажми сам", "включи сам", "выключи сам",
        "выполни сам", "сделай это за меня", "do it for me", "click it for me"
    ]

    static func resolveEffectiveMode(for prompt: String, preferredMode: AgentOperationMode) -> AgentOperationMode {
        let lower = prompt.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if actionOverridePhrases.contains(where: { lower.contains($0) }) {
            return .action
        }
        if preferredMode == .guide {
            return .guide
        }
        if guidePrefixes.contains(where: { lower.contains($0) }) {
            return .guide
        }
        return .action
    }
}

/// Thread-safe live task coordinator supporting Skydive-style Soft Pause and Mid-Task Steering (Barge-In).
final class AgentRuntimeController: @unchecked Sendable {
    private let lock = NSLock()
    private var paused: Bool = false
    private var cancelled: Bool = false
    private var pauseContinuations: [CheckedContinuation<Void, Never>] = []
    private var steeringQueue: [String] = []
    private var requestedModeOverride: AgentOperationMode?

    var isPaused: Bool {
        lock.withLock { paused }
    }

    var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func pause() {
        lock.withLock {
            guard !cancelled else { return }
            paused = true
        }
    }

    func resume() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            paused = false
            let list = pauseContinuations
            pauseContinuations.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }

    func enqueueSteering(_ instruction: String, modeOverride: AgentOperationMode? = nil) {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            resume()
            return
        }
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            steeringQueue.append(trimmed)
            if let modeOverride { requestedModeOverride = modeOverride }
            paused = false
            let list = pauseContinuations
            pauseContinuations.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }

    func drainSteering() -> (instructions: [String], modeOverride: AgentOperationMode?) {
        lock.withLock {
            let items = steeringQueue
            let mode = requestedModeOverride
            steeringQueue.removeAll()
            requestedModeOverride = nil
            return (items, mode)
        }
    }

    func waitIfPaused() async {
        let shouldWait: Bool = lock.withLock { paused && !cancelled && steeringQueue.isEmpty }
        guard shouldWait else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var resumeImmediately = false
            lock.lock()
            if !paused || cancelled || !steeringQueue.isEmpty {
                resumeImmediately = true
            } else {
                pauseContinuations.append(cont)
            }
            lock.unlock()
            if resumeImmediately {
                cont.resume()
            }
        }
    }

    func cancel() {
        let waiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            cancelled = true
            paused = false
            let list = pauseContinuations
            pauseContinuations.removeAll()
            return list
        }
        for w in waiters { w.resume() }
    }
}

/// Detects when the LLM prematurely asks clarifying questions or tells the user to click manually
/// instead of autonomously completing the desktop task end-to-end.
enum PrematureStopDetector {
    private static let lazyPatterns: [String] = [
        "уточните", "какой именно", "в каком браузере", "хотите ли", "хочешь ли",
        "подтвердите", "можете нажать", "нажмите на", "перейдите в", "откройте вручную",
        "выберите вариант", "что дальше", "продолжить?", "подскажите,",
        "would you like me to", "which browser", "please clarify", "do you want me to",
        "please click", "let me know which", "should i proceed"
    ]

    private static let credentialBlockPatterns: [String] = [
        "пароль", "код подтверждения", "2fa", "sms", "смс", "cvv", "каптч", "captcha",
        "password", "two-factor", "verification code", "login required", "войдите в аккаунт"
    ]

    static func shouldNudge(assistantText: String, executedStepsCount: Int) -> Bool {
        let trimmed = assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()

        if credentialBlockPatterns.contains(where: { lower.contains($0) }) {
            return false
        }
        if trimmed.hasSuffix("?") {
            return true
        }
        if lazyPatterns.contains(where: { lower.contains($0) }) {
            return true
        }
        if executedStepsCount == 0 && (lower.contains("1.") && lower.contains("2.")) {
            return true
        }
        return false
    }
}

/// Closed-loop Skydive-parity macOS Computer Use orchestrator optimized for OpenCode Go + `deepseek-v4.1-flash-fast`:
/// - Live `SCStream` 12 FPS capture + `dHash` frame-settling + Apple Vision ANE OCR fallback
/// - Speed Tiers (`Fastest` with reasoning toggle + `act_batch`, `Balanced`, `Thorough`)
/// - Epoch KV-cache stability (`cache.implicit`)
/// - Soft Pause, Mid-Task Steering (Barge-In), Guide Mode + Screen Annotation Canvas, and MCP tools
/// - Smart Escalation to `opencode-go/kimi-k3.1-pro-fast` when the screen stops changing
actor AgentOrchestrator {
    private let codexClient: ChatGPTCodexClient
    private let openCodeClient: OpenCodeGoClient
    private let toolRegistry: ToolRegistry

    init(
        codexClient: ChatGPTCodexClient,
        openCodeClient: OpenCodeGoClient,
        toolRegistry: ToolRegistry
    ) {
        self.codexClient = codexClient
        self.openCodeClient = openCodeClient
        self.toolRegistry = toolRegistry
    }

    func executeTask(
        prompt: String,
        priorConversation: [CodexInputItem] = [],
        modelCatalog: [CodexModelInfo] = CodexModelInfo.defaultCatalog + CodexModelInfo.openCodeGoDefaultCatalog,
        primaryModel: String,
        escalationModel: String,
        reasoningEffort: ReasoningEffort,
        speedMode: ExecutionSpeedMode = .fastest,
        operationMode: AgentOperationMode = .action,
        toolPolicy: ToolExecutionPolicy = .skydiveVisual,
        safetyMode: SafetyMode,
        maxSteps: Int,
        useSetOfMark: Bool,
        privacyExcludedApps: [String] = [],
        preCapturedObservation: VisualObservation? = nil,
        runtime: AgentRuntimeController = AgentRuntimeController(),
        callbacks: AgentRunCallbacks
    ) async -> AgentRunResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        var activeModel = primaryModel
        var activeMode = GuideModeIntentDetector.resolveEffectiveMode(for: prompt, preferredMode: operationMode)
        var includeShellTools = ShellIntentDetector.shouldExposeShellTools(for: prompt, policy: toolPolicy)
        var hasEscalated = false
        var steps: [AgentStep] = []
        var actionNotes: [ConversationActionNote] = []
        var totalCachedTokens = 0
        var totalPromptTokens = 0

        let obsConfig = ObservationConfig(
            useSetOfMark: useSetOfMark,
            speedMode: speedMode,
            privacyExcludedApps: privacyExcludedApps
        )

        await callbacks.onModelChanged(activeModel)
        await callbacks.onModeChanged(activeMode)
        toolRegistry.resetTaskState()

        // Start live 12 FPS SCStream for ultra-low-latency frame capture & dHash settling; stop cleanly on exit (0% idle CPU).
        await toolRegistry.startLiveCaptureSession(config: obsConfig)
        defer {
            Task {
                await toolRegistry.stopLiveCaptureSession()
                await MainActor.run {
                    ActionOverlayController.shared.hideAICursor()
                }
            }
        }

        // Turn 0: Reuse speculative frame captured while user was speaking, or capture fresh live screen immediately.
        let sysContext = toolRegistry.nativeActions.systemContextSummary()
        let initialObs: VisualObservation
        if let pre = preCapturedObservation {
            initialObs = pre
        } else {
            initialObs = await toolRegistry.captureObservation(useSetOfMark: useSetOfMark, maxElements: 55, config: obsConfig)
        }

        let mcpSchemas = await toolRegistry.mcpManager.toolSchemas()

        let openingText = """
        User command: \(prompt)
        Mode: \(activeMode == .guide ? "GUIDE (visual annotations & explanation only, do NOT click)" : "ACTION (complete autonomously)")
        System: \(sysContext)

        Current screen UI:
        \(initialObs.summary)
        """

        var openingParts: [CodexContentPart] = [.inputText(openingText)]
        if let img = initialObs.imageDataURL {
            openingParts.append(.inputImage(dataURL: img, detail: speedMode == .thorough ? "high" : "auto"))
        }

        var conversation: [CodexInputItem] = priorConversation
        conversation.append(.userMessage(openingParts))

        var lastDHash: UInt64? = initialObs.dHash
        var lastTreeHash: Int? = initialObs.treeHash
        var consecutiveStuckCount = 0
        var lastAssistantText = ""
        var stepCounter = 0
        var autoNudgeCount = 0

        do {
            for turn in 1...max(5, maxSteps) {
                try Task.checkCancellation()
                await runtime.waitIfPaused()
                try Task.checkCancellation()

                // Apply any mid-task live user steering (Barge-In) right before the next turn!
                let pendingSteer = runtime.drainSteering()
                if !pendingSteer.instructions.isEmpty || pendingSteer.modeOverride != nil {
                    if let modeOv = pendingSteer.modeOverride, modeOv != activeMode {
                        activeMode = modeOv
                        await callbacks.onModeChanged(activeMode)
                    }
                    let combined = pendingSteer.instructions.joined(separator: " ")
                    if !combined.isEmpty {
                        let resolved = GuideModeIntentDetector.resolveEffectiveMode(for: combined, preferredMode: activeMode)
                        if resolved != activeMode {
                            activeMode = resolved
                            await callbacks.onModeChanged(activeMode)
                        }
                        if ShellIntentDetector.shouldExposeShellTools(for: combined, policy: toolPolicy) {
                            includeShellTools = true
                        }
                        await callbacks.onSteeringApplied(combined)
                        let freshObs = await toolRegistry.captureObservation(useSetOfMark: useSetOfMark, config: obsConfig)
                        var steerParts: [CodexContentPart] = [
                            .inputText("[LIVE USER CORRECTION / STEERING — FOLLOW IMMEDIATELY]: \(combined)\n\nUpdated screen UI:\n\(freshObs.summary)")
                        ]
                        if let img = freshObs.imageDataURL {
                            steerParts.append(.inputImage(dataURL: img, detail: speedMode == .thorough ? "high" : "auto"))
                        }
                        conversation.append(.userMessage(steerParts))
                        lastDHash = freshObs.dHash
                        lastTreeHash = freshObs.treeHash
                        consecutiveStuckCount = 0
                        SkyHogLogger.info("Applied mid-task user steering: \(combined)")
                    }
                }

                let streamBuffer = StreamDeltaBuffer()
                let resolvedModelInfo = Self.resolveModelInfo(slug: activeModel, in: modelCatalog)
                let effectiveSpeed: ExecutionSpeedMode = hasEscalated ? .balanced : speedMode
                let activeTools = ToolRegistry.buildToolSchemas(
                    mode: activeMode,
                    allowBatching: effectiveSpeed.allowActionBatching,
                    includeShellTools: includeShellTools,
                    mcpTools: mcpSchemas
                )
                let instructions = Self.instructions(
                    for: activeMode,
                    speedMode: effectiveSpeed,
                    includeShellTools: includeShellTools
                )

                let turnResult: CodexTurnResult
                if resolvedModelInfo.provider == .openCodeGo {
                    turnResult = try await openCodeClient.streamTurn(
                        modelInfo: resolvedModelInfo,
                        instructions: instructions,
                        input: conversation,
                        tools: activeTools,
                        reasoningEffort: hasEscalated ? .medium : reasoningEffort,
                        speedMode: effectiveSpeed,
                        maxInlineImages: 2
                    ) { event in
                        switch event {
                        case .reasoningDelta(let delta):
                            let snapshot = streamBuffer.appendReasoning(delta)
                            await callbacks.onReasoningUpdate(snapshot)
                        case .textDelta(let delta):
                            let snapshot = streamBuffer.appendText(delta)
                            await callbacks.onAssistantDelta(snapshot)
                        default:
                            break
                        }
                    }
                } else {
                    turnResult = try await codexClient.streamTurn(
                        model: resolvedModelInfo.upstreamModelId,
                        instructions: instructions,
                        input: conversation,
                        tools: activeTools,
                        reasoningEffort: hasEscalated ? .medium : reasoningEffort,
                        maxInlineImages: 2
                    ) { event in
                        switch event {
                        case .reasoningDelta(let delta):
                            let snapshot = streamBuffer.appendReasoning(delta)
                            await callbacks.onReasoningUpdate(snapshot)
                        case .textDelta(let delta):
                            let snapshot = streamBuffer.appendText(delta)
                            await callbacks.onAssistantDelta(snapshot)
                        default:
                            break
                        }
                    }
                }

                totalCachedTokens += turnResult.cachedTokens
                totalPromptTokens += turnResult.promptTokens

                if !turnResult.assistantText.isEmpty {
                    lastAssistantText = turnResult.assistantText
                }

                // Model returned no tool calls: check if it stopped prematurely in Action Mode!
                if turnResult.functionCalls.isEmpty {
                    // Check if user dropped in a late steering note while model was finishing.
                    let lateSteer = runtime.drainSteering()
                    if !lateSteer.instructions.isEmpty {
                        runtime.enqueueSteering(lateSteer.instructions.joined(separator: " "), modeOverride: lateSteer.modeOverride)
                        continue
                    }

                    if activeMode == .action && autoNudgeCount < 2 && PrematureStopDetector.shouldNudge(
                        assistantText: turnResult.assistantText,
                        executedStepsCount: steps.count
                    ) {
                        autoNudgeCount += 1
                        SkyHogLogger.info("Auto-nudging model past premature question/stop (nudge #\(autoNudgeCount)).")
                        if !turnResult.assistantText.isEmpty {
                            conversation.append(.assistantMessage(turnResult.assistantText))
                        }
                        conversation.append(.userMessage([
                            .inputText("Не задавай вопросов, не спрашивай разрешения и не предлагай пользователю нажимать самому. Выбери самый очевидный и разумный вариант и выполни задачу на экране до самого конца прямо сейчас.")
                        ]))
                        continue
                    }

                    let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    let frontApp = await currentFrontmostAppName()
                    if lastAssistantText.isEmpty && steps.isEmpty {
                        let diag = "Модель \(activeModel) не вернула действий (SSE-событий: \(turnResult.sseEventCount))."
                        SkyHogLogger.error(diag)
                        return AgentRunResult(
                            finalAnswer: diag,
                            modelUsed: activeModel,
                            modeUsed: activeMode,
                            steps: steps,
                            actionNotes: actionNotes,
                            frontmostAppAfter: frontApp,
                            outcome: .failed,
                            totalDurationMs: elapsed,
                            totalCachedTokens: totalCachedTokens,
                            totalPromptTokens: totalPromptTokens
                        )
                    }
                    return AgentRunResult(
                        finalAnswer: lastAssistantText,
                        modelUsed: activeModel,
                        modeUsed: activeMode,
                        steps: steps,
                        actionNotes: actionNotes,
                        frontmostAppAfter: frontApp,
                        outcome: .succeeded,
                        totalDurationMs: elapsed,
                        totalCachedTokens: totalCachedTokens,
                        totalPromptTokens: totalPromptTokens
                    )
                }

                if !turnResult.assistantText.isEmpty {
                    conversation.append(.assistantMessage(turnResult.assistantText))
                }

                var visualActionOccurred = false

                for call in turnResult.functionCalls {
                    try Task.checkCancellation()
                    await runtime.waitIfPaused()
                    try Task.checkCancellation()

                    stepCounter += 1
                    let presentation = toolRegistry.describeCall(call)
                    var step = AgentStep(
                        index: stepCounter,
                        kind: presentation.kind,
                        title: presentation.title,
                        detail: presentation.detail,
                        status: .running
                    )
                    steps.append(step)
                    await callbacks.onStepStarted(step)

                    conversation.append(.functionCall(
                        callId: call.callId,
                        name: call.name,
                        arguments: call.argumentsJSON
                    ))

                    // Evaluate SafetyGate (including coordinate click AX lookup & act_batch sub-steps).
                    if let confirmReq = toolRegistry.evaluateSafety(for: call, mode: safetyMode) {
                        let approved = await callbacks.onRequestConfirmation(confirmReq)
                        try Task.checkCancellation()

                        if !approved {
                            step.status = .cancelled
                            step.detail = "Отменено пользователем"
                            steps[steps.count - 1] = step
                            await callbacks.onStepUpdated(step)

                            conversation.append(.functionCallOutput(
                                callId: call.callId,
                                outputText: "Пользователь отклонил это действие.",
                                imageDataURL: nil,
                                stepTag: stepCounter
                            ))
                            continue
                        }
                    }

                    let stepStart = CFAbsoluteTimeGetCurrent()
                    let execResult = await toolRegistry.execute(call, useSetOfMark: useSetOfMark, config: obsConfig)
                    let stepMs = Int((CFAbsoluteTimeGetCurrent() - stepStart) * 1000)

                    step.status = execResult.succeeded ? .succeeded : .failed
                    step.durationMs = stepMs
                    steps[steps.count - 1] = step
                    await callbacks.onStepUpdated(step)

                    actionNotes.append(
                        ConversationActionNote(
                            tool: call.name,
                            title: presentation.title,
                            resultSnippet: ConversationContextStore.compactToolOutput(execResult.outputText),
                            succeeded: execResult.succeeded
                        )
                    )

                    if execResult.isVisualAction {
                        visualActionOccurred = true
                    }

                    var diagnosticNote = ""
                    if visualActionOccurred, let newHash = execResult.dHash {
                        if let prev = lastDHash, ScreenCaptureEngine.hammingDistance(prev, newHash) <= 2 {
                            consecutiveStuckCount += 1
                        } else {
                            consecutiveStuckCount = 0
                        }
                        lastDHash = newHash
                    } else if visualActionOccurred, let newTree = execResult.treeHash {
                        if let prev = lastTreeHash, prev == newTree {
                            consecutiveStuckCount += 1
                        } else {
                            consecutiveStuckCount = 0
                        }
                        lastTreeHash = newTree
                    }

                    if consecutiveStuckCount >= 2 && !hasEscalated && escalationModel != activeModel {
                        hasEscalated = true
                        activeModel = escalationModel
                        await callbacks.onModelChanged(activeModel)
                        diagnosticNote = "\n[Screen unchanged after 2 actions — escalated to \(escalationModel). Use zoom_region, exact (x,y) click/drag, hotkey, or open_url.]"
                        consecutiveStuckCount = 0
                    } else if consecutiveStuckCount >= 3 {
                        diagnosticNote = "\n[Screen still unchanged after 3 attempts — try zoom_region, hotkey, or report the blocker.]"
                    }

                    conversation.append(.functionCallOutput(
                        callId: call.callId,
                        outputText: execResult.outputText + diagnosticNote,
                        imageDataURL: execResult.imageDataURL,
                        stepTag: stepCounter
                    ))
                }

                if turn == maxSteps {
                    let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
                    let frontApp = await currentFrontmostAppName()
                    return AgentRunResult(
                        finalAnswer: "Достигнут лимит шагов (\(maxSteps)).",
                        modelUsed: activeModel,
                        modeUsed: activeMode,
                        steps: steps,
                        actionNotes: actionNotes,
                        frontmostAppAfter: frontApp,
                        outcome: .failed,
                        totalDurationMs: elapsed,
                        totalCachedTokens: totalCachedTokens,
                        totalPromptTokens: totalPromptTokens
                    )
                }
            }
        } catch is CancellationError {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            let frontApp = await currentFrontmostAppName()
            return AgentRunResult(
                finalAnswer: "",
                modelUsed: activeModel,
                modeUsed: activeMode,
                steps: steps,
                actionNotes: actionNotes,
                frontmostAppAfter: frontApp,
                outcome: .cancelled,
                totalDurationMs: elapsed,
                totalCachedTokens: totalCachedTokens,
                totalPromptTokens: totalPromptTokens
            )
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            let frontApp = await currentFrontmostAppName()
            let isUserCancel = Task.isCancelled
                || runtime.isCancelled
                || ((error as? URLError)?.code == .cancelled)
            return AgentRunResult(
                finalAnswer: isUserCancel ? "" : error.localizedDescription,
                modelUsed: activeModel,
                modeUsed: activeMode,
                steps: steps,
                actionNotes: actionNotes,
                frontmostAppAfter: frontApp,
                outcome: isUserCancel ? .cancelled : .failed,
                totalDurationMs: elapsed,
                totalCachedTokens: totalCachedTokens,
                totalPromptTokens: totalPromptTokens
            )
        }

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        let frontApp = await currentFrontmostAppName()
        return AgentRunResult(
            finalAnswer: lastAssistantText,
            modelUsed: activeModel,
            modeUsed: activeMode,
            steps: steps,
            actionNotes: actionNotes,
            frontmostAppAfter: frontApp,
            outcome: .succeeded,
            totalDurationMs: elapsed,
            totalCachedTokens: totalCachedTokens,
            totalPromptTokens: totalPromptTokens
        )
    }

    private func currentFrontmostAppName() async -> String? {
        await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.localizedName
        }
    }

    private static func resolveModelInfo(slug: String, in catalog: [CodexModelInfo]) -> CodexModelInfo {
        if let exact = catalog.first(where: { $0.slug == slug }) {
            return exact
        }
        if slug.hasPrefix("opencode-go/") {
            if let fallback = CodexModelInfo.openCodeGoDefaultCatalog.first(where: { $0.slug == slug }) {
                return fallback
            }
            let raw = String(slug.dropFirst("opencode-go/".count))
            return CodexModelInfo(
                slug: slug,
                displayName: raw,
                description: "",
                contextWindow: 1_000_000,
                supportsImages: true,
                provider: .openCodeGo,
                wireProtocol: .openAIChatCompletions,
                supportsReasoningToggle: raw.lowercased().contains("deepseek-v4.1-flash"),
                supportsImplicitCache: raw.lowercased().contains("deepseek") || raw.lowercased().contains("glm-5.4")
            )
        }
        return CodexModelInfo(
            slug: slug,
            displayName: slug,
            description: "",
            contextWindow: 272_000,
            supportsImages: true,
            provider: .chatGPTPlus,
            wireProtocol: .openAIResponses
        )
    }
}

private final class StreamDeltaBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var reasoning = ""
    private var text = ""

    func appendReasoning(_ delta: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        reasoning += delta
        return reasoning
    }

    func appendText(_ delta: String) -> String {
        lock.lock()
        defer { lock.unlock() }
        text += delta
        return text
    }
}

private extension AgentOrchestrator {
    /// Prompt strings stay completely static per (mode, speedMode, includeShellTools) so OpenCode Go's `cache.implicit` KV-cache hits reliably!
    static func instructions(
        for mode: AgentOperationMode,
        speedMode: ExecutionSpeedMode,
        includeShellTools: Bool = false
    ) -> String {
        if mode == .guide {
            return guideModeInstructions
        }
        let base = speedMode.allowActionBatching ? fastestActionInstructions : strictStepActionInstructions
        return includeShellTools ? (base + "\n\n" + shellAddendumInstructions) : base
    }

    static let guideModeInstructions = """
    You are SkyHog in GUIDE MODE (visual macOS tutor & screen annotator, 1-to-1 like OpenAI Skydive).
    You see the user's live macOS screen. DO NOT click, type, or modify apps — instead, visually guide the user!

    GUIDE RULES:
    1. Always call `annotate(items: [...])` to draw crisp visual pointers (curved `arrow`, glowing `circle`, `box`, numbered `pin` 1/2/3, or floating `callout` bubble in `blue`/`green`/`orange`/`red`/`purple`/`yellow`) right over the target UI controls on screen.
    2. Use exact 1:1 screenshot coordinates or Accessibility/OCR element bounds. If the target icon is tiny, call `zoom_region` first to be 100% accurate.
    3. After drawing the annotations, give a crisp, friendly 1–2 sentence explanation in Russian telling the user what to click or do.
    4. If the user later replies "сделай сам" / "включи" in follow-up memory, Action Mode will take over automatically.
    """

    static let fastestActionInstructions = """
    You are SkyHog, a real-time visual macOS desktop operator working 1-to-1 like OpenAI Skydive (powered by OpenCode Go).
    You see the live 1:1 macOS screen with 200px edge coordinate ruler ticks, Accessibility `#id` + Apple Vision OCR `#id` centers `@(x, y)`, and a red `last(x,y)` crosshair showing where your previous click landed.

    CORE SKYDIVE RULES (CRITICAL):
    1. ACT IMMEDIATELY — NEVER WASTE TURN 1 ON `screenshot`: The opening user message ALREADY includes the fresh live screenshot & UI list. Start with a real action on Turn 1!
    2. NEVER ask clarifying questions, NEVER ask permission, NEVER tell the user to click manually. Pick the most obvious default and COMPLETE the entire task end-to-end.
    3. CLOSED-LOOP VISUAL PRECISION (LIKE REAL SKYDIVE):
       - Every `(x, y)` in the UI/OCR list and on the 200px edge ruler is 1:1 with `click(x, y)`, `drag`, `mouse_path`, and `zoom_region`.
       - Before calling `ax_click(id)`, ALWAYS double-check that `#id`'s label actually matches your target (NEVER accidentally click a Chrome tab when you meant a page control!).
       - After any click, look at the red `last(x,y)` target ring on the refreshed screenshot: if it missed the target by 10–30px, shift `(x, y)` directly onto the button on the next turn! Never click the exact same failed coordinates twice.
       - For tiny icons, sliders, or dense controls, call `zoom_region(x, y, w, h)` ONCE to get a razor-sharp 2x Retina grid before clicking.
    4. SMART ATOMIC EXECUTION:
       - Use native macOS speed shortcuts whenever faster: `open_app`, `open_url`, `manage_window`, `clipboard`, `hotkey` (`cmd+ctrl+shift+3` = full screen screenshot to clipboard in 1 step; `cmd+shift+g` in Finder = Go to Folder; `cmd+l` = browser URL bar; `cmd+r` = reload).
       - Use `act_batch` (max 3 steps) ONLY for atomic focus+type combos (e.g. click search input -> type_text(enter), OR hotkey cmd+l -> type_text(enter)). NEVER batch multiple blind coordinate clicks or sliders — inspect the refreshed frame after each visual click!
    5. DRAWING & CANVAS APPS (Kleki, Excalidraw, Figma, Freeform, Preview, Paint):
       - Use `mouse_path(strokes: [[[x, y], ...], ...])` to draw smooth, recognizable multi-stroke art directly on the visible canvas in 1–2 turns using coordinates anchored to the 200px edge ruler.
    6. LIVE STEERING & MEMORY:
       - Honor `[LIVE USER CORRECTION / STEERING]` immediately using the latest screen.
       - Resolve follow-ups ("это", "туда же", "продолжи") from prior turns while ALWAYS using coordinates from the LATEST screenshot.
    7. Stop WITHOUT a tool call ONLY when the goal is visibly completed on the latest screenshot, OR strictly blocked by password/2FA/CAPTCHA/CVV. Reply with ONE short plain sentence in Russian (never output raw step logs).
    """

    static let strictStepActionInstructions = """
    You are SkyHog, a high-precision visual macOS desktop operator working 1-to-1 like OpenAI Skydive.
    Execute strictly ONE verified visual step per turn, inspecting the refreshed 1:1 screenshot (with 200px ruler ticks and red `last(x,y)` click ring) after every GUI action.

    CORE RULES:
    1. Turn 0 ALREADY has the live screenshot — start acting immediately on Turn 1 (never waste Turn 1 on `screenshot`).
    2. NEVER ask clarifying questions or tell the user to click manually — complete the entire task end-to-end.
    3. Verify `#id` labels before `ax_click(id)` so you never click wrong browser tabs. Use the red `last(x,y)` ring to correct any missed click, or `zoom_region` for tiny controls.
    4. Use native shortcuts (`cmd+ctrl+shift+3` = screenshot to clipboard, `cmd+shift+g` in Finder, `cmd+l`, `cmd+r`), `open_app`, `open_url`, `manage_window`, `clipboard`, `click`, `hover`, `drag`, `mouse_path`, `type_text`, `hotkey`, `scroll`, and `annotate`.
    5. Immediately honor `[LIVE USER CORRECTION / STEERING]` messages and stop only when 100% visually verified (or blocked by password/2FA/CAPTCHA/CVV). Reply with ONE short plain sentence in Russian.
    """

    static let shellAddendumInstructions = """
    SHELL / CLI ADDENDUM (explicit CLI/dev task detected):
    - You may use `run_shell` / `run_applescript` ONLY for real terminal, git, package-manager, system-diagnostics, or filesystem tasks.
    - STRICTLY FORBIDDEN: NEVER use `run_shell` to take screenshots (`screencapture`), simulate clicks/drawing (`cliclick`, `CGEvent`, python/swift mouse scripts), or bypass visible GUI controls — always use `screenshot`, `click`, `drag`, `mouse_path`, and `act_batch` for GUI work!
    """
}
