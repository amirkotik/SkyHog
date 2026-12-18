import CoreGraphics
import Foundation

struct ToolExecutionResult: Sendable {
    let outputText: String
    let imageDataURL: String?
    let dHash: UInt64?
    let treeHash: Int?
    let succeeded: Bool
    let isVisualAction: Bool
}

struct StepPresentation: Sendable {
    let kind: StepKind
    let title: String
    let detail: String
}

struct VisualObservation: Sendable {
    let summary: String
    let imageDataURL: String?
    let dHash: UInt64?
    let treeHash: Int?
}

/// Closed-loop 3-layer macOS toolset (Skydive-style):
/// Every GUI action automatically captures and returns a fresh screenshot + updated Accessibility `#id` tree
/// so the model works step-by-step with real-time visual verification after EVERY action.
final class ToolRegistry: @unchecked Sendable {
    let nativeActions: NativeActions
    let accessibility: AccessibilityEngine
    let screenCapture: ScreenCaptureEngine
    let inputInjector: InputInjector

    private let geometryLock = NSLock()
    private var lastCapturedGeometry: DisplayGeometry?

    init(
        nativeActions: NativeActions = NativeActions(),
        accessibility: AccessibilityEngine = AccessibilityEngine(),
        screenCapture: ScreenCaptureEngine = ScreenCaptureEngine(),
        inputInjector: InputInjector = InputInjector()
    ) {
        self.nativeActions = nativeActions
        self.accessibility = accessibility
        self.screenCapture = screenCapture
        self.inputInjector = inputInjector
    }

    // MARK: - Closed-Loop Visual Observation Helper

    func captureObservation(useSetOfMark: Bool, maxElements: Int = 55) async -> VisualObservation {
        let snapshot = accessibility.inspectFrontmostApplication(
            maxElements: maxElements,
            maxDepth: 10,
            maxVisitedNodes: 380,
            timeBudgetSeconds: 0.20
        )

        // Always attempt ScreenCaptureKit directly (never gate on stale CGPreflightScreenCaptureAccess).
        do {
            let captured = try await screenCapture.captureActiveDisplay(
                annotateWith: useSetOfMark ? snapshot.elements : []
            )
            storeCapturedGeometry(captured.geometry)
            let header = "Screen \(Int(captured.geometry.imageSize.width))x\(Int(captured.geometry.imageSize.height)) (1:1 coords for click)."
            return VisualObservation(
                summary: header + "\n" + snapshot.formattedSummary(maxElements: maxElements),
                imageDataURL: captured.jpegDataURL,
                dHash: captured.dHash,
                treeHash: snapshot.treeHash
            )
        } catch ScreenCaptureError.permissionDenied {
            return VisualObservation(
                summary: "[Нет разрешения Screen Recording — доступен только Accessibility]\n" + snapshot.formattedSummary(maxElements: maxElements),
                imageDataURL: nil,
                dHash: nil,
                treeHash: snapshot.treeHash
            )
        } catch {
            return VisualObservation(
                summary: snapshot.formattedSummary(maxElements: maxElements),
                imageDataURL: nil,
                dHash: nil,
                treeHash: snapshot.treeHash
            )
        }
    }

    // MARK: - Responses API Tool Schemas

