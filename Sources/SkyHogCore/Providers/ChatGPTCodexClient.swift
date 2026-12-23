import Foundation

enum CodexAPIError: LocalizedError {
    case httpError(statusCode: Int, message: String)
    case rateLimited(retryAfterSeconds: Double?)
    case emptyStream
    case streamFailed(String)
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .httpError(let code, let message):
            return "ChatGPT вернул ошибку HTTP \(code): \(message)"
        case .rateLimited:
            return "Достигнут лимит запросов ChatGPT Plus. Попробуйте чуть позже или переключите модель."
        case .emptyStream:
            return "Пустой ответ от сервера ChatGPT."
        case .streamFailed(let msg):
            return "Ошибка потока ChatGPT: \(msg)"
        case .invalidURL:
            return "Некорректный адрес эндпоинта ChatGPT."
        }
    }
}

/// Byte-accurate line splitter for SSE streams.
/// Unlike Foundation's `AsyncLineSequence` (`bytes.lines`), this PRESERVES empty lines (`\n\n` / `\r\n\r\n`)
/// which are mandatory SSE event delimiters!
final class SSEByteLineSplitter {
    private var buffer: [UInt8] = []

    func appendByte(_ byte: UInt8) -> String? {
        if byte == 0x0A { // '\n'
            if buffer.last == 0x0D { // strip '\r'
                buffer.removeLast()
            }
            let line = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll(keepingCapacity: true)
            return line
        }
        buffer.append(byte)
        return nil
    }

    func flushRemainder() -> String? {
        guard !buffer.isEmpty else { return nil }
        if buffer.last == 0x0D { buffer.removeLast() }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: false)
        return line
    }
}

/// Pure, testable Server-Sent Events parser for `chatgpt.com/backend-api/codex/responses`.
final class CodexSSEParser {
    private var currentEventName: String?
    private var dataLines: [String] = []

    private(set) var accumulatedText: String = ""
    private(set) var accumulatedReasoning: String = ""
    private(set) var responseId: String?
    private(set) var functionCalls: [CodexFunctionCall] = []
    private(set) var sseEventCount: Int = 0

    private var pendingCallsByItemId: [String: (callId: String, name: String, args: String)] = [:]
    private var emittedCallIds: Set<String> = []

