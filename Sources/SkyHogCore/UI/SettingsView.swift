import AppKit
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "Основные"
    case aiAndVoice = "ИИ и Голос"
    case history = "История"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .aiAndVoice: return "sparkles"
        case .history: return "clock.arrow.circlepath"
        }
    }
}

struct SettingsView: View {
    let appState: AppState

    var body: some View {
        @Bindable var state = appState

        NavigationSplitView {
            List(SettingsTab.allCases, selection: $state.selectedSettingsTab) { tab in
                Label(tab.rawValue, systemImage: tab.icon)
                    .font(.system(size: 13, weight: .medium))
                    .padding(.vertical, 3)
                    .tag(tab)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 175, ideal: 190, max: 210)
        } detail: {
            Group {
                switch appState.selectedSettingsTab {
                case .general:
                    generalPane
                case .aiAndVoice:
                    aiAndVoicePane
                case .history:
                    historyPane
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 700, minHeight: 500)
        .onAppear {
            appState.permissions.refresh()
            appState.permissions.startLivePolling {
                appState.ensureMonitorRunning()
            }
            Task { await appState.refreshCachedModelSize() }
        }
        .onDisappear {
            appState.permissions.stopLivePolling()
        }
    }

    // MARK: - 1. General, Permissions & Safety

    private var generalPane: some View {
        @Bindable var settings = appState.settings
        let snap = appState.permissions.status

        return Form {
            Section("Разрешения macOS (\(snap.grantedCount)/3)") {
                HStack(spacing: 10) {
                    permRowCompact(title: "Микрофон", granted: snap.microphone) {
                        Task { await appState.permissions.requestMicrophone() }
                    }
                    permRowCompact(title: "Универсальный доступ", granted: snap.accessibility) {
                        appState.permissions.requestAccessibility()
                    }
                    permRowCompact(title: "Запись экрана", granted: snap.screenRecording) {
                        appState.permissions.requestScreenRecording()
                    }
                }
                .padding(.vertical, 2)

                HStack {
                    if !snap.allCoreGranted {
                        Button(snap.nextActionTitle) {
                            Task { await appState.permissions.grantNextMissingPermission() }
                        }
                        .skyHogGlassButton(prominent: true)

                        Button("Перезапустить SkyHog") {
                            appState.permissions.relaunchApp()
                        }
                        .skyHogGlassButton(prominent: false)
                        .help("Нужно после включения тумблера «Запись экрана»")
                    } else {
                        Label("Все разрешения активны", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(SkyHogColors.success)
                            .font(.callout)
                    }
                    Spacer()
                    Button("Показать SkyHog.app") {
                        appState.permissions.revealAppInFinder()
                    }
                    .skyHogGlassButton(prominent: false)
                }
            }

            Section("Активация и интерфейс") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Единое сочетание активации")
                            .font(.system(size: 13, weight: .medium))
                        Text("Короткое нажатие — Live-сессия Skydive (слушает постоянно + текст); удержание — быстрый голос.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    AppleBadgePill(text: "⌥ Space", tint: SkyHogColors.accentStart)
                }

                Toggle("Постоянное прослушивание в сессии (как в OpenAI Skydive)", isOn: $settings.alwaysListenInSession)

                Toggle("Включать Live-прослушивание сразу при запуске SkyHog", isOn: $settings.autoStartLiveListening)
                    .onChange(of: settings.autoStartLiveListening) { _, enabled in
                        if enabled && !appState.isLiveSessionActive && !appState.isPaused {
                            appState.startLiveSession(focusTextField: false)
                        }
                    }

                Text("Пока Live-панель открыта, просто говорите команды и правки («стоп», «пауза», «левее», «отбой») без нажатий клавиш. Клик по микрофону или закрытие панели сразу освобождает Bluetooth A2DP.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("Удержание ⌥Space для голоса")
                    Slider(
                        value: Binding(
                            get: { Double(settings.optionSpaceHoldThresholdMs) },
                            set: {
                                settings.optionSpaceHoldThresholdMs = Int($0)
                                appState.applyMonitorSettings()
                            }
                        ),
                        in: 140...360,
                        step: 10
                    )
                    Text("\(settings.optionSpaceHoldThresholdMs) мс")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }

                Picker("Позиция HUD", selection: $settings.hudPosition) {
                    ForEach(HUDPosition.allCases) { pos in
                        Text(pos.displayName).tag(pos)
                    }
                }

                Picker("Горизонтальное выравнивание HUD", selection: $settings.hudHorizontalAlignment) {
                    ForEach(HUDHorizontalAlignment.allCases) { align in
                        Text(align.displayName).tag(align)
                    }
                }

                Picker("Скорость курсора (Mouse Speed)", selection: $settings.mouseSpeed) {
                    ForEach(MouseSpeed.allCases) { speed in
                        Text(speed.displayName).tag(speed)
                    }
                }
                .onChange(of: settings.mouseSpeed) { _, _ in
                    appState.applyMonitorSettings()
                }

                Picker("Инструменты агента", selection: $settings.toolPolicy) {
                    ForEach(ToolExecutionPolicy.allCases) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }

                Text(settings.toolPolicy.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Показывать AI-курсор с бейджем действия (как в Skydive)", isOn: $settings.showAICursor)
                    .onChange(of: settings.showAICursor) { _, _ in
                        appState.applyMonitorSettings()
                    }

                Toggle("Тихие системные звуки отклика", isOn: $settings.subtleSoundFeedback)
                Toggle("Запускать при входе в macOS", isOn: $settings.launchAtLogin)
            }

            Section("Безопасность, Privacy Shield и диагностика") {
                Picker("Подтверждение действий", selection: $settings.safetyMode) {
                    ForEach(SafetyMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Toggle("Мягкая пауза при движении физической мыши", isOn: $settings.mouseTakeoverKillSwitch)
                    .onChange(of: settings.mouseTakeoverKillSwitch) { _, _ in
                        appState.applyMonitorSettings()
                    }

                Toggle("Двойной Escape для экстренной остановки (одиночный Esc не мешает меню)", isOn: $settings.doubleEscapeToStop)
                    .onChange(of: settings.doubleEscapeToStop) { _, _ in
                        appState.applyMonitorSettings()
                    }

                Toggle("Метки элементов Set-of-Mark (#id) + Vision OCR", isOn: $settings.useSetOfMark)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Privacy Shield — скрывать окна от скриншотов и Accessibility:")
                        .font(.system(size: 12, weight: .medium))
                    TextField(
                        "Через запятую: 1Password, Passwords, Keychain Access…",
                        text: Binding(
                            get: { settings.privacyExcludedApps.joined(separator: ", ") },
                            set: { raw in
                                settings.privacyExcludedApps = raw
                                    .components(separatedBy: ",")
                                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                    .filter { !$0.isEmpty }
                            }
                        )
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                    Text("Окна этих приложений вырезаются прямо в ScreenCaptureKit и физически не попадают в модель.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Label(
                        appState.isEventTapActive ? "Перехват ⌥Space активен" : "Перехват ⌥Space не запущен",
                        systemImage: appState.isEventTapActive ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(appState.isEventTapActive ? SkyHogColors.success : SkyHogColors.warning)
                    Spacer()
                    Button("Лог в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([SkyHogLogger.logFileURL])
                    }
                    .skyHogGlassButton(prominent: false)
                    Button("Перезапустить перехват") {
                        appState.ensureMonitorRunning()
                        appState.fnKeyMonitor.restart()
                    }
                    .skyHogGlassButton(prominent: false)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Основные")
    }

    private func permRowCompact(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .foregroundStyle(granted ? SkyHogColors.success : SkyHogColors.warning)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .skyHogLiquidGlass(
                in: Capsule(style: .continuous),
                tint: (granted ? SkyHogColors.success : SkyHogColors.warning).opacity(0.14),
                interactive: true,
                floatingShadow: false
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 2. ChatGPT Plus & Local Voice STT

    private var aiAndVoicePane: some View {
        @Bindable var settings = appState.settings
        @Bindable var state = appState

        return Form {
            Section("Подписка ChatGPT Plus") {
                if let session = appState.authSession {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(SkyHogColors.brandGradient)
                                .frame(width: 36, height: 36)
                            Image(systemName: "person.fill.checkmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(session.email ?? "Аккаунт ChatGPT")
                                    .font(.system(size: 13.5, weight: .semibold))
                                AppleBadgePill(text: session.planDisplayBadge, tint: SkyHogColors.success)
                            }
                            Text(session.source.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Выйти", role: .destructive) {
                            Task { await appState.signOut() }
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        Button {
                            Task { await appState.signInWithChatGPT() }
                        } label: {
                            if appState.isSigningIn {
                                ProgressView().controlSize(.small)
                            } else {
                                Label("Войти через ChatGPT", systemImage: "arrow.up.right.square")
                            }
                        }
                        .skyHogGlassButton(prominent: true)
                        .disabled(appState.isSigningIn)

                        Button("Импорт ~/.codex/auth.json") {
                            Task { await appState.importFromCodexCLI() }
                        }
                        .skyHogGlassButton(prominent: false)
                    }
                }

                if let err = appState.authErrorMessage {
                    Text(err).font(.caption).foregroundStyle(SkyHogColors.danger)
                }
            }

            Section("Подписка OpenCode Go") {
                if let ocSession = appState.openCodeSession {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(LinearGradient(colors: [Color.indigo, Color.cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                                .frame(width: 36, height: 36)
                            Image(systemName: "bolt.horizontal.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 8) {
                                Text(ocSession.email ?? ocSession.orgName ?? "Аккаунт OpenCode")
                                    .font(.system(size: 13.5, weight: .semibold))
                                AppleBadgePill(text: ocSession.planDisplayBadge, tint: SkyHogColors.success)
                            }
                            Text("\(ocSession.source.displayName) • \(appState.openCodeModels.count) моделей")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Обновить") {
                            Task { await appState.importOpenCodeGoFromCLI() }
                        }
                        .skyHogGlassButton(prominent: false)
                        .help("Перечитать актуальный токен из OpenCode CLI")

                        Button("Выйти", role: .destructive) {
                            Task { await appState.signOutOpenCodeGo() }
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Button {
                                Task { await appState.importOpenCodeGoFromCLI() }
                            } label: {
                                Label("Подключить из OpenCode CLI", systemImage: "bolt.horizontal.fill")
                            }
                            .skyHogGlassButton(prominent: true)

                            Button("Консоль opencode.ai") {
                                if let url = URL(string: "https://opencode.ai/console") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                            .skyHogGlassButton(prominent: false)
                        }

                        HStack(spacing: 8) {
                            SecureField("Или введите API-ключ OpenCode (oc_sk_…)", text: $state.openCodeAPIKeyDraft)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit {
                                    Task { await appState.saveOpenCodeGoAPIKey() }
                                }
                            Button("Сохранить") {
                                Task { await appState.saveOpenCodeGoAPIKey() }
                            }
                            .skyHogGlassButton(prominent: false)
                            .disabled(appState.openCodeAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }

                        Text("Автоматически подхватывает подписку из ~/.local/share/opencode/opencode.db или Personal API Key.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let ocErr = appState.openCodeErrorMessage {
                    Text(ocErr).font(.caption).foregroundStyle(SkyHogColors.danger)
                }
            }

            Section("Контекст между запросами") {
                Toggle("Сохранять контекст диалога между командами", isOn: $settings.keepConversationContext)

                if settings.keepConversationContext {
                    Picker("Глубина памяти", selection: $settings.contextMaxTurns) {
                        Text("6 ходов").tag(6)
                        Text("12 ходов (рекомендуется)").tag(12)
                        Text("20 ходов").tag(20)
                    }

                    Toggle("Сохранять контекст после перезапуска SkyHog", isOn: $settings.persistContextToDisk)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(appState.contextTurnsCount == 0
                                 ? "Контекст сейчас чистый"
                                 : "Сохранено ходов в памяти: \(appState.contextTurnsCount)")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("Чтобы сбросить голосом, скажите «новый диалог» или «сбрось контекст».")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Сбросить контекст") {
                            appState.clearConversationContext(showToast: true)
                        }
                        .skyHogGlassButton(prominent: false)
                        .disabled(appState.contextTurnsCount == 0)
                    }
                }
            }

            Section("Модели Computer Use (OpenCode Go + ChatGPT Plus)") {
                Picker("Основная модель", selection: $settings.primaryModel) {
                    Section("OpenCode Go (рекомендуется)") {
                        ForEach(appState.openCodeModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                    Section("ChatGPT Plus") {
                        ForEach(appState.chatGPTModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                }

                Picker("Модель эскалации (при застревании)", selection: $settings.escalationModel) {
                    Section("OpenCode Go") {
                        ForEach(appState.openCodeModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                    Section("ChatGPT Plus") {
                        ForEach(appState.chatGPTModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                }

                Picker("Режим скорости (Skydive Tiers)", selection: $settings.speedMode) {
                    ForEach(ExecutionSpeedMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(settings.speedMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker("Режим работы по умолчанию", selection: $settings.operationMode) {
                    ForEach(AgentOperationMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: settings.operationMode) { _, newValue in
                    appState.activeOperationMode = newValue
                }

                if !appState.isPrimaryProviderConnected {
                    Label(
                        "Выбрана модель \(appState.activePrimaryProvider.displayName) — подключите эту подписку выше.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(SkyHogColors.warning)
                }

                Picker("Глубина рассуждения (Balanced/Thorough)", selection: $settings.reasoningEffort) {
                    ForEach(ReasoningEffort.allCases) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                }

                HStack {
                    Stepper("Макс. шагов: \(settings.maxStepsPerTask)", value: $settings.maxStepsPerTask, in: 5...35)
                    Spacer()
                    if !appState.lastCacheHitSummary.isEmpty {
                        AppleBadgePill(text: appState.lastCacheHitSummary, tint: SkyHogColors.success)
                    }
                    Button {
                        Task { await appState.refreshAvailableModels() }
                    } label: {
                        if appState.isRefreshingModels {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Обновить модели", systemImage: "arrow.clockwise")
                        }
                    }
                    .skyHogGlassButton(prominent: false)
                    .disabled(appState.isRefreshingModels)
                }
            }

            Section("MCP-серверы (локальные и удалённые инструменты)") {
                Toggle("Подключать MCP из ~/.config/opencode/opencode.json и SkyHog mcp.json", isOn: $settings.mcpEnabled)
                    .onChange(of: settings.mcpEnabled) { _, _ in
                        Task { await appState.reloadMCPServers() }
                    }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.mcpTools.isEmpty
                             ? "Активных MCP-инструментов: 0"
                             : "Подключено серверов: \(appState.mcpConnectedServers.count)/\(appState.mcpServers.count) • Инструментов: \(appState.mcpTools.count)")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("Конфиг: ~/.config/opencode/opencode.json или ~/Library/Application Support/SkyHog/mcp.json")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await appState.reloadMCPServers() }
                    } label: {
                        if appState.isReloadingMCP {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Перезагрузить MCP", systemImage: "arrow.clockwise")
                        }
                    }
                    .skyHogGlassButton(prominent: false)
                    .disabled(!settings.mcpEnabled || appState.isReloadingMCP)
                }
            }

            Section("Голос (Apple Speech — встроенный, без нагрева)") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(appState.sttState.shortLabel)
                                .font(.system(size: 13, weight: .semibold))
                            AppleBadgePill(text: "Мгновенный", tint: SkyHogColors.success)
                        }
                        Text("Нативный движок macOS: отклик ~100 мс, 0 МБ в RAM, без нагрева ноутбука, со словарём установленных приложений.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(appState.isLiveSessionActive ? "Выкл. Live" : "Вкл. Live") {
                        if appState.isLiveSessionActive {
                            appState.endLiveSession()
                        } else {
                            appState.startLiveSession(focusTextField: false)
                        }
                    }
                    .skyHogGlassButton(prominent: !appState.isLiveSessionActive)
                }

                Picker("Язык распознавания", selection: $settings.sttLanguage) {
                    ForEach(STTLanguageMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Toggle("Принудительно писать с микрофона Mac (не использовать микрофон наушников)", isOn: $settings.avoidBluetoothMicSwitch)

                if appState.cachedModelSizeBytes > 0 {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Старый кэш WhisperKit на диске")
                                .font(.system(size: 12.5, weight: .medium))
                            Text("Занимает \(ByteCountFormatter.string(fromByteCount: appState.cachedModelSizeBytes, countStyle: .file)) — больше не используется.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Удалить кэш", role: .destructive) {
                            Task { await appState.clearSTTCache() }
                        }
                    }
                }
            }

            Section("Кнопка ИИ на наушниках (Nothing Headphone / Bluetooth)") {
                Toggle("Запускать SkyHog кнопкой ассистента на наушниках", isOn: $settings.headsetButtonEnabled)
                    .onChange(of: settings.headsetButtonEnabled) { _, _ in
                        appState.applyMonitorSettings()
                    }

                HStack {
                    Image(systemName: "headphones")
                        .foregroundStyle(SkyHogColors.accentStart)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.headsetStatusText)
                            .font(.system(size: 12.5, weight: .medium))
                        if appState.isLearningHeadsetButton {
                            Text("Нажмите кнопку ИИ на наушниках прямо сейчас…")
                                .font(.caption)
                                .foregroundStyle(SkyHogColors.warning)
                        } else if !settings.learnedHeadsetCommandHex.isEmpty {
                            Text("Обученный сигнал: \(appState.learnedButtonSummary.isEmpty ? settings.learnedHeadsetCommandHex : appState.learnedButtonSummary)")
                                .font(.caption)
                                .foregroundStyle(SkyHogColors.success)
                        } else {
                            Text("Поддерживает Nothing NT LINK (RFCOMM ch 15), HFP AT+BVRA и HID. Запись завершается автоматически по паузе 1.25 с.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button(appState.isLearningHeadsetButton ? "Отмена" : "Обучить кнопку") {
                        appState.toggleHeadsetButtonLearning()
                    }
                    .skyHogGlassButton(prominent: false)
                    .disabled(!settings.headsetButtonEnabled)

                    if !settings.learnedHeadsetCommandHex.isEmpty {
                        Button("Сброс") {
                            appState.resetLearnedHeadsetButton()
                        }
                        .skyHogGlassButton(prominent: false)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("ИИ и Голос")
    }

    private func modelPickerLabel(_ model: CodexModelInfo) -> String {
        let visionTag = model.supportsImages ? "" : " • без зрения"
        return "\(model.displayName) (\(model.upstreamModelId))\(visionTag)"
    }

    // MARK: - 3. History

    private var historyPane: some View {
        @Bindable var state = appState
        let query = appState.historySearchText
        let filtered = appState.history.filter { item in
            query.isEmpty ||
            item.prompt.localizedCaseInsensitiveContains(query) ||
            item.finalAnswer.localizedCaseInsensitiveContains(query)
        }

        return VStack(spacing: 0) {
            HStack {
                TextField("Поиск по истории задач…", text: $state.historySearchText)
                    .textFieldStyle(.roundedBorder)
                Button("Очистить", role: .destructive) {
                    appState.clearHistory()
                }
                .disabled(appState.history.isEmpty)
            }
            .padding(14)

            Divider()

            if filtered.isEmpty {
                ContentUnavailableView(
                    "История пока пуста",
                    systemImage: "clock",
                    description: Text("Нажмите или удерживайте ⌥Space — шаги появятся здесь.")
                )
            } else {
                List(filtered) { item in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(item.finalAnswer)
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding(.bottom, 4)

                            ForEach(item.steps) { step in
                                HStack(spacing: 8) {
                                    Image(systemName: step.kind.symbolName)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 14)
                                    Text("\(step.index). \(step.title)")
                                        .font(.caption)
                                    Spacer()
                                    if let ms = step.durationMs {
                                        Text("\(ms) мс")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.prompt)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                                HStack(spacing: 6) {
                                    Text(item.timestamp.formatted(date: .abbreviated, time: .shortened))
                                    Text("•")
                                    Text(appState.displayName(forModelSlug: item.modelSlug))
                                    if let stt = item.sttDurationMs {
                                        Text("• STT \(stt) мс")
                                    }
                                    Text("• \(String(format: "%.1f с", Double(item.totalDurationMs) / 1000.0))")
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                appState.runTextCommand(item.prompt)
                            } label: {
                                Image(systemName: "play.circle")
                                    .font(.system(size: 15))
                            }
                            .buttonStyle(.plain)
                            .help("Повторить задачу")
                        }
                    }
                }
            }
        }
        .navigationTitle("История")
    }
}
