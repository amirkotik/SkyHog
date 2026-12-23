import Foundation

enum MCPTransportKind: Equatable, Sendable {
    case stdio(command: [String], environment: [String: String])
    case http(url: String, headers: [String: String])
}

struct MCPServerConfig: Identifiable, Equatable, Sendable {
    var id: String { name }
    let name: String
    let transport: MCPTransportKind
    let sourceLabel: String
}

struct MCPToolDescriptor: Identifiable, Equatable, @unchecked Sendable {
    var id: String { qualifiedToolName }
    let serverName: String
    let remoteToolName: String
    let qualifiedToolName: String
    let description: String
    let inputSchema: [String: Any]

    static func == (lhs: MCPToolDescriptor, rhs: MCPToolDescriptor) -> Bool {
        lhs.qualifiedToolName == rhs.qualifiedToolName
            && lhs.serverName == rhs.serverName
            && lhs.remoteToolName == rhs.remoteToolName
            && lhs.description == rhs.description
    }

    func toToolSchema() -> [String: Any] {
        let params: [String: Any] = inputSchema.isEmpty
            ? ["type": "object", "properties": [:]]
            : inputSchema
        return [
            "type": "function",
            "name": qualifiedToolName,
            "description": "[MCP:\(serverName)] \(description)",
            "parameters": params
        ]
    }
}

// MARK: - Pure Testable MCP Config Parser

enum MCPConfigLoader {
    /// Parses OpenCode's `~/.config/opencode/opencode.json` `"mcp"` dictionary.
    static func parseOpenCodeConfig(_ data: Data, sourceLabel: String = "opencode.json") -> [MCPServerConfig] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let mcpDict = root["mcp"] as? [String: Any] else {
            return []
        }

        var configs: [MCPServerConfig] = []
        for (name, rawVal) in mcpDict.sorted(by: { $0.key < $1.key }) {
            guard let entry = rawVal as? [String: Any] else { continue }
            if let enabled = entry["enabled"] as? Bool, !enabled { continue }

            let type = ((entry["type"] as? String) ?? "").lowercased()
            if type == "remote" || entry["url"] is String {
                if let url = entry["url"] as? String, !url.isEmpty {
                    let headers = (entry["headers"] as? [String: String]) ?? [:]
                    configs.append(MCPServerConfig(name: name, transport: .http(url: url, headers: headers), sourceLabel: sourceLabel))
                }
            } else if let cmdArr = entry["command"] as? [String], !cmdArr.isEmpty {
                let env = (entry["environment"] as? [String: String]) ?? (entry["env"] as? [String: String]) ?? [:]
                configs.append(MCPServerConfig(name: name, transport: .stdio(command: cmdArr, environment: env), sourceLabel: sourceLabel))
            } else if let cmdStr = entry["command"] as? String, !cmdStr.isEmpty {
                let args = (entry["args"] as? [String]) ?? []
                let env = (entry["environment"] as? [String: String]) ?? (entry["env"] as? [String: String]) ?? [:]
                configs.append(MCPServerConfig(name: name, transport: .stdio(command: [cmdStr] + args, environment: env), sourceLabel: sourceLabel))
            }
        }
        return configs
    }

    /// Parses standard Claude Desktop / Cursor / SkyHog `mcp.json` (`{"mcpServers": {...}}`).
    static func parseStandardMCPServersConfig(_ data: Data, sourceLabel: String = "mcp.json") -> [MCPServerConfig] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let servers = root["mcpServers"] as? [String: Any] else {
            return []
        }

        var configs: [MCPServerConfig] = []
        for (name, rawVal) in servers.sorted(by: { $0.key < $1.key }) {
            guard let entry = rawVal as? [String: Any] else { continue }
            if let disabled = entry["disabled"] as? Bool, disabled { continue }
            if let enabled = entry["enabled"] as? Bool, !enabled { continue }

            if let url = entry["url"] as? String, !url.isEmpty {
                let headers = (entry["headers"] as? [String: String]) ?? [:]
                configs.append(MCPServerConfig(name: name, transport: .http(url: url, headers: headers), sourceLabel: sourceLabel))
            } else if let cmd = entry["command"] as? String, !cmd.isEmpty {
                let args = (entry["args"] as? [String]) ?? []
                let env = (entry["env"] as? [String: String]) ?? [:]
                configs.append(MCPServerConfig(name: name, transport: .stdio(command: [cmd] + args, environment: env), sourceLabel: sourceLabel))
            }
        }
        return configs
    }

    static func sanitizeQualifiedToolName(server: String, tool: String) -> String {
        let cleanServer = sanitizeSegment(server)
        let cleanTool = sanitizeSegment(tool)
        let raw = "mcp__\(cleanServer)__\(cleanTool)"
        if raw.count <= 64 { return raw }
        return String(raw.prefix(64))
    }

    private static func sanitizeSegment(_ s: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let mapped = s.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let collapsed = String(mapped).replacingOccurrences(of: "__+", with: "_", options: .regularExpression)
        return collapsed.isEmpty ? "srv" : collapsed
    }
}

