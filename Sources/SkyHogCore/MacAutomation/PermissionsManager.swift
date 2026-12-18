import AppKit
import AVFoundation
import ApplicationServices
import CoreGraphics
import Foundation
import Observation
import ScreenCaptureKit

struct PermissionSnapshot: Equatable, Sendable {
    var microphone: Bool
    var accessibility: Bool
    var screenRecording: Bool

    var allCoreGranted: Bool {
        microphone && accessibility && screenRecording
    }

    var grantedCount: Int {
        (microphone ? 1 : 0) + (accessibility ? 1 : 0) + (screenRecording ? 1 : 0)
    }

    var nextActionTitle: String {
        if !microphone { return "Разрешить микрофон" }
        if !accessibility { return "Открыть Универсальный доступ" }
        if !screenRecording { return "Открыть Запись экрана" }
        return "Все разрешения выданы"
    }
}

@Observable
@MainActor
final class PermissionsManager {
    var status = PermissionSnapshot(
        microphone: false,
        accessibility: false,
        screenRecording: false
    )

    private var livePollTimer: Timer?
    private var liveScreenRecordingVerified: Bool = false

    init() {
        refresh()
    }

    func refresh() {
        let mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let ax = AXIsProcessTrusted()
        let screen = liveScreenRecordingVerified || CGPreflightScreenCaptureAccess()

        let updated = PermissionSnapshot(
            microphone: mic,
            accessibility: ax,
            screenRecording: screen
        )
        if updated != status {
            status = updated
            SkyHogLogger.info("Permissions updated: mic=\(mic) ax=\(ax) screen=\(screen)")
        }
    }

    /// Authoritative async probe using `SCShareableContent` (only call when user explicitly checks or when preflight is true,
    /// because calling `SCShareableContent` when denied can trigger the OS prompt).
    func verifyScreenRecordingLive() async {
        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            liveScreenRecordingVerified = true
        } catch {
            liveScreenRecordingVerified = false
        }
        refresh()
    }

    /// Starts fast 0.8s live polling while Onboarding or Settings is visible so green badges flip immediately.
    func startLivePolling(onChange: @escaping @MainActor () -> Void = {}) {
        livePollTimer?.invalidate()
        livePollTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let before = self.status
                self.refresh()
                if self.status != before {
                    onChange()
                }
            }
        }
    }

    func stopLivePolling() {
        livePollTimer?.invalidate()
        livePollTimer = nil
    }

    /// One-click guided flow: grants/opens the next missing permission in order
    /// (1. native Microphone popup -> 2. Accessibility -> 3. Screen Recording).
    func grantNextMissingPermission() async {
        refresh()
        if !status.microphone {
            await requestMicrophone()
            if status.microphone && !status.accessibility {
                requestAccessibility()
            }
            return
        }
        if !status.accessibility {
            requestAccessibility()
            return
        }
        if !status.screenRecording {
            requestScreenRecording()
        }
    }

    func requestMicrophone() async {
        let current = AVCaptureDevice.authorizationStatus(for: .audio)
        if current == .denied || current == .restricted {
            openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        } else {
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        refresh()
    }

    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        refresh()
    }

    func requestScreenRecording() {
        _ = CGRequestScreenCaptureAccess()
        openSystemSettings("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        refresh()
    }

    func openKeyboardSettings() {
        openSystemSettings("x-apple.systempreferences:com.apple.Keyboard-Settings.extension")
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    /// Cleanly relaunches SkyHog.app so newly granted macOS TCC Screen Recording tokens take effect immediately.
    func relaunchApp() {
        let appURL = Bundle.main.bundleURL
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }

    private func openSystemSettings(_ urlString: String) {
        if let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }
}
