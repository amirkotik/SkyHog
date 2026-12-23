import AppKit
import Foundation

/// Layer 0 native macOS fast-path tools (zero screenshots needed for app launch, URLs, AppleScript, Shortcuts, Shell, Clipboard).
final class NativeActions: Sendable {
    func openApp(nameOrBundleId: String) async -> (success: Bool, message: String) {
        let trimmed = nameOrBundleId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, "Не указано имя приложения.")
        }

        // 1. Try by exact bundle identifier first
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: trimmed) {
            return await launchApplication(at: appURL, displayName: trimmed)
        }

        // 2. Check running apps case-insensitively
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.localizedName ?? "").localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            let activated = running.activate(options: [.activateAllWindows])
            await waitUntilFrontmost(nameHint: running.localizedName ?? trimmed, bundleId: running.bundleIdentifier)
            return (activated, activated ? "Активировано окно \(running.localizedName ?? trimmed)." : "Не удалось активировать \(trimmed).")
        }

        // 3. Search /Applications, /System/Applications, ~/Applications (exact + fuzzy Cyrillic<->Latin match)
        let allApps = Self.discoverInstalledAppURLs()
        if let exact = allApps.first(where: {
            $0.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return await launchApplication(at: exact, displayName: exact.deletingPathExtension().lastPathComponent)
        }

        if let fuzzyURL = Self.fuzzyMatchAppURL(query: trimmed, in: allApps) {
            let resolvedName = fuzzyURL.deletingPathExtension().lastPathComponent
            SkyHogLogger.info("Fuzzy app match: '\(trimmed)' -> '\(resolvedName)'")
            return await launchApplication(at: fuzzyURL, displayName: resolvedName)
        }

        // 4. Fallback to `/usr/bin/open -a`
        let res = await runProcess(executable: "/usr/bin/open", arguments: ["-a", trimmed], timeoutSeconds: 8)
        if res.exitCode == 0 {
            await waitUntilFrontmost(nameHint: trimmed, bundleId: nil)
            return (true, "Открыто приложение \(trimmed).")
        }

        // 5. CLI binary fallback (e.g. `opencode`, `codex`, `btop`) -> open cleanly in Terminal!
        if let cliPath = Self.resolveCLIBinary(named: trimmed) {
            let escaped = cliPath.replacingOccurrences(of: "\"", with: "\\\"")
            let script = """
            tell application "Terminal"
                activate
                do script "\(escaped)"
            end tell
            """
            let osRes = await runAppleScript(script)
            await waitUntilFrontmost(nameHint: "Terminal", bundleId: "com.apple.Terminal")
            return (osRes.success, osRes.success ? "Запущено \(trimmed) в Terminal." : osRes.message)
        }

        return (false, "Не удалось открыть приложение или CLI «\(trimmed)»: \(res.stderr)")
    }

    // MARK: - Installed App Discovery & Cyrillic<->Latin Fuzzy Resolver

    static func discoverInstalledAppURLs() -> [URL] {
        let dirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            "\(NSHomeDirectory())/Applications"
        ]
        var urls: [URL] = []
        let fm = FileManager.default
        for dir in dirs {
            guard let entries = try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: dir),
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                urls.append(entry)
            }
        }
        return urls
    }

    static func discoverInstalledAppNames() -> [String] {
        discoverInstalledAppURLs()
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted()
    }

    static func fuzzyMatchAppURL(query: String, in appURLs: [URL]) -> URL? {
        let normalizedQuery = normalizePhoneticLatin(query)
        guard normalizedQuery.count >= 3 else { return nil }

        var bestURL: URL?
        var bestScore: Double = 0.0

        for url in appURLs {
            let name = url.deletingPathExtension().lastPathComponent
            let normName = normalizePhoneticLatin(name)
            guard !normName.isEmpty else { continue }

            if normName == normalizedQuery {
                return url
            }
            if normName.contains(normalizedQuery) || normalizedQuery.contains(normName) {
                let coverage = Double(min(normName.count, normalizedQuery.count)) / Double(max(normName.count, normalizedQuery.count))
                let score = 0.72 + 0.25 * coverage
                if score > bestScore {
                    bestScore = score
                    bestURL = url
                }
                continue
            }

            let dist = levenshtein(normalizedQuery, normName)
            let maxLen = max(normalizedQuery.count, normName.count)
            let similarity = 1.0 - Double(dist) / Double(maxLen)
            if similarity >= 0.68 && similarity > bestScore {
                bestScore = similarity
                bestURL = url
            }
        }
        return bestURL
    }

    static func normalizePhoneticLatin(_ input: String) -> String {
        let map: [Character: String] = [
            "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e",
            "ж": "zh", "з": "z", "и": "i", "й": "i", "к": "k", "л": "l", "м": "m",
            "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u",
            "ф": "f", "х": "h", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "sh",
            "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya"
        ]
        var latin = ""
        for ch in input.lowercased() {
            if let mapped = map[ch] {
                latin += mapped
            } else if ch.isASCII && (ch.isLetter || ch.isNumber) {
                latin.append(ch)
            }
        }
        // Phonetic unification so "amfetamin" <-> "amphetamine", "khrom" <-> "chrome"
        return latin
            .replacingOccurrences(of: "ph", with: "f")
            .replacingOccurrences(of: "ck", with: "k")
            .replacingOccurrences(of: "c", with: "k")
            .replacingOccurrences(of: "w", with: "v")
            .replacingOccurrences(of: "y", with: "i")
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }

        var prev = Array(0...bChars.count)
        var curr = [Int](repeating: 0, count: bChars.count + 1)
        for i in 1...aChars.count {
            curr[0] = i
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }

    private static func resolveCLIBinary(named rawName: String) -> String? {
        let candidate = normalizePhoneticLatin(rawName)
        let searchBins = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.opencode/bin",
            "\(NSHomeDirectory())/.local/bin"
        ]
        let fm = FileManager.default
        // Check exact lowercase first (e.g. "opencode", "codex")
        let exactName = rawName.lowercased().replacingOccurrences(of: " ", with: "")
        for dir in searchBins {
            let full = "\(dir)/\(exactName)"
            if fm.isExecutableFile(atPath: full) {
                return full
            }
        }
        // Check phonetic match against executables in homebrew/local bins (e.g. "опен код" -> "opencode")
        for dir in searchBins {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items {
                let norm = normalizePhoneticLatin(item)
                if norm == candidate {
                    let full = "\(dir)/\(item)"
                    if fm.isExecutableFile(atPath: full) {
                        return full
                    }
                }
            }
        }
        return nil
    }

    private func launchApplication(at url: URL, displayName: String) async -> (Bool, String) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        do {
            let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            await waitUntilFrontmost(nameHint: app.localizedName ?? displayName, bundleId: app.bundleIdentifier)
            return (true, "Открыто приложение \(displayName).")
        } catch {
            return (false, "Ошибка запуска \(displayName): \(error.localizedDescription)")
        }
    }

    /// Waits briskly (up to 1.8s, polling every 80ms) until the launched/activated app is actually frontmost,
    /// so the automatic follow-up screenshot captures the real new window instead of the previous app.
    private func waitUntilFrontmost(nameHint: String, bundleId: String?) async {
        let lowerHint = nameHint.lowercased()
        for _ in 0..<22 {
            if let front = NSWorkspace.shared.frontmostApplication {
                if let bundleId, front.bundleIdentifier == bundleId {
                    try? await Task.sleep(for: .milliseconds(120))
                    return
                }
                if let name = front.localizedName?.lowercased(),
                   name == lowerHint || name.contains(lowerHint) || lowerHint.contains(name) {
                    try? await Task.sleep(for: .milliseconds(120))
                    return
                }
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    func openURL(_ urlString: String, appName: String? = nil) async -> (success: Bool, message: String) {
        let normalized: String
        if urlString.contains("://") {
            normalized = urlString
        } else {
            normalized = "https://\(urlString)"
        }

        guard let url = URL(string: normalized) else {
            return (false, "Некорректный URL: \(urlString)")
        }

        if let appName, !appName.isEmpty {
            let res = await runProcess(executable: "/usr/bin/open", arguments: ["-a", appName, url.absoluteString], timeoutSeconds: 8)
            return (res.exitCode == 0, res.exitCode == 0 ? "Открыта ссылка \(url.absoluteString) в \(appName)." : res.stderr)
        }

        let opened = NSWorkspace.shared.open(url)
        return (opened, opened ? "Открыта ссылка \(url.absoluteString)." : "Не удалось открыть ссылку \(url.absoluteString).")
    }

    func runAppleScript(_ script: String) async -> (success: Bool, message: String) {
        let res = await runProcess(
            executable: "/usr/bin/osascript",
            arguments: ["-e", script],
            timeoutSeconds: 20
        )
        if res.exitCode == 0 {
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, out.isEmpty ? "AppleScript выполнен успешно." : out)
        }
        return (false, "Ошибка AppleScript: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    func runShell(command: String, cwd: String? = nil, timeoutSeconds: Double = 20) async -> (success: Bool, message: String) {
        let res = await runProcess(
            executable: "/bin/zsh",
            arguments: ["-lc", command],
            cwd: cwd,
            timeoutSeconds: timeoutSeconds
        )

        var parts: [String] = []
        if !res.stdout.isEmpty { parts.append(res.stdout) }
        if !res.stderr.isEmpty { parts.append("stderr: \(res.stderr)") }
        let combined = parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let clipped = combined.count > 3500 ? String(combined.prefix(3500)) + "\n…[вывод обрезан]" : combined

        if res.exitCode == 0 {
            return (true, clipped.isEmpty ? "Команда выполнена (код 0)." : clipped)
        }
        return (false, "Код выхода \(res.exitCode)\n\(clipped)")
    }

    func readClipboard() -> String {
        let str = NSPasteboard.general.string(forType: .string) ?? ""
        if str.count > 3500 {
            return String(str.prefix(3500)) + "\n…[буфер обрезан]"
        }
        return str
    }

    func writeClipboard(_ text: String) -> (success: Bool, message: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.setString(text, forType: .string)
        return (ok, ok ? "Скопировано в буфер обмена (\(text.count) симв.)." : "Не удалось записать в буфер обмена.")
    }

    func runShortcut(name: String, input: String? = nil) async -> (success: Bool, message: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return (false, "Не указано имя быстрой команды (Shortcut).")
        }
        var args = ["run", trimmed]
        var tempInputURL: URL?
        if let input, !input.isEmpty {
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("skyhog-shortcut-\(UUID().uuidString).txt")
            if (try? input.write(to: tmp, atomically: true, encoding: .utf8)) != nil {
                tempInputURL = tmp
                args += ["--input-path", tmp.path]
            }
        }
        defer {
            if let tempInputURL { try? FileManager.default.removeItem(at: tempInputURL) }
        }
        let res = await runProcess(executable: "/usr/bin/shortcuts", arguments: args, timeoutSeconds: 25)
        if res.exitCode == 0 {
            let out = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            return (true, out.isEmpty ? "Быстрая команда «\(trimmed)» выполнена." : out)
        }
        return (false, "Ошибка Shortcut «\(trimmed)»: \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    func systemContextSummary() -> String {
        let front = NSWorkspace.shared.frontmostApplication
        let appName = front?.localizedName ?? "Unknown"
        let bundleId = front?.bundleIdentifier ?? ""
        let geom = CoordinateMapper.activeDisplayGeometry(maxImageDimension: 1280)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"

        return "macOS | \(formatter.string(from: Date())) | Active app: \(appName) (\(bundleId)) | Screen: \(Int(geom.imageSize.width))x\(Int(geom.imageSize.height))"
    }

    // MARK: - Subprocess Helper with Timeout

    private struct ProcessResult {
        let exitCode: Int32
        let stdout: String
        let stderr: String
    }

    private func runProcess(
        executable: String,
        arguments: [String],
        cwd: String? = nil,
        timeoutSeconds: Double
    ) async -> ProcessResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: executable)
                proc.arguments = arguments
                if let cwd, !cwd.isEmpty {
                    proc.currentDirectoryURL = URL(fileURLWithPath: (cwd as NSString).expandingTildeInPath)
                }

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription))
                    return
                }

                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    if proc.isRunning {
                        proc.terminate()
                    }
                }
                timer.resume()

                proc.waitUntilExit()
                timer.cancel()

                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: ProcessResult(
                    exitCode: proc.terminationStatus,
                    stdout: String(data: outData, encoding: .utf8) ?? "",
                    stderr: String(data: errData, encoding: .utf8) ?? ""
                ))
            }
        }
    }
}
