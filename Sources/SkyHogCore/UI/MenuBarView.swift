import AppKit
import SwiftUI

struct MenuBarView: View {
    let appState: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        @Bindable var state = appState

        VStack(alignment: .leading, spacing: 11) {
            // Header
            HStack(spacing: 9) {
                ZStack {
                    Circle()
                        .fill(SkyHogColors.brandGradient)
                        .frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1.5) {
                    Text("SkyHog")
                        .font(.system(size: 13.5, weight: .semibold))
                    HStack(spacing: 4.5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                        Text(statusSubtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                SkyHogGlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        Button {
                            if appState.isLiveSessionActive {
                                appState.endLiveSession()
                            } else {
                                appState.startLiveSession(focusTextField: false)
                            }
                        } label: {
                            Image(systemName: appState.isLiveSessionActive ? (appState.isLiveMicActive ? "waveform" : "mic.slash.fill") : "waveform.badge.mic")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(appState.isLiveSessionActive ? (appState.isLiveMicActive ? SkyHogColors.success : SkyHogColors.warning) : SkyHogColors.accentStart)
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .skyHogLiquidGlass(
                            in: Circle(),
                            tint: appState.isLiveMicActive ? SkyHogColors.success.opacity(0.18) : nil,
                            interactive: true,
                            floatingShadow: false
                        )
                        .help(appState.isLiveSessionActive ? "Завершить постоянное прослушивание (Skydive Live)" : "Включить постоянное прослушивание (Skydive Live)")

                        Button {
                            appState.isPaused.toggle()
                        } label: {
                            Image(systemName: appState.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(appState.isPaused ? SkyHogColors.warning : .primary.opacity(0.8))
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .skyHogLiquidGlass(in: Circle(), interactive: true, floatingShadow: false)
                        .help(appState.isPaused ? "Возобновить перехват" : "Поставить на паузу")

                        Button {
                            openSettingsWindow()
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.primary.opacity(0.8))
                                .frame(width: 26, height: 26)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .skyHogLiquidGlass(in: Circle(), interactive: true, floatingShadow: false)
                        .help("Настройки SkyHog")
                    }
                }
            }

            // Liquid Glass Capsule Command Bar
            HStack(spacing: 7) {
                Image(systemName: appState.settings.operationMode.symbolName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(appState.settings.operationMode == .guide ? SkyHogColors.accentEnd : SkyHogColors.accentStart)

                TextField("Команда (⌥Space)…", text: $state.quickPromptText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .onSubmit {
                        submitQuickPrompt()
                    }

                if !appState.quickPromptText.isEmpty {
                    Button {
                        submitQuickPrompt()
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 16))
                            .foregroundStyle(SkyHogColors.accentStart)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7.5)
            .skyHogLiquidGlass(in: Capsule(style: .continuous), interactive: true, floatingShadow: false)

            // Skydive Quick Mode & Speed Controls (Action/Guide + Fastest/Balanced/Thorough)
            HStack(spacing: 6) {
                Button {
                    let next: AgentOperationMode = (appState.settings.operationMode == .action) ? .guide : .action
                    appState.settings.operationMode = next
                    appState.activeOperationMode = next
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: appState.settings.operationMode.symbolName)
                            .font(.system(size: 10, weight: .semibold))
                        Text(appState.settings.operationMode.displayName)
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .foregroundStyle(appState.settings.operationMode == .guide ? SkyHogColors.accentEnd : .primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(appState.settings.operationMode == .guide ? SkyHogColors.accentEnd.opacity(0.14) : Color.primary.opacity(0.05))
                    )
                }
                .buttonStyle(.plain)
                .help("Переключить режим: Действие или Гид (рисование подсказок на экране)")

                Menu {
                    ForEach(ExecutionSpeedMode.allCases) { speed in
                        Button {
                            appState.settings.speedMode = speed
                        } label: {
                            if appState.settings.speedMode == speed {
                                Label(speed.displayName, systemImage: "checkmark")
                            } else {
                                Text(speed.displayName)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: appState.settings.speedMode.symbolName)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SkyHogColors.accentStart)
                        Text(appState.settings.speedMode.shortLabel)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .frame(maxWidth: .infinity)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .help(appState.settings.speedMode.description)

                Button {
                    appState.settings.toolPolicy = (appState.settings.toolPolicy == .skydiveVisual) ? .extendedWithShell : .skydiveVisual
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: appState.settings.toolPolicy == .skydiveVisual ? "macwindow" : "terminal")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(appState.settings.toolPolicy == .skydiveVisual ? "GUI" : "+Sh")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(appState.settings.toolPolicy == .skydiveVisual ? SkyHogColors.accentStart : SkyHogColors.warning)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4.5)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((appState.settings.toolPolicy == .skydiveVisual ? SkyHogColors.accentStart : SkyHogColors.warning).opacity(0.12))
                    )
                }
                .buttonStyle(.plain)
                .help(appState.settings.toolPolicy.description)

                if appState.hasActiveAnnotations {
                    Button {
                        appState.clearScreenAnnotations()
                    } label: {
                        Image(systemName: "eraser.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(SkyHogColors.accentEnd)
                            .frame(width: 26, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(SkyHogColors.accentEnd.opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)
                    .help("Стереть рисунки с экрана")
                }
            }

            // Multi-Turn Conversation Context Pill
            if appState.settings.keepConversationContext {
                HStack(spacing: 7) {
                    Image(systemName: "bubble.left.and.bubble.right.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(appState.contextTurnsCount > 0 ? SkyHogColors.accentStart : .secondary)

                    VStack(alignment: .leading, spacing: 0.5) {
                        Text(contextStatusTitle)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                        if appState.contextTurnsCount > 0 && !appState.lastContextPrompt.isEmpty {
                            Text("Последнее: \(appState.lastContextPrompt)")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if appState.contextTurnsCount > 0 {
                        Button("Новый") {
                            appState.clearConversationContext(showToast: true)
                        }
                        .skyHogGlassButton(prominent: false)
                        .controlSize(.mini)
                        .help("Сбросить контекст диалога (или скажите «новый диалог»)")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6.5)
                .background(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
            }

            // Compact Readiness & Quick Model Switcher
            VStack(spacing: 4) {
                // 1-Click Model Picker (OpenCode Go first!)
                Menu {
                    Section("OpenCode Go" + (appState.openCodeSession == nil ? " (не подключён)" : "")) {
                        ForEach(appState.openCodeModels) { model in
                            Button {
                                appState.settings.primaryModel = model.slug
                            } label: {
                                let label = model.supportsImages ? model.displayName : "\(model.displayName) (текст)"
                                if appState.settings.primaryModel == model.slug {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }

                    Section("ChatGPT Plus" + (appState.authSession == nil ? " (не подключён)" : "")) {
                        ForEach(appState.chatGPTModels) { model in
                            Button {
                                appState.settings.primaryModel = model.slug
                            } label: {
                                if appState.settings.primaryModel == model.slug {
                                    Label(model.displayName, systemImage: "checkmark")
                                } else {
                                    Text(model.displayName)
                                }
                            }
                        }
                    }

                    Divider()

                    Button("Настройки подписок…") {
                        openSettingsWindow()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: appState.activePrimaryProvider == .openCodeGo ? "bolt.horizontal.fill" : "sparkles")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(appState.isPrimaryProviderConnected ? SkyHogColors.accentStart : SkyHogColors.warning)
                            .frame(width: 15)
                        Text("Модель")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(appState.displayName(forModelSlug: appState.settings.primaryModel))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(appState.isPrimaryProviderConnected ? .secondary : SkyHogColors.warning)
                            .lineLimit(1)
                        AppleBadgePill(
                            text: appState.activePrimaryProvider.shortBadge,
                            tint: appState.isPrimaryProviderConnected ? SkyHogColors.accentStart : SkyHogColors.warning
                        )
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5.5)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)

                readinessRow(
                    icon: "person.crop.circle.badge.checkmark",
                    title: "Подписки",
                    value: providersSummaryLabel,
                    ok: appState.isPrimaryProviderConnected
                ) {
                    appState.selectedSettingsTab = .aiAndVoice
                    openSettingsWindow()
                }

                readinessRow(
                    icon: "waveform",
                    title: "Голос",
                    value: appState.sttState.shortLabel,
                    ok: appState.sttState.isReadyForVoice
                ) {
                    appState.selectedSettingsTab = .aiAndVoice
                    openSettingsWindow()
                }

                readinessRow(
                    icon: "hand.raised.fill",
                    title: "Доступ macOS",
                    value: appState.permissions.status.allCoreGranted
                        ? "Готово (3/3)"
                        : "\(appState.permissions.status.grantedCount)/3 — \(appState.permissions.status.nextActionTitle)",
                    ok: appState.permissions.status.allCoreGranted
                ) {
                    if appState.permissions.status.allCoreGranted {
                        openOnboardingWindow()
                    } else {
                        Task { await appState.permissions.grantNextMissingPermission() }
                    }
                }
            }

            // Recent Tasks
            if !appState.history.isEmpty {
                Divider().opacity(0.35)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Последние задачи")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    ForEach(appState.history.prefix(3)) { item in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(outcomeColor(item.outcome))
                                .frame(width: 5.5, height: 5.5)

                            VStack(alignment: .leading, spacing: 0.5) {
                                Text(item.prompt)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Text("\(item.steps.count) шагов • \(appState.displayName(forModelSlug: item.modelSlug))")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }

                            Spacer(minLength: 4)

                            Button {
                                appState.runTextCommand(item.prompt)
                            } label: {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 22, height: 22)
                                    .contentShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .skyHogLiquidGlass(in: Circle(), interactive: true, floatingShadow: false)
                            .help("Повторить задачу")
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Divider().opacity(0.35)

            // Footer
            HStack {
                Button("Мастер настройки") {
                    openOnboardingWindow()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)

                Spacer()

                Button("Выйти") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 314)
        .onAppear {
            appState.ensureMonitorRunning()
            appState.syncContextState()
        }
    }

    private var contextStatusTitle: String {
        let count = appState.contextTurnsCount
        guard count > 0 else {
            return "Контекст: чистый"
        }
        let mod100 = count % 100
        let mod10 = count % 10
        let word: String
        if (11...14).contains(mod100) {
            word = "ходов"
        } else if mod10 == 1 {
            word = "ход"
        } else if (2...4).contains(mod10) {
            word = "хода"
        } else {
            word = "ходов"
        }
        return "Контекст: \(count) \(word)"
    }

    private var providersSummaryLabel: String {
        switch (appState.authSession != nil, appState.openCodeSession != nil) {
        case (true, true): return "ChatGPT + Go"
        case (true, false): return "ChatGPT Plus"
        case (false, true): return "OpenCode Go"
        case (false, false): return "Не подключены"
        }
    }

    private var statusColor: Color {
        if appState.isPaused { return SkyHogColors.warning }
        if !appState.isPrimaryProviderConnected || !appState.permissions.status.allCoreGranted {
            return SkyHogColors.warning
        }
        return SkyHogColors.success
    }

    private var statusSubtitle: String {
        if appState.isPaused { return "На паузе" }
        if !appState.isPrimaryProviderConnected {
            return "Подключите \(appState.activePrimaryProvider.displayName)"
        }
        if !appState.permissions.status.allCoreGranted { return "Выдайте права macOS" }
        if appState.isLiveSessionActive && appState.isLiveMicActive {
            return "Слушаю постоянно (Skydive Live)"
        }
        if appState.isLiveSessionActive {
            return "Live-сессия (микрофон выкл.)"
        }
        return "⌥Space — Live-сессия (удержать — голос)"
    }

    private func readinessRow(
        icon: String,
        title: String,
        value: String,
        ok: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(ok ? SkyHogColors.accentStart : SkyHogColors.warning)
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                Spacer()
                Text(value)
                    .font(.system(size: 11))
                    .foregroundStyle(ok ? .secondary : SkyHogColors.warning)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
        .buttonStyle(.plain)
    }

    private func outcomeColor(_ outcome: TaskOutcome) -> Color {
        switch outcome {
        case .succeeded: return SkyHogColors.success
        case .failed: return SkyHogColors.danger
        case .cancelled: return SkyHogColors.warning
        }
    }

    private func submitQuickPrompt() {
        let prompt = appState.quickPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        appState.quickPromptText = ""
        appState.runTextCommand(prompt)
    }

    private func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "settings")
    }

    private func openOnboardingWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "onboarding")
    }
}