    static let toolSchemas: [[String: Any]] = [
        // Layer 0: Fast Native macOS Control
        makeTool(
            name: "open_app",
            description: "Launch or bring to front a macOS app by name or bundle ID (e.g. Safari, Google Chrome, Telegram, Notes, Terminal). Automatically returns updated screen.",
            properties: ["name": ["type": "string"]],
            required: ["name"]
        ),
        makeTool(
            name: "open_url",
            description: "Open a URL in default or specified browser. Automatically returns updated screen.",
            properties: [
                "url": ["type": "string"],
                "app": ["type": "string"]
            ],
            required: ["url"]
        ),
        makeTool(
            name: "run_applescript",
            description: "Run AppleScript for direct fast control of macOS apps (Finder, Safari, Chrome, Calendar, Notes, Music, Mail, System Events).",
            properties: ["script": ["type": "string"]],
            required: ["script"]
        ),
        makeTool(
            name: "run_shell",
            description: "Run zsh command (files, git, pbcopy/pbpaste, open, shortcuts, system info).",
            properties: [
                "command": ["type": "string"],
                "cwd": ["type": "string"]
            ],
            required: ["command"]
        ),

        // Layer 1: Accessibility UI
        makeTool(
            name: "ax_click",
            description: "Click interactive element by its #id from the UI list or blue screenshot badge. Automatically returns updated screen.",
            properties: ["id": ["type": "integer"]],
            required: ["id"]
        ),
        makeTool(
            name: "ax_type",
            description: "Focus input element #id and type Unicode text (RU/EN). Automatically returns updated screen.",
            properties: [
                "id": ["type": "integer"],
                "text": ["type": "string"],
                "enter": ["type": "boolean"]
            ],
            required: ["id", "text"]
        ),

        // Layer 2: Direct Visual / Mouse / Keyboard
        makeTool(
            name: "click",
            description: "Click mouse at (x, y) in screenshot image coordinates (Top-Left). Automatically returns updated screen.",
            properties: [
                "x": ["type": "number"],
                "y": ["type": "number"],
                "button": ["type": "string", "enum": ["left", "right"]],
                "clicks": ["type": "integer"]
            ],
            required: ["x", "y"]
        ),
        makeTool(
            name: "drag",
            description: "Drag mouse from (from_x, from_y) to (to_x, to_y). Automatically returns updated screen.",
            properties: [
                "from_x": ["type": "number"],
                "from_y": ["type": "number"],
                "to_x": ["type": "number"],
                "to_y": ["type": "number"]
            ],
            required: ["from_x", "from_y", "to_x", "to_y"]
        ),
        makeTool(
            name: "type_text",
            description: "Type Unicode text (RU/EN/emoji) into currently focused field. Automatically returns updated screen.",
            properties: [
                "text": ["type": "string"],
                "enter": ["type": "boolean"]
            ],
            required: ["text"]
        ),
        makeTool(
            name: "hotkey",
            description: "Press layout-independent shortcut (cmd+l, cmd+t, cmd+w, cmd+c, cmd+v, cmd+a, cmd+f, enter, escape, tab, backspace, up, down, left, right). Automatically returns updated screen.",
            properties: ["keys": ["type": "string"]],
            required: ["keys"]
        ),
        makeTool(
            name: "scroll",
            description: "Scroll at (x, y). Negative dy scrolls down, positive scrolls up. Automatically returns updated screen.",
            properties: [
                "x": ["type": "number"],
                "y": ["type": "number"],
                "dy": ["type": "integer"],
                "dx": ["type": "integer"]
            ],
            required: ["x", "y", "dy"]
        ),
        makeTool(
            name: "screenshot",
            description: "Refresh screenshot & UI list without performing an action (use if waiting for a page/animation to finish).",
            properties: ["annotate": ["type": "boolean"]],
            required: []
        ),
        makeTool(
            name: "highlight",
            description: "Draw a temporary glowing callout box on screen to visually point out an element to the user.",
            properties: [
                "x": ["type": "number"],
                "y": ["type": "number"],
                "w": ["type": "number"],
                "h": ["type": "number"],
                "label": ["type": "string"]
            ],
            required: ["x", "y", "w", "h"]
        ),
        makeTool(
            name: "wait",
            description: "Wait 0.2-4.0 seconds for page load or animation, then automatically return updated screen.",
            properties: ["seconds": ["type": "number"]],
            required: ["seconds"]
        )
    ]

    private static func makeTool(
        name: String,
        description: String,
        properties: [String: Any],
        required: [String]
    ) -> [String: Any] {
        [
            "type": "function",
            "name": name,
            "description": description,
            "parameters": [
                "type": "object",
                "properties": properties,
                "required": required
            ]
        ]
    }

    // MARK: - HUD Step Presentation

