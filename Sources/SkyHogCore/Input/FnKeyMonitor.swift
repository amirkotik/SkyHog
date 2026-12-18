import AppKit
import Carbon
import CoreGraphics
import Foundation

enum KillSwitchReason: Sendable {
    case escapeKey
    case mouseTakeover
}

/// Low-latency global input monitor powered by `CGEventTap` on a dedicated RunLoop thread.
/// Handles Fn/Globe push-to-talk (with 160ms hold threshold & Fn+Arrows abort),
/// confirmation shortcuts (Enter/Esc), and agent Kill-Switch (Esc or physical mouse takeover).
final class FnKeyMonitor: @unchecked Sendable {
    var onPreCaptureStart: (@Sendable () -> Void)?
    var onTriggerStart: (@Sendable () -> Void)?
    var onTriggerRelease: (@Sendable () -> Void)?
    var onTriggerAbort: (@Sendable () -> Void)?
    var onKillSwitch: (@Sendable (KillSwitchReason) -> Void)?
    var onConfirmationKey: (@Sendable (Bool) -> Void)?
    var onTapStatusChange: (@Sendable (Bool) -> Void)?

    private let stateLock = NSLock()
    private var triggerMode: TriggerMode = .fnKey
    private var holdThresholdSeconds: TimeInterval = 0.16
    private var mouseTakeoverEnabled: Bool = true

    private var isAgentRunning: Bool = false
    private var isAwaitingConfirmation: Bool = false
    private var agentStartedAt: Date = .distantPast
    private var userMouseOrigin: CGPoint?

    // PTT finite state machine
    private enum PTTState {
        case idle
        case pendingThreshold
        case recording
        case abortedUntilRelease
    }

    private var pttState: PTTState = .idle
    private var thresholdWorkItem: DispatchWorkItem?
    private let timerQueue = DispatchQueue(label: "com.skyhog.fnmonitor.timer", qos: .userInteractive)

    // Event tap thread & handle
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var isStarted: Bool = false

    func configure(
        triggerMode: TriggerMode,
        holdThresholdMs: Int,
        mouseTakeoverEnabled: Bool
    ) {
        stateLock.lock()
        self.triggerMode = triggerMode
        self.holdThresholdSeconds = max(0.05, min(0.6, Double(holdThresholdMs) / 1000.0))
        self.mouseTakeoverEnabled = mouseTakeoverEnabled
        stateLock.unlock()
    }

