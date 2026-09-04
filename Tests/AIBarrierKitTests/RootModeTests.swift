import XCTest
import CSandbox
@testable import AIBarrierKit

final class FSUsageParserTests: XCTestCase {
    func testOpenLineWithFlagsAndPath() {
        let r = FSUsageParser.parse("12:00:01.123456  open              F=12       (R_____)  /Users/me/Documents/Private/notes.txt      0.000031   Cursor.1234567")
        XCTAssertEqual(r, FSUsageRecord(time: "12:00:01.123456", call: "open", fd: 12, flags: "R_____", path: "/Users/me/Documents/Private/notes.txt", processName: "Cursor", tid: 1234567))
        XCTAssertEqual(r?.verb, .read)
    }

    func testReadLineWithoutPathKeepsFd() {
        let r = FSUsageParser.parse("12:00:01.123470  read              F=12  B=0x1c                                          0.000005   Cursor.1234567")
        XCTAssertEqual(r?.call, "read"); XCTAssertEqual(r?.fd, 12); XCTAssertNil(r?.path); XCTAssertEqual(r?.verb, .read)
    }

    func testDeniedOpenCarriesErrno() {
        let r = FSUsageParser.parse("12:00:01.123500  open              [  1]      (R_____)  /private/tmp/p/notes.txt    0.000012   claude.99887")
        XCTAssertEqual(r?.errno, 1); XCTAssertEqual(r?.path, "/private/tmp/p/notes.txt"); XCTAssertEqual(r?.processName, "claude")
    }

    func testNamesWithSpacesDotsAndWaitFlag() {
        let r = FSUsageParser.parse("12:00:01.123600  stat64                                  /Users/me/Documents/Private     0.000004 W Cursor Helper (P.4321")
        XCTAssertEqual(r?.processName, "Cursor Helper (P"); XCTAssertEqual(r?.tid, 4321); XCTAssertEqual(r?.path, "/Users/me/Documents/Private")
        XCTAssertNil(r?.verb, "stat is metadata noise")
        let dotted = FSUsageParser.parse("12:00:01.123700  getdirentries64   F=7   B=0x1000   /Users/me/Documents/Private   0.000009   com.apple.foo.55")
        XCTAssertEqual(dotted?.processName, "com.apple.foo"); XCTAssertEqual(dotted?.tid, 55); XCTAssertEqual(dotted?.verb, .listed)
    }

    func testWriteOpenAndWriteCalls() {
        XCTAssertEqual(FSUsageParser.parse("12:00:01.1  open  F=3  (_WC___)  /x/f  0.000001  vi.1")?.verb, .wrote)
        XCTAssertEqual(FSUsageParser.parse("12:00:01.1  write  F=3  B=0x10  0.000001  vi.1")?.verb, .wrote)
        XCTAssertEqual(FSUsageParser.parse("12:00:01.1  unlink  /x/f  0.000001  rm.1")?.verb, .wrote)
        XCTAssertEqual(FSUsageParser.parse("12:00:01.1  pread  F=3  B=0x10  O=0x100  0.000001  node.1")?.verb, .read)
    }

    func testTruncatedPathIsFlagged() {
        let r = FSUsageParser.parse("12:00:01.1  open  F=3  (R_____)  ments/Private/notes.txt  0.000001  cat.1")
        XCTAssertTrue(r?.pathIsTruncatedAtFront == true)
    }

    func testGarbageIsNil() {
        XCTAssertNil(FSUsageParser.parse(""))
        XCTAssertNil(FSUsageParser.parse("fs_usage: must be run as root"))
        XCTAssertNil(FSUsageParser.parse("12:00:01.1  open  F=3  /x  0.000001"))
    }
}

