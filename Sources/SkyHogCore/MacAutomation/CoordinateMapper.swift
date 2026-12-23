import AppKit
import CoreGraphics
import Foundation

struct DisplayGeometry: Equatable, Sendable {
    let displayID: CGDirectDisplayID
    /// Global logical bounds in CoreGraphics/Accessibility Top-Left coordinate space.
    let logicalBounds: CGRect
    /// Native physical pixel resolution of the display.
    let physicalSize: CGSize
    /// Target screenshot image size sent to the VLM (normally equal to `logicalBounds.size` for 1:1 mapping).
    let imageSize: CGSize

    var scaleXToLogical: CGFloat {
        guard imageSize.width > 0 else { return 1.0 }
        return logicalBounds.width / imageSize.width
    }

    var scaleYToLogical: CGFloat {
        guard imageSize.height > 0 else { return 1.0 }
        return logicalBounds.height / imageSize.height
    }

    var backingScaleFactor: CGFloat {
        guard logicalBounds.width > 0 else { return 2.0 }
        return physicalSize.width / logicalBounds.width
    }
}

/// Unified coordinate mapper between VLM image pixels, CoreGraphics/AX logical points (Top-Left),
/// and AppKit window coordinates (Bottom-Left).
enum CoordinateMapper {
    static func activeDisplayGeometry(
        maxImageDimension: CGFloat = 1470,
        preferredDisplayID: CGDirectDisplayID? = nil
    ) -> DisplayGeometry {
        var targetID = preferredDisplayID ?? CGMainDisplayID()

        if preferredDisplayID == nil {
            // Choose display containing the mouse cursor or fallback to main display.
            let cursorCG = CGEvent(source: nil)?.location ?? .zero
            var displayCount: UInt32 = 0
            var matchingID: CGDirectDisplayID = 0
            if CGGetDisplaysWithPoint(cursorCG, 1, &matchingID, &displayCount) == .success, displayCount > 0 {
                targetID = matchingID
            }
        }

        return geometry(forDisplayID: targetID, maxImageDimension: maxImageDimension)
    }

    static func geometry(forDisplayID displayID: CGDirectDisplayID, maxImageDimension: CGFloat = 1470) -> DisplayGeometry {
        let logicalBounds = CGDisplayBounds(displayID)
        let physicalSize: CGSize
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            physicalSize = CGSize(width: mode.pixelWidth, height: mode.pixelHeight)
        } else {
            physicalSize = CGSize(width: logicalBounds.width * 2, height: logicalBounds.height * 2)
        }
        let imageSize = computeTargetImageSize(logicalSize: logicalBounds.size, maxDimension: maxImageDimension)
        return DisplayGeometry(
            displayID: displayID,
            logicalBounds: logicalBounds,
            physicalSize: physicalSize,
            imageSize: imageSize
        )
    }

    static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success, count > 0 else {
            return [CGMainDisplayID()]
        }
        return Array(ids.prefix(Int(count)))
    }

    static func computeTargetImageSize(logicalSize: CGSize, maxDimension: CGFloat = 1470) -> CGSize {
        let maxSide = max(logicalSize.width, logicalSize.height)
        guard maxSide > maxDimension, maxSide > 0 else {
            return CGSize(width: round(logicalSize.width), height: round(logicalSize.height))
        }
        let ratio = maxDimension / maxSide
        return CGSize(
            width: max(1, round(logicalSize.width * ratio)),
            height: max(1, round(logicalSize.height * ratio))
        )
    }

    /// Converts `(x, y)` in screenshot image coordinates to global logical points for `CGEventPost`.
    static func imagePointToGlobalCGPoint(x: CGFloat, y: CGFloat, geometry: DisplayGeometry) -> CGPoint {
        let clampedX = min(max(0, x), geometry.imageSize.width)
        let clampedY = min(max(0, y), geometry.imageSize.height)
        return CGPoint(
            x: geometry.logicalBounds.origin.x + clampedX * geometry.scaleXToLogical,
            y: geometry.logicalBounds.origin.y + clampedY * geometry.scaleYToLogical
        )
    }

    /// Converts a global logical point (e.g. from `AXUIElement`) into screenshot image coordinates (for SoM badges).
    static func globalCGPointToImagePoint(_ point: CGPoint, geometry: DisplayGeometry) -> CGPoint {
        let localX = point.x - geometry.logicalBounds.origin.x
        let localY = point.y - geometry.logicalBounds.origin.y
        return CGPoint(
            x: localX / max(0.0001, geometry.scaleXToLogical),
            y: localY / max(0.0001, geometry.scaleYToLogical)
        )
    }

    /// Converts CoreGraphics / Accessibility (Top-Left) to AppKit `NSWindow` (Bottom-Left).
    static func cgToAppKit(point: CGPoint, mainDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: mainDisplayHeight - point.y)
    }

    /// Converts AppKit `NSWindow` (Bottom-Left) to CoreGraphics / Accessibility (Top-Left).
    static func appKitToCG(point: CGPoint, mainDisplayHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: mainDisplayHeight - point.y)
    }
}
