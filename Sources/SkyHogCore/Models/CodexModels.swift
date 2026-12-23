import Foundation

// MARK: - ChatGPT Auth Session Models

enum AuthSource: String, Codable, Sendable {
    case oauth = "oauth"
    case codexCLI = "codex_cli"

    var displayName: String {
        switch self {
        case .oauth: return "Sign in with ChatGPT"
        case .codexCLI: return "Codex CLI (~/.codex/auth.json)"
        }
    }
}

struct CodexAuthSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String
    var idToken: String?
    var accountId: String
    var issuer: String
    var clientId: String
    var email: String?
    var planType: String?
    var expiresAt: Date?
    var lastRefresh: Date
    var source: AuthSource

    var isExpiringSoon: Bool {
        guard let expiresAt else {
            return Date().timeIntervalSince(lastRefresh) > 45 * 60
        }
        return Date().addingTimeInterval(120) >= expiresAt
    }

    var planDisplayBadge: String {
        if let plan = planType, !plan.isEmpty {
            return "ChatGPT \(plan.capitalized)"
        }
        return "ChatGPT Plus"
    }
}

// MARK: - AI Provider & OpenCode Go Session Models

enum AIProviderKind: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case chatGPTPlus = "chatgpt_plus"
    case openCodeGo = "opencode_go"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .chatGPTPlus: return "ChatGPT Plus"
        case .openCodeGo: return "OpenCode Go"
        }
    }

    var shortBadge: String {
        switch self {
        case .chatGPTPlus: return "ChatGPT"
        case .openCodeGo: return "Go"
        }
    }
}

enum OpenCodeWireProtocol: String, Codable, Equatable, Hashable, Sendable {
    case openAIChatCompletions = "chat-completions"
    case openAIResponses = "responses"
    case anthropicMessages = "messages"
    case googleGenerateContent = "generate-content"

    var defaultBaseURL: String {
        switch self {
        case .openAIChatCompletions, .openAIResponses:
            return "https://opencode.ai/inference/go/openai/v1"
        case .anthropicMessages:
            return "https://opencode.ai/inference/go/anthropic/v1"
        case .googleGenerateContent:
            return "https://opencode.ai/inference/go/google/v1beta"
        }
    }
}

enum OpenCodeAuthSource: String, Codable, Sendable {
    case openCodeCLI = "opencode_cli"
    case apiKey = "api_key"
    case environment = "env"

    var displayName: String {
        switch self {
        case .openCodeCLI: return "OpenCode CLI (~/.local/share/opencode)"
        case .apiKey: return "API-ключ OpenCode Console"
        case .environment: return "Переменная OPENCODE_API_KEY"
        }
    }
}

struct OpenCodeAuthSession: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var accountId: String?
    var orgId: String?
    var orgName: String?
    var email: String?
    var serverURL: String
    var expiresAt: Date?
    var lastRefresh: Date
    var source: OpenCodeAuthSource

    var isExpiringSoon: Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(120) >= expiresAt
    }

    var planDisplayBadge: String {
        if let org = orgName, !org.isEmpty {
            return "OpenCode Go • \(org)"
        }
        return "OpenCode Go"
    }
}

// MARK: - Unified Model Catalog (ChatGPT Plus + OpenCode Go)

