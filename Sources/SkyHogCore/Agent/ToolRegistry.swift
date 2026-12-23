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

struct ObservationConfig: Sendable {
    var useSetOfMark: Bool = true
    var speedMode: ExecutionSpeedMode = .fastest
    var privacyExcludedApps: [String] = []
    var preferredDisplayID: CGDirectDisplayID? = nil
}

/// Closed-loop Skydive-class macOS toolset:
/// - Layer 0: Native OS fast-path (`open_app`, `open_url`, `run_applescript`, `run_shell`, `run_shortcut`, `clipboard`, `manage_window`, MCP tools)
/// - Layer 1: Accessibility `#id` + automatic Apple Vision ANE OCR fallback for sparse/canvas/game UIs
/// - Layer 2: Live `SCStream` + `dHash` Frame-Settling + `act_batch` micro-chains + 2× `zoom_region` + Skydive `annotate` Draw Canvas
final class ToolRegistry: @unchecked Sendable {
    let nativeActions: NativeActions
    let accessibility: AccessibilityEngine
    let screenCapture: ScreenCaptureEngine
    let inputInjector: InputInjector
    let mcpManager: MCPClientManager

    private let stateLock = NSLock()
    private var lastCapturedGeometry: DisplayGeometry?
    private var lastCapturedDHash: UInt64?
    private var lastClickImagePoint: CGPoint?
    private var activeDisplayID: CGDirectDisplayID?
    private var ocrElementCache: [Int: UIElementInfo] = [:]

    func resetTaskState() {
        stateLock.withLock {
            lastClickImagePoint = nil
        }
    }

    init(
        nativeActions: NativeActions = NativeActions(),
        accessibility: AccessibilityEngine = AccessibilityEngine(),
        screenCapture: ScreenCaptureEngine = ScreenCaptureEngine(),
        inputInjector: InputInjector = InputInjector(),
        mcpManager: MCPClientManager = MCPClientManager()
    ) {
        self.nativeActions = nativeActions
        self.accessibility = accessibility
        self.screenCapture = screenCapture
        self.inputInjector = inputInjector
        self.mcpManager = mcpManager
    }

    // MARK: - Live Stream & Observation Helpers

    func startLiveCaptureSession(config: ObservationConfig) async {
        let displayID = stateLock.withLock { activeDisplayID } ?? config.preferredDisplayID
        await screenCapture.startLiveSession(
            maxImageDimension: config.speedMode.maxCaptureDimension,
            excludedAppNames: config.privacyExcludedApps,
            preferredDisplayID: displayID
        )
    }

    func stopLiveCaptureSession() async {
        await screenCapture.stopLiveSession()
    }