final class AccessAttributorTests: XCTestCase {
    let cursor = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: "/Applications/Cursor.app", executables: ["Cursor"])
    let claude = ToolSpec(id: "claude-code", name: "Claude Code", mode: .block, executables: ["claude"])
    func p(_ pid: pid_t, _ ppid: pid_t, _ path: String, name: String? = nil) -> ProcessRecord {
        ProcessRecord(pid: pid, ppid: ppid, uid: 501, name: name ?? (path as NSString).lastPathComponent, path: path)
    }

    func testCandidatesIncludeDescendantsOfTools() {
        let procs = [p(1, 0, "/sbin/launchd"), p(10, 1, "/usr/local/bin/claude"), p(11, 10, "/bin/sh"), p(12, 11, "/bin/cat"), p(20, 1, "/usr/bin/vim")]
        let hits = ToolMatcher.hits(in: procs, tools: [claude])
        let c = AccessAttributor.candidates(procs: procs, hits: hits)
        XCTAssertEqual(c.map { $0.pid }, [10, 11, 12])
        XCTAssertTrue(c.allSatisfy { $0.tool.id == "claude-code" })
        XCTAssertEqual(AccessAttributor.candidates(procs: procs, hits: hits, ignoring: [12]).map { $0.pid }, [10, 11])
    }

    func testAttributesByExactNameAndByTruncatedPrefix() {
        let procs = [p(10, 1, "/Applications/Cursor.app/Contents/MacOS/Cursor"),
                     p(11, 10, "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)")]
        let c = AccessAttributor.candidates(procs: procs, hits: ToolMatcher.hits(in: procs, tools: [cursor]))
        let byExact = AccessAttributor.attribute(FSUsageRecord(time: "", call: "open", processName: "Cursor", tid: 1), candidates: c, hasThread: { _, _ in false })
        XCTAssertEqual(byExact?.pid, 10)
        let byPrefix = AccessAttributor.attribute(FSUsageRecord(time: "", call: "open", processName: "Cursor Helper (P", tid: 1), candidates: c, hasThread: { _, _ in false })
        XCTAssertEqual(byPrefix?.pid, 11)
        // A short name is never treated as a prefix: "Curs" is not Cursor.
        XCTAssertNil(AccessAttributor.attribute(FSUsageRecord(time: "", call: "open", processName: "Curs", tid: 1), candidates: c, hasThread: { _, _ in true }))
        XCTAssertNil(AccessAttributor.attribute(FSUsageRecord(time: "", call: "open", processName: "vim", tid: 1), candidates: c, hasThread: { _, _ in true }))
    }

    func testSameNameAcrossToolsIsResolvedByThreadOwner() {
        let procs = [p(10, 1, "/usr/local/bin/claude"), p(11, 10, "/bin/cat"), p(20, 1, "/Applications/Cursor.app/Contents/MacOS/Cursor"), p(21, 20, "/bin/cat")]
        let c = AccessAttributor.candidates(procs: procs, hits: ToolMatcher.hits(in: procs, tools: [cursor, claude]))
        let rec = FSUsageRecord(time: "", call: "read", processName: "cat", tid: 777)
        XCTAssertEqual(AccessAttributor.attribute(rec, candidates: c, hasThread: { pid, tid in pid == 21 && tid == 777 })?.pid, 21)
        XCTAssertEqual(AccessAttributor.attribute(rec, candidates: c, hasThread: { pid, tid in pid == 21 && tid == 777 })?.tool.id, "cursor")
        XCTAssertNil(AccessAttributor.attribute(rec, candidates: c, hasThread: { _, _ in false }), "two tools, thread gone: no guess")
        // Same name, several processes, one tool: the tool is certain even when the thread is gone.
        let one = AccessAttributor.candidates(procs: [p(10, 1, "/usr/local/bin/claude"), p(11, 10, "/bin/cat"), p(12, 10, "/bin/cat")], hits: ToolMatcher.hits(in: [p(10, 1, "/usr/local/bin/claude")], tools: [claude]))
        let a = AccessAttributor.attribute(rec, candidates: one, hasThread: { _, _ in false })
        XCTAssertEqual(a?.tool.id, "claude-code"); XCTAssertNil(a?.pid)
    }

    func testKernelThreadLookupOnSelf() {
        var tid: UInt64 = 0
        pthread_threadid_np(nil, &tid)
        XCTAssertEqual(csb_pid_has_thread(getpid(), tid), 1)
        XCTAssertEqual(csb_pid_has_thread(getpid(), tid &+ 0x7fff_ffff), 0)
    }
}

/// Feeds canned fs_usage records to the watcher.
final class FakeAccessSource: AccessSource {
    var queue: [FSUsageRecord] = []
    var ownPids: Set<pid_t> = []
    var failure: String?
    func drain() -> [FSUsageRecord] { defer { queue = [] }; return queue }
}

