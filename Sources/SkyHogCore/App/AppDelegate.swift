import AppKit
import Foundation
import SwiftUI

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    private var hudController: HUDPanelController?
    private var onboardingWindow: NSWindow?
    private var permissionPollTimer: Timer?

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        let appState = AppState.shared
        hudController = HUDPanelController(appState: appState)
        appState.bootstrap()

        if !appState.settings.hasCompletedOnboarding {
            showFirstLaunchOnboarding(appState: appState)
        }

        // Poll permissions smoothly until Accessibility tap starts.
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                let state = AppState.shared
                state.permissions.refresh()
                if state.permissions.status.accessibility && !state.isEventTapActive {
                    state.fnKeyMonitor.start()
                }
                if state.permissions.status.allCoreGranted && state.isEventTapActive {
                    self?.permissionPollTimer?.invalidate()
                    self?.permissionPollTimer = nil
                }
            }
        }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        AppState.shared.permissions.stopLivePolling()
        AppState.shared.fnKeyMonitor.stop()
        AppState.shared.headsetMonitor.stop()
        AppState.shared.audioCapture.abortCapture()
        ActionOverlayController.shared.clearAnnotations()
        ActionOverlayController.shared.hideAICursor()
        let registry = AppState.shared.toolRegistry
        Task {
            await registry.stopLiveCaptureSession()
            await registry.mcpManager.shutdownAll()
        }
    }

    private func showFirstLaunchOnboarding(appState: AppState) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 504, height: 446),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        let view = OnboardingView(appState: appState) { [weak window, weak self] in
            window?.close()
            self?.onboardingWindow = nil
        }
        .containerBackground(.thinMaterial, for: .window)
        window.contentViewController = NSHostingController(rootView: view)
        window.title = "Настройка SkyHog"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.setContentSize(NSSize(width: 504, height: 446))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.onboardingWindow = window
    }
}
