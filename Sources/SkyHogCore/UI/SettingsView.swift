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
                    Button("Клавиатура (Fn)…") {
                        appState.permissions.openKeyboardSettings()
                    }
                    .skyHogGlassButton(prominent: false)
                }
            }

            Section("Активация и интерфейс") {
                Picker("Клавиша Push-to-Talk", selection: $settings.triggerMode) {
                    ForEach(TriggerMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: settings.triggerMode) { _, _ in
                    appState.applyMonitorSettings()
                }

                HStack {
                    Text("Порог удержания Fn")
                    Slider(
                        value: Binding(
                            get: { Double(settings.fnHoldThresholdMs) },
                            set: {
                                settings.fnHoldThresholdMs = Int($0)
                                appState.applyMonitorSettings()
                            }
                        ),
                        in: 80...300,
                        step: 10
                    )
                    Text("\(settings.fnHoldThresholdMs) мс")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }

                Picker("Позиция HUD", selection: $settings.hudPosition) {
                    ForEach(HUDPosition.allCases) { pos in
                        Text(pos.displayName).tag(pos)
                    }
                }

                Toggle("Тихие системные звуки отклика", isOn: $settings.subtleSoundFeedback)
                Toggle("Запускать при входе в macOS", isOn: $settings.launchAtLogin)
            }

            Section("Безопасность и диагностика") {
                Picker("Подтверждение действий", selection: $settings.safetyMode) {
                    ForEach(SafetyMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Toggle("Стоп агента при движении физической мыши (Kill-Switch)", isOn: $settings.mouseTakeoverKillSwitch)
                    .onChange(of: settings.mouseTakeoverKillSwitch) { _, _ in
                        appState.applyMonitorSettings()
                    }

                Toggle("Метки элементов Set-of-Mark (#id) на скриншотах", isOn: $settings.useSetOfMark)

                HStack {
                    Label(
                        appState.isEventTapActive ? "Перехват Fn активен" : "Перехват Fn не запущен",
                        systemImage: appState.isEventTapActive ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .foregroundStyle(appState.isEventTapActive ? SkyHogColors.success : SkyHogColors.warning)
                    Spacer()
                    Button("Лог в Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([SkyHogLogger.logFileURL])
                    }
                    .skyHogGlassButton(prominent: false)
                    Button("Перезапустить Fn") {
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

            Section("Модели Computer Use") {
                Picker("Основная модель", selection: $settings.primaryModel) {
                    Section("ChatGPT Plus") {
                        ForEach(appState.chatGPTModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                    Section("OpenCode Go") {
                        ForEach(appState.openCodeModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                }

                Picker("Модель эскалации", selection: $settings.escalationModel) {
                    Section("ChatGPT Plus") {
                        ForEach(appState.chatGPTModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                    Section("OpenCode Go") {
                        ForEach(appState.openCodeModels) { model in
                            Text(modelPickerLabel(model)).tag(model.slug)
                        }
                    }
                }

                if !appState.isPrimaryProviderConnected {
                    Label(
                        "Выбрана модель \(appState.activePrimaryProvider.displayName) — подключите эту подписку выше.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(SkyHogColors.warning)
                }

                Picker("Скорость / Рассуждение", selection: $settings.reasoningEffort) {
                    ForEach(ReasoningEffort.allCases) { effort in
                        Text(effort.displayName).tag(effort)
                    }
                }

                HStack {
                    Stepper("Макс. шагов: \(settings.maxStepsPerTask)", value: $settings.maxStepsPerTask, in: 5...30)
                    Spacer()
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

            Section("Голос (WhisperKit на Apple Neural Engine)") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.sttState.shortLabel)
                            .font(.system(size: 13, weight: .semibold))
                        if case .downloading(let progress, let status) = appState.sttState {
                            ProgressView(value: progress)
                            Text(status).font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text("Кэш: \(ByteCountFormatter.string(fromByteCount: appState.cachedModelSizeBytes, countStyle: .file)) • Выгрузка при простое: \(settings.idleUnloadMinutes) мин")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Прогреть") {
                        Task { await appState.prepareSelectedSTTModel() }
                    }
                    Button("Очистить", role: .destructive) {
                        Task { await appState.clearSTTCache() }
                    }
                }

                Picker("Модель голоса", selection: $settings.sttPreset) {
                    ForEach(STTModelPreset.allCases) { preset in
                        Text("\(preset.displayName) (~\(preset.approximateSizeMB) МБ)").tag(preset)
                    }
                }
                .onChange(of: settings.sttPreset) { _, _ in
                    Task { await appState.prepareSelectedSTTModel() }
                }

                Picker("Язык распознавания", selection: $settings.sttLanguage) {
                    ForEach(STTLanguageMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Toggle("Принудительно писать с микрофона Mac (не использовать микрофон наушников)", isOn: $settings.avoidBluetoothMicSwitch)

                Picker("Выгружать из RAM при простое", selection: $settings.idleUnloadMinutes) {
                    Text("15 мин").tag(15)
                    Text("30 мин").tag(30)
                    Text("60 мин").tag(60)
                    Text("Не выгружать").tag(0)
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
                    description: Text("Зажмите Fn и скажите задачу — шаги появятся здесь.")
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
