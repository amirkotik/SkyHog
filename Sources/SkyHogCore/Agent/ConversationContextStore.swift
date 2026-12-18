import Foundation

/// Compact record of a single executed tool step stored inside multi-turn conversation memory.
struct ConversationActionNote: Codable, Equatable, Sendable {
    let tool: String
    let title: String
    let resultSnippet: String
    let succeeded: Bool
}

/// One completed voice/text interaction turn kept in multi-turn memory so follow-up commands
/// ("теперь переведи это", "выбери второй вариант", "скопируй туда же", "открой тот сайт") work naturally.
struct ConversationTurn: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let userPrompt: String
    let actions: [ConversationActionNote]
    let assistantAnswer: String
    let frontmostAppAfter: String?
    let outcome: TaskOutcome

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        userPrompt: String,
        actions: [ConversationActionNote],
        assistantAnswer: String,
        frontmostAppAfter: String?,
        outcome: TaskOutcome
    ) {
        self.id = id
        self.timestamp = timestamp
        self.userPrompt = userPrompt
        self.actions = actions
        self.assistantAnswer = assistantAnswer
        self.frontmostAppAfter = frontmostAppAfter
        self.outcome = outcome
    }

    /// Formats this turn into a concise, high-signal assistant message suitable for multi-turn `codex/responses` input.
    func toAssistantMemoryText(maxChars: Int = 1400) -> String {
        var lines: [String] = []

        if !actions.isEmpty {
            let formattedActions = actions.suffix(8).map { note -> String in
                let mark = note.succeeded ? "ok" : "fail"
                if note.resultSnippet.isEmpty {
                    return "\(note.tool)(\(note.title)) [\(mark)]"
                }
                return "\(note.tool)(\(note.title)) [\(mark)] -> \(note.resultSnippet)"
            }
            lines.append("Executed steps:\n- " + formattedActions.joined(separator: "\n- "))
        }

        if let app = frontmostAppAfter, !app.isEmpty {
            lines.append("Active app after turn: \(app)")
        }

        let trimmedAnswer = assistantAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAnswer.isEmpty {
            lines.append(trimmedAnswer)
        } else if outcome == .succeeded {
            lines.append("Выполнено.")
        } else if outcome == .failed {
            lines.append("Задача завершилась с ошибкой.")
        }

        let combined = lines.joined(separator: "\n")
        if combined.count <= maxChars {
            return combined
        }
        return String(combined.prefix(maxChars - 1)) + "…"
    }
}

/// Detects explicit short voice/text commands asking to start a fresh conversation context.
enum ConversationContextResetMatcher {
    private static let exactResetPhrases: Set<String> = [
        "новый диалог",
        "новый чат",
        "сбрось контекст",
        "сбросить контекст",
        "очисти контекст",
        "очистить контекст",
        "забудь контекст",
        "забудь всё",
        "забудь все",
        "начни сначала",
        "начать сначала",
        "чистый контекст",
        "new chat",
        "new conversation",
        "reset context",
        "clear context",
        "forget context"
    ]

    static func isResetCommand(_ rawPrompt: String) -> Bool {
        let cleaned = rawPrompt
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !cleaned.isEmpty, cleaned.count <= 40 else { return false }
        return exactResetPhrases.contains(cleaned)
    }
}

/// Persists multi-turn dialogue context between requests (both in-memory and optionally on disk),
/// emitting real alternating `user` / `assistant` `CodexInputItem` messages without stale screenshots.
final class ConversationContextStore: @unchecked Sendable {
    private let lock = NSLock()
    private var turns: [ConversationTurn] = []
    private let storageURL: URL

    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser
            self.storageURL = appSupport
                .appendingPathComponent("SkyHog", isDirectory: true)
                .appendingPathComponent("conversation_context.json")
        }
    }

    var turnCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return turns.count
    }

    var allTurns: [ConversationTurn] {
        lock.lock()
        defer { lock.unlock() }
        return turns
    }

    var latestPromptPreview: String {
        lock.lock()
        defer { lock.unlock() }
        return turns.last?.userPrompt ?? ""
    }

    func append(_ turn: ConversationTurn, maxTurns: Int, persistToDisk: Bool) {
        lock.lock()
        turns.append(turn)
        let cap = max(1, maxTurns)
        if turns.count > cap {
            turns = Array(turns.suffix(cap))
        }
        let snapshot = turns
        lock.unlock()

        if persistToDisk {
            save(snapshot)
        }
    }

    func clear(removeDiskFile: Bool = true) {
        lock.lock()
        turns.removeAll()
        lock.unlock()

        if removeDiskFile {
            try? FileManager.default.removeItem(at: storageURL)
        }
    }

    func loadFromDisk(maxTurns: Int) {
        guard let data = try? Data(contentsOf: storageURL),
              let decoded = try? JSONDecoder().decode([ConversationTurn].self, from: data) else {
            return
        }
        let cap = max(1, maxTurns)
        lock.lock()
        turns = Array(decoded.suffix(cap))
        lock.unlock()
    }

    /// Converts remembered prior turns into real alternating `user` / `assistant` `CodexInputItem` messages,
    /// enforcing both `maxTurns` and a total character budget so token usage stays fast and crisp.
    func buildPriorCodexItems(maxTurns: Int, maxTotalChars: Int = 14_000) -> [CodexInputItem] {
        lock.lock()
        let recent = Array(turns.suffix(max(0, maxTurns)))
        lock.unlock()

        guard !recent.isEmpty else { return [] }

        var selectedPairs: [(user: String, assistant: String)] = []
        var usedChars = 0

        // Walk newest -> oldest so we always keep the most recent turns within the character budget.
        for turn in recent.reversed() {
            let userText = turn.userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !userText.isEmpty else { continue }
            let assistantText = turn.toAssistantMemoryText()
            let pairCost = userText.count + assistantText.count
            if !selectedPairs.isEmpty && (usedChars + pairCost) > maxTotalChars {
                break
            }
            selectedPairs.append((user: userText, assistant: assistantText))
            usedChars += pairCost
        }

        var items: [CodexInputItem] = []
        for pair in selectedPairs.reversed() {
            items.append(.userMessage([.inputText(pair.user)]))
            items.append(.assistantMessage(pair.assistant))
        }
        return items
    }

    /// Strips bulky Accessibility element dumps and verbose wrappers from tool outputs so only high-signal facts remain in memory.
    static func compactToolOutput(_ raw: String, maxChars: Int = 220) -> String {
        var text = raw
        // Cut off appended live UI snapshots ("[Updated screen ...]" or "UI elements:" or "#1 [AX...")
        let cutMarkers = [
            "\n\nUpdated screen",
            "\nUpdated screen",
            "\n\nCurrent screen",
            "\nActive app:",
            "\n#1 [",
            "\n[Screen unchanged"
        ]
        for marker in cutMarkers {
            if let range = text.range(of: marker) {
                text = String(text[..<range.lowerBound])
            }
        }

        text = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    private func save(_ snapshot: [ConversationTurn]) {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }
}
