import XCTest
@testable import AIBarrierKit

final class ConfigTests: XCTestCase {
    func testDefaultConfigRoundTrips() throws {
        let cfg = Config.makeDefault(folder: "~/Documents/Private")
        let data = try cfg.encoded()
        let back = try Config.decode(data)
        XCTAssertEqual(cfg, back)
        XCTAssertEqual(back.tools.map { $0.id }, ["claude-code", "cursor", "chatgpt", "codex"])
    }

    func testMinimalConfigFillsDefaults() throws {
        let json = """
        {"protectedFolder": "/tmp/p", "tools": [{"id": "x"}]}
        """.data(using: .utf8)!
        let cfg = try Config.decode(json)
        XCTAssertEqual(cfg.tools[0].mode, .alert)
        XCTAssertEqual(cfg.tools[0].name, "x")
        XCTAssertEqual(cfg.watcher.pollIntervalMs, 500)
        XCTAssertEqual(cfg.watcher.blockAction, .lock)
    }

    func testTildeExpansion() {
        let cfg = Config.makeDefault(folder: "~/x")
        XCTAssertEqual(cfg.folder, Paths.home + "/x")
    }

    func testRejectsHomeAndRoot() {
        XCTAssertThrowsError(try Config.makeDefault(folder: "/").validate())
        XCTAssertThrowsError(try Config.makeDefault(folder: "~").validate())
        XCTAssertThrowsError(try Config.makeDefault(folder: "relative/path").validate())
    }

    func testRejectsDuplicateIds() {
        var cfg = Config.makeDefault(folder: "/tmp/p")
        cfg.tools.append(cfg.tools[0])
        XCTAssertThrowsError(try cfg.validate())
    }
}

final class SandboxProfileTests: XCTestCase {
    func testProfileDeniesFolderAndRealpath() {
        let p = Sandbox.profile(protecting: "/tmp/protected")
        XCTAssertTrue(p.hasPrefix("(version 1)\n(allow default)\n"))
        XCTAssertTrue(p.contains("(deny file-read* file-write* (subpath \"/tmp/protected\"))"))
        XCTAssertTrue(p.contains("(subpath \"/private/tmp/protected\"))"), "symlink-resolved twin must be denied too")
    }

    func testProfileEscapesQuotes() {
        let p = Sandbox.profile(protecting: "/x/we\"ird")
        XCTAssertTrue(p.contains("/x/we\\\"ird"))
    }

    func testKernelDeniesSandboxedChild() throws {
        let dir = NSTemporaryDirectory() + "aib-test-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/f.txt"
        try "hello".write(toFile: file, atomically: true, encoding: .utf8)
        let (denied, out) = try Sandbox.runCaptured(profile: Sandbox.profile(protecting: dir), argv: ["/bin/cat", file])
        XCTAssertNotEqual(denied, 0)
        XCTAssertTrue(out.contains("not permitted"), out)
        let (ok, out2) = try Sandbox.runCaptured(profile: Sandbox.profile(protecting: dir), argv: ["/bin/echo", "fine"])
        XCTAssertEqual(ok, 0); XCTAssertEqual(out2, "fine\n")
    }

    func testSandboxOracleOnSelf() {
        // The test runner is not sandboxed and may read its own binary.
        XCTAssertFalse(Sandbox.isSandboxed(pid: getpid()))
        XCTAssertTrue(Sandbox.mayRead(pid: getpid(), path: "/etc/hosts"))
    }
}

final class MatcherTests: XCTestCase {
    let tools = Config.defaultTools()
    func rec(_ path: String, name: String? = nil) -> ProcessRecord {
        ProcessRecord(pid: 1, ppid: 0, uid: 0, name: name ?? (path as NSString).lastPathComponent, path: path)
    }

    func testMatchesClaudeCodeVersionedBinary() {
        let p = rec("/Users/me/.local/share/claude/versions/2.1.258", name: "claude")
        XCTAssertEqual(ToolMatcher.match(p, tools: tools)?.id, "claude-code")
    }

    func testMatchesCursorHelpersByAppPath() {
        let p = rec("/Applications/Cursor.app/Contents/Frameworks/Cursor Helper (Plugin).app/Contents/MacOS/Cursor Helper (Plugin)")
        XCTAssertEqual(ToolMatcher.match(p, tools: tools)?.id, "cursor")
    }

    func testMatchesChatGPT() {
        XCTAssertEqual(ToolMatcher.match(rec("/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"), tools: tools)?.id, "chatgpt")
        XCTAssertEqual(ToolMatcher.match(rec("/Applications/ChatGPT.app/Contents/Resources/codex"), tools: tools)?.id, "chatgpt")
    }

    func testStandaloneCodexIsItsOwnTool() {
        let p = rec("/Users/me/.npm-global/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin/codex/codex", name: "codex")
        XCTAssertEqual(ToolMatcher.match(p, tools: tools)?.id, "codex")
    }

    func testIgnoresUnrelatedAndOffTools() {
        XCTAssertNil(ToolMatcher.match(rec("/usr/bin/vim"), tools: tools))
        XCTAssertNil(ToolMatcher.match(rec("/System/Library/CursorUIViewService.xpc/Contents/MacOS/CursorUIViewService"), tools: tools))
        var off = tools; off[0].mode = .off
        let hits = ToolMatcher.hits(in: [rec("/Users/me/.local/share/claude/versions/2.1.258", name: "claude")], tools: off)
        XCTAssertTrue(hits.isEmpty)
    }

    func testIgnoredPids() {
        let hits = ToolMatcher.hits(in: [rec("/Applications/Cursor.app/Contents/MacOS/Cursor")], tools: tools, ignoring: [1])
        XCTAssertTrue(hits.isEmpty)
    }
}

final class PathTests: XCTestCase {
    func testIsInside() {
        XCTAssertTrue(Paths.isInside("/a/b/c", folder: "/a/b"))
        XCTAssertTrue(Paths.isInside("/a/b", folder: "/a/b/"))
        XCTAssertFalse(Paths.isInside("/a/bc", folder: "/a/b"))
        XCTAssertFalse(Paths.isInside("/a", folder: "/a/b"))
    }
}

final class FolderLockTests: XCTestCase {
    func testLockUnlockRestoresMode() throws {
        let home = NSTemporaryDirectory() + "aib-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let dir = NSTemporaryDirectory() + "aib-lock-\(getpid())"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { chmod(dir, 0o755); try? FileManager.default.removeItem(atPath: dir) }
        chmod(dir, 0o750)
        XCTAssertFalse(FolderLock.isLocked(dir))
        try FolderLock.lock(dir)
        XCTAssertTrue(FolderLock.isLocked(dir))
        XCTAssertEqual(Paths.mode(of: dir), 0)
        XCTAssertFalse(FolderLock.tampered(dir))
        chmod(dir, 0o700)
        XCTAssertTrue(FolderLock.tampered(dir))
        try FolderLock.lock(dir)   // re-lock keeps the ORIGINAL mode on record
        XCTAssertEqual(Paths.mode(of: dir), 0)
        XCTAssertTrue(try FolderLock.unlock(dir))
        XCTAssertEqual(Paths.mode(of: dir), 0o750)
        XCTAssertFalse(FolderLock.isLocked(dir))
    }
}

final class InstallerTests: XCTestCase {
    func testShimScriptShape() {
        let t = Config.defaultTools()[0]
        let s = Installers.shimScript(tool: t, command: "claude", barrier: "/opt/ai-barrier")
        XCTAssertTrue(s.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(s.contains("exec \"/opt/ai-barrier\" run --tool claude-code -- claude \"$@\""))
    }
}
