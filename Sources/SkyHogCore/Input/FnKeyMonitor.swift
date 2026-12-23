import AppKit
import Carbon
import CoreGraphics
import Foundation

enum KillSwitchReason: Sendable {
    case escapeKey
    case mouseTakeover
}

/// Pure, deterministic state machine for the unified `Option + Space` (`⌥Space`) trigger:
/// - Quick tap (`< holdThreshold`): toggle the floating Liquid Glass Command Pill (text + `⌘D` voice)
/// - Hold (`>= holdThreshold`): Push-to-Talk voice listening (or Mid-Task Voice Steering / Barge-In while agent is running)
/// - Consumes `⌥Space` `keyDown` (including autorepeat) and matching `keyUp` so non-breaking spaces never leak into apps.
/// - Leaves `Fn/🌐`, `Control + Space`, `Command + Space`, and all other `Option + key` shortcuts 100% untouched.
enum OptionSpaceEventAction: Equatable, Sendable {
    case none
    case scheduleHoldTimer(isMidTask: Bool)
    case startVoice(isMidTask: Bool)
    case toggleCommandBar
    case finishVoice(isMidTask: Bool)
    case abortVoice(isMidTask: Bool)
}

struct OptionSpaceStepResult: Equatable, Sendable {
    let consumeEvent: Bool
    let action: OptionSpaceEventAction
}

struct OptionSpaceStateMachine: Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case pendingThreshold(isMidTask: Bool)
        case recording(isMidTask: Bool)
        case abortedUntilRelease
    }

    private(set) var phase: Phase = .idle
    private(set) var swallowingSpaceUntilKeyUp: Bool = false

    static let spaceKeyCode: Int64 = 49

    static func isOptionOnlyModifier(_ flags: CGEventFlags) -> Bool {
        flags.contains(.maskAlternate)
            && !flags.contains(.maskCommand)
            && !flags.contains(.maskControl)
            && !flags.contains(.maskShift)
    }

    mutating func reset() {
        phase = .idle
        swallowingSpaceUntilKeyUp = false
    }

    mutating func handleKeyDown(
        keyCode: Int64,
        flags: CGEventFlags,
        isAutoRepeat: Bool,
        isAppPaused: Bool,
        isAgentRunning: Bool,
        isConfirming: Bool
    ) -> OptionSpaceStepResult {
        if keyCode == Self.spaceKeyCode {
            // Auto-heal if an earlier Space keyUp was missed (e.g. Secure Input / sleep)
            if phase == .idle && !isAutoRepeat {
                swallowingSpaceUntilKeyUp = false
            }

            if swallowingSpaceUntilKeyUp {
                return OptionSpaceStepResult(consumeEvent: true, action: .none)
            }

            guard Self.isOptionOnlyModifier(flags), !isAppPaused else {
                return OptionSpaceStepResult(consumeEvent: false, action: .none)
            }

            if isAutoRepeat || isConfirming {
                return OptionSpaceStepResult(consumeEvent: true, action: .none)
            }

            if phase == .idle {
                swallowingSpaceUntilKeyUp = true
                phase = .pendingThreshold(isMidTask: isAgentRunning)
                return OptionSpaceStepResult(consumeEvent: true, action: .scheduleHoldTimer(isMidTask: isAgentRunning))
            }

            return OptionSpaceStepResult(consumeEvent: true, action: .none)
        }

        // Another key pressed while holding Option+Space -> abort cleanly until release
        switch phase {
        case .pendingThreshold:
            phase = .abortedUntilRelease
            return OptionSpaceStepResult(consumeEvent: false, action: .none)
        case .recording(let isMT):
            phase = .abortedUntilRelease
            return OptionSpaceStepResult(consumeEvent: false, action: .abortVoice(isMidTask: isMT))
        case .abortedUntilRelease, .idle:
            return OptionSpaceStepResult(consumeEvent: false, action: .none)
        }
    }

    mutating func handleHoldThresholdElapsed() -> OptionSpaceEventAction {
        guard case .pendingThreshold(let isMT) = phase else {
            return .none
        }
        phase = .recording(isMidTask: isMT)
        return .startVoice(isMidTask: isMT)
    }

    mutating func handleKeyUp(keyCode: Int64) -> OptionSpaceStepResult {
        guard keyCode == Self.spaceKeyCode else {
            return OptionSpaceStepResult(consumeEvent: false, action: .none)
        }

        let consume = swallowingSpaceUntilKeyUp
        swallowingSpaceUntilKeyUp = false
        let prev = phase
        phase = .idle

        switch prev {
        case .pendingThreshold:
            return OptionSpaceStepResult(consumeEvent: consume, action: .toggleCommandBar)
        case .recording(let isMT):
            return OptionSpaceStepResult(consumeEvent: consume, action: .finishVoice(isMidTask: isMT))
        case .abortedUntilRelease, .idle:
            return OptionSpaceStepResult(consumeEvent: consume, action: .none)
        }
    }

    mutating func handleFlagsChanged(flags: CGEventFlags) -> OptionSpaceEventAction {
        // Only act when Option is released while an Option+Space gesture is active.
        // Keep swallowingSpaceUntilKeyUp intact so the upcoming Space keyUp (or repeat) never leaks.
        guard !flags.contains(.maskAlternate) else {
            return .none
        }

        let prev = phase
        phase = .idle

        switch prev {
        case .pendingThreshold:
            return .toggleCommandBar
        case .recording(let isMT):
            return .finishVoice(isMidTask: isMT)
        case .abortedUntilRelease, .idle:
            return .none
        }
    }
}

