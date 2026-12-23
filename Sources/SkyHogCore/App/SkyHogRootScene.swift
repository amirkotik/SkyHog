import SwiftUI

public struct SkyHogRootScene: Scene {
    private let appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some Scene {
        MenuBarExtra {
            MenuBarView(appState: appState)
        } label: {
            Image(systemName: menuBarSymbolName)
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)

        Window("Настройки SkyHog", id: "settings") {
            SettingsView(appState: appState)
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 720, height: 500)

        Window("Настройка SkyHog", id: "onboarding") {
            OnboardingView(appState: appState)
                .containerBackground(.thinMaterial, for: .window)
        }
        .windowResizability(.contentSize)
        .windowStyle(.hiddenTitleBar)
    }

    private var menuBarSymbolName: String {
        switch appState.hudPhase {
        case .listening, .steering:
            return "waveform.circle.fill"
        case .commandInput:
            return "text.bubble.fill"
        case .paused:
            return "pause.circle.fill"
        case .transcribing, .thinking, .executing:
            return appState.activeOperationMode == .guide ? "scribble.variable" : "sparkles"
        case .awaitingConfirmation:
            return "exclamationmark.shield.fill"
        default:
            return appState.isPaused ? "pause.circle" : "sparkle"
        }
    }
}