struct CodexModelInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { slug }
    /// Selection identifier (`"gpt-6.2-sol"` for ChatGPT Plus, `"opencode-go/deepseek-v4.1-flash"` for OpenCode Go).
    let slug: String
    let displayName: String
    let description: String
    let contextWindow: Int?
    let supportsImages: Bool
    let provider: AIProviderKind
    let wireProtocol: OpenCodeWireProtocol
    let apiBaseURL: String?
    let supportsTools: Bool
    let supportsReasoning: Bool
    let supportsReasoningToggle: Bool
    let supportsImplicitCache: Bool

    init(
        slug: String,
        displayName: String,
        description: String,
        contextWindow: Int?,
        supportsImages: Bool,
        provider: AIProviderKind = .chatGPTPlus,
        wireProtocol: OpenCodeWireProtocol = .openAIResponses,
        apiBaseURL: String? = nil,
        supportsTools: Bool = true,
        supportsReasoning: Bool = true,
        supportsReasoningToggle: Bool = false,
        supportsImplicitCache: Bool = false
    ) {
        self.slug = slug
        self.displayName = displayName
        self.description = description
        self.contextWindow = contextWindow
        self.supportsImages = supportsImages
        self.provider = provider
        self.wireProtocol = wireProtocol
        self.apiBaseURL = apiBaseURL
        self.supportsTools = supportsTools
        self.supportsReasoning = supportsReasoning
        self.supportsReasoningToggle = supportsReasoningToggle
        self.supportsImplicitCache = supportsImplicitCache
    }

    /// Raw model ID expected by the upstream provider API (strips `"opencode-go/"` prefix).
    var upstreamModelId: String {
        if slug.hasPrefix("opencode-go/") {
            return String(slug.dropFirst("opencode-go/".count))
        }
        return slug
    }

    static func provider(forModelSlug slug: String) -> AIProviderKind {
        slug.hasPrefix("opencode-go/") ? .openCodeGo : .chatGPTPlus
    }

    static let defaultCatalog: [CodexModelInfo] = [
        CodexModelInfo(
            slug: "gpt-6.2-sol",
            displayName: "GPT-6.2 Sol",
            description: "Основная быстрая и точная модель для Computer Use и агентских задач",
            contextWindow: 872_000,
            supportsImages: true
        ),
        CodexModelInfo(
            slug: "gpt-6.3-astra",
            displayName: "GPT-6.3 Astra",
            description: "Флагманская модель для сложного планирования и эскалации",
            contextWindow: 872_000,
            supportsImages: true
        ),
        CodexModelInfo(
            slug: "gpt-6.1-terra",
            displayName: "GPT-6.1 Terra",
            description: "Лёгкая визуальная модель для простых GUI-сценариев",
            contextWindow: 272_000,
            supportsImages: true
        ),
        CodexModelInfo(
            slug: "gpt-6-luna",
            displayName: "GPT-6 Luna",
            description: "Сверхбыстрая экономичная модель",
            contextWindow: 272_000,
            supportsImages: true
        )
    ]

    /// Curated live-verified OpenCode Go fallback catalog (refreshed live from `https://opencode.ai/inference/go/v1/models`).
    static let openCodeGoDefaultCatalog: [CodexModelInfo] = [
        CodexModelInfo(
            slug: "opencode-go/deepseek-v4.1-flash-fast",
            displayName: "DeepSeek V4.1 Flash Fast",
            description: "Основная турбо-модель (~330–490 tok/s, 1M контекст, KV-кэш, reasoning toggle)",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions,
            supportsReasoningToggle: true,
            supportsImplicitCache: true
        ),
        CodexModelInfo(
            slug: "opencode-go/kimi-k3.1-pro-fast",
            displayName: "Kimi K3.1 Pro Fast",
            description: "Быстрая флагманская визуальная модель для авто-эскалации (1M контекст)",
            contextWindow: 1_048_576,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions
        ),
        CodexModelInfo(
            slug: "opencode-go/deepseek-v4.1-flash",
            displayName: "DeepSeek V4.1 Flash",
            description: "Сбалансированная мультимодальная модель DeepSeek (1M контекст)",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions,
            supportsReasoningToggle: true,
            supportsImplicitCache: true
        ),
        CodexModelInfo(
            slug: "opencode-go/kimi-k3.2-flash",
            displayName: "Kimi K3.2 Flash",
            description: "Сверхбыстрая визуальная модель Moonshot AI (1M контекст)",
            contextWindow: 1_048_576,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions
        ),
        CodexModelInfo(
            slug: "opencode-go/kimi-k3.1-pro",
            displayName: "Kimi K3.1 Pro",
            description: "Флагманская визуальная модель Moonshot AI (1M контекст)",
            contextWindow: 1_048_576,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions
        ),
        CodexModelInfo(
            slug: "opencode-go/glm-5.4",
            displayName: "GLM-5.4",
            description: "Флагманская визуальная модель Zhipu AI с KV-кэшем для агентских сценариев",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions,
            supportsImplicitCache: true
        ),
        CodexModelInfo(
            slug: "opencode-go/minimax-m4",
            displayName: "MiniMax M4",
            description: "Сильная мультимодальная модель с поддержкой инструментов",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIChatCompletions
        ),
        CodexModelInfo(
            slug: "opencode-go/qwen4-max",
            displayName: "Qwen4 Max",
            description: "Флагманская визуальная модель Qwen для сложных задач",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .anthropicMessages
        ),
        CodexModelInfo(
            slug: "opencode-go/claude-haiku-5-5",
            displayName: "Claude Haiku 5.5",
            description: "Быстрая визуальная модель Anthropic в подписке OpenCode Go",
            contextWindow: 1_000_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .anthropicMessages
        ),
        CodexModelInfo(
            slug: "opencode-go/gpt-6-luna",
            displayName: "GPT-6 Luna (Go)",
            description: "Быстрая модель OpenAI в подписке OpenCode Go",
            contextWindow: 1_050_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIResponses
        ),
        CodexModelInfo(
            slug: "opencode-go/grok-4.7",
            displayName: "Grok 4.7",
            description: "Мультимодальная модель xAI в подписке OpenCode Go",
            contextWindow: 500_000,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .openAIResponses
        ),
        CodexModelInfo(
            slug: "opencode-go/gemini-4-argon",
            displayName: "Gemini 4 Argon",
            description: "Визуальная модель Google Gemini в подписке OpenCode Go",
            contextWindow: 1_048_576,
            supportsImages: true,
            provider: .openCodeGo,
            wireProtocol: .googleGenerateContent
        )
    ]
}

