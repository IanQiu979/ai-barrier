import Foundation

/// The root daemon's Notification Center proxy. A LaunchDaemon has no UI session, so the daemon
/// writes the banner text into each event line and this per-user agent (LaunchAgent
/// `dev.ai-barrier.notify`) tails the log and posts them with the usual per-kind cooldown.
/// Losing this helper loses banners, never enforcement.
public final class NotifyAgent {
    public let logPath: String
    public let sink: EventSink
    public var pollIntervalMs: UInt32 = 500
    private var offset: UInt64 = 0
    private var partial = Data()
    public private(set) var posted = 0

    public init(logPath: String, sink: EventSink = EventSink(notify: true)) {
        self.logPath = logPath; self.sink = sink
        self.sink.quiet = true
    }

    /// Start at the end of the log (history is not replayed at login).
    public func seekToEnd() {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: logPath), let size = attrs[.size] as? UInt64 { offset = size }
    }

    /// Read whatever was appended since the last call and post its banners. Handles truncation
    /// (offset past the new size) by starting over from the top of the new file.
    @discardableResult
    public func poll() -> [Event] {
        guard let h = FileHandle(forReadingAtPath: logPath) else { return [] }
        defer { h.closeFile() }
        let size = h.seekToEndOfFile()
        if size < offset { offset = 0; partial.removeAll() }
        guard size > offset else { return [] }
        h.seek(toFileOffset: offset)
        var data = partial + h.readData(ofLength: Int(size - offset))
        offset = size
        var events: [Event] = []
        while let nl = data.firstIndex(of: 0x0A) {
            let line = String(decoding: data[data.startIndex..<nl], as: UTF8.self)
            data = data[data.index(after: nl)...]
            if let e = Event.decode(line: line) { events.append(e) }
        }
        partial = Data(data)
        for e in events {
            guard let b = e.banner, sink.notify else { continue }
            sink.post(banner: b, key: e.kind + (e.tool ?? ""))
            posted += 1
        }
        return events
    }

    public func run(stopFlag: () -> Bool) {
        seekToEnd()
        print("ai-barrier notify-agent: following \(logPath)"); fflush(stdout)
        while !stopFlag() {
            poll()
            usleep(pollIntervalMs * 1000)
        }
    }
}
