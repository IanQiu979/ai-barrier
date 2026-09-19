import XCTest
@testable import AIBarrierKit

final class AppStateTests: XCTestCase {
    func testUserWatcherReloadsAfterConfigChangesAndDisableRemovesAutostart() throws {
        var installed = true
        var actions: [String] = []
        let operations = UserWatcherOperations(
            isInstalled: { installed },
            isRunning: { installed },
            stop: { actions.append("stop") },
            install: { config, barrier in actions.append("install:\(config):\(barrier)"); installed = true },
            start: { actions.append("start") },
            remove: { actions.append("remove"); installed = false }
        )
        let watcher = UserWatcherController(operations: operations)

        try watcher.reloadIfInstalled(configPath: "/tmp/config", barrier: "/tmp/ai-barrier")
        XCTAssertEqual(actions, ["stop", "install:/tmp/config:/tmp/ai-barrier", "start"])
        actions.removeAll()
        try watcher.disable()
        XCTAssertEqual(actions, ["stop", "remove"])
        XCTAssertFalse(watcher.isInstalled)
        actions.removeAll()
        try watcher.reloadIfInstalled(configPath: "/new", barrier: "/new/bin")
        XCTAssertTrue(actions.isEmpty, "a deliberately disabled watcher stays disabled after config edits")

        actions.removeAll()
        let failing = UserWatcherController(operations: UserWatcherOperations(
            isInstalled: { true }, isRunning: { true },
            stop: { throw BarrierError.message("cannot stop") },
            install: { _, _ in actions.append("install") }, start: { actions.append("start") },
            remove: { actions.append("remove") }
        ))
        XCTAssertThrowsError(try failing.enable(configPath: "/tmp/config", barrier: "/tmp/bin"))
        XCTAssertTrue(actions.isEmpty, "never overwrite or remove a plist while the loaded watcher may still use its old arguments")
    }

    func testLaunchPlanUsesOneProfileForEveryFolderAndRefusesPlainInstance() throws {
        let root = NSTemporaryDirectory() + "aib-launch-plan-\(getpid())"
        let app = root + "/Editor.app", executable = app + "/Contents/MacOS/Editor"
        try FileManager.default.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data().write(to: URL(fileURLWithPath: executable))
        try #"<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Editor</string></dict></plist>"#
            .write(toFile: app + "/Contents/Info.plist", atomically: true, encoding: .utf8)
        let tool = ToolSpec(id: "editor", name: "Editor", mode: .block, appPath: app,
                            executables: ["Editor"], launchArgs: ["--no-sandbox"])
        let config = Config(folders: [ProtectedFolder(path: "/tmp/one"), ProtectedFolder(path: "/tmp/two")], tools: [tool])

        let plan = try BarrierLaunchPlanner.plan(toolID: "editor", config: config, processes: [],
                                                 mayRead: { _, _ in false }, extraArguments: ["file.txt"])
        XCTAssertEqual(plan.executable, Sandbox.sandboxExec)
        XCTAssertEqual(Array(plan.arguments.suffix(3)), [executable, "--no-sandbox", "file.txt"])
        XCTAssertTrue(plan.arguments[1].contains("/tmp/one")); XCTAssertTrue(plan.arguments[1].contains("/tmp/two"))

        let plain = ProcessRecord(pid: 77, ppid: 1, uid: 501, name: "Editor", path: executable)
        XCTAssertThrowsError(try BarrierLaunchPlanner.plan(toolID: "editor", config: config, processes: [plain],
                                                           mayRead: { _, folder in folder == "/tmp/two" }))

        var alertConfig = config
        alertConfig.tools[0].mode = .alert
        let alertPlan = try BarrierLaunchPlanner.plan(toolID: "editor", config: alertConfig, processes: [],
                                                      mayRead: { _, _ in true }, extraArguments: ["file.txt"])
        XCTAssertEqual(alertPlan.executable, executable)
        XCTAssertEqual(alertPlan.arguments, ["file.txt"], "--no-sandbox is only needed inside the outer Seatbelt profile")
        XCTAssertEqual(BarrierLaunchPlanner.eventKind(for: .block), "launch-sandboxed")
        XCTAssertEqual(BarrierLaunchPlanner.eventKind(for: .alert), "launch-alert")
        XCTAssertNil(BarrierLaunchPlanner.eventKind(for: .off), "off-mode launches are ignored by the event policy")
    }

