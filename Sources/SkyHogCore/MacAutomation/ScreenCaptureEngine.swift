import AppKit
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision

struct CapturedScreen: Sendable {
    let geometry: DisplayGeometry
    let jpegDataURL: String
    let byteCount: Int
    let dHash: UInt64
    let annotatedElementCount: Int
    let fromLiveStream: Bool
    let ocrElements: [UIElementInfo]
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

/// Pure, testable Privacy Shield matcher for excluding sensitive apps (1Password, Passwords, Keychain, etc.)
/// from both `ScreenCaptureKit` filters and Accessibility inspection.
enum PrivacyShieldMatcher {
    static func isProtectedApp(name: String, bundleIdentifier: String, excludedApps: [String]) -> Bool {
        let lowerName = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerBundle = bundleIdentifier.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lowerName.isEmpty || !lowerBundle.isEmpty else { return false }

        for rawPattern in excludedApps {
            let pat = rawPattern.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pat.isEmpty else { continue }
            if !lowerName.isEmpty && (lowerName == pat || lowerName.contains(pat)) {
                return true
            }
            if !lowerBundle.isEmpty && lowerBundle.contains(pat.replacingOccurrences(of: " ", with: "")) {
                return true
            }
        }
        return false
    }
}

/// Pure, testable Frame-Settling decision logic for Skydive-speed action completion without blind sleeps.
enum FrameSettlingPolicy {
    enum Decision: Equatable, Sendable {
        case keepWaiting
        case settled
    }

    static func evaluate(
        baselineDHash: UInt64?,
        currentDHash: UInt64,
        sawChange: Bool,
        msSinceLastChange: Double,
        elapsedMs: Double,
        minWaitMs: Double,
        settleMs: Double,
        maxWaitMs: Double
    ) -> (sawChange: Bool, decision: Decision) {
        var changed = sawChange
        if let base = baselineDHash, ScreenCaptureEngine.hammingDistance(base, currentDHash) >= 2 {
            changed = true
        }
        if elapsedMs >= maxWaitMs {
            return (changed, .settled)
        }
        if elapsedMs < minWaitMs {
            return (changed, .keepWaiting)
        }
        if changed && msSinceLastChange >= settleMs {
            return (changed, .settled)
        }
        return (changed, .keepWaiting)
    }
}

/// Live `SCStream` frame receiver active ONLY during task execution (0% CPU/GPU while idle).
private final class LiveStreamBufferDelegate: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    struct FrameEntry {
        let image: CGImage
        let dHash: UInt64
        let timestamp: CFAbsoluteTime
    }

    private let lock = NSLock()
    private var latestFrame: FrameEntry?
    private var lastFrameChangeAt: CFAbsoluteTime = 0
    private var isFailed: Bool = false

    func latest() -> (entry: FrameEntry?, lastChangeAt: CFAbsoluteTime, failed: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (latestFrame, lastFrameChangeAt, isFailed)
    }

    func reset() {
        lock.lock()
        latestFrame = nil
        lastFrameChangeAt = 0
        isFailed = false
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              CMSampleBufferIsValid(sampleBuffer),
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        guard status == noErr, let cgImage else { return }

        let now = CFAbsoluteTimeGetCurrent()
        let hash = ScreenCaptureEngine.computeDHash(for: cgImage)

        lock.lock()
        if let prev = latestFrame {
            if ScreenCaptureEngine.hammingDistance(prev.dHash, hash) >= 2 {
                lastFrameChangeAt = now
            }
        } else {
            lastFrameChangeAt = now
        }
        latestFrame = FrameEntry(image: cgImage, dHash: hash, timestamp: now)
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        isFailed = true
        lock.unlock()
    }
}

/// Layer 2 visual capture powered by `ScreenCaptureKit` with:
/// 1. Live `SCStream` 12 FPS ring-buffer active ONLY during tasks (0% idle CPU, <15ms capture latency).
/// 2. `dHash` Frame-Settling detector replacing blind 220–650ms sleeps.
/// 3. Privacy Shield excluding sensitive apps (1Password, Keychain, Bitwarden, etc.) at OS compositor level.
/// 4. High-res 2× `captureZoomRegion` for surgical VLM accuracy on tiny icons/tables.
final class ScreenCaptureEngine: @unchecked Sendable {
    private let streamLock = NSLock()
    private var activeStream: SCStream?
    private var streamDelegate: LiveStreamBufferDelegate?
    private var streamGeometry: DisplayGeometry?
    private var streamExcludedKey: String = ""
    private var streamMaxDim: CGFloat = 1280
    private let streamQueue = DispatchQueue(label: "com.skyhog.screenstream", qos: .userInteractive)

