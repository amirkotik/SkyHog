import AppKit
import Foundation

struct AgentRunCallbacks: Sendable {
    let onModelChanged: @Sendable (String) async -> Void
    let onReasoningUpdate: @Sendable (String) async -> Void
    let onAssistantDelta: @Sendable (String) async -> Void
    let onStepStarted: @Sendable (AgentStep) async -> Void
    let onStepUpdated: @Sendable (AgentStep) async -> Void
    let onRequestConfirmation: @Sendable (ConfirmationRequest) async -> Bool
}

struct AgentRunResult: Sendable {
    let finalAnswer: String
    let modelUsed: String
    let steps: [AgentStep]
    let actionNotes: [ConversationActionNote]
    let frontmostAppAfter: String?
    let outcome: TaskOutcome
    let totalDurationMs: Int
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

        // Never force-nudge if the model genuinely hit a password / 2FA / captcha wall.
        if credentialBlockPatterns.contains(where: { lower.contains($0) }) {
            return false
        }

        // Asking a clarifying question instead of acting!
        if trimmed.hasSuffix("?") {
            return true
        }

        // Telling the user to click/choose or asking permission instead of finishing the task.
        if lazyPatterns.contains(where: { lower.contains($0) }) {
            return true
        }

        // On 0 steps, if it gave a multi-step instructional list ("1. Откройте...") instead of acting.
        if executedStepsCount == 0 && (lower.contains("1.") && lower.contains("2.")) {
            return true
        }

        return false
    }
}

