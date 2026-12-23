import AppKit
import CoreGraphics
import SwiftUI

/// Click-through, non-activating Skydive-class visual feedback & annotation layer:
/// 1. Luminous click ripples on mouse clicks.
/// 2. Dedicated AI Ghost Cursor with smooth motion & Liquid Glass action pill (`Клик`, `Ввод`, `Скролл`).
/// 3. Full-screen Skydive Annotation Canvas (`circle`, `arrow`, `box`, `pin`, `callout`) for Guide Mode & visual explanations.
/// Automatically invisible to `ScreenCaptureKit` because SkyHog excludes its own PID from screenshots.
@MainActor
final class ActionOverlayController {
    static let shared = ActionOverlayController()

    var isAICursorEnabled: Bool = true
    var onAnnotationsChanged: ((Bool) -> Void)?

    private var activeRippleWindows: [NSWindow] = []
    private var cursorWindow: NSWindow?
    private let cursorState = AICursorOverlayState()

    private var annotationWindow: NSWindow?
    private let annotationState = AnnotationCanvasState()
    private var annotationClearTask: Task<Void, Never>?

    var hasActiveAnnotations: Bool {
        !annotationState.items.isEmpty
    }

    // MARK: - 1. Dedicated AI Ghost Cursor (Skydive-style presence)

    func updateAICursor(at cgPoint: CGPoint, badge: String) {
        guard isAICursorEnabled, let mainScreen = NSScreen.screens.first else { return }
        let appKitPt = CoordinateMapper.cgToAppKit(point: cgPoint, mainDisplayHeight: mainScreen.frame.height)
        let width: CGFloat = 148
        let height: CGFloat = 44
        // Place arrow tip right at the target point (slightly offset down-right for crisp visibility)
        let origin = CGPoint(x: round(appKitPt.x - 10), y: round(appKitPt.y - height + 10))
        let frame = NSRect(origin: origin, size: CGSize(width: width, height: height))

        cursorState.badge = badge
        cursorState.isVisible = true

        if let win = cursorWindow {
            win.setFrame(frame, display: true)
            if !win.isVisible {
                win.alphaValue = 1.0
                win.orderFrontRegardless()
            }
        } else {
            let win = makeOverlayWindow(frame: frame)
            win.contentView = NSHostingView(rootView: AIGhostCursorView(state: cursorState))
            win.orderFrontRegardless()
            cursorWindow = win
        }
    }