    func describeCall(_ call: CodexFunctionCall) -> StepPresentation {
        let args = call.decodedArguments()
        switch call.name {
        case "open_app":
            let name = (args["name"] as? String) ?? ""
            return StepPresentation(kind: .openApp, title: "Открываю \(name)", detail: name)
        case "open_url":
            let url = (args["url"] as? String) ?? ""
            return StepPresentation(kind: .openApp, title: "Открываю \(compactURL(url))", detail: url)
        case "run_applescript":
            return StepPresentation(kind: .applescript, title: "AppleScript", detail: String(((args["script"] as? String) ?? "").prefix(64)))
        case "run_shell":
            let cmd = (args["command"] as? String) ?? ""
            return StepPresentation(kind: .shell, title: "Терминал", detail: String(cmd.prefix(64)))
        case "ax_click":
            let id = Self.intArg(args["id"] ?? args["element_id"])
            let label = accessibility.cachedElementInfo(id: id)?.title ?? ""
            return StepPresentation(kind: .click, title: label.isEmpty ? "Нажимаю #\(id)" : "Нажимаю «\(label)»", detail: "#\(id)")
        case "ax_type":
            let id = Self.intArg(args["id"] ?? args["element_id"])
            let text = (args["text"] as? String) ?? ""
            return StepPresentation(kind: .type, title: "Ввожу «\(String(text.prefix(24)))»", detail: "#\(id)")
        case "screenshot":
            return StepPresentation(kind: .screenshot, title: "Проверяю экран", detail: "")
        case "click":
            let x = Int(Self.numberArg(args["x"]))
            let y = Int(Self.numberArg(args["y"]))
            return StepPresentation(kind: .click, title: "Клик (\(x), \(y))", detail: (args["button"] as? String) ?? "left")
        case "drag":
            return StepPresentation(kind: .click, title: "Перетаскиваю", detail: "")
        case "scroll":
            let dy = Self.intArg(args["dy"] ?? args["delta_y"])
            return StepPresentation(kind: .scroll, title: dy < 0 ? "Прокручиваю вниз" : "Прокручиваю вверх", detail: "")
        case "type_text":
            let text = (args["text"] as? String) ?? ""
            return StepPresentation(kind: .type, title: "Печатаю «\(String(text.prefix(28)))»", detail: "")
        case "hotkey":
            let keys = (args["keys"] as? String) ?? ""
            return StepPresentation(kind: .hotkey, title: "Клавиши \(keys.uppercased())", detail: keys)
        case "highlight":
            let label = (args["label"] as? String) ?? "Показываю элемент"
            return StepPresentation(kind: .inspectUI, title: label, detail: "")
        case "wait":
            let sec = Double(Self.numberArg(args["seconds"]))
            return StepPresentation(kind: .wait, title: "Жду \(String(format: "%.1f", sec)) с", detail: "")
        default:
            return StepPresentation(kind: .thinking, title: call.name, detail: "")
        }
    }

    // MARK: - Closed-Loop Execution (Auto-Observation After Every GUI Action)

    func execute(_ call: CodexFunctionCall, useSetOfMark: Bool) async -> ToolExecutionResult {
        let args = call.decodedArguments()

        switch call.name {
        case "open_app":
            let name = (args["name"] as? String) ?? ""
            let res = await nativeActions.openApp(nameOrBundleId: name)
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "open_url":
            let url = (args["url"] as? String) ?? ""
            let app = args["app"] as? String
            let res = await nativeActions.openURL(url, appName: app)
            try? await Task.sleep(for: .milliseconds(650))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "run_applescript":
            let script = (args["script"] as? String) ?? ""
            let res = await nativeActions.runAppleScript(script)
            return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)

        case "run_shell":
            let command = (args["command"] as? String) ?? ""
            let cwd = args["cwd"] as? String
            let res = await nativeActions.runShell(command: command, cwd: cwd)
            return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)

        case "ax_click":
            let elementId = Self.intArg(args["id"] ?? args["element_id"])
            let res = accessibility.clickElement(id: elementId, injector: inputInjector)
            try? await Task.sleep(for: .milliseconds(220))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "ax_type":
            let elementId = Self.intArg(args["id"] ?? args["element_id"])
            let text = (args["text"] as? String) ?? ""
            let pressEnter = (args["enter"] as? Bool) ?? (args["press_enter"] as? Bool) ?? false
            let res = accessibility.setElementValue(id: elementId, text: text, pressEnter: pressEnter, injector: inputInjector)
            try? await Task.sleep(for: .milliseconds(pressEnter ? 380 : 180))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "screenshot":
            let annotate = (args["annotate"] as? Bool) ?? useSetOfMark
            let obs = await captureObservation(useSetOfMark: annotate, maxElements: 65)
            return ToolExecutionResult(
                outputText: obs.summary,
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: obs.imageDataURL != nil,
                isVisualAction: false
            )

