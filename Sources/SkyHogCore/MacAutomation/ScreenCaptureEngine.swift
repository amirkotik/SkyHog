import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CapturedScreen: Sendable {
    let geometry: DisplayGeometry
    let jpegDataURL: String
    let byteCount: Int
    let dHash: UInt64
    let annotatedElementCount: Int
}

enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case displayNotFound
    case captureFailed(String)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Нет разрешения «Запись экрана» (Screen Recording) для SkyHog."
        case .displayNotFound:
            return "Не удалось найти активный дисплей для скриншота."
        case .captureFailed(let detail):
            return "Ошибка захвата экрана: \(detail)"
        case .encodingFailed:
            return "Не удалось сжать скриншот в JPEG."
        }
    }
}

/// Layer 2 visual capture powered by `ScreenCaptureKit`.
/// Automatically excludes SkyHog's own floating HUD, converts HDR -> sRGB, resizes cleanly to logical
/// coordinates, optionally renders Set-of-Mark badges, and computes a 64-bit dHash for stuck detection.
final class ScreenCaptureEngine: Sendable {
    func captureActiveDisplay(
        annotateWith elements: [UIElementInfo] = [],
        jpegQuality: CGFloat = 0.74
    ) async throws -> CapturedScreen {
        // Do NOT hard-gate on `CGPreflightScreenCaptureAccess()`, because macOS caches false negatives
        // across process lifetimes even after the user enables Screen Recording.
        // Calling `SCShareableContent` directly is the authoritative runtime check.
        let geometry = CoordinateMapper.activeDisplayGeometry(maxImageDimension: 1280)
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.permissionDenied
        }

        guard let scDisplay = content.displays.first(where: { $0.displayID == geometry.displayID })
            ?? content.displays.first else {
            throw ScreenCaptureError.displayNotFound
        }

        // Exclude SkyHog's own HUD & windows so the agent never sees or clicks our overlay!
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }

        let filter = SCContentFilter(
            display: scDisplay,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )

        let config = SCStreamConfiguration()
        config.width = Int(geometry.imageSize.width)
        config.height = Int(geometry.imageSize.height)
        config.showsCursor = true
        config.scalesToFit = true
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.sRGB

        let rawImage: CGImage
        do {
            rawImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        // Normalize into sRGB bitmap at exact target dimensions and draw optional Set-of-Mark pills.
        let (finalImage, drawnCount) = renderNormalizedSRGB(
            image: rawImage,
            geometry: geometry,
            elements: elements
        )

        let hash = Self.computeDHash(for: finalImage)

        guard let jpegData = encodeJPEG(image: finalImage, quality: jpegQuality) else {
            throw ScreenCaptureError.encodingFailed
        }

        let base64 = jpegData.base64EncodedString()
        return CapturedScreen(
            geometry: geometry,
            jpegDataURL: "data:image/jpeg;base64,\(base64)",
            byteCount: jpegData.count,
            dHash: hash,
            annotatedElementCount: drawnCount
        )
    }

    // MARK: - sRGB Normalization & Set-of-Mark Overlay

    private func renderNormalizedSRGB(
        image: CGImage,
        geometry: DisplayGeometry,
        elements: [UIElementInfo]
    ) -> (CGImage, Int) {
        let width = Int(geometry.imageSize.width)
        let height = Int(geometry.imageSize.height)
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return (image, 0)
        }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard !elements.isEmpty else {
            return (ctx.makeImage() ?? image, 0)
        }

        // Draw crisp Set-of-Mark badges on a flipped coordinate transform matching Top-Left display space.
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        var drawnCount = 0
        var occupiedBadgeRects: [CGRect] = []
        let font = CTFontCreateWithName("SFProText-Bold" as CFString, 10.5, nil)

        for el in elements.prefix(65) {
            let imgOrigin = CoordinateMapper.globalCGPointToImagePoint(el.frame.origin, geometry: geometry)
            let imgW = el.frame.width / max(0.0001, geometry.scaleXToLogical)
            let imgH = el.frame.height / max(0.0001, geometry.scaleYToLogical)
            let box = CGRect(x: imgOrigin.x, y: imgOrigin.y, width: imgW, height: imgH)

            guard box.width >= 10, box.height >= 10,
                  box.maxX > 0, box.maxY > 0,
                  box.minX < CGFloat(width), box.minY < CGFloat(height) else {
                continue
            }

            let label = "\(el.id)"
            let badgeW: CGFloat = label.count >= 2 ? 20 : 15
            let badgeH: CGFloat = 13
            // Place badge neatly at top-left edge so it never covers center text of buttons/links.
            let badgeRect = CGRect(
                x: min(max(1, box.minX - 2), CGFloat(width) - badgeW - 1),
                y: min(max(1, box.minY - 6), CGFloat(height) - badgeH - 1),
                width: badgeW,
                height: badgeH
            )

            // Skip overlapping badges so text stays readable for the VLM.
            if occupiedBadgeRects.contains(where: { $0.intersects(badgeRect) }) {
                continue
            }
            occupiedBadgeRects.append(badgeRect)

            // Subtle outline around element
            ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.52, blue: 1.0, alpha: 0.38))
            ctx.setLineWidth(0.9)
            ctx.stroke(box)

            // Crisp translucent pill badge
            let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.44, blue: 0.96, alpha: 0.80))
            ctx.addPath(pillPath)
            ctx.fillPath()

            // Crisp white index number
            ctx.saveGState()
            ctx.translateBy(x: badgeRect.minX, y: badgeRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let attrStr = NSAttributedString(string: label, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, [])
            let textX = (badgeW - bounds.width) / 2.0
            let textY = (badgeH - bounds.height) / 2.0 + 1.0
            ctx.textPosition = CGPoint(x: textX, y: textY)
            CTLineDraw(line, ctx)
            ctx.restoreGState()

            drawnCount += 1
        }

        ctx.restoreGState()
        return (ctx.makeImage() ?? image, drawnCount)
    }

    private func encodeJPEG(image: CGImage, quality: CGFloat) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    // MARK: - 64-bit Perceptual Difference Hash (dHash)

    static func computeDHash(for image: CGImage) -> UInt64 {
        let width = 9
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height)

        guard let graySpace = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
              let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: graySpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
              ) else {
            return 0
        }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))

        var hash: UInt64 = 0
        var bitIndex: UInt64 = 0
        for row in 0..<height {
            for col in 0..<(width - 1) {
                let left = pixels[row * width + col]
                let right = pixels[row * width + col + 1]
                if left > right {
                    hash |= (1 << bitIndex)
                }
                bitIndex += 1
            }
        }
        return hash
    }

    static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }
}
