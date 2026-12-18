import AppKit
import Carbon
import CoreGraphics
import Foundation

enum MouseButtonKind: String, Sendable {
    case left
    case right
}

/// Low-level macOS input injector with:
/// 1. Magic `CGEventSourceUserData` tag so `FnKeyMonitor` distinguishes agent events from physical user mouse takeover.
/// 2. Layout-independent physical `CGKeyCode` hotkeys (work regardless of RU/EN layout).
/// 3. Bulletproof Cyrillic + English + Emoji + multiline typing via Unicode events & atomic Pasteboard backup/restore.
final class InputInjector: Sendable {
    /// ASCII "SKYHOG" encoded in 48 bits to tag all synthetic events.
    static let skyHogEventTag: Int64 = 0x534B59484F47

    private func makeSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.userData = Self.skyHogEventTag
        return src
    }

    private func stampAndPost(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: Self.skyHogEventTag)
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Mouse Actions (Global Top-Left Logical Points)

    func move(to point: CGPoint) {
        let src = makeSource()
        let moveEvent = CGEvent(
            mouseEventSource: src,
            mouseType: .mouseMoved,
            mouseCursorPosition: point,
            mouseButton: .left
        )
        stampAndPost(moveEvent)
    }

    func moveSmoothly(to target: CGPoint) {
        let src = makeSource()
        let start = CGEvent(source: nil)?.location ?? target
        let dist = hypot(target.x - start.x, target.y - start.y)

        if dist > 20 {
            let steps = 5
            for i in 1...steps {
                let t = CGFloat(i) / CGFloat(steps)
                // Smooth ease-out curve so hover menus & web UIs register cleanly
                let eased = 1 - pow(1 - t, 2)
                let pt = CGPoint(
                    x: start.x + (target.x - start.x) * eased,
                    y: start.y + (target.y - start.y) * eased
                )
                let moveEvent = CGEvent(
                    mouseEventSource: src,
                    mouseType: .mouseMoved,
                    mouseCursorPosition: pt,
                    mouseButton: .left
                )
                stampAndPost(moveEvent)
                usleep(9_000)
            }
        } else {
            move(to: target)
            usleep(10_000)
        }
    }

    func click(at point: CGPoint, button: MouseButtonKind = .left, clickCount: Int = 1) {
        let src = makeSource()
        let downType: CGEventType = button == .left ? .leftMouseDown : .rightMouseDown
        let upType: CGEventType = button == .left ? .leftMouseUp : .rightMouseUp
        let cgButton: CGMouseButton = button == .left ? .left : .right

        // Smooth glide into target triggers hover menus & Electron/Web hit-testing cleanly.
        moveSmoothly(to: point)
        usleep(15_000)

        // Subtle Skydive-style click ring overlay (non-blocking, excluded from screenshots).
        let isRight = (button == .right)
        Task { @MainActor in
            ActionOverlayController.shared.showClickRipple(at: point, isRightClick: isRight)
        }

        let clampedClicks = max(1, min(3, clickCount))
        for count in 1...clampedClicks {
            let down = CGEvent(
                mouseEventSource: src,
                mouseType: downType,
                mouseCursorPosition: point,
                mouseButton: cgButton
            )
            down?.setIntegerValueField(.mouseEventClickState, value: Int64(count))

            let up = CGEvent(
                mouseEventSource: src,
                mouseType: upType,
                mouseCursorPosition: point,
                mouseButton: cgButton
            )
            up?.setIntegerValueField(.mouseEventClickState, value: Int64(count))

            stampAndPost(down)
            usleep(20_000)
            stampAndPost(up)
            if count < clampedClicks {
                usleep(35_000)
            }
        }
    }

    func drag(from start: CGPoint, to end: CGPoint) {
        let src = makeSource()
        move(to: start)
        usleep(30_000)

        let down = CGEvent(
            mouseEventSource: src,
            mouseType: .leftMouseDown,
            mouseCursorPosition: start,
            mouseButton: .left
        )
        stampAndPost(down)
        usleep(40_000)

        let steps = 16
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let intermediate = CGPoint(
                x: start.x + (end.x - start.x) * t,
                y: start.y + (end.y - start.y) * t
            )
            let dragEvent = CGEvent(
                mouseEventSource: src,
                mouseType: .leftMouseDragged,
                mouseCursorPosition: intermediate,
                mouseButton: .left
            )
            stampAndPost(dragEvent)
            usleep(12_000)
        }

        let up = CGEvent(
            mouseEventSource: src,
            mouseType: .leftMouseUp,
            mouseCursorPosition: end,
            mouseButton: .left
        )
        stampAndPost(up)
    }

    func scroll(at point: CGPoint, deltaX: Int32, deltaY: Int32) {
        move(to: point)
        usleep(20_000)
        let src = makeSource()
        let event = CGEvent(
            scrollWheelEvent2Source: src,
            units: .pixel,
            wheelCount: 2,
            wheel1: deltaY,
            wheel2: deltaX,
            wheel3: 0
        )
        stampAndPost(event)
    }

    // MARK: - Layout-Independent Text Typing (RU + EN + Emoji + Multiline)

    func typeText(_ text: String) {
        guard !text.isEmpty else { return }

        let containsNonASCII = text.unicodeScalars.contains { !$0.isASCII }
        let containsNewline = text.contains("\n")

        // Use atomic Pasteboard + Cmd+V for Cyrillic, emoji, multiline, or long strings
        // because macOS input sources & Electron apps handle pasted UTF-8 flawlessly.
        if containsNonASCII || containsNewline || text.count > 24 {
            pasteTextAtomically(text)
            return
        }

        typeUnicodeEvents(text)
    }

    private func typeUnicodeEvents(_ text: String) {
        let src = makeSource()
        for scalar in text.unicodeScalars {
            var utf16 = Array(String(scalar).utf16)
            let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true)
            let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
            down?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            up?.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
            stampAndPost(down)
            usleep(4_000)
            stampAndPost(up)
            usleep(4_000)
        }
    }

    private func pasteTextAtomically(_ text: String) {
        let pasteboard = NSPasteboard.general
        // Snapshot current pasteboard items so we don't clobber the user's clipboard.
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                guard let data = item.data(forType: type) else { return nil }
                return (type, data)
            }
        }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        usleep(18_000)

        // Physical keyCode 9 is 'V' on ANSI/ISO keyboards regardless of RU/EN layout!
        sendPhysicalKey(keyCode: 9, flags: .maskCommand)
        usleep(70_000)

        // Restore user's original clipboard seamlessly.
        pasteboard.clearContents()
        if !savedItems.isEmpty {
            let restoredObjects: [NSPasteboardItem] = savedItems.map { pairs in
                let item = NSPasteboardItem()
                for (type, data) in pairs {
                    item.setData(data, forType: type)
                }
                return item
            }
            pasteboard.writeObjects(restoredObjects)
        }
    }

    // MARK: - Physical Layout-Independent Hotkeys

    @discardableResult
    func pressHotkey(_ combo: String) -> Bool {
        let parts = combo
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
            .split(separator: "+")
            .map(String.init)

        guard !parts.isEmpty else { return false }

        var flags: CGEventFlags = []
        var mainKeyToken: String?

        for part in parts {
            switch part {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "opt", "option", "alt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "fn":
                flags.insert(.maskSecondaryFn)
            default:
                mainKeyToken = part
            }
        }

        guard let token = mainKeyToken, let keyCode = Self.keyCodeMap[token] else {
            return false
        }

        sendPhysicalKey(keyCode: keyCode, flags: flags)
        return true
    }

    private func sendPhysicalKey(keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = makeSource()
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        stampAndPost(down)
        usleep(14_000)
        stampAndPost(up)
    }

    static let keyCodeMap: [String: CGKeyCode] = [
        // Letters (ANSI physical keycodes — layout-independent for Cmd+C/V/L/A/etc.)
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32,
        "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
        // Digits
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
        "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "[": 33, "'": 39, ";": 41,
        "\\": 42, ",": 43, "/": 44, ".": 47, "`": 50,
        // Navigation & Control
        "return": 36, "enter": 36, "tab": 48, "space": 49,
        "backspace": 51, "delete": 51, "forwarddelete": 117,
        "escape": 53, "esc": 53,
        "left": 123, "right": 124, "down": 125, "up": 126,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121,
        // Function keys
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
        "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111
    ]
}
