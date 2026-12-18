import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

struct UIElementInfo: Identifiable, Sendable {
    let id: Int
    let role: String
    let title: String
    let valuePreview: String
    let frame: CGRect // Global Top-Left logical points (same space as CGEvent)
    let isEnabled: Bool
    let isFocused: Bool
    let actions: [String]

    var centerPoint: CGPoint {
        CGPoint(x: frame.midX, y: frame.midY)
    }

    var compactDescription: String {
        let label = !title.isEmpty ? "\"\(title)\"" : (valuePreview.isEmpty ? "" : "val=\"\(valuePreview)\"")
        let focusMark = isFocused ? " [focused]" : ""
        let x = Int(round(frame.origin.x))
        let y = Int(round(frame.origin.y))
        let w = Int(round(frame.width))
        let h = Int(round(frame.height))
        return "[#\(id)] \(role) \(label)\(focusMark) (x:\(x), y:\(y), w:\(w), h:\(h))"
    }
}

struct UISnapshot: Sendable {
    let appName: String
    let bundleIdentifier: String
    let pid: pid_t
    let windowTitle: String
    let elements: [UIElementInfo]
    let treeHash: Int

    func formattedSummary(maxElements: Int = 100) -> String {
        var lines: [String] = [
            "Активное приложение: \(appName) (\(bundleIdentifier), pid=\(pid))",
            "Активное окно: \(windowTitle.isEmpty ? "(без заголовка)" : windowTitle)",
            "Интерактивных элементов: \(elements.count)"
        ]
        for el in elements.prefix(maxElements) {
            lines.append(el.compactDescription)
        }
        return lines.joined(separator: "\n")
    }
}

