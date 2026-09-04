import XCTest
@testable import AIBarrierKit

/// M3 pure parts. Anything that needs root (creating the user, writing sudoers, mirroring into
/// another home, `sudo -u`) is proven by scripts/acceptance-m3.sh instead. The ACL tests use the
/// `daemon` account (uid 1, present on every Mac) as a stand-in for the agent user, because an
/// ACE can only name an account that exists and the tests never create one.
final class AgentUserConfigTests: XCTestCase {
    func testAgentUserRoundTripsAndFillsDefaults() throws {
        var cfg = Config.makeDefault(folder: "/tmp/p")
        XCTAssertNil(cfg.agentUser, "off unless `user create` wrote it")
        cfg.agentUser = AgentUserConfig(name: "ai")
        let back = try Config.decode(try cfg.encoded())
        XCTAssertEqual(back.agentUser, AgentUserConfig(name: "ai", preserveEnv: AgentUserConfig.defaultPreserveEnv))
        let minimal = try Config.decode(#"{"protectedFolder":"/tmp/p","agentUser":{}}"#.data(using: .utf8)!)
        XCTAssertEqual(minimal.agentUser?.name, "ai")
        XCTAssertTrue(minimal.agentUser!.preserveEnv.contains("TERM"))
        XCTAssertTrue(minimal.agentUser!.preserveEnv.contains("CLAUDE_CODE_OAUTH_TOKEN"), "the agent has no keychain; the token must travel")
    }

    func testRejectsBadNamesAndVariables() {
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/p","agentUser":{"name":"root"}}"#.data(using: .utf8)!))
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/p","agentUser":{"name":"Ai User"}}"#.data(using: .utf8)!))
        XCTAssertThrowsError(try Config.decode(#"{"protectedFolder":"/tmp/p","agentUser":{"preserveEnv":["TERM","A=B"]}}"#.data(using: .utf8)!))
        XCTAssertNoThrow(try AgentUserConfig(name: "ai-harness").validate())
    }

    func testSudoArgvShape() {
        let argv = AgentUser.sudoArgv(agent: "ai", real: "/Users/me/.local/bin/claude", args: ["-p", "hi there"], preserveEnv: ["TERM", "LANG"])
        XCTAssertEqual(argv, ["/usr/bin/sudo", "-n", "-H", "-u", "ai", "--preserve-env=TERM,LANG", "--", "/Users/me/.local/bin/claude", "-p", "hi there"])
        XCTAssertFalse(AgentUser.sudoArgv(agent: "ai", real: "/x", args: [], preserveEnv: []).contains { $0.hasPrefix("--preserve-env") })
    }

    func testCreateCommandsAreStandardHiddenAndMarked() {
        let cmds = AgentUser.createCommands(name: "ai", password: "pw", home: "/Users/ai")
        XCTAssertEqual(cmds[0][0], "/usr/sbin/sysadminctl")
        XCTAssertTrue(cmds[0].contains("-addUser") && cmds[0].contains("ai"))
        XCTAssertFalse(cmds[0].contains("-admin"), "must be a standard user")
        XCTAssertFalse(cmds[0].contains("-roleAccount"))
        XCTAssertEqual(cmds[0][cmds[0].firstIndex(of: "-shell")! + 1], "/bin/zsh", "agents spawn $SHELL")
        XCTAssertEqual(cmds[1], ["/usr/bin/dscl", ".", "-create", "/Users/ai", "IsHidden", "1"])
        XCTAssertEqual(cmds[2].last, AgentUser.marker)
        XCTAssertGreaterThan(AgentUser.randomPassword().count, 30)
        XCTAssertNotEqual(AgentUser.randomPassword(), AgentUser.randomPassword())
    }
}

final class SudoersTests: XCTestCase {
    func testRuleParsesWithVisudo() throws {
        let text = Sudoers.rule(captain: "ian", agent: "ai", commands: ["/Users/ian/.local/bin/claude", "/opt/homebrew/bin/codex"])
        XCTAssertTrue(text.contains("ian ALL=(ai) NOPASSWD:SETENV: AI_BARRIER_AGENTS"), text)
        XCTAssertTrue(text.contains("Cmnd_Alias AI_BARRIER_AGENTS = /Users/ian/.local/bin/claude, /opt/homebrew/bin/codex"), text)
        XCTAssertFalse(text.contains("ALL=(ALL)"), "the rule must never let the captain become anyone else")
        try Sudoers.validate(text)   // /usr/sbin/visudo -cf, unprivileged
    }

    func testRuleRejectsGarbage() {
        XCTAssertThrowsError(try Sudoers.validate("ian ALL=(ai) NOPASSWD: this is not sudoers\n"))
    }

    func testPathAvoidsDotsWhichSudoersDIgnores() {
        XCTAssertEqual(Sudoers.path(agent: "ai"), "/etc/sudoers.d/ai-barrier-ai")
        XCTAssertEqual(Sudoers.path(agent: "ai.harness"), "/etc/sudoers.d/ai-barrier-ai-harness")
    }

    func testCommandsResolveOutsideTheShimDirAndFallBackToKnownDirs() throws {
        let tmp = NSTemporaryDirectory() + "aib-sudoers-\(getpid())"
        let shim = tmp + "/shims", real = tmp + "/real", known = tmp + "/known"
        for d in [shim, real, known] { try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        for p in [shim + "/claude", real + "/claude", known + "/codex"] {
            FileManager.default.createFile(atPath: p, contents: "#!/bin/sh\n".data(using: .utf8)); chmod(p, 0o755)
        }
        let oldPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        setenv("PATH", shim + ":" + real, 1)
        defer { setenv("PATH", oldPath, 1) }
        let cfg = Config.makeDefault(folder: "/tmp/p")
        let cmds = Sudoers.commands(config: cfg, skippingShimDirs: [shim], extraDirs: [known], installed: { ["claude-code", "codex"].contains($0.id) })
        XCTAssertEqual(cmds, [real + "/claude", known + "/codex"])
    }
}

final class ACLTests: XCTestCase {
    static let standIn = "daemon"

    func testParsesAclToTextFormat() {
        let text = """
        !#acl 1
        user:30B46F36-0F7A-42E1-B5C0-8D0721600E82:ian:502:allow,inherited,file_inherit,directory_inherit:read,write,execute,delete,append,delete_child,readattr,writeattr,readextattr,writeextattr,readsecurity
        group:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete
        """
        let e = ACL.parse(text: text)
        XCTAssertEqual(e.count, 2)
        XCTAssertEqual(e[0].kind, "user"); XCTAssertEqual(e[0].name, "ian"); XCTAssertEqual(e[0].id, 502)
        XCTAssertTrue(e[0].allow && e[0].inherited && e[0].inheritable)
        XCTAssertTrue(ACL.fullPermsCanonical.isSubset(of: e[0].perms))
        XCTAssertEqual(e[1].kind, "group"); XCTAssertFalse(e[1].allow); XCTAssertEqual(e[1].perms, ["delete"])
    }

    func testGrantCoversExistingTreeInheritsToNewFilesAndRevokeCleansUp() throws {
        let tmp = NSTemporaryDirectory() + "aib-acl-\(getpid())"
        try? FileManager.default.removeItem(atPath: tmp)
        let proj = tmp + "/proj", outside = tmp + "/outside"
        try FileManager.default.createDirectory(atPath: proj + "/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        try "x".write(toFile: proj + "/f.txt", atomically: true, encoding: .utf8)
        try "y".write(toFile: proj + "/sub/g.txt", atomically: true, encoding: .utf8)
        try "z".write(toFile: outside + "/secret.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: proj + "/link", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: proj + "/dangling", withDestinationPath: tmp + "/nope")
        let me = Account.lookup(uid: getuid())!
        let agent = Self.standIn

        try ACL.grant(dir: proj, agent: agent, captain: me.name)
        for p in [proj, proj + "/sub", proj + "/f.txt", proj + "/sub/g.txt"] {
            XCTAssertTrue(ACL.hasFullGrant(p, user: agent), "existing entry gets the ACE: \(p)")
        }
        XCTAssertTrue(ACL.entries(of: proj).contains { $0.name == me.name && $0.inheritable }, "captain's inheritable ACE on the dir")
        XCTAssertFalse(ACL.entries(of: proj + "/f.txt").contains { $0.name == me.name }, "captain owns existing files; no ACE needed")
        XCTAssertTrue(ACL.entries(of: outside).isEmpty && ACL.entries(of: outside + "/secret.txt").isEmpty, "a symlink out of the project must not drag the ACE onto its target")
        // What the agent would create inherits both entries (created as us here; inheritance is per directory, not per creator).
        try "n".write(toFile: proj + "/sub/new.txt", atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: proj + "/sub/deeper", withIntermediateDirectories: false)
        let new = ACL.entries(of: proj + "/sub/new.txt")
        XCTAssertTrue(new.contains { $0.name == agent && $0.inherited && ACL.fullPermsCanonical.isSubset(of: $0.perms) })
        XCTAssertTrue(new.contains { $0.name == me.name && $0.inherited })
        XCTAssertTrue(ACL.entries(of: proj + "/sub/deeper").contains { $0.name == agent && $0.inherited && $0.inheritable })
        let agentAcct = Account.lookup(name: agent)!
        let groups = ACL.groups(of: agentAcct)
        XCTAssertTrue(ACL.canRead(proj + "/f.txt", account: agentAcct, groups: groups))
        XCTAssertTrue(ACL.canTraverse(proj, account: agentAcct, groups: groups))

        try ACL.revoke(dir: proj, agent: agent, captain: me.name)
        for p in [proj, proj + "/sub", proj + "/f.txt", proj + "/sub/g.txt", proj + "/sub/new.txt", proj + "/sub/deeper"] {
            XCTAssertFalse(ACL.entries(of: p).contains { $0.name == agent || $0.name == me.name }, "clean after revoke: \(p)")
        }
    }

    func testTraverseAndReadFollowModeBitsForOtherUsers() throws {
        // Under /private/tmp (world-traversable), not NSTemporaryDirectory (a 700 per-user dir that
        // no other user can walk into, which is exactly what blockedAncestors would report).
        let tmp = "/private/tmp/aib-mode-\(getpid())"
        try? FileManager.default.removeItem(atPath: tmp)
        try FileManager.default.createDirectory(atPath: tmp + "/open", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: tmp + "/closed", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: tmp + "/closed/inner", withIntermediateDirectories: true)
        defer { chmod(tmp + "/closed", 0o755); try? FileManager.default.removeItem(atPath: tmp) }
        chmod(tmp + "/open", 0o755); chmod(tmp + "/closed", 0o700)
        let agent = Account.lookup(name: Self.standIn)!
        let g = ACL.groups(of: agent)
        XCTAssertTrue(ACL.canTraverse(tmp + "/open", account: agent, groups: g))
        XCTAssertFalse(ACL.canTraverse(tmp + "/closed", account: agent, groups: g))
        XCTAssertFalse(ACL.canRead(tmp + "/closed", account: agent, groups: g))
        XCTAssertEqual(ACL.blockedAncestors(of: tmp + "/closed/inner", account: agent), [tmp + "/closed"])
        XCTAssertTrue(ACL.blockedAncestors(of: tmp + "/open", account: agent).isEmpty, "/private/tmp is traversable all the way up")
        let exposed = HomeExposure.scan(home: tmp, agent: agent)
        XCTAssertEqual(exposed.map { $0.name }, ["open"], "only what the other user can reach is listed")
        XCTAssertTrue(Seal.isSealed(tmp + "/closed"))
        XCTAssertEqual(try Seal.seal(tmp + "/open"), 0o755)
        XCTAssertTrue(Seal.isSealed(tmp + "/open"))
        XCTAssertNil(try Seal.seal(tmp + "/open"), "already sealed: no-op")
        XCTAssertTrue(HomeExposure.scan(home: tmp, agent: agent).isEmpty, "sealed: nothing visible")
    }
}

final class GrantsTests: XCTestCase {
    func testRegistryRoundTripAndCoverage() throws {
        let tmp = NSTemporaryDirectory() + "aib-grants-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let path = Grants.path(stateDir: tmp)
        XCTAssertNil(Grants.load(path: path))
        var g = Grants(user: "ai")
        g.add("/Users/me/Developer/b"); g.add("/Users/me/Developer/a"); g.add("/Users/me/Developer/a")
        try g.save(path: path)
        let back = Grants.load(path: path)!
        XCTAssertEqual(back.dirs, ["/Users/me/Developer/a", "/Users/me/Developer/b"])
        XCTAssertTrue(back.covers("/Users/me/Developer/a/src/x.swift"))
        XCTAssertFalse(back.covers("/Users/me/Developer/ab"))
        g.remove("/Users/me/Developer/a")
        XCTAssertEqual(g.dirs, ["/Users/me/Developer/b"])
    }

    func testPolicyRefusesTheProtectedDataAndTheWholeHome() throws {
        let tmp = NSTemporaryDirectory() + "aib-policy-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        for d in ["/home/Private/notes", "/home/Developer/proj", "/vault.sparsebundle"] {
            try FileManager.default.createDirectory(atPath: tmp + d, withIntermediateDirectories: true)
        }
        var cfg = Config(protectedFolder: tmp + "/home/Private", tools: [])
        let home = tmp + "/home"
        XCTAssertNoThrow(try GrantPolicy.check(dir: tmp + "/home/Developer/proj", config: cfg, home: home))
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp + "/home/Private", config: cfg, home: home))
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp + "/home/Private/notes", config: cfg, home: home))
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp + "/home", config: cfg, home: home), "contains the folder, and is the home")
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp, config: cfg, home: home), "contains the folder")
        XCTAssertThrowsError(try GrantPolicy.check(dir: "/", config: cfg, home: home))
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp + "/home/Developer/missing", config: cfg, home: home))
        cfg.mode = .closedUntilHuman
        cfg.vault = VaultConfig(image: tmp + "/vault.sparsebundle")
        XCTAssertThrowsError(try GrantPolicy.check(dir: tmp + "/vault.sparsebundle", config: cfg, home: home), "the ciphertext is protected too")
    }

    func testPolicyRefusesEveryConfiguredFolderAndVaultImage() throws {
        let tmp = NSTemporaryDirectory() + "aib-multi-policy-\(getpid())"
        let one = tmp + "/one", two = tmp + "/two", image = tmp + "/two.sparsebundle", project = tmp + "/project"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        for path in [one, two, image, project] {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        }
        let config = Config(folders: [
            ProtectedFolder(path: one),
            ProtectedFolder(path: two, mode: .closedUntilHuman, vault: VaultConfig(image: image)),
        ], tools: [])

        XCTAssertNoThrow(try GrantPolicy.check(dir: project, config: config, home: tmp + "/home"))
        XCTAssertThrowsError(try GrantPolicy.check(dir: one, config: config, home: tmp + "/home"))
        XCTAssertThrowsError(try GrantPolicy.check(dir: two, config: config, home: tmp + "/home"))
        XCTAssertThrowsError(try GrantPolicy.check(dir: image, config: config, home: tmp + "/home"))
    }
}

