import AppKit
import CoreGraphics
import Foundation

// Generates a crisp Apple-style macOS squircle AppIcon.iconset for SkyHog.app.
let outputDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: outputDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else { return nil }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = rect.width * 0.225
    let squircle = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    // Soft drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.018), blur: s * 0.045, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    ctx.addPath(squircle)
    ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.08, blue: 0.16, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip to squircle for internal gradients
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()

    // Deep obsidian-midnight Apple gradient
    let bgColors = [
        CGColor(srgbRed: 0.13, green: 0.18, blue: 0.36, alpha: 1.0),
        CGColor(srgbRed: 0.06, green: 0.08, blue: 0.18, alpha: 1.0),
        CGColor(srgbRed: 0.03, green: 0.04, blue: 0.09, alpha: 1.0)
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 0.55, 1.0]) {
        ctx.drawLinearGradient(
            grad,
            start: CGPoint(x: rect.minX, y: rect.maxY),
            end: CGPoint(x: rect.maxX, y: rect.minY),
            options: []
        )
    }

    // Luminous Apple Intelligence-inspired top radial orb glow
    let glowColors = [
        CGColor(srgbRed: 0.30, green: 0.62, blue: 1.0, alpha: 0.52),
        CGColor(srgbRed: 0.52, green: 0.36, blue: 1.0, alpha: 0.22),
        CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 0.0)
    ] as CFArray
    if let radial = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 0.45, 1.0]) {
        ctx.drawRadialGradient(
            radial,
            startCenter: CGPoint(x: s * 0.5, y: s * 0.62),
            startRadius: 0,
            endCenter: CGPoint(x: s * 0.5, y: s * 0.52),
            endRadius: s * 0.48,
            options: []
        )
    }

    // Translucent glass ring halo
    let ringRadius = s * 0.27
    let ringRect = CGRect(x: s / 2 - ringRadius, y: s / 2 - ringRadius, width: ringRadius * 2, height: ringRadius * 2)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(max(1.5, s * 0.012))
    ctx.strokeEllipse(in: ringRect)

    // Crisp 4-point luminous sparkle glyph + voice wave bars
    let cx = s * 0.5
    let cy = s * 0.5
    let rOuter = s * 0.21
    let rInner = s * 0.055

    let star = CGMutablePath()
    star.move(to: CGPoint(x: cx, y: cy + rOuter))
    star.addQuadCurve(to: CGPoint(x: cx + rOuter, y: cy), control: CGPoint(x: cx + rInner, y: cy + rInner))
    star.addQuadCurve(to: CGPoint(x: cx, y: cy - rOuter), control: CGPoint(x: cx + rInner, y: cy - rInner))
    star.addQuadCurve(to: CGPoint(x: cx - rOuter, y: cy), control: CGPoint(x: cx - rInner, y: cy - rInner))
    star.addQuadCurve(to: CGPoint(x: cx, y: cy + rOuter), control: CGPoint(x: cx - rInner, y: cy + rInner))
    star.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.05, color: CGColor(srgbRed: 0.40, green: 0.72, blue: 1.0, alpha: 0.75))
    ctx.addPath(star)
    ctx.setFillColor(CGColor(srgbRed: 0.98, green: 0.99, blue: 1.0, alpha: 0.96))
    ctx.fillPath()
    ctx.restoreGState()

    // Specular inner rim stroke
    ctx.addPath(squircle)
    ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(max(1.5, s * 0.008))
    ctx.strokePath()
    ctx.restoreGState()

    guard let cgImage = ctx.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    if let png = renderIcon(size: px) {
        try png.write(to: URL(fileURLWithPath: "\(outputDir)/\(name)"))
    }
}
print("Generated iconset in \(outputDir)")
