import Foundation

// MARK: - HUD & Agent Execution Models

enum HUDPhase: Equatable, Sendable {
    case hidden
    case commandInput
    case listening
    case steering
    case transcribing
    case thinking
    case executing
    case paused
    case awaitingConfirmation
    case completed
    case notice
    case error
}

enum StepKind: String, Codable, Sendable {
    case thinking
    case inspectUI
    case screenshot
    case zoom
    case click
    case draw
    case batch
    case type
    case hotkey
    case scroll
    case openApp
    case window
    case annotate
    case applescript
    case shortcut
    case shell
    case clipboard
    case mcp
    case wait
    case response

    var symbolName: String {
        switch self {
        case .thinking: return "sparkles"
        case .inspectUI: return "square.3.layers.3d"
        case .screenshot: return "eye"
        case .zoom: return "plus.magnifyingglass"
        case .click: return "cursorarrow.click.2"
        case .draw: return "paintbrush.pointed.fill"
        case .batch: return "bolt.horizontal.fill"
        case .type: return "keyboard"
        case .hotkey: return "command"
        case .scroll: return "arrow.up.and.down"
        case .openApp: return "app.badge"
        case .window: return "macwindow"
        case .annotate: return "scribble.variable"
        case .applescript: return "applescript"
        case .shortcut: return "bolt.fill"
        case .shell: return "terminal"
        case .clipboard: return "doc.on.clipboard"
        case .mcp: return "puzzlepiece.extension.fill"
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

enum HUDHorizontalAlignment: String, CaseIterable, Identifiable, Codable, Sendable {
    case left = "left"
    case center = "center"
    case right = "right"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .left: return "Слева"
        case .center: return "По центру"
        case .right: return "Справа"
        }
    }
}

/// Skydive-style execution speed tiers optimized for OpenCode Go + DeepSeek V4.1 Flash Fast.
enum ExecutionSpeedMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case fastest = "fastest"
    case balanced = "balanced"
    case thorough = "thorough"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .fastest: return "Fastest (турбо)"
        case .balanced: return "Balanced (баланс)"
        case .thorough: return "Thorough (глубокий)"
        }
    }

    var shortLabel: String {
        switch self {
        case .fastest: return "Fastest"
        case .balanced: return "Balanced"
        case .thorough: return "Thorough"
        }
    }

    var symbolName: String {
        switch self {
        case .fastest: return "bolt.fill"
        case .balanced: return "gauge.with.dots.needle.50percent"
        case .thorough: return "scope"
        }
    }

    var description: String {
        switch self {
        case .fastest:
            return "Лёгкое быстрое рассуждение (low), нативное 1:1 разрешение экрана, короткие атомарные серии и 90%+ KV-кэш."
        case .balanced:
            return "Сбалансированное рассуждение и высокая чёткость скриншотов с Set-of-Mark + Vision OCR."
        case .thorough:
            return "Глубокое рассуждение (high), строгая пошаговая проверка и максимальная детализация."
        }
    }

    var maxCaptureDimension: CGFloat {
        switch self {
        case .fastest: return 1470
        case .balanced: return 1536
        case .thorough: return 1680
        }
    }

    var jpegQuality: CGFloat {
        switch self {
        case .fastest: return 0.72
        case .balanced: return 0.76
        case .thorough: return 0.82
        }
    }

    var allowActionBatching: Bool {
        self != .thorough
    }
}

/// Skydive-style Action Mode (executes on screen) vs Guide Mode (draws arrows/circles/pins & explains without clicking).
enum AgentOperationMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case action = "action"
    case guide = "guide"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .action: return "Действие"
        case .guide: return "Гид (подсказки)"
        }
    }

    var symbolName: String {
        switch self {
        case .action: return "cursorarrow.motionlines"
        case .guide: return "scribble.variable"
        }
    }
}

/// Skydive-style Mouse Speed control for AI cursor gliding, dragging, and canvas drawing.
enum MouseSpeed: String, CaseIterable, Identifiable, Codable, Sendable {
    case smooth = "smooth"
    case fast = "fast"
    case instant = "instant"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .smooth: return "Плавный (как в демо Skydive)"
        case .fast: return "Быстрый (по умолчанию)"
        case .instant: return "Мгновенный (турбо)"
        }
    }

    var shortLabel: String {
        switch self {
        case .smooth: return "Плавный"
        case .fast: return "Быстрый"
        case .instant: return "Турбо"
        }
    }

    var glideSteps: Int {
        switch self {
        case .smooth: return 10
        case .fast: return 6
        case .instant: return 2
        }
    }

    var glideStepDelayUs: useconds_t {
        switch self {
        case .smooth: return 7_000
        case .fast: return 5_000
        case .instant: return 2_500
        }
    }

    var dragStepDelayUs: useconds_t {
        switch self {
        case .smooth: return 12_000
        case .fast: return 7_500
        case .instant: return 3_500
        }
    }

    var strokeStepDelayUs: useconds_t {
        switch self {
        case .smooth: return 7_500
        case .fast: return 4_500
        case .instant: return 2_200
        }
    }
}

/// Controls whether the agent operates strictly as a visual Skydive GUI operator (default)
/// or may also invoke background shell/AppleScript tools freely.
enum ToolExecutionPolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case skydiveVisual = "skydive_visual"
    case extendedWithShell = "extended_shell"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .skydiveVisual: return "Skydive (визуальный GUI, терминал только по запросу)"
        case .extendedWithShell: return "Расширенный (GUI + Терминал / AppleScript)"
        }
    }

    var shortLabel: String {
        switch self {
        case .skydiveVisual: return "Skydive GUI"
        case .extendedWithShell: return "GUI + Shell"
        }
    }

    var description: String {
        switch self {
        case .skydiveVisual:
            return "Как в OpenAI Skydive: агент работает прямо по интерфейсу и рисует курсором без скрытых bash-скриптов. Терминал открывается только если вы явно попросите CLI/git/файловую задачу."
        case .extendedWithShell:
            return "Разрешает агенту свободно запускать команды zsh и AppleScript наравне с визуальным управлением."
        }
    }
}

/// Visual drawing primitives rendered on the transparent Skydive Screen Annotation Canvas.
enum ScreenAnnotationKind: String, Codable, Sendable {
    case circle
    case arrow
    case box
    case pin
    case callout
}

struct ScreenAnnotationItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: ScreenAnnotationKind
    let cgRect: CGRect
    let fromCGPoint: CGPoint?
    let label: String
    let stepNumber: Int?
    let colorHex: String?

    init(
        id: UUID = UUID(),
        kind: ScreenAnnotationKind,
        cgRect: CGRect,
        fromCGPoint: CGPoint? = nil,
        label: String = "",
        stepNumber: Int? = nil,
        colorHex: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.cgRect = cgRect
        self.fromCGPoint = fromCGPoint
        self.label = label
        self.stepNumber = stepNumber
        self.colorHex = colorHex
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
        case .ready(let modelName): return modelName.isEmpty ? "Apple Speech" : modelName
        case .unloadedIdle: return "Спящий режим"
        case .fallbackAppleSpeech: return "Apple Speech (резерв)"
        case .error: return "Ошибка"
        }
    }
}