final class WatcherAccessTests: XCTestCase {
    func testAccessRecordsBecomeAttributedEventsWithCooldown() throws {
        let home = NSTemporaryDirectory() + "aib-acc-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let folder = NSTemporaryDirectory() + "aib-acc-\(getpid())"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // A real child process the scanner will see, matched as an alert-mode tool named after its binary.
        // Copied under a unique name (not "sleep") so the test is not flaky when other concurrent
        // sessions on this shared box happen to be running their own unrelated `sleep` processes,
        // which would make the tool-name match ambiguous and collapse pid attribution to nil.
        let binName = "aibslp\(getpid())"
        let binPath = NSTemporaryDirectory() + binName
        try? FileManager.default.removeItem(atPath: binPath)
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: binPath)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binPath)
        defer { try? FileManager.default.removeItem(atPath: binPath) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: binPath); child.arguments = ["30"]
        try child.run()
        defer { child.terminate() }
        var cfg = Config(protectedFolder: folder, tools: [ToolSpec(id: "sleepy", name: "Sleepy", mode: .alert, executables: [binName])])
        cfg.watcher.notify = false
        // notify stays on so banners are attached to events; postsBanners off keeps osascript quiet.
        let sink = EventSink(notify: true); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        let src = FakeAccessSource()
        src.ownPids = [4242]
        w.accessSource = src
        XCTAssertTrue(w.ignoredPids.contains(4242), "the fs_usage child is never a tool")
        var clock = Date(timeIntervalSince1970: 1_000)
        w.now = { clock }
        let real = Paths.realpath(folder)   // fs_usage reports resolved paths (/private/tmp/...)
        let notes = real + "/notes.txt"
        src.queue = [
            FSUsageRecord(time: "t", call: "open", fd: 5, flags: "R_____", path: notes, processName: binName, tid: 1),
            FSUsageRecord(time: "t", call: "read", fd: 5, processName: binName, tid: 1),          // path via the fd
            FSUsageRecord(time: "t", call: "open", fd: 6, flags: "R_____", path: "/etc/hosts", processName: binName, tid: 1),
            FSUsageRecord(time: "t", call: "stat64", path: notes, processName: binName, tid: 1),  // metadata: ignored
            FSUsageRecord(time: "t", call: "open", fd: 7, flags: "R_____", path: notes, processName: "vim", tid: 9), // not a tool
            FSUsageRecord(time: "t", call: "open", errno: 13, flags: "R_____", path: real + "/secret.txt", processName: binName, tid: 1),
        ]
        w.tick()
        let access = events.filter { $0.kind == "access" }
        XCTAssertEqual(access.count, 2, events.map { $0.line }.joined(separator: "\n"))
        XCTAssertEqual(access[0].tool, "sleepy"); XCTAssertEqual(access[0].path, notes); XCTAssertEqual(access[0].pid, child.processIdentifier)
        XCTAssertEqual(access[0].detail, "Sleepy read notes.txt"); XCTAssertNotNil(access[0].banner)
        XCTAssertTrue(access[0].line.contains("access tool=sleepy path=\(notes)"), access[0].line)
        XCTAssertTrue(access[1].detail.contains("was denied"), access[1].detail); XCTAssertNil(access[1].banner)
        // Same file again inside the cooldown: silent. After it: reported again.
        src.queue = [FSUsageRecord(time: "t", call: "open", fd: 8, flags: "R_____", path: notes, processName: binName, tid: 1)]
        w.tick()
        XCTAssertEqual(events.filter { $0.kind == "access" }.count, 2)
        clock = clock.addingTimeInterval(TimeInterval(cfg.watcher.accessCooldownSec + 1))
        src.queue = [FSUsageRecord(time: "t", call: "open", fd: 8, flags: "R_____", path: notes, processName: binName, tid: 1)]
        w.tick()
        XCTAssertEqual(events.filter { $0.kind == "access" }.count, 3)
        // The source dying is reported exactly once and the watcher keeps ticking.
        src.failure = "fs_usage exited (1)"
        w.tick(); w.tick()
        XCTAssertEqual(events.filter { $0.kind == "attribution-lost" }.count, 1)
    }
}