    /// Feeds one line (without `\r` or `\n`). Returns any parsed stream events.
    func feedLine(_ rawLine: String) -> [CodexStreamEvent] {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))

        if line.isEmpty {
            return flushEvent()
        }
        if line.hasPrefix(":") {
            // Keepalive comment line
            return []
        }
        if line.hasPrefix("event:") {
            // Resilient flush if a previous event lacked a blank delimiter line
            var prior: [CodexStreamEvent] = []
            if !dataLines.isEmpty {
                prior = flushEvent()
            }
            currentEventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
            return prior
        }
        if line.hasPrefix("data:") {
            var prior: [CodexStreamEvent] = []
            // If buffered data is already a complete JSON object, flush it before starting a new JSON line.
            if !dataLines.isEmpty {
                let candidate = dataLines.joined(separator: "\n")
                if let candidateData = candidate.data(using: .utf8),
                   (try? JSONSerialization.jsonObject(with: candidateData)) != nil {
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

        // Flush any remaining pending function calls that didn't emit output_item.done.
        for (_, pending) in pendingCallsByItemId where !emittedCallIds.contains(pending.callId) {
            emittedCallIds.insert(pending.callId)
            functionCalls.append(
                CodexFunctionCall(
                    callId: pending.callId,
                    name: pending.name,
                    argumentsJSON: pending.args.isEmpty ? "{}" : pending.args
                )
            )
        }

        return CodexTurnResult(
            assistantText: accumulatedText.trimmingCharacters(in: .whitespacesAndNewlines),
            reasoningSummary: accumulatedReasoning.trimmingCharacters(in: .whitespacesAndNewlines),
            functionCalls: functionCalls,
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
        let payloadString = dataLines.joined(separator: "\n")
        if payloadString == "[DONE]" {
            sseEventCount += 1
            return [.completed(responseId: responseId)]
        }

        guard let data = payloadString.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }

        sseEventCount += 1
        let eventType = (json["type"] as? String) ?? currentEventName ?? ""
        var events: [CodexStreamEvent] = []

        switch eventType {
        case "response.created", "response.in_progress":
            if let resp = json["response"] as? [String: Any], let id = resp["id"] as? String {
                responseId = id
            }

        case "response.reasoning_summary_text.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                accumulatedReasoning += delta
                events.append(.reasoningDelta(delta))
            }

        case "response.output_text.delta":
            if let delta = json["delta"] as? String, !delta.isEmpty {
                accumulatedText += delta
                events.append(.textDelta(delta))
            }

        case "response.output_text.done":
            if accumulatedText.isEmpty, let text = json["text"] as? String, !text.isEmpty {
                accumulatedText = text
                events.append(.textDelta(text))
            }

        case "response.output_item.added":
            if let item = json["item"] as? [String: Any],
               (item["type"] as? String) == "function_call" {
                let itemId = (item["id"] as? String) ?? (item["call_id"] as? String) ?? UUID().uuidString
                let callId = (item["call_id"] as? String) ?? itemId
                let name = (item["name"] as? String) ?? ""
                let args = (item["arguments"] as? String) ?? ""
                pendingCallsByItemId[itemId] = (callId: callId, name: name, args: args)
            }

        case "response.function_call_arguments.delta":
            let itemId = (json["item_id"] as? String) ?? ""
            let delta = (json["delta"] as? String) ?? ""
            if var existing = pendingCallsByItemId[itemId] {
                existing.args += delta
                pendingCallsByItemId[itemId] = existing
            }

        case "response.function_call_arguments.done":
            let itemId = (json["item_id"] as? String) ?? ""
            let args = (json["arguments"] as? String) ?? ""
            if var existing = pendingCallsByItemId[itemId] {
                if !args.isEmpty { existing.args = args }
                pendingCallsByItemId[itemId] = existing
            }

        case "response.output_item.done":
            if let item = json["item"] as? [String: Any] {
                let itemType = item["type"] as? String
                if itemType == "function_call" {
                    let itemId = (item["id"] as? String) ?? ""
                    let pending = pendingCallsByItemId[itemId]
                    let callId = (item["call_id"] as? String) ?? pending?.callId ?? UUID().uuidString
                    let name = (item["name"] as? String) ?? pending?.name ?? ""
                    let args = (item["arguments"] as? String) ?? pending?.args ?? "{}"
                    if !name.isEmpty && !emittedCallIds.contains(callId) {
                        emittedCallIds.insert(callId)
                        let call = CodexFunctionCall(
                            callId: callId,
                            name: name,
                            argumentsJSON: args.isEmpty ? "{}" : args
                        )
                        functionCalls.append(call)
                        events.append(.functionCallCompleted(call))
                    }
                    pendingCallsByItemId.removeValue(forKey: itemId)
                } else if itemType == "message", accumulatedText.isEmpty,
                          let content = item["content"] as? [[String: Any]] {
                    let joined = content.compactMap { part -> String? in
                        guard (part["type"] as? String) == "output_text" else { return nil }
                        return part["text"] as? String
                    }.joined()
                    if !joined.isEmpty {
                        accumulatedText = joined
                        events.append(.textDelta(joined))
                    }
                }
            }

        case "response.completed":
            if let resp = json["response"] as? [String: Any] {
                if let id = resp["id"] as? String { responseId = id }
                // Backfill outputs if server sent complete response in terminal event.
                if let output = resp["output"] as? [[String: Any]] {
                    for item in output {
                        if (item["type"] as? String) == "function_call",
                           let name = item["name"] as? String, !name.isEmpty {
                            let callId = (item["call_id"] as? String) ?? (item["id"] as? String) ?? UUID().uuidString
                            if !emittedCallIds.contains(callId) {
                                emittedCallIds.insert(callId)
                                let args = (item["arguments"] as? String) ?? "{}"
                                let call = CodexFunctionCall(callId: callId, name: name, argumentsJSON: args)
                                functionCalls.append(call)
                                events.append(.functionCallCompleted(call))
                            }
                        } else if (item["type"] as? String) == "message", accumulatedText.isEmpty,
                                  let content = item["content"] as? [[String: Any]] {
                            let joined = content.compactMap { $0["text"] as? String }.joined()
                            if !joined.isEmpty {
                                accumulatedText = joined
                                events.append(.textDelta(joined))
                            }
                        }
                    }
                }
            }
            events.append(.completed(responseId: responseId))

        case "response.failed":
            let errObj = (json["response"] as? [String: Any])?["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? "Запрос отклонён сервером ChatGPT."
            events.append(.failed(message: msg))

        case "error":
            let errObj = json["error"] as? [String: Any]
            let msg = (errObj?["message"] as? String) ?? (json["message"] as? String) ?? "Неизвестная ошибка потока"
            events.append(.failed(message: msg))

        default:
            break
        }

        return events
    }
}

/// Authenticated client for ChatGPT Plus subscription backend (`chatgpt.com/backend-api/codex`).
actor ChatGPTCodexClient {
    static let responsesEndpoint = "https://chatgpt.com/backend-api/codex/responses"
    static let modelsEndpoint = "https://chatgpt.com/backend-api/codex/models?client_version=0.178.0"
    static let clientVersion = "0.178.0"

    private let authManager: ChatGPTAuthManager
    private let session: URLSession
    private var lastPrewarmAt: Date = .distantPast

    init(authManager: ChatGPTAuthManager) {
        self.authManager = authManager
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 240
        config.httpMaximumConnectionsPerHost = 4
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
    }

    /// Pre-warms TCP + TLS connection to `chatgpt.com` while the user is holding `⌥Space` and speaking,
    /// hiding 150-350ms of connection setup latency before the prompt is even transcribed.
    func prewarmConnection() async {
        guard Date().timeIntervalSince(lastPrewarmAt) > 20 else { return }
        lastPrewarmAt = Date()
        guard let url = URL(string: "https://chatgpt.com/robots.txt") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 4
        _ = try? await session.data(for: req)
    }

    // MARK: - Live Model Discovery

    func fetchAvailableModels() async throws -> [CodexModelInfo] {
        let auth = try await authManager.validSession()
        guard let url = URL(string: Self.modelsEndpoint) else {
            throw CodexAPIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        applyCodexHeaders(to: &request, auth: auth, acceptSSE: false)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            return CodexModelInfo.defaultCatalog
        }

        if http.statusCode == 401 {
            let refreshed = try await authManager.validSession(forceRefresh: true)
            applyCodexHeaders(to: &request, auth: refreshed, acceptSSE: false)
            let (retryData, retryResponse) = try await session.data(for: request)
            guard let retryHttp = retryResponse as? HTTPURLResponse,
                  (200...299).contains(retryHttp.statusCode) else {
                return CodexModelInfo.defaultCatalog
            }
            return parseModelList(retryData)
        }

        guard (200...299).contains(http.statusCode) else {
            return CodexModelInfo.defaultCatalog
        }
        return parseModelList(data)
    }

    private func parseModelList(_ data: Data) -> [CodexModelInfo] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = root["models"] as? [[String: Any]] else {
            return CodexModelInfo.defaultCatalog
        }

        var parsed: [CodexModelInfo] = []
        for item in list {
            guard let slug = item["slug"] as? String, !slug.isEmpty else { continue }
            let visibility = (item["visibility"] as? String) ?? "list"
            if visibility == "hide" { continue }

            let displayName = (item["display_name"] as? String) ?? slug
            let description = (item["description"] as? String) ?? ""
            let contextWindow = (item["max_context_window"] as? Int) ?? (item["context_window"] as? Int)
            let modalities = (item["input_modalities"] as? [String]) ?? ["text", "image"]
            let supportsImages = modalities.contains(where: { $0.contains("image") })

            parsed.append(
                CodexModelInfo(
                    slug: slug,
                    displayName: displayName,
                    description: description,
                    contextWindow: contextWindow,
                    supportsImages: supportsImages
                )
            )
        }

        return parsed.isEmpty ? CodexModelInfo.defaultCatalog : parsed
    }

    // MARK: - Streaming Responses Turn

    func streamTurn(
        model: String,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        reasoningEffort: ReasoningEffort,
        maxInlineImages: Int = 2,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        var attempt = 0
        var forceRefresh = false
        var includeReasoning = true

        while attempt < 3 {
            attempt += 1
            let auth = try await authManager.validSession(forceRefresh: forceRefresh)
            forceRefresh = false

            do {
                return try await executeStreamRequest(
                    auth: auth,
                    model: model,
                    instructions: instructions,
                    input: input,
                    tools: tools,
                    reasoningEffort: includeReasoning ? reasoningEffort : nil,
                    maxInlineImages: maxInlineImages,
                    onEvent: onEvent
                )
            } catch CodexAPIError.httpError(let code, _) where code == 401 && attempt == 1 {
                SkyHogLogger.info("HTTP 401 from codex/responses — forcing OAuth token refresh.")
                forceRefresh = true
                continue
            } catch CodexAPIError.httpError(let code, let msg) where code == 400 && includeReasoning && msg.lowercased().contains("reasoning") {
                SkyHogLogger.info("Model \(model) rejected reasoning field (\(msg)); retrying without reasoning.")
                includeReasoning = false
                continue
            } catch CodexAPIError.rateLimited(let retryAfter) where attempt < 3 {
                let delay = min(retryAfter ?? Double(attempt * 2), 6.0)
                SkyHogLogger.info("HTTP 429 rate limited; retrying in \(delay)s.")
                try await Task.sleep(for: .seconds(delay))
                continue
            }
        }

        throw CodexAPIError.emptyStream
    }

    private func executeStreamRequest(
        auth: CodexAuthSession,
        model: String,
        instructions: String,
        input: [CodexInputItem],
        tools: [[String: Any]],
        reasoningEffort: ReasoningEffort?,
        maxInlineImages: Int,
        onEvent: @escaping @Sendable (CodexStreamEvent) async -> Void
    ) async throws -> CodexTurnResult {
        guard let url = URL(string: Self.responsesEndpoint) else {
            throw CodexAPIError.invalidURL
        }

        // Compress older screenshots while keeping the most recent `maxInlineImages`.
        let imageIndices = input.enumerated().compactMap { $0.element.containsImage ? $0.offset : nil }
        let keepImageIndices = Set(imageIndices.suffix(maxInlineImages))

        let serializedInput: [[String: Any]] = input.enumerated().map { idx, item in
            let strip = item.containsImage && !keepImageIndices.contains(idx)
            return item.toJSON(stripImages: strip)
        }

        var body: [String: Any] = [
            "model": model,
            "store": false,
            "stream": true,
            "instructions": instructions,
            "input": serializedInput
        ]

        if let reasoningEffort {
            var reasoningObj: [String: Any] = ["effort": reasoningEffort.rawValue]
            // Omit reasoning summary on `.low` for faster first-token latency.
            if reasoningEffort != .low {
                reasoningObj["summary"] = "auto"
            }
            body["reasoning"] = reasoningObj
        }

        if !tools.isEmpty {
            body["tools"] = tools
            body["tool_choice"] = "auto"
            // Strictly step-by-step: 1 crisp action per turn followed by fresh automatic visual verification.
            body["parallel_tool_calls"] = false
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        applyCodexHeaders(to: &request, auth: auth, acceptSSE: true)
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

        SkyHogLogger.info("POST codex/responses model=\(model) items=\(serializedInput.count) tools=\(tools.count)")

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw CodexAPIError.emptyStream
        }

        if http.statusCode == 429 {
            let retryHeader = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            throw CodexAPIError.rateLimited(retryAfterSeconds: retryHeader)
        }

        if !(200...299).contains(http.statusCode) {
            var errorBytes: [UInt8] = []
            for try await b in bytes {
                errorBytes.append(b)
                if errorBytes.count >= 2048 { break }
            }
            let errorBody = String(decoding: errorBytes, as: UTF8.self)
            let readable = Self.extractErrorMessage(from: errorBody)
            SkyHogLogger.error("HTTP \(http.statusCode) model=\(model): \(readable)")
            throw CodexAPIError.httpError(statusCode: http.statusCode, message: readable)
        }

        // CRITICAL: Read raw bytes instead of `bytes.lines`, because Foundation's AsyncLineSequence
        // silently drops empty lines (`\n\n`), breaking SSE event boundaries!
        let splitter = SSEByteLineSplitter()
        let parser = CodexSSEParser()
        var failureMessage: String?

        for try await byte in bytes {
            try Task.checkCancellation()
            if let line = splitter.appendByte(byte) {
                let events = parser.feedLine(line)
                for event in events {
                    if case .failed(let message) = event {
                        failureMessage = message
                    }
                    await onEvent(event)
                }
            }
        }

        if let remainder = splitter.flushRemainder() {
            for event in parser.feedLine(remainder) {
                if case .failed(let message) = event {
                    failureMessage = message
                }
                await onEvent(event)
            }
        }

        if let failureMessage {
            SkyHogLogger.error("SSE failed model=\(model): \(failureMessage)")
            throw CodexAPIError.streamFailed(failureMessage)
        }

        let result = parser.finish()
        SkyHogLogger.info("Turn done model=\(model) sseEvents=\(result.sseEventCount) calls=\(result.functionCalls.map(\.name)) textLen=\(result.assistantText.count)")
        return result
    }

    private func applyCodexHeaders(to request: inout URLRequest, auth: CodexAuthSession, acceptSSE: Bool) {
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let osStr = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"

        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        if !auth.accountId.isEmpty {
            request.setValue(auth.accountId, forHTTPHeaderField: "ChatGPT-Account-ID")
        }
        request.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        request.setValue("codex_cli_rs/\(Self.clientVersion) (Mac OS \(osStr); arm64)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(acceptSSE ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
    }

    private static func extractErrorMessage(from body: String) -> String {
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String {
                return msg
            }
            if let detail = json["detail"] as? String {
                return detail
            }
        }
        return body.isEmpty ? "Неизвестная ошибка" : String(body.prefix(240))
    }
}
