import Foundation

// MARK: - Pure Testable SSE Parsers for OpenCode Go Multi-Protocol Gateways

/// Pure SSE parser for OpenAI-compatible `/chat/completions` streaming (DeepSeek, GLM, Kimi, MiniMax, MiMo, Hy4, Step).
final class OpenAIChatSSEParser {
    private var dataLines: [String] = []
    private(set) var accumulatedText: String = ""
    private(set) var accumulatedReasoning: String = ""
    private(set) var responseId: String?
    private(set) var sseEventCount: Int = 0
    private(set) var promptTokens: Int = 0
    private(set) var cachedTokens: Int = 0
    private(set) var reasoningTokens: Int = 0

    private var toolCallsByIndex: [Int: (id: String, name: String, args: String)] = [:]

    func feedLine(_ rawLine: String) -> [CodexStreamEvent] {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") || line.hasPrefix("event:") {
            return []
        }
        if line.hasPrefix("data:") {
            var prior: [CodexStreamEvent] = []
            if !dataLines.isEmpty {
                let candidate = dataLines.joined(separator: "\n")
                if candidate == "[DONE]" || (candidate.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0) } != nil) {
                    prior = flushEvent()
                }
            }
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            dataLines.append(payload)
            return prior
        }
        return []
    }

    func finish() -> CodexTurnResult {
        _ = flushEvent()
        let orderedCalls: [CodexFunctionCall] = toolCallsByIndex.keys.sorted().compactMap { idx in
            guard let item = toolCallsByIndex[idx], !item.name.isEmpty else { return nil }
            return CodexFunctionCall(
                callId: item.id.isEmpty ? "call_\(idx)_\(UUID().uuidString.prefix(8))" : item.id,
                name: item.name,
                argumentsJSON: item.args.isEmpty ? "{}" : item.args
            )
        }
        return CodexTurnResult(
            assistantText: accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines),
            reasoningSummary: accumulatedReasoning.trimmingCharacters(in: .whitespacesAndNewlines),
            functionCalls: orderedCalls,
            responseId: responseId,
            sseEventCount: sseEventCount,
            promptTokens: promptTokens,
            cachedTokens: cachedTokens,
            reasoningTokens: reasoningTokens
        )
    }

    private func flushEvent() -> [CodexStreamEvent] {
        defer { dataLines.removeAll(keepingCapacity: true) }
        guard !dataLines.isEmpty else { return [] }
        let payload = dataLines.joined(separator: "\n")
        if payload == "[DONE]" {
            sseEventCount += 1
            return [.completed(responseId: responseId)]
        }
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        sseEventCount += 1

        if let err = json["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "Ошибка OpenCode Go"
            return [.failed(message: msg)]
        }

        if let id = json["id"] as? String { responseId = id }
        if let usage = json["usage"] as? [String: Any] {
            if let pt = usage["prompt_tokens"] as? Int { promptTokens = pt }
            if let details = usage["prompt_tokens_details"] as? [String: Any],
               let cached = details["cached_tokens"] as? Int {
                cachedTokens = max(cachedTokens, cached)
            }
            if let oc = usage["opencode"] as? [String: Any],
               let ocTokens = oc["tokens"] as? [String: Any] {
                if let cr = ocTokens["cache_read"] as? Int { cachedTokens = max(cachedTokens, cr) }
                if let rt = ocTokens["reasoning"] as? Int { reasoningTokens = max(reasoningTokens, rt) }
            }
            if let compDetails = usage["completion_tokens_details"] as? [String: Any],
               let rt = compDetails["reasoning_tokens"] as? Int {
                reasoningTokens = max(reasoningTokens, rt)
            }
        }
        guard let choices = json["choices"] as? [[String: Any]], let first = choices.first else {
            return []
        }

        var events: [CodexStreamEvent] = []
        let delta = (first["delta"] as? [String: Any]) ?? (first["message"] as? [String: Any]) ?? [:]

        if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
           !reasoning.isEmpty {
            accumulatedReasoning += reasoning
            events.append(.reasoningDelta(reasoning))
        }

        if let content = delta["content"] as? String, !content.isEmpty {
            accumulatedText += content
            events.append(.textDelta(content))
        }

        if let tcList = delta["tool_calls"] as? [[String: Any]] {
            for (fallbackIdx, tc) in tcList.enumerated() {
                let idx = (tc["index"] as? Int) ?? fallbackIdx
                var entry = toolCallsByIndex[idx] ?? (id: "", name: "", args: "")
                if let cid = tc["id"] as? String, !cid.isEmpty { entry.id = cid }
                if let fn = tc["function"] as? [String: Any] {
                    if let name = fn["name"] as? String, !name.isEmpty { entry.name += name }
                    if let args = fn["arguments"] as? String, !args.isEmpty { entry.args += args }
                }
                toolCallsByIndex[idx] = entry
            }
        }

        return events
    }
}

/// Pure SSE parser for Anthropic-compatible `/anthropic/v1/messages` streaming (Claude Haiku 5.5, Qwen4 Max, Qwen3.8, MiniMax M3).
final class AnthropicMessagesSSEParser {
    private var currentEventName: String?
    private var dataLines: [String] = []
    private(set) var accumulatedText: String = ""
    private(set) var accumulatedReasoning: String = ""
    private(set) var responseId: String?
    private(set) var sseEventCount: Int = 0

    private var blocksByIndex: [Int: (type: String, id: String, name: String, inputJSON: String)] = [:]

    func feedLine(_ rawLine: String) -> [CodexStreamEvent] {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") { return [] }
        if line.hasPrefix("event:") {
            var prior: [CodexStreamEvent] = []
            if !dataLines.isEmpty { prior = flushEvent() }
            currentEventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return prior
        }
        if line.hasPrefix("data:") {
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            dataLines.append(payload)
            return []
        }
        return []
    }

