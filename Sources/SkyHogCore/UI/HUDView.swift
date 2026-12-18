import AppKit
import SwiftUI

/// Ultra-compact 1-to-1 Apple macOS 26/27 Liquid Glass floating HUD.
struct HUDView: View {
    let appState: AppState
    @Namespace private var glassNamespace

    var body: some View {
        SkyHogGlassContainer(spacing: 8) {
            Group {
                switch appState.hudPhase {
                case .hidden:
                    EmptyView()
                case .listening:
                    listeningPill
                case .transcribing:
                    transcribingPill
                case .thinking, .executing:
                    executionPill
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

    // MARK: - 1. Compact Listening Capsule (~152 x 32 pt)

    private var listeningPill: some View {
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

    // MARK: - 3. Ultra-Compact Live Execution Pill + Detached Liquid Glass Stop Orb (~276 x 46 pt)

    private var executionPill: some View {
        let currentStep = appState.activeSteps.last

        return HStack(spacing: 6) {
            SkyHogGlassSurface(cornerRadius: 18) {
                VStack(alignment: .leading, spacing: 3) {
                    // Top line: user prompt + tiny step badge
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(SkyHogColors.accentStart)
                            .symbolEffect(.pulse)

                        Text(appState.currentTranscript)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Spacer(minLength: 2)

                        if appState.activeSteps.count > 1 {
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
                            Text(compactSnippet(appState.liveReasoningText.isEmpty ? "Думаю…" : appState.liveReasoningText, max: 44))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7.5)
                .frame(width: 242, alignment: .leading)
            }
            .skyHogGlassMorphID("hud-primary", in: glassNamespace)

            // Detached circular interactive Liquid Glass Stop button (Apple Live Activity style)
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
            .help("Остановить (Esc)")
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

    // MARK: - 5. Compact Answer / Error Pill + Detached Close Orb (~296 pt)

    private func resultCard(isError: Bool) -> some View {
        HStack(alignment: .top, spacing: 6) {
            SkyHogGlassSurface(
                cornerRadius: 18,
                accentTint: isError ? SkyHogColors.danger.opacity(0.15) : nil
            ) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: isError ? "exclamationmark.circle.fill" : "sparkles")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isError ? SkyHogColors.danger : SkyHogColors.accentStart)
                        .padding(.top, 1.5)

                    Text(appState.finalMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 274, alignment: .leading)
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
            .help("Закрыть")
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