final class MirrorTests: XCTestCase {
    func testPlanListsOnlyExistingConfigOfInstalledTools() throws {
        let home = NSTemporaryDirectory() + "aib-mirror-\(getpid())"
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: home + "/.claude/commands", withIntermediateDirectories: true)
        try "{}".write(toFile: home + "/.claude/settings.json", atomically: true, encoding: .utf8)
        try "secret".write(toFile: home + "/.claude/.credentials.json", atomically: true, encoding: .utf8)
        try "[user]\n\tname = Ian Q\n\temail = ian@example.com\n".write(toFile: home + "/.gitconfig", atomically: true, encoding: .utf8)
        let cfg = Config.makeDefault(folder: "/tmp/p")
        let plan = Mirror.plan(config: cfg, home: home, installed: { $0.id == "claude-code" || $0.id == "codex" })
        XCTAssertEqual(plan, [".claude/settings.json", ".claude/commands"], "no credentials, no history, nothing for tools without config")
        XCTAssertEqual(Mirror.gitIdentity(home: home)?.name, "Ian Q")
        XCTAssertEqual(Mirror.gitIdentity(home: home)?.email, "ian@example.com")
        XCTAssertThrowsError(try Mirror.sync(config: cfg, captain: Account(name: "x", uid: 502, gid: 20, home: home), agent: Account(name: "ai", uid: 503, gid: 20, home: home + "/ai")), "needs root")
    }
}

