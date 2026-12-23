import AppKit
import CoreGraphics
import Foundation
import IOBluetooth
import IOKit.hid

/// Parsed Nothing NT LINK binary frame (`0x55 0x60 0x01 <cmd_lo> <cmd_hi> <len> 0x00 <seq> <payload> <crc16>`).
struct NothingRFCOMMFrame: Equatable, Sendable {
    let commandId: UInt16
    let sequence: UInt8
    let payload: Data

    var commandHex: String {
        String(format: "0x%04X", commandId)
    }

    var payloadHex: String {
        payload.map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}

/// Pure, testable stream parser for Nothing / CMF RFCOMM `NT LINK` frames.
final class NothingRFCOMMFrameParser {
    private var buffer = Data()

    /// Routine telemetry/status command IDs that should NEVER trigger the AI button.
    static let telemetryCommandIds: Set<UInt16> = [
        0xC007, 0x4007, // Battery read / notify
        0xC01E, 0x401E, // ANC state read / notify
        0xC002, 0x4002, // Firmware version
        0xC005, 0x4005, // Serial / device info
        0xC01F, 0x401F, // EQ preset read
        0xC004, 0x4004, // Wear detection / in-ear telemetry
        0xC006, 0x4006  // Ring / connection telemetry
    ]

    /// Known Nothing gesture / assistant / ChatGPT / Essential button uplink command IDs.
    static let knownAssistantButtonCommandIds: Set<UInt16> = [
        0x4018, 0x4019, 0x4024, 0x4025, 0x4030, 0x4031,
        0xC018, 0xC024, 0xC030, 0xE001, 0xE002
    ]

    func feed(_ chunk: Data) -> [NothingRFCOMMFrame] {
        buffer.append(chunk)
        var frames: [NothingRFCOMMFrame] = []

        while buffer.count >= 10 {
            // Find sync magic 0x55 0x60
            guard let startIdx = findMagic(in: buffer) else {
                // Keep last byte in case it is 0x55
                if buffer.last == 0x55 {
                    buffer = Data([0x55])
                } else {
                    buffer.removeAll(keepingCapacity: true)
                }
                break
            }

            if startIdx > 0 {
                buffer.removeSubrange(0..<startIdx)
            }
            guard buffer.count >= 10 else { break }

            let payloadLen = Int(buffer[5])
            let totalLen = 8 + payloadLen + 2 // header(8) + payload + crc16(2)
            guard payloadLen <= 240 else {
                // Corrupt header length — skip past magic byte and resync
                buffer.removeFirst(2)
                continue
            }
            guard buffer.count >= totalLen else {
                // Wait for remaining bytes in next RFCOMM chunk
                break
            }

            let cmdLo = UInt16(buffer[3])
            let cmdHi = UInt16(buffer[4])
            let cmdId = (cmdHi << 8) | cmdLo
            let seq = buffer[7]
            let payload = payloadLen > 0 ? Data(buffer[8..<(8 + payloadLen)]) : Data()

            frames.append(NothingRFCOMMFrame(commandId: cmdId, sequence: seq, payload: payload))
            buffer.removeSubrange(0..<totalLen)
        }

        return frames
    }