final class RootLockTests: XCTestCase {
    func testLockStateRoundTripsOwnerAndOldStateStillDecodes() throws {
        let st = LockState(folder: "/x", originalMode: 0o755, lockedAt: "now", originalUid: 501, originalGid: 20)
        let back = try JSONDecoder().decode(LockState.self, from: try JSONEncoder().encode(st))
        XCTAssertEqual(back, st)
        let old = try JSONDecoder().decode(LockState.self, from: #"{"folder":"/x","originalMode":493,"lockedAt":"t"}"#.data(using: .utf8)!)
        XCTAssertNil(old.originalUid)
    }

    func testPlainLockDoesNotRecordOwnerAndIsNotTamperedByOwnership() throws {
        let home = NSTemporaryDirectory() + "aib-rl-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let dir = NSTemporaryDirectory() + "aib-rl-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { chmod(dir, 0o755); try? FileManager.default.removeItem(atPath: dir) }
        let st = try FolderLock.lock(dir, takeOwnership: false)
        XCTAssertNil(st.originalUid)
        XCTAssertFalse(FolderLock.tampered(dir))
        XCTAssertTrue(try FolderLock.unlock(dir))
        XCTAssertEqual(Paths.owner(of: dir)?.uid, Int(getuid()))
    }
}

final class SystemLayoutTests: XCTestCase {
    func testRealLayoutPaths() {
        let l = SystemLayout()
        XCTAssertEqual(l.daemonPlistPath, "/Library/LaunchDaemons/dev.ai-barrier.watch.plist")
        XCTAssertEqual(l.binaryPath, "/Library/PrivilegedHelperTools/ai-barrier")
        XCTAssertEqual(l.configPath, "/etc/ai-barrier/config.json")
        XCTAssertEqual(l.eventLogPath, "/var/db/ai-barrier/events.log")
        XCTAssertEqual(l.notifyPlistPath(home: "/Users/me"), "/Users/me/Library/LaunchAgents/dev.ai-barrier.notify.plist")
        XCTAssertFalse(l.isHarness)
    }

    func testHarnessLayoutIsPrefixedAndRelabelled() {
        let l = SystemLayout.harness(root: "/tmp/x/")
        XCTAssertEqual(l.daemonLabel, "dev.ai-barrier.watch.harness")
        XCTAssertEqual(l.daemonPlistPath, "/tmp/x/Library/LaunchDaemons/dev.ai-barrier.watch.harness.plist")
        XCTAssertEqual(l.notifyPlistPath(home: "/Users/me"), "/tmp/x/LaunchAgents/dev.ai-barrier.notify.harness.plist")
        XCTAssertTrue(l.isHarness)
    }

    func testDaemonPlistShape() throws {
        let l = SystemLayout()
        let p = SystemInstall.daemonPlist(layout: l)
        let dict = try PropertyListSerialization.propertyList(from: p.data(using: .utf8)!, format: nil) as! [String: Any]
        XCTAssertEqual(dict["Label"] as? String, "dev.ai-barrier.watch")
        XCTAssertEqual(dict["ProgramArguments"] as? [String], ["/Library/PrivilegedHelperTools/ai-barrier", "watch", "--launchd", "--system", "--config", "/etc/ai-barrier/config.json"])
        XCTAssertEqual((dict["EnvironmentVariables"] as? [String: String])?["AI_BARRIER_HOME"], "/var/db/ai-barrier", "root's state must not land in /var/root/.ai-barrier")
        XCTAssertEqual(dict["UserName"] as? String, "root")
        XCTAssertEqual((dict["KeepAlive"] as? [String: Bool])?["SuccessfulExit"], false, "park on exit 0, respawn only on a crash")
        XCTAssertEqual(dict["RunAtLoad"] as? Bool, true); XCTAssertEqual(dict["StartOnMount"] as? Bool, true)
    }

    func testNotifyPlistShape() throws {
        let p = SystemInstall.notifyPlist(layout: SystemLayout(), home: "/Users/me")
        let dict = try PropertyListSerialization.propertyList(from: p.data(using: .utf8)!, format: nil) as! [String: Any]
        XCTAssertEqual(dict["Label"] as? String, "dev.ai-barrier.notify")
        XCTAssertEqual(dict["ProgramArguments"] as? [String], ["/Library/PrivilegedHelperTools/ai-barrier", "notify-agent", "--log", "/var/db/ai-barrier/events.log"])
        XCTAssertEqual(dict["StandardOutPath"] as? String, "/Users/me/Library/Logs/ai-barrier/notify.log")
    }

    func testInstallRefusesWithoutRoot() {
        let cfg = Config.makeDefault(folder: NSTemporaryDirectory())
        XCTAssertThrowsError(try SystemInstall.installFiles(config: cfg, layout: SystemLayout.harness(root: NSTemporaryDirectory() + "aib-sys"), sourceBinary: "/bin/ls"))
        XCTAssertThrowsError(try SystemInstall.uninstall(layout: SystemLayout.harness(root: NSTemporaryDirectory() + "aib-sys"), account: nil))
    }

    func testResolvingHomeRewritesTilde() {
        let cfg = Config.makeDefault(folder: "~/Documents/Private").resolvingHome("/Users/captain")
        XCTAssertEqual(cfg.protectedFolder, "/Users/captain/Documents/Private")
        XCTAssertEqual(Config.makeDefault(folder: "/abs/x").resolvingHome("/Users/captain").protectedFolder, "/abs/x")
    }

