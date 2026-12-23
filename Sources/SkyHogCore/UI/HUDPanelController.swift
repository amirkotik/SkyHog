import AppKit
import Observation
import SwiftUI

/// Non-activating borderless floating NSPanel that NEVER steals focus from the active macOS application,
/// EXCEPT when the user explicitly summons the Skydive Command Pill (`⌥Space`) to type a prompt.
private final class NonActivatingHUDPanel: NSPanel {
    var allowsKeyForTextInput: Bool = false

    override var canBecomeKey: Bool { allowsKeyForTextInput }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class HUDPanelController {
    private let appState: AppState
    private var panel: NonActivatingHUDPanel?
    private var hostingView: NSHostingView<HUDRootContainer>?
    private var dyingPanels: [NonActivatingHUDPanel] = []
    private var isStopped = false
    private var spaceObserver: NSObjectProtocol?

    init(appState: AppState) {
        self.appState = appState
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.appState.hudPhase != .hidden else { return }
                self.panel?.orderFrontRegardless()
            }
        }
        observeAndUpdate()
    }

    deinit {
        isStopped = true
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
    }

    private func makeFreshPanel(
        position: HUDPosition,
        horizontalAlignment: HUDHorizontalAlignment,
        allowsKeyInput: Bool
    ) -> (NonActivatingHUDPanel, NSHostingView<HUDRootContainer>, NSRect) {
        let contentView = HUDRootContainer(appState: appState)
        let hosting = NSHostingView(rootView: contentView)
        hosting.translatesAutoresizingMaskIntoConstraints = false
        hosting.layoutSubtreeIfNeeded()

        let fitting = hosting.fittingSize
        let width = max(112, min(460, fitting.width))
        let height = max(44, min(260, fitting.height))
        let targetFrame = computeFrame(
            width: width,
            height: height,
            position: position,
            horizontalAlignment: horizontalAlignment
        )

        let panel = NonActivatingHUDPanel(
            contentRect: targetFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.allowsKeyForTextInput = allowsKeyInput
        panel.isFloatingPanel = true
        panel.level = .screenSaver
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.ignoresMouseEvents = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        // Omit `.stationary` so macOS WindowServer never pins the HUD to a stale Space after Space/fullscreen switches.
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle
        ]
        panel.contentView = hosting
        panel.setFrame(targetFrame, display: true)

        return (panel, hosting, targetFrame)
    }

    private func dismissDyingPanelsImmediately() {
        for old in dyingPanels {
            old.orderOut(nil)
            old.contentView = nil
        }
        dyingPanels.removeAll()
    }

    private func observeAndUpdate() {
        guard !isStopped else { return }

        withObservationTracking {
            _ = appState.hudPhase
            _ = appState.settings.hudPosition
            _ = appState.settings.hudHorizontalAlignment
            _ = appState.activeSteps
            _ = appState.pendingConfirmation?.id
            _ = appState.finalMessage
            _ = appState.liveReasoningText
            _ = appState.liveAssistantText
            _ = appState.currentTranscript
            _ = appState.isHandsFreeListening
            _ = appState.isLiveSessionActive
            _ = appState.isLiveMicActive
            _ = appState.isUserCurrentlySpeaking
            _ = appState.commandBarWantsKeyboardFocus
            _ = appState.activeOperationMode
            _ = appState.showDoubleEscHint
            _ = appState.hasActiveAnnotations
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeAndUpdate()
            }
        }

        // Wait one runloop tick so SwiftUI finishes applying layout changes before measuring fittingSize,
        // and always read LIVE state inside to prevent stale hide/show races.
        DispatchQueue.main.async { [weak self] in
            self?.updatePanelVisibilityAndFrame()
        }
    }

    private func updatePanelVisibilityAndFrame() {
        let phase = appState.hudPhase
        let position = appState.settings.hudPosition
        let horizontal = appState.settings.hudHorizontalAlignment
        let allowsKeyInput = (phase == .commandInput)
        let shouldActivateNow = (phase == .commandInput && appState.commandBarWantsKeyboardFocus)

        if phase == .hidden {
            guard let activePanel = panel else { return }
            panel = nil
            hostingView = nil
            dyingPanels.append(activePanel)
            SkyHogLogger.info("HUD hide")

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                activePanel.animator().alphaValue = 0.0
            } completionHandler: { [weak self, weak activePanel] in
                Task { @MainActor [weak self, weak activePanel] in
                    guard let activePanel else { return }
                    activePanel.orderOut(nil)
                    activePanel.contentView = nil
                    self?.dyingPanels.removeAll { $0 === activePanel }
                }
            }
            return
        }

        if let panel, let hostingView {
            panel.allowsKeyForTextInput = allowsKeyInput
            hostingView.layoutSubtreeIfNeeded()
            let fitting = hostingView.fittingSize
            let width = max(112, min(460, fitting.width))
            let height = max(44, min(260, fitting.height))
            let targetFrame = computeFrame(
                width: width,
                height: height,
                position: position,
                horizontalAlignment: horizontal
            )

            if shouldActivateNow {
                NSApp.activate(ignoringOtherApps: true)
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.22
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                panel.animator().setFrame(targetFrame, display: true)
                panel.animator().alphaValue = 1.0
            }
        } else {
            // Fresh panel per HUD session guarantees active-Space placement, exact non-EmptyView sizing,
            // reliable macOS 26/27 Liquid Glass rendering, and zero overlap with any in-flight fade-out.
            dismissDyingPanelsImmediately()
            let (freshPanel, freshHosting, targetFrame) = makeFreshPanel(
                position: position,
                horizontalAlignment: horizontal,
                allowsKeyInput: allowsKeyInput
            )
            self.panel = freshPanel
            self.hostingView = freshHosting

            SkyHogLogger.info("HUD show phase=\(phase) frame=\(Int(targetFrame.origin.x)),\(Int(targetFrame.origin.y)) \(Int(targetFrame.width))x\(Int(targetFrame.height))")

            freshPanel.alphaValue = 0.0
            if shouldActivateNow {
                NSApp.activate(ignoringOtherApps: true)
                freshPanel.makeKeyAndOrderFront(nil)
            } else {
                freshPanel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                freshPanel.animator().alphaValue = 1.0
            }
        }
    }

    private func computeFrame(
        width: CGFloat,
        height: CGFloat,
        position: HUDPosition,
        horizontalAlignment: HUDHorizontalAlignment
    ) -> NSRect {
        let mouseLoc = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.insetBy(dx: -2, dy: -2).contains(mouseLoc) })
            ?? NSScreen.main
            ?? NSScreen.screens.first

        guard let screen else {
            return NSRect(x: 400, y: 600, width: width, height: height)
        }

        let visible = screen.visibleFrame
        let x: CGFloat
        switch horizontalAlignment {
        case .left:
            x = visible.minX + 10
        case .center:
            x = visible.midX - width / 2.0
        case .right:
            x = visible.maxX - width - 10
        }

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

/// Tight wrapper providing just enough breathing room for Liquid Glass specular rim & elevation shadow
/// plus Skydive-style horizontal drag snapping to left / center / right corners!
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
            .gesture(
                DragGesture(minimumDistance: 36)
                    .onEnded { value in
                        let dx = value.translation.width
                        if dx < -50 {
                            switch appState.settings.hudHorizontalAlignment {
                            case .right: appState.settings.hudHorizontalAlignment = .center
                            case .center, .left: appState.settings.hudHorizontalAlignment = .left
                            }
                        } else if dx > 50 {
                            switch appState.settings.hudHorizontalAlignment {
                            case .left: appState.settings.hudHorizontalAlignment = .center
                            case .center, .right: appState.settings.hudHorizontalAlignment = .right
                            }
                        }
                    }
            )
    }
}