    private func findMagic(in data: Data) -> Int? {
        guard data.count >= 2 else { return nil }
        for i in 0..<(data.count - 1) {
            if data[i] == 0x55 && data[i + 1] == 0x60 {
                return i
            }
        }
        return nil
    }
}

/// Pure, testable matcher for macOS Bluetooth HFP voice assistant activation log lines
/// (verified live on macOS 27.2.1 `bluetoothd` with Nothing Headphone (1)).
enum BluetoothBVRALineMatcher {
    static func isVoiceAssistantActivationLine(_ line: String) -> Bool {
        let lower = line.lowercased()

        // Ignore `log stream` startup banner and table header lines (which echo the predicate string!).
        if lower.hasPrefix("filtering the log data")
            || lower.hasPrefix("timestamp")
            || lower.contains("composedmessage")
            || lower.contains("eventmessage") {
            return false
        }

        // Only accept actual bluetoothd / bluetoothaudiod log entries.
        guard lower.contains("bluetoothd") || lower.contains("bluetoothaudiod") else {
            return false
        }

        // Ignore explicit deactivation / end-of-voice-command events ("Deactivating Siri" contains "activating siri"!)
        if lower.contains("bvra=0") || lower.contains("bvra: 0") || lower.contains("bvra 0")
            || lower.contains("deactivat") || lower.contains("end voice command") || lower.contains("stop voice") {
            return false
        }

        // Exact macOS 27 `bluetoothd` Default log messages emitted on Nothing Headphone (1) AI button press:
        // "Received 'start voice command' event for device AA:BB:CC:DD:EE:FF"
        // "Received Start Voice Command - Activating Siri for <private>"
        // Note: Do NOT match generic "voice recognition event", because bluetoothd emits it for BOTH start AND end.
        if lower.contains("start voice command") || lower.contains("activating siri") {
            return true
        }
        if lower.contains("at+bvra=1") || lower.contains("bvra=1") || lower.contains("bvra: 1") {
            return true
        }
        if lower.contains("voicerecognition") && (lower.contains("start") || lower.contains("enable") || lower.contains("activate") || lower.contains("1")) {
            return true
        }
        return false
    }
}

enum HeadsetTriggerSource: String, Sendable {
    case nothingRFCOMM = "Nothing NT LINK"
    case bluetoothHFP = "Bluetooth HFP (AT+BVRA)"
    case hidConsumer = "Bluetooth HID"
}

/// Multi-layer Bluetooth Headset AI Assistant Button Monitor designed specifically for
/// Nothing Headphone (1) (RFCOMM `NT LINK` ch 15 + HFP `AT+BVRA=1` + HID Consumer `0xCF`),
/// plus 1-click button learning for any custom Nothing X firmware mapping.
final class HeadsetTriggerMonitor: NSObject, IOBluetoothRFCOMMChannelDelegate, @unchecked Sendable {
    var onTrigger: (@Sendable (HeadsetTriggerSource) -> Void)?
    var onStatusChange: (@Sendable (String) -> Void)?
    var onLearnedCommand: (@Sendable (String, String) -> Void)?

    private let lock = NSLock()
    private var isEnabled: Bool = true
    private var isLearningMode: Bool = false
    private var learnedCommandId: UInt16?
    private var lastTriggerTime: CFAbsoluteTime = 0

    // Layer A: Nothing NT LINK RFCOMM
    private var rfcommChannel: IOBluetoothRFCOMMChannel?
    private var connectedDeviceName: String?
    private var connectNotification: IOBluetoothUserNotification?
    private let frameParser = NothingRFCOMMFrameParser()
    private var reconnectTimer: Timer?

    // Layer B: macOS Unified Log HFP AT+BVRA monitor
    private var logProcess: Process?
    private var logPipe: Pipe?

    // Layer C: Passive HID Consumer Control monitor
    private var hidManager: IOHIDManager?

    func configure(enabled: Bool, learnedCommandHex: String) {
        let parsedLearned = Self.parseHexCommandId(learnedCommandHex)
        lock.lock()
        let wasEnabled = self.isEnabled
        self.isEnabled = enabled
        self.learnedCommandId = parsedLearned
        lock.unlock()

        if enabled && !wasEnabled {
            start()
        } else if !enabled && wasEnabled {
            stop()
        }
    }

    func setLearningMode(_ learning: Bool) {
        lock.lock()
        self.isLearningMode = learning
        lock.unlock()
        if learning {
            SkyHogLogger.info("Headset button learning mode ENABLED — press the AI button on your headphones.")
            // Ensure RFCOMM is connected while learning
            DispatchQueue.main.async { [weak self] in
                self?.connectNothingRFCOMMIfAvailable()
            }
        }
    }

    func start() {
        lock.lock()
        guard isEnabled else {
            lock.unlock()
            onStatusChange?("Выключено")
            return
        }
        lock.unlock()

        DispatchQueue.main.async { [weak self] in
            self?.startBluetoothObserver()
            self?.connectNothingRFCOMMIfAvailable()
            self?.startHIDObserver()
        }
        startBVRALogMonitor()
        emitCurrentStatus()
    }