    func testAccountLookup() {
        let me = Account.lookup(uid: getuid())
        XCTAssertEqual(me?.home, Paths.home)
        XCTAssertEqual(Account.lookup(name: me!.name)?.uid, getuid())
        XCTAssertNil(Account.lookup(name: "no-such-user-ai-barrier"))
    }
}

final class DoctorTests: XCTestCase {
    func testShimOrderingOnPath() throws {
        let base = NSTemporaryDirectory() + "aib-doc-\(getpid())"
        let shimDir = base + "/shims", other = base + "/other"
        try FileManager.default.createDirectory(atPath: shimDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        for p in [shimDir + "/claude", other + "/claude", shimDir + "/cursor"] { try "#!/bin/sh\n".write(toFile: p, atomically: true, encoding: .utf8); chmod(p, 0o755) }
        let cfg = Config.makeDefault(folder: "/tmp/p")
        let installed = { (t: ToolSpec) in ["claude-code", "cursor"].contains(t.id) }
        // Shim dir first: everything passes except cursor-agent, which has no shim file.
        var c = Doctor.shimChecks(config: cfg, shimDir: shimDir, path: "\(shimDir):\(other):/usr/bin", installed: installed)
        XCTAssertEqual(c.map { "\($0.verdict.rawValue) \($0.name)" }, ["PASS shim dir on PATH", "PASS shim wins: claude", "PASS shim wins: cursor", "FAIL installed but not shimmed", "info not installed on this Mac"])
        XCTAssertTrue(c[3].detail.contains("cursor-agent (cursor)"))
        // Another dir first that ships `claude`: that shim loses.
        c = Doctor.shimChecks(config: cfg, shimDir: shimDir, path: "\(other):\(shimDir)", installed: installed)
        XCTAssertEqual(c[0].verdict, .warn)
        XCTAssertEqual(c.first { $0.name == "shim wins: claude" }?.verdict, .fail)
        XCTAssertTrue(c.first { $0.name == "shim wins: claude" }!.detail.contains(other + "/claude"))
        XCTAssertEqual(c.first { $0.name == "shim wins: cursor" }?.verdict, .pass)
        // Not on PATH at all.
        c = Doctor.shimChecks(config: cfg, shimDir: shimDir, path: "/usr/bin", installed: installed)
        XCTAssertEqual(c[0].verdict, .fail)
        XCTAssertFalse(c.contains { $0.name.hasPrefix("shim wins") })
    }

    func testOwnershipCheckFlagsUserOwnedAndWritable() throws {
        let f = NSTemporaryDirectory() + "aib-own-\(getpid())"
        try "x".write(toFile: f, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: f) }
        chmod(f, 0o644)
        let c = Doctor.ownership(f, wantMode: 0o644)
        XCTAssertEqual(c.verdict, Paths.isRoot ? .pass : .fail)
        if !Paths.isRoot { XCTAssertTrue(c.detail.contains("not root"), c.detail) }
        XCTAssertEqual(Doctor.ownership(f + ".missing", wantMode: 0o644).verdict, .fail)
        XCTAssertEqual(Doctor.ownership("/etc/hosts", wantMode: 0o644).verdict, .pass, "a real root-owned 644 file passes")
        XCTAssertEqual(Doctor.ownership("/bin/ls", wantMode: 0o644).verdict, .warn, "root-owned but a different (safe) mode is a warning")
    }

    func testSystemChecksWithoutInstallAreInformational() {
        let me = Account.lookup(uid: getuid())!
        let c = Doctor.systemChecks(layout: SystemLayout.harness(root: NSTemporaryDirectory() + "aib-none-\(getpid())"), account: me, config: nil)
        XCTAssertEqual(c.first?.verdict, .info)
        XCTAssertFalse(c.contains { $0.verdict == .fail })
    }