enum ReasoningEffort: String, CaseIterable, Identifiable, Codable, Sendable {
    case low = "low"
    case medium = "medium"
    case high = "high"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "Низкий (быстрее)"
        case .medium: return "Средний (баланс)"
        case .high: return "Высокий (точнее)"
        }
    }
}

// MARK: - Codex Responses Conversation Items (JSON-first for exact wire schema)

enum CodexContentPart: Sendable {
    case inputText(String)
    case outputText(String)
    case inputImage(dataURL: String, detail: String)

    func toJSON() -> [String: Any] {
        switch self {
        case .inputText(let text):
            return ["type": "input_text", "text": text]
        case .outputText(let text):
            return ["type": "output_text", "text": text]
        case .inputImage(let dataURL, let detail):
            return [
                "type": "input_image",
                "image_url": dataURL,
                "detail": detail
            ]
        }
    }
}

enum CodexInputItem: Sendable {
    case userMessage([CodexContentPart])
    case assistantMessage(String)
    case functionCall(callId: String, name: String, arguments: String)
    case functionCallOutput(callId: String, outputText: String, imageDataURL: String?, stepTag: Int)

    func toJSON(stripImages: Bool = false) -> [String: Any] {
        switch self {
        case .userMessage(let parts):
            let renderedParts: [[String: Any]] = parts.map { part in
                if stripImages, case .inputImage = part {
                    return ["type": "input_text", "text": "[Предыдущий скриншот сжат для экономии контекста]"]
                }
                return part.toJSON()
            }
            return [
                "type": "message",
                "role": "user",
                "content": renderedParts
            ]

        case .assistantMessage(let text):
            return [
                "type": "message",
                "role": "assistant",
                "content": [
                    ["type": "output_text", "text": text]
                ]
            ]

        case .functionCall(let callId, let name, let arguments):
            return [
                "type": "function_call",
                "call_id": callId,
                "name": name,
                "arguments": arguments
            ]

        case .functionCallOutput(let callId, let outputText, let imageDataURL, let stepTag):
            if let imageDataURL, !stripImages {
                return [
                    "type": "function_call_output",
                    "call_id": callId,
                    "output": [
                        ["type": "input_text", "text": outputText],
                        ["type": "input_image", "image_url": imageDataURL, "detail": "high"]
                    ]
                ]
            } else if imageDataURL != nil && stripImages {
                return [
                    "type": "function_call_output",
                    "call_id": callId,
                    "output": "\(outputText)\n[Скриншот шага #\(stepTag) опущен — ориентируйся на актуальный экран]"
                ]
            } else {
                return [
                    "type": "function_call_output",
                    "call_id": callId,
                    "output": outputText
                ]
            }
        }
    }

    var containsImage: Bool {
        switch self {
        case .userMessage(let parts):
            return parts.contains {
                if case .inputImage = $0 { return true }
                return false
            }
        case .functionCallOutput(_, _, let img, _):
            return img != nil
        default:
            return false
        }
    }
}

struct CodexFunctionCall: Equatable, Sendable {
    let callId: String
    let name: String
    let argumentsJSON: String

    func decodedArguments() -> [String: Any] {
        guard let data = argumentsJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }
}

struct CodexTurnResult: Sendable {
    let assistantText: String
    let reasoningSummary: String
    let functionCalls: [CodexFunctionCall]
    let responseId: String?
    let sseEventCount: Int
    let promptTokens: Int
    let cachedTokens: Int
    let reasoningTokens: Int

    init(
        assistantText: String,
        reasoningSummary: String,
        functionCalls: [CodexFunctionCall],
        responseId: String?,
        sseEventCount: Int,
        promptTokens: Int = 0,
        cachedTokens: Int = 0,
        reasoningTokens: Int = 0
    ) {
        self.assistantText = assistantText
        self.reasoningSummary = reasoningSummary
        self.functionCalls = functionCalls
        self.responseId = responseId
        self.sseEventCount = sseEventCount
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.reasoningTokens = reasoningTokens
    }
}

enum CodexStreamEvent: Sendable {
    case reasoningDelta(String)
    case textDelta(String)
    case functionCallCompleted(CodexFunctionCall)
    case completed(responseId: String?)
    case failed(message: String)
}
