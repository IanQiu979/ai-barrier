import Foundation

public struct Event: Codable {
    public let time: String
    public let kind: String
    public let tool: String?
    public let pid: Int32?
    public let detail: String

    public init(kind: String, tool: String? = nil, pid: Int32? = nil, detail: String) {
        self.time = ISO8601DateFormatter().string(from: Date())
        self.kind = kind; self.tool = tool; self.pid = pid; self.detail = detail
    }

    public var line: String {
        var s = "[\(time)] \(kind)"
        if let t = tool { s += " tool=\(t)" }
        if let p = pid { s += " pid=\(p)" }
        return s + " " + detail
    }
}

/// Writes events to stdout and the JSON-lines log, and raises Notification Center banners.
public final class EventSink {
    public var notify: Bool
    public var quiet = false
    private var lastNotified: [String: Date] = [:]
    /// Minimum seconds between two banners with the same key, so a poll loop cannot spam.
    public var notifyCooldown: TimeInterval = 20

    public init(notify: Bool) { self.notify = notify }

    public func emit(_ e: Event, banner: String? = nil) {
        if !quiet { print(e.line); fflush(stdout) }
        appendLog(e)
        if let b = banner, notify { post(banner: b, key: e.kind + (e.tool ?? "")) }
    }

    private func appendLog(_ e: Event) {
        guard let data = try? JSONEncoder().encode(e) else { return }
        let path = Paths.eventLogPath
        try? FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(data); h.write("\n".data(using: .utf8)!); h.closeFile()
        }
    }

    private func post(banner: String, key: String) {
        let now = Date()
        if let last = lastNotified[key], now.timeIntervalSince(last) < notifyCooldown { return }
        lastNotified[key] = now
        Notifier.banner(title: "AI Barrier", message: banner)
    }
}

public enum Notifier {
    /// macOS Notification Center banner via osascript; attributed to Script Editor, no bundle needed.
    public static func banner(title: String, message: String) {
        let esc = { (s: String) in s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "display notification \"\(esc(message))\" with title \"\(esc(title))\""]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
