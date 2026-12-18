import SwiftUI

struct OnboardingView: View {
    let appState: AppState
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            // Compact Apple Brand Header
            HStack(spacing: 13) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(SkyHogColors.brandGradient)
                        .frame(width: 46, height: 46)
                    Image(systemName: "sparkles")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2.5) {
                    Text("Настройка SkyHog")
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                    Text("Зажмите Fn или кнопку наушников — GPT-6.2 Sol выполнит задачу на вашем Mac.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer()
            }
            .padding(.horizontal, 22)
            .padding(.top, 22)
            .padding(.bottom, 16)

            // Liquid Glass 3-Card Checklist
            SkyHogGlassContainer(spacing: 10) {
                VStack(spacing: 10) {
                    accountCard
                    permissionsCard
                    voiceCard
                }
            }
            .padding(.horizontal, 18)

            Spacer(minLength: 12)

            // Bottom Action Bar
            HStack {
                Button("Клавиатура (Fn)…") {
                    appState.permissions.openKeyboardSettings()
                }
                .skyHogGlassButton(prominent: false)
                .controlSize(.regular)

                Spacer()

                Button("Начать работу") {
                    finishOnboarding()
                }
                .skyHogGlassButton(prominent: true)
                .controlSize(.large)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 504, height: 446)
        .onAppear {
            appState.permissions.refresh()
            appState.permissions.startLivePolling {
                appState.ensureMonitorRunning()
            }
            if case .notLoaded = appState.sttState {
                Task { await appState.prepareSelectedSTTModel() }
            }
        }
        .onDisappear {
            appState.permissions.stopLivePolling()
        }
    }

    // MARK: - 1. ChatGPT Plus & OpenCode Go Card

    private var accountCard: some View {
        let hasAny = appState.hasAnyProviderConnected
        let subtitle: String = {
            switch (appState.authSession, appState.openCodeSession) {
            case (let cg?, let oc?):
                return "\(cg.planDisplayBadge) + \(oc.planDisplayBadge)"
            case (let cg?, nil):
                return "\(cg.email ?? "Подключено") • \(cg.planDisplayBadge)"
            case (nil, let oc?):
                return "\(oc.email ?? oc.orgName ?? "Подключено") • \(oc.planDisplayBadge)"
            case (nil, nil):
                return "Войдите в ChatGPT Plus или подключите подписку OpenCode Go"
            }
        }()

        return HStack(spacing: 11) {
            statusIcon(ok: hasAny, symbol: "person.crop.circle.fill")

            VStack(alignment: .leading, spacing: 2) {
                Text("ChatGPT Plus и OpenCode Go")
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(hasAny ? SkyHogColors.success : .secondary)
                    .lineLimit(1)
            }

            Spacer()

            HStack(spacing: 6) {
                if appState.authSession == nil {
                    Button {
                        Task { await appState.signInWithChatGPT() }
                    } label: {
                        if appState.isSigningIn {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("ChatGPT")
                        }
                    }
                    .skyHogGlassButton(prominent: !hasAny)
                    .controlSize(.small)
                    .disabled(appState.isSigningIn)
                }

                if appState.openCodeSession == nil {
                    Button("OpenCode Go") {
                        Task { await appState.importOpenCodeGoFromCLI() }
                    }
                    .skyHogGlassButton(prominent: false)
                    .controlSize(.small)
                }
            }
        }
        .padding(13)
        .skyHogLiquidGlass(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            floatingShadow: false
        )
    }

    // MARK: - 2. One-Click Guided Permissions Card

    private var permissionsCard: some View {
        let snap = appState.permissions.status

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 11) {
                statusIcon(ok: snap.allCoreGranted, symbol: "hand.raised.fill")

                VStack(alignment: .leading, spacing: 2) {
                    Text("Разрешения macOS (\(snap.grantedCount)/3)")
                        .font(.system(size: 13, weight: .semibold))
                    Text(snap.allCoreGranted
                         ? "Готово: микрофон, управление и экран разрешены."
                         : "Нажмите кнопку — откроется нужный раздел, включите тумблер SkyHog.")
                        .font(.caption)
                        .foregroundStyle(snap.allCoreGranted ? SkyHogColors.success : .secondary)
                }

                Spacer()

                if !snap.allCoreGranted {
                    HStack(spacing: 6) {
                        Button(snap.nextActionTitle) {
                            Task { await appState.permissions.grantNextMissingPermission() }
                        }
                        .skyHogGlassButton(prominent: true)
                        .controlSize(.small)

                        Button("Перезапуск") {
                            appState.permissions.relaunchApp()
                        }
                        .skyHogGlassButton(prominent: false)
                        .controlSize(.small)
                        .help("Перезапустить SkyHog после включения тумблера Записи экрана")
                    }
                }
            }

            HStack(spacing: 6) {
                permChip(title: "Микрофон", granted: snap.microphone) {
                    Task { await appState.permissions.requestMicrophone() }
                }
                permChip(title: "Универсальный доступ", granted: snap.accessibility) {
                    appState.permissions.requestAccessibility()
                }
                permChip(title: "Запись экрана", granted: snap.screenRecording) {
                    appState.permissions.requestScreenRecording()
                }
                Spacer()
                if !snap.allCoreGranted {
                    Button {
                        appState.permissions.revealAppInFinder()
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Показать SkyHog.app в Finder")
                }
            }
            .padding(.leading, 35)
        }
        .padding(13)
        .skyHogLiquidGlass(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            floatingShadow: false
        )
    }

    // MARK: - 3. Local Voice STT Card

    private var voiceCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                statusIcon(ok: appState.sttState.isReadyForVoice, symbol: "waveform")

                VStack(alignment: .leading, spacing: 2) {
                    Text("Локальное распознавание речи (ANE)")
                        .font(.system(size: 13, weight: .semibold))
                    Text(voiceSubtitle)
                        .font(.caption)
                        .foregroundStyle(appState.sttState.isReadyForVoice ? SkyHogColors.success : .secondary)
                }

                Spacer()

                AppleBadgePill(
                    text: appState.sttState.shortLabel,
                    tint: appState.sttState.isReadyForVoice ? SkyHogColors.success : SkyHogColors.accentStart
                )
            }

            if case .downloading(let progress, _) = appState.sttState {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .padding(.leading, 35)
            }
        }
        .padding(13)
        .skyHogLiquidGlass(
            in: RoundedRectangle(cornerRadius: 16, style: .continuous),
            floatingShadow: false
        )
    }

    private var voiceSubtitle: String {
        switch appState.sttState {
        case .ready:
            return "Whisper Large v3 Turbo Compact прогрет на Apple Neural Engine."
        case .downloading(_, let status), .loading(let status):
            return status
        default:
            return "Whisper Large v3 Turbo Compact (~632 МБ) — скачивается один раз."
        }
    }

    // MARK: - Helpers

    private func statusIcon(ok: Bool, symbol: String) -> some View {
        ZStack {
            Circle()
                .fill((ok ? SkyHogColors.success : SkyHogColors.accentStart).opacity(0.14))
                .frame(width: 26, height: 26)
            Image(systemName: ok ? "checkmark" : symbol)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(ok ? SkyHogColors.success : SkyHogColors.accentStart)
        }
    }

    private func permChip(title: String, granted: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: granted ? "checkmark.circle.fill" : "circle.dashed")
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(granted ? SkyHogColors.success : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                Capsule(style: .continuous)
                    .fill((granted ? SkyHogColors.success : Color.primary).opacity(granted ? 0.12 : 0.06))
            )
        }
        .buttonStyle(.plain)
    }

    private func finishOnboarding() {
        appState.settings.hasCompletedOnboarding = true
        appState.ensureMonitorRunning()
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }
}
