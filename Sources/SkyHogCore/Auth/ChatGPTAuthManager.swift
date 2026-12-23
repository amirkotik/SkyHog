import AppKit
import CryptoKit
import Foundation
import Network

enum ChatGPTAuthError: LocalizedError {
    case notSignedIn
    case codexAuthNotFound
    case invalidCodexAuthFormat
    case callbackServerFailed(String)
    case oauthCancelled
    case oauthStateMismatch
    case tokenExchangeFailed(String)
    case refreshFailed(String)

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Аккаунт ChatGPT Plus не подключён. Войдите в настройках SkyHog."
        case .codexAuthNotFound:
            return "Файл ~/.codex/auth.json не найден. Выполните вход через Sign in with ChatGPT."
        case .invalidCodexAuthFormat:
            return "Не удалось прочитать токены из ~/.codex/auth.json."
        case .callbackServerFailed(let reason):
            return "Не удалось запустить локальный OAuth-сервер на порту 1455: \(reason)"
        case .oauthCancelled:
            return "Авторизация ChatGPT была отменена."
        case .oauthStateMismatch:
            return "Ошибка безопасности OAuth (несовпадение state)."
        case .tokenExchangeFailed(let detail):
            return "Ошибка обмена кода авторизации: \(detail)"
        case .refreshFailed(let detail):
            return "Не удалось обновить токен ChatGPT: \(detail)"
        }
    }
}

struct JWTClaims: Equatable, Sendable {
    let email: String?
    let accountId: String?
    let planType: String?
    let expiresAt: Date?
}

enum JWTInspector {
    static func parseClaims(from jwt: String) -> JWTClaims {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else {
            return JWTClaims(email: nil, accountId: nil, planType: nil, expiresAt: nil)
        }

        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }

        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return JWTClaims(email: nil, accountId: nil, planType: nil, expiresAt: nil)
        }

        let email = json["email"] as? String
        let exp = (json["exp"] as? TimeInterval).map { Date(timeIntervalSince1970: $0) }
        let authObj = json["https://api.openai.com/auth"] as? [String: Any]
        let accountId = (authObj?["chatgpt_account_id"] as? String)
            ?? (json["chatgpt_account_id"] as? String)
        let planType = (authObj?["chatgpt_plan_type"] as? String)
            ?? (json["chatgpt_plan_type"] as? String)

        return JWTClaims(
            email: email,
            accountId: accountId,
            planType: planType,
            expiresAt: exp
        )
    }
}