/// Layer 1 macOS Accessibility Engine (`AXUIElement`) with automatic Electron & Chromium wakeup.
final class AccessibilityEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var elementHandles: [Int: AXUIElement] = [:]
    private var elementInfos: [Int: UIElementInfo] = [:]
    private var wokePIDs: Set<pid_t> = []

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXLink",
        "AXMenuItem",
        "AXMenuButton",
        "AXPopUpButton",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXTab",
        "AXSlider",
        "AXDisclosureTriangle",
        "AXIncrementor",
        "AXSwitch",
        "AXCell",
        "AXRow",
        "AXImage",
        "AXStaticText"
    ]

    private static let highPriorityRoles: Set<String> = [
        "AXButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXLink",
        "AXMenuItem",
        "AXMenuButton",
        "AXPopUpButton",
        "AXComboBox",
        "AXCheckBox",
        "AXRadioButton",
        "AXTab",
        "AXSwitch"
    ]

    /// Wakes lazy-loaded accessibility trees in Electron (VS Code, Slack, Discord, Obsidian) & Chromium browsers.
    func wakeAccessibilityTreeIfNeeded(for pid: pid_t) {
        lock.lock()
        let alreadyWoke = wokePIDs.contains(pid)
        lock.unlock()
        guard !alreadyWoke else { return }

        let appElement = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)

        lock.lock()
        wokePIDs.insert(pid)
        lock.unlock()
    }

    func inspectFrontmostApplication(
        maxElements: Int = 90,
        maxDepth: Int = 12,
        maxVisitedNodes: Int = 550,
        timeBudgetSeconds: Double = 0.30
    ) -> UISnapshot {
        guard let frontApp = NSWorkspace.shared.frontmostApplication else {
            return UISnapshot(appName: "Unknown", bundleIdentifier: "", pid: 0, windowTitle: "", elements: [], treeHash: 0)
        }

        let pid = frontApp.processIdentifier
        let appName = frontApp.localizedName ?? "App"
        let bundleId = frontApp.bundleIdentifier ?? ""

        guard AXIsProcessTrusted() else {
            return UISnapshot(
                appName: appName,
                bundleIdentifier: bundleId,
                pid: pid,
                windowTitle: "(Нет разрешения Accessibility)",
                elements: [],
                treeHash: 0
            )
        }

        let deadline = CFAbsoluteTimeGetCurrent() + timeBudgetSeconds
        wakeAccessibilityTreeIfNeeded(for: pid)

        let appElement = AXUIElementCreateApplication(pid)
        let focusedElement: AXUIElement? = copyAXElement(appElement, attribute: kAXFocusedUIElementAttribute)

        // Pick focused window, or fallback to first window or app root.
        let rootWindow: AXUIElement =
            copyAXElement(appElement, attribute: kAXFocusedWindowAttribute)
            ?? (copyAXElementArray(appElement, attribute: kAXWindowsAttribute).first)
            ?? appElement

        let windowTitle = copyString(rootWindow, attribute: kAXTitleAttribute) ?? ""

        // Breadth-first traversal with hard time budget so large Chrome/Electron DOMs never stall.
        var queue: [(element: AXUIElement, depth: Int)] = [(rootWindow, 0)]
        var head = 0
        var visitedCount = 0

        var collected: [(info: UIElementInfo, ref: AXUIElement)] = []
        var nextId = 1

        while head < queue.count && collected.count < maxElements && visitedCount < maxVisitedNodes {
            if visitedCount & 0x0F == 0 && CFAbsoluteTimeGetCurrent() >= deadline {
                break
            }
            let current = queue[head]
            head += 1
            visitedCount += 1

            let role = copyString(current.element, attribute: kAXRoleAttribute) ?? ""
            let title = bestLabel(for: current.element)
            let valueStr = previewValue(for: current.element)
            let frame = elementFrame(current.element)
            let enabled = copyBool(current.element, attribute: kAXEnabledAttribute) ?? true
            let actions = copyActionNames(current.element)
            let isFocused = focusedElement.map { CFEqual($0, current.element) } ?? false

            let hasReasonableFrame = frame.width >= 6 && frame.height >= 6 && frame.width < 5000 && frame.height < 5000
            let isActionable = actions.contains("AXPress") || actions.contains("AXConfirm") || Self.highPriorityRoles.contains(role)
            let isMeaningfulText = (role == "AXStaticText" || role == "AXImage") && !title.isEmpty && isActionable

            if hasReasonableFrame && enabled && (
                (Self.highPriorityRoles.contains(role) && (!title.isEmpty || !valueStr.isEmpty || role.contains("Text") || role.contains("Search") || role == "AXButton"))
                || isMeaningfulText
                || (Self.interactiveRoles.contains(role) && actions.contains("AXPress") && !title.isEmpty)
            ) {
                let info = UIElementInfo(
                    id: nextId,
                    role: role,
                    title: truncate(title, max: 60),
                    valuePreview: truncate(valueStr, max: 40),
                    frame: frame,
                    isEnabled: enabled,
                    isFocused: isFocused,
                    actions: actions
                )
                collected.append((info: info, ref: current.element))
                nextId += 1
            }

            if current.depth < maxDepth {
                let children = copyAXElementArray(current.element, attribute: kAXVisibleChildrenAttribute)
                let fallbackChildren = children.isEmpty
                    ? copyAXElementArray(current.element, attribute: kAXChildrenAttribute)
                    : children

                for child in fallbackChildren.prefix(80) {
                    queue.append((child, current.depth + 1))
                }
            }
        }

        // Also include Menu Bar items if window has very few elements (e.g. desktop / Finder)
        if collected.count < 15, let menuBar = copyAXElement(appElement, attribute: kAXMenuBarAttribute) {
            let menuItems = copyAXElementArray(menuBar, attribute: kAXChildrenAttribute)
            for item in menuItems.prefix(15) {
                let title = bestLabel(for: item)
                let frame = elementFrame(item)
                guard !title.isEmpty, frame.width >= 6, frame.height >= 6 else { continue }
                let info = UIElementInfo(
                    id: nextId,
                    role: "AXMenuBarItem",
                    title: truncate(title, max: 40),
                    valuePreview: "",
                    frame: frame,
                    isEnabled: true,
                    isFocused: false,
                    actions: copyActionNames(item)
                )
                collected.append((info: info, ref: item))
                nextId += 1
            }
        }

        lock.lock()
        elementHandles.removeAll(keepingCapacity: true)
        elementInfos.removeAll(keepingCapacity: true)
        for pair in collected {
            elementHandles[pair.info.id] = pair.ref
            elementInfos[pair.info.id] = pair.info
        }
        lock.unlock()

        let infos = collected.map(\.info)
        var hasher = Hasher()
        hasher.combine(bundleId)
        hasher.combine(windowTitle)
        for el in infos.prefix(40) {
            hasher.combine(el.role)
            hasher.combine(el.title)
            hasher.combine(Int(el.frame.origin.x))
            hasher.combine(Int(el.frame.origin.y))
        }

        return UISnapshot(
            appName: appName,
            bundleIdentifier: bundleId,
            pid: pid,
            windowTitle: windowTitle,
            elements: infos,
            treeHash: hasher.finalize()
        )
    }

    func cachedElementInfo(id: Int) -> UIElementInfo? {
        lock.lock()
        defer { lock.unlock() }
        return elementInfos[id]
    }

    func cachedElements() -> [UIElementInfo] {
        lock.lock()
        defer { lock.unlock() }
        return elementInfos.values.sorted { $0.id < $1.id }
    }

    /// Clicks element by cached `#id`:
    /// For browsers & Electron apps, physical coordinate clicks at the live center are far more reliable
    /// than `AXPress` (which often reports `.success` without triggering JS/DOM click handlers).
    func clickElement(id: Int, injector: InputInjector) -> (success: Bool, message: String) {
        lock.lock()
        let ref = elementHandles[id]
        let info = elementInfos[id]
        lock.unlock()

        guard let ref, let info else {
            return (false, "Элемент #\(id) не найден в текущем снимке UI.")
        }

        let frontBundle = (NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "").lowercased()
        let isWebOrElectron = frontBundle.contains("chrome")
            || frontBundle.contains("safari")
            || frontBundle.contains("arc")
            || frontBundle.contains("brave")
            || frontBundle.contains("firefox")
            || frontBundle.contains("electron")
            || frontBundle.contains("vscode")
            || frontBundle.contains("telegram")
            || frontBundle.contains("slack")
            || frontBundle.contains("discord")

        // Prefer physical click on web/Electron or link/text/cell elements so real mouse events fire.
        let preferPhysicalClick = isWebOrElectron
            || info.role == "AXLink"
            || info.role == "AXStaticText"
            || info.role == "AXCell"
            || info.role == "AXImage"
            || info.role == "AXTextField"
            || info.role == "AXSearchField"

        if !preferPhysicalClick && info.actions.contains("AXPress") {
            let err = AXUIElementPerformAction(ref, kAXPressAction as CFString)
            if err == .success {
                return (true, "Нажат элемент #\(id) (\(info.role) \"\(info.title)\") через AXPress.")
            }
        }

        // Refresh frame right before clicking in case layout shifted slightly.
        let freshFrame = elementFrame(ref)
        let targetPoint = (freshFrame.width > 4 && freshFrame.height > 4)
            ? CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            : info.centerPoint

        injector.click(at: targetPoint, button: .left, clickCount: 1)
        return (true, "Клик по элементу #\(id) (\(info.role) \"\(info.title)\") в (\(Int(targetPoint.x)), \(Int(targetPoint.y))).")
    }

    /// Focuses element `#id` and sets text value (falls back to click + select-all + type for web/Electron fields).
    func setElementValue(id: Int, text: String, pressEnter: Bool, injector: InputInjector) -> (success: Bool, message: String) {
        lock.lock()
        let ref = elementHandles[id]
        let info = elementInfos[id]
        lock.unlock()

        guard let ref, let info else {
            return (false, "Элемент #\(id) не найден. Сначала вызови inspect_ui.")
        }

        // Try direct AXFocus + AXValue first for native Cocoa fields.
        _ = AXUIElementSetAttributeValue(ref, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        let setErr = AXUIElementSetAttributeValue(ref, kAXValueAttribute as CFString, text as CFTypeRef)

        if setErr != .success {
            // Reliable fallback for Chrome/Electron/Web inputs: click center -> Cmd+A -> typeText.
            let freshFrame = elementFrame(ref)
            let pt = (freshFrame.width > 4 && freshFrame.height > 4)
                ? CGPoint(x: freshFrame.midX, y: freshFrame.midY)
                : info.centerPoint
            injector.click(at: pt, button: .left, clickCount: 1)
            usleep(45_000)
            injector.pressHotkey("cmd+a")
            usleep(25_000)
            injector.typeText(text)
        }

        if pressEnter {
            usleep(35_000)
            injector.pressHotkey("enter")
        }

        return (true, "Введён текст в элемент #\(id) (\(info.role) \"\(info.title)\").")
    }

    // MARK: - Low-Level AX Attribute Readers

    private func copyAXElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let val = value, CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    private func copyAXElementArray(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let arr = value as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private func copyString(_ element: AXUIElement, attribute: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let str = value as? String else { return nil }
        return str.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func copyBool(_ element: AXUIElement, attribute: String) -> Bool? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success, let num = value as? NSNumber else { return nil }
        return num.boolValue
    }

    private func copyActionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    private func bestLabel(for element: AXUIElement) -> String {
        for attr in [
            kAXTitleAttribute,
            kAXDescriptionAttribute,
            "AXPlaceholderValue",
            kAXHelpAttribute
        ] {
            if let str = copyString(element, attribute: attr), !str.isEmpty {
                return str
            }
        }
        return ""
    }

    private func previewValue(for element: AXUIElement) -> String {
        // Never leak password values from AXSecureTextField!
        if copyString(element, attribute: kAXSubroleAttribute) == "AXSecureTextField" {
            return "••••••"
        }
        return copyString(element, attribute: kAXValueAttribute) ?? ""
    }

    private func elementFrame(_ element: AXUIElement) -> CGRect {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        let pErr = AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef)
        let sErr = AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef)

        guard pErr == .success, sErr == .success,
              let posVal = posRef, CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = sizeRef, CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return .zero
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
        AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private func truncate(_ str: String, max: Int) -> String {
        let singleLine = str.replacingOccurrences(of: "\n", with: " ")
        guard singleLine.count > max else { return singleLine }
        return String(singleLine.prefix(max - 1)) + "…"
    }
}
