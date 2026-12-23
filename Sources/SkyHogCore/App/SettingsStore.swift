import Foundation
import Observation
import ServiceManagement

@Observable
@MainActor
final class SettingsStore {
    static let shared = SettingsStore()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let primaryModel = "skyhog.primaryModel"
        static let escalationModel = "skyhog.escalationModel"
        static let reasoningEffort = "skyhog.reasoningEffort"
        static let sttPreset = "skyhog.sttPreset"
        static let sttLanguage = "skyhog.sttLanguage"
        static let idleUnloadMinutes = "skyhog.idleUnloadMinutes"
        static let optionSpaceHoldThresholdMs = "skyhog.optionSpaceHoldThresholdMs"
        static let hudPosition = "skyhog.hudPosition"
        static let safetyMode = "skyhog.safetyMode"
        static let mouseTakeoverKillSwitch = "skyhog.mouseTakeoverKillSwitch"
        static let subtleSoundFeedback = "skyhog.subtleSoundFeedback"
        static let maxStepsPerTask = "skyhog.maxStepsPerTask"
        static let useSetOfMark = "skyhog.useSetOfMark"
        static let hasCompletedOnboarding = "skyhog.hasCompletedOnboarding"
        static let autoSyncCodexCLI = "skyhog.autoSyncCodexCLI"
        static let autoSyncOpenCodeCLI = "skyhog.autoSyncOpenCodeCLI"
        static let launchAtLogin = "skyhog.launchAtLogin"
        static let avoidBluetoothMicSwitch = "skyhog.avoidBluetoothMicSwitch"
        static let alwaysListenInSession = "skyhog.alwaysListenInSession"
        static let autoStartLiveListening = "skyhog.autoStartLiveListening"
        static let headsetButtonEnabled = "skyhog.headsetButtonEnabled"
        static let learnedHeadsetCommandHex = "skyhog.learnedHeadsetCommandHex"
        static let keepConversationContext = "skyhog.keepConversationContext"
        static let contextMaxTurns = "skyhog.contextMaxTurns"
        static let persistContextToDisk = "skyhog.persistContextToDisk"
        static let speedMode = "skyhog.speedMode"
        static let mouseSpeed = "skyhog.mouseSpeed"
        static let toolPolicy = "skyhog.toolPolicy"
        static let operationMode = "skyhog.operationMode"
        static let hudHorizontalAlignment = "skyhog.hudHorizontalAlignment"
        static let doubleEscapeToStop = "skyhog.doubleEscapeToStop"
        static let showAICursor = "skyhog.showAICursor"
        static let privacyExcludedApps = "skyhog.privacyExcludedApps"
        static let mcpEnabled = "skyhog.mcpEnabled"
        static let migratedToSol62 = "skyhog.migratedToSol62"
        static let migratedToSkydiveMode = "skyhog.migratedToSkydiveMode"
        static let migratedToHeadsetMic = "skyhog.migratedToHeadsetMic"
        static let migratedToDeepSeekFastDefault = "skyhog.migratedToDeepSeekFastDefault"
        static let migratedToSkydiveV25 = "skyhog.migratedToSkydiveV25"
    }

    nonisolated static let defaultPrivacyExcludedApps: [String] = [
        "1Password",
        "Passwords",
        "Пароли",
        "Keychain Access",
        "Связка ключей",
        "Bitwarden",
        "KeePassXC"
    ]

    var primaryModel: String {
        didSet { defaults.set(primaryModel, forKey: Keys.primaryModel) }
    }

    var escalationModel: String {
        didSet { defaults.set(escalationModel, forKey: Keys.escalationModel) }
    }

    var reasoningEffort: ReasoningEffort {
        didSet { defaults.set(reasoningEffort.rawValue, forKey: Keys.reasoningEffort) }
    }

    var sttPreset: STTModelPreset {
        didSet { defaults.set(sttPreset.rawValue, forKey: Keys.sttPreset) }
    }

    var sttLanguage: STTLanguageMode {
        didSet { defaults.set(sttLanguage.rawValue, forKey: Keys.sttLanguage) }
    }

    var idleUnloadMinutes: Int {
        didSet { defaults.set(idleUnloadMinutes, forKey: Keys.idleUnloadMinutes) }
    }

    var optionSpaceHoldThresholdMs: Int {
        didSet { defaults.set(optionSpaceHoldThresholdMs, forKey: Keys.optionSpaceHoldThresholdMs) }
    }

    var hudPosition: HUDPosition {
        didSet { defaults.set(hudPosition.rawValue, forKey: Keys.hudPosition) }
    }

    var safetyMode: SafetyMode {
        didSet { defaults.set(safetyMode.rawValue, forKey: Keys.safetyMode) }
    }

    var mouseTakeoverKillSwitch: Bool {
        didSet { defaults.set(mouseTakeoverKillSwitch, forKey: Keys.mouseTakeoverKillSwitch) }
    }

    var subtleSoundFeedback: Bool {
        didSet { defaults.set(subtleSoundFeedback, forKey: Keys.subtleSoundFeedback) }
    }

    var maxStepsPerTask: Int {
        didSet { defaults.set(maxStepsPerTask, forKey: Keys.maxStepsPerTask) }
    }

    var useSetOfMark: Bool {
        didSet { defaults.set(useSetOfMark, forKey: Keys.useSetOfMark) }
    }

    var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Keys.hasCompletedOnboarding) }
    }

    var autoSyncCodexCLI: Bool {
        didSet { defaults.set(autoSyncCodexCLI, forKey: Keys.autoSyncCodexCLI) }
    }

    var autoSyncOpenCodeCLI: Bool {
        didSet { defaults.set(autoSyncOpenCodeCLI, forKey: Keys.autoSyncOpenCodeCLI) }
    }

    var avoidBluetoothMicSwitch: Bool {
        didSet { defaults.set(avoidBluetoothMicSwitch, forKey: Keys.avoidBluetoothMicSwitch) }
    }

    var alwaysListenInSession: Bool {
        didSet { defaults.set(alwaysListenInSession, forKey: Keys.alwaysListenInSession) }
    }

    var autoStartLiveListening: Bool {
        didSet { defaults.set(autoStartLiveListening, forKey: Keys.autoStartLiveListening) }
    }

    var headsetButtonEnabled: Bool {
        didSet { defaults.set(headsetButtonEnabled, forKey: Keys.headsetButtonEnabled) }
    }

    var learnedHeadsetCommandHex: String {
        didSet { defaults.set(learnedHeadsetCommandHex, forKey: Keys.learnedHeadsetCommandHex) }
    }

    var keepConversationContext: Bool {
        didSet { defaults.set(keepConversationContext, forKey: Keys.keepConversationContext) }
    }

    var contextMaxTurns: Int {
        didSet { defaults.set(contextMaxTurns, forKey: Keys.contextMaxTurns) }
    }

    var persistContextToDisk: Bool {
        didSet { defaults.set(persistContextToDisk, forKey: Keys.persistContextToDisk) }
    }

    var speedMode: ExecutionSpeedMode {
        didSet { defaults.set(speedMode.rawValue, forKey: Keys.speedMode) }
    }

    var mouseSpeed: MouseSpeed {
        didSet { defaults.set(mouseSpeed.rawValue, forKey: Keys.mouseSpeed) }
    }

    var toolPolicy: ToolExecutionPolicy {
        didSet { defaults.set(toolPolicy.rawValue, forKey: Keys.toolPolicy) }
    }

    var operationMode: AgentOperationMode {
        didSet { defaults.set(operationMode.rawValue, forKey: Keys.operationMode) }
    }

    var hudHorizontalAlignment: HUDHorizontalAlignment {
        didSet { defaults.set(hudHorizontalAlignment.rawValue, forKey: Keys.hudHorizontalAlignment) }
    }

    var doubleEscapeToStop: Bool {
        didSet { defaults.set(doubleEscapeToStop, forKey: Keys.doubleEscapeToStop) }
    }

    var showAICursor: Bool {
        didSet { defaults.set(showAICursor, forKey: Keys.showAICursor) }
    }

    var privacyExcludedApps: [String] {
        didSet { defaults.set(privacyExcludedApps, forKey: Keys.privacyExcludedApps) }
    }

    var mcpEnabled: Bool {
        didSet { defaults.set(mcpEnabled, forKey: Keys.mcpEnabled) }
    }

    var launchAtLogin: Bool {
        didSet {
            defaults.set(launchAtLogin, forKey: Keys.launchAtLogin)
            applyLaunchAtLogin(launchAtLogin)
        }
    }

    private init() {
        var loadedPrimary = defaults.string(forKey: Keys.primaryModel) ?? "opencode-go/deepseek-v4.1-flash-fast"
        var loadedEscalation = defaults.string(forKey: Keys.escalationModel) ?? "opencode-go/kimi-k3.1-pro-fast"
        var loadedEffort = ReasoningEffort(rawValue: defaults.string(forKey: Keys.reasoningEffort) ?? "") ?? .low
        var loadedLang = STTLanguageMode(rawValue: defaults.string(forKey: Keys.sttLanguage) ?? "") ?? .russian

        // One-time migration from earlier defaults (gpt-6.1-terra / medium / auto) -> low / ru.
        if !defaults.bool(forKey: Keys.migratedToSol62) {
            if loadedEffort == .medium {
                loadedEffort = .low
                defaults.set(loadedEffort.rawValue, forKey: Keys.reasoningEffort)
            }
            if loadedLang == .auto {
                loadedLang = .russian
                defaults.set(loadedLang.rawValue, forKey: Keys.sttLanguage)
            }
            defaults.set(true, forKey: Keys.migratedToSol62)
        }

        // One-time migration to OpenCode Go + DeepSeek V4.1 Flash Fast as the default Skydive-parity engine.
        if !defaults.bool(forKey: Keys.migratedToDeepSeekFastDefault) {
            loadedPrimary = "opencode-go/deepseek-v4.1-flash-fast"
            loadedEscalation = "opencode-go/kimi-k3.1-pro-fast"
            defaults.set(loadedPrimary, forKey: Keys.primaryModel)
            defaults.set(loadedEscalation, forKey: Keys.escalationModel)
            defaults.set(true, forKey: Keys.migratedToDeepSeekFastDefault)
        }

        // One-time SkyHog 2.5 migration: ensure DeepSeek V4.1 Flash Fast default + Skydive pure GUI tool policy.
        var loadedSpeedMode = ExecutionSpeedMode(rawValue: defaults.string(forKey: Keys.speedMode) ?? "") ?? .fastest
        var loadedMouseSpeed = MouseSpeed(rawValue: defaults.string(forKey: Keys.mouseSpeed) ?? "") ?? .fast
        var loadedToolPolicy = ToolExecutionPolicy(rawValue: defaults.string(forKey: Keys.toolPolicy) ?? "") ?? .skydiveVisual
        if !defaults.bool(forKey: Keys.migratedToSkydiveV25) {
            loadedPrimary = "opencode-go/deepseek-v4.1-flash-fast"
            loadedEscalation = "opencode-go/kimi-k3.1-pro-fast"
            loadedSpeedMode = .fastest
            loadedMouseSpeed = .fast
            loadedToolPolicy = .skydiveVisual
            defaults.set(loadedPrimary, forKey: Keys.primaryModel)
            defaults.set(loadedEscalation, forKey: Keys.escalationModel)
            defaults.set(loadedSpeedMode.rawValue, forKey: Keys.speedMode)
            defaults.set(loadedMouseSpeed.rawValue, forKey: Keys.mouseSpeed)
            defaults.set(loadedToolPolicy.rawValue, forKey: Keys.toolPolicy)
            defaults.set(true, forKey: Keys.migratedToSkydiveV25)
        }

        var loadedSafety = SafetyMode(rawValue: defaults.string(forKey: Keys.safetyMode) ?? "") ?? .autonomous
        var loadedMaxSteps = defaults.object(forKey: Keys.maxStepsPerTask) as? Int ?? 25

        if !defaults.bool(forKey: Keys.migratedToSkydiveMode) {
            if loadedSafety == .smart {
                loadedSafety = .autonomous
                defaults.set(loadedSafety.rawValue, forKey: Keys.safetyMode)
            }
            if loadedMaxSteps < 25 {
                loadedMaxSteps = 25
                defaults.set(loadedMaxSteps, forKey: Keys.maxStepsPerTask)
            }
            defaults.set(true, forKey: Keys.migratedToSkydiveMode)
        }

        primaryModel = loadedPrimary
        escalationModel = loadedEscalation
        reasoningEffort = loadedEffort
        sttPreset = STTModelPreset(rawValue: defaults.string(forKey: Keys.sttPreset) ?? "") ?? .turboCompact
        sttLanguage = loadedLang
        idleUnloadMinutes = defaults.object(forKey: Keys.idleUnloadMinutes) as? Int ?? 30
        optionSpaceHoldThresholdMs = defaults.object(forKey: Keys.optionSpaceHoldThresholdMs) as? Int ?? 220
        hudPosition = HUDPosition(rawValue: defaults.string(forKey: Keys.hudPosition) ?? "") ?? .top
        safetyMode = loadedSafety
        mouseTakeoverKillSwitch = defaults.object(forKey: Keys.mouseTakeoverKillSwitch) as? Bool ?? true
        subtleSoundFeedback = defaults.object(forKey: Keys.subtleSoundFeedback) as? Bool ?? true
        maxStepsPerTask = loadedMaxSteps
        useSetOfMark = defaults.object(forKey: Keys.useSetOfMark) as? Bool ?? true
        var loadedAvoidBT = defaults.object(forKey: Keys.avoidBluetoothMicSwitch) as? Bool ?? false
        if !defaults.bool(forKey: Keys.migratedToHeadsetMic) {
            // Switch default to use headphones mic when connected (idle A2DP bug is now fixed via lazy AVAudioEngine teardown).
            loadedAvoidBT = false
            defaults.set(false, forKey: Keys.avoidBluetoothMicSwitch)
            defaults.set(true, forKey: Keys.migratedToHeadsetMic)
        }

        hasCompletedOnboarding = defaults.bool(forKey: Keys.hasCompletedOnboarding)
        autoSyncCodexCLI = defaults.object(forKey: Keys.autoSyncCodexCLI) as? Bool ?? true
        autoSyncOpenCodeCLI = defaults.object(forKey: Keys.autoSyncOpenCodeCLI) as? Bool ?? true
        avoidBluetoothMicSwitch = loadedAvoidBT
        alwaysListenInSession = defaults.object(forKey: Keys.alwaysListenInSession) as? Bool ?? true
        autoStartLiveListening = defaults.object(forKey: Keys.autoStartLiveListening) as? Bool ?? false
        headsetButtonEnabled = defaults.object(forKey: Keys.headsetButtonEnabled) as? Bool ?? true
        learnedHeadsetCommandHex = defaults.string(forKey: Keys.learnedHeadsetCommandHex) ?? ""
        keepConversationContext = defaults.object(forKey: Keys.keepConversationContext) as? Bool ?? true
        contextMaxTurns = defaults.object(forKey: Keys.contextMaxTurns) as? Int ?? 12
        persistContextToDisk = defaults.object(forKey: Keys.persistContextToDisk) as? Bool ?? true
        speedMode = loadedSpeedMode
        mouseSpeed = loadedMouseSpeed
        toolPolicy = loadedToolPolicy
        operationMode = AgentOperationMode(rawValue: defaults.string(forKey: Keys.operationMode) ?? "") ?? .action
        hudHorizontalAlignment = HUDHorizontalAlignment(rawValue: defaults.string(forKey: Keys.hudHorizontalAlignment) ?? "") ?? .center
        doubleEscapeToStop = defaults.object(forKey: Keys.doubleEscapeToStop) as? Bool ?? true
        showAICursor = defaults.object(forKey: Keys.showAICursor) as? Bool ?? true
        privacyExcludedApps = (defaults.array(forKey: Keys.privacyExcludedApps) as? [String]) ?? Self.defaultPrivacyExcludedApps
        mcpEnabled = defaults.object(forKey: Keys.mcpEnabled) as? Bool ?? true
        launchAtLogin = defaults.bool(forKey: Keys.launchAtLogin)
    }

    private func applyLaunchAtLogin(_ enabled: Bool) {
        if #available(macOS 13.0, *) {
            do {
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            } catch {
                // Only registers when launched from a signed .app bundle.
            }
        }
    }
}