    func hideAICursor() {
        cursorState.isVisible = false
        guard let win = cursorWindow else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            win.animator().alphaValue = 0.0
        } completionHandler: { [weak self, weak win] in
            Task { @MainActor [weak self, weak win] in
                guard let self, !self.cursorState.isVisible else { return }
                win?.orderOut(nil)
                win?.alphaValue = 1.0
            }
        }
    }

    // MARK: - 2. Luminous Click Ripple

    func showClickRipple(at cgPoint: CGPoint, isRightClick: Bool = false) {
        guard let mainScreen = NSScreen.screens.first else { return }
        let appKitCenter = CoordinateMapper.cgToAppKit(point: cgPoint, mainDisplayHeight: mainScreen.frame.height)
        let size: CGFloat = 72
        let rect = NSRect(
            x: appKitCenter.x - size / 2,
            y: appKitCenter.y - size / 2,
            width: size,
            height: size
        )

        let window = makeOverlayWindow(frame: rect)
        window.contentView = NSHostingView(rootView: ClickRippleView(isRightClick: isRightClick))
        window.orderFrontRegardless()
        activeRippleWindows.append(window)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) { [weak self, weak window] in
            window?.orderOut(nil)
            if let window {
                self?.activeRippleWindows.removeAll { $0 === window }
            }
        }
    }

    // MARK: - 3. Full-Screen Skydive Annotation Canvas (Guide Mode + Highlight)

    func showHighlight(cgRect: CGRect, label: String, duration: Double = 3.2) {
        showAnnotations(
            [ScreenAnnotationItem(kind: .box, cgRect: cgRect, label: label)],
            duration: duration
        )
    }

    func showAnnotations(_ items: [ScreenAnnotationItem], duration: Double = 9.0) {
        guard !items.isEmpty else {
            clearAnnotations()
            return
        }
        guard let targetScreen = screenContaining(cgPoint: CGPoint(x: items[0].cgRect.midX, y: items[0].cgRect.midY))
            ?? NSScreen.main
            ?? NSScreen.screens.first else {
            return
        }

        let mainHeight = NSScreen.screens.first?.frame.height ?? targetScreen.frame.height
        let screenCGOrigin = CGPoint(
            x: targetScreen.frame.origin.x,
            y: mainHeight - targetScreen.frame.maxY
        )

        annotationState.screenOriginCG = screenCGOrigin
        annotationState.isPresented = false
        annotationState.items = items
        annotationState.appearNonce &+= 1

        if let win = annotationWindow {
            win.setFrame(targetScreen.frame, display: true)
            win.alphaValue = 1.0
            win.orderFrontRegardless()
        } else {
            let win = makeOverlayWindow(frame: targetScreen.frame)
            win.contentView = NSHostingView(rootView: ScreenAnnotationCanvasView(state: annotationState))
            win.orderFrontRegardless()
            annotationWindow = win
        }

        DispatchQueue.main.async { [weak self] in
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                self?.annotationState.isPresented = true
            }
        }

        onAnnotationsChanged?(true)

        annotationClearTask?.cancel()
        if duration > 0 {
            annotationClearTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.clearAnnotations()
                }
            }
        }
    }

    func clearAnnotations() {
        annotationClearTask?.cancel()
        annotationClearTask = nil
        guard !annotationState.items.isEmpty || annotationWindow != nil else { return }
        annotationState.items = []
        onAnnotationsChanged?(false)

        if let win = annotationWindow {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                win.animator().alphaValue = 0.0
            } completionHandler: { [weak self, weak win] in
                Task { @MainActor [weak self, weak win] in
                    guard let self, self.annotationState.items.isEmpty else { return }
                    win?.orderOut(nil)
                    win?.contentView = nil
                    if self.annotationWindow === win {
                        self.annotationWindow = nil
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func screenContaining(cgPoint: CGPoint) -> NSScreen? {
        guard let mainHeight = NSScreen.screens.first?.frame.height else { return NSScreen.main }
        let appKitPt = CoordinateMapper.cgToAppKit(point: cgPoint, mainDisplayHeight: mainHeight)
        return NSScreen.screens.first(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(appKitPt) })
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
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }
}

// MARK: - AI Ghost Cursor View

@Observable
@MainActor
private final class AICursorOverlayState {
    var badge: String = ""
    var isVisible: Bool = false
}

private struct AIGhostCursorView: View {
    let state: AICursorOverlayState

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            ZStack {
                Circle()
                    .fill(SkyHogColors.accentStart.opacity(0.28))
                    .frame(width: 20, height: 20)
                    .blur(radius: 3)

                Image(systemName: "cursorarrow.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(SkyHogColors.brandGradient)
                    .shadow(color: .white.opacity(0.9), radius: 1.5)
                    .shadow(color: SkyHogColors.accentStart.opacity(0.55), radius: 4)
            }

            if !state.badge.isEmpty {
                Text(state.badge)
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .skyHogLiquidGlass(in: Capsule(style: .continuous), tint: SkyHogColors.accentStart.opacity(0.14), floatingShadow: true)
                    .padding(.top, 10)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(4)
    }
}

// MARK: - Click Ripple View

private struct ClickRippleView: View {
    let isRightClick: Bool
    private let tracker = RippleAnimState()

    var body: some View {
        let tint = isRightClick ? SkyHogColors.accentEnd : SkyHogColors.accentStart
        ZStack {
            Circle()
                .stroke(tint.opacity(tracker.expanded ? 0.0 : 0.88), lineWidth: tracker.expanded ? 1.0 : 2.6)
                .frame(width: tracker.expanded ? 58 : 14, height: tracker.expanded ? 58 : 14)

            Circle()
                .fill(tint.opacity(tracker.expanded ? 0.0 : 0.30))
                .frame(width: tracker.expanded ? 36 : 10, height: tracker.expanded ? 36 : 10)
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

// MARK: - Skydive Screen Annotation Canvas (Circles, Arrows, Boxes, Pins, Callouts)

@Observable
@MainActor
private final class AnnotationCanvasState {
    var screenOriginCG: CGPoint = .zero
    var items: [ScreenAnnotationItem] = []
    var appearNonce: UInt64 = 0
    var isPresented: Bool = true
}

private struct ScreenAnnotationCanvasView: View {
    let state: AnnotationCanvasState

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(state.items) { item in
                    let localRect = CGRect(
                        x: item.cgRect.origin.x - state.screenOriginCG.x,
                        y: item.cgRect.origin.y - state.screenOriginCG.y,
                        width: max(18, item.cgRect.width),
                        height: max(18, item.cgRect.height)
                    )
                    let localFrom = item.fromCGPoint.map {
                        CGPoint(x: $0.x - state.screenOriginCG.x, y: $0.y - state.screenOriginCG.y)
                    }
                    AnnotationPrimitiveView(
                        item: item,
                        localRect: localRect,
                        localFrom: localFrom,
                        canvasSize: geo.size
                    )
                    .scaleEffect(state.isPresented ? 1.0 : 0.86)
                    .opacity(state.isPresented ? 1.0 : 0.0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct AnnotationPrimitiveView: View {
    let item: ScreenAnnotationItem
    let localRect: CGRect
    let localFrom: CGPoint?
    let canvasSize: CGSize

    private var accentColor: Color {
        switch item.colorHex?.lowercased() {
        case "green", "success": return SkyHogColors.success
        case "orange", "warning": return SkyHogColors.warning
        case "red", "danger": return SkyHogColors.danger
        case "purple", "violet", "indigo": return Color(red: 0.68, green: 0.34, blue: 0.96)
        case "yellow", "gold": return Color(red: 0.98, green: 0.80, blue: 0.16)
        default: return SkyHogColors.accentStart
        }
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch item.kind {
            case .box:
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(
                        LinearGradient(colors: [accentColor, SkyHogColors.accentEnd], startPoint: .topLeading, endPoint: .bottomTrailing),
                        lineWidth: 2.5
                    )
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(accentColor.opacity(0.09))
                    )
                    .shadow(color: accentColor.opacity(0.42), radius: 10)
                    .frame(width: localRect.width, height: localRect.height)
                    .position(x: localRect.midX, y: localRect.midY)

            case .circle:
                let diameter = max(36, max(localRect.width, localRect.height) + 14)
                ZStack {
                    Circle()
                        .stroke(accentColor.opacity(0.32), lineWidth: 6)
                        .frame(width: diameter + 6, height: diameter + 6)
                        .blur(radius: 3)
                    Circle()
                        .stroke(
                            LinearGradient(colors: [accentColor, SkyHogColors.accentEnd], startPoint: .topLeading, endPoint: .bottomTrailing),
                            lineWidth: 3.0
                        )
                        .fill(accentColor.opacity(0.08))
                        .frame(width: diameter, height: diameter)
                }
                .position(x: localRect.midX, y: localRect.midY)

            case .arrow:
                let target = CGPoint(x: localRect.midX, y: localRect.midY)
                let start = localFrom ?? defaultArrowStart(towards: target, in: canvasSize)
                AnnotationArrowShape(from: start, to: target)
                    .stroke(
                        LinearGradient(colors: [SkyHogColors.accentEnd, accentColor], startPoint: .leading, endPoint: .trailing),
                        style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round)
                    )
                    .shadow(color: accentColor.opacity(0.55), radius: 8)
                Circle()
                    .fill(accentColor.opacity(0.24))
                    .overlay(Circle().stroke(accentColor, lineWidth: 2))
                    .frame(width: 16, height: 16)
                    .position(target)

            case .pin:
                let num = item.stepNumber ?? 1
                ZStack {
                    Circle()
                        .fill(SkyHogColors.brandGradient)
                        .frame(width: 26, height: 26)
                        .shadow(color: accentColor.opacity(0.5), radius: 8)
                    Text("\(num)")
                        .font(.system(size: 13, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .position(x: localRect.midX, y: localRect.midY)

            case .callout:
                Circle()
                    .fill(accentColor)
                    .frame(width: 9, height: 9)
                    .shadow(color: accentColor.opacity(0.6), radius: 5)
                    .position(x: localRect.midX, y: localRect.midY)
            }

            if !item.label.isEmpty {
                let labelY = max(24, min(canvasSize.height - 28, localRect.minY > 44 ? localRect.minY - 22 : localRect.maxY + 22))
                let labelX = max(90, min(canvasSize.width - 90, localRect.midX))
                HStack(spacing: 5) {
                    if let num = item.stepNumber, item.kind != .pin {
                        Text("\(num)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(SkyHogColors.brandGradient))
                    }
                    Text(item.label)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 5.5)
                .skyHogLiquidGlass(in: Capsule(style: .continuous), tint: accentColor.opacity(0.12), floatingShadow: true)
                .position(x: labelX, y: labelY)
            }
        }
    }

    private func defaultArrowStart(towards target: CGPoint, in size: CGSize) -> CGPoint {
        let dx: CGFloat = target.x > size.width * 0.55 ? -92 : 92
        let dy: CGFloat = target.y > size.height * 0.55 ? -68 : 68
        return CGPoint(
            x: max(20, min(size.width - 20, target.x + dx)),
            y: max(20, min(size.height - 20, target.y + dy))
        )
    }
}

private struct AnnotationArrowShape: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        // Slight graceful curve like a hand-drawn Skydive pointer
        let mid = CGPoint(
            x: (from.x + to.x) / 2.0,
            y: (from.y + to.y) / 2.0 - 18
        )
        path.move(to: from)
        path.addQuadCurve(to: to, control: mid)

        // Arrowhead aligned with tangent at `to`
        let angle = atan2(to.y - mid.y, to.x - mid.x)
        let headLen: CGFloat = 14
        let spread: CGFloat = .pi / 6.5
        let p1 = CGPoint(x: to.x - headLen * cos(angle - spread), y: to.y - headLen * sin(angle - spread))
        let p2 = CGPoint(x: to.x - headLen * cos(angle + spread), y: to.y - headLen * sin(angle + spread))
        path.move(to: p1)
        path.addLine(to: to)
        path.addLine(to: p2)
        return path
    }
}