    func stop() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reconnectTimer?.invalidate()
            self.reconnectTimer = nil
            self.connectNotification?.unregister()
            self.connectNotification = nil
            self.rfcommChannel?.setDelegate(nil)
            self.rfcommChannel?.close()
            self.rfcommChannel = nil
            self.connectedDeviceName = nil
            self.stopHIDObserver()
        }
        stopBVRALogMonitor()
        onStatusChange?("Выключено")
    }

    // MARK: - Layer A: Nothing Headphone (1) `NT LINK` RFCOMM

    private func startBluetoothObserver() {
        if connectNotification == nil {
            connectNotification = IOBluetoothDevice.register(
                forConnectNotifications: self,
                selector: #selector(handleBluetoothDeviceConnected(_:device:))
            )
        }
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.rfcommChannel == nil || !(self.rfcommChannel?.isOpen() ?? false) {
                self.connectNothingRFCOMMIfAvailable()
            }
        }
    }

    @objc private func handleBluetoothDeviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let name = device.name ?? ""
        if Self.isNothingAudioDevice(name: name) {
            SkyHogLogger.info("Bluetooth connected: \(name) — connecting NT LINK RFCOMM...")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.connectNothingRFCOMMIfAvailable()
            }
        }
    }

    private func connectNothingRFCOMMIfAvailable() {
        lock.lock()
        let enabled = isEnabled
        lock.unlock()
        guard enabled else { return }

        if let existing = rfcommChannel, existing.isOpen() {
            emitCurrentStatus()
            return
        }

        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        guard let device = paired.first(where: { $0.isConnected() && Self.isNothingAudioDevice(name: $0.name ?? "") }) else {
            connectedDeviceName = nil
            emitCurrentStatus()
            return
        }

        let deviceName = device.name ?? "Nothing Headphones"
        var channelID: BluetoothRFCOMMChannelID = 15 // Default Nothing NT LINK channel

        if let services = device.services as? [IOBluetoothSDPServiceRecord] {
            for svc in services {
                let svcName = (svc.getServiceName() ?? "").uppercased()
                if svcName.contains("NT LINK") || svcName.contains("NTLINK") {
                    var resolved: BluetoothRFCOMMChannelID = 0
                    if svc.getRFCOMMChannelID(&resolved) == kIOReturnSuccess, resolved > 0 {
                        channelID = resolved
                        break
                    }
                }
            }
        }

        var openedChannel: IOBluetoothRFCOMMChannel?
        let status = device.openRFCOMMChannelAsync(&openedChannel, withChannelID: channelID, delegate: self)
        if status == kIOReturnSuccess, let ch = openedChannel {
            self.rfcommChannel = ch
            self.connectedDeviceName = deviceName
            SkyHogLogger.info("Opening NT LINK RFCOMM ch=\(channelID) on \(deviceName)...")
        } else {
            self.connectedDeviceName = deviceName
            SkyHogLogger.info("NT LINK RFCOMM ch=\(channelID) open returned \(status); HFP BVRA fallback active for \(deviceName).")
            emitCurrentStatus()
        }
    }

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        if error == kIOReturnSuccess {
            SkyHogLogger.info("NT LINK RFCOMM connected cleanly to \(connectedDeviceName ?? "Nothing").")
        } else {
            SkyHogLogger.info("NT LINK RFCOMM open failed (\(error)); relying on Bluetooth HFP AT+BVRA.")
            self.rfcommChannel = nil
        }
        emitCurrentStatus()
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        SkyHogLogger.info("NT LINK RFCOMM closed.")
        self.rfcommChannel = nil
        emitCurrentStatus()
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard dataLength > 0, let dataPointer else { return }
        let chunk = Data(bytes: dataPointer, count: dataLength)
        let frames = frameParser.feed(chunk)

        for frame in frames {
            SkyHogLogger.info("NT LINK RX cmd=\(frame.commandHex) seq=\(frame.sequence) len=\(frame.payload.count) payload=[\(frame.payloadHex)]")

            lock.lock()
            let learning = isLearningMode
            let learnedId = learnedCommandId
            lock.unlock()

            if NothingRFCOMMFrameParser.telemetryCommandIds.contains(frame.commandId) {
                continue
            }

            if learning {
                lock.lock()
                self.isLearningMode = false
                self.learnedCommandId = frame.commandId
                self.lastTriggerTime = CFAbsoluteTimeGetCurrent()
                lock.unlock()
                SkyHogLogger.info("Learned Nothing button command ID: \(frame.commandHex)")
                onLearnedCommand?(frame.commandHex, "Nothing NT LINK (\(frame.commandHex))")
                continue
            }

            if let learnedId {
                if frame.commandId == learnedId {
                    fireDebouncedTrigger(.nothingRFCOMM)
                }
            } else if NothingRFCOMMFrameParser.knownAssistantButtonCommandIds.contains(frame.commandId) {
                fireDebouncedTrigger(.nothingRFCOMM)
            }
        }
    }

    // MARK: - Layer B: macOS Unified Log HFP `AT+BVRA=1` Monitor (0% idle CPU, no sudo needed)

    private func startBVRALogMonitor() {
        stopBVRALogMonitor()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        proc.arguments = [
            "stream",
            "--style", "compact",
            "--predicate",
            "(process == \"bluetoothd\" OR process == \"bluetoothaudiod\") AND (eventMessage CONTAINS[c] \"start voice command\" OR eventMessage CONTAINS[c] \"activating siri\" OR eventMessage CONTAINS[c] \"BVRA\")"
        ]

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        var pendingText = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return }
            pendingText += str
            let lines = pendingText.components(separatedBy: "\n")
            pendingText = lines.last ?? ""

            for line in lines.dropLast() where !line.isEmpty {
                if BluetoothBVRALineMatcher.isVoiceAssistantActivationLine(line) {
                    SkyHogLogger.info("Bluetooth HFP BVRA trigger detected: \(String(line.prefix(160)))")
                    self?.handleBVRATrigger()
                }
            }
        }

        do {
            try proc.run()
            self.logProcess = proc
            self.logPipe = pipe
            SkyHogLogger.info("Bluetooth HFP AT+BVRA log monitor started.")
        } catch {
            SkyHogLogger.error("Failed to start BVRA log monitor: \(error.localizedDescription)")
        }
    }

    private func stopBVRALogMonitor() {
        logPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = logProcess, proc.isRunning {
            proc.terminate()
        }
        logProcess = nil
        logPipe = nil
    }

    private func handleBVRATrigger() {
        lock.lock()
        let learning = isLearningMode
        if learning {
            isLearningMode = false
            // Set cooldown so the 2nd/3rd bluetoothd log lines from the same button press don't trigger recording.
            lastTriggerTime = CFAbsoluteTimeGetCurrent()
        }
        lock.unlock()

        if learning {
            DispatchQueue.main.async { [weak self] in
                self?.dismissSiriIfActive()
            }
            onLearnedCommand?("BVRA", "Bluetooth HFP (AT+BVRA)")
            return
        }

        // If Siri popped up from HFP voice command, dismiss Siri cleanly on MainActor right away and again after 180ms.
        DispatchQueue.main.async { [weak self] in
            self?.dismissSiriIfActive()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            self?.dismissSiriIfActive()
        }
        fireDebouncedTrigger(.bluetoothHFP)
    }

    private func dismissSiriIfActive() {
        let siriBundleIDs = ["com.apple.Siri", "com.apple.siri.launcher", "com.apple.SiriNCService"]
        if NSWorkspace.shared.runningApplications.contains(where: {
            siriBundleIDs.contains($0.bundleIdentifier ?? "") && ($0.isActive || !$0.isHidden)
        }) {
            let injector = InputInjector()
            injector.pressHotkey("escape")
        }
    }

    // MARK: - Layer C: Passive HID Consumer Control (`0x0C / 0xCF` Voice Command)

    private func startHIDObserver() {
        stopHIDObserver()
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let matching: [String: Any] = [
            kIOHIDDeviceUsagePageKey as String: 0x0C // Consumer Control
        ]
        IOHIDManagerSetDeviceMatching(manager, matching as CFDictionary)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterInputValueCallback(manager, { ctx, _, _, value in
            guard let ctx else { return }
            let monitor = Unmanaged<HeadsetTriggerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            let element = IOHIDValueGetElement(value)
            let usagePage = IOHIDElementGetUsagePage(element)
            let usage = IOHIDElementGetUsage(element)
            let intVal = IOHIDValueGetIntegerValue(value)

            // 0x0C / 0xCF = Voice Command (standard Bluetooth/USB assistant button)
            if usagePage == 0x0C && usage == 0xCF && intVal == 1 {
                SkyHogLogger.info("HID Consumer VoiceCommand (0xCF) pressed.")
                monitor.fireDebouncedTrigger(.hidConsumer)
            }
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let res = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if res == kIOReturnSuccess {
            self.hidManager = manager
        } else {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        }
    }

    private func stopHIDObserver() {
        guard let manager = hidManager else { return }
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = nil
    }

    // MARK: - Helpers

    private func fireDebouncedTrigger(_ source: HeadsetTriggerSource) {
        lock.lock()
        guard isEnabled else {
            lock.unlock()
            return
        }
        let now = CFAbsoluteTimeGetCurrent()
        guard (now - lastTriggerTime) >= 1.1 else {
            lock.unlock()
            return
        }
        lastTriggerTime = now
        lock.unlock()

        onTrigger?(source)
    }

    private func emitCurrentStatus() {
        let status: String
        if let name = connectedDeviceName {
            if rfcommChannel?.isOpen() == true {
                status = "\(name) • NT LINK + HFP"
            } else {
                status = "\(name) • HFP (AT+BVRA)"
            }
        } else {
            status = "Ожидание наушников (HFP + NT LINK)"
        }
        onStatusChange?(status)
    }

    static func isNothingAudioDevice(name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("nothing") || lower.contains("cmf") || lower.contains("ear (") || lower.contains("headphone (1)")
    }

    static func parseHexCommandId(_ text: String) -> UInt16? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "0x", with: "")
        guard !cleaned.isEmpty, cleaned != "bvra" else { return nil }
        return UInt16(cleaned, radix: 16)
    }
}