// MARK: - Lightweight Native Swift Stdio MCP Session

private final class MCPStdioConnection: @unchecked Sendable {
    let config: MCPServerConfig
    private let process: Process
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let lock = NSLock()
    private var nextId: Int = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var lineBuffer = Data()
    private var isClosed = false

    init(config: MCPServerConfig, command: [String], environment: [String: String]) throws {
        self.config = config
        let proc = Process()
        let exe = command[0]
        if exe.hasPrefix("/") {
            proc.executableURL = URL(fileURLWithPath: exe)
            proc.arguments = Array(command.dropFirst())
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = command
        }

        var mergedEnv = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin:\(NSHomeDirectory())/.opencode/bin"
        mergedEnv["PATH"] = extraPath + ":" + (mergedEnv["PATH"] ?? "/usr/bin:/bin")
        for (k, v) in environment { mergedEnv[k] = v }
        proc.environment = mergedEnv
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = FileHandle.nullDevice

        self.process = proc
        startReading()
        try proc.run()
    }

    func initialize() async throws {
        _ = try await sendRequest(
            method: "initialize",
            params: [
                "protocolVersion": "2024-11-05",
                "capabilities": [:],
                "clientInfo": ["name": "SkyHog", "version": "2.0.0"]
            ],
            timeoutSeconds: 8
        )
        sendNotification(method: "notifications/initialized", params: [:])
    }

    func listTools() async throws -> [MCPToolDescriptor] {
        let resp = try await sendRequest(method: "tools/list", params: [:], timeoutSeconds: 8)
        guard let result = resp["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { obj in
            guard let name = obj["name"] as? String, !name.isEmpty else { return nil }
            let desc = (obj["description"] as? String) ?? "MCP tool \(name)"
            let schema = (obj["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
            return MCPToolDescriptor(
                serverName: config.name,
                remoteToolName: name,
                qualifiedToolName: MCPConfigLoader.sanitizeQualifiedToolName(server: config.name, tool: name),
                description: desc,
                inputSchema: schema
            )
        }
    }

    func callTool(name: String, arguments: [String: Any]) async throws -> String {
        let resp = try await sendRequest(
            method: "tools/call",
            params: [
                "name": name,
                "arguments": arguments
            ],
            timeoutSeconds: 20
        )
        if let err = resp["error"] as? [String: Any] {
            let msg = (err["message"] as? String) ?? "MCP tool error"
            throw NSError(domain: "SkyHog.MCP", code: -1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        guard let result = resp["result"] as? [String: Any] else {
            return "OK"
        }
        if let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { item -> String? in
                if let t = item["text"] as? String { return t }
                return nil
            }
            if !texts.isEmpty {
                let joined = texts.joined(separator: "\n")
                return joined.count > 3500 ? String(joined.prefix(3500)) + "\n…[MCP вывод обрезан]" : joined
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: result),
           let str = String(data: data, encoding: .utf8) {
            return String(str.prefix(3500))
        }
        return "OK"
    }

    func close() {
        lock.lock()
        isClosed = true
        let leftovers = pending
        pending.removeAll()
        lock.unlock()

        for (_, cont) in leftovers {
            cont.resume(throwing: CancellationError())
        }
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        if process.isRunning {
            process.terminate()
        }
    }

    private func sendNotification(method: String, params: [String: Any]) {
        let payload: [String: Any] = ["jsonrpc": "2.0", "method": method, "params": params]
        writeJSONLine(payload)
    }

    private func sendRequest(method: String, params: [String: Any], timeoutSeconds: Double) async throws -> [String: Any] {
        let reqId: Int = lock.withLock {
            let id = nextId
            nextId += 1
            return id
        }

        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if isClosed {
                lock.unlock()
                continuation.resume(throwing: CancellationError())
                return
            }
            pending[reqId] = continuation
            lock.unlock()

            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": reqId,
                "method": method,
                "params": params
            ]
            writeJSONLine(payload)

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                guard let self else { return }
                let timedOut: CheckedContinuation<[String: Any], Error>? = self.lock.withLock {
                    self.pending.removeValue(forKey: reqId)
                }
                timedOut?.resume(throwing: NSError(
                    domain: "SkyHog.MCP",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Таймаут MCP-сервера \(self.config.name) (\(method))."]
                ))
            }
        }
    }

    private func writeJSONLine(_ obj: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: obj) else { return }
        data.append(0x0A)
        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
    }

