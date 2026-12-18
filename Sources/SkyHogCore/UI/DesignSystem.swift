import AppKit
import SwiftUI

enum SkyHogColors {
    static let accentStart = Color.blue
    static let accentEnd = Color.indigo
    static let listeningGlow = Color.blue
    static let success = Color.green
    static let warning = Color.orange
    static let danger = Color.red

    static let brandGradient = LinearGradient(
        colors: [
            Color(red: 0.22, green: 0.56, blue: 1.0),
            Color(red: 0.44, green: 0.38, blue: 1.0)
        ],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

enum SkyHogMotion {
    static let morph = Animation.spring(response: 0.30, dampingFraction: 0.84)
    static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.86)
    static let gentle = Animation.easeInOut(duration: 0.18)
}

// MARK: - Native Apple Liquid Glass (macOS 26 / 27) with graceful macOS 15 fallback

/// Groups adjacent Liquid Glass surfaces so macOS 26+ optically merges specular highlights and morphs smoothly.
struct SkyHogGlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: () -> Content

    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content()
            }
        } else {
            content()
        }
    }
}

/// Applies genuine Apple macOS 26/27 Liquid Glass (`.glassEffect`) directly to any shape without double-stroking or clipping specular edges.
struct SkyHogLiquidGlassModifier<S: Shape>: ViewModifier {
    let shape: S
    var tint: Color? = nil
    var interactive: Bool = false
    var clearStyle: Bool = false
    var floatingShadow: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            let base: Glass = clearStyle ? .clear : .regular
            let tinted: Glass = if let tint { base.tint(tint) } else { base }
            let finalGlass: Glass = interactive ? tinted.interactive() : tinted

            // Pure native Apple Liquid Glass — macOS 26/27 renders optical refraction,
            // dynamic specular rim highlight, and elevation shadow natively without artificial overlays.
            content
                .glassEffect(finalGlass, in: shape)
        } else {
            content
                .background {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay {
                            if let tint {
                                shape.fill(tint.opacity(0.18))
                            }
                        }
                        .overlay {
                            shape.stroke(
                                Color.white.opacity(colorScheme == .dark ? 0.24 : 0.62),
                                lineWidth: 0.75
                            )
                        }
                        .shadow(
                            color: floatingShadow ? Color.black.opacity(colorScheme == .dark ? 0.34 : 0.14) : .clear,
                            radius: floatingShadow ? 14 : 0,
                            x: 0,
                            y: floatingShadow ? 6 : 0
                        )
                }
        }
    }
}

extension View {
    /// Applies authentic Apple Liquid Glass for the given shape.
    func skyHogLiquidGlass<S: Shape>(
        in shape: S,
        tint: Color? = nil,
        interactive: Bool = false,
        clearStyle: Bool = false,
        floatingShadow: Bool = true
    ) -> some View {
        modifier(
            SkyHogLiquidGlassModifier(
                shape: shape,
                tint: tint,
                interactive: interactive,
                clearStyle: clearStyle,
                floatingShadow: floatingShadow
            )
        )
    }

    /// Applies Apple's native Liquid Glass button style on macOS 26+ (`.glass` or `.glassProminent`).
    @ViewBuilder
    func skyHogGlassButton(prominent: Bool = false) -> some View {
        if #available(macOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent)
            } else {
                self.buttonStyle(.glass)
            }
        } else {
            if prominent {
                self.buttonStyle(.borderedProminent)
            } else {
                self.buttonStyle(.bordered)
            }
        }
    }

    /// Attaches a Liquid Glass morph identity on macOS 26+ so HUD pills transition like liquid mercury.
    @ViewBuilder
    func skyHogGlassMorphID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        if #available(macOS 26.0, *) {
            self
                .glassEffectID(id, in: namespace)
                .glassEffectTransition(.matchedGeometry)
        } else {
            self
        }
    }
}

/// Convenience rounded-rectangle Liquid Glass surface.
struct SkyHogGlassSurface<Content: View>: View {
    let cornerRadius: CGFloat
    var accentTint: Color? = nil
    var interactive: Bool = false
    var floatingShadow: Bool = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .skyHogLiquidGlass(
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
                tint: accentTint,
                interactive: interactive,
                floatingShadow: floatingShadow
            )
    }
}

/// Convenience capsule Liquid Glass surface (1-to-1 Apple Dynamic Island / macOS 26 pill).
struct SkyHogGlassCapsule<Content: View>: View {
    var accentTint: Color? = nil
    var interactive: Bool = false
    var floatingShadow: Bool = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .skyHogLiquidGlass(
                in: Capsule(style: .continuous),
                tint: accentTint,
                interactive: interactive,
                floatingShadow: floatingShadow
            )
    }
}

struct AppleBadgePill: View {
    let text: String
    var icon: String? = nil
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3.5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 9.5, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 7.5)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.12))
        )
    }
}

struct KeyCapBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            )
    }
}

enum SubtleSoundFeedback {
    enum Cue {
        case listenStart
        case done
        case cancel
        case confirm
    }

    @MainActor
    static func play(_ cue: Cue, enabled: Bool) {
        guard enabled else { return }
        let name: String
        let volume: Float
        switch cue {
        case .listenStart:
            name = "Tink"
            volume = 0.20
        case .done:
            name = "Glass"
            volume = 0.18
        case .cancel:
            name = "Pop"
            volume = 0.16
        case .confirm:
            name = "Submarine"
            volume = 0.22
        }
        if let sound = NSSound(named: NSSound.Name(name)) {
            sound.volume = volume
            sound.play()
        }
    }
}
