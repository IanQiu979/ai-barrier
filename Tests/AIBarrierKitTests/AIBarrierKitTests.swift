import XCTest
@testable import AIBarrierKit

final class ConfigTests: XCTestCase {
    func testMultiFolderConfigRoundTripsAndSelectsByPathOrUniqueName() throws {
        let cfg = Config(
            folders: [
                ProtectedFolder(path: "/tmp/client-a"),
                ProtectedFolder(path: "/tmp/client-b", mode: .closedUntilHuman,
                                vault: VaultConfig(image: "/tmp/client-b.sparsebundle")),
            ],
            tools: Config.defaultTools()
        )

        let data = try cfg.encoded()
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains("\"folders\""))
        XCTAssertFalse(json.contains("\"protectedFolder\""), "new configs use only the list schema")
        let back = try Config.decode(data)
        XCTAssertEqual(back, cfg)
        XCTAssertEqual(try back.folder(matching: "/tmp/client-a").path, "/tmp/client-a")
        XCTAssertEqual(try back.folder(matching: "client-b").path, "/tmp/client-b")
        XCTAssertThrowsError(try back.folder(matching: nil), "a target is required when more than one folder exists")
    }

    func testLegacySingleFolderConfigMigratesToListOnEncode() throws {
        let legacy = #"{"protectedFolder":"/tmp/legacy","mode":"closed-until-human","vault":{"image":"/tmp/legacy.sparsebundle"},"tools":[]}"#
        let cfg = try Config.decode(Data(legacy.utf8))
        XCTAssertEqual(cfg.folders, [ProtectedFolder(path: "/tmp/legacy", mode: .closedUntilHuman,
                                                     vault: VaultConfig(image: "/tmp/legacy.sparsebundle"))])
        let encoded = String(decoding: try cfg.encoded(), as: UTF8.self)
        XCTAssertTrue(encoded.contains("\"folders\""))
        XCTAssertFalse(encoded.contains("\"protectedFolder\""))
    }

    func testEmptyFoldersIsValidOnlyWhenTheVaultStoreExists() throws {
        let probe = Config.vaultStoreExists
        defer { Config.vaultStoreExists = probe }
        let empty = Data(#"{"folders":[],"tools":[]}"#.utf8)
        Config.vaultStoreExists = { false }
        XCTAssertThrowsError(try Config(folders: [], tools: []).validate()) { XCTAssertTrue("\($0)".contains("folders is empty"), "\($0)") }
        XCTAssertThrowsError(try Config.decode(empty))
        Config.vaultStoreExists = { true }
        XCTAssertNoThrow(try Config(folders: [], tools: []).validate())
        XCTAssertEqual(try Config.decode(empty).folders.count, 0)
        XCTAssertNil(Watcher.parkReason(config: Config(folders: [], tools: []), isDirectory: { _ in false }), "nothing to park on: the store is watched")
        XCTAssertNotNil(Watcher.parkReason(config: Config(protectedFolder: "/tmp/gone", tools: []), isDirectory: { _ in false }))
        XCTAssertNil(Watcher.parkReason(config: Config(folders: [ProtectedFolder(path: "/tmp/gone"), ProtectedFolder(path: "/tmp/here")], tools: []),
                                        isDirectory: { $0 == "/tmp/here" }), "one present folder is enough to run")
    }

    func testRejectsDuplicateAndNestedFolders() {
        XCTAssertThrowsError(try Config(folders: [ProtectedFolder(path: "/tmp/a"), ProtectedFolder(path: "/tmp/a")], tools: []).validate())
        XCTAssertThrowsError(try Config(folders: [ProtectedFolder(path: "/tmp/a"), ProtectedFolder(path: "/tmp/a/inside")], tools: []).validate())
    }

    func testRejectsTwoVaultFoldersSharingOneImage() {
        let image = "/tmp/shared.sparsebundle"
        let config = Config(folders: [
            ProtectedFolder(path: "/tmp/one", mode: .closedUntilHuman, vault: VaultConfig(image: image)),
            ProtectedFolder(path: "/tmp/two", mode: .closedUntilHuman, vault: VaultConfig(image: image)),
        ], tools: [])
        XCTAssertThrowsError(try config.validate(), "one encrypted image cannot back two independent mount points")

        let crossNested = Config(folders: [
            ProtectedFolder(path: "/tmp/one", mode: .closedUntilHuman,
                            vault: VaultConfig(image: "/tmp/two/hidden.sparsebundle")),
            ProtectedFolder(path: "/tmp/two"),
        ], tools: [])
        XCTAssertThrowsError(try crossNested.validate(), "a vault image cannot hide inside any protected folder")
    }

    func testDefaultConfigRoundTrips() throws {
        let cfg = Config.makeDefault(folder: "~/Documents/Private")
        let data = try cfg.encoded()
        let back = try Config.decode(data)
        XCTAssertEqual(cfg, back)
        XCTAssertEqual(back.tools.map { $0.id }, ["claude-code", "cursor", "chatgpt", "codex", "opencode", "qwen", "kimi", "pi", "gemini", "github-copilot", "windsurf", "zed", "warp-agent"])
        XCTAssertTrue(back.tools.allSatisfy { $0.blockAction == nil }, "no per-tool override by default")
    }

    func testPerToolBlockActionRoundTripsAndWins() throws {
        var cfg = Config.makeDefault(folder: "/tmp/p")
        cfg.tools[1].blockAction = .kill
        let back = try Config.decode(try cfg.encoded())
        XCTAssertEqual(back.tools[1].blockAction, .kill)
        XCTAssertEqual(Watcher.effectiveAction(for: back.tools[1], config: back), .kill)
        XCTAssertEqual(Watcher.effectiveAction(for: back.tools[0], config: back), .lock, "others follow the global default")
        let minimal = try Config.decode(#"{"protectedFolder":"/tmp/p","tools":[{"id":"x","mode":"block","blockAction":"kill"}]}"#.data(using: .utf8)!)
        XCTAssertEqual(minimal.tools[0].blockAction, .kill)
    }

    func testElectronAppsLaunchWithoutTheirOwnSandbox() {
        for id in ["claude-code", "cursor", "chatgpt", "windsurf"] {
            XCTAssertEqual(Config.makeDefault(folder: "/tmp/p").tool(id: id)?.launchArgs, ["--no-sandbox"], id)
        }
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
        XCTAssertEqual(cfg.watcher.lockedPollIntervalMs, 100)
    }

    func testRejectsTooFastLockedPoll() {
        var cfg = Config.makeDefault(folder: "/tmp/p")
        cfg.watcher.lockedPollIntervalMs = 5
        XCTAssertThrowsError(try cfg.validate())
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

    func testRejectsAnAncestorOfHome() {
        let home = Paths.realpath(Paths.home)
        let ancestor = (home as NSString).deletingLastPathComponent
        guard ancestor != home, ancestor.hasPrefix("/") else { return }
        XCTAssertThrowsError(try Config.makeDefault(folder: ancestor).validate())
    }

    func testRejectsDuplicateIds() {
        var cfg = Config.makeDefault(folder: "/tmp/p")
        cfg.tools.append(cfg.tools[0])
        XCTAssertThrowsError(try cfg.validate())
    }
}

final class SandboxProfileTests: XCTestCase {
    func testProfileDeniesEveryConfiguredFolderAndVaultImage() {
        let cfg = Config(
            folders: [
                ProtectedFolder(path: "/tmp/one"),
                ProtectedFolder(path: "/tmp/two", mode: .closedUntilHuman,
                                vault: VaultConfig(image: "/tmp/two.sparsebundle")),
            ],
            tools: []
        )
        let profile = Sandbox.profile(for: cfg)
        for path in ["/tmp/one", "/private/tmp/one", "/tmp/two", "/private/tmp/two",
                     "/tmp/two.sparsebundle", "/private/tmp/two.sparsebundle"] {
            XCTAssertTrue(profile.contains("(subpath \"\(path)\")"), "missing deny for \(path)\n\(profile)")
        }
        XCTAssertEqual(profile.components(separatedBy: #"(regex #"^/dev/r?disk[0-9]")"#).count - 1, 1,
                       "raw disks are denied once whenever any configured folder is a vault")
    }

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

    /// Every configured folder must actually be denied by the kernel, not merely mentioned in the
    /// profile text: each folder gets its own probe file, and a sibling outside the config proves
    /// the profile is not simply denying everything.
    func testKernelDeniesEveryConfiguredFolder() throws {
        let root = NSTemporaryDirectory() + "aib-multi-\(getpid())"
        try? FileManager.default.removeItem(atPath: root)
        defer { try? FileManager.default.removeItem(atPath: root) }
        var probes: [String] = []
        for name in ["one", "two", "three"] {
            let dir = root + "/" + name
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let probe = dir + "/probe.txt"
            try "secret-\(name)".write(toFile: probe, atomically: true, encoding: .utf8)
            probes.append(probe)
        }
        let open = root + "/open"
        try FileManager.default.createDirectory(atPath: open, withIntermediateDirectories: true)
        let openProbe = open + "/probe.txt"
        try "public".write(toFile: openProbe, atomically: true, encoding: .utf8)

        let cfg = Config(
            folders: [
                ProtectedFolder(path: root + "/one"),
                ProtectedFolder(path: root + "/two"),
                ProtectedFolder(path: root + "/three"),
            ],
            tools: []
        )
        let profile = Sandbox.profile(for: cfg)
        for probe in probes {
            let (status, out) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", probe])
            XCTAssertNotEqual(status, 0, "the kernel let a sandboxed process read \(probe)\n\(out)")
            XCTAssertTrue(out.contains("not permitted"), "\(probe): \(out)")
        }
        let (ok, out) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", openProbe])
        XCTAssertEqual(ok, 0, out)
        XCTAssertEqual(out, "public")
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

    func testMatchesOpencodeByPathPatternDespiteExeSuffix() {
        // The published binary's basename is "opencode.exe" (its per-platform build naming), not
        // "opencode" — the PATH shim's name — so this only matches via pathPatterns.
        let p = rec("/Users/me/.npm-global/lib/node_modules/opencode-ai/bin/opencode.exe")
        XCTAssertEqual(ToolMatcher.match(p, tools: tools)?.id, "opencode")
    }

    func testInterpreterProcessesMatchByScript() {
        // `qwen` on PATH is an npm bin symlink to a JS entrypoint; the kernel sees `node <symlink>`.
        let node = "/opt/homebrew/bin/node"
        let byBasename = ProcessRecord(pid: 1, ppid: 0, uid: 501, name: "node", path: node, args: [node, "/Users/me/.npm-global/bin/qwen"])
        XCTAssertEqual(ToolMatcher.match(byBasename, tools: tools)?.id, "qwen")
        let byPackagePath = ProcessRecord(pid: 2, ppid: 0, uid: 501, name: "node", path: node,
                                          args: ["node", "--enable-source-maps", "/Users/me/.npm-global/lib/node_modules/@moonshot-ai/kimi-code/dist/main.mjs", "--yolo"])
        XCTAssertEqual(ToolMatcher.match(byPackagePath, tools: tools)?.id, "kimi")
        let pi = ProcessRecord(pid: 3, ppid: 0, uid: 501, name: "node", path: node, args: [node, "/Users/me/.npm-global/lib/node_modules/@earendil-works/pi-coding-agent/dist/bundle/cli.js"])
        XCTAssertEqual(ToolMatcher.match(pi, tools: tools)?.id, "pi")
        // A random binary called `pi`, or node running some other script, is not a tool.
        XCTAssertNil(ToolMatcher.match(rec("/usr/local/bin/pi"), tools: tools))
        XCTAssertNil(ToolMatcher.match(ProcessRecord(pid: 4, ppid: 0, uid: 501, name: "node", path: node, args: [node, "/Users/me/proj/server.js"]), tools: tools))
        // Only interpreters are attributed by their arguments: an editor opening the qwen entrypoint is not qwen.
        XCTAssertNil(ToolMatcher.match(ProcessRecord(pid: 5, ppid: 0, uid: 501, name: "vim", path: "/usr/bin/vim", args: ["vim", "/Users/me/.npm-global/bin/qwen"]), tools: tools))
        // Relative script paths cannot be attributed (no cwd), so they are ignored rather than guessed.
        XCTAssertNil(ToolMatcher.match(ProcessRecord(pid: 6, ppid: 0, uid: 501, name: "node", path: node, args: [node, "qwen"]), tools: tools))
    }

    func testMatchesM4CatalogEntries() {
        let node = "/opt/homebrew/bin/node"
        let cases: [(ProcessRecord, String)] = [
            (ProcessRecord(pid: 10, ppid: 0, uid: 501, name: "node", path: node,
                           args: [node, "/Users/me/.npm-global/lib/node_modules/@github/copilot/index.js"]), "github-copilot"),
            (rec("/Applications/Windsurf.app/Contents/Frameworks/Windsurf Helper (Plugin).app/Contents/MacOS/Windsurf Helper (Plugin)"), "windsurf"),
            (rec("/Applications/Zed.app/Contents/MacOS/zed"), "zed"),
            (rec("/opt/homebrew/bin/oz"), "warp-agent"),
        ]
        for (process, expected) in cases {
            XCTAssertEqual(ToolMatcher.match(process, tools: tools)?.id, expected, process.path)
        }
    }

    func testM4CatalogStillNeverMatchesNonInterpreterArgv() {
        let vim = ProcessRecord(pid: 20, ppid: 0, uid: 501, name: "vim", path: "/usr/bin/vim",
                                args: ["vim", "/Users/me/.npm-global/lib/node_modules/@github/copilot/index.js"])
        XCTAssertNil(ToolMatcher.match(vim, tools: tools))
        // Copilot shares VS Code's one extension host with every other extension, so neither the
        // host nor a renderer may be matched: doing so would call any VS Code user an agent.
        for helper in ["Code Helper (Plugin)", "Code Helper (Renderer)"] {
            XCTAssertNil(ToolMatcher.match(rec("/Applications/Visual Studio Code.app/Contents/Frameworks/\(helper).app/Contents/MacOS/\(helper)"), tools: tools),
                         helper)
        }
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
    func testWatcherLocksAndRestoresEveryPlainFolder() throws {
        let home = NSTemporaryDirectory() + "aib-multi-watch-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        let root = NSTemporaryDirectory() + "aib-multi-watch-\(getpid())"
        let first = root + "/first", second = root + "/second"
        try FileManager.default.createDirectory(atPath: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        defer {
            _ = try? FolderLock.unlockAll()
            chmod(first, 0o755); chmod(second, 0o755)
            unsetenv("AI_BARRIER_HOME")
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: root)
        }
        let executable = ProcessInfo.processInfo.arguments[0]
        let basename = (executable as NSString).lastPathComponent
        let config = Config(folders: [ProtectedFolder(path: first), ProtectedFolder(path: second)],
                            tools: [ToolSpec(id: "test-runner", name: "Test runner", mode: .block,
                                             executables: [basename])])
        let sink = EventSink(notify: false); sink.quiet = true
        let watcher = Watcher(config: config, sink: sink)
        watcher.ignoredPids = []
        var running = true
        watcher.snapshot = { _ in
            running ? [ProcessRecord(pid: getpid(), ppid: getppid(), uid: Int(getuid()),
                                     name: basename, path: executable)] : []
        }

        let active = watcher.tick()
        XCTAssertTrue(active.locked)
        XCTAssertTrue(FolderLock.isLocked(first)); XCTAssertTrue(FolderLock.isLocked(second))
        XCTAssertEqual(Set(FolderLock.states().map(\.folder)), Set([first, second]))

        running = false
        let idle = watcher.tick()
        XCTAssertFalse(idle.locked)
        XCTAssertFalse(FolderLock.isLocked(first)); XCTAssertFalse(FolderLock.isLocked(second))
        XCTAssertEqual(Paths.mode(of: first), 0o755); XCTAssertEqual(Paths.mode(of: second), 0o755)
    }

    func testTwoLocksCoexistAndRestoreIndependently() throws {
        let home = NSTemporaryDirectory() + "aib-multi-lock-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        let root = NSTemporaryDirectory() + "aib-multi-lock-\(getpid())"
        let first = root + "/first", second = root + "/second"
        try FileManager.default.createDirectory(atPath: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: true)
        chmod(first, 0o750); chmod(second, 0o700)
        defer {
            _ = try? FolderLock.unlockAll()
            chmod(first, 0o755); chmod(second, 0o755)
            unsetenv("AI_BARRIER_HOME")
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: root)
        }

        try FolderLock.lock(first)
        try FolderLock.lock(second)
        XCTAssertEqual(Set(FolderLock.states().map(\.folder)), Set([first, second]))
        XCTAssertTrue(FolderLock.isLocked(first)); XCTAssertTrue(FolderLock.isLocked(second))

        XCTAssertTrue(try FolderLock.unlock(first))
        XCTAssertEqual(Paths.mode(of: first), 0o750)
        XCTAssertFalse(FolderLock.isLocked(first)); XCTAssertTrue(FolderLock.isLocked(second))
        XCTAssertEqual(FolderLock.state(for: second)?.originalMode, 0o700)
        XCTAssertTrue(try FolderLock.unlock(second))
        XCTAssertEqual(Paths.mode(of: second), 0o700)
        XCTAssertTrue(FolderLock.states().isEmpty)
    }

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

final class LauncherRelayTests: XCTestCase {
    private let info: [String: Any] = [
        Installers.launcherBarrierPathKey: "/opt/ai-barrier",
        Installers.launcherToolIDKey: "cursor",
        Installers.launcherConfigPathKey: "/tmp/custom.json",
        Installers.launcherHomeKey: "/tmp/barrier-home",
    ]

    func testInvocationIsReadFromTheBundleAndAlwaysEndsTheFlags() throws {
        let invocation = try XCTUnwrap(LauncherInvocation.from(info: info))
        XCTAssertEqual(invocation, LauncherInvocation(barrier: "/opt/ai-barrier", toolId: "cursor",
                                                      configPath: "/tmp/custom.json", home: "/tmp/barrier-home"))
        XCTAssertEqual(invocation.arguments(passthrough: ["--weird-doc.txt"]),
                       ["launch", "cursor", "--config", "/tmp/custom.json", "--", "--weird-doc.txt"])
        XCTAssertEqual(LauncherInvocation(barrier: "/b", toolId: "cursor").arguments(passthrough: []),
                       ["launch", "cursor", "--"])
        XCTAssertNil(LauncherInvocation.from(info: [Installers.launcherToolIDKey: "cursor"]))
    }

    func testAGetURLArrivingAfterTheFallbackLaunchIsStillForwarded() {
        let relay = LauncherRelay(lateURLGrace: 5)

        let fallback = relay.handle(.idleDeadline)
        XCTAssertEqual(fallback.passthrough, [])
        XCTAssertEqual(fallback.terminateAfter, 5, "the wrapper stays alive so a late GetURL can still arrive")

        let late = relay.handle(.url("aibm4://launch/probe"))
        XCTAssertEqual(late.passthrough, ["aibm4://launch/probe"],
                       "a URL delivered after the fallback launch must reach the barrier, not be dropped")
        XCTAssertEqual(late.terminateAfter, 0)
        XCTAssertNil(late.note)
    }

    func testAGetURLThatWinsTheRaceSuppressesTheFallbackLaunch() {
        let relay = LauncherRelay()

        XCTAssertEqual(relay.handle(.url("aibm4://launch/probe")).passthrough, ["aibm4://launch/probe"])
        let deadline = relay.handle(.idleDeadline)
        XCTAssertNil(deadline.passthrough, "the URL launch already happened; a bare second launch would open a stray window")
        XCTAssertNil(deadline.terminateAfter)
    }

    /// While the wrapper waits out the grace window, LaunchServices answers a second launch by name
    /// with `kAEReopenApplication` instead of starting a new wrapper. Dropping it would make the
    /// second Spotlight launch do nothing at all.
    func testAReopenDuringTheGraceWindowStillReachesTheBarrier() {
        let relay = LauncherRelay(lateURLGrace: 5)
        XCTAssertEqual(relay.handle(.idleDeadline).terminateAfter, 5)

        let reopen = relay.handle(.reopen)
        XCTAssertEqual(reopen.passthrough, [], "a repeat launch by name must reach `ai-barrier launch` again")
        XCTAssertNotNil(reopen.terminateAfter, "the wrapper must still be scheduled to exit")

        let second = relay.handle(.reopen)
        XCTAssertEqual(second.passthrough, [], "every reopen is a fresh user action, not a duplicate event")
        XCTAssertNil(second.note)
    }

    func testARepeatedEventIsReportedRatherThanSilentlySwallowed() {
        let relay = LauncherRelay()

        XCTAssertEqual(relay.handle(.url("aibm4://launch/probe")).passthrough, ["aibm4://launch/probe"])
        let repeated = relay.handle(.url("aibm4://launch/probe"))
        XCTAssertNil(repeated.passthrough)
        XCTAssertNotNil(repeated.note, "a launch event that is not forwarded must be logged")
    }

    func testArgvAndOpenFilesDocumentsAreForwardedAndEndTheWrapper() {
        let relay = LauncherRelay()

        let argv = relay.handle(.launchArguments(["/tmp/a.txt"]))
        XCTAssertEqual(argv.passthrough, ["/tmp/a.txt"])
        XCTAssertEqual(argv.terminateAfter, 0)
        XCTAssertEqual(relay.handle(.openFiles(["/tmp/b.txt"])).passthrough, ["/tmp/b.txt"])
        XCTAssertNil(relay.handle(.openFiles([])).passthrough)
        XCTAssertNil(relay.handle(.launchArguments([])).passthrough,
                     "an argument-free start waits for the deadline instead of launching twice")
    }
}

final class InstallerTests: XCTestCase {
    private func makeFakeApp(_ path: String, version: String = "1") throws {
        try FileManager.default.createDirectory(atPath: path + "/Contents/Resources", withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "CFBundleIdentifier": "test.fake.original",
            "CFBundleName": "Fake",
            "CFBundleVersion": version,
            "CFBundleIconFile": "Fake.icns",
            "CFBundleDocumentTypes": [[
                "CFBundleTypeName": "Plain text",
                "CFBundleTypeExtensions": ["txt"],
                "CFBundleTypeRole": "Editor",
            ]],
            "CFBundleURLTypes": [[
                "CFBundleURLName": "Fake",
                "CFBundleURLSchemes": ["fake"],
            ]],
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: path + "/Contents/Info.plist"))
        try "icns".write(toFile: path + "/Contents/Resources/Fake.icns", atomically: true, encoding: .utf8)
    }

    /// An `ai-barrier` with its `ai-barrier-launcher` sibling, the layout every wrapper records and
    /// the barrier verifies a wrapper's executable against.
    /// The wrapper-recognition the watcher runs, with the two things it needs passed in rather than
    /// read out of the running process's own home: the helper this barrier installs and the state
    /// dir holding its install records.
    private func barrierLauncherPredicate(helper: String, stateDir: String) -> (ProcessRecord) -> Bool {
        { Installers.isBarrierLauncherExecutable($0.path, helper: helper, stateDir: stateDir) }
    }

    /// Stands in for a compiled `ai-barrier-launcher`: different bytes per build, and every build
    /// carries the marker the barrier identifies its own wrapper by.
    private func helperBinary(build: String) -> String {
        "compiled-launcher-helper build \(build)\n" + Installers.launcherHelperMarker + "\n"
    }

    private func installedBarrier(in bin: String) throws -> String {
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let barrier = bin + "/ai-barrier"
        let helper = bin + "/ai-barrier-launcher"
        try "barrier".write(toFile: barrier, atomically: true, encoding: .utf8)
        try helperBinary(build: "A").write(toFile: helper, atomically: true, encoding: .utf8)
        chmod(helper, 0o755)
        return barrier
    }

    private func plist(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
    }

    func testShimScriptShape() {
        let t = Config.defaultTools()[0]
        let s = Installers.shimScript(tool: t, command: "claude", barrier: "/opt/ai-barrier")
        XCTAssertTrue(s.hasPrefix("#!/bin/sh\n"))
        XCTAssertTrue(s.contains("exec \"/opt/ai-barrier\" run --tool claude-code -- claude \"$@\""))
    }

    func testShimTargetsSkipAbsentTools() {
        let cfg = Config.makeDefault(folder: "/tmp/p")
        let r = Installers.shimTargets(config: cfg, installed: { ["claude-code", "cursor"].contains($0.id) })
        XCTAssertEqual(r.make.map { $0.1 }, ["claude", "cursor", "cursor-agent"])
        XCTAssertEqual(r.skipped, ["codex", "opencode", "qwen", "kimi", "pi", "gemini", "github-copilot", "windsurf", "zed", "warp-agent"])
    }

    func testEphemeralBinaryDetection() {
        XCTAssertTrue(Installers.isEphemeralBinary("/Users/me/src/ai-barrier/.build/release/ai-barrier"))
        XCTAssertFalse(Installers.isEphemeralBinary("/Users/me/.local/bin/ai-barrier"))
    }

    func testLauncherBundleShape() throws {
        let dir = NSTemporaryDirectory() + "aib-launchers-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bin = dir + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let barrier = bin + "/ai-barrier"
        let helper = bin + "/ai-barrier-launcher"
        try "barrier".write(toFile: barrier, atomically: true, encoding: .utf8)
        try helperBinary(build: "A").write(toFile: helper, atomically: true, encoding: .utf8)
        chmod(helper, 0o755)
        let fakeApp = dir + "/Fake.app"
        try FileManager.default.createDirectory(atPath: fakeApp + "/Contents/Resources", withIntermediateDirectories: true)
        try "<plist version=\"1.0\"><dict><key>CFBundleIconFile</key><string>Fake</string></dict></plist>".write(toFile: fakeApp + "/Contents/Info.plist", atomically: true, encoding: .utf8)
        try "icns".write(toFile: fakeApp + "/Contents/Resources/Fake.icns", atomically: true, encoding: .utf8)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: fakeApp)
        let bundle = try Installers.installLauncher(tool: tool, barrier: barrier, dir: dir,
                                                     configPath: "/tmp/custom.json", homeOverride: "/tmp/barrier-home",
                                                     recordIn: dir + "/state")
        XCTAssertEqual(bundle, dir + "/Fake (AI Barrier).app")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: bundle + "/Contents/MacOS/launch")),
                       try Data(contentsOf: URL(fileURLWithPath: helper)),
                       "the app executable must be the compiled launcher helper, not a shell script")
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: bundle + "/Contents/MacOS/launch"))
        let info = try plist(bundle + "/Contents/Info.plist")
        XCTAssertEqual(info["CFBundleIdentifier"] as? String, "dev.ai-barrier.launcher.fake")
        XCTAssertEqual(info["CFBundleIconFile"] as? String, "Fake.icns")
        XCTAssertEqual(info["AIBarrierExecutablePath"] as? String, barrier)
        XCTAssertEqual(info["AIBarrierToolID"] as? String, "fake")
        XCTAssertEqual(info["AIBarrierConfigPath"] as? String, "/tmp/custom.json")
        XCTAssertEqual(info["AIBarrierHome"] as? String, "/tmp/barrier-home")
        XCTAssertEqual(info[Installers.launcherMarkerKey] as? Bool, true)
        XCTAssertNil(info["LSUIElement"],
                     "the Dock launcher execs into the app and keeps its pid, so it stays an ordinary app bundle")
        XCTAssertNil(info[Installers.takeoverMarkerKey], "the Dock launcher must not read as a takeover wrapper")
        XCTAssertTrue(Paths.exists(bundle + "/Contents/Resources/Fake.icns"), "the real app's icon is copied so the Dock tile looks the same")
        XCTAssertEqual(Installers.launcherRecord(toolId: "fake", stateDir: dir + "/state")?.bundlePaths, [bundle],
                       "the barrier writes down every wrapper it installs")
        XCTAssertTrue(try Installers.removeLauncher(tool: tool, dir: dir, stateDir: dir + "/state"))
        XCTAssertNil(Installers.launcherRecord(toolId: "fake", stateDir: dir + "/state"),
                     "removing the wrapper takes its record with it")
        XCTAssertFalse(try Installers.removeLauncher(tool: tool, dir: dir, stateDir: dir + "/state"))
    }

    func testLauncherHelperLivesBesideBarrierBinary() {
        XCTAssertEqual(Installers.launcherHelperPath(barrier: "/opt/AI Barrier/bin/ai-barrier"),
                       "/opt/AI Barrier/bin/ai-barrier-launcher")
    }

    func testTakeoverInstallAndRestoreRoundTrip() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original, version: "17")
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        var calls: [[String]] = []
        let wrapper = dir + "/Fake.app"
        var wrapperExistedWhenOriginalWasRegistered = false
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            if args == ["-f", original] { wrapperExistedWhenOriginalWasRegistered = Paths.exists(wrapper) }
            return .init(status: 0, output: "")
        }

        XCTAssertEqual(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state", runner: runner), wrapper)
        XCTAssertEqual(wrapper, dir + "/Fake.app")
        XCTAssertEqual(calls, [["-u", original], ["-f", wrapper]])
        let info = try plist(wrapper + "/Contents/Info.plist")
        XCTAssertEqual(info["CFBundleName"] as? String, "Fake")
        XCTAssertEqual(info["CFBundleDisplayName"] as? String, "Fake")
        XCTAssertEqual(info[Installers.takeoverMarkerKey] as? Bool, true)
        XCTAssertEqual(info["LSUIElement"] as? Bool, true,
                       "the takeover wrapper stays alive for GetURL, so it must never appear in the Dock or take focus")
        XCTAssertEqual(info[Installers.takeoverOriginalPathKey] as? String, original)
        XCTAssertEqual(info[Installers.takeoverOriginalVersionKey] as? String, "17")
        XCTAssertEqual((info["CFBundleDocumentTypes"] as? [[String: Any]])?.first?["CFBundleTypeExtensions"] as? [String], ["txt"])
        XCTAssertEqual((info["CFBundleURLTypes"] as? [[String: Any]])?.first?["CFBundleURLSchemes"] as? [String], ["fake"])
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: wrapper + "/Contents/MacOS/launch")),
                       try Data(contentsOf: URL(fileURLWithPath: "/bin/echo")))
        XCTAssertEqual(info[Installers.launcherBarrierPathKey] as? String, "/opt/ai-barrier")
        XCTAssertEqual(info[Installers.launcherToolIDKey] as? String, "fake")

        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: runner), .restored)
        XCTAssertEqual(Array(calls.suffix(2)), [["-u", wrapper], ["-f", original]])
        XCTAssertFalse(wrapperExistedWhenOriginalWasRegistered, "deleting the same-name wrapper after original registration invalidates name lookup")
        XCTAssertFalse(Paths.exists(wrapper))
        XCTAssertTrue(Paths.exists(original))
        calls.removeAll()
        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: runner),
                       Installers.RestoreOutcome.none)
        XCTAssertTrue(calls.isEmpty, "a completed restore consumes its record; restoring again must touch nothing")
        XCTAssertNil(Installers.takeoverRecord(toolId: "fake", stateDir: dir + "/state"))
    }

    func testTakeoverInstallRollsBackWhenWrapperRegistrationFails() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-fail-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        var calls: [[String]] = []
        let wrapper = dir + "/Fake.app"
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: args == ["-f", wrapper] ? 9 : 0, output: args == ["-f", wrapper] ? "registration refused" : "")
        }

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state", runner: runner))
        XCTAssertEqual(calls, [["-u", original], ["-f", wrapper], ["-u", wrapper], ["-f", original]],
                       "the same-name wrapper is unregistered before the original is registered back")
        XCTAssertFalse(Paths.exists(wrapper), "failed takeover must not strand an unregistered original behind a wrapper")
        XCTAssertTrue(Paths.exists(original))
    }

    /// Both lsregister calls succeed and only the record write fails, so rollback runs with a
    /// registered same-name wrapper on disk: the original must come back last, after that wrapper
    /// is unregistered and gone, or its name lookup can be invalidated by the later deletion.
    func testTakeoverRollsBackInRestoreOrderWhenTheRecordCannotBeWritten() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-record-fail-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = dir + "/Fake.app"
        // A plain file where the record directory belongs: writing the record cannot succeed.
        try FileManager.default.createDirectory(atPath: state, withIntermediateDirectories: true)
        try "not a directory".write(toFile: Installers.takeoverRecordDir(stateDir: state), atomically: true, encoding: .utf8)
        var calls: [[String]] = []
        var wrapperExistedWhenOriginalWasRegistered = true
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            if args == ["-f", original] { wrapperExistedWhenOriginalWasRegistered = Paths.exists(wrapper) }
            return .init(status: 0, output: "")
        }

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir,
                                                            stateDir: state, runner: runner))

        XCTAssertEqual(calls, [["-u", original], ["-f", wrapper], ["-u", wrapper], ["-f", original]])
        XCTAssertFalse(wrapperExistedWhenOriginalWasRegistered,
                       "deleting the same-name wrapper after the original is registered can invalidate the name lookup")
        XCTAssertFalse(Paths.exists(wrapper))
        XCTAssertTrue(Paths.isDirectory(original))
        XCTAssertNil(Installers.takeoverRecord(toolId: "fake", stateDir: state))
    }

    /// Two faults: the takeover fails *and* rolling the original's registration back fails. The
    /// display name is now dead, so the record has to survive for `restore` to fix it.
    func testFailedRollbackKeepsTheEvidenceRestoreNeedsAndSaysSo() throws {
        let dir = NSTemporaryDirectory() + "aib-rollback-fail-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = dir + "/Fake.app"
        let broken: LaunchServices.Runner = { args in
            args == ["-f", wrapper] || args == ["-f", original]
                ? .init(status: 6, output: "registration refused")
                : .init(status: 0, output: "")
        }

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir,
                                                            stateDir: state, runner: broken)) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("still unregistered"), message)
            XCTAssertTrue(message.contains("launcher restore fake"), message)
        }
        XCTAssertFalse(Paths.exists(wrapper))
        XCTAssertEqual(Installers.takeoverRecord(toolId: "fake", stateDir: state)?.originalPath, original,
                       "a failed rollback must not erase the only evidence restore can recover from")

        var calls: [[String]] = []
        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: state, runner: { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }), .recovered)
        XCTAssertEqual(calls, [["-f", original]], "restore brings the display name back")
        XCTAssertNil(Installers.takeoverRecord(toolId: "fake", stateDir: state))
    }

    /// A broken or missing lsregister fails every call, including the first `-u original`. The
    /// original's registration was then never touched, so nothing may be recorded as taken over —
    /// a record here would later let `restore` force-register a live, untouched app.
    func testAFailureBeforeTheOriginalIsUnregisteredRecordsNoTakeover() throws {
        let dir = NSTemporaryDirectory() + "aib-rollback-untouched-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir,
                                                            stateDir: state,
                                                            runner: { _ in .init(status: 127, output: "no lsregister") })) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("no lsregister"), message)
            XCTAssertFalse(message.contains("still unregistered"),
                           "an app we never unregistered must not be reported as needing recovery: \(message)")
        }
        XCTAssertNil(Installers.takeoverRecord(toolId: "fake", stateDir: state),
                     "no takeover happened, so there is no evidence to record")
        XCTAssertFalse(Paths.exists(dir + "/Fake.app"))

        var calls: [[String]] = []
        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: state, runner: { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }), Installers.RestoreOutcome.none)
        XCTAssertTrue(calls.isEmpty, "restore must not touch the registration of an app that was never taken over")
    }

    func testFailedReinstallLeavesTheExistingTakeoverAndRecordIntact() throws {
        let dir = NSTemporaryDirectory() + "aib-rollback-reinstall-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        let bin = dir + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        let barrier = bin + "/ai-barrier"
        let helper = bin + "/ai-barrier-launcher"
        try "barrier".write(toFile: barrier, atomically: true, encoding: .utf8)
        try helperBinary(build: "A").write(toFile: helper, atomically: true, encoding: .utf8)
        chmod(helper, 0o755)
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        _ = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: state,
                                           runner: { _ in .init(status: 0, output: "") })
        let wrapper = dir + "/Fake.app"
        let recordBefore = try Data(contentsOf: URL(fileURLWithPath: Installers.takeoverRecordPath(toolId: "fake", stateDir: state)))
        let executableBefore = try Data(contentsOf: URL(fileURLWithPath: wrapper + "/Contents/MacOS/launch"))
        var calls: [[String]] = []
        var rejectedNewWrapper = false
        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir,
                                                            stateDir: state,
                                                            runner: { args in
            calls.append(args)
            if args == ["-f", wrapper], !rejectedNewWrapper {
                rejectedNewWrapper = true
                return .init(status: 9, output: "transient registration failure")
            }
            return .init(status: 0, output: "")
        }))
        XCTAssertEqual(calls, [["-u", original], ["-f", wrapper], ["-u", wrapper], ["-f", wrapper]],
                       "rollback must put the previous barrier back, never expose the original")
        XCTAssertTrue(Installers.isTakeover(tool: tool, dir: dir))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: wrapper + "/Contents/MacOS/launch")), executableBefore)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: Installers.takeoverRecordPath(toolId: "fake", stateDir: state))), recordBefore,
                       "a failed reinstall must never remove or rewrite the existing takeover record")
    }

    func testSuccessfulRollbackLeavesNoTakeoverRecordBehind() throws {
        let dir = NSTemporaryDirectory() + "aib-rollback-clean-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = dir + "/Fake.app"

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir,
                                                            stateDir: state,
                                                            runner: { args in
            .init(status: args == ["-f", wrapper] ? 6 : 0, output: "")
        }))
        XCTAssertNil(Installers.takeoverRecord(toolId: "fake", stateDir: state),
                     "a clean rollback leaves nothing for restore to act on")
    }

    func testTakeoverRestoreRollsBackFileAndRegistrationWhenOriginalRegistrationFails() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-fail-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                                     runner: { _ in .init(status: 0, output: "") })
        var calls: [[String]] = []
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: args == ["-f", original] ? 7 : 0, output: "probe failure")
        }
        XCTAssertThrowsError(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: runner))
        XCTAssertEqual(calls, [["-u", wrapper], ["-f", original], ["-f", wrapper]])
        XCTAssertTrue(Paths.exists(wrapper))
        XCTAssertTrue(Installers.isTakeover(tool: tool, dir: dir))
    }

    func testTakeoverRefusesToOverwriteAnUnrelatedSameNameApp() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-collision-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        try makeFakeApp(dir + "/Fake.app")
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        var called = false
        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state", runner: { _ in
            called = true
            return .init(status: 0, output: "")
        }))
        XCTAssertFalse(called, "collision must be rejected before changing LaunchServices")
    }

    func testTakeoverWithUnreadableOriginalVersionLeavesNoPartialWrapper() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-version-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        var info = try plist(original + "/Contents/Info.plist")
        info.removeValue(forKey: "CFBundleVersion")
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: original + "/Contents/Info.plist"))
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        var called = false

        XCTAssertThrowsError(try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state", runner: { _ in
            called = true
            return .init(status: 0, output: "")
        }))
        XCTAssertFalse(called)
        XCTAssertFalse(Paths.exists(dir + "/Fake.app"))
    }

    /// A takeover wrapper is installed under the tool's own name, so its helper's executable path
    /// carries the tool's `pathPatterns`. Matching it would report the barrier's own wrapper as the
    /// tool running loose and fire the block action on the launch it is routing into the barrier.
    /// The wrapper here lives under *another* user's home, which is what the root daemon scans:
    /// recognising it must not depend on the home of whichever process is asking.
    func testTheBarriersOwnWrapperIsNeverMatchedAsTheToolItWraps() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-match-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let captainApplications = Installers.launchersDir(home: dir + "/Users/captain")
        try FileManager.default.createDirectory(atPath: captainApplications, withIntermediateDirectories: true)
        let bin = dir + "/opt"
        let barrier = try installedBarrier(in: bin)
        let state = dir + "/state"
        let original = dir + "/Original/Cursor.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: original,
                            pathPatterns: ["/Cursor.app/"])
        let wrapper = try Installers.installTakeover(tool: tool, barrier: barrier, dir: captainApplications,
                                                     stateDir: state,
                                                     runner: { _ in .init(status: 0, output: "") })
        let dock = try Installers.installLauncher(tool: tool, barrier: barrier, dir: captainApplications, recordIn: state)
        // What the root daemon runs: its own home and state dir are root's, the wrapper is the
        // captain's, and the helper is the one this binary would install right now.
        let ours = barrierLauncherPredicate(helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        func proc(_ path: String) -> ProcessRecord {
            ProcessRecord(pid: 1, ppid: 0, uid: 501, name: (path as NSString).lastPathComponent, path: path)
        }

        let wrapperHelper = proc(wrapper + "/Contents/MacOS/launch")
        XCTAssertEqual(ToolMatcher.match(wrapperHelper, tools: [tool], isBarrierLauncher: { _ in false })?.id, "cursor",
                       "without the exclusion the wrapper's path alone matches the tool's pathPatterns")
        XCTAssertNil(ToolMatcher.match(wrapperHelper, tools: [tool], isBarrierLauncher: ours),
                     "a wrapper in another user's home is still ours; the daemon scans exactly those")
        XCTAssertTrue(ToolMatcher.hits(in: [wrapperHelper], tools: [tool], isBarrierLauncher: ours).isEmpty)
        XCTAssertEqual(Installers.launcherIdentity(ofExecutable: dock + "/Contents/MacOS/launch",
                                                   helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state),
                       .verified,
                       "the Dock launcher is the same helper, so a renamed tool cannot resurrect the match")

        let real = proc(original + "/Contents/MacOS/Cursor")
        XCTAssertEqual(ToolMatcher.match(real, tools: [tool], isBarrierLauncher: ours)?.id, "cursor",
                       "the app the wrapper starts is still the monitored tool")
    }

    /// The wrapper's executable is copied once, at install time. Upgrading `ai-barrier` replaces the
    /// installed helper (Homebrew moves it out from under the old path entirely) and never re-stages
    /// the wrapper, so byte-identity alone would stop recognising every wrapper on the machine after
    /// a routine upgrade — and the watcher would answer the next Spotlight launch by locking the
    /// folder the wrapper is opening. The takeover record we wrote at install time carries it over.
    func testWrapperExclusionSurvivesAnAIBarrierUpgrade() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-upgrade-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bin = dir + "/opt"
        let barrier = try installedBarrier(in: bin)
        let state = dir + "/state"
        let original = dir + "/Original/Cursor.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: original,
                            pathPatterns: ["/Cursor.app/"])
        let wrapper = try Installers.installTakeover(tool: tool, barrier: barrier,
                                                     dir: Installers.launchersDir(home: dir + "/Users/captain"),
                                                     stateDir: state,
                                                     runner: { _ in .init(status: 0, output: "") })
        let helperPath = Installers.launcherHelperPath(barrier: barrier)
        let ours = barrierLauncherPredicate(helper: helperPath, stateDir: state)
        let helperProcess = ProcessRecord(pid: 1, ppid: 0, uid: 501, name: "launch",
                                          path: wrapper + "/Contents/MacOS/launch")
        XCTAssertNil(ToolMatcher.match(helperProcess, tools: [tool], isBarrierLauncher: ours))

        try helperBinary(build: "B").write(toFile: helperPath, atomically: true, encoding: .utf8)
        XCTAssertNil(ToolMatcher.match(helperProcess, tools: [tool], isBarrierLauncher: ours),
                     "a new helper build must not turn the installed wrapper into an offender")

        try FileManager.default.removeItem(atPath: bin)
        XCTAssertNil(ToolMatcher.match(helperProcess, tools: [tool], isBarrierLauncher: ours),
                     "Homebrew moves the helper away on upgrade; our own install record still names this wrapper")
    }

    /// The Dock launcher is a copy of the same helper, made once at install time, and plain
    /// `launcher install` never wrote a takeover record — so before the launcher record existed, a
    /// routine `ai-barrier` upgrade turned every healthy Dock wrapper `.unverified` and doctor
    /// warned about it on every run.
    func testDockLauncherStaysVerifiedAfterAnAIBarrierUpgrade() throws {
        let dir = NSTemporaryDirectory() + "aib-dock-upgrade-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bin = dir + "/opt"
        let barrier = try installedBarrier(in: bin)
        let state = dir + "/state"
        let app = dir + "/Original/Cursor.app"
        try makeFakeApp(app)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: app, pathPatterns: ["/Cursor.app/"])
        let dock = try Installers.installLauncher(tool: tool, barrier: barrier, dir: dir, recordIn: state)
        let helperPath = Installers.launcherHelperPath(barrier: barrier)
        let identity: (String) -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: $0, helper: helperPath, stateDir: state)
        }
        XCTAssertEqual(identity(dock + "/Contents/MacOS/launch"), .verified)

        try helperBinary(build: "B").write(toFile: helperPath, atomically: true, encoding: .utf8)

        XCTAssertEqual(identity(dock + "/Contents/MacOS/launch"), .verified,
                       "the wrapper is still the one we installed; only the helper beside ai-barrier moved on")
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        XCTAssertNil(Doctor.launcherChecks(config: cfg, dir: dir, identity: identity)
                        .first { $0.name == "launcher wrapper identity" },
                     "an untouched Dock launcher must not be reported after every upgrade")
    }

    /// Install records are new: a Dock launcher installed by an earlier release has none, so it can
    /// never be proven ours. That costs nothing — its executable matches no catalog `pathPattern`
    /// and it `execve`s away — so doctor must stay quiet about it instead of nagging on every run,
    /// while still speaking for the takeover wrapper, which is the one the matcher can mis-read.
    func testDoctorDoesNotWarnAboutAnUnrecordedDockLauncher() throws {
        let dir = NSTemporaryDirectory() + "aib-dock-unrecorded-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let barrier = try installedBarrier(in: dir + "/opt")
        let state = dir + "/state"
        let app = dir + "/Original/Cursor.app"
        try makeFakeApp(app)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: app, pathPatterns: ["/Cursor.app/"])
        let identity: (String) -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: $0, helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        }
        let dock = try Installers.installLauncher(tool: tool, barrier: barrier, dir: dir, recordIn: state)
        // What an install from before records existed left behind: the bundle, and nothing else.
        try FileManager.default.removeItem(atPath: Installers.launcherRecordPath(toolId: "cursor", stateDir: state))
        XCTAssertEqual(identity(dock + "/Contents/MacOS/launch"), .unverified,
                       "with no record naming it, byte-identical bytes alone must not verify")

        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        XCTAssertNil(Doctor.launcherChecks(config: cfg, dir: dir, identity: identity)
                        .first { $0.name == "launcher wrapper identity" },
                     "an unprovable Dock launcher is harmless; doctor must not warn about it every run")

        let wrapper = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: state,
                                                     runner: { _ in .init(status: 0, output: "") })
        try "something else entirely".write(toFile: wrapper + "/Contents/MacOS/launch", atomically: true, encoding: .utf8)
        let warned = Doctor.launcherChecks(config: cfg, dir: dir, identity: identity)
            .first { $0.name == "launcher wrapper identity" }
        XCTAssertEqual(warned?.verdict, .warn, "an unprovable takeover wrapper is still reported")
        XCTAssertTrue(warned?.detail.contains("cursor") ?? false, warned?.detail ?? "")
    }

    /// `selfPath()` resolves symlinks, so a Homebrew install bakes the versioned Cellar path into the
    /// wrapper and `brew upgrade` deletes exactly that directory. For a taken-over app the wrapper is
    /// the only way left to open it by name, so the recorded path is a starting point, not a promise.
    func testWrapperFindsAIBarrierAgainAfterABrewUpgradeMovesIt() throws {
        let dir = NSTemporaryDirectory() + "aib-brew-upgrade-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let prefix = dir + "/opt/homebrew"
        let oldCellar = prefix + "/Cellar/ai-barrier/0.9.0/bin"
        let newCellar = prefix + "/Cellar/ai-barrier/1.0.0/bin"
        for path in [oldCellar, newCellar, prefix + "/bin"] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        for path in [oldCellar + "/ai-barrier", newCellar + "/ai-barrier"] {
            try "barrier".write(toFile: path, atomically: true, encoding: .utf8)
            chmod(path, 0o755)
        }
        // What Homebrew keeps stable across versions.
        try? FileManager.default.removeItem(atPath: prefix + "/bin/ai-barrier")
        try FileManager.default.createSymbolicLink(atPath: prefix + "/bin/ai-barrier",
                                                   withDestinationPath: oldCellar + "/ai-barrier")
        let invocation = LauncherInvocation(barrier: oldCellar + "/ai-barrier", toolId: "cursor")
        XCTAssertEqual(invocation.resolvedBarrier(home: dir, pathEnv: nil), oldCellar + "/ai-barrier",
                       "while it is there, the recorded path wins")

        try FileManager.default.removeItem(atPath: prefix + "/Cellar/ai-barrier/0.9.0")
        try FileManager.default.removeItem(atPath: prefix + "/bin/ai-barrier")
        try FileManager.default.createSymbolicLink(atPath: prefix + "/bin/ai-barrier",
                                                   withDestinationPath: newCellar + "/ai-barrier")

        XCTAssertEqual(invocation.resolvedBarrier(home: dir, pathEnv: prefix + "/bin"), prefix + "/bin/ai-barrier",
                       "after brew upgrade the wrapper follows the prefix symlink Homebrew maintains")
        XCTAssertEqual(invocation.arguments(passthrough: ["doc.txt"]), ["launch", "cursor", "--", "doc.txt"],
                       "resolving the binary changes nothing about what is asked of it")
        XCTAssertNil(LauncherInvocation(barrier: dir + "/gone/ai-barrier", toolId: "cursor")
                        .resolvedBarrier(home: dir, pathEnv: nil, isExecutable: { _ in false }),
                     "with nothing anywhere the launcher reports rather than silently exec'ing a missing path")
    }

    /// A wrapper whose `ai-barrier` is gone opens nothing, and takeover already removed the app's own
    /// name registration, so nothing else will open it either. Doctor has to fail on that.
    func testDoctorFailsWhenAWrapperCannotReachAIBarrier() throws {
        let dir = NSTemporaryDirectory() + "aib-unreachable-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let bin = dir + "/opt"
        let barrier = try installedBarrier(in: bin)
        let state = dir + "/state"
        let app = dir + "/Original/Fake.app"
        try makeFakeApp(app)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: app)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        _ = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: state,
                                           runner: { _ in .init(status: 0, output: "") })
        let identity: (String) -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: $0, helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        }
        // Only what this scratch tree holds; the machine running the tests has its own ai-barrier.
        let reachable: (String) -> Bool = { recorded in
            LauncherInvocation(barrier: recorded, toolId: "fake")
                .resolvedBarrier(home: dir, pathEnv: nil,
                                 isExecutable: { $0.hasPrefix(dir + "/") && Paths.exists($0) }) != nil
        }
        XCTAssertNil(Doctor.launcherChecks(config: cfg, dir: dir, identity: identity, barrierReachable: reachable)
                        .first { $0.name == "launcher can reach ai-barrier" })

        try FileManager.default.removeItem(atPath: bin)

        let checks = Doctor.launcherChecks(config: cfg, dir: dir, identity: identity, barrierReachable: reachable)
        let broken = checks.first { $0.name == "launcher can reach ai-barrier" }
        XCTAssertEqual(broken?.verdict, .fail)
        XCTAssertTrue(broken?.detail.contains("fake") ?? false, broken?.detail ?? "")
    }

    /// The plist keys prove nothing — anyone can copy them, park the bundle at the wrapper path, and
    /// even paste the helper's diagnostic marker into their own executable. Being ours means both
    /// being written down in our own install record *and* the executable's bytes still matching what
    /// that record proved we installed there.
    func testAnAppThatOnlyCopiesTheWrapperKeysAndMarkerIsStillMatched() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-spoof-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let barrier = try installedBarrier(in: dir + "/opt")
        let state = dir + "/state"
        let imposter = Installers.launchersDir(home: dir + "/Users/captain") + "/Cursor.app"
        try FileManager.default.createDirectory(atPath: imposter + "/Contents/MacOS", withIntermediateDirectories: true)
        let info: [String: Any] = [
            Installers.launcherMarkerKey: true,
            Installers.takeoverMarkerKey: true,
            Installers.launcherToolIDKey: "cursor",
            "CFBundleIdentifier": Installers.launcherBundleIdentifier(toolId: "cursor"),
            Installers.launcherBarrierPathKey: barrier,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: imposter + "/Contents/Info.plist"))
        // Cursor's real executable with the helper's marker string appended: it "carries the marker"
        // without being the helper, and nobody wrote it down.
        try ("a copy of the real tool\n" + Installers.launcherHelperMarker + "\n")
            .write(toFile: imposter + "/Contents/MacOS/Cursor", atomically: true, encoding: .utf8)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: "/Applications/Cursor.app",
                            pathPatterns: ["/Cursor.app/"])
        let p = ProcessRecord(pid: 1, ppid: 0, uid: 501, name: "Cursor", path: imposter + "/Contents/MacOS/Cursor")
        let ours = barrierLauncherPredicate(helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)

        XCTAssertEqual(Installers.launcherIdentity(ofExecutable: p.path,
                                                   helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state),
                       .unverified)
        XCTAssertFalse(ours(p))
        XCTAssertEqual(ToolMatcher.match(p, tools: [tool], isBarrierLauncher: ours)?.id, "cursor",
                       "an unprovable bundle stays monitored; it must not be able to opt out of the barrier")
    }

    /// A record naming a bundle path is not proof by itself: an attacker needs no forgery, only
    /// write access to a path our own record already advertises, and could overwrite the installed
    /// executable in place to escape monitoring while leaving the record untouched. Verification
    /// must fail the instant the bytes no longer match, regardless of what the record still says.
    func testOverwritingAnInstalledWrapperInPlaceFailsVerificationDespiteAnUntouchedRecord() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-tamper-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let barrier = try installedBarrier(in: dir + "/opt")
        let state = dir + "/state"
        let original = dir + "/Original/Cursor.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: original,
                            pathPatterns: ["/Cursor.app/"])
        let wrapper = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: state,
                                                     runner: { _ in .init(status: 0, output: "") })
        let exe = wrapper + "/Contents/MacOS/launch"
        let identity: () -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: exe, helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        }
        XCTAssertEqual(identity(), .verified, "a freshly installed, correctly recorded wrapper verifies")

        try "an attacker's replacement, not our helper".write(toFile: exe, atomically: true, encoding: .utf8)

        XCTAssertEqual(identity(), .unverified,
                       "the install record still names this exact path, but the bytes it names no longer match — "
                       + "a record alone must never verify a bundle")
        let ours = barrierLauncherPredicate(helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        XCTAssertFalse(ours(ProcessRecord(pid: 1, ppid: 0, uid: 501, name: "launch", path: exe)),
                       "a tampered wrapper must not keep excluding itself from monitoring")
    }

    /// The other required half: a bundle that is byte-for-byte the real helper, and carries every
    /// plist key, but was never actually installed by this barrier — no install record names its
    /// path — must not verify either. Otherwise anyone who can read the helper off disk could stand
    /// up a second "wrapper" anywhere and have it excluded from monitoring for free.
    func testARealHelperCopyAtAnUnrecordedPathDoesNotVerify() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-unrecorded-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let barrier = try installedBarrier(in: dir + "/opt")
        let state = dir + "/state"
        let helperPath = Installers.launcherHelperPath(barrier: barrier)
        let imposter = dir + "/Elsewhere/Cursor.app"
        try FileManager.default.createDirectory(atPath: imposter + "/Contents/MacOS", withIntermediateDirectories: true)
        let info: [String: Any] = [
            Installers.launcherMarkerKey: true,
            Installers.launcherToolIDKey: "cursor",
            "CFBundleIdentifier": Installers.launcherBundleIdentifier(toolId: "cursor"),
            Installers.launcherBarrierPathKey: barrier,
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: URL(fileURLWithPath: imposter + "/Contents/Info.plist"))
        try FileManager.default.copyItem(atPath: helperPath, toPath: imposter + "/Contents/MacOS/launch")

        XCTAssertEqual(Installers.launcherIdentity(ofExecutable: imposter + "/Contents/MacOS/launch",
                                                   helper: helperPath, stateDir: state),
                       .unverified,
                       "byte-identical to the real helper is not enough without an install record naming this path")
    }

    /// `~/Applications` is where Zed and Windsurf offer to install themselves, and that is exactly
    /// the takeover wrapper's path. A real app there is not a broken wrapper; doctor must be quiet
    /// about it and speak only for a bundle that claims to be ours and cannot prove it.
    func testDoctorIgnoresARealAppAtTheWrapperPathAndWarnsOnlyAboutUnprovableWrappers() throws {
        let dir = NSTemporaryDirectory() + "aib-wrapper-doctor-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let barrier = try installedBarrier(in: dir + "/opt")
        let state = dir + "/state"
        let identity: (String) -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: $0, helper: Installers.launcherHelperPath(barrier: barrier), stateDir: state)
        }
        let zedApp = dir + "/Zed.app"
        try makeFakeApp(zedApp)
        try FileManager.default.createDirectory(atPath: zedApp + "/Contents/MacOS", withIntermediateDirectories: true)
        try "the real Zed".write(toFile: zedApp + "/Contents/MacOS/launch", atomically: true, encoding: .utf8)
        let zed = ToolSpec(id: "zed", name: "Zed", mode: .block, appPath: zedApp)
        let zedChecks = Doctor.launcherChecks(config: Config(protectedFolder: "/tmp/protected", tools: [zed]),
                                              dir: dir, identity: identity)
        XCTAssertNil(zedChecks.first { $0.name == "launcher wrapper identity" },
                     "an ordinary app the user installed at that path is none of the barrier's business")

        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        let wrapper = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: state,
                                                     runner: { _ in .init(status: 0, output: "") })
        XCTAssertTrue(Doctor.launcherChecks(config: cfg, dir: dir, identity: identity).isEmpty,
                      "a wrapper this barrier installed is proven ours")

        try "something else entirely".write(toFile: wrapper + "/Contents/MacOS/launch", atomically: true, encoding: .utf8)
        try FileManager.default.removeItem(atPath: Installers.takeoverRecordPath(toolId: "fake", stateDir: state))
        Installers.forgetLauncher(toolId: "fake", bundlePath: wrapper, stateDir: state)
        let checks = Doctor.launcherChecks(config: cfg, dir: dir, identity: identity)
        XCTAssertEqual(checks.map { $0.verdict }, [.warn])
        XCTAssertTrue(checks[0].detail.contains("fake"), checks[0].detail)
    }

    func testDoctorTreatsTakeoverAsAnInstalledLauncher() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-doctor-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        let barrier = try installedBarrier(in: dir + "/opt")
        _ = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: dir + "/state",
                                           runner: { _ in .init(status: 0, output: "") })
        XCTAssertTrue(Doctor.launcherChecks(config: cfg, dir: dir, identity: {
            Installers.launcherIdentity(ofExecutable: $0, helper: Installers.launcherHelperPath(barrier: barrier),
                                        stateDir: dir + "/state")
        }).isEmpty)
    }

    /// `Paths.home` is `NSHomeDirectory()`, so under `sudo` it is root's home. Doctor must inspect
    /// the captain's `~/Applications`, or the system-mode takeover warning silently never fires.
    func testDoctorReadsTheCaptainsLauncherDirectoryNotTheInvokingUsers() throws {
        let dir = NSTemporaryDirectory() + "aib-doctor-home-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let home = dir + "/captain"
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: dir + "/protected", tools: [tool])
        _ = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo",
                                           dir: Installers.launchersDir(home: home), stateDir: dir + "/state",
                                           runner: { _ in .init(status: 0, output: "") })
        let layout = SystemLayout.harness(root: dir + "/system")
        try FileManager.default.createDirectory(atPath: (layout.daemonPlistPath as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try "daemon".write(toFile: layout.daemonPlistPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(layout.isInstalled)
        let account = Account(name: "captain", uid: getuid(), gid: getgid(), home: home)

        let checks = Doctor.run(config: cfg, layout: layout, account: account)

        let warning = checks.first { $0.name == "takeover update repair" }
        XCTAssertNotNil(warning, "the root daemon's inability to repair takeovers must be reported")
        XCTAssertEqual(warning?.verdict, .warn)
        XCTAssertTrue(warning?.detail.contains(Installers.systemModeReconcileLimitation) ?? false, warning?.detail ?? "")
        XCTAssertNil(checks.first { $0.name == "GUI tools without a Dock launcher" },
                     "a tool wrapped in the captain's home is not missing a launcher")
    }

    func testReconcileTakeoverAfterOriginalBundleVersionChanges() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-update-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original, version: "1")
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        var calls: [[String]] = []
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }
        let wrapper = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state", runner: runner)
        calls.removeAll()

        try makeFakeApp(original, version: "2")
        let result = Installers.reconcileTakeovers(config: cfg, dir: dir, runner: runner)
        XCTAssertEqual(result.repairs, [.init(toolId: "fake", name: "Fake", oldVersion: "1", newVersion: "2")])
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(calls, [["-u", original], ["-f", wrapper]])
        XCTAssertEqual(try plist(wrapper + "/Contents/Info.plist")[Installers.takeoverOriginalVersionKey] as? String, "2")

        calls.removeAll()
        XCTAssertTrue(Installers.reconcileTakeovers(config: cfg, dir: dir, runner: runner).isEmpty)
        XCTAssertTrue(calls.isEmpty, "unchanged versions must not churn LaunchServices")
    }

    func testReconcileKeepsRepairingLaterToolsAfterOneToolFails() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-isolate-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let brokenOriginal = dir + "/Original/Fake.app"
        let healthyOriginal = dir + "/Original/Other.app"
        try makeFakeApp(brokenOriginal, version: "1")
        try makeFakeApp(healthyOriginal, version: "1")
        let broken = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: brokenOriginal)
        let healthy = ToolSpec(id: "other", name: "Other", mode: .block, appPath: healthyOriginal)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [broken, healthy])
        let brokenWrapper = try Installers.installTakeover(tool: broken, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                                          runner: { _ in .init(status: 0, output: "") })
        let healthyWrapper = try Installers.installTakeover(tool: healthy, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                                            runner: { _ in .init(status: 0, output: "") })
        var calls: [[String]] = []
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: args == ["-f", brokenWrapper] ? 5 : 0,
                         output: args == ["-f", brokenWrapper] ? "wrapper registration refused" : "")
        }

        try makeFakeApp(brokenOriginal, version: "2")
        try makeFakeApp(healthyOriginal, version: "2")
        let result = Installers.reconcileTakeovers(config: cfg, dir: dir, runner: runner)

        XCTAssertEqual(result.repairs, [.init(toolId: "other", name: "Other", oldVersion: "1", newVersion: "2")],
                       "a failing tool must not starve the tools after it")
        XCTAssertEqual(result.failures.map { $0.toolId }, ["fake"])
        XCTAssertTrue(result.failures[0].message.contains("wrapper registration refused"), result.failures[0].message)
        XCTAssertEqual(calls, [["-u", brokenOriginal], ["-f", brokenWrapper], ["-f", brokenOriginal],
                               ["-u", healthyOriginal], ["-f", healthyWrapper]])
        XCTAssertEqual(try plist(healthyWrapper + "/Contents/Info.plist")[Installers.takeoverOriginalVersionKey] as? String, "2")
        XCTAssertEqual(try plist(brokenWrapper + "/Contents/Info.plist")[Installers.takeoverOriginalVersionKey] as? String, "1",
                       "a failed repair keeps its recorded version so the next tick retries it")

        calls.removeAll()
        let retry = Installers.reconcileTakeovers(config: cfg, dir: dir, runner: { _ in .init(status: 0, output: "") })
        XCTAssertEqual(retry.repairs, [.init(toolId: "fake", name: "Fake", oldVersion: "1", newVersion: "2")])
        XCTAssertTrue(retry.failures.isEmpty)
    }

    func testRestoreRecoversTheOriginalWhenTheWrapperWasRemovedExternally() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-recover-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                                     runner: { _ in .init(status: 0, output: "") })
        // Dragged to the Trash by hand: the original is still unregistered from the install above.
        try FileManager.default.removeItem(atPath: wrapper)
        var calls: [[String]] = []

        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }), .recovered)
        XCTAssertEqual(calls, [["-f", original]], "a missing wrapper must still leave the display name resolvable")
        XCTAssertTrue(Paths.isDirectory(original))
    }

    func testRestoreOfAnUninstalledToolTouchesNothing() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-absent-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: dir + "/Original/Fake.app")
        var called = false
        XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: { _ in
            called = true
            return .init(status: 0, output: "")
        }), Installers.RestoreOutcome.none)
        XCTAssertFalse(called)
    }

    /// A bare `ai-barrier launcher restore` selects every installed GUI tool. On a Mac that never
    /// ran `--takeover` that must not put a single app through lsregister.
    func testPluginHostToolIsInstalledWhenItsBundlePatternResolvesInAnApplicationDomain() throws {
        let domain = NSTemporaryDirectory() + "aib-domain-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: domain) }
        let host = "/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/"
        let plugin = ToolSpec(id: "vscode-copilot", name: "VS Code Copilot", mode: .block, pathPatterns: [host])
        let npm = ToolSpec(id: "qwen", name: "Qwen", mode: .block, pathPatterns: ["/@qwen-code/qwen-code/"])

        XCTAssertFalse(plugin.isInstalled(applicationDomains: [domain]), "nothing is installed yet")
        try FileManager.default.createDirectory(atPath: domain + host, withIntermediateDirectories: true)
        XCTAssertTrue(plugin.isInstalled(applicationDomains: [domain]),
                      "a plugin host with no appPath and no command on PATH is present when its bundle is")
        XCTAssertFalse(npm.isInstalled(applicationDomains: [domain]),
                       "a node package pattern must not be looked up as an app bundle")

        // A tool that names its own app or command is present exactly when that is; its pattern
        // must not stand in for it, least of all against ~/Applications where our wrappers live.
        let gui = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: "/nonexistent/Cursor.app",
                           pathPatterns: ["/Cursor.app/"])
        try FileManager.default.createDirectory(atPath: domain + "/Cursor.app", withIntermediateDirectories: true)
        XCTAssertFalse(gui.isInstalled(applicationDomains: [domain]),
                       "an app bundle in another domain is not the appPath this tool launches")
        let cli = ToolSpec(id: "zed", name: "Zed", mode: .block, executables: ["zed"], pathPatterns: ["/Zed.app/"])
        try FileManager.default.createDirectory(atPath: domain + "/Zed.app", withIntermediateDirectories: true)
        XCTAssertFalse(cli.isInstalled(applicationDomains: [domain]),
                       "a shimmed CLI tool is present when its command is, not when a bundle name matches")
        XCTAssertTrue(Config.defaultTools().allSatisfy { $0.appPath != nil || !$0.executables.isEmpty || !$0.shims.isEmpty },
                      "no shipped tool may rest on a bundle pattern alone; that is how a shared extension host gets blocked")
    }

    /// `~/Applications` holds both real apps and the barrier's own same-name takeover wrappers.
    /// Our wrapper must never be the evidence that the tool it stands in for is installed.
    func testABarrierTakeoverWrapperIsNeverEvidenceThatTheToolIsInstalled() throws {
        let domain = NSTemporaryDirectory() + "aib-domain-wrapper-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: domain) }
        let original = domain + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let wrapper = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: domain,
                                                     stateDir: domain + "/state",
                                                     runner: { _ in .init(status: 0, output: "") })
        XCTAssertTrue(Paths.isDirectory(wrapper))
        // The real app is gone (uninstalled), leaving only our wrapper at ~/Applications/Fake.app.
        try FileManager.default.removeItem(atPath: original)
        let patternOnly = ToolSpec(id: "fake", name: "Fake", mode: .block, pathPatterns: ["/Fake.app/"])

        XCTAssertFalse(tool.isInstalled(applicationDomains: [domain]),
                       "an uninstalled app must not look installed because we wrapped its name")
        XCTAssertFalse(patternOnly.isInstalled(applicationDomains: [domain]),
                       "a barrier wrapper is not the tool")
        XCTAssertTrue(Installers.shimTargets(config: Config(protectedFolder: "/tmp/protected",
                                                            tools: [ToolSpec(id: "fake", name: "Fake", mode: .block,
                                                                             appPath: original, shims: ["fake"])]),
                                             installed: { $0.isInstalled(applicationDomains: [domain]) }).make.isEmpty,
                      "no shim may be written for a tool that is not on this Mac")
    }

    func testRestoreOnANeverTakenOverConfigMutatesNoRegistration() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-untouched-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        var tools: [ToolSpec] = []
        for id in ["cursor", "claude", "chatgpt"] {
            let app = dir + "/Applications/\(id).app"
            try makeFakeApp(app)
            tools.append(ToolSpec(id: id, name: id.capitalized, mode: .block, appPath: app))
        }
        var calls: [[String]] = []
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }

        for tool in tools {
            XCTAssertEqual(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: runner),
                           Installers.RestoreOutcome.none)
        }
        XCTAssertTrue(calls.isEmpty, "without takeover evidence restore must never run lsregister against a real app")
        for tool in tools { XCTAssertTrue(Paths.isDirectory(tool.appPath!)) }
    }

    func testRestoreBatchKeepsGoingAfterAToolRefusesAndReportsEveryFailure() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-batch-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        // "Cursor" is the captain's own app parked at the wrapper path, so restoring it must refuse.
        let blockedOriginal = dir + "/Original/Cursor.app"
        try makeFakeApp(blockedOriginal)
        try makeFakeApp(dir + "/Cursor.app")
        let blocked = ToolSpec(id: "cursor", name: "Cursor", mode: .block, appPath: blockedOriginal)
        var takenOver: [ToolSpec] = []
        for name in ["Windsurf", "Zed"] {
            let app = dir + "/Original/\(name).app"
            try makeFakeApp(app)
            let tool = ToolSpec(id: name.lowercased(), name: name, mode: .block, appPath: app)
            _ = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: state,
                                               runner: { _ in .init(status: 0, output: "") })
            takenOver.append(tool)
        }
        var calls: [[String]] = []
        let runner: LaunchServices.Runner = { args in
            calls.append(args)
            return .init(status: 0, output: "")
        }

        let result = Installers.restoreTakeovers(tools: [blocked] + takenOver, dir: dir, stateDir: state, runner: runner)

        XCTAssertEqual(result.failures.map { $0.toolId }, ["cursor"])
        XCTAssertTrue(result.failures[0].message.contains("refusing to remove unrelated app"), result.failures[0].message)
        XCTAssertEqual(result.outcomes.map { $0.tool.id }, ["windsurf", "zed"],
                       "a refusal on the first tool must not leave later tools taken over")
        XCTAssertTrue(result.outcomes.allSatisfy { $0.outcome == .restored })
        XCTAssertFalse(Paths.exists(dir + "/Windsurf.app"))
        XCTAssertFalse(Paths.exists(dir + "/Zed.app"))
        XCTAssertTrue(Paths.isDirectory(dir + "/Cursor.app"), "the captain's own app is left alone")
        XCTAssertEqual(calls, [["-u", dir + "/Windsurf.app"], ["-f", dir + "/Original/Windsurf.app"],
                               ["-u", dir + "/Zed.app"], ["-f", dir + "/Original/Zed.app"]])
    }

    func testRestoreBatchReportsALaunchServicesFailureWithoutStarvingLaterTools() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-batch-fail-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let state = dir + "/state"
        var tools: [ToolSpec] = []
        for name in ["Windsurf", "Zed"] {
            let app = dir + "/Original/\(name).app"
            try makeFakeApp(app)
            let tool = ToolSpec(id: name.lowercased(), name: name, mode: .block, appPath: app)
            _ = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: state,
                                               runner: { _ in .init(status: 0, output: "") })
            tools.append(tool)
        }
        let runner: LaunchServices.Runner = { args in
            .init(status: args == ["-f", dir + "/Original/Windsurf.app"] ? 4 : 0, output: "registration refused")
        }

        let result = Installers.restoreTakeovers(tools: tools, dir: dir, stateDir: state, runner: runner)

        XCTAssertEqual(result.failures.map { $0.toolId }, ["windsurf"])
        XCTAssertEqual(result.outcomes.map { $0.tool.id }, ["zed"])
        XCTAssertTrue(Installers.isTakeover(tool: tools[0], dir: dir), "the failed tool rolled back to its takeover")
        XCTAssertFalse(Paths.exists(dir + "/Zed.app"), "the later tool was still restored")
    }

    func testRestoreIgnoresARecordThatNamesADifferentOriginal() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-stale-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        _ = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                           runner: { _ in .init(status: 0, output: "") })
        try FileManager.default.removeItem(atPath: dir + "/Fake.app")
        let moved = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: dir + "/Elsewhere/Fake.app")
        try makeFakeApp(dir + "/Elsewhere/Fake.app")
        var called = false

        XCTAssertEqual(try Installers.restoreTakeover(tool: moved, dir: dir, stateDir: dir + "/state", runner: { _ in
            called = true
            return .init(status: 0, output: "")
        }), Installers.RestoreOutcome.none)
        XCTAssertFalse(called, "a record for a different bundle is not evidence about this one")
    }

    func testReconcileRefusesToRepairFromARootProcess() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-root-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original, version: "1")
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        let wrapper = try Installers.installTakeover(tool: tool, barrier: "/opt/ai-barrier", launcherHelper: "/bin/echo", dir: dir, stateDir: dir + "/state",
                                                     runner: { _ in .init(status: 0, output: "") })
        try makeFakeApp(original, version: "2")
        var calls: [[String]] = []

        let result = Installers.reconcileTakeovers(config: cfg, dir: dir, isRoot: true, runner: { args in
            calls.append(args)
            return .init(status: 0, output: "")
        })

        XCTAssertEqual(result.unsupported, Installers.systemModeReconcileLimitation)
        XCTAssertTrue(result.repairs.isEmpty, "root must never report a repair it cannot make for the captain")
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(calls.isEmpty, "root's lsregister would write root's own registration database")
        XCTAssertEqual(try plist(wrapper + "/Contents/Info.plist")[Installers.takeoverOriginalVersionKey] as? String, "1",
                       "the pending repair must stay pending, not be recorded as done")
        XCTAssertEqual(Installers.reconcileTakeovers(config: cfg, dir: dir, isRoot: false,
                                                     runner: { _ in .init(status: 0, output: "") }).repairs.count, 1,
                       "the same repair still works from the captain's own watcher")
    }

    func testDoctorWarnsThatTheRootDaemonCannotRepairTakeovers() throws {
        let dir = NSTemporaryDirectory() + "aib-takeover-doctor-system-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        let cfg = Config(protectedFolder: "/tmp/protected", tools: [tool])
        let barrier = try installedBarrier(in: dir + "/opt")
        _ = try Installers.installTakeover(tool: tool, barrier: barrier, dir: dir, stateDir: dir + "/state",
                                           runner: { _ in .init(status: 0, output: "") })
        let identity: (String) -> Installers.LauncherIdentity = {
            Installers.launcherIdentity(ofExecutable: $0, helper: Installers.launcherHelperPath(barrier: barrier),
                                        stateDir: dir + "/state")
        }

        XCTAssertTrue(Doctor.launcherChecks(config: cfg, dir: dir, systemDaemonInstalled: false, identity: identity).isEmpty)
        let warned = Doctor.launcherChecks(config: cfg, dir: dir, systemDaemonInstalled: true, identity: identity)
        XCTAssertEqual(warned.map { $0.verdict }, [.warn])
        XCTAssertTrue(warned[0].detail.contains(Installers.systemModeReconcileLimitation), warned[0].detail)
    }

    func testRestoreRefusesToDeleteAnUnrelatedSameNameApp() throws {
        let dir = NSTemporaryDirectory() + "aib-restore-collision-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let original = dir + "/Original/Fake.app"
        try makeFakeApp(original)
        let unrelated = dir + "/Fake.app"
        try makeFakeApp(unrelated)
        let tool = ToolSpec(id: "fake", name: "Fake", mode: .block, appPath: original)
        var called = false

        XCTAssertThrowsError(try Installers.restoreTakeover(tool: tool, dir: dir, stateDir: dir + "/state", runner: { _ in
            called = true
            return .init(status: 0, output: "")
        }))
        XCTAssertFalse(called, "an app we did not install must not be unregistered")
        XCTAssertTrue(Paths.isDirectory(unrelated), "an app we did not install must not be deleted")
    }

    func testParseLaunchctlPrint() {
        let running = """
        gui/501/dev.ai-barrier.watch = {
        \tactive count = 1
        \tpath = /Users/me/Library/LaunchAgents/dev.ai-barrier.watch.plist
        \tstate = running
        \tprogram = /Users/me/.local/bin/ai-barrier
        \tpid = 4242
        }
        """
        XCTAssertEqual(Installers.parseAgentStatus(exitStatus: 0, output: running), .init(loaded: true, pid: 4242, lastExit: nil))
        let parked = "gui/501/dev.ai-barrier.watch = {\n\tstate = not running\n\tlast exit code = 0\n}\n"
        XCTAssertEqual(Installers.parseAgentStatus(exitStatus: 0, output: parked), .init(loaded: true, pid: nil, lastExit: 0))
        XCTAssertEqual(Installers.parseAgentStatus(exitStatus: 113, output: "Could not find service"), .init(loaded: false, pid: nil, lastExit: nil))
    }

    func testWatchAgentPlistShape() {
        let p = Installers.watchAgentPlist(barrier: "/opt/ai-barrier", configPath: "/tmp/cfg.json", logPath: "/tmp/watch.log")
        XCTAssertTrue(p.contains("<key>Label</key><string>dev.ai-barrier.watch</string>"))
        XCTAssertTrue(p.contains("<string>/opt/ai-barrier</string>"))
        XCTAssertTrue(p.contains("<string>watch</string>"))
        XCTAssertTrue(p.contains("<string>--launchd</string>"), "watch must park (exit 0) on a missing config/folder under launchd")
        XCTAssertTrue(p.contains("<string>--config</string>"))
        XCTAssertTrue(p.contains("<string>/tmp/cfg.json</string>"))
        XCTAssertTrue(p.contains("<key>RunAtLoad</key><true/>"))
        XCTAssertTrue(p.contains("<key>StartOnMount</key><true/>"), "re-fires when a protected folder's volume is plugged in")
        XCTAssertNoThrow(try PropertyListSerialization.propertyList(from: p.data(using: .utf8)!, format: nil), "must be a valid plist")
        // KeepAlive must only respawn on a crash (non-zero exit), never on a clean intentional
        // stop, or `launchctl bootout`/logout would fight its own shutdown. See the comment above
        // watchAgentPlist for the prior-art incident this mirrors.
        XCTAssertTrue(p.contains("<key>SuccessfulExit</key><false/>"))
        XCTAssertFalse(p.contains("EnvironmentVariables"), "no AI_BARRIER_HOME override given, so none should be emitted")
    }

    func testWatchAgentPlistCarriesHomeOverride() {
        let p = Installers.watchAgentPlist(barrier: "/opt/ai-barrier", configPath: "/tmp/cfg.json", homeOverride: "/tmp/scratch-home", logPath: "/tmp/watch.log")
        XCTAssertTrue(p.contains("<key>AI_BARRIER_HOME</key><string>/tmp/scratch-home</string>"))
    }

    func testInstallAndRemoveWatchAgentRoundTrips() throws {
        let dir = NSTemporaryDirectory() + "aib-launchagents-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = try Installers.installWatchAgent(configPath: "/tmp/cfg.json", barrier: "/opt/ai-barrier", dir: dir)
        XCTAssertEqual(path, dir + "/dev.ai-barrier.watch.plist")
        XCTAssertTrue(Paths.exists(path))
        XCTAssertFalse(Installers.isWatchAgentLoaded(uid: 999999), "an unused fake uid must never be loaded")
        XCTAssertTrue(try Installers.removeWatchAgent(dir: dir))
        XCTAssertFalse(Paths.exists(path))
        XCTAssertFalse(try Installers.removeWatchAgent(dir: dir), "second remove has nothing to do")
    }
}

