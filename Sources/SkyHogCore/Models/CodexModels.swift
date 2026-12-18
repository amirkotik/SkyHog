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

// MARK: - ChatGPT Codex Model Catalog

struct CodexModelInfo: Identifiable, Codable, Equatable, Hashable, Sendable {
    var id: String { slug }
    let slug: String
    let displayName: String
    let description: String
    let contextWindow: Int?
    let supportsImages: Bool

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
}

enum CodexStreamEvent: Sendable {
    case reasoningDelta(String)
    case textDelta(String)
    case functionCallCompleted(CodexFunctionCall)
    case completed(responseId: String?)
    case failed(message: String)
}
