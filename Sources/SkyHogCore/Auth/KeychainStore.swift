import Foundation
import Security

final class KeychainStore: Sendable {
    private let service: String
    private let account: String

    init(service: String = "com.skyhog.agent", account: String = "chatgpt-oauth-session") {
        self.service = service
        self.account = account
    }

    func saveSession(_ session: CodexAuthSession) throws {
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
            // Fallback to private 0600 file inside Application Support if Keychain denies ad-hoc builds.
            try saveFallbackFile(data)
        } else {
            removeFallbackFile()
        }
    }

    func loadSession() -> CodexAuthSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data,
           let decoded = try? JSONDecoder().decode(CodexAuthSession.self, from: data) {
            return decoded
        }

        if let fallbackData = loadFallbackFile(),
           let decoded = try? JSONDecoder().decode(CodexAuthSession.self, from: fallbackData) {
            return decoded
        }
        return nil
    }

    func deleteSession() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        removeFallbackFile()
    }

    // MARK: - Private Fallback (0600)

    private var fallbackURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private func saveFallbackFile(_ data: Data) throws {
        let dir = fallbackURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: fallbackURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fallbackURL.path)
    }

    private func loadFallbackFile() -> Data? {
        try? Data(contentsOf: fallbackURL)
    }

    private func removeFallbackFile() {
        try? FileManager.default.removeItem(at: fallbackURL)
    }
}
