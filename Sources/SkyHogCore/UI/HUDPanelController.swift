import AppKit
import Observation
import SwiftUI

/// Non-activating borderless floating NSPanel that NEVER steals focus from the active macOS application.
private final class NonActivatingHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HUDPanelController {
    private let appState: AppState
    private var panel: NonActivatingHUDPanel?
    private var hostingView: NSHostingView<HUDRootContainer>?
    private var isStopped = false

    init(appState: AppState) {
        self.appState = appState
        setupPanel()
        observeAndUpdate()
    }

    deinit {
        isStopped = true
    }

    private func setupPanel() {
        let contentView = HUDRootContainer(appState: appState)
        let hosting = NSHostingView(rootView: contentView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let panel = NonActivatingHUDPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary
        ]
        panel.contentView = hosting

        self.panel = panel
        self.hostingView = hosting
    }

    private func observeAndUpdate() {
        guard !isStopped else { return }

        let (phase, position) = withObservationTracking {
            let p = appState.hudPhase
            let pos = appState.settings.hudPosition
            _ = appState.activeSteps
            _ = appState.pendingConfirmation?.id
            _ = appState.finalMessage
            _ = appState.liveReasoningText
            _ = appState.liveAssistantText
            _ = appState.currentTranscript
            _ = appState.isHandsFreeListening
            return (p, pos)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeAndUpdate()
            }
        }

        // Wait one runloop tick so SwiftUI finishes applying layout changes before measuring fittingSize.
        DispatchQueue.main.async { [weak self] in
            self?.updatePanelVisibilityAndFrame(phase: phase, position: position)
        }
    }

    private func updatePanelVisibilityAndFrame(phase: HUDPhase, position: HUDPosition) {
        guard let panel, let hostingView else { return }

        if phase == .hidden {
            if panel.isVisible {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.16
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    panel.animator().alphaValue = 0.0
                } completionHandler: { [weak panel] in
                    Task { @MainActor in
                        if self.appState.hudPhase == .hidden {
                            panel?.orderOut(nil)
                        }
                    }
                }
            }
            return
        }

        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let width = max(112, min(360, fitting.width))
        let height = max(44, min(260, fitting.height))

        let targetFrame = computeFrame(width: width, height: height, position: position)

        if !panel.isVisible {
            panel.setFrame(targetFrame, display: true)
            panel.alphaValue = 0.0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().alphaValue = 1.0
            }
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1.0
            }
        }
    }

    private func computeFrame(width: CGFloat, height: CGFloat, position: HUDPosition) -> NSRect {
        // Place HUD on the screen containing the mouse cursor, or main screen.
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouseLoc, $0.frame, false) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen else {
            return NSRect(x: 400, y: 600, width: width, height: height)
        }

        let visible = screen.visibleFrame
        let x = visible.midX - width / 2.0
        let y: CGFloat
        switch position {
        case .top:
            // Visible glass edge hugs ~8pt below the macOS menu bar / notch (accounting for 12pt container shadow margin)
            y = visible.maxY - height + 4
        case .bottom:
            // Visible glass edge sits ~14pt above the Dock
            y = visible.minY + 4
        }

        return NSRect(x: round(x), y: round(y), width: round(width), height: round(height))
    }
}

/// Tight wrapper providing just enough breathing room for Liquid Glass specular rim & elevation shadow without bloated invisible margins.
private struct HUDRootContainer: View {
    let appState: AppState

    var body: some View {
        HUDView(appState: appState)
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .fixedSize()
            .onHover { hovering in
                appState.setHUDHovered(hovering)
            }
    }
}