final class WatcherAgentUserTests: XCTestCase {
    /// A block-mode tool process is an offender when it runs as the captain (the kernel says it may
    /// read) and contained when it runs as the agent uid, whatever the kernel oracle says: the
    /// oracle only knows Seatbelt and TCC, and the agent is denied by mode bits.
    func testAgentUidProcessesAreContainedNotOffenders() throws {
        let home = NSTemporaryDirectory() + "aib-agent-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let folder = NSTemporaryDirectory() + "aib-agent-\(getpid())"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // Vault mode so an offender is only logged (never chmod-locks or kills anything here).
        var cfg = Config(protectedFolder: folder, mode: .closedUntilHuman, vault: VaultConfig(image: folder + ".sparsebundle"),
                         tools: [ToolSpec(id: "mine", name: "Mine", mode: .block, executables: ["agentproc"]),
                                 ToolSpec(id: "theirs", name: "Theirs", mode: .block, executables: ["agentproc2"])],
                         agentUser: AgentUserConfig(name: "ai"))
        cfg.watcher.notify = false
        let sink = EventSink(notify: false); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        w.ignoredPids = []
        w.vaultIsMounted = { _ in false }
        w.agentUid = 599
        let me = getpid()   // a real, unsandboxed pid: the kernel oracle says "may read"
        w.snapshot = { _ in [
            ProcessRecord(pid: me, ppid: 1, uid: Int(getuid()), name: "agentproc", path: "/x/agentproc"),
            ProcessRecord(pid: me, ppid: 1, uid: 599, name: "agentproc2", path: "/x/agentproc2"),
        ] }
        let r = w.tick()
        XCTAssertEqual(r.offenders.map { $0.tool.id }, ["mine"])
        XCTAssertEqual(r.contained.map { $0.tool.id }, ["theirs"])
        let contained = events.first { $0.kind == "contained-tool" }
        XCTAssertEqual(contained?.tool, "theirs")
        XCTAssertTrue(contained?.detail.contains("as uid 599 (the agent user); POSIX denies it") ?? false, contained?.detail ?? "none")
        XCTAssertEqual(events.first { $0.kind == "unsandboxed-tool" }?.tool, "mine")
        // Without an agent uid the same agent process is an offender like any other.
        w.agentUid = nil
        let w2 = Watcher(config: cfg, sink: sink); w2.ignoredPids = []; w2.vaultIsMounted = { _ in false }; w2.snapshot = w.snapshot
        XCTAssertEqual(Set(w2.tick().offenders.map { $0.tool.id }), ["mine", "theirs"])
    }

