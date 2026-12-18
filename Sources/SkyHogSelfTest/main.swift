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

print("\nSummary: \(passed) passed, \(failed) failed.")
exit(failed == 0 ? 0 : 1)