final class TakeoverWatcherTests: XCTestCase {
    func testWatcherReportsTakeoverRepairAndKeepsRunningAfterRepairError() throws {
        let home = NSTemporaryDirectory() + "aib-takeover-watch-home-\(getpid())"
        let folder = NSTemporaryDirectory() + "aib-takeover-watch-folder-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer {
            unsetenv("AI_BARRIER_HOME")
            try? FileManager.default.removeItem(atPath: home)
            try? FileManager.default.removeItem(atPath: folder)
        }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let cfg = Config(protectedFolder: folder, tools: [])
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let watcher = Watcher(config: cfg, sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.takeoverReconcileInterval = 0
        watcher.takeoverReconciler = {
            .init(repairs: [.init(toolId: "cursor", name: "Cursor", oldVersion: "1", newVersion: "2")])
        }
        watcher.tick()
        XCTAssertEqual(events.first { $0.kind == "takeover-restored" }?.tool, "cursor")
        XCTAssertTrue(events.first { $0.kind == "takeover-restored" }?.detail.contains("1 → 2") ?? false)

        watcher.takeoverReconciler = { throw BarrierError.message("LaunchServices unavailable") }
        watcher.tick()
        XCTAssertTrue(events.contains { $0.kind == "error" && $0.detail.contains("takeover repair failed") })
        XCTAssertEqual(watcher.ticks, 2, "repair failure must not stop normal enforcement ticks")
    }

