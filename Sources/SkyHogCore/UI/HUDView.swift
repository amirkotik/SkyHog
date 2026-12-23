import AppKit
import SwiftUI

/// Ultra-compact 1-to-1 Apple macOS 26/27 Liquid Glass floating HUD (full Skydive UX parity).
struct HUDView: View {
    let appState: AppState
    @Namespace private var glassNamespace
    @FocusState private var isCommandFieldFocused: Bool

    var body: some View {
        SkyHogGlassContainer(spacing: 8) {
            Group {
                switch appState.hudPhase {
                case .hidden:
                    EmptyView()
                case .commandInput:
                    commandInputPill
                case .listening:
                    listeningPill
                case .steering:
                    steeringPill
                case .transcribing:
                    transcribingPill
                case .thinking, .executing:
                    executionPill
                case .paused:
                    pausedPill
                case .awaitingConfirmation:
                    confirmationCard
                case .completed:
                    resultCard(isError: false)
                case .notice:
                    noticePill
                case .error:
                    resultCard(isError: true)
                }
            }
        }
        .animation(SkyHogMotion.morph, value: appState.hudPhase)
    }

    // MARK: - 0. Skydive Floating Live & Command Pill (`⌥Space` + Live Always-Listening + `⌘D`)

    private var commandInputPill: some View {
        @Bindable var state = appState

        return HStack(spacing: 6) {
            SkyHogGlassCapsule(
                accentTint: appState.isUserCurrentlySpeaking ? SkyHogColors.accentStart.opacity(0.14) : nil
            ) {
                HStack(spacing: 7) {
                    // Action / Guide quick pill toggle
                    Button {
                        let next: AgentOperationMode = (appState.settings.operationMode == .action) ? .guide : .action
                        appState.settings.operationMode = next
                        appState.activeOperationMode = next
                    } label: {
                        Image(systemName: appState.settings.operationMode.symbolName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(appState.settings.operationMode == .guide ? SkyHogColors.accentEnd : SkyHogColors.accentStart)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle()
                                    .fill((appState.settings.operationMode == .guide ? SkyHogColors.accentEnd : SkyHogColors.accentStart).opacity(0.14))
                            )
                    }
                    .buttonStyle(.plain)
                    .help(appState.settings.operationMode == .guide ? "Режим Гид (рисует подсказки без кликов) — нажмите для Действия" : "Режим Действие — нажмите для режима Гид")

                    // Skydive Live reactive voice indicator inside the pill (click to send immediately or mute/unmute)
                    if appState.isLiveMicActive {
                        Button {
                            appState.toggleVoiceInCommandBar()
                        } label: {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(appState.isUserCurrentlySpeaking ? SkyHogColors.accentStart : SkyHogColors.success)
                                    .frame(width: 5.5, height: 5.5)
                                WaveformView(
                                    levels: appState.waveformLevels,
                                    maxHeight: appState.isUserCurrentlySpeaking ? 14 : 10,
                                    barCount: 7
                                )
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 3)
                            .background(
                                Capsule(style: .continuous)
                                    .fill((appState.isUserCurrentlySpeaking ? SkyHogColors.accentStart : SkyHogColors.success).opacity(0.12))
                            )
                        }
                        .buttonStyle(.plain)
                        .help(appState.isUserCurrentlySpeaking ? "Нажмите, чтобы отправить фразу сразу" : "Слушаю постоянно — нажмите, чтобы выключить микрофон (⌘D)")
                    }

                    TextField(
                        commandInputPlaceholder,
                        text: $state.commandInputText
                    )
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .frame(width: appState.isLiveMicActive ? 186 : 215)
                    .focused($isCommandFieldFocused)
                    .onSubmit {
                        appState.submitCommandBarPrompt()
                    }
                    .onAppear {
                        if appState.commandBarWantsKeyboardFocus {
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
                                if appState.commandBarWantsKeyboardFocus {
                                    isCommandFieldFocused = true
                                }
                            }
                        }
                    }
                    .onChange(of: appState.commandBarWantsKeyboardFocus) { _, wantsFocus in
                        if isCommandFieldFocused != wantsFocus {
                            isCommandFieldFocused = wantsFocus
                        }
                    }
                    .onChange(of: isCommandFieldFocused) { _, focused in
                        appState.setCommandFieldFocused(focused)
                    }

                    if !appState.commandInputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            appState.submitCommandBarPrompt()
                        } label: {
                            Image(systemName: "arrow.up.circle.fill")
                                .font(.system(size: 17))
                                .foregroundStyle(SkyHogColors.accentStart)
                        }
                        .buttonStyle(.plain)
                    } else {
                        // Toggle live mic / voice (Cmd+D)
                        Button {
                            appState.toggleVoiceInCommandBar()
                        } label: {
                            Image(systemName: appState.isLiveMicActive ? "mic.fill" : (appState.isLiveSessionActive ? "mic.slash.fill" : "mic.fill"))
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(appState.isLiveMicActive ? SkyHogColors.success : .secondary)
                                .frame(width: 22, height: 22)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help(appState.isLiveMicActive ? "Выключить микрофон (освободит Bluetooth A2DP)" : "Включить постоянное прослушивание (⌘D)")
                    }
                }
                .padding(.leading, 8)
                .padding(.trailing, 10)
                .padding(.vertical, 6)
            }
            .skyHogGlassMorphID("hud-primary", in: glassNamespace)

            Button {
                appState.dismissHUD()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .skyHogLiquidGlass(in: Circle(), interactive: true)
            .skyHogGlassMorphID("hud-action", in: glassNamespace)
            .help(appState.isLiveSessionActive ? "Завершить Live-сессию (⌥Space или скажите «отбой»)" : "Закрыть (Esc)")
        }
    }

    private var commandInputPlaceholder: String {
        if appState.isLiveMicActive {
            if appState.isUserCurrentlySpeaking {
                return "Слушаю вас…"
            }
            return appState.settings.operationMode == .guide
                ? "Слушаю (Гид) — говорите…"
                : "Слушаю — говорите или пишите…"
        }
        return appState.settings.operationMode == .guide ? "Показать на экране…" : "Управление Mac…"
    }

    // MARK: - 1. Compact Interactive Listening Capsule (click waveform to send, 1-to-1 with Skydive)

    private var listeningPill: some View {
        Button {
            appState.finishActiveListeningFromUI()
        } label: {
            SkyHogGlassCapsule {
                HStack(spacing: 8) {
                    Image(systemName: appState.isHandsFreeListening ? "headphones" : "mic.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SkyHogColors.accentStart)
                        .symbolEffect(.pulse)

                    WaveformView(levels: appState.waveformLevels, maxHeight: 14, barCount: 11)

                    Text(listeningLabel)
                        .font(.system(size: 11.5, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.86))
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .buttonStyle(.plain)
        .help("Нажмите, чтобы завершить запись и выполнить")
        .skyHogGlassMorphID("hud-primary", in: glassNamespace)
    }

    // MARK: - 1b. Mid-Task Voice Steering Capsule (Barge-In — clickable)

    private var steeringPill: some View {
        Button {
            appState.finishActiveListeningFromUI()
        } label: {
            SkyHogGlassCapsule(accentTint: SkyHogColors.accentStart.opacity(0.14)) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.badge.mic")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(SkyHogColors.accentStart)
                        .symbolEffect(.pulse)

                    WaveformView(levels: appState.waveformLevels, maxHeight: 14, barCount: 11)

                    Text("Правка")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
            }
        }
        .buttonStyle(.plain)
        .help("Нажмите, чтобы применить голосовую правку")
        .skyHogGlassMorphID("hud-primary", in: glassNamespace)
    }

    // MARK: - 2. Compact Transcribing Capsule (~126 x 32 pt)

    private var transcribingPill: some View {
        SkyHogGlassCapsule {
            HStack(spacing: 7) {
                ProgressView()
                    .controlSize(.mini)
                Text("Распознаю…")
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .skyHogGlassMorphID("hud-primary", in: glassNamespace)
    }

    // MARK: - 3. Ultra-Compact Live Execution Pill + Detached Liquid Glass Controls

    private var executionPill: some View {
        let currentStep = appState.activeSteps.last

        return HStack(spacing: 6) {
            SkyHogGlassSurface(cornerRadius: 18) {
                VStack(alignment: .leading, spacing: 3) {
                    // Top line: mode/speed glyph + user prompt + tiny step badge or Esc×2 hint
                    HStack(spacing: 6) {
                        Image(systemName: appState.activeOperationMode == .guide ? "scribble.variable" : (appState.settings.speedMode == .fastest ? "bolt.fill" : "sparkles"))
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(appState.activeOperationMode == .guide ? SkyHogColors.accentEnd : SkyHogColors.accentStart)
                            .symbolEffect(.pulse)

                        Text(appState.currentTranscript)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if appState.showDoubleEscHint {
                            Text("Esc×2")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .foregroundStyle(SkyHogColors.warning)
                        } else if appState.activeSteps.count > 1 {
                            Text("#\(appState.activeSteps.count)")
                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }

                    // Bottom line: live current action or thinking snippet
                    HStack(spacing: 5.5) {
                        if let step = currentStep {
                            stepStatusIcon(for: step)
                                .frame(width: 11, height: 11)

                            Image(systemName: step.kind.symbolName)
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(.secondary)

                            Text(step.title)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer(minLength: 2)

                            if let ms = step.durationMs {
                                Text(ms >= 1000 ? String(format: "%.1fс", Double(ms) / 1000.0) : "\(ms)мс")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                        } else {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.85)
                            Text(compactSnippet(appState.liveReasoningText.isEmpty ? (appState.activeOperationMode == .guide ? "Анализирую экран…" : "Думаю…") : appState.liveReasoningText, max: 44))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7.5)
                .frame(width: 248, alignment: .leading)
            }
            .skyHogGlassMorphID("hud-primary", in: glassNamespace)

            // Detached circular Barge-In / Live Mic button (Skydive live voice redirect)
            Button {
                appState.startMidTaskVoiceSteering(handsFree: true)
            } label: {
                Image(systemName: appState.isLiveMicActive ? (appState.isUserCurrentlySpeaking ? "waveform" : "mic.fill") : (appState.isLiveSessionActive ? "mic.slash.fill" : "mic.fill"))
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(appState.isLiveMicActive ? (appState.isUserCurrentlySpeaking ? SkyHogColors.accentStart : SkyHogColors.success) : SkyHogColors.accentStart)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .skyHogLiquidGlass(
                in: Circle(),
                tint: appState.isLiveMicActive ? (appState.isUserCurrentlySpeaking ? SkyHogColors.accentStart.opacity(0.22) : SkyHogColors.success.opacity(0.16)) : nil,
                interactive: true
            )
            .help(appState.isLiveMicActive ? "Live-микрофон активен — просто скажите правку или «стоп» (клик выключит)" : "Сказать правку на лету (или удерживайте ⌥Space)")

            // Detached circular Pause / Steer button
            Button {
                appState.pauseActiveTask(reason: "Пауза")
            } label: {
                Image(systemName: "pause.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .skyHogLiquidGlass(in: Circle(), interactive: true)
            .help("Пауза / внести правку (или удерживайте ⌥Space)")

            // Detached circular Stop button
            Button {
                appState.stopCurrentTask()
            } label: {
                Image(systemName: "stop.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .skyHogLiquidGlass(in: Circle(), interactive: true)
            .skyHogGlassMorphID("hud-action", in: glassNamespace)
            .help(appState.settings.doubleEscapeToStop ? "Остановить (Esc ×2)" : "Остановить (Esc)")
        }
    }

    // MARK: - 3b. Soft Pause Pill (Skydive-style Mouse Takeover / Pause)

    private var pausedPill: some View {
        HStack(spacing: 6) {
            SkyHogGlassCapsule(accentTint: SkyHogColors.warning.opacity(0.14)) {
                HStack(spacing: 7) {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SkyHogColors.warning)

                    Text("Пауза")
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)

                    Button {
                        appState.resumeActiveTask()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("Дальше")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(Capsule().fill(SkyHogColors.accentStart.opacity(0.18)))
                        .foregroundStyle(SkyHogColors.accentStart)
                    }
                    .buttonStyle(.plain)

                    Button {
                        appState.startMidTaskVoiceSteering(handsFree: true)
                    } label: {
                        Image(systemName: appState.isLiveMicActive ? "waveform" : (appState.isLiveSessionActive ? "mic.slash.fill" : "mic.fill"))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(appState.isLiveMicActive ? SkyHogColors.success : .primary.opacity(0.82))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill((appState.isLiveMicActive ? SkyHogColors.success : Color.primary).opacity(appState.isLiveMicActive ? 0.14 : 0.08)))
                    }
                    .buttonStyle(.plain)
                    .help(appState.isLiveMicActive ? "Live-микрофон слушает — скажите «дальше» или правку" : "Сказать правку голосом (или удерживайте ⌥Space)")

                    Button {
                        appState.toggleCommandBar()
                    } label: {
                        Image(systemName: "keyboard")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.primary.opacity(0.82))
                            .frame(width: 22, height: 22)
                            .background(Circle().fill(Color.primary.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .help("Написать правку текстом (⌥Space)")
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
            }
            .skyHogGlassMorphID("hud-primary", in: glassNamespace)

            Button {
                appState.stopCurrentTask()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .skyHogLiquidGlass(in: Circle(), interactive: true)
            .skyHogGlassMorphID("hud-action", in: glassNamespace)
            .help("Завершить задачу")
        }
    }

    // MARK: - 4. Compact Liquid Glass Confirmation Card (~296 pt)

    private var confirmationCard: some View {
        let req = appState.pendingConfirmation
        let tint = req?.riskLevel == .high ? SkyHogColors.danger : SkyHogColors.warning

        return SkyHogGlassSurface(cornerRadius: 20, accentTint: tint.opacity(0.14)) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(tint)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(req?.title ?? "Подтвердить действие?")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let reason = req?.reason, !reason.isEmpty {
                            Text(reason)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }

                if let detail = req?.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.primary.opacity(0.9))
                        .lineLimit(2)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        )
                }

                HStack(spacing: 7) {
                    Button {
                        appState.resolveConfirmation(approved: false)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Отмена")
                                .font(.system(size: 11.5, weight: .medium))
                            Text("⎋")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .skyHogGlassButton(prominent: false)
                    .controlSize(.small)

                    Button {
                        appState.resolveConfirmation(approved: true)
                    } label: {
                        HStack(spacing: 4) {
                            Text("Выполнить")
                                .font(.system(size: 11.5, weight: .semibold))
                            Text("⏎")
                                .font(.system(size: 10, weight: .bold))
                                .opacity(0.85)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .skyHogGlassButton(prominent: true)
                    .tint(tint)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .frame(width: 294)
        }
        .skyHogGlassMorphID("hud-primary", in: glassNamespace)
    }

    // MARK: - 5. Compact Answer / Guide / Error Pill + Detached Close & Clear Orbs

    private func resultCard(isError: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            SkyHogGlassSurface(
                cornerRadius: 18,
                accentTint: isError ? SkyHogColors.danger.opacity(0.15) : (appState.activeOperationMode == .guide ? SkyHogColors.accentEnd.opacity(0.12) : nil)
            ) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isError ? "exclamationmark.circle.fill" : (appState.activeOperationMode == .guide ? "scribble.variable" : "sparkles"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isError ? SkyHogColors.danger : (appState.activeOperationMode == .guide ? SkyHogColors.accentEnd : SkyHogColors.accentStart))
                        .padding(.top, 1.5)

                    Text(appState.finalMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 280, alignment: .leading)
            }
            .skyHogGlassMorphID("hud-primary", in: glassNamespace)

            VStack(spacing: 5) {
                Button {
                    appState.dismissHUD()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .skyHogLiquidGlass(in: Circle(), interactive: true)
                .skyHogGlassMorphID("hud-action", in: glassNamespace)
                .help("Закрыть")

                if appState.hasActiveAnnotations {
                    Button {
                        appState.clearScreenAnnotations()
                    } label: {
                        Image(systemName: "eraser.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(SkyHogColors.accentEnd)
                            .frame(width: 26, height: 26)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .skyHogLiquidGlass(in: Circle(), interactive: true)
                    .help("Стереть рисунки с экрана")
                }
            }
        }
    }

    // MARK: - 6. Micro Notice Pill (e.g. "Новый диалог", ~134 x 32 pt)

    private var noticePill: some View {
        SkyHogGlassCapsule {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(SkyHogColors.accentStart)
                Text(appState.finalMessage)
                    .font(.system(size: 11.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .skyHogGlassMorphID("hud-primary", in: glassNamespace)
    }

    // MARK: - Helpers

    private var listeningLabel: String {
        if appState.isSecureInputWarning {
            return "Пароль"
        }
        return appState.isHandsFreeListening ? "Пауза" : "Слушаю"
    }

    @ViewBuilder
    private func stepStatusIcon(for step: AgentStep) -> some View {
        switch step.status {
        case .running:
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.75)
        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(SkyHogColors.success)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(SkyHogColors.danger)
        case .cancelled:
            Image(systemName: "minus.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(SkyHogColors.warning)
        }
    }

    private func compactSnippet(_ text: String, max: Int) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > max else { return single }
        return String(single.prefix(max - 1)) + "…"
    }
}