    func finish() -> CodexTurnResult {
        _ = flushEvent()
        let calls: [CodexFunctionCall] = blocksByIndex.keys.sorted().compactMap { idx in
            guard let blk = blocksByIndex[idx], blk.type == "tool_use", !blk.name.isEmpty else { return nil }
            return CodexFunctionCall(
                callId: blk.id.isEmpty ? "toolu_\(idx)_\(UUID().uuidString.prefix(8))" : blk.id,
                name: blk.name,
                argumentsJSON: blk.inputJSON.isEmpty ? "{}" : blk.inputJSON
            )
        }
        return CodexTurnResult(
            assistantText: accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines),
            reasoningSummary: accumulatedReasoning.trimmingCharacters(in: .whitespacesAndNewlines),
            functionCalls: calls,
            responseId: responseId,
            sseEventCount: sseEventCount
        )
    }

    private func flushEvent() -> [CodexStreamEvent] {
        defer {
            currentEventName = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return [] }
        let payload = dataLines.joined(separator: "\n")
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        sseEventCount += 1
        let eventType = (json["type"] as? String) ?? currentEventName ?? ""
        var events: [CodexStreamEvent] = []

        switch eventType {
        case "message_start":
            if let msg = json["message"] as? [String: Any], let id = msg["id"] as? String {
                responseId = id
            }
        case "content_block_start":
            let idx = (json["index"] as? Int) ?? blocksByIndex.count
            if let block = json["content_block"] as? [String: Any] {
                let btype = (block["type"] as? String) ?? ""
                let bid = (block["id"] as? String) ?? ""
                let bname = (block["name"] as? String) ?? ""
                var initialInput = ""
                if let inputObj = block["input"] as? [String: Any], !inputObj.isEmpty,
                   let serialized = try? JSONSerialization.data(withJSONObject: inputObj),
                   let str = String(data: serialized, encoding: .utf8) {
                    initialInput = str
                }
                blocksByIndex[idx] = (type: btype, id: bid, name: bname, inputJSON: initialInput)
            }
        case "content_block_delta":
            let idx = (json["index"] as? Int) ?? 0
            if let delta = json["delta"] as? [String: Any] {
                let dtype = (delta["type"] as? String) ?? ""
                if dtype == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                    accumulatedText += text
                    events.append(.textDelta(text))
                } else if dtype == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                    accumulatedReasoning += thinking
                    events.append(.reasoningDelta(thinking))
                } else if dtype == "input_json_delta", let partial = delta["partial_json"] as? String {
                    if var blk = blocksByIndex[idx] {
                        blk.inputJSON += partial
                        blocksByIndex[idx] = blk
                    }
                }
            }
        case "message_stop":
            events.append(.completed(responseId: responseId))
        case "error":
            let errObj = json["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? "Ошибка Anthropic-шлюза OpenCode Go"
            events.append(.failed(message: msg))
        default:
            break
        }
        return events
    }
}

/// Pure SSE parser for Google Gemini `/google/v1beta/models/{model}:streamGenerateContent?alt=sse` streaming.
final class GeminiSSEParser {
    private var dataLines: [String] = []
    private(set) var accumulatedText: String = ""
    private(set) var accumulatedReasoning: String = ""
    private(set) var responseId: String?
    private(set) var functionCalls: [CodexFunctionCall] = []
    private(set) var sseEventCount: Int = 0

    func feedLine(_ rawLine: String) -> [CodexStreamEvent] {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix("data:") {
            let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            dataLines.append(payload)
        }
        return []
    }

    func finish() -> CodexTurnResult {
        _ = flushEvent()
        return CodexTurnResult(
            assistantText: accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines),
            reasoningSummary: accumulatedReasoning.trimmingCharacters(in: .whitespacesAndNewlines),
            functionCalls: functionCalls,
            responseId: responseId,
            sseEventCount: sseEventCount
        )
    }

    private func flushEvent() -> [CodexStreamEvent] {
        defer { dataLines.removeAll(keepingCapacity: true) }
        guard !dataLines.isEmpty else { return [] }
        let payload = dataLines.joined(separator: "\n")
        guard let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        sseEventCount += 1

        if let err = json["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "Ошибка Gemini-шлюза OpenCode Go"
            return [.failed(message: msg)]
        }

        if let rid = json["responseId"] as? String { responseId = rid }
        guard let candidates = json["candidates"] as? [[String: Any]],
              let first = candidates.first,
              let content = first["content"] as? [String: Any],
              let parts = content["parts"] as? [[String: Any]] else {
            return []
        }

        var events: [CodexStreamEvent] = []
        for part in parts {
            let isThought = (part["thought"] as? Bool) == true
            if let text = part["text"] as? String, !text.isEmpty {
                if isThought {
                    accumulatedReasoning += text
                    events.append(.reasoningDelta(text))
                } else {
                    accumulatedText += text
                    events.append(.textDelta(text))
                }
            }
            if let fc = part["functionCall"] as? [String: Any],
               let name = fc["name"] as? String, !name.isEmpty {
                let argsObj = (fc["args"] as? [String: Any]) ?? [:]
                let argsData = (try? JSONSerialization.data(withJSONObject: argsObj)) ?? Data("{}".utf8)
                let argsJSON = String(data: argsData, encoding: .utf8) ?? "{}"
                let callId = (fc["id"] as? String) ?? "gem_\(functionCalls.count)_\(UUID().uuidString.prefix(8))"
                let call = CodexFunctionCall(callId: callId, name: name, argumentsJSON: argsJSON)
                functionCalls.append(call)
                events.append(.functionCallCompleted(call))
            }
        }
        return events
    }
}