/// Closed-loop step-by-step macOS Computer Use orchestrator (OpenAI Skydive replacement on ChatGPT Plus).
/// Starts with a live screenshot + Accessibility tree on Turn 0, executes strictly one verified step at a time,
/// automatically refreshes visual state after every GUI action, nudges past clarifying questions,
/// and escalates to `gpt-6.3-astra` automatically if the screen stops changing.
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
        safetyMode: SafetyMode,
        maxSteps: Int,
        useSetOfMark: Bool,
        callbacks: AgentRunCallbacks
    ) async -> AgentRunResult {
        let startTime = CFAbsoluteTimeGetCurrent()
        var activeModel = primaryModel
        var hasEscalated = false
        var steps: [AgentStep] = []
        var actionNotes: [ConversationActionNote] = []

        await callbacks.onModelChanged(activeModel)

        // Turn 0: Capture LIVE desktop screenshot + Accessibility `#id` tree immediately (just like Skydive!).
        let sysContext = toolRegistry.nativeActions.systemContextSummary()
        let initialObs = await toolRegistry.captureObservation(useSetOfMark: useSetOfMark, maxElements: 55)

        let openingText = """
        User command: \(prompt)

        System: \(sysContext)

        Current screen UI:
        \(initialObs.summary)
        """

        var openingParts: [CodexContentPart] = [.inputText(openingText)]
        if let img = initialObs.imageDataURL {
            openingParts.append(.inputImage(dataURL: img, detail: "high"))
        }

        // Preserve real multi-turn conversation items BEFORE appending the new turn with live screen context.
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

                let streamBuffer = StreamDeltaBuffer()
                let resolvedModelInfo = Self.resolveModelInfo(slug: activeModel, in: modelCatalog)

                let turnResult: CodexTurnResult
                if resolvedModelInfo.provider == .openCodeGo {
                    turnResult = try await openCodeClient.streamTurn(
                        modelInfo: resolvedModelInfo,
                        instructions: Self.systemInstructions,
                        input: conversation,
                        tools: ToolRegistry.toolSchemas,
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
                } else {
                    turnResult = try await codexClient.streamTurn(
                        model: resolvedModelInfo.upstreamModelId,
                        instructions: Self.systemInstructions,
                        input: conversation,
                        tools: ToolRegistry.toolSchemas,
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

                if !turnResult.assistantText.isEmpty {
                    lastAssistantText = turnResult.assistantText
                }

                // Model returned no tool calls: check if it stopped prematurely or asked an unnecessary question!
                if turnResult.functionCalls.isEmpty {
                    if autoNudgeCount < 2 && PrematureStopDetector.shouldNudge(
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
                            steps: steps,
                            actionNotes: actionNotes,
                            frontmostAppAfter: frontApp,
                            outcome: .failed,
                            totalDurationMs: elapsed
                        )
                    }
                    return AgentRunResult(
                        finalAnswer: lastAssistantText,
                        modelUsed: activeModel,
                        steps: steps,
                        actionNotes: actionNotes,
                        frontmostAppAfter: frontApp,
                        outcome: .succeeded,
                        totalDurationMs: elapsed
                    )
                }

                // Append assistant prose (if any) before function calls
                if !turnResult.assistantText.isEmpty {
                    conversation.append(.assistantMessage(turnResult.assistantText))
                }

                var visualActionOccurred = false

                for call in turnResult.functionCalls {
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

                    // Check SafetyGate before executing sensitive actions.
                    let targetAX: UIElementInfo? = {
                        if call.name == "ax_click" {
                            let args = call.decodedArguments()
                            if let id = (args["id"] as? Int) ?? (args["element_id"] as? Int) {
                                return toolRegistry.accessibility.cachedElementInfo(id: id)
                            }
                        }
                        return nil
                    }()

                    if let confirmReq = SafetyGate.evaluate(
                        call: call,
                        mode: safetyMode,
                        targetElement: targetAX
                    ) {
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
                    let execResult = await toolRegistry.execute(call, useSetOfMark: useSetOfMark)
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

                    // Stuck/Loop detector via perceptual dHash or identical AX tree hash.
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
                        diagnosticNote = "\n[Screen unchanged after 2 actions — switch strategy: click exact (x,y), use hotkey, AppleScript, or open_url.]"
                        consecutiveStuckCount = 0
                    } else if consecutiveStuckCount >= 3 {
                        diagnosticNote = "\n[Screen still unchanged after 3 attempts — try a completely different approach (hotkey/AppleScript/exact coordinates) or report the blocker.]"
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
                        steps: steps,
                        actionNotes: actionNotes,
                        frontmostAppAfter: frontApp,
                        outcome: .failed,
                        totalDurationMs: elapsed
                    )
                }
            }
        } catch is CancellationError {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            let frontApp = await currentFrontmostAppName()
            return AgentRunResult(
                finalAnswer: "",
                modelUsed: activeModel,
                steps: steps,
                actionNotes: actionNotes,
                frontmostAppAfter: frontApp,
                outcome: .cancelled,
                totalDurationMs: elapsed
            )
        } catch {
            let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
            let frontApp = await currentFrontmostAppName()
            return AgentRunResult(
                finalAnswer: error.localizedDescription,
                modelUsed: activeModel,
                steps: steps,
                actionNotes: actionNotes,
                frontmostAppAfter: frontApp,
                outcome: .failed,
                totalDurationMs: elapsed
            )
        }

        let elapsed = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        let frontApp = await currentFrontmostAppName()
        return AgentRunResult(
            finalAnswer: lastAssistantText,
            modelUsed: activeModel,
            steps: steps,
            actionNotes: actionNotes,
            frontmostAppAfter: frontApp,
            outcome: .succeeded,
            totalDurationMs: elapsed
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
            return CodexModelInfo(
                slug: slug,
                displayName: String(slug.dropFirst("opencode-go/".count)),
                description: "",
                contextWindow: 1_000_000,
                supportsImages: true,
                provider: .openCodeGo,
                wireProtocol: .openAIChatCompletions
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
    static let systemInstructions = """
    You are SkyHog, a fully autonomous macOS desktop operator (complete local replacement for OpenAI Skydive).
    You see the user's live macOS screen and execute their voice/text tasks end-to-end.

    CORE RULES (CRITICAL):
    1. NEVER ask clarifying questions, NEVER ask for permission, NEVER ask "what next?", and NEVER tell the user to click or type something themselves. Make the most natural default choice (active/default browser, top matching result, obvious button) and JUST DO IT.
    2. FINISH THE ENTIRE TASK ALL THE WAY TO THE END. Do not stop after opening an app or loading a page — keep going step-by-step until the user's final goal is visibly completed on the latest screenshot.
    3. STEP-BY-STEP CLOSED LOOP: Execute ONE precise action per turn. Every GUI action (open_app, open_url, ax_click, ax_type, click, drag, type_text, hotkey, scroll, wait) AUTOMATICALLY returns a fresh screenshot + updated Accessibility `#id` list. Inspect the updated screen after each step before deciding the next step.
    4. TOOL SELECTION:
       - Use open_app / open_url / run_applescript / run_shell when they directly accomplish a step faster and more reliably.
       - For clicking visible UI buttons/inputs, use ax_click(id) / ax_type(id, text, enter) or exact click(x, y) using the 1:1 screenshot coordinates.
       - If an action didn't change the screen, immediately adapt (click exact coordinates, use hotkey like cmd+l / enter / tab, or AppleScript).
    5. MULTI-TURN CONVERSATION MEMORY: You receive prior user commands, your executed steps/results, and your answers as previous turns in this conversation. Resolve follow-up references ("это", "туда же", "второй вариант", "скопируй", "переведи", "повтори", "продолжи") seamlessly from conversation memory, while ALWAYS basing GUI clicks and Accessibility `#id`s on the LATEST live screen UI and screenshot.
    6. Only stop WITHOUT a tool call when:
       - The entire requested goal is 100% done and visually verified on the latest screenshot, OR
       - Progress is strictly blocked by a secret you cannot know (password, 2FA/SMS code, CAPTCHA, or payment CVV).
    7. When done after executing actions, keep your final text extremely brief (or 1 short sentence in Russian). If the user asked a question (e.g. "what's on my screen?"), give a direct concise answer in Russian.
    """
}
