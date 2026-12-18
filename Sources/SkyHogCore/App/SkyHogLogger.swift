import Foundation

/// Lightweight, non-sensitive local diagnostic logger (`~/Library/Logs/SkyHog/skyhog.log`).
/// Never logs access tokens, refresh tokens, or password field values.
enum SkyHogLogger {
    private static let queue = DispatchQueue(label: "com.skyhog.logger", qos: .utility)

    static var logFileURL: URL {
        let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return logs
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("SkyHog", isDirectory: true)
            .appendingPathComponent("skyhog.log")
    }

    static func info(_ message: String) {
        write(level: "INFO", message: message)
    }

    static func error(_ message: String) {
        write(level: "ERROR", message: message)
    }

    private static func write(level: String, message: String) {
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] [\(level)] \(message)\n"
        queue.async {
            let url = logFileURL
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

            // Rotate if log exceeds 2 MB
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
                try? FileManager.default.removeItem(at: url)
            }

            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: url.path),
                   let handle = try? FileHandle(forWritingTo: url) {
                    defer { try? handle.close() }
                    _ = try? handle.seekToEnd()
                    try? handle.write(contentsOf: data)
                } else {
                    try? data.write(to: url, options: .atomic)
                }
            }
        }
    }
}