actor ChatGPTAuthManager {
    static let defaultIssuer = "https://auth.openai.com"
    static let defaultClientId = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let redirectPort: UInt16 = 1455
    static let redirectURI = "http://localhost:1455/auth/callback"

    private let keychain: KeychainStore
    private var cachedSession: CodexAuthSession?
    private var activeRefreshTask: Task<CodexAuthSession, Error>?

    init(keychain: KeychainStore = KeychainStore()) {
        self.keychain = keychain
        self.cachedSession = keychain.loadSession()
    }

    func currentSession() -> CodexAuthSession? {
        cachedSession
    }

    /// Loads session from Keychain or imports from ~/.codex/auth.json if autoSync is enabled.
    func loadOrImportSession(autoSyncCodex: Bool) -> CodexAuthSession? {
        if let existing = cachedSession {
            return existing
        }
        if let stored = keychain.loadSession() {
            cachedSession = stored
            return stored
        }
        if autoSyncCodex, let imported = try? importFromCodexCLI() {
            return imported
        }
        return nil
    }

    @discardableResult
    func importFromCodexCLI() throws -> CodexAuthSession {
        let authURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("auth.json")

        guard FileManager.default.fileExists(atPath: authURL.path) else {
            throw ChatGPTAuthError.codexAuthNotFound
        }

        let data = try Data(contentsOf: authURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let accessToken = tokens["access_token"] as? String,
              let refreshToken = tokens["refresh_token"] as? String,
              !accessToken.isEmpty else {
            throw ChatGPTAuthError.invalidCodexAuthFormat
        }

        let idToken = tokens["id_token"] as? String
        let provenance = tokens["oauth_provenance"] as? [String: Any]
        let issuer = (provenance?["issuer"] as? String) ?? Self.defaultIssuer
        let clientId = (provenance?["client_id"] as? String) ?? Self.defaultClientId

        let accessClaims = JWTInspector.parseClaims(from: accessToken)
        let idClaims = idToken.map { JWTInspector.parseClaims(from: $0) }

        let accountId = (tokens["account_id"] as? String)
            ?? accessClaims.accountId
            ?? idClaims?.accountId
            ?? ""

        let lastRefreshStr = root["last_refresh"] as? String
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let lastRefresh = lastRefreshStr.flatMap { iso.date(from: $0) }
            ?? lastRefreshStr.flatMap { ISO8601DateFormatter().date(from: $0) }
            ?? Date()

        let session = CodexAuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            accountId: accountId,
            issuer: issuer,
            clientId: clientId,
            email: idClaims?.email ?? accessClaims.email,
            planType: accessClaims.planType ?? idClaims?.planType,
            expiresAt: accessClaims.expiresAt,
            lastRefresh: lastRefresh,
            source: .codexCLI
        )

        cachedSession = session
        try? keychain.saveSession(session)
        return session
    }

    func signOut() {
        cachedSession = nil
        keychain.deleteSession()
    }

    /// Returns a guaranteed-fresh valid session, refreshing automatically if expiring soon or forced.
    func validSession(forceRefresh: Bool = false) async throws -> CodexAuthSession {
        guard let session = cachedSession ?? keychain.loadSession() else {
            throw ChatGPTAuthError.notSignedIn
        }
        cachedSession = session

        if !forceRefresh && !session.isExpiringSoon {
            return session
        }

        if let existingTask = activeRefreshTask {
            return try await existingTask.value
        }

        let task = Task<CodexAuthSession, Error> {
            defer { self.clearRefreshTask() }
            return try await self.performTokenRefresh(for: session)
        }
        activeRefreshTask = task
        return try await task.value
    }

    private func clearRefreshTask() {
        activeRefreshTask = nil
    }

    // MARK: - OAuth 2.0 + PKCE Interactive Sign-In

    func signInWithChatGPT() async throws -> CodexAuthSession {
        let codeVerifier = Self.generateRandomBase64URL(byteCount: 32)
        let codeChallenge = Self.sha256Base64URL(codeVerifier)
        let expectedState = Self.generateRandomBase64URL(byteCount: 24)

        var components = URLComponents(string: "\(Self.defaultIssuer)/oauth/authorize")!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: Self.defaultClientId),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "scope", value: "openid profile email offline_access"),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "state", value: expectedState)
        ]

        guard let authURL = components.url else {
            throw ChatGPTAuthError.tokenExchangeFailed("Некорректный URL авторизации")
        }

        let callbackServer = OAuthLoopbackServer(port: Self.redirectPort)
        let callbackResult = try await callbackServer.awaitCallback {
            _ = await MainActor.run {
                NSWorkspace.shared.open(authURL)
            }
        }

        guard callbackResult.state == expectedState else {
            throw ChatGPTAuthError.oauthStateMismatch
        }

        let session = try await exchangeAuthorizationCode(
            code: callbackResult.code,
            codeVerifier: codeVerifier
        )
        cachedSession = session
        try? keychain.saveSession(session)
        return session
    }

    private func exchangeAuthorizationCode(code: String, codeVerifier: String) async throws -> CodexAuthSession {
        guard let url = URL(string: "\(Self.defaultIssuer)/oauth/token") else {
            throw ChatGPTAuthError.tokenExchangeFailed("Bad token URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: Self.redirectURI),
            URLQueryItem(name: "client_id", value: Self.defaultClientId),
            URLQueryItem(name: "code_verifier", value: codeVerifier)
        ]
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw ChatGPTAuthError.tokenExchangeFailed(String(body.prefix(240)))
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              let refreshToken = json["refresh_token"] as? String else {
            throw ChatGPTAuthError.tokenExchangeFailed("Отсутствуют токены в ответе")
        }

        let idToken = json["id_token"] as? String
        let accessClaims = JWTInspector.parseClaims(from: accessToken)
        let idClaims = idToken.map { JWTInspector.parseClaims(from: $0) }
        let expiresIn = json["expires_in"] as? TimeInterval
        let expiresAt = accessClaims.expiresAt ?? expiresIn.map { Date().addingTimeInterval($0) }

        return CodexAuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: idToken,
            accountId: accessClaims.accountId ?? idClaims?.accountId ?? "",
            issuer: Self.defaultIssuer,
            clientId: Self.defaultClientId,
            email: idClaims?.email ?? accessClaims.email,
            planType: accessClaims.planType ?? idClaims?.planType,
            expiresAt: expiresAt,
            lastRefresh: Date(),
            source: .oauth
        )
    }

    private func performTokenRefresh(for session: CodexAuthSession) async throws -> CodexAuthSession {
        let issuer = session.issuer.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(issuer)/oauth/token") else {
            throw ChatGPTAuthError.refreshFailed("Некорректный issuer URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let payload: [String: Any] = [
            "grant_type": "refresh_token",
            "refresh_token": session.refreshToken,
            "client_id": session.clientId,
            "scope": "openid profile email"
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            // If codex CLI already refreshed ~/.codex/auth.json on disk, pick it up automatically.
            if session.source == .codexCLI, let reimported = try? importFromCodexCLI(),
               reimported.accessToken != session.accessToken {
                return reimported
            }
            let body = String(data: data, encoding: .utf8) ?? "HTTP error"
            throw ChatGPTAuthError.refreshFailed(String(body.prefix(240)))
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = json["access_token"] as? String else {
            throw ChatGPTAuthError.refreshFailed("Нет access_token в ответе")
        }

        let newRefresh = (json["refresh_token"] as? String) ?? session.refreshToken
        let newIdToken = (json["id_token"] as? String) ?? session.idToken
        let accessClaims = JWTInspector.parseClaims(from: newAccess)
        let idClaims = newIdToken.map { JWTInspector.parseClaims(from: $0) }
        let expiresIn = json["expires_in"] as? TimeInterval

        let updated = CodexAuthSession(
            accessToken: newAccess,
            refreshToken: newRefresh,
            idToken: newIdToken,
            accountId: accessClaims.accountId ?? idClaims?.accountId ?? session.accountId,
            issuer: session.issuer,
            clientId: session.clientId,
            email: idClaims?.email ?? accessClaims.email ?? session.email,
            planType: accessClaims.planType ?? idClaims?.planType ?? session.planType,
            expiresAt: accessClaims.expiresAt ?? expiresIn.map { Date().addingTimeInterval($0) },
            lastRefresh: Date(),
            source: session.source
        )

        cachedSession = updated
        try? keychain.saveSession(updated)
        return updated
    }

    // MARK: - PKCE Helpers

    private static func generateRandomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func sha256Base64URL(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - Minimal Loopback HTTP Server on localhost:1455

private struct OAuthCallbackResult: Sendable {
    let code: String
    let state: String
}

private final class OAuthLoopbackServer: @unchecked Sendable {
    private let port: UInt16
    private let queue = DispatchQueue(label: "com.skyhog.oauth.loopback")
    private var listener: NWListener?
    private var resumed = false
    private let lock = NSLock()

    init(port: UInt16) {
        self.port = port
    }

    func awaitCallback(onReady: @escaping @Sendable () async -> Void) async throws -> OAuthCallbackResult {
        try await withCheckedThrowingContinuation { continuation in
            do {
                guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                    continuation.resume(throwing: ChatGPTAuthError.callbackServerFailed("Invalid port"))
                    return
                }
                let params = NWParameters.tcp
                params.allowLocalEndpointReuse = true
                let listener = try NWListener(using: params, on: nwPort)
                self.listener = listener

                let finish: @Sendable (Result<OAuthCallbackResult, Error>) -> Void = { [weak self] result in
                    guard let self else { return }
                    self.lock.lock()
                    guard !self.resumed else {
                        self.lock.unlock()
                        return
                    }
                    self.resumed = true
                    self.lock.unlock()
                    self.listener?.cancel()
                    self.listener = nil
                    continuation.resume(with: result)
                }

                // 3-minute timeout
                self.queue.asyncAfter(deadline: .now() + 180) {
                    finish(.failure(ChatGPTAuthError.oauthCancelled))
                }

                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        Task { await onReady() }
                    case .failed(let error):
                        finish(.failure(ChatGPTAuthError.callbackServerFailed(error.localizedDescription)))
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { connection in
                    connection.start(queue: self.queue)
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                        guard let data, let requestText = String(data: data, encoding: .utf8) else {
                            connection.cancel()
                            return
                        }

                        // Parse "GET /auth/callback?code=...&state=... HTTP/1.1"
                        let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
                        let tokens = firstLine.split(separator: " ")
                        guard tokens.count >= 2 else {
                            connection.cancel()
                            return
                        }

                        let pathAndQuery = String(tokens[1])
                        guard let comps = URLComponents(string: "http://localhost\(pathAndQuery)"),
                              comps.path == "/auth/callback" else {
                            let notFound = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                            connection.send(content: Data(notFound.utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                            })
                            return
                        }

                        let items = comps.queryItems ?? []
                        let code = items.first(where: { $0.name == "code" })?.value
                        let state = items.first(where: { $0.name == "state" })?.value
                        let oauthError = items.first(where: { $0.name == "error_description" })?.value
                            ?? items.first(where: { $0.name == "error" })?.value

                        let html: String
                        if let code, let state, !code.isEmpty {
                            html = Self.successHTML
                            let httpResp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                            connection.send(content: Data(httpResp.utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                                finish(.success(OAuthCallbackResult(code: code, state: state)))
                            })
                        } else {
                            html = Self.errorHTML(message: oauthError ?? "Авторизация не завершена")
                            let httpResp = "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                            connection.send(content: Data(httpResp.utf8), completion: .contentProcessed { _ in
                                connection.cancel()
                                finish(.failure(ChatGPTAuthError.tokenExchangeFailed(oauthError ?? "No auth code")))
                            })
                        }
                    }
                }

                listener.start(queue: self.queue)
            } catch {
                continuation.resume(throwing: ChatGPTAuthError.callbackServerFailed(error.localizedDescription))
            }
        }
    }

    private static let successHTML = """
    <!doctype html>
    <html lang="ru">
    <head>
      <meta charset="utf-8" />
      <title>SkyHog — Вход выполнен</title>
      <style>
        :root { color-scheme: light dark; }
        body {
          margin: 0; height: 100vh; display: grid; place-items: center;
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", sans-serif;
          background: radial-gradient(circle at top, #1d2236 0%, #0b0d14 70%);
          color: #f5f5f7;
        }
        .card {
          padding: 40px 48px; border-radius: 24px; text-align: center;
          background: rgba(255,255,255,0.08); backdrop-filter: blur(24px);
          border: 1px solid rgba(255,255,255,0.14); max-width: 380px;
          box-shadow: 0 24px 60px rgba(0,0,0,0.45);
        }
        .badge {
          width: 56px; height: 56px; border-radius: 50%; margin: 0 auto 20px;
          background: linear-gradient(135deg, #34c759, #30d158);
          display: grid; place-items: center; font-size: 28px;
        }
        h1 { font-size: 22px; font-weight: 600; margin: 0 0 8px; letter-spacing: -0.02em; }
        p { font-size: 14px; color: rgba(245,245,247,0.72); margin: 0; line-height: 1.5; }
      </style>
    </head>
    <body>
      <div class="card">
        <div class="badge">✓</div>
        <h1>ChatGPT подключён</h1>
        <p>Можно закрыть эту вкладку и вернуться в SkyHog.<br/>Нажмите или удерживайте <strong>⌥ Space</strong>, чтобы дать команду.</p>
      </div>
    </body>
    </html>
    """

    private static func errorHTML(message: String) -> String {
        """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8" /><title>SkyHog — Ошибка входа</title>
        <style>body{margin:0;height:100vh;display:grid;place-items:center;font-family:-apple-system,sans-serif;background:#111;color:#fff;text-align:center;}</style>
        </head><body><div><h2>Ошибка авторизации</h2><p>\(message)</p></div></body></html>
        """
    }
}
