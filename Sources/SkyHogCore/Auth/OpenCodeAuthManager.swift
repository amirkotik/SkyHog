import Foundation
import Security
import SQLite3

enum OpenCodeAuthError: LocalizedError {
    case notSignedIn
    case cliCredentialNotFound
    case invalidCredentialFormat
    case emptyAPIKey

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Подписка OpenCode Go не подключена. Подключите OpenCode CLI или укажите API-ключ в Настройках."
        case .cliCredentialNotFound:
            return "Не найдена активная сессия OpenCode в ~/.local/share/opencode/opencode.db (выполните `opencode auth login` или введите API-ключ)."
        case .invalidCredentialFormat:
            return "Не удалось прочитать токен OpenCode из локального хранилища CLI."
        case .emptyAPIKey:
            return "Введите корректный API-ключ OpenCode (например, oc_sk_…)."
        }
    }
}

/// Manages OpenCode Go subscription credentials:
/// 1) Auto-import from OpenCode CLI (`~/.local/share/opencode/opencode.db` / `auth.json`)
/// 2) Manual Personal API Key (`oc_sk_...`) stored securely in macOS Keychain
/// 3) Environment variable (`OPENCODE_API_KEY` / `OPENCODE_ZEN_API_KEY`)
actor OpenCodeAuthManager {
    private let service = "com.skyhog.agent"
    private let account = "opencode-go-session"
    private var cachedSession: OpenCodeAuthSession?

    init() {
        self.cachedSession = Self.loadFromKeychainOrFallback(service: "com.skyhog.agent", account: "opencode-go-session")
    }

    func currentSession() -> OpenCodeAuthSession? {
        cachedSession
    }

    /// Loads existing Keychain session or auto-imports from OpenCode CLI / environment variables.
    func loadOrImportSession(autoSyncCLI: Bool = true) -> OpenCodeAuthSession? {
        if let existing = cachedSession, !existing.isExpiringSoon {
            return existing
        }
        if let stored = Self.loadFromKeychainOrFallback(service: service, account: account), !stored.isExpiringSoon {
            cachedSession = stored
            return stored
        }
        if autoSyncCLI, let imported = try? importFromOpenCodeCLI() {
            return imported
        }
        if let envSession = importFromEnvironment() {
            return envSession
        }
        return cachedSession
    }

    /// Returns a valid OpenCode Go session, re-reading `opencode.db` on refresh if imported from CLI.
    func validSession(forceRefresh: Bool = false) async throws -> OpenCodeAuthSession {
        if forceRefresh, let existing = cachedSession, existing.source == .openCodeCLI {
            if let fresh = try? importFromOpenCodeCLI() {
                return fresh
            }
        }
        if let session = cachedSession, !forceRefresh, !session.isExpiringSoon {
            return session
        }
        if let existing = cachedSession, existing.source == .openCodeCLI, let fresh = try? importFromOpenCodeCLI() {
            return fresh
        }
        if let loaded = loadOrImportSession(autoSyncCLI: true) {
            return loaded
        }
        throw OpenCodeAuthError.notSignedIn
    }

    /// Saves a manually entered OpenCode Console Personal API Key (`oc_sk_...`) into macOS Keychain.
    @discardableResult
    func saveAPIKey(_ rawKey: String) throws -> OpenCodeAuthSession {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count >= 8 else {
            throw OpenCodeAuthError.emptyAPIKey
        }
        let session = OpenCodeAuthSession(
            accessToken: trimmed,
            refreshToken: nil,
            accountId: nil,
            orgId: nil,
            orgName: "Personal Key",
            email: nil,
            serverURL: "https://opencode.ai/console",
            expiresAt: nil,
            lastRefresh: Date(),
            source: .apiKey
        )
        try saveToKeychainOrFallback(session)
        cachedSession = session
        SkyHogLogger.info("OpenCode Go API key saved securely to Keychain.")
        return session
    }

    /// Imports active OpenCode subscription credentials from `~/.local/share/opencode/opencode.db` (or legacy `auth.json`).
    @discardableResult
    func importFromOpenCodeCLI() throws -> OpenCodeAuthSession {
        if let session = try? Self.readSessionFromSQLiteDB() {
            try? saveToKeychainOrFallback(session)
            cachedSession = session
            SkyHogLogger.info("Imported OpenCode Go session from OpenCode CLI database.")
            return session
        }
        if let session = try? Self.readSessionFromLegacyAuthJSON() {
            try? saveToKeychainOrFallback(session)
            cachedSession = session
            SkyHogLogger.info("Imported OpenCode Go session from ~/.local/share/opencode/auth.json.")
            return session
        }
        throw OpenCodeAuthError.cliCredentialNotFound
    }

    func signOut() {
        cachedSession = nil
        deleteFromKeychainAndFallback()
        SkyHogLogger.info("Signed out from OpenCode Go.")
    }

    // MARK: - OpenCode CLI Readers (Read-Only)

    private static func readSessionFromSQLiteDB() throws -> OpenCodeAuthSession {
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/opencode.db")
        guard FileManager.default.fileExists(atPath: dbURL.path) else {
            throw OpenCodeAuthError.cliCredentialNotFound
        }

        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(dbURL.path, &db, flags, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw OpenCodeAuthError.cliCredentialNotFound
        }
        defer { sqlite3_close(db) }

        let sql = """
        SELECT value FROM credential
        WHERE (integration_id = 'opencode' OR integration_id = 'opencode-go')
          AND (active = 1 OR active IS NULL)
        ORDER BY active DESC, time_updated DESC
        LIMIT 1;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw OpenCodeAuthError.invalidCredentialFormat
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cText = sqlite3_column_text(stmt, 0) else {
            throw OpenCodeAuthError.cliCredentialNotFound
        }

        let rawValue = String(cString: cText)
        return try parseCredentialValue(rawValue, source: .openCodeCLI)
    }

    private static func readSessionFromLegacyAuthJSON() throws -> OpenCodeAuthSession {
        let authURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/auth.json")
        guard let data = try? Data(contentsOf: authURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OpenCodeAuthError.cliCredentialNotFound
        }
        let entry = (root["opencode-go"] as? [String: Any])
            ?? (root["opencode"] as? [String: Any])
        guard let entry,
              let jsonData = try? JSONSerialization.data(withJSONObject: entry),
              let rawString = String(data: jsonData, encoding: .utf8) else {
            throw OpenCodeAuthError.cliCredentialNotFound
        }
        return try parseCredentialValue(rawString, source: .openCodeCLI)
    }

    static func parseCredentialValue(_ raw: String, source: OpenCodeAuthSource) throws -> OpenCodeAuthSession {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw OpenCodeAuthError.invalidCredentialFormat }

        if let data = trimmed.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            let access = (json["access"] as? String)
                ?? (json["key"] as? String)
                ?? (json["apiKey"] as? String)
                ?? (json["token"] as? String)
                ?? ""
            guard !access.isEmpty else { throw OpenCodeAuthError.invalidCredentialFormat }

            let refresh = json["refresh"] as? String
            let meta = json["metadata"] as? [String: Any]
            let server = (meta?["server"] as? String) ?? "https://opencode.ai/console"
            let accountId = meta?["accountID"] as? String
            let orgId = meta?["orgID"] as? String
            let orgName = meta?["orgName"] as? String
            let email = meta?["email"] as? String

            var expiresAt: Date? = nil
            if let expNum = json["expires"] as? Double {
                // OpenCode stores epoch milliseconds (e.g. 1799070000000)
                let seconds = expNum > 10_000_000_000 ? expNum / 1000.0 : expNum
                expiresAt = Date(timeIntervalSince1970: seconds)
            } else if let expInt = json["expires"] as? Int64 {
                let seconds = expInt > 10_000_000_000 ? Double(expInt) / 1000.0 : Double(expInt)
                expiresAt = Date(timeIntervalSince1970: seconds)
            }

            return OpenCodeAuthSession(
                accessToken: access,
                refreshToken: refresh,
                accountId: accountId,
                orgId: orgId,
                orgName: orgName,
                email: email,
                serverURL: server,
                expiresAt: expiresAt,
                lastRefresh: Date(),
                source: source
            )
        }

        // Plain API key string
        return OpenCodeAuthSession(
            accessToken: trimmed,
            refreshToken: nil,
            accountId: nil,
            orgId: nil,
            orgName: nil,
            email: nil,
            serverURL: "https://opencode.ai/console",
            expiresAt: nil,
            lastRefresh: Date(),
            source: source
        )
    }

    private func importFromEnvironment() -> OpenCodeAuthSession? {
        let env = ProcessInfo.processInfo.environment
        let key = (env["OPENCODE_API_KEY"] ?? env["OPENCODE_ZEN_API_KEY"] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        let session = OpenCodeAuthSession(
            accessToken: key,
            refreshToken: nil,
            accountId: nil,
            orgId: nil,
            orgName: "ENV",
            email: nil,
            serverURL: "https://opencode.ai/console",
            expiresAt: nil,
            lastRefresh: Date(),
            source: .environment
        )
        cachedSession = session
        return session
    }

    // MARK: - Keychain + Private 0600 Fallback

    private static var fallbackURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("opencode_session.json")
    }

    private func saveToKeychainOrFallback(_ session: OpenCodeAuthSession) throws {
        let data = try JSONEncoder().encode(session)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status != errSecSuccess {
            let dir = Self.fallbackURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: Self.fallbackURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.fallbackURL.path)
        } else {
            try? FileManager.default.removeItem(at: Self.fallbackURL)
        }
    }

    private static func loadFromKeychainOrFallback(service: String, account: String) -> OpenCodeAuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data,
           let decoded = try? JSONDecoder().decode(OpenCodeAuthSession.self, from: data) {
            return decoded
        }
        if let data = try? Data(contentsOf: fallbackURL),
           let decoded = try? JSONDecoder().decode(OpenCodeAuthSession.self, from: data) {
            return decoded
        }
        return nil
    }

    private func deleteFromKeychainAndFallback() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        try? FileManager.default.removeItem(at: Self.fallbackURL)
    }
}
