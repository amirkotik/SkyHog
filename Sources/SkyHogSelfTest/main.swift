import CoreGraphics
import Foundation
@testable import SkyHogCore

private var passed = 0
private var failed = 0

private func runTest(_ name: String, _ body: () throws -> Void) {
    do {
        try body()
        passed += 1
        print("  ✓ \(name)")
    } catch {
        failed += 1
        print("  ✗ \(name): \(error)")
    }
}

private struct AssertionFailure: Error, CustomStringConvertible {
    let description: String
}

private func expect(_ condition: Bool, _ message: String = "Assertion failed", line: Int = #line) throws {
    if !condition {
        throw AssertionFailure(description: "Line \(line): \(message)")
    }
}

print("Running SkyHogCore Self-Test Suite...")

runTest("SSE parser streams reasoning, text, and function call arguments") {
    let parser = CodexSSEParser()
    let lines = [
        "event: response.created",
        #"data: {"type":"response.created","response":{"id":"resp_001"}}"#,
        "",
        ": keepalive",
        "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Проверяю активное окно\"}",
        "",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Открываю \"}",
        "",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Safari.\"}",
        "",
        #"data: {"type":"response.output_item.added","item":{"id":"fc_1","type":"function_call","call_id":"call_42","name":"open_app","arguments":""}}"#,
        "",
        #"data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"name\":"}"#,
        "",
        #"data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"\"Safari\"}"}"#,
        "",
        #"data: {"type":"response.output_item.done","item":{"id":"fc_1","type":"function_call","call_id":"call_42","name":"open_app","arguments":"{\"name\":\"Safari\"}"}}"#,
        "",
        #"data: {"type":"response.completed","response":{"id":"resp_001","output":[]}}"#,
        ""
    ]

    var sawReasoning = false
    var sawCompleted = false
    for line in lines {
        for event in parser.feedLine(line) {
            if case .reasoningDelta = event { sawReasoning = true }
            if case .completed = event { sawCompleted = true }
        }
    }

    let result = parser.finish()
    try expect(sawReasoning, "Expected reasoning delta")
    try expect(sawCompleted, "Expected completed event")
    try expect(result.responseId == "resp_001", "Unexpected responseId")
    try expect(result.reasoningSummary == "Проверяю активное окно", "Unexpected reasoning")
    try expect(result.assistantText == "Открываю Safari.", "Unexpected assistant text")
    try expect(result.functionCalls.count == 1, "Expected 1 function call")
    try expect(result.functionCalls.first?.callId == "call_42", "Unexpected callId")
    try expect(result.functionCalls.first?.name == "open_app", "Unexpected tool name")
    try expect(result.functionCalls.first?.decodedArguments()["name"] as? String == "Safari", "Unexpected tool arg")
}

runTest("SSE parser surfaces response.failed error event") {
    let parser = CodexSSEParser()
    let events = [
        "data: {\"type\":\"response.failed\",\"response\":{\"error\":{\"message\":\"Quota exceeded\"}}}",
        ""
    ].flatMap { parser.feedLine($0) }

    guard case .failed(let msg) = events.first else {
        throw AssertionFailure(description: "Expected .failed event")
    }
    try expect(msg == "Quota exceeded", "Unexpected failure message: \(msg)")
}