    func testWatcherReportsEachFailingTakeoverOnceAndNeverHidesANewOne() throws {
        let folder = NSTemporaryDirectory() + "aib-takeover-watch-multi-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let cfg = Config(protectedFolder: folder, tools: [])
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let watcher = Watcher(config: cfg, sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.takeoverReconcileInterval = 0
        func errors() -> [String?] { events.filter { $0.kind == "error" }.map { $0.tool } }

        let cursor = Installers.TakeoverFailure(toolId: "cursor", name: "Cursor", message: "registration refused")
        let windsurf = Installers.TakeoverFailure(toolId: "windsurf", name: "Windsurf", message: "registration refused")
        watcher.takeoverReconciler = { .init(failures: [cursor]) }
        watcher.tick()
        watcher.tick()
        XCTAssertEqual(errors(), ["cursor"], "a stuck tool is reported once, not every poll")

        watcher.takeoverReconciler = { .init(failures: [cursor, windsurf]) }
        watcher.tick()
        XCTAssertEqual(errors(), ["cursor", "windsurf"], "a newly failing tool must be reported even while another stays stuck")

        watcher.takeoverReconciler = {
            .init(repairs: [.init(toolId: "cursor", name: "Cursor", oldVersion: "1", newVersion: "2")], failures: [windsurf])
        }
        watcher.tick()
        watcher.takeoverReconciler = { .init(failures: [cursor, windsurf]) }
        watcher.tick()
        XCTAssertEqual(errors(), ["cursor", "windsurf", "cursor"], "a tool that recovers and fails again is reported again")
        XCTAssertEqual(events.filter { $0.kind == "takeover-restored" }.count, 1)
    }

    func testWatcherKeepsTakeoverRepairOffTheEnforcementPollLoop() throws {
        let folder = NSTemporaryDirectory() + "aib-takeover-watch-interval-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let sink = EventSink(notify: false)
        sink.quiet = true
        let watcher = Watcher(config: Config(protectedFolder: folder, tools: []), sink: sink)
        watcher.snapshot = { _ in [] }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        watcher.now = { clock }
        watcher.takeoverReconcileInterval = 300
        var reconciles = 0
        watcher.takeoverReconciler = {
            reconciles += 1
            return .init()
        }

        for _ in 0..<20 { watcher.tick() }
        XCTAssertEqual(reconciles, 1, "reconciliation must not parse app plists on every enforcement poll")

        clock = clock.addingTimeInterval(299)
        watcher.tick()
        XCTAssertEqual(reconciles, 1)
        clock = clock.addingTimeInterval(1)
        watcher.tick()
        XCTAssertEqual(reconciles, 2, "it still runs once its own interval elapses")
        XCTAssertEqual(watcher.ticks, 22)
    }

    func testWatcherReportsThatRootModeCannotRepairTakeoversAndNeverClaimsSuccess() throws {
        let folder = NSTemporaryDirectory() + "aib-takeover-watch-root-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let sink = EventSink(notify: false)
        sink.quiet = true
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let watcher = Watcher(config: Config(protectedFolder: folder, tools: []), sink: sink)
        watcher.snapshot = { _ in [] }
        watcher.takeoverReconcileInterval = 0
        watcher.takeoverReconciler = { .init(unsupported: Installers.systemModeReconcileLimitation) }

        watcher.tick()
        watcher.tick()

        let notices = events.filter { $0.kind == "takeover-repair-unavailable" }
        XCTAssertEqual(notices.count, 1, "the limitation is stated once, not every poll")
        XCTAssertEqual(notices[0].detail, Installers.systemModeReconcileLimitation)
        XCTAssertTrue(events.allSatisfy { $0.kind != "takeover-restored" }, "nothing may be reported as repaired")
        XCTAssertEqual(watcher.ticks, 2, "enforcement keeps running")
    }
}
