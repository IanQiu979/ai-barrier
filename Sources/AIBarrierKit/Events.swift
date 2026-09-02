import Foundation

public struct Event: Codable {
    public let time: String
    public let kind: String
    public let tool: String?
    /// The file an `access` event is about (inside the protected folder).
    public let path: String?
    public let pid: Int32?
    public let detail: String
    /// Notification Center text, kept in the JSON line so a per-user helper can post it on behalf
    /// of the root daemon, which has no UI session of its own (`ai-barrier notify-agent`).
    public let banner: String?

    public init(kind: String, tool: String? = nil, path: String? = nil, pid: Int32? = nil, detail: String, banner: String? = nil) {
        self.time = ISO8601DateFormatter().string(from: Date())
        self.kind = kind; self.tool = tool; self.path = path; self.pid = pid; self.detail = detail; self.banner = banner
    }

    /// One line, `[time] kind tool=… path=… pid=… detail` (absent fields are omitted).
    public var line: String {
        var s = "[\(time)] \(kind)"
        if let t = tool { s += " tool=\(t)" }
        if let p = path { s += " path=\(p)" }
        if let p = pid { s += " pid=\(p)" }
        return s + " " + detail
    }

    /// Parse one JSON line of `events.log`.
    public static func decode(line: String) -> Event? {
        guard let d = line.data(using: .utf8), !line.isEmpty else { return nil }
        return try? JSONDecoder().decode(Event.self, from: d)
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

    /// Where to post banners from this process: root has no Notification Center session, so the
    /// daemon only records the banner in the log line and the per-user notify agent posts it.
    public var postsBanners: Bool = !Paths.isRoot
    /// Observer for tests and embedders; sees every event as written to the log.
    public var onEmit: ((Event) -> Void)?

    public func emit(_ e: Event, banner: String? = nil) {
        var e = e
        if let b = banner, notify, e.banner == nil {
            e = Event(kind: e.kind, tool: e.tool, path: e.path, pid: e.pid, detail: e.detail, banner: b)
        }
        if !quiet { print(e.line); fflush(stdout) }
        appendLog(e)
        onEmit?(e)
        if let b = e.banner, notify, postsBanners { post(banner: b, key: e.kind + (e.tool ?? "")) }
    }

    private func appendLog(_ e: Event) {
        guard let data = try? JSONEncoder().encode(e) else { return }
        let path = Paths.eventLogPath
        try? FileManager.default.createDirectory(atPath: Paths.stateDir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        if let h = FileHandle(forWritingAtPath: path) {
            h.seekToEndOfFile(); h.write(data); h.write("\n".data(using: .utf8)!); h.closeFile()
        }
        // The log is meant to be read by the captain (`doctor`, the notify agent); as root make
        // sure the daemon's umask cannot leave it unreadable.
        if Paths.isRoot { chmod(path, 0o644) }
    }

    /// Post a banner with the same per-key cooldown `emit` uses (the notify agent replays events).
    public func post(banner: String, key: String) {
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