    private func startReading() {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self, !chunk.isEmpty else { return }
            self.ingestBytes(chunk)
        }
    }

    private func ingestBytes(_ chunk: Data) {
        lock.lock()
        lineBuffer.append(chunk)
        var lines: [Data] = []
        while let newlineIdx = lineBuffer.firstIndex(of: 0x0A) {
            let line = Data(lineBuffer[..<newlineIdx])
            lineBuffer.removeSubrange(...newlineIdx)
            if !line.isEmpty { lines.append(line) }
        }
        lock.unlock()

        for line in lines {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let id = (json["id"] as? Int) ?? (json["id"] as? NSNumber)?.intValue else {
                continue
            }
            let cont: CheckedContinuation<[String: Any], Error>? = lock.withLock {
                pending.removeValue(forKey: id)
            }
            cont?.resume(returning: json)
        }
    }
}

// MARK: - Native MCP Client Manager (Discovers & Executes Local + Remote MCP Tools)

actor MCPClientManager {
    private var serverConfigs: [MCPServerConfig] = []
    private var stdioConnections: [String: MCPStdioConnection] = [:]
    private var cachedTools: [MCPToolDescriptor] = []
    private var connectedServerNames: Set<String> = []
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        self.session = URLSession(configuration: cfg)
    }

    static var skyHogMCPConfigURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return appSupport
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("mcp.json")
    }

    func reloadAndConnect(enabled: Bool) async -> (servers: [MCPServerConfig], tools: [MCPToolDescriptor], connected: Set<String>) {
        shutdownAll()
        guard enabled else {
            return ([], [], [])
        }

        var merged: [String: MCPServerConfig] = [:]
        let openCodeURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/opencode/opencode.json")
        if let data = try? Data(contentsOf: openCodeURL) {
            for cfg in MCPConfigLoader.parseOpenCodeConfig(data, sourceLabel: "opencode.json") {
                merged[cfg.name] = cfg
            }
        }
        if let data = try? Data(contentsOf: Self.skyHogMCPConfigURL) {
            for cfg in MCPConfigLoader.parseStandardMCPServersConfig(data, sourceLabel: "SkyHog mcp.json") {
                merged[cfg.name] = cfg
            }
        }

        let ordered = merged.values.sorted { $0.name < $1.name }
        self.serverConfigs = ordered

        var allTools: [MCPToolDescriptor] = []
        for cfg in ordered {
            do {
                switch cfg.transport {
                case .stdio(let command, let env):
                    let conn = try MCPStdioConnection(config: cfg, command: command, environment: env)
                    try await conn.initialize()
                    let tools = try await conn.listTools()
                    stdioConnections[cfg.name] = conn
                    connectedServerNames.insert(cfg.name)
                    allTools.append(contentsOf: tools)
                    SkyHogLogger.info("MCP stdio connected: \(cfg.name) (\(tools.count) tools)")

                case .http(let url, let headers):
                    let tools = try await listHTTPTools(serverName: cfg.name, urlString: url, headers: headers)
                    connectedServerNames.insert(cfg.name)
                    allTools.append(contentsOf: tools)
                    SkyHogLogger.info("MCP HTTP connected: \(cfg.name) (\(tools.count) tools)")
                }
            } catch {
                SkyHogLogger.info("MCP server \(cfg.name) skipped: \(error.localizedDescription)")
            }
        }

        self.cachedTools = allTools
        return (ordered, allTools, connectedServerNames)
    }

    func toolSchemas() -> [[String: Any]] {
        cachedTools.map { $0.toToolSchema() }
    }

    func descriptor(forQualifiedName name: String) -> MCPToolDescriptor? {
        cachedTools.first { $0.qualifiedToolName == name }
    }

    func callTool(qualifiedName: String, arguments: [String: Any]) async -> (success: Bool, message: String) {
        guard let desc = descriptor(forQualifiedName: qualifiedName),
              let cfg = serverConfigs.first(where: { $0.name == desc.serverName }) else {
            return (false, "MCP-инструмент \(qualifiedName) не найден.")
        }

        do {
            switch cfg.transport {
            case .stdio:
                guard let conn = stdioConnections[cfg.name] else {
                    return (false, "MCP-сервер \(cfg.name) не подключён.")
                }
                let output = try await conn.callTool(name: desc.remoteToolName, arguments: arguments)
                return (true, output)

            case .http(let url, let headers):
                let output = try await callHTTPTool(urlString: url, headers: headers, name: desc.remoteToolName, arguments: arguments)
                return (true, output)
            }
        } catch {
            return (false, "Ошибка MCP (\(cfg.name)/\(desc.remoteToolName)): \(error.localizedDescription)")
        }
    }

    func shutdownAll() {
        for (_, conn) in stdioConnections {
            conn.close()
        }
        stdioConnections.removeAll()
        connectedServerNames.removeAll()
        cachedTools.removeAll()
    }

    // MARK: - Remote HTTP JSON-RPC MCP Support

    private func listHTTPTools(serverName: String, urlString: String, headers: [String: String]) async throws -> [MCPToolDescriptor] {
        let resp = try await postJSONRPC(urlString: urlString, headers: headers, method: "tools/list", params: [:])
        guard let result = resp["result"] as? [String: Any],
              let tools = result["tools"] as? [[String: Any]] else {
            return []
        }
        return tools.compactMap { obj in
            guard let name = obj["name"] as? String, !name.isEmpty else { return nil }
            let desc = (obj["description"] as? String) ?? "MCP tool \(name)"
            let schema = (obj["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [:]]
            return MCPToolDescriptor(
                serverName: serverName,
                remoteToolName: name,
                qualifiedToolName: MCPConfigLoader.sanitizeQualifiedToolName(server: serverName, tool: name),
                description: desc,
                inputSchema: schema
            )
        }
    }

    private func callHTTPTool(urlString: String, headers: [String: String], name: String, arguments: [String: Any]) async throws -> String {
        let resp = try await postJSONRPC(
            urlString: urlString,
            headers: headers,
            method: "tools/call",
            params: ["name": name, "arguments": arguments]
        )
        if let err = resp["error"] as? [String: Any] {
            throw NSError(domain: "SkyHog.MCP", code: -1, userInfo: [NSLocalizedDescriptionKey: (err["message"] as? String) ?? "MCP HTTP error"])
        }
        if let result = resp["result"] as? [String: Any],
           let content = result["content"] as? [[String: Any]] {
            let texts = content.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return String(texts.joined(separator: "\n").prefix(3500))
            }
        }
        return "OK"
    }

    private func postJSONRPC(urlString: String, headers: [String: String], method: String, params: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw NSError(domain: "SkyHog.MCP", code: -3, userInfo: [NSLocalizedDescriptionKey: "Некорректный URL MCP: \(urlString)"])
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }

        let body: [String: Any] = [
            "jsonrpc": "2.0",
            "id": Int.random(in: 1...999_999),
            "method": method,
            "params": params
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw NSError(domain: "SkyHog.MCP", code: code, userInfo: [NSLocalizedDescriptionKey: "MCP HTTP \(code)"])
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            return json
        }
        if let str = String(data: data, encoding: .utf8) {
            for line in str.components(separatedBy: "\n") where line.hasPrefix("data:") {
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if let d = payload.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    return obj
                }
            }
        }
        return [:]
    }
}