/// Low-latency global input monitor powered by `CGEventTap` on a dedicated RunLoop thread.
/// Handles:
/// - Unified `Option + Space` (`⌥Space`): tap toggles Floating Command Pill, hold activates Push-to-Talk / Mid-Task Voice Steering
/// - `Cmd + D` Voice/Text toggle & `Esc` dismiss inside Command Pill
/// - Confirmation shortcuts (`Enter` / `Esc`)
/// - Skydive-style Soft Pause on physical mouse takeover + Double-`Esc` instant stop
final class FnKeyMonitor: @unchecked Sendable {
    var onTriggerStart: (@Sendable () -> Void)?
    var onTriggerRelease: (@Sendable () -> Void)?
    var onTriggerAbort: (@Sendable () -> Void)?
    var onMidTaskVoiceStart: (@Sendable () -> Void)?
    var onMidTaskVoiceRelease: (@Sendable () -> Void)?
    var onMidTaskVoiceAbort: (@Sendable () -> Void)?
    var onCommandBarToggle: (@Sendable () -> Void)?
    var onToggleVoiceInCommandBar: (@Sendable () -> Void)?
    var onMousePause: (@Sendable () -> Void)?
    var onEscapeHint: (@Sendable () -> Void)?
    var onKillSwitch: (@Sendable (KillSwitchReason) -> Void)?
    var onConfirmationKey: (@Sendable (Bool) -> Void)?
    var onTapStatusChange: (@Sendable (Bool) -> Void)?

    private let stateLock = NSLock()
    private var holdThresholdSeconds: TimeInterval = 0.22
    private var mouseTakeoverEnabled: Bool = true
    private var doubleEscapeToStop: Bool = true
    private var isAppPaused: Bool = false

    private var isAgentRunning: Bool = false
    private var isAgentPaused: Bool = false
    private var isAwaitingConfirmation: Bool = false
    private var isCommandBarOpen: Bool = false
    private var agentStartedAt: Date = .distantPast
    private var lastEscapePressAt: CFAbsoluteTime = 0
    private var userMouseOrigin: CGPoint?

    private var optionSpace = OptionSpaceStateMachine()
    private var thresholdWorkItem: DispatchWorkItem?
    private let timerQueue = DispatchQueue(label: "com.skyhog.shortcut.timer", qos: .userInteractive)

    // Event tap thread & handle
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isStarted: Bool = false

    func configure(
        holdThresholdMs: Int,
        mouseTakeoverEnabled: Bool,
        doubleEscapeToStop: Bool = true
    ) {
        stateLock.lock()
        self.holdThresholdSeconds = max(0.10, min(0.60, Double(holdThresholdMs) / 1000.0))
        self.mouseTakeoverEnabled = mouseTakeoverEnabled
        self.doubleEscapeToStop = doubleEscapeToStop
        stateLock.unlock()
    }

    func setAppPaused(_ paused: Bool) {
        stateLock.lock()
        self.isAppPaused = paused
        if paused {
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
            optionSpace.reset()
        }
        stateLock.unlock()
    }

    func setAgentState(
        running: Bool,
        paused: Bool = false,
        awaitingConfirmation: Bool,
        commandBarOpen: Bool = false
    ) {
        stateLock.lock()
        let wasRunning = self.isAgentRunning
        let wasPaused = self.isAgentPaused
        self.isAgentRunning = running
        self.isAgentPaused = paused
        self.isAwaitingConfirmation = awaitingConfirmation
        self.isCommandBarOpen = commandBarOpen
        if (running && !wasRunning) || (wasPaused && !paused && running) {
            self.agentStartedAt = Date()
            self.userMouseOrigin = nil
        } else if !running {
            self.userMouseOrigin = nil
            self.lastEscapePressAt = 0
        }
        stateLock.unlock()
    }