    func testAutoclosePlanTargetsTheExactVaultSession() {
        let session = VaultSession(id: "session-123", folder: "/tmp/My Vault", image: "/tmp/vault.img",
                                   closesAt: Date(timeIntervalSince1970: 2_000))
        let plan = BarrierAutoclosePlanner.plan(executable: "/Applications/AI Barrier.app/Contents/MacOS/ai-barrier",
                                                configPath: "/tmp/config with spaces.json", session: session)
        XCTAssertEqual(plan.executable, "/Applications/AI Barrier.app/Contents/MacOS/ai-barrier")
        XCTAssertEqual(plan.arguments, ["vault", "autoclose", "--config", "/tmp/config with spaces.json",
                                        "--folder", "/tmp/My Vault", "--session", "session-123"])
    }

    func testControllerAddsFolderAndUpdatesGlobalToolMode() throws {
        let root = NSTemporaryDirectory() + "aib-controller-\(getpid())"
        let one = root + "/one", two = root + "/two", configPath = root + "/config.json"
        try FileManager.default.createDirectory(atPath: one, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: two, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Config.makeDefault(folder: one).save(path: configPath)
        let controller = BarrierController(configPath: configPath)

        try controller.addFolder(path: two, mode: .openUntilAI)
        try controller.setToolMode(id: "cursor", mode: .alert)
        let saved = try Config.load(path: configPath)
        XCTAssertEqual(saved.folders.map(\.folder), [one, two])
        XCTAssertEqual(saved.tool(id: "cursor")?.mode, .alert)
    }

    func testControllerSealsNewWatchFolderWhenAgentUserIsConfigured() throws {
        let root = NSTemporaryDirectory() + "aib-controller-agent-\(getpid())"
        let one = root + "/one", two = root + "/two", configPath = root + "/config.json"
        try FileManager.default.createDirectory(atPath: one, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: two, withIntermediateDirectories: true)
        chmod(two, 0o755)
        defer { chmod(one, 0o755); chmod(two, 0o755); try? FileManager.default.removeItem(atPath: root) }
        var config = Config.makeDefault(folder: one)
        config.agentUser = AgentUserConfig(name: "daemon")
        try config.save(path: configPath)

        try BarrierController(configPath: configPath).addFolder(path: two, mode: .openUntilAI)

        XCTAssertEqual(Paths.mode(of: two), 0o700, "the configured AI user must be denied before the watcher treats it as contained")
    }

    func testControllerRejectsProtectedFolderWithAgentAllowACL() throws {
        guard let agent = Account.lookup(name: "daemon"), let captain = Account.lookup(uid: getuid()) else {
            throw XCTSkip("standard test accounts unavailable")
        }
        let root = NSTemporaryDirectory() + "aib-controller-agent-acl-\(getpid())"
        let safe = root + "/safe", granted = root + "/granted", secret = granted + "/secret"
        let configPath = root + "/config.json"
        try FileManager.default.createDirectory(atPath: safe, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: granted, withIntermediateDirectories: true)
        try ACL.grant(dir: granted, agent: agent.name, captain: captain.name)
        try FileManager.default.createDirectory(atPath: secret, withIntermediateDirectories: true)
        defer {
            try? ACL.revoke(dir: granted, agent: agent.name, captain: captain.name)
            chmod(secret, 0o755); try? FileManager.default.removeItem(atPath: root)
        }
        var config = Config.makeDefault(folder: safe)
        config.agentUser = AgentUserConfig(name: agent.name)
        try config.save(path: configPath)

        XCTAssertThrowsError(try BarrierController(configPath: configPath).addFolder(path: secret, mode: .openUntilAI))
        XCTAssertEqual(try Config.load(path: configPath).folders.map(\.folder), [safe], "a readable folder must not enter the protected set")
        XCTAssertTrue(ACL.canRead(secret, account: agent, groups: ACL.groups(of: agent)), "the inherited ACE makes chmod 700 insufficient")
    }

    func testControllerSealsOpenedVaultWhenAgentUserIsConfigured() throws {
        let root = NSTemporaryDirectory() + "aib-controller-agent-vault-\(getpid())"
        let folder = root + "/vault", configPath = root + "/config.json"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        chmod(folder, 0o755)
        defer { chmod(folder, 0o755); try? FileManager.default.removeItem(atPath: root) }
        let item = ProtectedFolder(path: folder, mode: .closedUntilHuman,
                                   vault: VaultConfig(image: root + "/vault.sparsebundle"))
        let config = Config(folders: [item], tools: [], agentUser: AgentUserConfig(name: "daemon"))
        try config.save(path: configPath)
        let operations = BarrierVaultOperations(
            create: { _, _ in nil },
            open: { item, _, _ in VaultSession(folder: item.folder, image: item.vault!.imagePath, closesAt: nil) },
            close: { _ in }
        )

        _ = try BarrierController(configPath: configPath, vaultOperations: operations).openVault(folder: folder, unlock: .imagePassword("unused"))

        XCTAssertEqual(Paths.mode(of: folder), 0o700, "a mounted vault must remain unreadable to the configured AI user")
    }

    func testControllerRestoresConfigWhenVaultCreationFails() throws {
        let root = NSTemporaryDirectory() + "aib-controller-vault-rollback-\(getpid())"
        let existing = root + "/existing", configPath = root + "/config.json"
        try FileManager.default.createDirectory(atPath: existing, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: root) }
        let original = Config.makeDefault(folder: existing)
        try original.save(path: configPath)
        let operations = BarrierVaultOperations(
            create: { _, _ in throw BarrierError.message("synthetic create failure") },
            open: { item, _, _ in VaultSession(folder: item.folder, image: item.vault!.imagePath, closesAt: nil) },
            close: { _ in }
        )
        let controller = BarrierController(configPath: configPath, vaultOperations: operations)

        XCTAssertThrowsError(try controller.createVault(path: root + "/new-vault"))
        XCTAssertEqual(try Config.load(path: configPath), original)
    }