// MARK: - OpenCode Go Multi-Protocol Client

actor OpenCodeGoClient {
    static let modelsEndpoint = "https://opencode.ai/inference/go/v1/models"
    static let userAgent = "opencode/1.19.4"

    private let authManager: OpenCodeAuthManager
    private let session: URLSession
    private var conversationSessionId: String = "ses_skyhog_\(UUID().uuidString.lowercased())"
    private var lastPrewarmAt: Date = .distantPast

    init(authManager: OpenCodeAuthManager) {
        self.authManager = authManager
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 240
        config.httpMaximumConnectionsPerHost = 4
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Rotates `x-opencode-session` when the user starts a fresh conversation context.
    func resetRoutingSession() {
        conversationSessionId = "ses_skyhog_\(UUID().uuidString.lowercased())"
    }

    func prewarmConnection() async {
        guard Date().timeIntervalSince(lastPrewarmAt) > 20 else { return }
        lastPrewarmAt = Date()
        guard let url = URL(string: Self.modelsEndpoint) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        _ = try? await session.data(for: req)
    }

    // MARK: - Live OpenCode Go Model Catalog

    func fetchAvailableModels() async throws -> [CodexModelInfo] {
        guard let url = URL(string: Self.modelsEndpoint) else {
            return CodexModelInfo.openCodeGoDefaultCatalog
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let auth = await authManager.currentSession() {
            req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return CodexModelInfo.openCodeGoDefaultCatalog
        }
        let parsed = Self.parseModelCatalog(data)
        return parsed.isEmpty ? CodexModelInfo.openCodeGoDefaultCatalog : parsed
    }

    /// Pure, testable parser for `https://opencode.ai/inference/go/v1/models`.
    static func parseModelCatalog(_ data: Data) -> [CodexModelInfo] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["data"] as? [[String: Any]] else {
            return []
        }

        let priorityOrder: [String] = [
            "deepseek-v4.1-flash-fast",
            "kimi-k3.1-pro-fast",
            "deepseek-v4.1-flash",
            "kimi-k3.2-flash",
            "glm-5.4",
            "kimi-k3.1-pro",
            "minimax-m4",
            "qwen4-max",
            "claude-haiku-5-5",
            "gpt-6-luna",
            "grok-4.7",
            "gemini-4-argon",
            "mimo-v2.6-pro",
            "kimi-k3",
            "qwen3.8-max",
            "glm-5.3-flash"
        ]

        var models: [CodexModelInfo] = []
        for item in list {
            guard let rawId = item["id"] as? String, !rawId.isEmpty else { continue }
            let caps = item["capabilities"] as? [String: Any]
            let toolsObj = caps?["tools"] as? [String: Any]
            let supportsTools = (toolsObj?["supported"] as? Bool) ?? false
            guard supportsTools else { continue } // Skip embeddings & tool-less decision models

            guard let apiMap = item["api"] as? [String: Any],
                  let resolved = resolveProtocol(from: apiMap) else {
                continue
            }

            let modalities = (item["modalities"] as? [String: Any])?["input"] as? [String] ?? []
            let supportsImages = modalities.contains(where: { $0.lowercased().contains("image") })
            let reasoningObj = caps?["reasoning"] as? [String: Any]
            let supportsReasoning = (reasoningObj?["supported"] as? Bool) ?? false
            let supportsReasoningToggle = (reasoningObj?["toggle"] as? Bool) ?? false
            let cacheObj = caps?["cache"] as? [String: Any]
            let supportsImplicitCache: Bool = {
                guard let imp = cacheObj?["implicit"] else { return false }
                if let b = imp as? Bool { return b }
                if imp is [String: Any] { return true }
                return false
            }()
            let contextWindow = (item["limit"] as? [String: Any])?["context"] as? Int
            let name = (item["name"] as? String) ?? rawId
            let description = (item["description"] as? String) ?? ""

            models.append(
                CodexModelInfo(
                    slug: "opencode-go/\(rawId)",
                    displayName: name,
                    description: description,
                    contextWindow: contextWindow,
                    supportsImages: supportsImages,
                    provider: .openCodeGo,
                    wireProtocol: resolved.protocolKind,
                    apiBaseURL: resolved.baseURL,
                    supportsTools: supportsTools,
                    supportsReasoning: supportsReasoning,
                    supportsReasoningToggle: supportsReasoningToggle,
                    supportsImplicitCache: supportsImplicitCache
                )
            )
        }

        return models.sorted { lhs, rhs in
            let lIdx = priorityOrder.firstIndex(of: lhs.upstreamModelId) ?? Int.max
            let rIdx = priorityOrder.firstIndex(of: rhs.upstreamModelId) ?? Int.max
            if lIdx != rIdx { return lIdx < rIdx }
            if lhs.supportsImages != rhs.supportsImages { return lhs.supportsImages && !rhs.supportsImages }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    private static func resolveProtocol(from apiMap: [String: Any]) -> (protocolKind: OpenCodeWireProtocol, baseURL: String)? {
        // Prefer OpenAI Chat Completions, then Responses, then Anthropic Messages, then Google GenerateContent.
        let order: [(key: String, kind: OpenCodeWireProtocol)] = [
            ("chat-completions", .openAIChatCompletions),
            ("responses", .openAIResponses),
            ("messages", .anthropicMessages),
            ("generate-content", .googleGenerateContent)
        ]
        for entry in order {
            if let obj = apiMap[entry.key] as? [String: Any] {
                let base = (obj["base_url"] as? String) ?? entry.kind.defaultBaseURL
                return (entry.kind, base)
            }
        }
        return nil
    }

    // MARK: - Streaming Turn Execution

    func streamTurn(
        modelInfo: CodexModelInfo,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        reasoningEffort: ReasoningEffort,
        speedMode: ExecutionSpeedMode = .fastest,
        maxInlineImages: Int = 2,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        var attempt = 0
        var forceRefresh = false

        while attempt < 3 {
            attempt += 1
            let auth = try await authManager.validSession(forceRefresh: forceRefresh)
            forceRefresh = false

            do {
                switch modelInfo.wireProtocol {
                case .openAIChatCompletions:
                    return try await executeOpenAIChatTurn(
                        auth: auth,
                        modelInfo: modelInfo,
                        instructions: instructions,
                        input: input,
                        tools: tools,
                        reasoningEffort: reasoningEffort,
                        speedMode: speedMode,
                        maxInlineImages: maxInlineImages,
                        onEvent: onEvent
                    )
                case .openAIResponses:
                    return try await executeOpenAIResponsesTurn(
                        auth: auth,
                        modelInfo: modelInfo,
                        instructions: instructions,
                        input: input,
                        tools: tools,
                        reasoningEffort: reasoningEffort,
                        maxInlineImages: maxInlineImages,
                        onEvent: onEvent
                    )
                case .anthropicMessages:
                    return try await executeAnthropicTurn(
                        auth: auth,
                        modelInfo: modelInfo,
                        instructions: instructions,
                        input: input,
                        tools: tools,
                        maxInlineImages: maxInlineImages,
                        onEvent: onEvent
                    )
                case .googleGenerateContent:
                    return try await executeGeminiTurn(
                        auth: auth,
                        modelInfo: modelInfo,
                        instructions: instructions,
                        input: input,
                        tools: tools,
                        maxInlineImages: maxInlineImages,
                        onEvent: onEvent
                    )
                }
            } catch CodexAPIError.httpError(let code, _) where code == 401 && attempt == 1 {
                SkyHogLogger.info("HTTP 401 from OpenCode Go — refreshing session from OpenCode CLI.")
                forceRefresh = true
                continue
            } catch CodexAPIError.rateLimited(let retryAfter) where attempt < 3 {
                let delay = min(retryAfter ?? Double(attempt * 2), 6.0)
                SkyHogLogger.info("HTTP 429 from OpenCode Go; retrying in \(delay)s.")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
        }

        throw CodexAPIError.emptyStream
    }

    /// Configures live-verified OpenCode Go reasoning parameters per speed tier.
    /// Live benchmark on `deepseek-v4.1-flash-fast`: `thinking: {type: disabled}` + `reasoning_effort: none`
    /// cuts reasoning_tokens to 0 and cuts allowance usage 4x while maximizing actions/sec!
    static func applySpeedAndReasoningOptions(
        to body: inout [String: Any],
        modelInfo: CodexModelInfo,
        speedMode: ExecutionSpeedMode,
        reasoningEffort: ReasoningEffort
    ) {
        let lowerId = modelInfo.upstreamModelId.lowercased()
        let canToggleThinking = modelInfo.supportsReasoningToggle || lowerId.contains("deepseek-v4.1-flash")

        switch speedMode {
        case .fastest:
            // Live benchmark on opencode-go/deepseek-v4.1-flash-fast:
            // `reasoning_effort: "low"` (~25 reasoning tokens, 1.3-1.4s) is BOTH faster and vastly more accurate
            // for visual spatial grounding than `thinking: disabled` (which caused blind tab clicks & missed targets).
            if modelInfo.supportsReasoning || canToggleThinking {
                body["reasoning_effort"] = "low"
            }
        case .balanced:
            if modelInfo.supportsReasoning {
                body["reasoning_effort"] = (reasoningEffort == .high) ? "high" : "medium"
            }
        case .thorough:
            if modelInfo.supportsReasoning {
                body["reasoning_effort"] = "high"
            }
        }
    }

    // MARK: - Protocol 1: OpenAI Chat Completions

    private func executeOpenAIChatTurn(
        auth: OpenCodeAuthSession,
        modelInfo: CodexModelInfo,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        reasoningEffort: ReasoningEffort,
        speedMode: ExecutionSpeedMode,
        maxInlineImages: Int,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        let base = (modelInfo.apiBaseURL ?? OpenCodeWireProtocol.openAIChatCompletions.defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/chat/completions") else { throw CodexAPIError.invalidURL }

        let imageDetail = (speedMode == .thorough) ? "high" : "auto"
        let messages = Self.buildOpenAIChatMessages(
            instructions: instructions,
            input: input,
            supportsImages: modelInfo.supportsImages,
            maxInlineImages: maxInlineImages,
            preservePrefixCache: modelInfo.supportsImplicitCache,
            imageDetail: imageDetail
        )
        let chatTools: [[String: Any]] = tools.map { schema in
            [
                "type": "function",
                "function": [
                    "name": schema["name"] ?? "",
                    "description": schema["description"] ?? "",
                    "parameters": schema["parameters"] ?? ["type": "object", "properties": [:]]
                ]
            ]
        }

        var body: [String: Any] = [
            "model": modelInfo.upstreamModelId,
            "messages": messages,
            "stream": true,
            "stream_options": ["include_usage": true]
        ]
        Self.applySpeedAndReasoningOptions(
            to: &body,
            modelInfo: modelInfo,
            speedMode: speedMode,
            reasoningEffort: reasoningEffort
        )
        if !chatTools.isEmpty {
            body["tools"] = chatTools
            body["tool_choice"] = "auto"
            body["parallel_tool_calls"] = false
        }

        var request = makeBaseRequest(url: url, auth: auth)
        request.httpBody = try Self.serializeDeterministicJSON(body)
        SkyHogLogger.info("POST opencode-go/chat/completions model=\(modelInfo.upstreamModelId) speed=\(speedMode.rawValue) msgs=\(messages.count)")

        let bytes = try await performStreamingRequest(request, modelLabel: modelInfo.slug)
        let splitter = SSEByteLineSplitter()
        let parser = OpenAIChatSSEParser()
        var failureMessage: String?

        for try await byte in bytes {
            try Task.checkCancellation()
            if let line = splitter.appendByte(byte) {
                for event in parser.feedLine(line) {
                    if case .failed(let msg) = event { failureMessage = msg }
                    await onEvent(event)
                }
            }
        }
        if let rem = splitter.flushRemainder() {
            for event in parser.feedLine(rem) {
                if case .failed(let msg) = event { failureMessage = msg }
                await onEvent(event)
            }
        }
        if let failureMessage { throw CodexAPIError.streamFailed(failureMessage) }
        let res = parser.finish()
        SkyHogLogger.info("Turn done opencode-go model=\(modelInfo.upstreamModelId) sse=\(res.sseEventCount) calls=\(res.functionCalls.map(\.name)) prompt=\(res.promptTokens) cached=\(res.cachedTokens) reason=\(res.reasoningTokens) textLen=\(res.assistantText.count)")
        return res
    }

    // MARK: - Protocol 2: OpenAI Responses

    private func executeOpenAIResponsesTurn(
        auth: OpenCodeAuthSession,
        modelInfo: CodexModelInfo,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        reasoningEffort: ReasoningEffort,
        maxInlineImages: Int,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        let base = (modelInfo.apiBaseURL ?? OpenCodeWireProtocol.openAIResponses.defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/responses") else { throw CodexAPIError.invalidURL }

        let effectiveMaxImages = modelInfo.supportsImages ? maxInlineImages : 0
        let imageIndices = input.enumerated().compactMap { $0.element.containsImage ? $0.offset : nil }
        let keepImageIndices = Set(imageIndices.suffix(effectiveMaxImages))

        let serializedInput: [[String: Any]] = input.enumerated().map { idx, item in
            let strip = item.containsImage && !keepImageIndices.contains(idx)
            return item.toJSON(stripImages: strip)
        }

        var body: [String: Any] = [
            "model": modelInfo.upstreamModelId,
            "store": false,
            "stream": true,
            "instructions": instructions,
            "input": serializedInput
        ]
        if modelInfo.supportsReasoning {
            body["reasoning"] = ["effort": reasoningEffort.rawValue]
        }
        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = "auto"
            body["parallel_tool_calls"] = false
        }

        var request = makeBaseRequest(url: url, auth: auth)
        request.httpBody = try Self.serializeDeterministicJSON(body)
        SkyHogLogger.info("POST opencode-go/responses model=\(modelInfo.upstreamModelId) items=\(serializedInput.count)")

        let bytes = try await performStreamingRequest(request, modelLabel: modelInfo.slug)
        let splitter = SSEByteLineSplitter()
        let parser = CodexSSEParser()
        var failureMessage: String?

        for try await byte in bytes {
            try Task.checkCancellation()
            if let line = splitter.appendByte(byte) {
                for event in parser.feedLine(line) {
                    if case .failed(let msg) = event { failureMessage = msg }
                    await onEvent(event)
                }
            }
        }
        if let rem = splitter.flushRemainder() {
            for event in parser.feedLine(rem) {
                if case .failed(let msg) = event { failureMessage = msg }
                await onEvent(event)
            }
        }
        if let failureMessage { throw CodexAPIError.streamFailed(failureMessage) }
        let res = parser.finish()
        SkyHogLogger.info("Turn done opencode-go model=\(modelInfo.upstreamModelId) sseEvents=\(res.sseEventCount) calls=\(res.functionCalls.map(\.name)) textLen=\(res.assistantText.count)")
        return res
    }

    // MARK: - Protocol 3: Anthropic Messages

    private func executeAnthropicTurn(
        auth: OpenCodeAuthSession,
        modelInfo: CodexModelInfo,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        maxInlineImages: Int,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        let base = (modelInfo.apiBaseURL ?? OpenCodeWireProtocol.anthropicMessages.defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/messages") else { throw CodexAPIError.invalidURL }

        let messages = Self.buildAnthropicMessages(
            input: input,
            supportsImages: modelInfo.supportsImages,
            maxInlineImages: maxInlineImages
        )
        let anthropicTools: [[String: Any]] = tools.map { schema in
            [
                "name": schema["name"] ?? "",
                "description": schema["description"] ?? "",
                "input_schema": schema["parameters"] ?? ["type": "object", "properties": [:]]
            ]
        }

        var body: [String: Any] = [
            "model": modelInfo.upstreamModelId,
            "max_tokens": 4096,
            "system": instructions,
            "messages": messages,
            "stream": true
        ]
        if !anthropicTools.isEmpty {
            body["tools"] = anthropicTools
        }

        var request = makeBaseRequest(url: url, auth: auth)
        request.setValue(auth.accessToken, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.httpBody = try Self.serializeDeterministicJSON(body)
        SkyHogLogger.info("POST opencode-go/anthropic/messages model=\(modelInfo.upstreamModelId) msgs=\(messages.count)")

        let bytes = try await performStreamingRequest(request, modelLabel: modelInfo.slug)
        let splitter = SSEByteLineSplitter()
        let parser = AnthropicMessagesSSEParser()
        var failureMessage: String?

        for try await byte in bytes {
            try Task.checkCancellation()
            if let line = splitter.appendByte(byte) {
                for event in parser.feedLine(line) {
                    if case .failed(let msg) = event { failureMessage = msg }
                    await onEvent(event)
                }
            }
        }
        if let rem = splitter.flushRemainder() {
            for event in parser.feedLine(rem) {
                if case .failed(let msg) = event { failureMessage = msg }
                await onEvent(event)
            }
        }
        if let failureMessage { throw CodexAPIError.streamFailed(failureMessage) }
        let res = parser.finish()
        SkyHogLogger.info("Turn done opencode-go model=\(modelInfo.upstreamModelId) sseEvents=\(res.sseEventCount) calls=\(res.functionCalls.map(\.name)) textLen=\(res.assistantText.count)")
        return res
    }

    // MARK: - Protocol 4: Google Gemini GenerateContent SSE

    private func executeGeminiTurn(
        auth: OpenCodeAuthSession,
        modelInfo: CodexModelInfo,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        maxInlineImages: Int,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        let base = (modelInfo.apiBaseURL ?? OpenCodeWireProtocol.googleGenerateContent.defaultBaseURL)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(base)/models/\(modelInfo.upstreamModelId):streamGenerateContent?alt=sse") else {
            throw CodexAPIError.invalidURL
        }

        let contents = Self.buildGeminiContents(
            input: input,
            supportsImages: modelInfo.supportsImages,
            maxInlineImages: maxInlineImages
        )
        let declarations: [[String: Any]] = tools.map { schema in
            [
                "name": schema["name"] ?? "",
                "description": schema["description"] ?? "",
                "parameters": Self.sanitizeSchemaForGemini(schema["parameters"] as? [String: Any] ?? [:])
            ]
        }

        var body: [String: Any] = [
            "systemInstruction": ["parts": [["text": instructions]]],
            "contents": contents
        ]
        if !declarations.isEmpty {
            body["tools"] = [["functionDeclarations": declarations]]
        }

        var request = makeBaseRequest(url: url, auth: auth)
        request.setValue(auth.accessToken, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = try Self.serializeDeterministicJSON(body)
        SkyHogLogger.info("POST opencode-go/google/streamGenerateContent model=\(modelInfo.upstreamModelId) contents=\(contents.count)")

        let bytes = try await performStreamingRequest(request, modelLabel: modelInfo.slug)
        let splitter = SSEByteLineSplitter()
        let parser = GeminiSSEParser()
        var failureMessage: String?

        for try await byte in bytes {
            try Task.checkCancellation()
            if let line = splitter.appendByte(byte) {
                for event in parser.feedLine(line) {
                    if case .failed(let msg) = event { failureMessage = msg }
                    await onEvent(event)
                }
            }
        }
        if let rem = splitter.flushRemainder() {
            for event in parser.feedLine(rem) {
                if case .failed(let msg) = event { failureMessage = msg }
                await onEvent(event)
            }
        }
        if let failureMessage { throw CodexAPIError.streamFailed(failureMessage) }
        let res = parser.finish()
        SkyHogLogger.info("Turn done opencode-go model=\(modelInfo.upstreamModelId) sseEvents=\(res.sseEventCount) calls=\(res.functionCalls.map(\.name)) textLen=\(res.assistantText.count)")
        return res
    }

    // MARK: - HTTP & Header Helpers

    private func makeBaseRequest(url: URL, auth: OpenCodeAuthSession) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        // Mandatory OpenCode Go routing & prompt-cache affinity headers
        req.setValue(conversationSessionId, forHTTPHeaderField: "x-opencode-session")
        req.setValue("req_skyhog_\(UUID().uuidString.lowercased())", forHTTPHeaderField: "x-opencode-request")
        req.setValue("cli", forHTTPHeaderField: "x-opencode-client")
        return req
    }

    private func performStreamingRequest(_ request: URLRequest, modelLabel: String) async throws -> URLSession.AsyncBytes {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CodexAPIError.emptyStream
        }
        if http.statusCode == 429 {
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            throw CodexAPIError.rateLimited(retryAfterSeconds: retryAfter)
        }
        if !(200...299).contains(http.statusCode) {
            var errorBytes: [UInt8] = []
            for try await b in bytes {
                errorBytes.append(b)
                if errorBytes.count >= 2048 { break }
            }
            let errorBody = String(decoding: errorBytes, as: UTF8.self)
            let readable = Self.extractErrorMessage(from: errorBody)
            SkyHogLogger.error("OpenCode Go HTTP \(http.statusCode) model=\(modelLabel): \(readable)")
            throw CodexAPIError.httpError(statusCode: http.statusCode, message: readable)
        }
        return bytes
    }

    private static func extractErrorMessage(from body: String) -> String {
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                return msg
            }
            if let msg = json["message"] as? String { return msg }
            if let detail = json["detail"] as? String { return detail }
        }
        return body.isEmpty ? "Неизвестная ошибка OpenCode Go" : String(body.prefix(240))
    }

    // MARK: - Wire Format Converters (Pure & Testable)

    /// Deterministic sorted-keys JSON serializer so DeepSeek / OpenCode Go `cache.implicit` KV-cache prefixes
    /// remain 100% byte-identical across turns (Swift `Dictionary` key iteration order is otherwise randomized!).
    static func serializeDeterministicJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    /// Computes which image indices to keep.
    /// When `preservePrefixCache` is true (models with `cache.implicit`, e.g. DeepSeek V4.1 Flash Fast),
    /// uses epoch-based compaction (epoch = 6 screenshots) instead of sliding window eviction on every turn,
    /// keeping the JSON prefix byte-identical across turns 1..6, 7..12, etc. for maximum KV-cache hits!
    static func computeKeepImageIndices(
        imageIndices: [Int],
        maxInlineImages: Int,
        preservePrefixCache: Bool
    ) -> Set<Int> {
        guard maxInlineImages > 0, !imageIndices.isEmpty else { return [] }
        if !preservePrefixCache {
            return Set(imageIndices.suffix(maxInlineImages))
        }
        let epochSize = max(6, maxInlineImages + 4)
        if imageIndices.count <= epochSize {
            return Set(imageIndices)
        }
        // Keep the start of the current epoch through the latest frame so prefix stays immutable within each epoch.
        let epochStart = ((imageIndices.count - 1) / epochSize) * epochSize
        return Set(imageIndices[epochStart...])
    }

    static func buildOpenAIChatMessages(
        instructions: String,
        input: [CodexInputItem],
        supportsImages: Bool,
        maxInlineImages: Int,
        preservePrefixCache: Bool = false,
        imageDetail: String = "high"
    ) -> [[String: Any]] {
        let keepCount = supportsImages ? maxInlineImages : 0
        let imageIndices = input.enumerated().compactMap { $0.element.containsImage ? $0.offset : nil }
        let keepImageIndices = computeKeepImageIndices(
            imageIndices: imageIndices,
            maxInlineImages: keepCount,
            preservePrefixCache: preservePrefixCache
        )

        var messages: [[String: Any]] = [
            ["role": "system", "content": instructions]
        ]

        var idx = 0
        while idx < input.count {
            let item = input[idx]
            let strip = item.containsImage && !keepImageIndices.contains(idx)

            switch item {
            case .userMessage(let parts):
                let hasKeptImage = !strip && parts.contains(where: { if case .inputImage = $0 { return true }; return false })
                if hasKeptImage {
                    var contentArr: [[String: Any]] = []
                    for p in parts {
                        switch p {
                        case .inputText(let t), .outputText(let t):
                            contentArr.append(["type": "text", "text": t])
                        case .inputImage(let dataURL, _):
                            contentArr.append([
                                "type": "image_url",
                                "image_url": ["url": dataURL, "detail": imageDetail]
                            ])
                        }
                    }
                    messages.append(["role": "user", "content": contentArr])
                } else {
                    let joined = parts.compactMap { p -> String? in
                        switch p {
                        case .inputText(let t), .outputText(let t): return t
                        case .inputImage: return supportsImages ? "[Предыдущий скриншот сжат]" : "[Текстовая модель — ориентируйся на AX-дерево элементов]"
                        }
                    }.joined(separator: "\n")
                    messages.append(["role": "user", "content": joined])
                }
                idx += 1

            case .assistantMessage(let text):
                // Coalesce immediately following functionCall items into the same assistant message `tool_calls`.
                var toolCalls: [[String: Any]] = []
                var look = idx + 1
                while look < input.count, case .functionCall(let callId, let name, let args) = input[look] {
                    toolCalls.append([
                        "id": callId,
                        "type": "function",
                        "function": ["name": name, "arguments": args]
                    ])
                    look += 1
                }
                var msg: [String: Any] = ["role": "assistant", "content": text]
                if !toolCalls.isEmpty {
                    msg["tool_calls"] = toolCalls
                }
                messages.append(msg)
                idx = look

            case .functionCall:
                var toolCalls: [[String: Any]] = []
                var look = idx
                while look < input.count, case .functionCall(let callId, let name, let args) = input[look] {
                    toolCalls.append([
                        "id": callId,
                        "type": "function",
                        "function": ["name": name, "arguments": args]
                    ])
                    look += 1
                }
                messages.append([
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": toolCalls
                ])
                idx = look

            case .functionCallOutput(let callId, let outputText, let imageDataURL, let stepTag):
                // OpenAI Chat Completions requires `role: "tool"` content to be a String.
                let toolText: String = {
                    if imageDataURL != nil && strip {
                        return "\(outputText)\n[Скриншот шага #\(stepTag) опущен]"
                    }
                    return outputText
                }()
                messages.append([
                    "role": "tool",
                    "tool_call_id": callId,
                    "content": toolText
                ])
                // Attach live screenshot cleanly as a follow-up user vision observation right after the tool result.
                if let img = imageDataURL, !strip {
                    messages.append([
                        "role": "user",
                        "content": [
                            ["type": "text", "text": "Updated live screenshot after step #\(stepTag):"],
                            ["type": "image_url", "image_url": ["url": img, "detail": imageDetail]]
                        ]
                    ])
                }
                idx += 1
            }
        }

        return messages
    }

    static func buildAnthropicMessages(
        input: [CodexInputItem],
        supportsImages: Bool,
        maxInlineImages: Int
    ) -> [[String: Any]] {
        let keepCount = supportsImages ? maxInlineImages : 0
        let imageIndices = input.enumerated().compactMap { $0.element.containsImage ? $0.offset : nil }
        let keepImageIndices = Set(imageIndices.suffix(keepCount))

        var rawMessages: [(role: String, blocks: [[String: Any]])] = []

        for (idx, item) in input.enumerated() {
            let strip = item.containsImage && !keepImageIndices.contains(idx)

            switch item {
            case .userMessage(let parts):
                var blocks: [[String: Any]] = []
                for p in parts {
                    switch p {
                    case .inputText(let t), .outputText(let t):
                        if !t.isEmpty { blocks.append(["type": "text", "text": t]) }
                    case .inputImage(let dataURL, _):
                        if !strip, let parsed = splitDataURL(dataURL) {
                            blocks.append([
                                "type": "image",
                                "source": [
                                    "type": "base64",
                                    "media_type": parsed.mimeType,
                                    "data": parsed.base64
                                ]
                            ])
                        } else {
                            blocks.append(["type": "text", "text": "[Предыдущий скриншот сжат]"])
                        }
                    }
                }
                if !blocks.isEmpty { rawMessages.append(("user", blocks)) }

            case .assistantMessage(let text):
                if !text.isEmpty {
                    rawMessages.append(("assistant", [["type": "text", "text": text]]))
                }

            case .functionCall(let callId, let name, let args):
                let inputObj: [String: Any] = (args.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }) ?? [:]
                rawMessages.append(("assistant", [[
                    "type": "tool_use",
                    "id": callId,
                    "name": name,
                    "input": inputObj
                ]]))

            case .functionCallOutput(let callId, let outputText, let imageDataURL, let stepTag):
                var contentBlocks: [[String: Any]] = [["type": "text", "text": outputText]]
                if let img = imageDataURL, !strip, let parsed = splitDataURL(img) {
                    contentBlocks.append([
                        "type": "image",
                        "source": [
                            "type": "base64",
                            "media_type": parsed.mimeType,
                            "data": parsed.base64
                        ]
                    ])
                } else if imageDataURL != nil && strip {
                    contentBlocks[0] = ["type": "text", "text": "\(outputText)\n[Скриншот шага #\(stepTag) опущен]"]
                }
                rawMessages.append(("user", [[
                    "type": "tool_result",
                    "tool_use_id": callId,
                    "content": contentBlocks
                ]]))
            }
        }

        // Merge consecutive messages of the same role to satisfy Anthropic's strict alternating rule.
        var merged: [[String: Any]] = []
        for entry in rawMessages {
            if var last = merged.last, (last["role"] as? String) == entry.role,
               var prevBlocks = last["content"] as? [[String: Any]] {
                prevBlocks.append(contentsOf: entry.blocks)
                last["content"] = prevBlocks
                merged[merged.count - 1] = last
            } else {
                merged.append(["role": entry.role, "content": entry.blocks])
            }
        }
        return merged
    }

    static func buildGeminiContents(
        input: [CodexInputItem],
        supportsImages: Bool,
        maxInlineImages: Int
    ) -> [[String: Any]] {
        let keepCount = supportsImages ? maxInlineImages : 0
        let imageIndices = input.enumerated().compactMap { $0.element.containsImage ? $0.offset : nil }
        let keepImageIndices = Set(imageIndices.suffix(keepCount))

        var callNamesById: [String: String] = [:]
        var contents: [[String: Any]] = []

        func appendContent(role: String, parts: [[String: Any]]) {
            guard !parts.isEmpty else { return }
            if var last = contents.last, (last["role"] as? String) == role,
               var prevParts = last["parts"] as? [[String: Any]] {
                prevParts.append(contentsOf: parts)
                last["parts"] = prevParts
                contents[contents.count - 1] = last
            } else {
                contents.append(["role": role, "parts": parts])
            }
        }

        for (idx, item) in input.enumerated() {
            let strip = item.containsImage && !keepImageIndices.contains(idx)
            switch item {
            case .userMessage(let parts):
                var gParts: [[String: Any]] = []
                for p in parts {
                    switch p {
                    case .inputText(let t), .outputText(let t):
                        if !t.isEmpty { gParts.append(["text": t]) }
                    case .inputImage(let dataURL, _):
                        if !strip, let parsed = splitDataURL(dataURL) {
                            gParts.append(["inlineData": ["mimeType": parsed.mimeType, "data": parsed.base64]])
                        } else {
                            gParts.append(["text": "[Предыдущий скриншот сжат]"])
                        }
                    }
                }
                appendContent(role: "user", parts: gParts)

            case .assistantMessage(let text):
                if !text.isEmpty { appendContent(role: "model", parts: [["text": text]]) }

            case .functionCall(let callId, let name, let args):
                callNamesById[callId] = name
                let argsObj: [String: Any] = (args.data(using: .utf8).flatMap {
                    try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
                }) ?? [:]
                appendContent(role: "model", parts: [["functionCall": ["name": name, "args": argsObj]]])

            case .functionCallOutput(let callId, let outputText, let imageDataURL, let stepTag):
                let fnName = callNamesById[callId] ?? "tool_action"
                var gParts: [[String: Any]] = [[
                    "functionResponse": [
                        "name": fnName,
                        "response": ["result": outputText]
                    ]
                ]]
                if let img = imageDataURL, !strip, let parsed = splitDataURL(img) {
                    gParts.append(["text": "Updated live screenshot after step #\(stepTag):"])
                    gParts.append(["inlineData": ["mimeType": parsed.mimeType, "data": parsed.base64]])
                }
                appendContent(role: "user", parts: gParts)
            }
        }

        return contents
    }

    private static func splitDataURL(_ dataURL: String) -> (mimeType: String, base64: String)? {
        guard dataURL.hasPrefix("data:"),
              let commaIdx = dataURL.firstIndex(of: ",") else { return nil }
        let meta = String(dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<commaIdx])
        let mime = meta.components(separatedBy: ";").first ?? "image/jpeg"
        let b64 = String(dataURL[dataURL.index(after: commaIdx)...])
        guard !b64.isEmpty else { return nil }
        return (mime, b64)
    }

    /// Removes `additionalProperties` (rejected by strict Gemini functionDeclaration schema validators).
    private static func sanitizeSchemaForGemini(_ schema: [String: Any]) -> [String: Any] {
        var cleaned: [String: Any] = [:]
        for (k, v) in schema where k != "additionalProperties" {
            if let dict = v as? [String: Any] {
                cleaned[k] = sanitizeSchemaForGemini(dict)
            } else {
                cleaned[k] = v
            }
        }
        return cleaned
    }
}