    /// Regression: with the default configuration (no agent user at all) a genuinely sandboxed
    /// process must still be contained. The classification used to be gated on `agentUid` being
    /// set, so every barrier-launched tool counted as an offender on a default install.
    func testSandboxedProcessIsContainedWithoutAnAgentUser() throws {
        let home = NSTemporaryDirectory() + "aib-nouser-home-\(getpid())"
        setenv("AI_BARRIER_HOME", home, 1)
        defer { unsetenv("AI_BARRIER_HOME"); try? FileManager.default.removeItem(atPath: home) }
        let folder = NSTemporaryDirectory() + "aib-nouser-\(getpid())"
        try? FileManager.default.removeItem(atPath: folder)
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }

        // A real Seatbelt-confined child: the kernel oracle, not a stub, decides this one.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: Sandbox.sandboxExec)
        child.arguments = ["-p", Sandbox.profile(protecting: folder), "/bin/sleep", "30"]
        try child.run()
        defer { child.terminate(); child.waitUntilExit() }
        let sandboxed = child.processIdentifier
        var waited = 0
        while Sandbox.mayRead(pid: sandboxed, path: folder), waited < 100 { usleep(20_000); waited += 1 }
        XCTAssertFalse(Sandbox.mayRead(pid: sandboxed, path: folder), "child never became sandboxed")