    func testSnapshotAggregatesKernelVerdictsAcrossEveryFolder() {
        let tools = [
            ToolSpec(id: "allowed", name: "Allowed", mode: .block, executables: ["allowed-bin"]),
            ToolSpec(id: "denied", name: "Denied", mode: .block, executables: ["denied-bin"]),
            ToolSpec(id: "idle", name: "Idle", mode: .alert, executables: ["idle-bin"]),
            ToolSpec(id: "agent", name: "Agent", mode: .block, executables: ["agent-bin"]),
        ]
        let config = Config(folders: [ProtectedFolder(path: "/tmp/one"), ProtectedFolder(path: "/tmp/two")], tools: tools)
        let processes = [
            ProcessRecord(pid: 101, ppid: 1, uid: 501, name: "allowed-bin", path: "/usr/local/bin/allowed-bin"),
            ProcessRecord(pid: 202, ppid: 1, uid: 501, name: "denied-bin", path: "/usr/local/bin/denied-bin"),
            ProcessRecord(pid: 303, ppid: 1, uid: 502, name: "agent-bin", path: "/usr/local/bin/agent-bin"),
        ]

        let snapshot = DashboardSnapshot.make(config: config, processes: processes,
                                              mayRead: { pid, folder in pid == 101 && folder == "/tmp/two" },
                                              isLocked: { _ in false }, isMounted: { _ in false }, events: [], agentUid: 502)
        XCTAssertEqual(snapshot.activity.first { $0.tool.id == "allowed" }?.verdict, .allowed)
        XCTAssertEqual(snapshot.activity.first { $0.tool.id == "denied" }?.verdict, .denied)
        XCTAssertEqual(snapshot.activity.first { $0.tool.id == "idle" }?.verdict, .notRunning)
        XCTAssertEqual(snapshot.activity.first { $0.tool.id == "agent" }?.verdict, .denied,
                       "the separate AI user's mode bits deny access even though sandbox_check does not model POSIX")
        XCTAssertEqual(snapshot.activity.first { $0.tool.id == "allowed" }?.processes.map(\.pid), [101])
    }

