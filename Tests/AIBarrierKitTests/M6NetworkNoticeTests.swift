import XCTest
@testable import AIBarrierKit

final class M6NetworkNoticeTests: XCTestCase {
    func testLsofParserExtractsRemoteIPv4AndIPv6Addresses() {
        let text = """
        p42
        cclaude
        n127.0.0.1:50000->104.18.7.192:443
        p84
        cnode
        n[fd00::1]:50001->[2606:4700::6812:6c0]:443
        """

        XCTAssertEqual(LsofConnection.parse(text), [
            LsofConnection(pid: 42, remoteAddress: "104.18.7.192"),
            LsofConnection(pid: 84, remoteAddress: "2606:4700::6812:6c0")
        ])
    }

    func testKnownAIEndpointEmitsOnceAndDoesNotStopTheTool() throws {
        let root = NSTemporaryDirectory() + "ai-barrier-m6-network-\(getpid())"
        try? FileManager.default.removeItem(atPath: root)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let oldHome = getenv("AI_BARRIER_HOME").map { String(cString: $0) }
        setenv("AI_BARRIER_HOME", root, 1)
        defer {
            if let oldHome { setenv("AI_BARRIER_HOME", oldHome, 1) } else { unsetenv("AI_BARRIER_HOME") }
            try? FileManager.default.removeItem(atPath: root)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }

        let tool = ToolSpec(id: "claude-code", name: "Claude Code", mode: .block, executables: ["sleep"])
        let record = ProcessRecord(pid: process.processIdentifier, ppid: getpid(), uid: Int(getuid()),
                                   name: "sleep", path: "/bin/sleep")
        let hit = ToolMatcher.Hit(process: record, tool: tool)
        let config = NetworkNoticeConfig(enabled: true, pollIntervalSec: 0,
                                         endpoints: ["api.anthropic.com"])
        let monitor = NetworkNoticeMonitor(
            config: config,
            connections: { [LsofConnection(pid: process.processIdentifier, remoteAddress: "104.18.7.192")] },
            resolve: { _ in Set(["104.18.7.192"]) }
        )
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }

        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 10))
        monitor.waitForPendingResolution()
        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 11))

        let notices = events.filter { $0.kind == "network-notice" }
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices[0].tool, "claude-code")
        XCTAssertTrue(notices[0].detail.contains("api.anthropic.com"))
        XCTAssertTrue(notices[0].detail.contains("alert only"))
        XCTAssertTrue(process.isRunning, "a network notice must never stop the catalogued tool")
    }

    func testUnknownEndpointAndUncataloguedPidProduceNoNotice() {
        let config = NetworkNoticeConfig(enabled: true, pollIntervalSec: 0, endpoints: ["api.openai.com"])
        let monitor = NetworkNoticeMonitor(
            config: config,
            connections: {
                [LsofConnection(pid: 10, remoteAddress: "203.0.113.5"),
                 LsofConnection(pid: 99, remoteAddress: "104.18.7.192")]
            },
            resolve: { _ in Set(["104.18.7.192"]) }
        )
        let tool = ToolSpec(id: "codex", name: "Codex", mode: .block)
        let hit = ToolMatcher.Hit(process: ProcessRecord(pid: 10, ppid: 1, uid: 501, name: "codex", path: "/usr/bin/codex"),
                                  tool: tool)
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }

        monitor.poll(hits: [hit], sink: sink, at: Date())
        monitor.waitForPendingResolution()
        monitor.poll(hits: [hit], sink: sink, at: Date())

        XCTAssertFalse(events.contains { $0.kind == "network-notice" })
    }

    /// review-4: these endpoints rotate their addresses, so a lookup cached for the process
    /// lifetime goes quietly blind to real connections.
    func testEndpointAddressesAreReResolvedAfterTheirTTL() {
        var answers = [Set(["104.18.7.192"]), Set(["203.0.113.9"])]
        var lookups = 0
        let monitor = NetworkNoticeMonitor(
            config: NetworkNoticeConfig(enabled: true, pollIntervalSec: 0, endpoints: ["api.openai.com"]),
            connections: { [LsofConnection(pid: 10, remoteAddress: "203.0.113.9")] },
            resolve: { _ in lookups += 1; return answers.isEmpty ? Set() : answers.removeFirst() }
        )
        monitor.resolveTTL = 60
        let hit = ToolMatcher.Hit(process: ProcessRecord(pid: 10, ppid: 1, uid: 501, name: "codex", path: "/usr/bin/codex"),
                                  tool: ToolSpec(id: "codex", name: "Codex", mode: .block))
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }

        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 0))
        monitor.waitForPendingResolution()
        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 30))
        XCTAssertEqual(lookups, 1)
        XCTAssertFalse(events.contains { $0.kind == "network-notice" })

        // The endpoint moved; past the TTL the monitor sees the connection again.
        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 61))
        monitor.waitForPendingResolution()
        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 62))

        XCTAssertEqual(lookups, 2)
        XCTAssertEqual(events.filter { $0.kind == "network-notice" }.count, 1)
    }

    func testPollDoesNotBlockTheTickThreadOnASlowResolver() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let monitor = NetworkNoticeMonitor(
            config: NetworkNoticeConfig(enabled: true, pollIntervalSec: 0, endpoints: ["api.openai.com"]),
            connections: { [LsofConnection(pid: 10, remoteAddress: "104.18.7.192")] },
            resolve: { _ in started.signal(); release.wait(); return Set(["104.18.7.192"]) }
        )
        let hit = ToolMatcher.Hit(process: ProcessRecord(pid: 10, ppid: 1, uid: 501, name: "codex", path: "/usr/bin/codex"),
                                  tool: ToolSpec(id: "codex", name: "Codex", mode: .block))
        let sink = EventSink(notify: false)
        sink.quiet = true

        monitor.poll(hits: [hit], sink: sink, at: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success, "resolution must run off the tick thread")

        release.signal()
        monitor.waitForPendingResolution()
    }
}