    func testSystemChecksOnAScratchInstallReportOwnershipHonestly() throws {
        // Lay the files down as this user (what a non-root install would look like) and confirm
        // doctor calls out every piece that is not root's.
        let root = NSTemporaryDirectory() + "aib-scratch-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let l = SystemLayout.harness(root: root)
        for d in [(l.daemonPlistPath as NSString).deletingLastPathComponent, l.helperDir, l.configDir, l.stateDir] {
            try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        }
        try SystemInstall.daemonPlist(layout: l).write(toFile: l.daemonPlistPath, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: l.binaryPath, atomically: true, encoding: .utf8)
        try Config.makeDefault(folder: root).encoded().write(to: URL(fileURLWithPath: l.configPath))
        let me = Account.lookup(uid: getuid())!
        let c = Doctor.systemChecks(layout: l, account: me, config: nil)
        let byName = Dictionary(c.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        XCTAssertEqual(byName["system install"]?.verdict, .pass)
        for n in ["owned by root: dev.ai-barrier.watch.harness.plist", "owned by root: ai-barrier", "owned by root: config.json", "owned by root: ai-barrier"] {
            XCTAssertEqual(byName[n]?.verdict, Paths.isRoot ? .pass : .fail, n)
        }
        XCTAssertEqual(byName["daemon"]?.verdict, .fail, "harness label is not loaded")
        XCTAssertEqual(byName["notify agent"]?.verdict, .warn)
    }

    func testSystemChecksReportToolPolicyDrift() throws {
        let root = NSTemporaryDirectory() + "aib-drift-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let layout = SystemLayout.harness(root: root)
        for dir in [(layout.daemonPlistPath as NSString).deletingLastPathComponent,
                    layout.helperDir, layout.configDir, layout.stateDir] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        try SystemInstall.daemonPlist(layout: layout).write(toFile: layout.daemonPlistPath, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(toFile: layout.binaryPath, atomically: true, encoding: .utf8)
        let system = Config.makeDefault(folder: root + "/protected")
        try system.encoded().write(to: URL(fileURLWithPath: layout.configPath))
        var user = system
        user.tools[0].mode = .off

        let checks = Doctor.systemChecks(layout: layout, account: Account.lookup(uid: getuid())!, config: user)

        XCTAssertEqual(checks.first { $0.name == "config drift" }?.verdict, .warn)
    }
}

final class NotifyAgentTests: XCTestCase {
    func testTailsOnlyNewLinesAndSurvivesTruncation() throws {
        let log = NSTemporaryDirectory() + "aib-notify-\(getpid()).log"
        defer { try? FileManager.default.removeItem(atPath: log) }
        let enc = JSONEncoder()
        func line(_ e: Event) -> Data { try! enc.encode(e) + "\n".data(using: .utf8)! }
        try line(Event(kind: "old", detail: "history", banner: "should not replay")).write(to: URL(fileURLWithPath: log))
        let sink = EventSink(notify: false)
        let agent = NotifyAgent(logPath: log, sink: sink)
        agent.seekToEnd()
        XCTAssertTrue(agent.poll().isEmpty)
        let h = FileHandle(forWritingAtPath: log)!; h.seekToEndOfFile()
        h.write(line(Event(kind: "access", tool: "cursor", path: "/p/notes.txt", detail: "Cursor read notes.txt", banner: "Cursor read notes.txt in p")))
        h.write(line(Event(kind: "tool-stopped", tool: "cursor", detail: "Cursor exited")))
        h.write("{\"partial\":".data(using: .utf8)!)
        h.closeFile()
        let got = agent.poll()
        XCTAssertEqual(got.map { $0.kind }, ["access", "tool-stopped"])
        XCTAssertEqual(got[0].banner, "Cursor read notes.txt in p")
        XCTAssertEqual(got[0].path, "/p/notes.txt")
        XCTAssertTrue(agent.poll().isEmpty, "a half-written line waits for its newline")
        let h2 = FileHandle(forWritingAtPath: log)!; h2.seekToEndOfFile(); h2.write("1}\n".data(using: .utf8)!); h2.closeFile()
        XCTAssertTrue(agent.poll().isEmpty, "completed but not an Event: skipped")
        // Truncation (log rotated): start over from the top of the new file.
        try line(Event(kind: "fresh", detail: "after rotate", banner: "b")).write(to: URL(fileURLWithPath: log))
        XCTAssertEqual(agent.poll().map { $0.kind }, ["fresh"])
    }

    func testEventLineOrderAndDecode() {
        let e = Event(kind: "access", tool: "cursor", path: "/p/notes.txt", pid: 7, detail: "Cursor read notes.txt", banner: "x")
        XCTAssertTrue(e.line.hasSuffix("] access tool=cursor path=/p/notes.txt pid=7 Cursor read notes.txt"), e.line)
        let json = String(decoding: try! JSONEncoder().encode(e), as: UTF8.self)
        XCTAssertEqual(Event.decode(line: json)?.banner, "x")
        XCTAssertNil(Event.decode(line: "not json"))
    }
}