runTest("JWTInspector decodes Base64URL ChatGPT Plus claims") {
    let header = Data(#"{"alg":"RS256"}"#.utf8).base64EncodedString()
    let payloadJSON = #"{"email":"user@example.com","exp":1800000000,"https://api.openai.com/auth":{"chatgpt_account_id":"acc_123","chatgpt_plan_type":"plus"}}"#
    let payload = Data(payloadJSON.utf8)
        .base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
    let jwt = "\(header).\(payload).sig"

    let claims = JWTInspector.parseClaims(from: jwt)
    try expect(claims.email == "user@example.com", "Unexpected email")
    try expect(claims.accountId == "acc_123", "Unexpected accountId")
    try expect(claims.planType == "plus", "Unexpected planType")
    try expect(claims.expiresAt == Date(timeIntervalSince1970: 1_800_000_000), "Unexpected exp")
}

runTest("CoordinateMapper handles Retina & multi-monitor offsets and Top-Left <-> Bottom-Left") {
    let geometry = DisplayGeometry(
        displayID: 1,
        logicalBounds: CGRect(x: 1440, y: 0, width: 1280, height: 832),
        physicalSize: CGSize(width: 2560, height: 1664),
        imageSize: CGSize(width: 1280, height: 832)
    )

    let globalPt = CoordinateMapper.imagePointToGlobalCGPoint(x: 640, y: 416, geometry: geometry)
    try expect(abs(globalPt.x - 2080) < 0.01, "Bad X mapping")
    try expect(abs(globalPt.y - 416) < 0.01, "Bad Y mapping")

    let backToImg = CoordinateMapper.globalCGPointToImagePoint(globalPt, geometry: geometry)
    try expect(abs(backToImg.x - 640) < 0.01, "Bad inverse X")
    try expect(abs(backToImg.y - 416) < 0.01, "Bad inverse Y")

    let appKit = CoordinateMapper.cgToAppKit(point: CGPoint(x: 100, y: 200), mainDisplayHeight: 900)
    try expect(abs(appKit.y - 700) < 0.01, "Bad cgToAppKit")
    let cgBack = CoordinateMapper.appKitToCG(point: appKit, mainDisplayHeight: 900)
    try expect(abs(cgBack.y - 200) < 0.01, "Bad appKitToCG")
}

runTest("SafetyGate blocks critical shell commands even in autonomous mode") {
    let call = CodexFunctionCall(
        callId: "c1",
        name: "run_shell",
        argumentsJSON: #"{"command":"rm -rf ~/Documents"}"#
    )
    let req = SafetyGate.evaluate(call: call, mode: .autonomous)
    try expect(req != nil && req?.riskLevel == .high, "Should require high-risk confirmation")
}

runTest("SafetyGate distinguishes read-only shell in smart vs strict modes") {
    let call = CodexFunctionCall(
        callId: "c2",
        name: "run_shell",
        argumentsJSON: #"{"command":"git status"}"#
    )
    try expect(SafetyGate.evaluate(call: call, mode: .smart) == nil, "Smart mode should allow git status")
    try expect(SafetyGate.evaluate(call: call, mode: .strict) != nil, "Strict mode should confirm git status")
}

runTest("SafetyGate guards sensitive Russian payment/delete AX buttons") {
    let call = CodexFunctionCall(callId: "c3", name: "ax_click", argumentsJSON: #"{"element_id":7}"#)
    let element = UIElementInfo(
        id: 7,
        role: "AXButton",
        title: "Оплатить заказ",
        valuePreview: "",
        frame: CGRect(x: 100, y: 100, width: 120, height: 36),
        isEnabled: true,
        isFocused: false,
        actions: ["AXPress"]
    )
    let req = SafetyGate.evaluate(call: call, mode: .smart, targetElement: element)
    try expect(req != nil && req?.riskLevel == .high, "Should guard payment button")
}

runTest("AudioSilenceTrimmer rejects silence and trims leading/trailing silence") {
    let silent = [Float](repeating: 0.0002, count: 16_000)
    let silentRes = AudioSilenceTrimmer.trimAndValidate(samples: silent)
    try expect(!silentRes.hasSpeech, "Silent buffer must be rejected")

    var samples = [Float](repeating: 0.0, count: 40_000)
    for i in 16_000..<24_000 {
        samples[i] = 0.25 * sin(Float(i) * 0.12)
    }
    let speechRes = AudioSilenceTrimmer.trimAndValidate(samples: samples)
    try expect(speechRes.hasSpeech, "Speech buffer must be accepted")
    try expect(speechRes.samples.count < samples.count, "Leading/trailing silence should be trimmed")
    try expect(speechRes.speechDurationSeconds > 0.35, "Expected >= 0.35s speech")
}

runTest("LocalSTTEngine sanitizer strips Whisper tokens and blank hallucinations") {
    try expect(
        LocalSTTEngine.sanitizeTranscript("<|startoftranscript|><|ru|> Открой Safari <|endoftext|>") == "Открой Safari",
        "Tag stripping failed"
    )
    try expect(LocalSTTEngine.sanitizeTranscript("Спасибо за просмотр.") == "", "RU hallucination should be filtered")
    try expect(LocalSTTEngine.sanitizeTranscript("[BLANK_AUDIO]") == "", "Blank audio tag should be filtered")
}

runTest("Screenshot stripping replaces old images with compact text placeholder") {
    let item = CodexInputItem.functionCallOutput(
        callId: "call_9",
        outputText: "Скриншот 1280x832",
        imageDataURL: "data:image/jpeg;base64,AAAA",
        stepTag: 3
    )
    let stripped = item.toJSON(stripImages: true)
    try expect((stripped["output"] as? String)?.contains("шага #3") == true, "Expected stripped placeholder")

    let full = item.toJSON(stripImages: false)
    try expect(full["output"] is [[String: Any]], "Expected inline image array")
}

runTest("SSEByteLineSplitter preserves blank lines and handles CRLF + Cyrillic UTF-8") {
    let rawSSE = "event: response.output_text.delta\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"Привет\"}\r\n\r\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\" мир\"}\n\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"r_99\"}}\n\n"
    let splitter = SSEByteLineSplitter()
    let parser = CodexSSEParser()
    for byte in rawSSE.utf8 {
        if let line = splitter.appendByte(byte) {
            _ = parser.feedLine(line)
        }
    }
    if let rem = splitter.flushRemainder() {
        _ = parser.feedLine(rem)
    }
    let res = parser.finish()
    try expect(res.assistantText == "Привет мир", "Expected Cyrillic text, got '\(res.assistantText)'")
    try expect(res.responseId == "r_99", "Expected responseId r_99")
    try expect(res.sseEventCount == 3, "Expected 3 SSE events, got \(res.sseEventCount)")
}

runTest("CodexSSEParser recovers even if server omits blank delimiter lines") {
    let parser = CodexSSEParser()
    let linesWithoutBlanks = [
        #"data: {"type":"response.output_text.delta","delta":"Тест "}"#,
        #"data: {"type":"response.output_text.delta","delta":"ок"}"#,
        #"data: {"type":"response.output_item.done","item":{"id":"fc_2","type":"function_call","call_id":"call_7","name":"open_app","arguments":"{\"name\":\"Notes\"}"}}"#,
        #"data: {"type":"response.completed","response":{"id":"r_100"}}"#
    ]
    for line in linesWithoutBlanks {
        _ = parser.feedLine(line)
    }
    let res = parser.finish()
    try expect(res.assistantText == "Тест ок", "Expected recovered text, got '\(res.assistantText)'")
    try expect(res.functionCalls.count == 1 && res.functionCalls.first?.name == "open_app", "Expected recovered function call")
    try expect(res.sseEventCount == 4, "Expected 4 events, got \(res.sseEventCount)")
}

runTest("PrematureStopDetector catches clarifying questions & lazy instructions, ignores real answers & 2FA") {
    try expect(PrematureStopDetector.shouldNudge(assistantText: "В каком браузере открыть ссылку?", executedStepsCount: 0), "Should nudge question")
    try expect(PrematureStopDetector.shouldNudge(assistantText: "Уточните, какой файл вы хотите открыть.", executedStepsCount: 0), "Should nudge clarification")
    try expect(PrematureStopDetector.shouldNudge(assistantText: "Нажмите на кнопку Отправить справа.", executedStepsCount: 1), "Should nudge telling user to click")
    try expect(!PrematureStopDetector.shouldNudge(assistantText: "На экране открыта страница настроек, свободно 92 ГБ.", executedStepsCount: 0), "Should not nudge direct answer")
    try expect(!PrematureStopDetector.shouldNudge(assistantText: "Введите пароль от аккаунта для продолжения.", executedStepsCount: 2), "Should not nudge password wall")
}

runTest("NothingRFCOMMFrameParser parses split 0x55 0x60 frames cleanly") {
    let parser = NothingRFCOMMFrameParser()
    // Garbage prefix + valid frame: 55 60 01 [cmdLo=18 cmdHi=40 -> 0x4018] [len=02] [00] [seq=05] [AA BB] [crc=11 22]
    let part1 = Data([0x00, 0xFF, 0x55, 0x60, 0x01, 0x18, 0x40])
    let part2 = Data([0x02, 0x00, 0x05, 0xAA, 0xBB, 0x11, 0x22])
    try expect(parser.feed(part1).isEmpty, "Partial frame should wait")
    let frames = parser.feed(part2)
    try expect(frames.count == 1, "Expected 1 parsed Nothing frame")
    try expect(frames[0].commandId == 0x4018, "Unexpected cmdId \(frames[0].commandHex)")
    try expect(frames[0].sequence == 5, "Unexpected seq")
    try expect(frames[0].payload == Data([0xAA, 0xBB]), "Unexpected payload")
}

runTest("BluetoothBVRALineMatcher detects live macOS 27 Nothing Headphone start voice command") {
    try expect(!BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("Filtering the log data using \"(process == \"bluetoothd\" OR process == \"bluetoothaudiod\") AND (composedMessage CONTAINS[c] \"start voice command\")\""), "Must ignore log stream startup banner")
    try expect(BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothd: [com.apple.bluetooth:Server.Handsfree] Received 'start voice command' event for device AA:BB:CC:DD:EE:FF"), "Should detect macOS 27 start voice command")
    try expect(BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothd: [com.apple.bluetooth:Server.MacCoex] Received Start Voice Command - Activating Siri for <private>"), "Should detect Activating Siri")
    try expect(BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothaudiod: HFP received AT+BVRA=1 from Nothing Headphone (1)"), "Should detect AT+BVRA=1")
    try expect(!BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothd: [com.apple.bluetooth:Server.Handsfree] Received voice recognition event from device AA:BB:CC:DD:EE:FF"), "Must ignore generic voice recognition event")
    try expect(!BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothd: [com.apple.bluetooth:Server.MacCoex] Received End Voice Command - Deactivating Siri for <private>"), "Must ignore End Voice Command - Deactivating Siri")
    try expect(!BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothaudiod: HFP received AT+BVRA=0"), "Should ignore AT+BVRA=0")
    try expect(!BluetoothBVRALineMatcher.isVoiceAssistantActivationLine("bluetoothd: A2DP LinkQualityReport RSSI -36"), "Should ignore routine A2DP telemetry")
}

runTest("Quiet voice trimmer + AudioNormalizer boosts quiet speech cleanly") {
    var quiet = [Float](repeating: 0.0001, count: 32_000)
    // Quiet 0.5s speech at 0.009 amplitude (~0.006 RMS) with DC offset
    for i in 10_000..<18_000 {
        quiet[i] = 0.004 + 0.009 * sin(Float(i) * 0.14)
    }
    let trimmed = AudioSilenceTrimmer.trimAndValidate(samples: quiet)
    try expect(trimmed.hasSpeech, "Quiet speech should pass trimmer")
    let boosted = AudioNormalizer.normalizeForASR(trimmed.samples)
    let peak = boosted.map { abs($0) }.max() ?? 0
    try expect(peak > 0.15 && peak <= 1.0, "Quiet speech should be boosted cleanly, got peak=\(peak)")
}

runTest("Phonetic fuzzy app matcher & transcript cleaner handle Amphetamine and OpenCode") {
    try expect(LocalSTTEngine.sanitizeTranscript("запусти опен код") == "запусти OpenCode", "Should correct опен код")
    try expect(LocalSTTEngine.sanitizeTranscript("запусти амфетамин") == "запусти Amphetamine", "Should correct амфетамин")
    let fakeApps = [
        URL(fileURLWithPath: "/Applications/Amphetamine.app"),
        URL(fileURLWithPath: "/Applications/Telegram.app"),
        URL(fileURLWithPath: "/Applications/AmneziaVPN.app")
    ]
    let matched = NativeActions.fuzzyMatchAppURL(query: "амфетамин", in: fakeApps)
    try expect(matched?.lastPathComponent == "Amphetamine.app", "Fuzzy Cyrillic match should find Amphetamine.app")
    let matchedTG = NativeActions.fuzzyMatchAppURL(query: "телеграм", in: fakeApps)
    try expect(matchedTG?.lastPathComponent == "Telegram.app", "Fuzzy Cyrillic match should find Telegram.app")
}

runTest("ConversationContextStore persists multi-turn dialogue, strips UI noise, and reloads from disk") {
    let tmpURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("skyhog-context-test-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    let store = ConversationContextStore(storageURL: tmpURL)
    let compact = ConversationContextStore.compactToolOutput("Price is 149 990 RUB\n\nUpdated screen UI:\n#1 [AXButton] Buy")
    try expect(compact == "Price is 149 990 RUB", "Should strip appended screen UI dump, got: \(compact)")

    store.append(
        ConversationTurn(
            userPrompt: "найди цену макбука",
            actions: [ConversationActionNote(tool: "open_url", title: "Открываю сайт", resultSnippet: compact, succeeded: true)],
            assistantAnswer: "Цена на экране — 149 990 ₽.",
            frontmostAppAfter: "Safari",
            outcome: .succeeded
        ),
        maxTurns: 6,
        persistToDisk: true
    )
    store.append(
        ConversationTurn(
            userPrompt: "а сколько это в долларах?",
            actions: [],
            assistantAnswer: "Около 1 550 $.",
            frontmostAppAfter: "Safari",
            outcome: .succeeded
        ),
        maxTurns: 6,
        persistToDisk: true
    )

    let reloaded = ConversationContextStore(storageURL: tmpURL)
    reloaded.loadFromDisk(maxTurns: 6)
    try expect(reloaded.turnCount == 2, "Expected 2 persisted turns, got \(reloaded.turnCount)")

    let items = reloaded.buildPriorCodexItems(maxTurns: 6)
    try expect(items.count == 4, "Expected 4 alternating user/assistant items, got \(items.count)")
    let firstJSON = items[0].toJSON()
    let secondJSON = items[1].toJSON()
    try expect((firstJSON["role"] as? String) == "user", "First item should be user role")
    try expect((secondJSON["role"] as? String) == "assistant", "Second item should be assistant role")
    let assistantContent = (secondJSON["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    try expect(assistantContent.contains("149 990"), "Assistant turn memory should retain answer and facts")
}

runTest("ConversationContextResetMatcher matches explicit reset phrases and ignores normal tasks") {
    try expect(ConversationContextResetMatcher.isResetCommand("Новый диалог!"), "Should match Новый диалог")
    try expect(ConversationContextResetMatcher.isResetCommand("сбрось контекст"), "Should match сбрось контекст")
    try expect(ConversationContextResetMatcher.isResetCommand("reset context"), "Should match reset context")
    try expect(!ConversationContextResetMatcher.isResetCommand("очисти контекст в редакторе VS Code"), "Must not match longer task")
    try expect(!ConversationContextResetMatcher.isResetCommand("открой новый чат в Telegram"), "Must not match Telegram task")
}

runTest("OpenCodeGoClient catalog parser supports all 4 wire protocols and filters non-tool models") {
    let sampleCatalog = """
    {
      "object": "list",
      "data": [
        {
          "id": "deepseek-v4.1-flash",
          "name": "DeepSeek V4.1 Flash",
          "modalities": { "input": ["text", "image/jpeg"] },
          "capabilities": { "tools": { "supported": true }, "reasoning": { "supported": true } },
          "limit": { "context": 1000000 },
          "api": { "chat-completions": { "base_url": "https://opencode.ai/inference/go/openai/v1" } }
        },
        {
          "id": "claude-haiku-5-5",
          "name": "Claude Haiku 5.5",
          "modalities": { "input": ["text", "image/png"] },
          "capabilities": { "tools": { "supported": true }, "reasoning": { "supported": true } },
          "limit": { "context": 1000000 },
          "api": { "messages": { "base_url": "https://opencode.ai/inference/go/anthropic/v1" } }
        },
        {
          "id": "gemini-4-argon",
          "name": "Gemini 4 Argon",
          "modalities": { "input": ["text", "image/jpeg"] },
          "capabilities": { "tools": { "supported": true } },
          "api": { "generate-content": { "base_url": "https://opencode.ai/inference/go/google/v1beta" } }
        },
        {
          "id": "text-embedding-3-small",
          "name": "Embedding",
          "modalities": { "input": ["text"] },
          "capabilities": { "tools": { "supported": false } },
          "api": { "embeddings": { "base_url": "https://opencode.ai/inference/go/openai/v1" } }
        }
      ]
    }
    """
    let parsed = OpenCodeGoClient.parseModelCatalog(Data(sampleCatalog.utf8))
    try expect(parsed.count == 3, "Expected 3 tool-capable models, got \(parsed.count)")
    try expect(parsed[0].slug == "opencode-go/deepseek-v4.1-flash", "Expected deepseek first")
    try expect(parsed[0].wireProtocol == .openAIChatCompletions, "Expected chat-completions protocol")
    try expect(parsed.first(where: { $0.slug == "opencode-go/claude-haiku-5-5" })?.wireProtocol == .anthropicMessages, "Expected anthropic protocol")
    try expect(parsed.first(where: { $0.slug == "opencode-go/gemini-4-argon" })?.wireProtocol == .googleGenerateContent, "Expected gemini protocol")
}

runTest("OpenAIChatSSEParser streams reasoning_content, content, and split tool_calls") {
    let parser = OpenAIChatSSEParser()
    let lines = [
        #"data: {"id":"gw_1","choices":[{"index":0,"delta":{"reasoning_content":"Inspecting "}}]}"#,
        "",
        #"data: {"id":"gw_1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"open_app","arguments":"{\"name\":"}}]}}]}"#,
        "",
        #"data: {"id":"gw_1","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"Safari\"}"}}]}}]}"#,
        "",
        "data: [DONE]",
        ""
    ]
    for l in lines { _ = parser.feedLine(l) }
    let res = parser.finish()
    try expect(res.reasoningSummary == "Inspecting", "Expected reasoning summary")
    try expect(res.functionCalls.count == 1, "Expected 1 tool call")
    try expect(res.functionCalls[0].name == "open_app", "Expected open_app")
    try expect(res.functionCalls[0].argumentsJSON == #"{"name":"Safari"}"#, "Expected assembled JSON args")
}

runTest("AnthropicMessagesSSEParser and GeminiSSEParser parse streamed tool calls") {
    let anthropic = AnthropicMessagesSSEParser()
    let aLines = [
        "event: message_start",
        #"data: {"type":"message_start","message":{"id":"msg_1"}}"#,
        "",
        "event: content_block_start",
        #"data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"click","input":{}}}"#,
        "",
        "event: content_block_delta",
        #"data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"x\":120,\"y\":240}"}}"#,
        "",
        "event: message_stop",
        #"data: {"type":"message_stop"}"#,
        ""
    ]
    for l in aLines { _ = anthropic.feedLine(l) }
    let aRes = anthropic.finish()
    try expect(aRes.functionCalls.count == 1 && aRes.functionCalls[0].name == "click", "Anthropic tool_use should parse")
    try expect(aRes.functionCalls[0].argumentsJSON == #"{"x":120,"y":240}"#, "Anthropic JSON args mismatch")

    let gemini = GeminiSSEParser()
    _ = gemini.feedLine(#"data: {"responseId":"g_1","candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":"open_url","args":{"url":"https://apple.com"}}}]}}]}"#)
    _ = gemini.feedLine("")
    let gRes = gemini.finish()
    try expect(gRes.functionCalls.count == 1 && gRes.functionCalls[0].name == "open_url", "Gemini functionCall should parse")
}

runTest("OpenCodeGoClient OpenAI message builder attaches tool screenshots safely and parses CLI credential") {
    let items: [CodexInputItem] = [
        .userMessage([.inputText("Открой Safari")]),
        .functionCall(callId: "c1", name: "open_app", arguments: #"{"name":"Safari"}"#),
        .functionCallOutput(callId: "c1", outputText: "Opened Safari", imageDataURL: "data:image/jpeg;base64,AAAA", stepTag: 1)
    ]
    let withVision = OpenCodeGoClient.buildOpenAIChatMessages(instructions: "sys", input: items, supportsImages: true, maxInlineImages: 2)
    try expect(withVision.count == 5, "Expected system + user + assistant + tool + vision-user messages, got \(withVision.count)")
    try expect((withVision[3]["role"] as? String) == "tool", "Tool role expected at index 3")
    try expect((withVision[4]["role"] as? String) == "user", "Follow-up vision user message expected at index 4")

    let textOnly = OpenCodeGoClient.buildOpenAIChatMessages(instructions: "sys", input: items, supportsImages: false, maxInlineImages: 2)
    try expect(textOnly.count == 4, "Text-only model must not receive image user message, got \(textOnly.count)")

    let credJSON = #"{"type":"oauth","access":"tok_demo","refresh":"ref_demo","expires":1800000000000,"metadata":{"server":"https://opencode.ai/console","orgName":"Personal"}}"#
    let sess = try OpenCodeAuthManager.parseCredentialValue(credJSON, source: .openCodeCLI)
    try expect(sess.accessToken == "tok_demo" && sess.orgName == "Personal", "Should parse OpenCode CLI OAuth credential")
}

runTest("DeepSeek Flash Fast Speed Tiers disable reasoning in Fastest and preserve KV-cache prefix epochs") {
    let deepSeek = CodexModelInfo(
        slug: "opencode-go/deepseek-v4.1-flash-fast",
        displayName: "DeepSeek V4.1 Flash Fast",
        description: "",
        contextWindow: 1_000_000,
        supportsImages: true,
        provider: .openCodeGo,
        wireProtocol: .openAIChatCompletions,
        supportsTools: true,
        supportsReasoning: true,
        supportsReasoningToggle: true,
        supportsImplicitCache: true
    )

    var fastBody: [String: Any] = [:]
    OpenCodeGoClient.applySpeedAndReasoningOptions(to: &fastBody, modelInfo: deepSeek, speedMode: .fastest, reasoningEffort: .low)
    try expect((fastBody["reasoning_effort"] as? String) == "low", "Fastest should use light reasoning_effort=low (no lobotomy)")
    try expect(fastBody["thinking"] == nil, "Fastest should not hard-disable thinking")

    var thoroughBody: [String: Any] = [:]
    OpenCodeGoClient.applySpeedAndReasoningOptions(to: &thoroughBody, modelInfo: deepSeek, speedMode: .thorough, reasoningEffort: .high)
    try expect((thoroughBody["reasoning_effort"] as? String) == "high", "Thorough should set reasoning_effort=high")

    // Epoch KV-cache stability: turns 1..6 keep all 6 images (0 prefix mutations!), turn 7 starts new epoch at index 6
    let keep6 = OpenCodeGoClient.computeKeepImageIndices(imageIndices: [1, 3, 5, 7, 9, 11], maxInlineImages: 2, preservePrefixCache: true)
    try expect(keep6 == Set([1, 3, 5, 7, 9, 11]), "Epoch 1 should retain all 6 images for KV-cache prefix stability")
    let keep8 = OpenCodeGoClient.computeKeepImageIndices(imageIndices: [1, 3, 5, 7, 9, 11, 13, 15], maxInlineImages: 2, preservePrefixCache: true)
    try expect(keep8 == Set([13, 15]), "Epoch 2 should compact prior epoch cleanly and keep current epoch intact")

    // Deterministic sortedKeys JSON serialization guarantees byte-identical prefixes across turns
    let jsonA = try OpenCodeGoClient.serializeDeterministicJSON(["z": 1, "a": ["d": 2, "b": 3], "m": true])
    let jsonB = try OpenCodeGoClient.serializeDeterministicJSON(["m": true, "a": ["b": 3, "d": 2], "z": 1])
    try expect(jsonA == jsonB, "Deterministic JSON must be byte-identical regardless of dictionary insertion order")
}

runTest("OpenAIChatSSEParser captures prompt, cached, and reasoning token usage") {
    let parser = OpenAIChatSSEParser()
    _ = parser.feedLine(#"data: {"id":"gw_2","choices":[{"index":0,"delta":{"content":"Готово"}}]}"#)
    _ = parser.feedLine("")
    _ = parser.feedLine(#"data: {"id":"gw_2","choices":[],"usage":{"prompt_tokens":1200,"prompt_tokens_details":{"cached_tokens":960},"completion_tokens_details":{"reasoning_tokens":0}}}"#)
    _ = parser.feedLine("")
    _ = parser.feedLine("data: [DONE]")
    _ = parser.feedLine("")
    let res = parser.finish()
    try expect(res.promptTokens == 1200, "Expected promptTokens=1200")
    try expect(res.cachedTokens == 960, "Expected cachedTokens=960")
    try expect(res.reasoningTokens == 0, "Expected reasoningTokens=0")
}

runTest("PrivacyShieldMatcher blocks password managers and permits regular apps") {
    let excluded = SettingsStore.defaultPrivacyExcludedApps
    try expect(PrivacyShieldMatcher.isProtectedApp(name: "1Password", bundleIdentifier: "com.1password.1password", excludedApps: excluded), "1Password must be protected")
    try expect(PrivacyShieldMatcher.isProtectedApp(name: "Пароли", bundleIdentifier: "com.apple.Passwords", excludedApps: excluded), "Passwords must be protected")
    try expect(PrivacyShieldMatcher.isProtectedApp(name: "Bitwarden", bundleIdentifier: "com.bitwarden.desktop", excludedApps: excluded), "Bitwarden must be protected")
    try expect(!PrivacyShieldMatcher.isProtectedApp(name: "Safari", bundleIdentifier: "com.apple.Safari", excludedApps: excluded), "Safari should not be excluded")
}

runTest("FrameSettlingPolicy exits promptly once screen changes and settles") {
    let r1 = FrameSettlingPolicy.evaluate(baselineDHash: 0, currentDHash: 0, sawChange: false, msSinceLastChange: 10, elapsedMs: 40, minWaitMs: 55, settleMs: 65, maxWaitMs: 300)
    try expect(r1.decision == .keepWaiting, "Must wait while elapsed < minWait")

    let r2 = FrameSettlingPolicy.evaluate(baselineDHash: 0, currentDHash: 0b1111, sawChange: false, msSinceLastChange: 70, elapsedMs: 120, minWaitMs: 55, settleMs: 65, maxWaitMs: 300)
    try expect(r2.sawChange && r2.decision == .settled, "Must settle promptly once screen changed and stabilized")

    let r3 = FrameSettlingPolicy.evaluate(baselineDHash: 0, currentDHash: 0, sawChange: false, msSinceLastChange: 310, elapsedMs: 310, minWaitMs: 55, settleMs: 65, maxWaitMs: 300)
    try expect(r3.decision == .settled, "Must stop waiting at maxWaitMs")
}

runTest("GuideModeIntentDetector routes visual guidance vs direct action cleanly") {
    try expect(GuideModeIntentDetector.resolveEffectiveMode(for: "Покажи где включить тёмную тему", preferredMode: .action) == .guide, "Should auto-detect Guide Mode")
    try expect(GuideModeIntentDetector.resolveEffectiveMode(for: "Обведи кнопку настроек", preferredMode: .action) == .guide, "Should auto-detect annotate intent")
    try expect(GuideModeIntentDetector.resolveEffectiveMode(for: "Сделай сам", preferredMode: .guide) == .action, "Explicit action phrase should override Guide Mode")
    try expect(GuideModeIntentDetector.resolveEffectiveMode(for: "Открой YouTube и включи музыку", preferredMode: .action) == .action, "Standard command stays in Action Mode")
}

runTest("ToolRegistry Guide Mode enforces read-only visual toolset and Skydive Action Mode omits run_shell by default") {
    let guideSchemas = ToolRegistry.buildToolSchemas(mode: .guide, allowBatching: true, includeShellTools: true, mcpTools: [])
    let guideNames = Set(guideSchemas.compactMap { $0["name"] as? String })
    try expect(guideNames.contains("annotate") && guideNames.contains("zoom_region"), "Guide Mode must include annotate & zoom_region")
    try expect(!guideNames.contains("click") && !guideNames.contains("run_shell") && !guideNames.contains("act_batch"), "Guide Mode must forbid mutating actions")

    let skydiveSchemas = ToolRegistry.buildToolSchemas(mode: .action, allowBatching: true, includeShellTools: false, mcpTools: [])
    let skydiveNames = Set(skydiveSchemas.compactMap { $0["name"] as? String })
    try expect(skydiveNames.contains("act_batch") && skydiveNames.contains("mouse_path") && skydiveNames.contains("manage_window") && skydiveNames.contains("zoom_region"), "Skydive visual mode must include act_batch, mouse_path, manage_window, zoom_region")
    try expect(!skydiveNames.contains("run_shell") && !skydiveNames.contains("run_applescript"), "Skydive visual mode must omit run_shell and run_applescript by default")

    let shellSchemas = ToolRegistry.buildToolSchemas(mode: .action, allowBatching: true, includeShellTools: true, mcpTools: [])
    let shellNames = Set(shellSchemas.compactMap { $0["name"] as? String })
    try expect(shellNames.contains("run_shell") && shellNames.contains("run_applescript"), "Explicit CLI mode must unlock run_shell & run_applescript")
}

runTest("ShellIntentDetector keeps normal GUI/drawing tasks shell-free and unlocks explicit CLI requests") {
    try expect(!ShellIntentDetector.shouldExposeShellTools(for: "нарисуй здесь котика мышкой", policy: .skydiveVisual), "Drawing task must stay pure visual GUI")
    try expect(!ShellIntentDetector.shouldExposeShellTools(for: "открой YouTube и включи видео", policy: .skydiveVisual), "Browser task must stay pure visual GUI")
    try expect(!ShellIntentDetector.shouldExposeShellTools(for: "напиши Юре в Telegram привет", policy: .skydiveVisual), "Messenger task must stay pure visual GUI")
    try expect(ShellIntentDetector.shouldExposeShellTools(for: "проверь git status в проекте", policy: .skydiveVisual), "Explicit git request should unlock shell")
    try expect(ShellIntentDetector.shouldExposeShellTools(for: "установи ffmpeg через brew", policy: .skydiveVisual), "Explicit brew request should unlock shell")
    try expect(ShellIntentDetector.shouldExposeShellTools(for: "открой Safari", policy: .extendedWithShell), "Extended policy should always unlock shell")
}

runTest("ToolRegistry parses mouse_path strokes in both array and object point formats") {
    let geom = DisplayGeometry(
        displayID: 1,
        logicalBounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
        physicalSize: CGSize(width: 2000, height: 1600),
        imageSize: CGSize(width: 1000, height: 800)
    )
    let raw: [Any] = [
        [[100, 120], [150, 140], [200, 120]],
        [["x": 300, "y": 300], ["x": 350, "y": 380]]
    ]
    let strokes = ToolRegistry.parseMousePathStrokes(raw, geometry: geom)
    try expect(strokes.count == 2, "Expected 2 strokes")
    try expect(strokes[0].count == 3 && strokes[0][0] == CGPoint(x: 100, y: 120), "First stroke points must map 1:1")
    try expect(strokes[1].count == 2 && strokes[1][1] == CGPoint(x: 350, y: 380), "Object-format stroke points must map 1:1")
}

runTest("MCPConfigLoader parses OpenCode opencode.json and standard mcpServers configs") {
    let openCodeJSON = """
    {
      "mcp": {
        "notes": { "type": "local", "command": ["npx", "-y", "@example/notes-mcp"], "enabled": true },
        "disabled_srv": { "type": "local", "command": ["echo"], "enabled": false },
        "linear": { "type": "remote", "url": "https://mcp.linear.app/mcp", "headers": { "X-Test": "1" } }
      }
    }
    """
    let ocServers = MCPConfigLoader.parseOpenCodeConfig(Data(openCodeJSON.utf8))
    try expect(ocServers.count == 2, "Expected 2 enabled OpenCode MCP servers, got \(ocServers.count)")

    let stdJSON = """
    {
      "mcpServers": {
        "filesystem": { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"] }
      }
    }
    """
    let stdServers = MCPConfigLoader.parseStandardMCPServersConfig(Data(stdJSON.utf8))
    try expect(stdServers.count == 1 && stdServers[0].name == "filesystem", "Should parse standard mcpServers config")

    let qual = MCPConfigLoader.sanitizeQualifiedToolName(server: "my.server/1", tool: "create:note with spaces")
    try expect(qual.hasPrefix("mcp__") && qual.count <= 64, "Qualified tool name must be sanitized and <= 64 chars")
}

runTest("OptionSpaceStateMachine handles tap vs hold, option-first release, and ignores Fn/Ctrl+Space") {
    var sm = OptionSpaceStateMachine()

    // 1. Plain Space, Ctrl+Space, Cmd+Space, Cmd+Opt+Space, and Fn must pass through untouched
    for flags in [CGEventFlags(), .maskControl, .maskCommand, [.maskCommand, .maskAlternate], .maskSecondaryFn] {
        let r = sm.handleKeyDown(keyCode: 49, flags: flags, isAutoRepeat: false, isAppPaused: false, isAgentRunning: false, isConfirming: false)
        try expect(!r.consumeEvent && r.action == .none, "Non-Option+Space flags \(flags.rawValue) must not be intercepted")
    }

    // 2. Quick tap Option+Space (Space up first) -> Command Bar toggle, consumes down + up
    let down1 = sm.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutoRepeat: false, isAppPaused: false, isAgentRunning: false, isConfirming: false)
    try expect(down1.consumeEvent && down1.action == .scheduleHoldTimer(isMidTask: false), "Option+Space down should schedule hold timer")
    let up1 = sm.handleKeyUp(keyCode: 49)
    try expect(up1.consumeEvent && up1.action == .toggleCommandBar, "Quick Space up should toggle command bar and consume keyUp")

    // 3. Quick tap where Option is released slightly BEFORE Space -> toggles on flagsChanged and still consumes trailing Space keyUp
    _ = sm.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutoRepeat: false, isAppPaused: false, isAgentRunning: false, isConfirming: false)
    let optUp = sm.handleFlagsChanged(flags: [])
    try expect(optUp == .toggleCommandBar, "Releasing Option early during tap must toggle command bar")
    let trailingRepeat = sm.handleKeyDown(keyCode: 49, flags: [], isAutoRepeat: true, isAppPaused: false, isAgentRunning: false, isConfirming: false)
    try expect(trailingRepeat.consumeEvent && trailingRepeat.action == .none, "Trailing Space autorepeat must be swallowed")
    let trailingUp = sm.handleKeyUp(keyCode: 49)
    try expect(trailingUp.consumeEvent && trailingUp.action == .none, "Trailing Space keyUp must be swallowed without re-triggering")

    // 4. Hold Option+Space while agent is running -> Mid-Task Voice Steering (Barge-In), autorepeat swallowed, release finishes
    let downMT = sm.handleKeyDown(keyCode: 49, flags: [.maskAlternate, .maskAlphaShift], isAutoRepeat: false, isAppPaused: false, isAgentRunning: true, isConfirming: false)
    try expect(downMT.consumeEvent && downMT.action == .scheduleHoldTimer(isMidTask: true), "CapsLock + Option+Space while running must schedule mid-task hold")
    let holdStart = sm.handleHoldThresholdElapsed()
    try expect(holdStart == .startVoice(isMidTask: true), "Hold timer must start mid-task voice steering")
    let rep = sm.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutoRepeat: true, isAppPaused: false, isAgentRunning: true, isConfirming: false)
    try expect(rep.consumeEvent && rep.action == .none, "Autorepeat during voice hold must be swallowed")
    let holdEnd = sm.handleKeyUp(keyCode: 49)
    try expect(holdEnd.consumeEvent && holdEnd.action == .finishVoice(isMidTask: true), "Space release must finish mid-task voice steering")

    // 5. Auto-heal if Space keyUp was lost after Option-first release -> next normal Space types freely
    _ = sm.handleKeyDown(keyCode: 49, flags: .maskAlternate, isAutoRepeat: false, isAppPaused: false, isAgentRunning: false, isConfirming: false)
    _ = sm.handleFlagsChanged(flags: [])
    let nextPlainSpace = sm.handleKeyDown(keyCode: 49, flags: [], isAutoRepeat: false, isAppPaused: false, isAgentRunning: false, isConfirming: false)
    try expect(!nextPlainSpace.consumeEvent && nextPlainSpace.action == .none, "Plain non-repeat Space must auto-heal if an earlier keyUp was dropped")
}

runTest("UIElementInfo maps coordinates strictly into screenshot image space and WhisperKit validates complete cache folders") {
    let geom = DisplayGeometry(
        displayID: 1,
        logicalBounds: CGRect(x: 0, y: 0, width: 2000, height: 1000),
        physicalSize: CGSize(width: 4000, height: 2000),
        imageSize: CGSize(width: 1000, height: 500)
    )
    let el = UIElementInfo(
        id: 7,
        role: "AXButton",
        title: "Очистить",
        valuePreview: "",
        frame: CGRect(x: 1000, y: 400, width: 200, height: 100),
        isEnabled: true,
        isFocused: false,
        actions: ["AXPress"]
    )
    let desc = el.compactDescription(in: geom)
    // Logical center is (1100, 450) -> Image space (0.5x) center must be (550, 225) and size 100x50!
    try expect(desc.contains("@(x:550, y:225, 100x50)"), "Expected image-space center (550,225), got \(desc)")

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skyhog_stt_check_\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    try FileManager.default.createDirectory(at: tmpDir.appendingPathComponent("AudioEncoder.mlmodelc"), withIntermediateDirectories: true)
    try expect(!LocalSTTEngine.isCompleteModelFolder(at: tmpDir), "Partial folder with only AudioEncoder must be rejected")

    try FileManager.default.createDirectory(at: tmpDir.appendingPathComponent("TextDecoder.mlmodelc"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tmpDir.appendingPathComponent("MelSpectrogram.mlmodelc"), withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: tmpDir.appendingPathComponent("config.json"))
    try expect(LocalSTTEngine.isCompleteModelFolder(at: tmpDir), "Complete WhisperKit folder with all 4 artifacts must pass")
}

runTest("ContinuousSpeechSegmenter rejects clicks, keeps 0.45s pre-roll, emits after silence tail, and flushes on demand") {
    var seg = ContinuousSpeechSegmenter(
        sampleRate: 16_000,
        preRollSeconds: 0.45,
        minSpeechTriggerRMS: 0.01,
        silenceTailSeconds: 0.85,
        minUtteranceSeconds: 0.24
    )
    let chunkLen = 1024 // 64 ms at 16 kHz
    let quietChunk = [Float](repeating: 0.001, count: chunkLen)
    let loudChunk = [Float](repeating: 0.08, count: chunkLen)

    // 1. Ambient silence establishes low noise floor and fills pre-roll
    for _ in 0..<10 {
        let r = seg.processChunk(quietChunk, chunkRMS: 0.001)
        try expect(r.utterance == nil && !seg.isSpeaking, "Silence must not trigger speech")
    }

    // 2. Single short 64ms click -> below minUtteranceSeconds (0.24s) so must be rejected after silence tail
    _ = seg.processChunk(loudChunk, chunkRMS: 0.08)
    var clickEmitted = false
    for _ in 0..<20 {
        if seg.processChunk(quietChunk, chunkRMS: 0.001).utterance != nil {
            clickEmitted = true
        }
    }
    try expect(!clickEmitted, "Brief single click must not emit an utterance")

    // 3. Real speech (~0.5s) followed by silence tail (~0.9s) -> must emit with pre-roll preserved!
    for _ in 0..<8 {
        _ = seg.processChunk(quietChunk, chunkRMS: 0.001)
    }
    var sawStart = false
    for _ in 0..<8 {
        let r = seg.processChunk(loudChunk, chunkRMS: 0.08)
        if r.speakingChanged && seg.isSpeaking { sawStart = true }
    }
    try expect(sawStart && seg.isSpeaking, "Speech must activate segmenter")

    var captured: [Float]? = nil
    for _ in 0..<20 {
        let r = seg.processChunk(quietChunk, chunkRMS: 0.001)
        if let u = r.utterance {
            captured = u
            break
        }
    }
    try expect(captured != nil, "Utterance must emit after 0.85s silence tail")
    try expect((captured?.count ?? 0) > 8 * chunkLen, "Emitted utterance must include pre-roll + speech")
    try expect(!seg.isSpeaking, "Segmenter must reset speaking state after emission")

    // 4. Manual flushIfSpeaking while talking returns utterance immediately
    for _ in 0..<6 {
        _ = seg.processChunk(loudChunk, chunkRMS: 0.08)
    }
    let flushed = seg.flushIfSpeaking()
    try expect(flushed != nil && !seg.isSpeaking, "flushIfSpeaking must return current utterance and reset")
}

print("\nSummary: \(passed) passed, \(failed) failed.")
exit(failed == 0 ? 0 : 1)