        // Vault mode so an offender would only be logged here, never chmod-locking or killing.
        var cfg = Config(protectedFolder: folder, mode: .closedUntilHuman, vault: VaultConfig(image: folder + ".sparsebundle"),
                         tools: [ToolSpec(id: "inside", name: "Inside", mode: .block, executables: ["sleeper-in"]),
                                 ToolSpec(id: "outside", name: "Outside", mode: .block, executables: ["sleeper-out"])])
        cfg.watcher.notify = false
        XCTAssertNil(cfg.agentUser, "the default configuration has no agent user")
        let sink = EventSink(notify: false); sink.quiet = true; sink.postsBanners = false
        var events: [Event] = []
        sink.onEmit = { events.append($0) }
        let w = Watcher(config: cfg, sink: sink)
        w.ignoredPids = []
        w.vaultIsMounted = { _ in false }
        XCTAssertNil(w.agentUid)
        w.snapshot = { _ in [
            ProcessRecord(pid: sandboxed, ppid: 1, uid: Int(getuid()), name: "sleeper-in", path: "/x/sleeper-in"),
            ProcessRecord(pid: getpid(), ppid: 1, uid: Int(getuid()), name: "sleeper-out", path: "/x/sleeper-out"),
        ] }
        let r = w.tick()
        XCTAssertEqual(r.contained.map { $0.process.pid }, [sandboxed])
        XCTAssertEqual(r.offenders.map { $0.process.pid }, [getpid()], "the unsandboxed twin is still an offender")
        XCTAssertEqual(events.first { $0.kind == "contained-tool" }?.pid, sandboxed)
        XCTAssertTrue(events.first { $0.kind == "contained-tool" }?.detail.contains("inside the barrier; the kernel denies it") ?? false)
    }
}