    func testFolderStateAndAccentUseTheSettledPriority() {
        let config = Config(folders: [
            ProtectedFolder(path: "/tmp/watch"),
            ProtectedFolder(path: "/tmp/vault", mode: .closedUntilHuman,
                            vault: VaultConfig(image: "/tmp/vault.sparsebundle")),
        ], tools: [])
        let open = DashboardSnapshot.make(config: config, processes: [], mayRead: { _, _ in false },
                                          isLocked: { $0 == "/tmp/watch" }, isMounted: { $0 == "/tmp/vault" }, events: [])
        XCTAssertEqual(open.folders.first { $0.folder.path == "/tmp/watch" }?.state, .closed)
        XCTAssertEqual(open.folders.first { $0.folder.path == "/tmp/vault" }?.state, .open)
        XCTAssertEqual(open.accent, .open, "an open vault is amber when there is no alert")

        let alert = DashboardSnapshot.make(config: config, processes: [], mayRead: { _, _ in false },
                                           isLocked: { _ in false }, isMounted: { _ in true },
                                           events: [Event(kind: "ejected", detail: "denied")])
        XCTAssertEqual(alert.accent, .alert, "a recent denial/ejection overrides the open-vault accent")
        let alertMode = DashboardSnapshot.make(config: config, processes: [], mayRead: { _, _ in false },
                                               isLocked: { _ in false }, isMounted: { _ in false },
                                               events: [Event(kind: "launch-alert", detail: "alert tool started")])
        XCTAssertEqual(alertMode.accent, .alert, "an Alert-mode launch turns the shared state accent red")
    }

    func testInstalledLaunchToolsContainOnlyInstalledGUIApps() {
        let config = Config(folders: [ProtectedFolder(path: "/tmp/one")], tools: [
            ToolSpec(id: "gui", name: "GUI", mode: .block, appPath: "/Applications/GUI.app"),
            ToolSpec(id: "missing", name: "Missing", mode: .block, appPath: "/Applications/Missing.app"),
            ToolSpec(id: "cli", name: "CLI", mode: .block, executables: ["cli"]),
        ])
        let ids = DashboardSnapshot.installedLaunchTools(config: config, appExists: { $0.contains("/GUI.app/") }).map(\.id)
        XCTAssertEqual(ids, ["gui"])

        var cliOnly = config
        cliOnly.tools = [ToolSpec(id: "claude", name: "Claude", mode: .block,
                                  appPath: "/Applications/Absent.app", executables: ["definitely-installed-cli"])]
        XCTAssertTrue(DashboardSnapshot.installedLaunchTools(config: cliOnly, appExists: { _ in false }).isEmpty,
                      "an installed CLI must not make an absent GUI app launchable")
    }

    func testOnboardingRequiresFolderBeforeToolsAndDefaultsEveryToolToBlock() throws {
        var onboarding = OnboardingFlow()
        XCTAssertEqual(onboarding.step, .folder)
        XCTAssertThrowsError(try onboarding.continueToTools())
        try onboarding.chooseFolder(ProtectedFolder(path: "/tmp/private"))
        XCTAssertEqual(onboarding.step, .tools)
        XCTAssertEqual(onboarding.config?.folders.map(\.path), ["/tmp/private"])
        XCTAssertTrue(onboarding.config?.tools.allSatisfy { $0.mode == .block } == true)
        onboarding.setToolMode(id: "cursor", mode: .alert)
        XCTAssertEqual(onboarding.config?.tool(id: "cursor")?.mode, .alert)
        try onboarding.finish()
        XCTAssertEqual(onboarding.step, .complete)
    }

    func testEventLogTailReturnsNewestEventsInChronologicalOrder() throws {
        let path = NSTemporaryDirectory() + "aib-event-tail-\(getpid()).log"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let events = (1...4).map { Event(kind: "event-\($0)", detail: "detail \($0)") }
        let lines = try events.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        try lines.write(toFile: path, atomically: true, encoding: .utf8)

        XCTAssertEqual(EventLog.tail(path: path, limit: 2).map(\.kind), ["event-3", "event-4"])
        XCTAssertTrue(EventLog.tail(path: path, limit: 0).isEmpty)
    }
}
