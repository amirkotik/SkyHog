import AppKit
import CoreGraphics
import SwiftUI

/// Click-through, non-activating visual feedback overlay (Skydive-style click ripples & element highlights).
/// Automatically invisible to `ScreenCaptureKit` because SkyHog excludes its own PID from screenshots.
@MainActor
final class ActionOverlayController {
    static let shared = ActionOverlayController()

    private var activeWindows: [NSWindow] = []

    /// Shows a crisp luminous Apple ripple ring at a CoreGraphics Top-Left logical point.
    func showClickRipple(at cgPoint: CGPoint, isRightClick: Bool = false) {
        guard let mainScreen = NSScreen.screens.first else { return }
        let appKitCenter = CoordinateMapper.cgToAppKit(point: cgPoint, mainDisplayHeight: mainScreen.frame.height)
        let size: CGFloat = 68
        let rect = NSRect(
            x: appKitCenter.x - size / 2,
            y: appKitCenter.y - size / 2,
            width: size,
            height: size
        )

        let window = makeOverlayWindow(frame: rect)
        window.contentView = NSHostingView(rootView: ClickRippleView(isRightClick: isRightClick))
        window.orderFrontRegardless()
        activeWindows.append(window)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self, weak window] in
            window?.orderOut(nil)
            if let window {
                self?.activeWindows.removeAll { $0 === window }
            }
        }
    }

    /// Briefly draws a sleek glowing highlight box + optional label on screen (Skydive-style visual pointer).
    func showHighlight(cgRect: CGRect, label: String, duration: Double = 2.6) {
        guard let mainScreen = NSScreen.screens.first else { return }
        let pad: CGFloat = 28
        let appKitY = mainScreen.frame.height - cgRect.maxY
        let frame = NSRect(
            x: cgRect.origin.x - pad,
            y: appKitY - pad,
            width: cgRect.width + pad * 2,
            height: cgRect.height + pad * 2 + (label.isEmpty ? 0 : 28)
        )

        let window = makeOverlayWindow(frame: frame)
        window.contentView = NSHostingView(
            rootView: HighlightCalloutView(
                boxSize: cgRect.size,
                label: label
            )
        )
        window.orderFrontRegardless()
        activeWindows.append(window)

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak window] in
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                window?.animator().alphaValue = 0
            } completionHandler: {
                Task { @MainActor in
                    window?.orderOut(nil)
                    if let window {
                        self?.activeWindows.removeAll { $0 === window }
                    }
                }
            }
        }
    }

    private func makeOverlayWindow(frame: NSRect) -> NSWindow {
        let window = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        return window
    }
}

private struct ClickRippleView: View {
    let isRightClick: Bool
    private let tracker = RippleAnimState()

    var body: some View {
        let tint = isRightClick ? SkyHogColors.accentEnd : SkyHogColors.accentStart
        ZStack {
            Circle()
                .stroke(tint.opacity(tracker.expanded ? 0.0 : 0.85), lineWidth: tracker.expanded ? 1.0 : 2.5)
                .frame(width: tracker.expanded ? 54 : 14, height: tracker.expanded ? 54 : 14)

            Circle()
                .fill(tint.opacity(tracker.expanded ? 0.0 : 0.28))
                .frame(width: tracker.expanded ? 34 : 10, height: tracker.expanded ? 34 : 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            withAnimation(.easeOut(duration: 0.36)) {
                tracker.expanded = true
            }
        }
    }
}

@Observable
@MainActor
private final class RippleAnimState {
    var expanded: Bool = false
}

private struct HighlightCalloutView: View {
    let boxSize: CGSize
    let label: String

    var body: some View {
        VStack(spacing: 6) {
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .skyHogLiquidGlass(in: Capsule(style: .continuous), floatingShadow: true)
            }
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(SkyHogColors.brandGradient, lineWidth: 2)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(SkyHogColors.accentStart.opacity(0.08))
                )
                .frame(width: max(16, boxSize.width), height: max(16, boxSize.height))
                .shadow(color: SkyHogColors.accentStart.opacity(0.35), radius: 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