        case "click":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let buttonStr = (args["button"] as? String) ?? "left"
            let clickCount = max(1, Self.intArg(args["clicks"] ?? args["click_count"], fallback: 1))
            let geometry = currentGeometry()
            let globalPt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
            let btn = MouseButtonKind(rawValue: buttonStr) ?? .left
            inputInjector.click(at: globalPt, button: btn, clickCount: clickCount)
            try? await Task.sleep(for: .milliseconds(220))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "Clicked (\(btn.rawValue) x\(clickCount)) at (\(Int(x)), \(Int(y))).\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "drag":
            let fx = Self.numberArg(args["from_x"])
            let fy = Self.numberArg(args["from_y"])
            let tx = Self.numberArg(args["to_x"])
            let ty = Self.numberArg(args["to_y"])
            let geometry = currentGeometry()
            let p1 = CoordinateMapper.imagePointToGlobalCGPoint(x: fx, y: fy, geometry: geometry)
            let p2 = CoordinateMapper.imagePointToGlobalCGPoint(x: tx, y: ty, geometry: geometry)
            inputInjector.drag(from: p1, to: p2)
            try? await Task.sleep(for: .milliseconds(220))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "Dragged (\(Int(fx)), \(Int(fy))) -> (\(Int(tx)), \(Int(ty))).\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "scroll":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let dx = Int32(Self.intArg(args["dx"] ?? args["delta_x"]))
            let dy = Int32(Self.intArg(args["dy"] ?? args["delta_y"], fallback: -350))
            let geometry = currentGeometry()
            let globalPt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
            inputInjector.scroll(at: globalPt, deltaX: dx, deltaY: dy)
            try? await Task.sleep(for: .milliseconds(200))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "Scrolled at (\(Int(x)), \(Int(y))) by (\(dx), \(dy)).\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "type_text":
            let text = (args["text"] as? String) ?? ""
            let pressEnter = (args["enter"] as? Bool) ?? (args["press_enter"] as? Bool) ?? false
            inputInjector.typeText(text)
            if pressEnter {
                try? await Task.sleep(for: .milliseconds(50))
                inputInjector.pressHotkey("enter")
            }
            try? await Task.sleep(for: .milliseconds(pressEnter ? 380 : 160))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "Typed \(text.count) chars\(pressEnter ? " + Enter" : "").\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "hotkey":
            let keys = (args["keys"] as? String) ?? ""
            let ok = inputInjector.pressHotkey(keys)
            try? await Task.sleep(for: .milliseconds(220))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: (ok ? "Pressed \(keys)." : "Unknown key in \(keys).") + "\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: ok,
                isVisualAction: true
            )

        case "highlight":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let w = max(20, Self.numberArg(args["w"]))
            let h = max(20, Self.numberArg(args["h"]))
            let label = (args["label"] as? String) ?? ""
            let geometry = currentGeometry()
            let origin = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
            let cgRect = CGRect(
                x: origin.x,
                y: origin.y,
                width: w * geometry.scaleXToLogical,
                height: h * geometry.scaleYToLogical
            )
            await MainActor.run {
                ActionOverlayController.shared.showHighlight(cgRect: cgRect, label: label)
            }
            return ToolExecutionResult(outputText: "Highlighted region (\(Int(x)), \(Int(y)), \(Int(w))x\(Int(h))).", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: true, isVisualAction: false)

        case "wait":
            let sec = min(4.0, max(0.2, Double(Self.numberArg(args["seconds"]))))
            try? await Task.sleep(for: .seconds(sec))
            let obs = await captureObservation(useSetOfMark: useSetOfMark)
            return ToolExecutionResult(
                outputText: "Waited \(String(format: "%.1f", sec))s.\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: false
            )

        default:
            return ToolExecutionResult(outputText: "Unknown tool: \(call.name)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: false, isVisualAction: false)
        }
    }

    private func storeCapturedGeometry(_ geometry: DisplayGeometry) {
        geometryLock.withLock {
            lastCapturedGeometry = geometry
        }
    }

    private func currentGeometry() -> DisplayGeometry {
        let cached = geometryLock.withLock { lastCapturedGeometry }
        return cached ?? CoordinateMapper.activeDisplayGeometry(maxImageDimension: 1280)
    }

    private func compactURL(_ raw: String) -> String {
        if let host = URL(string: raw.contains("://") ? raw : "https://\(raw)")?.host {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return String(raw.prefix(32))
    }

    private static func numberArg(_ raw: Any?) -> CGFloat {
        if let d = raw as? Double { return CGFloat(d) }
        if let i = raw as? Int { return CGFloat(i) }
        if let n = raw as? NSNumber { return CGFloat(n.doubleValue) }
        return 0
    }

    private static func intArg(_ raw: Any?, fallback: Int = 0) -> Int {
        if let i = raw as? Int { return i }
        if let d = raw as? Double { return Int(d) }
        if let n = raw as? NSNumber { return n.intValue }
        return fallback
    }
}