    func captureObservation(
        useSetOfMark: Bool,
        maxElements: Int = 55,
        config: ObservationConfig? = nil
    ) async -> VisualObservation {
        let cfg = config ?? ObservationConfig(useSetOfMark: useSetOfMark)
        let preferredDisplay = stateLock.withLock { activeDisplayID } ?? cfg.preferredDisplayID

        let snapshot = accessibility.inspectFrontmostApplication(
            maxElements: maxElements,
            maxDepth: 10,
            maxVisitedNodes: 380,
            timeBudgetSeconds: 0.18,
            privacyExcludedApps: cfg.privacyExcludedApps
        )

        do {
            let lastClickPt = stateLock.withLock { lastClickImagePoint }
            let captured = try await screenCapture.captureActiveDisplay(
                annotateWith: cfg.useSetOfMark ? snapshot.elements : [],
                jpegQuality: cfg.speedMode.jpegQuality,
                maxImageDimension: cfg.speedMode.maxCaptureDimension,
                excludedAppNames: cfg.privacyExcludedApps,
                preferredDisplayID: preferredDisplay,
                lastClickImagePoint: lastClickPt
            )
            stateLock.withLock {
                lastCapturedGeometry = captured.geometry
                lastCapturedDHash = captured.dHash
                ocrElementCache.removeAll(keepingCapacity: true)
                for ocr in captured.ocrElements {
                    ocrElementCache[ocr.id] = ocr
                }
            }

            var header = "Screen \(Int(captured.geometry.imageSize.width))x\(Int(captured.geometry.imageSize.height)) (1:1 coords for click, ruler ticks every 200px)."
            let displays = CoordinateMapper.onlineDisplayIDs()
            if displays.count > 1 {
                let idx = (displays.firstIndex(of: captured.geometry.displayID) ?? 0) + 1
                header += " Display \(idx)/\(displays.count)."
            }
            var summary = header + "\n" + snapshot.formattedSummary(maxElements: maxElements, geometry: captured.geometry)
            if !captured.ocrElements.isEmpty {
                let ocrLines = captured.ocrElements.map { $0.compactDescription(in: captured.geometry) }.joined(separator: "\n")
                summary += "\nOCR-элементы на странице (Apple Vision ANE — кликабельны по ax_click(#id)):\n\(ocrLines)"
            }
            return VisualObservation(
                summary: summary,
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

    func resolveSafetyTarget(for call: CodexFunctionCall) -> UIElementInfo? {
        let args = call.decodedArguments()
        if call.name == "ax_click" {
            let id = Self.intArg(args["id"] ?? args["element_id"])
            return cachedAXOrOCRElement(id: id)
        }
        if call.name == "click" {
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let pt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: currentGeometry())
            return accessibility.elementInfoAtPoint(pt)
        }
        return nil
    }

    /// Evaluates `SafetyGate` across either a single call or every sub-step of `act_batch`.
    func evaluateSafety(for call: CodexFunctionCall, mode: SafetyMode) -> ConfirmationRequest? {
        if call.name == "act_batch" {
            let args = call.decodedArguments()
            guard let stepsArr = args["steps"] as? [[String: Any]] else { return nil }
            for stepDict in stepsArr {
                guard let actionName = (stepDict["action"] as? String) ?? (stepDict["tool"] as? String) else { continue }
                let jsonData = (try? JSONSerialization.data(withJSONObject: stepDict)) ?? Data("{}".utf8)
                let subCall = CodexFunctionCall(
                    callId: call.callId,
                    name: actionName,
                    argumentsJSON: String(data: jsonData, encoding: .utf8) ?? "{}"
                )
                let target = resolveSafetyTarget(for: subCall)
                if let req = SafetyGate.evaluate(call: subCall, mode: mode, targetElement: target) {
                    return req
                }
            }
            return nil
        }

        let target = resolveSafetyTarget(for: call)
        return SafetyGate.evaluate(call: call, mode: mode, targetElement: target)
    }

    // MARK: - Tool Schemas (Skydive Visual-First Action Mode vs Guide Mode + Dynamic Shell + MCP)

    static let toolSchemas: [[String: Any]] = buildToolSchemas(mode: .action, allowBatching: true, includeShellTools: false, mcpTools: [])

    static func buildToolSchemas(
        mode: AgentOperationMode,
        allowBatching: Bool,
        includeShellTools: Bool = false,
        mcpTools: [[String: Any]]
    ) -> [[String: Any]] {
        let readAndVisualTools: [[String: Any]] = [
            makeTool(
                name: "screenshot",
                description: "Refresh screenshot & UI list without performing an action.",
                properties: ["annotate": ["type": "boolean"]],
                required: []
            ),
            makeTool(
                name: "zoom_region",
                description: "Capture a 2x high-resolution Retina crop of a small screen region with a full-screen coordinate grid. Use before clicking tiny icons, dense tables, or unclear labels.",
                properties: [
                    "x": ["type": "number"],
                    "y": ["type": "number"],
                    "w": ["type": "number"],
                    "h": ["type": "number"]
                ],
                required: ["x", "y", "w", "h"]
            ),
            makeTool(
                name: "annotate",
                description: "Draw Skydive-style visual overlays on top of macOS screen (circles, curved arrows, highlight boxes, numbered pins, floating callout text bubbles) to visually point out or guide the user.",
                properties: [
                    "items": [
                        "type": "array",
                        "description": "List of visual annotations to render simultaneously.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "kind": ["type": "string", "enum": ["circle", "arrow", "box", "pin", "callout"]],
                                "x": ["type": "number"],
                                "y": ["type": "number"],
                                "w": ["type": "number"],
                                "h": ["type": "number"],
                                "from_x": ["type": "number"],
                                "from_y": ["type": "number"],
                                "label": ["type": "string"],
                                "step": ["type": "integer"],
                                "color": ["type": "string", "enum": ["blue", "green", "orange", "red", "purple", "yellow"]]
                            ],
                            "required": ["kind", "x", "y"]
                        ]
                    ],
                    "duration": ["type": "number", "description": "Seconds to keep drawings visible (default 10; 0 = keep until cleared)."]
                ],
                required: ["items"]
            ),
            makeTool(
                name: "clear_annotations",
                description: "Clear all drawn screen annotations immediately.",
                properties: [:],
                required: []
            ),
            makeTool(
                name: "highlight",
                description: "Draw a single glowing callout box on screen to visually point out an element.",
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
                name: "clipboard",
                description: "Read clipboard (`read`), write to clipboard (`write`), or read currently highlighted text in frontmost app (`selected_text`).",
                properties: [
                    "action": ["type": "string", "enum": mode == .guide ? ["read", "selected_text"] : ["read", "write", "selected_text"]],
                    "text": ["type": "string"]
                ],
                required: ["action"]
            ),
            makeTool(
                name: "switch_display",
                description: "Switch visual capture to another connected display (1-based index) or list displays.",
                properties: [
                    "display_index": ["type": "integer", "description": "1-based display index (omit to list all displays)."]
                ],
                required: []
            ),
            makeTool(
                name: "wait",
                description: "Wait 0.2-4.0 seconds for page load or animation, then return updated screen.",
                properties: ["seconds": ["type": "number"]],
                required: ["seconds"]
            )
        ]

        if mode == .guide {
            return readAndVisualTools
        }

        var actionTools: [[String: Any]] = [
            // Instant Native Desktop Navigation (Visual-First, Zero Terminal Clutter)
            makeTool(
                name: "open_app",
                description: "Launch or bring to front a macOS app by name or bundle ID. Automatically returns updated screen.",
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
                name: "manage_window",
                description: "Arrange or control the frontmost app window instantly without dragging (maximize, tile_left, tile_right, center, minimize, close).",
                properties: [
                    "action": ["type": "string", "enum": ["maximize", "tile_left", "tile_right", "center", "minimize", "close"]]
                ],
                required: ["action"]
            ),
            makeTool(
                name: "run_shortcut",
                description: "Run an Apple Shortcut by exact name with optional text input.",
                properties: [
                    "name": ["type": "string"],
                    "input": ["type": "string"]
                ],
                required: ["name"]
            ),

            // Layer 1: Accessibility / Vision OCR UI
            makeTool(
                name: "ax_click",
                description: "Click interactive AX or OCR element by its #id from the UI list or blue screenshot badge. Automatically returns updated screen.",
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

            // Layer 2: Direct Visual / Mouse / Drawing / Keyboard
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
                name: "hover",
                description: "Smoothly hover mouse over (x, y) without clicking to reveal dropdown menus or tooltips. Automatically returns updated screen.",
                properties: [
                    "x": ["type": "number"],
                    "y": ["type": "number"]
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
                name: "mouse_path",
                description: "Draw smooth multi-point mouse strokes directly on any visible canvas/drawing app (Kleki, Excalidraw, Figma, Freeform, Preview, Paint) in ONE turn! Pass up to 24 strokes; each stroke is an array of [x, y] image-coordinate points (at least 2 points for a line/curve, or 1 point for a dot). Automatically returns updated screen.",
                properties: [
                    "strokes": [
                        "type": "array",
                        "description": "Array of continuous brush strokes. Each stroke is an array of [x, y] points in 1:1 screenshot coordinates.",
                        "items": [
                            "type": "array",
                            "items": [
                                "type": "array",
                                "items": ["type": "number"]
                            ]
                        ]
                    ]
                ],
                required: ["strokes"]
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
            )
        ]

        if includeShellTools {
            actionTools.append(contentsOf: [
                makeTool(
                    name: "run_applescript",
                    description: "Run AppleScript for direct scripting of macOS apps when requested.",
                    properties: ["script": ["type": "string"]],
                    required: ["script"]
                ),
                makeTool(
                    name: "run_shell",
                    description: "Run zsh command ONLY for explicit CLI/git/files/dev/system tasks. NEVER use run_shell for screencapture, cliclick, or GUI clicking/drawing — use click/drag/mouse_path instead!",
                    properties: [
                        "command": ["type": "string"],
                        "cwd": ["type": "string"]
                    ],
                    required: ["command"]
                )
            ])
        }

        if allowBatching {
            actionTools.append(
                makeTool(
                    name: "act_batch",
                    description: "Atomic micro-combo (MAX 3 steps) ONLY for predictable focus+type+enter sequences (e.g. click input -> type_text(enter), or hotkey cmd+l -> type_text(enter)). NEVER batch multiple coordinate clicks or sliders without inspecting the screen in between!",
                    properties: [
                        "steps": [
                            "type": "array",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "action": ["type": "string", "enum": ["click", "ax_click", "hover", "type_text", "ax_type", "hotkey", "scroll", "wait"]],
                                    "id": ["type": "integer"],
                                    "x": ["type": "number"],
                                    "y": ["type": "number"],
                                    "button": ["type": "string"],
                                    "clicks": ["type": "integer"],
                                    "text": ["type": "string"],
                                    "enter": ["type": "boolean"],
                                    "keys": ["type": "string"],
                                    "dy": ["type": "integer"],
                                    "dx": ["type": "integer"],
                                    "seconds": ["type": "number"]
                                ],
                                "required": ["action"]
                            ]
                        ]
                    ],
                    required: ["steps"]
                )
            )
        }