    static var isSecureInputActive: Bool {
        IsSecureEventInputEnabled()
    }

    func start() {
        stateLock.lock()
        guard !isStarted else {
            stateLock.unlock()
            return
        }
        isStarted = true
        stateLock.unlock()

        let thread = Thread { [weak self] in
            self?.runEventTapLoop()
        }
        thread.name = "com.skyhog.cgeventtap"
        thread.qualityOfService = .userInteractive
        tapThread = thread
        thread.start()
    }

    func stop() {
        stateLock.lock()
        isStarted = false
        let rl = tapRunLoop
        let tap = eventTap
        let src = runLoopSource
        tapRunLoop = nil
        eventTap = nil
        runLoopSource = nil
        thresholdWorkItem?.cancel()
        thresholdWorkItem = nil
        optionSpace.reset()
        stateLock.unlock()

        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let rl, let src {
            CFRunLoopRemoveSource(rl, src, .commonModes)
            CFRunLoopStop(rl)
        }
        onTapStatusChange?(false)
    }

    func restart() {
        stop()
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.start()
        }
    }

    // MARK: - Event Tap RunLoop

    private func runEventTapLoop() {
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.mouseMoved.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                guard let userInfo else {
                    return Unmanaged.passUnretained(event)
                }
                let monitor = Unmanaged<FnKeyMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                return monitor.handleEvent(type: type, event: event)
            },
            userInfo: refcon
        ) else {
            SkyHogLogger.error("CGEvent.tapCreate returned nil (AXIsProcessTrusted=\(AXIsProcessTrusted())).")
            stateLock.lock()
            isStarted = false
            stateLock.unlock()
            onTapStatusChange?(false)
            return
        }
        SkyHogLogger.info("CGEventTap started successfully (Option+Space).")

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        let currentRL = CFRunLoopGetCurrent()

        stateLock.lock()
        self.eventTap = tap
        self.runLoopSource = source
        self.tapRunLoop = currentRL
        stateLock.unlock()

        CFRunLoopAddSource(currentRL, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        onTapStatusChange?(true)

        CFRunLoopRun()
    }

    // MARK: - Fast Microsecond Callback

    private func handleEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let tap = eventTap
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
            optionSpace.reset()
            stateLock.unlock()
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .flagsChanged:
            handleFlagsChanged(event)
            return Unmanaged.passUnretained(event)

        case .keyDown:
            if handleKeyDown(event) {
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .keyUp:
            if handleKeyUp(event) {
                return nil
            }
            return Unmanaged.passUnretained(event)

        case .mouseMoved:
            handleMouseMoved(event)
            return Unmanaged.passUnretained(event)

        default:
            return Unmanaged.passUnretained(event)
        }
    }

    private func handleFlagsChanged(_ event: CGEvent) {
        stateLock.lock()
        let action = optionSpace.handleFlagsChanged(flags: event.flags)
        if action != .none {
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
        }
        stateLock.unlock()

        dispatchOptionSpaceAction(action)
    }

    /// Returns `true` if the keyDown event should be consumed (swallowed).
    private func handleKeyDown(_ event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let userData = event.getIntegerValueField(.eventSourceUserData)
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let flags = event.flags

        // Ignore our own synthetic events
        if userData == InputInjector.skyHogEventTag {
            return false
        }

        stateLock.lock()
        let paused = isAppPaused
        let running = isAgentRunning
        let confirming = isAwaitingConfirmation
        let cmdBarOpen = isCommandBarOpen
        let useDoubleEsc = doubleEscapeToStop
        let threshold = holdThresholdSeconds

        // 0. Unified Option + Space trigger (tap = Command Pill, hold = Voice PTT / Mid-Task Barge-In)
        let step = optionSpace.handleKeyDown(
            keyCode: keyCode,
            flags: flags,
            isAutoRepeat: isAutoRepeat,
            isAppPaused: paused,
            isAgentRunning: running,
            isConfirming: confirming
        )

        var scheduledWork: DispatchWorkItem?
        if case .scheduleHoldTimer = step.action {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                let timerAction = self.optionSpace.handleHoldThresholdElapsed()
                self.stateLock.unlock()
                self.dispatchOptionSpaceAction(timerAction)
            }
            thresholdWorkItem?.cancel()
            thresholdWorkItem = work
            scheduledWork = work
        } else if case .abortVoice = step.action {
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
        } else if optionSpace.phase == .abortedUntilRelease {
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
        }
        stateLock.unlock()

        if let scheduledWork {
            timerQueue.asyncAfter(deadline: .now() + threshold, execute: scheduledWork)
        } else if step.action != .none {
            dispatchOptionSpaceAction(step.action)
        }

        if step.consumeEvent {
            return true
        }

        // 1. Inside Command Pill: Cmd + D toggles voice/text, Esc closes it
        if cmdBarOpen {
            if keyCode == 2 // 'D'
                && flags.contains(.maskCommand)
                && !flags.contains(.maskControl)
                && !flags.contains(.maskAlternate)
                && !flags.contains(.maskShift) {
                timerQueue.async { [weak self] in
                    self?.onToggleVoiceInCommandBar?()
                }
                return true
            }
            if keyCode == 53 { // Esc closes floating command pill
                timerQueue.async { [weak self] in
                    self?.onCommandBarToggle?()
                }
                return true
            }
        }

        // 2. Confirmation card active: Enter confirms, Escape cancels (swallow key)
        if confirming {
            if keyCode == 36 || keyCode == 76 {
                timerQueue.async { [weak self] in self?.onConfirmationKey?(true) }
                return true
            }
            if keyCode == 53 {
                timerQueue.async { [weak self] in self?.onConfirmationKey?(false) }
                return true
            }
        }

        // 3. Agent running: Double-Escape (or single Esc if disabled) triggers Kill-Switch
        if running && keyCode == 53 {
            if !useDoubleEsc {
                timerQueue.async { [weak self] in
                    self?.onKillSwitch?(.escapeKey)
                }
                return false
            }

            let now = CFAbsoluteTimeGetCurrent()
            var fireStop = false
            stateLock.lock()
            if (now - lastEscapePressAt) <= 0.72 {
                lastEscapePressAt = 0
                fireStop = true
            } else {
                lastEscapePressAt = now
            }
            stateLock.unlock()

            if fireStop {
                timerQueue.async { [weak self] in
                    self?.onKillSwitch?(.escapeKey)
                }
                return true
            } else {
                timerQueue.async { [weak self] in
                    self?.onEscapeHint?()
                }
                return false
            }
        }

        return false
    }

    /// Returns `true` if the keyUp event should be consumed (swallowed).
    private func handleKeyUp(_ event: CGEvent) -> Bool {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == InputInjector.skyHogEventTag {
            return false
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        stateLock.lock()
        let step = optionSpace.handleKeyUp(keyCode: keyCode)
        if step.action != .none || step.consumeEvent {
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
        }
        stateLock.unlock()

        dispatchOptionSpaceAction(step.action)
        return step.consumeEvent
    }

    private func dispatchOptionSpaceAction(_ action: OptionSpaceEventAction) {
        switch action {
        case .none, .scheduleHoldTimer:
            break
        case .toggleCommandBar:
            timerQueue.async { [weak self] in
                self?.onCommandBarToggle?()
            }
        case .startVoice(let isMT):
            if isMT {
                onMidTaskVoiceStart?()
            } else {
                onTriggerStart?()
            }
        case .finishVoice(let isMT):
            timerQueue.async { [weak self] in
                if isMT {
                    self?.onMidTaskVoiceRelease?()
                } else {
                    self?.onTriggerRelease?()
                }
            }
        case .abortVoice(let isMT):
            timerQueue.async { [weak self] in
                if isMT {
                    self?.onMidTaskVoiceAbort?()
                } else {
                    self?.onTriggerAbort?()
                }
            }
        }
    }

    private func handleMouseMoved(_ event: CGEvent) {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        let loc = event.location
        if userData == InputInjector.skyHogEventTag || InputInjector.isRecentSyntheticCursor(at: loc) {
            stateLock.lock()
            userMouseOrigin = loc
            stateLock.unlock()
            return
        }

        stateLock.lock()
        guard isAgentRunning, !isAgentPaused, !isAwaitingConfirmation, mouseTakeoverEnabled else {
            stateLock.unlock()
            return
        }
        // Grace period of 0.85s right after agent starts/resumes so settling hand doesn't pause immediately
        if Date().timeIntervalSince(agentStartedAt) < 0.85 {
            userMouseOrigin = loc
            stateLock.unlock()
            return
        }

        if let origin = userMouseOrigin {
            let dx = loc.x - origin.x
            let dy = loc.y - origin.y
            let dist = hypot(dx, dy)
            if dist > 115 {
                isAgentPaused = true
                userMouseOrigin = nil
                stateLock.unlock()
                timerQueue.async { [weak self] in
                    self?.onMousePause?()
                }
                return
            }
        } else {
            userMouseOrigin = loc
        }
        stateLock.unlock()
    }
}