    // MARK: - Live SCStream Lifecycle (Active Only During Tasks)

    func startLiveSession(
        maxImageDimension: CGFloat = 1024,
        excludedAppNames: [String] = [],
        preferredDisplayID: CGDirectDisplayID? = nil
    ) async {
        let geometry = CoordinateMapper.activeDisplayGeometry(
            maxImageDimension: maxImageDimension,
            preferredDisplayID: preferredDisplayID
        )
        let excludedKey = excludedAppNames.sorted().joined(separator: "|")

        let alreadyMatches: Bool = streamLock.withLock {
            activeStream != nil
                && streamGeometry?.displayID == geometry.displayID
                && streamMaxDim == maxImageDimension
                && streamExcludedKey == excludedKey
                && (streamDelegate?.latest().failed == false)
        }
        if alreadyMatches { return }

        await stopLiveSession()

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == geometry.displayID })
                ?? content.displays.first else {
                return
            }

            let filter = buildContentFilter(display: scDisplay, content: content, excludedAppNames: excludedAppNames)
            let config = SCStreamConfiguration()
            config.width = Int(geometry.imageSize.width)
            config.height = Int(geometry.imageSize.height)
            config.showsCursor = true
            config.scalesToFit = true
            config.captureResolution = .best
            config.colorSpaceName = CGColorSpace.sRGB
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: 12) // 12 FPS while active
            config.queueDepth = 2

            let delegate = LiveStreamBufferDelegate()
            let stream = SCStream(filter: filter, configuration: config, delegate: delegate)
            try stream.addStreamOutput(delegate, type: .screen, sampleHandlerQueue: streamQueue)
            try await stream.startCapture()

            streamLock.withLock {
                self.activeStream = stream
                self.streamDelegate = delegate
                self.streamGeometry = geometry
                self.streamExcludedKey = excludedKey
                self.streamMaxDim = maxImageDimension
            }
        } catch {
            // Live stream is an accelerator; single-shot captureActiveDisplay remains a seamless fallback.
            SkyHogLogger.info("SCStream live session unavailable (\(error.localizedDescription)); using single-shot capture.")
        }
    }

    func stopLiveSession() async {
        let streamToStop: SCStream? = streamLock.withLock {
            let s = activeStream
            activeStream = nil
            streamDelegate?.reset()
            streamDelegate = nil
            streamGeometry = nil
            streamExcludedKey = ""
            return s
        }
        if let streamToStop {
            try? await streamToStop.stopCapture()
        }
    }

    /// Waits briskly for the UI to reflect an executed action and settle (via live `SCStream` dHash changes),
    /// cutting 220–650ms blind sleeps down to ~65–120ms for snappy interactions!
    func waitForSettledDisplay(
        afterBaselineDHash baselineDHash: UInt64?,
        minWaitMs: Int = 55,
        settleMs: Int = 65,
        maxWaitMs: Int = 340
    ) async {
        let hasLive: Bool = streamLock.withLock { activeStream != nil && streamDelegate != nil }
        guard hasLive else {
            // No live stream active — wait a compact fixed settling interval.
            let fallbackMs = min(maxWaitMs, max(minWaitMs, 180))
            try? await Task.sleep(for: .milliseconds(fallbackMs))
            return
        }

        let started = CFAbsoluteTimeGetCurrent()
        var sawChange = false

        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000.0
            let snapshot = streamLock.withLock { streamDelegate?.latest() }

            if let entry = snapshot?.entry {
                let msSinceChange = max(0, (CFAbsoluteTimeGetCurrent() - (snapshot?.lastChangeAt ?? started)) * 1000.0)
                let res = FrameSettlingPolicy.evaluate(
                    baselineDHash: baselineDHash,
                    currentDHash: entry.dHash,
                    sawChange: sawChange,
                    msSinceLastChange: msSinceChange,
                    elapsedMs: elapsedMs,
                    minWaitMs: Double(minWaitMs),
                    settleMs: Double(settleMs),
                    maxWaitMs: Double(maxWaitMs)
                )
                sawChange = res.sawChange
                if res.decision == .settled {
                    return
                }
            } else if elapsedMs >= Double(maxWaitMs) {
                return
            }
        }
    }

    // MARK: - Primary Capture (Live Ring-Buffer Fast Path + Single-Shot Fallback)

    func captureActiveDisplay(
        annotateWith elements: [UIElementInfo] = [],
        jpegQuality: CGFloat = 0.72,
        maxImageDimension: CGFloat = 1470,
        excludedAppNames: [String] = [],
        preferredDisplayID: CGDirectDisplayID? = nil,
        lastClickImagePoint: CGPoint? = nil
    ) async throws -> CapturedScreen {
        let geometry = CoordinateMapper.activeDisplayGeometry(
            maxImageDimension: maxImageDimension,
            preferredDisplayID: preferredDisplayID
        )

        // Fast path (<15 ms): grab latest fresh frame (<1.2 s old) from active SCStream if geometry matches.
        let excludedKey = excludedAppNames.sorted().joined(separator: "|")
        let liveFrame: (image: CGImage, geometry: DisplayGeometry)? = streamLock.withLock {
            guard activeStream != nil,
                  let delegate = streamDelegate,
                  let geom = streamGeometry,
                  geom.displayID == geometry.displayID,
                  streamMaxDim == maxImageDimension,
                  streamExcludedKey == excludedKey else {
                return nil
            }
            let snap = delegate.latest()
            guard !snap.failed, let entry = snap.entry,
                  (CFAbsoluteTimeGetCurrent() - entry.timestamp) < 1.2 else {
                return nil
            }
            return (entry.image, geom)
        }

        if let liveFrame {
            return try finalizeCapturedImage(
                rawImage: liveFrame.image,
                geometry: liveFrame.geometry,
                elements: elements,
                jpegQuality: jpegQuality,
                fromLiveStream: true,
                lastClickImagePoint: lastClickImagePoint
            )
        }

        // Single-shot fallback (also authoritative runtime Screen Recording check).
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

        let filter = buildContentFilter(display: scDisplay, content: content, excludedAppNames: excludedAppNames)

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

        return try finalizeCapturedImage(
            rawImage: rawImage,
            geometry: geometry,
            elements: elements,
            jpegQuality: jpegQuality,
            fromLiveStream: false,
            lastClickImagePoint: lastClickImagePoint
        )
    }

    // MARK: - High-Resolution 2× Zoom Region Capture (Surgical Accuracy for Tiny UI)

    func captureZoomRegion(
        imageRect: CGRect,
        geometry: DisplayGeometry,
        excludedAppNames: [String] = []
    ) async throws -> (jpegDataURL: String, coveredImageRect: CGRect) {
        let clampedX = max(0, min(geometry.imageSize.width - 40, imageRect.origin.x))
        let clampedY = max(0, min(geometry.imageSize.height - 40, imageRect.origin.y))
        let clampedW = max(60, min(geometry.imageSize.width - clampedX, imageRect.width))
        let clampedH = max(60, min(geometry.imageSize.height - clampedY, imageRect.height))
        let coveredRect = CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)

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

        let filter = buildContentFilter(display: scDisplay, content: content, excludedAppNames: excludedAppNames)
        let config = SCStreamConfiguration()
        // Capture full native Retina resolution for the crop so small icons/text stay razor sharp!
        let sourceRectLogical = CGRect(
            x: coveredRect.origin.x * geometry.scaleXToLogical,
            y: coveredRect.origin.y * geometry.scaleYToLogical,
            width: coveredRect.width * geometry.scaleXToLogical,
            height: coveredRect.height * geometry.scaleYToLogical
        )
        config.sourceRect = sourceRectLogical
        let targetW = min(1024, max(320, Int(round(coveredRect.width * 2.0))))
        let targetH = min(1024, max(240, Int(round(coveredRect.height * 2.0))))
        config.width = targetW
        config.height = targetH
        config.showsCursor = true
        config.scalesToFit = true
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.sRGB

        let cropped = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let annotated = drawCoordinateGrid(on: cropped, originalImageRect: coveredRect)
        guard let jpegData = encodeJPEG(image: annotated, quality: 0.80) else {
            throw ScreenCaptureError.encodingFailed
        }
        return ("data:image/jpeg;base64,\(jpegData.base64EncodedString())", coveredRect)
    }

    /// Fast on-device Apple Vision OCR fallback (Neural Engine, ~25–45 ms) used when Accessibility returns very few
    /// elements (e.g., canvas apps, games, PDFs, custom Electron/Web UIs) — gives exact clickable text targets!
    static func recognizeClickableTextTargets(
        in image: CGImage,
        geometry: DisplayGeometry,
        startingId: Int = 1,
        maxItems: Int = 35,
        minLogicalYOffset: CGFloat = 0
    ) -> [UIElementInfo] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["ru-RU", "en-US"]

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results, !observations.isEmpty else { return [] }
        var results: [UIElementInfo] = []
        var nextId = startingId

        for obs in observations {
            guard results.count < maxItems else { break }
            guard let top = obs.topCandidates(1).first else { continue }
            let text = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count >= 2, text.count <= 48 else { continue }

            // Vision boundingBox is normalized Bottom-Left; convert to global CoreGraphics Top-Left logical points.
            let bb = obs.boundingBox
            let relY = (1.0 - bb.origin.y - bb.height) * geometry.logicalBounds.height
            if relY < minLogicalYOffset { continue }
            let x = geometry.logicalBounds.origin.x + bb.origin.x * geometry.logicalBounds.width
            let y = geometry.logicalBounds.origin.y + relY
            let w = bb.width * geometry.logicalBounds.width
            let h = bb.height * geometry.logicalBounds.height
            guard w >= 12, h >= 8 else { continue }

            results.append(
                UIElementInfo(
                    id: nextId,
                    role: "OCRText",
                    title: text,
                    valuePreview: "",
                    frame: CGRect(x: x, y: y, width: w, height: h),
                    isEnabled: true,
                    isFocused: false,
                    actions: ["click"]
                )
            )
            nextId += 1
        }
        return results
    }

    // MARK: - Internal Composition Helpers

    private func buildContentFilter(
        display: SCDisplay,
        content: SCShareableContent,
        excludedAppNames: [String]
    ) -> SCContentFilter {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { app in
            if app.processID == ownPID { return true }
            return PrivacyShieldMatcher.isProtectedApp(
                name: app.applicationName,
                bundleIdentifier: app.bundleIdentifier,
                excludedApps: excludedAppNames
            )
        }
        return SCContentFilter(
            display: display,
            excludingApplications: excludedApps,
            exceptingWindows: []
        )
    }

    private func finalizeCapturedImage(
        rawImage: CGImage,
        geometry: DisplayGeometry,
        elements: [UIElementInfo],
        jpegQuality: CGFloat,
        fromLiveStream: Bool,
        lastClickImagePoint: CGPoint? = nil
    ) throws -> CapturedScreen {
        // Smart Apple Vision ANE OCR fallback:
        // Trigger whenever the main window content body (below top chrome y > 115) has < 10 AX elements!
        // This ensures Chrome/Safari web canvases (Kleki, Figma, YouTube, PDFs) ALWAYS get clickable OCR labels
        // even when browser tabs/toolbars already supply 25+ AX elements along the top bar.
        let contentThresholdY = geometry.logicalBounds.origin.y + 115
        let bodyAXCount = elements.filter { $0.frame.midY > contentThresholdY }.count

        var mergedElements = elements
        var ocrElements: [UIElementInfo] = []
        if elements.count < 8 || bodyAXCount < 10 {
            let nextId = (elements.map(\.id).max() ?? 0) + 1
            ocrElements = Self.recognizeClickableTextTargets(
                in: rawImage,
                geometry: geometry,
                startingId: nextId,
                maxItems: 28,
                minLogicalYOffset: elements.count >= 8 ? 115 : 0
            )
            mergedElements.append(contentsOf: ocrElements)
        }

        let (finalImage, drawnCount) = renderNormalizedSRGB(
            image: rawImage,
            geometry: geometry,
            elements: mergedElements,
            lastClickImagePoint: lastClickImagePoint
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
            annotatedElementCount: drawnCount,
            fromLiveStream: fromLiveStream,
            ocrElements: ocrElements
        )
    }

    /// Draws subtle coordinate ruler ticks on zoomed crops showing EXACT full-screen `click(x, y)` coordinates.
    private func drawCoordinateGrid(on image: CGImage, originalImageRect: CGRect) -> CGImage {
        let width = image.width
        let height = image.height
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
            return image
        }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        let font = CTFontCreateWithName("SFMono-Bold" as CFString, 10, nil)
        ctx.setStrokeColor(CGColor(srgbRed: 0.15, green: 0.62, blue: 1.0, alpha: 0.28))
        ctx.setLineWidth(1.0)

        let divisions = 4
        for i in 1..<divisions {
            let frac = CGFloat(i) / CGFloat(divisions)
            let px = frac * CGFloat(width)
            let py = frac * CGFloat(height)
            ctx.move(to: CGPoint(x: px, y: 0))
            ctx.addLine(to: CGPoint(x: px, y: CGFloat(height)))
            ctx.move(to: CGPoint(x: 0, y: py))
            ctx.addLine(to: CGPoint(x: CGFloat(width), y: py))
            ctx.strokePath()

            let origX = Int(round(originalImageRect.origin.x + originalImageRect.width * frac))
            let origY = Int(round(originalImageRect.origin.y + originalImageRect.height * frac))
            drawTinyTag(ctx: ctx, text: "x:\(origX)", at: CGPoint(x: px + 2, y: 12), font: font)
            drawTinyTag(ctx: ctx, text: "y:\(origY)", at: CGPoint(x: 4, y: py + 12), font: font)
        }

        ctx.restoreGState()
        return ctx.makeImage() ?? image
    }

    private func drawTinyTag(ctx: CGContext, text: String, at point: CGPoint, font: CTFont) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.white
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        let bgRect = CGRect(x: point.x - 2, y: point.y - 10, width: bounds.width + 6, height: 13)
        ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.25, blue: 0.65, alpha: 0.78))
        ctx.fill(bgRect)

        ctx.saveGState()
        ctx.translateBy(x: point.x + 1, y: point.y + 1)
        ctx.scaleBy(x: 1, y: -1)
        ctx.textPosition = .zero
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    // MARK: - sRGB Normalization & Set-of-Mark Overlay

    private func renderNormalizedSRGB(
        image: CGImage,
        geometry: DisplayGeometry,
        elements: [UIElementInfo],
        lastClickImagePoint: CGPoint? = nil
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

        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        // 1. Subtle edge-only coordinate ruler ticks every 200px (zero occlusion over UI, sharp spatial anchor for VLM!)
        let rulerFont = CTFontCreateWithName("SFMono-Bold" as CFString, 9, nil)
        ctx.setStrokeColor(CGColor(srgbRed: 0.15, green: 0.58, blue: 1.0, alpha: 0.45))
        ctx.setLineWidth(1.0)
        var rx = 200
        while rx < width - 40 {
            ctx.move(to: CGPoint(x: CGFloat(rx), y: 0))
            ctx.addLine(to: CGPoint(x: CGFloat(rx), y: 8))
            ctx.strokePath()
            drawTinyTag(ctx: ctx, text: "\(rx)", at: CGPoint(x: CGFloat(rx) + 2, y: 11), font: rulerFont)
            rx += 200
        }
        var ry = 200
        while ry < height - 30 {
            ctx.move(to: CGPoint(x: 0, y: CGFloat(ry)))
            ctx.addLine(to: CGPoint(x: 8, y: CGFloat(ry)))
            ctx.strokePath()
            drawTinyTag(ctx: ctx, text: "\(ry)", at: CGPoint(x: 4, y: CGFloat(ry) + 11), font: rulerFont)
            ry += 200
        }

        // 2. Last-click visual crosshair (Skydive closed-loop spatial self-correction — visible only to VLM!)
        if let pt = lastClickImagePoint,
           pt.x >= 0, pt.y >= 0, pt.x <= CGFloat(width), pt.y <= CGFloat(height) {
            let r: CGFloat = 11
            ctx.setStrokeColor(CGColor(srgbRed: 1.0, green: 0.22, blue: 0.22, alpha: 0.90))
            ctx.setLineWidth(2.0)
            ctx.strokeEllipse(in: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
            ctx.move(to: CGPoint(x: pt.x - r - 4, y: pt.y))
            ctx.addLine(to: CGPoint(x: pt.x + r + 4, y: pt.y))
            ctx.move(to: CGPoint(x: pt.x, y: pt.y - r - 4))
            ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + r + 4))
            ctx.strokePath()
            let labelX = min(CGFloat(width) - 86, max(6, pt.x + 14))
            let labelY = min(CGFloat(height) - 8, max(16, pt.y - 6))
            drawTinyTag(ctx: ctx, text: "last(\(Int(round(pt.x))),\(Int(round(pt.y))))", at: CGPoint(x: labelX, y: labelY), font: rulerFont)
        }

        guard !elements.isEmpty else {
            ctx.restoreGState()
            return (ctx.makeImage() ?? image, 0)
        }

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
            let badgeRect = CGRect(
                x: min(max(1, box.minX - 2), CGFloat(width) - badgeW - 1),
                y: min(max(1, box.minY - 6), CGFloat(height) - badgeH - 1),
                width: badgeW,
                height: badgeH
            )

            if occupiedBadgeRects.contains(where: { $0.intersects(badgeRect) }) {
                continue
            }
            occupiedBadgeRects.append(badgeRect)

            ctx.setStrokeColor(CGColor(srgbRed: 0.08, green: 0.52, blue: 1.0, alpha: 0.38))
            ctx.setLineWidth(0.9)
            ctx.stroke(box)

            let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 3.5, cornerHeight: 3.5, transform: nil)
            ctx.setFillColor(CGColor(srgbRed: 0.06, green: 0.44, blue: 0.96, alpha: 0.80))
            ctx.addPath(pillPath)
            ctx.fillPath()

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