    func setAgentState(running: Bool, awaitingConfirmation: Bool) {
        stateLock.lock()
        let wasRunning = self.isAgentRunning
        self.isAgentRunning = running
        self.isAwaitingConfirmation = awaitingConfirmation
        if running && !wasRunning {
            self.agentStartedAt = Date()
            self.userMouseOrigin = nil
        } else if !running {
            self.userMouseOrigin = nil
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
        pttState = .idle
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
        SkyHogLogger.info("CGEventTap started successfully.")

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
        // Watchdog: immediately re-enable if macOS temporarily disabled tap due to load.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            stateLock.lock()
            let tap = eventTap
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
                return nil // Consume confirmation Enter/Esc so background app ignores it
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
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags

        stateLock.lock()
        let mode = triggerMode
        let threshold = holdThresholdSeconds
        let currentState = pttState
        let running = isAgentRunning
        stateLock.unlock()

        let isTriggerDown: Bool
        switch mode {
        case .fnKey:
            // Pure Fn/Globe press without Cmd/Ctrl/Opt/Shift modifiers.
            let hasFn = flags.contains(.maskSecondaryFn)
            let hasOtherMods = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskAlternate) || flags.contains(.maskShift)
            isTriggerDown = hasFn && !hasOtherMods
        case .rightOption:
            // Right Option keyCode is 61
            let hasOpt = flags.contains(.maskAlternate)
            let hasOtherMods = flags.contains(.maskCommand) || flags.contains(.maskControl) || flags.contains(.maskShift)
            if currentState == .idle {
                isTriggerDown = (keyCode == 61) && hasOpt && !hasOtherMods
            } else {
                isTriggerDown = hasOpt && !hasOtherMods
            }
        }

        if isTriggerDown {
            // Do not start PTT if already recording/pending or aborted
            guard currentState == .idle else { return }
            // Ignore while agent is actively running (user should press Esc to stop first)
            if running { return }

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.stateLock.lock()
                guard self.pttState == .pendingThreshold else {
                    self.stateLock.unlock()
                    return
                }
                self.pttState = .recording
                self.stateLock.unlock()
                self.onTriggerStart?()
            }

            stateLock.lock()
            pttState = .pendingThreshold
            thresholdWorkItem?.cancel()
            thresholdWorkItem = work
            stateLock.unlock()

            // Start microphone pre-capture immediately so first syllable is never clipped.
            timerQueue.async { [weak self] in
                self?.onPreCaptureStart?()
            }
            timerQueue.asyncAfter(deadline: .now() + threshold, execute: work)
        } else {
            // Trigger released (or combined with another modifier)
            stateLock.lock()
            let prev = pttState
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
            pttState = .idle
            stateLock.unlock()

            switch prev {
            case .pendingThreshold:
                // Short tap (<160ms): abort silently so macOS Globe/language switch works!
                timerQueue.async { [weak self] in
                    self?.onTriggerAbort?()
                }
            case .recording:
                timerQueue.async { [weak self] in
                    self?.onTriggerRelease?()
                }
            case .abortedUntilRelease, .idle:
                break
            }
        }
    }

    /// Returns `true` if the key event should be consumed (swallowed).
    private func handleKeyDown(_ event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let userData = event.getIntegerValueField(.eventSourceUserData)
        // Ignore our own synthetic events
        if userData == InputInjector.skyHogEventTag {
            return false
        }

        stateLock.lock()
        let currentPTT = pttState
        let running = isAgentRunning
        let confirming = isAwaitingConfirmation
        stateLock.unlock()

        // 1. Confirmation card active: Enter confirms, Escape cancels (swallow key)
        if confirming {
            if keyCode == 36 || keyCode == 76 { // Return / Numpad Enter
                timerQueue.async { [weak self] in self?.onConfirmationKey?(true) }
                return true
            }
            if keyCode == 53 { // Escape
                timerQueue.async { [weak self] in self?.onConfirmationKey?(false) }
                return true
            }
        }

        // 2. While holding Fn, any key press means Fn+Navigation (Fn+Arrows/Delete/F-keys) -> abort!
        if currentPTT == .pendingThreshold || currentPTT == .recording {
            stateLock.lock()
            thresholdWorkItem?.cancel()
            thresholdWorkItem = nil
            pttState = .abortedUntilRelease
            stateLock.unlock()

            timerQueue.async { [weak self] in
                self?.onTriggerAbort?()
            }
            return false
        }

        // 3. Agent running: Escape immediately triggers Kill-Switch
        if running && keyCode == 53 {
            timerQueue.async { [weak self] in
                self?.onKillSwitch?(.escapeKey)
            }
            return false
        }

        return false
    }

    private func handleMouseMoved(_ event: CGEvent) {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == InputInjector.skyHogEventTag {
            // Reset anchor to wherever the agent intentionally moved the cursor
            stateLock.lock()
            userMouseOrigin = event.location
            stateLock.unlock()
            return
        }

        stateLock.lock()
        guard isAgentRunning, !isAwaitingConfirmation, mouseTakeoverEnabled else {
            stateLock.unlock()
            return
        }
        // Grace period of 900ms right after agent starts so settling hand / trackpad graze doesn't cancel
        if Date().timeIntervalSince(agentStartedAt) < 0.90 {
            userMouseOrigin = event.location
            stateLock.unlock()
            return
        }

        let loc = event.location
        if let origin = userMouseOrigin {
            let dx = loc.x - origin.x
            let dy = loc.y - origin.y
            let dist = hypot(dx, dy)
            if dist > 135 {
                isAgentRunning = false
                userMouseOrigin = nil
                stateLock.unlock()
                timerQueue.async { [weak self] in
                    self?.onKillSwitch?(.mouseTakeover)
                }
                return
            }
        } else {
            userMouseOrigin = loc
        }
        stateLock.unlock()
    }
}