final class AgentUserDoctorTests: XCTestCase {
    func testChecksNameEveryPieceAndFailHonestlyWithoutARule() throws {
        let tmp = NSTemporaryDirectory() + "aib-udoc-\(getpid())"
        try? FileManager.default.removeItem(atPath: tmp)
        try FileManager.default.createDirectory(atPath: tmp + "/Private", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: tmp + "/proj", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        chmod(tmp + "/Private", 0o700)
        let me = Account.lookup(uid: getuid())!
        var cfg = Config(protectedFolder: tmp + "/Private", tools: Config.defaultTools(), agentUser: AgentUserConfig(name: "daemon"))
        let checks = Doctor.agentUserChecks(config: cfg, account: Account(name: me.name, uid: me.uid, gid: me.gid, home: tmp),
                                            grants: Grants(user: "daemon", dirs: [tmp + "/proj", tmp + "/gone"]),
                                            installed: { $0.id == "claude-code" })
        let names = checks.map { $0.name }
        XCTAssertTrue(names.contains("agent user") && names.contains("agent user is standard") && names.contains("folder sealed against agent"), names.joined(separator: ", "))
        XCTAssertEqual(checks.first { $0.name == "folder sealed against agent" }?.verdict, .pass)
        XCTAssertEqual(checks.first { $0.name == "agent user is standard" }?.verdict, .pass)
        XCTAssertEqual(checks.first { $0.name == "grant" && $0.detail.hasPrefix(tmp + "/proj") }?.verdict, .fail, "no ACE on it")
        XCTAssertEqual(checks.first { $0.name == "grant" && $0.detail.contains("/gone") }?.verdict, .warn)
        if let s = checks.first(where: { $0.name.hasPrefix("sudoers: claude") }) {
            XCTAssertEqual(s.verdict, .fail, "no rule for daemon on this Mac: \(s.detail)")
        }
        chmod(tmp + "/Private", 0o755)
        XCTAssertEqual(Doctor.agentUserChecks(config: cfg, account: me, grants: nil).first { $0.name == "folder sealed against agent" }?.verdict, .fail)
        cfg.agentUser = AgentUserConfig(name: "no-such-user-\(getpid())")
        XCTAssertEqual(Doctor.agentUserChecks(config: cfg, account: me, grants: nil).first?.verdict, .fail)
        XCTAssertTrue(Doctor.agentUserChecks(config: Config(protectedFolder: "/tmp/p", tools: []), account: me, grants: nil).isEmpty, "nothing without agentUser")
    }
}