        actionTools.append(contentsOf: readAndVisualTools)
        actionTools.append(contentsOf: mcpTools)
        return actionTools
    }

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
        case "manage_window":
            let act = (args["action"] as? String) ?? ""
            return StepPresentation(kind: .window, title: "Окно: \(act)", detail: act)
        case "run_shortcut":
            let name = (args["name"] as? String) ?? ""
            return StepPresentation(kind: .shortcut, title: "Команда «\(name)»", detail: name)
        case "run_applescript":
            return StepPresentation(kind: .applescript, title: "AppleScript", detail: String(((args["script"] as? String) ?? "").prefix(64)))
        case "run_shell":
            let cmd = (args["command"] as? String) ?? ""
            return StepPresentation(kind: .shell, title: "Терминал", detail: String(cmd.prefix(64)))
        case "clipboard":
            let act = (args["action"] as? String) ?? "read"
            let label = act == "write" ? "Копирую в буфер" : (act == "selected_text" ? "Читаю выделение" : "Читаю буфер")
            return StepPresentation(kind: .clipboard, title: label, detail: act)
        case "ax_click":
            let id = Self.intArg(args["id"] ?? args["element_id"])
            let label = cachedAXOrOCRElement(id: id)?.title ?? ""
            return StepPresentation(kind: .click, title: label.isEmpty ? "Нажимаю #\(id)" : "Нажимаю «\(label)»", detail: "#\(id)")
        case "ax_type":
            let id = Self.intArg(args["id"] ?? args["element_id"])
            let text = (args["text"] as? String) ?? ""
            return StepPresentation(kind: .type, title: "Ввожу «\(String(text.prefix(24)))»", detail: "#\(id)")
        case "act_batch":
            let count = (args["steps"] as? [[String: Any]])?.count ?? 0
            return StepPresentation(kind: .batch, title: "Быстрая серия (\(count) действ.)", detail: "act_batch")
        case "screenshot":
            return StepPresentation(kind: .screenshot, title: "Проверяю экран", detail: "")
        case "zoom_region":
            return StepPresentation(kind: .zoom, title: "Приближаю область 2×", detail: "")
        case "switch_display":
            let idx = Self.intArg(args["display_index"])
            return StepPresentation(kind: .screenshot, title: idx > 0 ? "Экран #\(idx)" : "Список экранов", detail: "")
        case "click":
            let x = Int(Self.numberArg(args["x"]))
            let y = Int(Self.numberArg(args["y"]))
            return StepPresentation(kind: .click, title: "Клик (\(x), \(y))", detail: (args["button"] as? String) ?? "left")
        case "hover":
            let x = Int(Self.numberArg(args["x"]))
            let y = Int(Self.numberArg(args["y"]))
            return StepPresentation(kind: .click, title: "Навожу (\(x), \(y))", detail: "hover")
        case "drag":
            return StepPresentation(kind: .click, title: "Перетаскиваю", detail: "")
        case "mouse_path":
            let count = (args["strokes"] as? [Any])?.count ?? 0
            return StepPresentation(kind: .draw, title: count > 0 ? "Рисую мышью (\(count) штр.)" : "Рисую мышью", detail: "mouse_path")
        case "scroll":
            let dy = Self.intArg(args["dy"] ?? args["delta_y"])
            return StepPresentation(kind: .scroll, title: dy < 0 ? "Прокручиваю вниз" : "Прокручиваю вверх", detail: "")
        case "type_text":
            let text = (args["text"] as? String) ?? ""
            return StepPresentation(kind: .type, title: "Печатаю «\(String(text.prefix(28)))»", detail: "")
        case "hotkey":
            let keys = (args["keys"] as? String) ?? ""
            return StepPresentation(kind: .hotkey, title: "Клавиши \(keys.uppercased())", detail: keys)
        case "annotate":
            let count = (args["items"] as? [[String: Any]])?.count ?? 1
            return StepPresentation(kind: .annotate, title: "Рисую подсказку (\(count))", detail: "")
        case "clear_annotations":
            return StepPresentation(kind: .annotate, title: "Стираю подсказки", detail: "")
        case "highlight":
            let label = (args["label"] as? String) ?? "Показываю элемент"
            return StepPresentation(kind: .annotate, title: label, detail: "")
        case "wait":
            let sec = Double(Self.numberArg(args["seconds"]))
            return StepPresentation(kind: .wait, title: "Жду \(String(format: "%.1f", sec)) с", detail: "")
        default:
            if call.name.hasPrefix("mcp__") {
                let shortName = call.name.components(separatedBy: "__").last ?? call.name
                return StepPresentation(kind: .mcp, title: "MCP: \(shortName)", detail: call.name)
            }
            return StepPresentation(kind: .thinking, title: call.name, detail: "")
        }
    }

    // MARK: - Closed-Loop Execution (Live Frame-Settling + OCR Click + Batching + MCP)

    func execute(
        _ call: CodexFunctionCall,
        useSetOfMark: Bool,
        config: ObservationConfig? = nil
    ) async -> ToolExecutionResult {
        let cfg = config ?? ObservationConfig(useSetOfMark: useSetOfMark)
        let args = call.decodedArguments()
        let baselineHash = stateLock.withLock { lastCapturedDHash }

        switch call.name {
        case "open_app":
            let name = (args["name"] as? String) ?? ""
            stateLock.withLock { lastClickImagePoint = nil }
            let res = await nativeActions.openApp(nameOrBundleId: name)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 70, settleMs: 75, maxWaitMs: 360)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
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
            stateLock.withLock { lastClickImagePoint = nil }
            let res = await nativeActions.openURL(url, appName: app)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 220, settleMs: 110, maxWaitMs: 650)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "manage_window":
            let act = (args["action"] as? String) ?? ""
            let res = accessibility.manageFrontmostWindow(action: act)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 65, settleMs: 65, maxWaitMs: 260)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "run_shortcut":
            let name = (args["name"] as? String) ?? ""
            let input = args["input"] as? String
            let res = await nativeActions.runShortcut(name: name, input: input)
            return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)

        case "run_applescript":
            let script = (args["script"] as? String) ?? ""
            let res = await nativeActions.runAppleScript(script)
            return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)

        case "run_shell":
            let command = (args["command"] as? String) ?? ""
            let lowerCmd = command.lowercased()
            if lowerCmd.contains("cliclick") || lowerCmd.contains("screencapture") || lowerCmd.contains("cgevent") {
                return ToolExecutionResult(
                    outputText: "Blocked: do NOT use run_shell for screenshots or mouse/keyboard simulation. Use native visual tools (`screenshot`, `click`, `drag`, `mouse_path`, `act_batch`, `hotkey`, `type_text`) directly!",
                    imageDataURL: nil,
                    dHash: nil,
                    treeHash: nil,
                    succeeded: false,
                    isVisualAction: false
                )
            }
            let cwd = args["cwd"] as? String
            let res = await nativeActions.runShell(command: command, cwd: cwd)
            return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)

        case "clipboard":
            let action = ((args["action"] as? String) ?? "read").lowercased()
            switch action {
            case "write":
                let text = (args["text"] as? String) ?? ""
                let res = nativeActions.writeClipboard(text)
                return ToolExecutionResult(outputText: res.message, imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: res.success, isVisualAction: false)
            case "selected_text":
                if let sel = accessibility.readSelectedText(privacyExcludedApps: cfg.privacyExcludedApps) {
                    return ToolExecutionResult(outputText: "Выделенный текст:\n\(sel)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: true, isVisualAction: false)
                }
                return ToolExecutionResult(outputText: "Выделенный текст не найден (или приложение защищено Privacy Shield).", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: false, isVisualAction: false)
            default:
                let content = nativeActions.readClipboard()
                return ToolExecutionResult(outputText: content.isEmpty ? "Буфер обмена пуст." : "Буфер обмена:\n\(content)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: true, isVisualAction: false)
            }

        case "ax_click":
            let elementId = Self.intArg(args["id"] ?? args["element_id"])
            if let el = cachedAXOrOCRElement(id: elementId) {
                let pt = CoordinateMapper.globalCGPointToImagePoint(el.centerPoint, geometry: currentGeometry())
                stateLock.withLock { lastClickImagePoint = pt }
            }
            let res = performAXOrOCRClick(id: elementId)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 55, settleMs: 65, maxWaitMs: 280)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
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
            let res = performAXOrOCRType(id: elementId, text: text, pressEnter: pressEnter)
            await screenCapture.waitForSettledDisplay(
                afterBaselineDHash: baselineHash,
                minWaitMs: pressEnter ? 140 : 55,
                settleMs: pressEnter ? 85 : 55,
                maxWaitMs: pressEnter ? 420 : 220
            )
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "\(res.message)\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: res.success,
                isVisualAction: true
            )

        case "act_batch":
            return await executeBatch(args: args, baselineHash: baselineHash, config: cfg)

        case "screenshot":
            let annotate = (args["annotate"] as? Bool) ?? cfg.useSetOfMark
            var nextCfg = cfg
            nextCfg.useSetOfMark = annotate
            let obs = await captureObservation(useSetOfMark: annotate, maxElements: 65, config: nextCfg)
            return ToolExecutionResult(
                outputText: obs.summary,
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: obs.imageDataURL != nil,
                isVisualAction: false
            )

        case "zoom_region":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let w = max(60, Self.numberArg(args["w"]))
            let h = max(60, Self.numberArg(args["h"]))
            let geom = currentGeometry()
            do {
                let zoomed = try await screenCapture.captureZoomRegion(
                    imageRect: CGRect(x: x, y: y, width: w, height: h),
                    geometry: geom,
                    excludedAppNames: cfg.privacyExcludedApps
                )
                let r = zoomed.coveredImageRect
                return ToolExecutionResult(
                    outputText: "2× high-res zoom of full-screen region (x:\(Int(r.minX))..\(Int(r.maxX)), y:\(Int(r.minY))..\(Int(r.maxY))). Grid labels show exact full-screen coordinates for click(x, y).",
                    imageDataURL: zoomed.jpegDataURL,
                    dHash: nil,
                    treeHash: nil,
                    succeeded: true,
                    isVisualAction: false
                )
            } catch {
                return ToolExecutionResult(outputText: "Не удалось приблизить область: \(error.localizedDescription)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: false, isVisualAction: false)
            }

        case "switch_display":
            let displays = CoordinateMapper.onlineDisplayIDs()
            let idx = Self.intArg(args["display_index"])
            if idx >= 1 && idx <= displays.count {
                let chosenID = displays[idx - 1]
                stateLock.withLock { activeDisplayID = chosenID }
                var nextCfg = cfg
                nextCfg.preferredDisplayID = chosenID
                await startLiveCaptureSession(config: nextCfg)
                let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: nextCfg)
                return ToolExecutionResult(
                    outputText: "Переключено на дисплей \(idx)/\(displays.count).\n\n\(obs.summary)",
                    imageDataURL: obs.imageDataURL,
                    dHash: obs.dHash,
                    treeHash: obs.treeHash,
                    succeeded: true,
                    isVisualAction: false
                )
            } else {
                let list = displays.enumerated().map { i, id -> String in
                    let b = CGDisplayBounds(id)
                    return "#\(i + 1): \(Int(b.width))x\(Int(b.height)) at (\(Int(b.origin.x)), \(Int(b.origin.y)))"
                }.joined(separator: "\n")
                return ToolExecutionResult(outputText: "Подключённые дисплеи:\n\(list)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: true, isVisualAction: false)
            }

        case "click":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let buttonStr = (args["button"] as? String) ?? "left"
            let clickCount = max(1, Self.intArg(args["clicks"] ?? args["click_count"], fallback: 1))
            let geometry = currentGeometry()
            let globalPt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
            let btn = MouseButtonKind(rawValue: buttonStr) ?? .left
            stateLock.withLock { lastClickImagePoint = CGPoint(x: x, y: y) }
            inputInjector.click(at: globalPt, button: btn, clickCount: clickCount)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 55, settleMs: 65, maxWaitMs: 280)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "Clicked (\(btn.rawValue) x\(clickCount)) at (\(Int(x)), \(Int(y))).\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "hover":
            let x = Self.numberArg(args["x"])
            let y = Self.numberArg(args["y"])
            let geometry = currentGeometry()
            let globalPt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
            stateLock.withLock { lastClickImagePoint = CGPoint(x: x, y: y) }
            inputInjector.hover(at: globalPt)
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 80, settleMs: 70, maxWaitMs: 260)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "Hovered at (\(Int(x)), \(Int(y))).\n\n\(obs.summary)",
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
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 65, settleMs: 65, maxWaitMs: 280)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "Dragged (\(Int(fx)), \(Int(fy))) -> (\(Int(tx)), \(Int(ty))).\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: true
            )

        case "mouse_path":
            let geometry = currentGeometry()
            let parsedStrokes = Self.parseMousePathStrokes(args["strokes"], geometry: geometry)
            guard !parsedStrokes.isEmpty else {
                return ToolExecutionResult(
                    outputText: "mouse_path: передай непустой массив strokes (каждый штрих — массив точек [[x, y], ...]).",
                    imageDataURL: nil,
                    dHash: nil,
                    treeHash: nil,
                    succeeded: false,
                    isVisualAction: false
                )
            }
            let drawnCount = inputInjector.drawStrokes(Array(parsedStrokes.prefix(24))) {
                Task.isCancelled
            }
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 85, settleMs: 75, maxWaitMs: 320)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "Drew \(drawnCount) mouse stroke(s) smoothly on screen.\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: drawnCount > 0,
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
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 55, settleMs: 60, maxWaitMs: 220)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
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
                try? await Task.sleep(for: .milliseconds(45))
                inputInjector.pressHotkey("enter")
            }
            await screenCapture.waitForSettledDisplay(
                afterBaselineDHash: baselineHash,
                minWaitMs: pressEnter ? 130 : 50,
                settleMs: pressEnter ? 80 : 55,
                maxWaitMs: pressEnter ? 400 : 200
            )
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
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
            await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 55, settleMs: 65, maxWaitMs: 260)
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: (ok ? "Pressed \(keys)." : "Unknown key in \(keys).") + "\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: ok,
                isVisualAction: true
            )

        case "annotate":
            let rawItems = (args["items"] as? [[String: Any]]) ?? []
            let duration = Double(Self.numberArg(args["duration"]))
            let effectiveDuration = (args["duration"] == nil) ? 10.0 : max(0, min(60, duration))
            let geometry = currentGeometry()
            let parsed: [ScreenAnnotationItem] = rawItems.compactMap { entry in
                let kindStr = ((entry["kind"] as? String) ?? "circle").lowercased()
                let kind = ScreenAnnotationKind(rawValue: kindStr) ?? .circle
                let x = Self.numberArg(entry["x"])
                let y = Self.numberArg(entry["y"])
                let w = max(24, Self.numberArg(entry["w"]))
                let h = max(24, Self.numberArg(entry["h"]))
                let origin = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
                let rect = CGRect(
                    x: origin.x,
                    y: origin.y,
                    width: w * geometry.scaleXToLogical,
                    height: h * geometry.scaleYToLogical
                )
                var fromPt: CGPoint?
                if entry["from_x"] != nil && entry["from_y"] != nil {
                    fromPt = CoordinateMapper.imagePointToGlobalCGPoint(
                        x: Self.numberArg(entry["from_x"]),
                        y: Self.numberArg(entry["from_y"]),
                        geometry: geometry
                    )
                }
                let label = (entry["label"] as? String) ?? ""
                let stepNum: Int? = entry["step"] != nil ? Self.intArg(entry["step"]) : nil
                let color = entry["color"] as? String
                return ScreenAnnotationItem(
                    kind: kind,
                    cgRect: rect,
                    fromCGPoint: fromPt,
                    label: label,
                    stepNumber: stepNum,
                    colorHex: color
                )
            }
            await MainActor.run {
                ActionOverlayController.shared.showAnnotations(parsed, duration: effectiveDuration)
            }
            return ToolExecutionResult(
                outputText: "Rendered \(parsed.count) visual annotation(s) on screen.",
                imageDataURL: nil,
                dHash: nil,
                treeHash: nil,
                succeeded: !parsed.isEmpty,
                isVisualAction: false
            )

        case "clear_annotations":
            await MainActor.run {
                ActionOverlayController.shared.clearAnnotations()
            }
            return ToolExecutionResult(outputText: "Cleared all screen annotations.", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: true, isVisualAction: false)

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
            let obs = await captureObservation(useSetOfMark: cfg.useSetOfMark, config: cfg)
            return ToolExecutionResult(
                outputText: "Waited \(String(format: "%.1f", sec))s.\n\n\(obs.summary)",
                imageDataURL: obs.imageDataURL,
                dHash: obs.dHash,
                treeHash: obs.treeHash,
                succeeded: true,
                isVisualAction: false
            )

        default:
            if call.name.hasPrefix("mcp__") {
                let res = await mcpManager.callTool(qualifiedName: call.name, arguments: args)
                return ToolExecutionResult(
                    outputText: res.message,
                    imageDataURL: nil,
                    dHash: nil,
                    treeHash: nil,
                    succeeded: res.success,
                    isVisualAction: false
                )
            }
            return ToolExecutionResult(outputText: "Unknown tool: \(call.name)", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: false, isVisualAction: false)
        }
    }

    // MARK: - Micro-Batch Execution (`act_batch` — Skydive Fastest Speed Secret)

    private func executeBatch(
        args: [String: Any],
        baselineHash: UInt64?,
        config: ObservationConfig
    ) async -> ToolExecutionResult {
        guard let rawSteps = args["steps"] as? [[String: Any]], !rawSteps.isEmpty else {
            return ToolExecutionResult(outputText: "act_batch: пустой список шагов.", imageDataURL: nil, dHash: nil, treeHash: nil, succeeded: false, isVisualAction: false)
        }

        let limitedSteps = Array(rawSteps.prefix(3))
        let geometry = currentGeometry()
        var notes: [String] = []
        var allOK = true

        for (index, step) in limitedSteps.enumerated() {
            if Task.isCancelled { break }
            let action = ((step["action"] as? String) ?? "").lowercased()
            switch action {
            case "click":
                let x = Self.numberArg(step["x"])
                let y = Self.numberArg(step["y"])
                let btn = MouseButtonKind(rawValue: (step["button"] as? String) ?? "left") ?? .left
                let clicks = max(1, Self.intArg(step["clicks"], fallback: 1))
                let pt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
                stateLock.withLock { lastClickImagePoint = CGPoint(x: x, y: y) }
                inputInjector.click(at: pt, button: btn, clickCount: clicks)
                notes.append("#\(index + 1) click(\(Int(x)),\(Int(y)))")
                try? await Task.sleep(for: .milliseconds(55))

            case "ax_click":
                let id = Self.intArg(step["id"] ?? step["element_id"])
                let res = performAXOrOCRClick(id: id)
                notes.append("#\(index + 1) ax_click(#\(id)): \(res.success ? "ok" : res.message)")
                if !res.success { allOK = false; break }
                try? await Task.sleep(for: .milliseconds(55))

            case "hover":
                let x = Self.numberArg(step["x"])
                let y = Self.numberArg(step["y"])
                let pt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
                inputInjector.hover(at: pt)
                notes.append("#\(index + 1) hover(\(Int(x)),\(Int(y)))")
                try? await Task.sleep(for: .milliseconds(50))

            case "type_text":
                let text = (step["text"] as? String) ?? ""
                let enter = (step["enter"] as? Bool) ?? false
                inputInjector.typeText(text)
                if enter {
                    try? await Task.sleep(for: .milliseconds(45))
                    inputInjector.pressHotkey("enter")
                }
                notes.append("#\(index + 1) type(\(text.count)ch\(enter ? "+Enter" : ""))")
                try? await Task.sleep(for: .milliseconds(enter ? 90 : 45))

            case "ax_type":
                let id = Self.intArg(step["id"] ?? step["element_id"])
                let text = (step["text"] as? String) ?? ""
                let enter = (step["enter"] as? Bool) ?? false
                let res = performAXOrOCRType(id: id, text: text, pressEnter: enter)
                notes.append("#\(index + 1) ax_type(#\(id)): \(res.success ? "ok" : res.message)")
                if !res.success { allOK = false; break }
                try? await Task.sleep(for: .milliseconds(enter ? 90 : 45))

            case "hotkey":
                let keys = (step["keys"] as? String) ?? ""
                let ok = inputInjector.pressHotkey(keys)
                notes.append("#\(index + 1) hotkey(\(keys)):\(ok ? "ok" : "fail")")
                if !ok { allOK = false; break }
                try? await Task.sleep(for: .milliseconds(60))

            case "scroll":
                let x = Self.numberArg(step["x"])
                let y = Self.numberArg(step["y"])
                let dx = Int32(Self.intArg(step["dx"]))
                let dy = Int32(Self.intArg(step["dy"], fallback: -350))
                let pt = CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry)
                inputInjector.scroll(at: pt, deltaX: dx, deltaY: dy)
                notes.append("#\(index + 1) scroll(\(dy))")
                try? await Task.sleep(for: .milliseconds(55))

            case "wait":
                let sec = min(2.0, max(0.1, Double(Self.numberArg(step["seconds"]))))
                try? await Task.sleep(for: .seconds(sec))
                notes.append("#\(index + 1) wait(\(String(format: "%.1f", sec))s)")

            default:
                notes.append("#\(index + 1) unsupported(\(action))")
                allOK = false
                break
            }
        }

        await screenCapture.waitForSettledDisplay(afterBaselineDHash: baselineHash, minWaitMs: 70, settleMs: 75, maxWaitMs: 360)
        let obs = await captureObservation(useSetOfMark: config.useSetOfMark, config: config)
        return ToolExecutionResult(
            outputText: "Batch executed (\(notes.joined(separator: " -> "))).\n\n\(obs.summary)",
            imageDataURL: obs.imageDataURL,
            dHash: obs.dHash,
            treeHash: obs.treeHash,
            succeeded: allOK,
            isVisualAction: true
        )
    }

    // MARK: - AX + Vision OCR Element Helpers

    private func cachedAXOrOCRElement(id: Int) -> UIElementInfo? {
        if let ax = accessibility.cachedElementInfo(id: id) {
            return ax
        }
        return stateLock.withLock { ocrElementCache[id] }
    }

    private func performAXOrOCRClick(id: Int) -> (success: Bool, message: String) {
        if accessibility.cachedElementInfo(id: id) != nil {
            return accessibility.clickElement(id: id, injector: inputInjector)
        }
        if let ocr = stateLock.withLock({ ocrElementCache[id] }) {
            inputInjector.click(at: ocr.centerPoint, button: .left, clickCount: 1)
            return (true, "Клик по OCR-элементу #\(id) (\"\(ocr.title)\") в (\(Int(ocr.centerPoint.x)), \(Int(ocr.centerPoint.y))).")
        }
        return (false, "Элемент #\(id) не найден в текущем снимке UI.")
    }

    private func performAXOrOCRType(id: Int, text: String, pressEnter: Bool) -> (success: Bool, message: String) {
        if accessibility.cachedElementInfo(id: id) != nil {
            return accessibility.setElementValue(id: id, text: text, pressEnter: pressEnter, injector: inputInjector)
        }
        if let ocr = stateLock.withLock({ ocrElementCache[id] }) {
            inputInjector.click(at: ocr.centerPoint, button: .left, clickCount: 1)
            usleep(45_000)
            inputInjector.pressHotkey("cmd+a")
            usleep(25_000)
            inputInjector.typeText(text)
            if pressEnter {
                usleep(35_000)
                inputInjector.pressHotkey("enter")
            }
            return (true, "Введён текст по OCR-элементу #\(id) (\"\(ocr.title)\").")
        }
        return (false, "Элемент #\(id) не найден в текущем снимке UI.")
    }

    private func currentGeometry() -> DisplayGeometry {
        let cached = stateLock.withLock { lastCapturedGeometry }
        return cached ?? CoordinateMapper.activeDisplayGeometry(maxImageDimension: 1280)
    }

    private func compactURL(_ raw: String) -> String {
        if let host = URL(string: raw.contains("://") ? raw : "https://\(raw)")?.host {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return String(raw.prefix(32))
    }

    /// Parses `mouse_path` strokes flexibly from either `[[[x, y], ...]]` or `[[{x, y}, ...]]`.
    static func parseMousePathStrokes(_ raw: Any?, geometry: DisplayGeometry) -> [[CGPoint]] {
        guard let rawStrokes = raw as? [Any] else { return [] }
        var result: [[CGPoint]] = []
        for entry in rawStrokes {
            guard let rawPoints = entry as? [Any] else { continue }
            var pts: [CGPoint] = []
            for p in rawPoints {
                if let pair = p as? [Any], pair.count >= 2 {
                    let x = numberArg(pair[0])
                    let y = numberArg(pair[1])
                    pts.append(CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry))
                } else if let dict = p as? [String: Any], dict["x"] != nil, dict["y"] != nil {
                    let x = numberArg(dict["x"])
                    let y = numberArg(dict["y"])
                    pts.append(CoordinateMapper.imagePointToGlobalCGPoint(x: x, y: y, geometry: geometry))
                }
            }
            if !pts.isEmpty {
                result.append(pts)
            }
        }
        return result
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
