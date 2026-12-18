import Foundation

// MARK: - HUD & Agent Execution Models

enum HUDPhase: Equatable, Sendable {
    case hidden
    case listening
    case transcribing
    case thinking
    case executing
    case awaitingConfirmation
    case completed
    case notice
    case error
}

enum StepKind: String, Codable, Sendable {
    case thinking
    case inspectUI
    case screenshot
    case click
    case type
    case hotkey
    case scroll
    case openApp
    case applescript
    case shortcut
    case shell
    case clipboard
    case wait
    case response

    var symbolName: String {
        switch self {
        case .thinking: return "sparkles"
        case .inspectUI: return "square.3.layers.3d"
        case .screenshot: return "eye"
        case .click: return "cursorarrow.click.2"
        case .type: return "keyboard"
        case .hotkey: return "command"
        case .scroll: return "arrow.up.and.down"
        case .openApp: return "app.badge"
        case .applescript: return "applescript"
        case .shortcut: return "bolt.fill"
        case .shell: return "terminal"
        case .clipboard: return "doc.on.clipboard"
        case .wait: return "clock"
        case .response: return "checkmark.circle.fill"
        }
    }
}

enum StepStatus: String, Codable, Sendable {
    case running
    case succeeded
    case failed
    case cancelled
}

struct AgentStep: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let index: Int
    let kind: StepKind
    var title: String
    var detail: String
    var status: StepStatus
    let timestamp: Date
    var durationMs: Int?

    init(
        id: UUID = UUID(),
        index: Int,
        kind: StepKind,
        title: String,
        detail: String = "",
        status: StepStatus = .running,
        timestamp: Date = Date(),
        durationMs: Int? = nil
    ) {
        self.id = id
        self.index = index
        self.kind = kind
        self.title = title
        self.detail = detail
        self.status = status
        self.timestamp = timestamp
        self.durationMs = durationMs
    }
}

enum RiskLevel: String, Sendable {
    case medium
    case high
}

struct ConfirmationRequest: Identifiable, Sendable {
    let id: UUID
    let toolName: String
    let title: String
    let detail: String
    let reason: String
    let riskLevel: RiskLevel

    init(
        id: UUID = UUID(),
        toolName: String,
        title: String,
        detail: String,
        reason: String,
        riskLevel: RiskLevel
    ) {
        self.id = id
        self.toolName = toolName
        self.title = title
        self.detail = detail
        self.reason = reason
        self.riskLevel = riskLevel
    }
}

enum TaskOutcome: String, Codable, Sendable {
    case succeeded
    case failed
    case cancelled
}

struct TaskHistoryItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let prompt: String
    let modelSlug: String
    let steps: [AgentStep]
    let finalAnswer: String
    let outcome: TaskOutcome
    let sttDurationMs: Int?
    let totalDurationMs: Int

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        prompt: String,
        modelSlug: String,
        steps: [AgentStep],
        finalAnswer: String,
        outcome: TaskOutcome,
        sttDurationMs: Int?,
        totalDurationMs: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.prompt = prompt
        self.modelSlug = modelSlug
        self.steps = steps
        self.finalAnswer = finalAnswer
        self.outcome = outcome
        self.sttDurationMs = sttDurationMs
        self.totalDurationMs = totalDurationMs
    }
}

// MARK: - User Preferences Enums

enum STTModelPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case turboCompact = "openai_whisper-large-v3-v20240930_turbo_632MB"
    case turboFull = "openai_whisper-large-v3-v20240930_turbo"
    case small = "openai_whisper-small"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .turboCompact: return "Whisper Large v3 Turbo (Compact)"
        case .turboFull: return "Whisper Large v3 Turbo (Full)"
        case .small: return "Whisper Small"
        }
    }

    var subtitle: String {
        switch self {
        case .turboCompact: return "~632 МБ • Оптимально для M5 / 16 ГБ (Рекомендуется)"
        case .turboFull: return "~954 МБ • Максимальная точность RU + EN"
        case .small: return "~216 МБ • Ультра-лёгкий режим"
        }
    }

    var approximateSizeMB: Int {
        switch self {
        case .turboCompact: return 632
        case .turboFull: return 954
        case .small: return 216
        }
    }
}

enum STTLanguageMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto = "auto"
    case russian = "ru"
    case english = "en"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return "Авто (RU + EN)"
        case .russian: return "Русский"
        case .english: return "English"
        }
    }

    var whisperCode: String? {
        switch self {
        case .auto: return nil
        case .russian: return "ru"
        case .english: return "en"
        }
    }
}

enum HUDPosition: String, CaseIterable, Identifiable, Codable, Sendable {
    case top = "top"
    case bottom = "bottom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .top: return "Сверху (под строкой меню)"
        case .bottom: return "Снизу экрана"
        }
    }
}

enum SafetyMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case smart = "smart"
    case strict = "strict"
    case autonomous = "autonomous"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smart: return "Умная защита"
        case .strict: return "Строгий контроль"
        case .autonomous: return "Автономный"
        }
    }

    var description: String {
        switch self {
        case .smart:
            return "Спрашивать подтверждение перед удалением файлов, sudo, отправкой писем/сообщений и оплатой."
        case .strict:
            return "Спрашивать подтверждение перед любыми Shell-командами, AppleScript и чувствительными действиями."
        case .autonomous:
            return "Выполнять шаги без остановок (кроме критически опасных системных команд)."
        }
    }
}

enum TriggerMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case fnKey = "fn"
    case rightOption = "right_option"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fnKey: return "Клавиша Fn (🌐)"
        case .rightOption: return "Правый Option (⌥)"
        }
    }

    var shortBadge: String {
        switch self {
        case .fnKey: return "Fn"
        case .rightOption: return "⌥"
        }
    }
}

enum STTLoadState: Equatable, Sendable {
    case notLoaded
    case downloading(progress: Double, status: String)
    case loading(status: String)
    case ready(modelName: String)
    case unloadedIdle
    case fallbackAppleSpeech(reason: String)
    case error(message: String)

    var isReadyForVoice: Bool {
        switch self {
        case .ready, .unloadedIdle, .fallbackAppleSpeech:
            return true
        default:
            return false
        }
    }

    var shortLabel: String {
        switch self {
        case .notLoaded: return "Не загружена"
        case .downloading(let progress, _): return "Загрузка \(Int(progress * 100))%"
        case .loading: return "Подготовка…"
        case .ready: return "Готова (Neural Engine)"
        case .unloadedIdle: return "Спящий режим"
        case .fallbackAppleSpeech: return "Apple Speech (резерв)"
        case .error: return "Ошибка"
        }
    }
}
