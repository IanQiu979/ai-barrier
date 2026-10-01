import Foundation
import AIBarrierKit

// MARK: - helpers

func fail(_ msg: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(("ai-barrier: " + msg + "\n").data(using: .utf8)!)
    exit(code)
}

func loadConfig(_ opts: Options) -> Config {
    do { return try Config.load(path: opts.configPath) } catch { fail("\(error)") }
}

func selectedFolder(_ config: Config, _ options: Options) -> ProtectedFolder {
    do { return try config.folder(matching: options.values["folder"]) }
    catch { fail("\(error)") }
}

/// Single-folder view used by commands that target one vault. Global watcher/tool policy is kept.
func scopedConfig(_ config: Config, folder: ProtectedFolder) -> Config {
    Config(folders: [folder], watcher: config.watcher, tools: config.tools,
           agentUser: config.agentUser, network: config.network)
}

func protectedFolderNames(_ config: Config) -> String {
    config.folders.map { $0.name }.joined(separator: ", ")
}

struct Options {
    var configPath: String?
    var flags: Set<String> = []
    var values: [String: String] = [:]
    var positional: [String] = []
    var passthrough: [String] = []   // everything after "--"
}

func parse(_ args: [String]) -> Options {
    var o = Options()
    var i = 0
    while i < args.count {
        let a = args[i]
        if a == "--" { o.passthrough = Array(args[(i + 1)...]); break }
        if a.hasPrefix("--") {
            let name = String(a.dropFirst(2))
            #if DEBUG
            let harness = ["system-root"]   // the root-mode harness (scripts/acceptance-m1.sh); never in a release build
            #else
            let harness: [String] = []
            #endif
            let valued = ["config", "folder", "tool", "ignore-pid", "action", "user", "log", "for", "image", "size", "session", "name", "extension", "native-host-dir",
                          "owner-only", "time-lock", "until", "to", "idle", "n", "item"] + harness
            if valued.contains(name), i + 1 < args.count {
                if name == "ignore-pid" { o.values[name] = (o.values[name].map { $0 + "," } ?? "") + args[i + 1] }
                else { o.values[name] = args[i + 1] }
                i += 2; continue
            }
            o.flags.insert(name)
        } else if a == "-y" {
            o.flags.insert("y")
        } else {
            o.positional.append(a)
        }
        i += 1
    }
    o.configPath = o.values["config"].map { Paths.expand($0) }
    #if DEBUG
    if let r = o.values["system-root"] { setenv("AI_BARRIER_SYSTEM_ROOT", Paths.expand(r), 1) }
    #endif
    return o
}

/// The real system layout, or (debug builds only) the harness one (`--system-root` / `AI_BARRIER_SYSTEM_ROOT`).
var systemLayout: SystemLayout { SystemLayout.current }

/// The captain's config: `--config`, else `AI_BARRIER_CONFIG`, else the stock path in *their* home
/// (under sudo `Config.defaultPath` would be root's).
func userConfigPath(_ o: Options, _ account: Account) -> String {
    if let p = o.configPath { return p }
    if let e = ProcessInfo.processInfo.environment["AI_BARRIER_CONFIG"], !e.isEmpty { return Paths.expand(e, home: account.home) }
    return account.home + "/.config/ai-barrier/config.json"
}

/// The login user the daemon protects a folder for: `--user`, else who typed `sudo`, else us.
func captainAccount(_ o: Options) -> Account {
    if let u = o.values["user"] { return Account.lookup(name: u) ?? { fail("unknown user \(u)") }() }
    return Account.invoking() ?? { fail("cannot determine the login user; pass --user <name>") }()
}

func processHits(config: Config, ignoring: Set<pid_t>) -> [ToolMatcher.Hit] {
    ToolMatcher.hits(in: ProcessScanner.snapshot(), tools: config.tools, ignoring: ignoring)
}

/// Shims, launchers and the LaunchAgent all embed the absolute path of this binary.
func warnIfEphemeralBinary() {
    let me = Installers.selfPath()
    if Installers.isEphemeralBinary(me) {
        FileHandle.standardError.write("""
        WARNING: this ai-barrier binary lives in a build directory (\(me)).
                 Everything installed now points at that path and breaks when the build dir is cleaned or moved.
                 Prefer: swift build -c release && cp .build/release/ai-barrier ~/.local/bin/ && ~/.local/bin/ai-barrier …

        """.data(using: .utf8)!)
    }
}

var stopRequested = false
func installSignalHandlers() {
    signal(SIGINT) { _ in stopRequested = true }
    signal(SIGTERM) { _ in stopRequested = true }
    signal(SIGHUP) { _ in stopRequested = true }
}

// MARK: - commands

func cmdInit(_ o: Options) {
    guard let folderArg = o.values["folder"] else { fail("usage: ai-barrier init --folder <path> [--noindex] [--force]") }
    let requested = Paths.expand(folderArg)
    let policy: IndexingPolicy = o.flags.contains("noindex") ? .noIndexSuffix : .metadataNeverIndex
    // The .noindex policy renames the directory, so validate the path the config will actually
    // carry — before anything touches disk. A folder AI Barrier goes on to refuse must never be
    // left holding a stray Spotlight marker or a renamed directory.
    let intended = policy == .noIndexSuffix && !requested.lowercased().hasSuffix(".noindex")
        ? requested + ".noindex" : requested
    var folder = requested
    var cfg = Config(folders: [ProtectedFolder(path: intended, indexing: policy)], watcher: WatcherConfig(), tools: Config.defaultTools())
    let path = o.configPath ?? Config.defaultPath
    if Paths.exists(path) && !o.flags.contains("force") { fail("config exists at \(path); pass --force to overwrite") }
    // `--noindex` renames, so the folder that gets mutated and the path the config ends up
    // carrying are two different paths. Both have to clear validation, and the mutated one first:
    // otherwise `--folder ~ --noindex` validates "/Users/x.noindex" and then renames "/Users/x".
    let requestedCheck = Config(folders: [ProtectedFolder(path: requested)], watcher: WatcherConfig(),
                                tools: Config.defaultTools())
    do { try requestedCheck.validate() } catch { fail("\(error)") }
    do { try cfg.validate() } catch { fail("\(error)") }
    do {
        if !Paths.exists(folder) { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        folder = try SpotlightProtection.apply(to: folder, policy: policy)
        cfg.folders[0].path = folder
        try cfg.validate()
        try cfg.save(path: path)
    } catch {
        if folder != requested, Paths.exists(folder), !Paths.exists(requested) {
            try? FileManager.default.moveItem(atPath: folder, toPath: requested)
        }
        fail("\(error)")
    }
    print("wrote \(path)")
    print("protecting \(folder)")
    print("tools: " + cfg.tools.map { "\($0.id)=\($0.mode.rawValue)" }.joined(separator: ", "))
    print("next: `ai-barrier check`, then `ai-barrier shim install` and `ai-barrier watch`")
}

func cmdSpotlight(_ o: Options) {
    let configPath = o.configPath ?? Config.defaultPath
    var config = loadConfig(o)
    let selected = selectedFolder(config, o)
    if selected.isVault && Vault.isMounted(selected.folder) {
        fail("close the vault before changing its mount-point indexing policy")
    }
    if FolderLock.isLocked(selected.folder) {
        fail("unlock \(selected.folder) before changing its indexing policy")
    }
    let policy: IndexingPolicy = o.flags.contains("noindex") ? .noIndexSuffix : .metadataNeverIndex
    var updated = selected
    guard let selectedIndex = config.folders.firstIndex(where: { $0.folder == selected.folder }) else {
        fail("configured folder disappeared while applying its indexing policy")
    }
    let oldPath = selected.folder
    var newPath = oldPath
    do {
        newPath = try SpotlightProtection.apply(to: oldPath, policy: policy)
        updated.path = newPath
        updated.indexing = policy
        config.folders[selectedIndex] = updated
        try config.validate()
        try config.save(path: configPath)
    } catch {
        if newPath != oldPath, Paths.exists(newPath), !Paths.exists(oldPath) {
            try? FileManager.default.moveItem(atPath: newPath, toPath: oldPath)
        }
        fail("\(error)")
    }
    print(policy == .noIndexSuffix
          ? "renamed and configured \(newPath) with the .noindex Spotlight exclusion"
          : "created \(newPath)/\(SpotlightProtection.marker)")
}

func cmdBrowser(_ o: Options) {
    let action = o.positional.dropFirst().first ?? ""
    // One state dir for every browser command: an explicit AI_BARRIER_HOME (or an explicit
    // --native-host-dir) wins, then the dir baked into the installed host's wrapper, then the
    // account default.
    let hostDirectory = o.values["native-host-dir"].map { Paths.expand($0) }
    let browserStateDir = BrowserNativeHost.resolvedStateDir(directory: hostDirectory)
    let manifestPath = browserStateDir + "/browser-manifest.json"
    let retirementPath = browserStateDir + "/browser-retired.json"
    let divergentAmbientState = manifestPath != Paths.browserManifestPath
    switch action {
    case "refresh":
        do {
            let manifest = try BrowserProtection.refresh(config: loadConfig(o), path: manifestPath)
            print("hashed \(manifest.allHashes.count) protected file content\(manifest.allHashes.count == 1 ? "" : "s"); \(manifest.blockedHashes.count) blocked, \(manifest.allowedHashes.count) explicitly granted")
            if BrowserRetirement.load(path: retirementPath) != nil {
                FileHandle.standardError.write(Data("WARNING: a retirement is pending, so the extension is told to stop blocking and none of these hashes reach Chrome.\n         Run `ai-barrier browser install --extension <BrowserExtension>` to cancel it, or `ai-barrier browser uninstall` to finish.\n".utf8))
            }
            print(manifestPath)
            if divergentAmbientState {
                print("note: this is the state dir baked into the installed Chrome native host, not \(Paths.browserManifestPath)")
            }
        } catch { fail("\(error)") }
    case "status":
        do {
            let manifest = try BrowserHashManifest.load(path: manifestPath)
            print("browser manifest  \(manifestPath)\(divergentAmbientState ? " (read by the installed native host)" : "")")
            print("  protected hashes  \(manifest.allHashes.count)")
            print("  blocked hashes    \(manifest.blockedHashes.count)")
            print("  explicit grants   \(manifest.allowedHashes.count)")
            let native = BrowserNativeHost.manifestPath()
            print("  native host       \(Paths.exists(native) ? native : "not installed — `ai-barrier browser install --extension <BrowserExtension>`")")
            if let retirement = BrowserRetirement.load(path: retirementPath) {
                print("  retirement        announced \(retirement.retiredAt)")
                if retirement.acknowledgedAt == nil {
                    print("                    not yet picked up — open a configured AI page in every Chrome profile running the extension, then `ai-barrier browser uninstall`")
                } else {
                    print("                    acknowledged by one Chrome profile (the host cannot see the others); open the rest, then `ai-barrier browser uninstall`")
                }
            }
        } catch { fail("\(error)") }
    case "grant", "revoke":
        guard let file = o.positional.dropFirst(2).first else {
            fail("usage: ai-barrier browser \(action) <file>")
        }
        let path = absoluteDir(file)
        guard !Paths.isDirectory(path) else { fail("expected a file, got directory: \(path)") }
        do {
            if action == "grant" {
                let hash = try BrowserProtection.grant(file: path, manifestPath: manifestPath)
                print("granted \(path) (sha256 \(hash)); renamed/moved copies with the same content are also granted")
            } else {
                try BrowserProtection.revoke(file: path, manifestPath: manifestPath)
                print("revoked browser grant for \(path); matching protected content is blocked again")
            }
        } catch { fail("\(error)") }
    case "install":
        guard !Paths.isRoot else { fail("install the Chrome native host as the login user, not root") }
        guard let extensionPath = o.values["extension"].map({ Paths.expand($0) }) else {
            fail("usage: ai-barrier browser install --extension <path-to-BrowserExtension> [--native-host-dir <dir>]")
        }
        let manifestJSON = extensionPath + "/manifest.json"
        guard let data = FileManager.default.contents(atPath: manifestJSON),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["key"] as? String == BrowserNativeHost.extensionPublicKey else {
            fail("\(manifestJSON) is missing or does not carry AI Barrier's stable extension key")
        }
        warnIfEphemeralBinary()
        do {
            // Clear the record the currently installed host reads *and* the one the host installed
            // now will read; a reinstall that moves state dirs must not leave either behind.
            BrowserRetirement.clear(path: retirementPath)
            let native = try BrowserNativeHost.install(binary: Installers.selfPath(),
                                                       directory: hostDirectory)
            BrowserRetirement.clear(path: BrowserNativeHost.resolvedStateDir(directory: hostDirectory) + "/browser-retired.json")
            print("installed native messaging host: \(native)")
            print("unpacked extension only (nothing was published):")
            print("  1. open chrome://extensions")
            print("  2. enable Developer mode, choose Load unpacked, and select \(extensionPath)")
            print("  3. extension id must be \(BrowserNativeHost.extensionID)")
            print("  4. run `ai-barrier browser refresh`, then `ai-barrier browser status`")
        } catch { fail("\(error)") }
    case "uninstall":
        guard !Paths.isRoot else { fail("retire the Chrome native host as the login user, not root") }
        let hostDir = hostDirectory
        let declaration = hostDir.map { $0 + "/\(BrowserNativeHost.name).json" } ?? BrowserNativeHost.manifestPath()
        let purge = o.flags.contains("purge")
        let existing = BrowserRetirement.load(path: retirementPath)
        if existing == nil && !purge && Paths.exists(declaration) {
            do { try BrowserRetirement(retiredAt: Date()).save(path: retirementPath) } catch { fail("\(error)") }
            print("announced retirement to the AI Barrier extension; the native host stays registered until it is picked up.")
            print("  1. open a configured AI page (or the extension's options page) once in EVERY Chrome profile that runs the extension,")
            print("     so each one clears its blocking state — the durable flag is per profile, this host declaration is shared")
            print("  2. re-run `ai-barrier browser uninstall` to remove the native messaging host")
            print("`ai-barrier browser uninstall --purge` skips step 1, which leaves the extension refusing uploads until it is reset from its options page.")
        } else {
            if let existing, existing.acknowledgedAt == nil, !purge {
                print("the extension has not picked up the retirement yet; open a configured AI page once, or re-run with --purge to remove the host anyway")
                return
            }
            let removed = BrowserNativeHost.deregister(home: Paths.home, directory: hostDir)
            BrowserRetirement.clear(path: retirementPath)
            if removed.isEmpty { print("no Chrome native messaging host was registered") }
            removed.forEach { print("removed \($0)") }
            if purge && existing?.acknowledgedAt == nil {
                print("NOTE: the extension never acknowledged the retirement. If it still refuses uploads, reset it from its options page.")
            } else if existing?.acknowledgedAt != nil {
                // The host cannot enumerate Chrome profiles: one acknowledgement is one profile.
                print("NOTE: the acknowledgement came from one Chrome profile. Any other profile running the extension that")
                print("      never saw the retirement will keep refusing uploads; reset those from the extension's options page.")
            }
        }
    case "native-host":
        do {
            _ = try NativeMessage.read(from: .standardInput)
            // Retirement is announced while this host is still registered precisely so the
            // extension can be told to stop failing closed before its only channel disappears.
            if let retirement = BrowserRetirement.load() {
                let response: [String: Any] = [
                    "retired": true, "blockedHashes": [String](),
                    "retiredAt": ISO8601DateFormatter().string(from: retirement.retiredAt)
                ]
                try NativeMessage.write(JSONSerialization.data(withJSONObject: response), to: .standardOutput)
                BrowserRetirement.recordAcknowledgement()
                return
            }
            // An absent manifest is not "nothing to protect": it is the barrier never having run
            // here, or a daemon writing somewhere this host cannot see. Answering ok with an empty
            // list would teach the extension that the barrier works here and classify every upload
            // against nothing.
            guard Paths.exists(Paths.browserManifestPath) else {
                throw BarrierError.message("no protected hash manifest at \(Paths.browserManifestPath); run `ai-barrier browser refresh` (a root install needs `sudo ai-barrier install --system` so the daemon writes this account's manifest)")
            }
            let manifest = try BrowserHashManifest.load()
            let response: [String: Any] = [
                "blockedHashes": manifest.blockedHashes.sorted(),
                "updatedAt": ISO8601DateFormatter().string(from: manifest.updatedAt)
            ]
            try NativeMessage.write(JSONSerialization.data(withJSONObject: response), to: .standardOutput)
        } catch {
            let response: [String: Any] = ["blockedHashes": [String](), "error": "\(error)"]
            if let data = try? JSONSerialization.data(withJSONObject: response) {
                try? NativeMessage.write(data, to: .standardOutput)
            }
            exit(1)
        }
    default:
        fail("usage: ai-barrier browser refresh|status|grant <file>|revoke <file>|install --extension <dir> [--native-host-dir <dir>]|uninstall [--purge]")
    }
}

func cmdProfile(_ o: Options) {
    let cfg = loadConfig(o)
    print(Sandbox.profile(for: cfg), terminator: "")
}

func cmdStatus(_ o: Options) {
    let cfg = loadConfig(o)
    print("AI Barrier")
    print("  config    \(o.configPath ?? Config.defaultPath)")
    for item in cfg.folders {
        let folder = item.folder
        var fdesc = Paths.exists(folder) ? "exists" : "MISSING"
        if let m = Paths.mode(of: folder) { fdesc += String(format: ", mode %03o", m) }
        if FolderLock.isLocked(folder) { fdesc += FolderLock.tampered(folder) ? ", LOCKED (tampered!)" : ", LOCKED by watcher" }
        print("  folder    \(folder)  [\(item.isVault ? "Vault" : "Watch")] (\(fdesc))")
        if let vault = item.vault, item.isVault { print("  vault     \(vaultSummary(scopedConfig(cfg, folder: item), vault))") }
    }
    var agent: Account?
    if let au = cfg.agentUser {
        agent = AgentUser.lookup(au.name)
        let grants = Grants.load()?.dirs.count ?? 0
        print("  agent     " + (agent.map { "\(au.name) (uid \($0.uid)); CLI tools run as it through the shims, \(grants) granted director\(grants == 1 ? "y" : "ies"); `ai-barrier user status`" }
                                ?? "\(au.name) MISSING — `sudo ai-barrier user create` (shimmed tools refuse to start until then)"))
    }
    print("  shims     \(Paths.shimDir)  (on PATH: \(Installers.shimsOnPath ? "yes" : "no — add it first in PATH"))")
    print("  watcher   action=\(cfg.watcher.blockAction.rawValue) poll=\(cfg.watcher.pollIntervalMs)ms (\(cfg.watcher.lockedPollIntervalMs)ms while locked) notify=\(cfg.watcher.notify)")
    print("  network   \(cfg.network.enabled ? "alert-only; poll=\(cfg.network.pollIntervalSec)s; \(cfg.network.endpoints.count) known AI endpoints" : "not observed")")
    let layout = systemLayout
    if layout.isInstalled {
        let st = SystemInstall.daemonStatus(layout: layout)
        print("  system    \(st.pid.map { "root daemon running (pid \($0))" } ?? "root daemon installed but not running") — \(layout.daemonPlistPath); `ai-barrier doctor` for details")
        if cfg.tools.contains(where: { $0.appPath != nil && Installers.isTakeover(tool: $0) }) {
            print("            takeover update repair is OFF under the root daemon — \(Installers.systemModeReconcileLimitation)")
        }
        print("  events    \(layout.eventLogPath)")
    } else {
        print("  autostart \(autostartSummary())")
        print("  events    \(Paths.eventLogPath)")
    }
    print("")
    let hits = processHits(config: cfg, ignoring: [getpid()])
    let agentHits = agent.map { ToolMatcher.hits(in: ProcessScanner.snapshot(uid: Int($0.uid)), tools: cfg.tools) } ?? []
    for t in cfg.tools {
        let running = hits.filter { $0.tool.id == t.id }
        let asAgent = agentHits.filter { $0.tool.id == t.id }
        var line = "  \(t.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(t.name.padding(toLength: 16, withPad: " ", startingAt: 0)) mode=\(t.mode.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) installed=\(t.isInstalled ? "yes" : "no ")"
        if t.mode == .block, let a = t.blockAction { line += " action=\(a.rawValue)" }
        if let app = t.appPath {
            let launcherTool = ToolSpec(id: t.id, name: t.name, mode: t.mode, appPath: app)
            if Installers.isTakeover(tool: launcherTool) { line += " launcher=takeover" }
            else if Paths.exists(Installers.launcherPath(for: launcherTool)) { line += " launcher=yes" }
        }
        print(line)
        if !asAgent.isEmpty {
            let names = Set(asAgent.map { $0.process.basename }).sorted().joined(separator: ", ")
            print("               \(asAgent.count) process\(asAgent.count == 1 ? "" : "es") running as \(cfg.agentUser!.name) (\(names)): denied by construction")
        }
        if running.isEmpty { print(asAgent.isEmpty ? "               not running" : "               none running as you"); continue }
        // Collapse to one line per distinct executable so Chromium helper swarms stay readable.
        var seen: [String: (pid_t, Int, Bool, Bool)] = [:]
        for h in running {
            let can = cfg.folders.contains { Sandbox.mayRead(pid: h.process.pid, path: $0.folder) }
            let sb = Sandbox.isSandboxed(pid: h.process.pid)
            if var e = seen[h.process.basename] { e.1 += 1; e.2 = e.2 || can; seen[h.process.basename] = e }
            else { seen[h.process.basename] = (h.process.pid, 1, can, sb) }
        }
        for (name, e) in seen.sorted(by: { $0.key < $1.key }) {
            let verdict: String
            if e.2 { verdict = t.mode == .block ? "CAN READ A PROTECTED FOLDER — outside the barrier" : "can read a protected folder (alert mode)" }
            else { verdict = "denied from every protected folder by kernel (\(e.3 ? "sandboxed" : "TCC"))" }
            print("               pid \(e.0)\(e.1 > 1 ? " (+\(e.1 - 1) helpers)" : "")  \(name): \(verdict)")
        }
    }
    let uncontained = hits.contains { hit in hit.tool.mode == .block && cfg.folders.contains { Sandbox.mayRead(pid: hit.process.pid, path: $0.folder) } }
    let exposed = cfg.folders.contains { item in item.isVault ? Vault.isMounted(item.folder) : !FolderLock.isLocked(item.folder) }
    if uncontained && exposed {
        print("\n  ! a block-mode tool is running outside the barrier and at least one protected folder is exposed. Is `ai-barrier watch` running?")
    }
}

func autostartSummary() -> String {
    let path = Installers.launchAgentPath()
    guard Paths.exists(path) else { return "not installed — run `ai-barrier autostart install`" }
    let st = Installers.watchAgentStatus()
    if !st.loaded { return "installed, not loaded — run `ai-barrier autostart start`" }
    if let pid = st.pid { return "running (pid \(pid), via launchd)" }
    return "loaded but not running (last exit \(st.lastExit.map(String.init) ?? "?")) — see \(Installers.watchLogPath())"
}

func cmdCheck(_ o: Options) {
    let cfg = loadConfig(o)
    var ok = true
    func report(_ name: String, _ pass: Bool, _ detail: String) {
        print("  [\(pass ? "PASS" : "FAIL")] \(name): \(detail)")
        if !pass { ok = false }
    }
    print("Self-test for \(cfg.folders.count) protected folder\(cfg.folders.count == 1 ? "" : "s")")
    report("sandbox-exec present", Paths.exists(Sandbox.sandboxExec), Sandbox.sandboxExec)
    let profile = Sandbox.profile(for: cfg)
    for item in cfg.folders {
        let folder = item.folder
        print("\n\(item.name) [\(item.isVault ? "Vault" : "Watch")] — \(folder)")
        report("folder exists", Paths.isDirectory(folder), folder)
        guard Paths.isDirectory(folder) else { continue }
        if item.isVault, let vault = item.vault, !Vault.isMounted(folder) {
            print("  [info] vault is closed; open it for live folder probes")
            do {
                let (status, output) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", vault.imagePath])
                report("sandboxed vault image is denied", status != 0 && output.contains("not permitted"), output.trimmingCharacters(in: .whitespacesAndNewlines))
            } catch { fail("\(error)") }
            continue
        }
        let probe = folder + "/.ai-barrier-probe-\(getpid())"
        let wrote = FileManager.default.createFile(atPath: probe, contents: Data("probe\n".utf8))
        do {
            let (plainStatus, plainOut) = try Sandbox.runCaptured(profile: "(version 1)(allow default)", argv: ["/bin/cat", probe])
            report("control: unsandboxed cat can read", wrote && plainStatus == 0 && plainOut.contains("probe"), "exit \(plainStatus)")
            let (readStatus, readOut) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", probe])
            report("sandboxed cat is denied", readStatus != 0 && readOut.contains("not permitted"), readOut.trimmingCharacters(in: .whitespacesAndNewlines))
            let (listStatus, listOut) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", folder])
            report("sandboxed ls is denied", listStatus != 0 && listOut.contains("not permitted"), listOut.trimmingCharacters(in: .whitespacesAndNewlines))
            let (childStatus, childOut) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/sh", "-c", "/bin/sh -c 'cat \"\(probe)\"'"])
            report("nested child inherits denial", childStatus != 0 && childOut.contains("not permitted"), "exit \(childStatus)")
            let writeProbe = folder + "/.ai-barrier-write-probe"
            let (writeStatus, _) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/sh", "-c", "echo x > \"\(writeProbe)\""])
            let leaked = Paths.exists(writeProbe)
            if leaked { try? FileManager.default.removeItem(atPath: writeProbe) }
            report("sandboxed write is denied", writeStatus != 0 && !leaked, "exit \(writeStatus)")
        } catch {
            try? FileManager.default.removeItem(atPath: probe)
            fail("\(error)")
        }
        try? FileManager.default.removeItem(atPath: probe)
    }
    do {
        let (status, output) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", "/etc/hosts"])
        report("sandboxed read outside folders still works", status == 0 && !output.isEmpty, "exit \(status)")
        if cfg.folders.contains(where: \.isVault) {
            let (diskStatus, diskOut) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", "-l", "/dev/disk0"])
            report("sandboxed raw disk access is denied", diskStatus != 0 && diskOut.contains("not permitted"), diskOut.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    } catch { fail("\(error)") }
    print(ok ? "\nAll checks passed: the kernel blocks sandboxed processes from every configured folder." : "\nSome checks FAILED.")
    exit(ok ? 0 : 1)
}

func cmdRun(_ o: Options) {
    let cfg = loadConfig(o)
    guard let cmd = o.passthrough.first else { fail("usage: ai-barrier run [--tool <id>] -- <command> [args...]") }
    let tool = o.values["tool"].flatMap { cfg.tool(id: $0) }
    if let id = o.values["tool"], tool == nil { fail("unknown tool id \(id)") }
    guard let real = Paths.which(cmd, skipping: [Paths.shimDir]) else { fail("command not found (outside the shim dir): \(cmd)") }
    let argv = [real] + Array(o.passthrough.dropFirst())
    let mode = tool?.mode ?? .block
    let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
    switch mode {
    case .block:
        if let au = cfg.agentUser { runAsAgent(cfg: cfg, au: au, tool: tool, real: real, args: Array(o.passthrough.dropFirst()), sink: sink) }
        sink.emit(Event(kind: "run-sandboxed", tool: tool?.id, detail: "\(real) inside barrier for \(cfg.folders.map(\.folder).joined(separator: ", "))"))
        // Chromium-based apps launched as plain commands also need --no-sandbox.
        let err = Sandbox.exec(profile: Sandbox.profile(for: cfg), argv: argv, env: ["AI_BARRIER": "1"])
        fail("\(err)")
    case .alert:
        sink.emit(Event(kind: "run-alert", tool: tool?.id, detail: "\(real) started unsandboxed (alert mode)"),
                  banner: "\(tool?.name ?? cmd) started; it can read \(protectedFolderNames(cfg))")
        fallthrough
    case .off:
        var cargs = argv.map { strdup($0) } + [nil]
        execv(real, &cargs)
        fail("execv failed: \(String(cString: strerror(errno)))")
    }
}

func cmdLaunch(_ o: Options) {
    let cfg = loadConfig(o)
    guard let id = o.positional.dropFirst().first, let tool = cfg.tool(id: id) else {
        fail("usage: ai-barrier launch <tool-id> [args...]   (tools: \(cfg.tools.map { $0.id }.joined(separator: ", ")))")
    }
    let extra = Array(o.positional.dropFirst(2)) + o.passthrough
    let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
    let plan: BarrierLaunchPlan
    do { plan = try BarrierLaunchPlanner.plan(toolID: id, config: cfg, extraArguments: extra) }
    catch {
        let message = "\(error)"
        sink.emit(Event(kind: "launch-refused", tool: tool.id, detail: message),
                  banner: "\(tool.name) could not open inside AI Barrier — \(message)")
        fail(message)
    }
    if let eventKind = BarrierLaunchPlanner.eventKind(for: tool.mode) {
        sink.emit(Event(kind: eventKind, tool: tool.id,
                        detail: ([plan.executable] + plan.arguments).joined(separator: " ")),
                  banner: tool.mode == .alert ? "\(tool.name) started; it can read \(protectedFolderNames(cfg))" : nil)
    }
    var cargs = ([plan.executable] + plan.arguments).map { strdup($0) } + [nil]
    setenv("AI_BARRIER", tool.mode == .block ? "1" : "0", 1)
    execv(plan.executable, &cargs)
    fail("execv failed: \(String(cString: strerror(errno)))")
}

func cmdWatch(_ o: Options) {
    // Under launchd (KeepAlive SuccessfulExit=false) a "nothing to do" condition must exit 0 so the
    // job parks until the next login or volume mount instead of respawning every 10 s.
    let launchd = o.flags.contains("launchd")
    func park(_ why: String) -> Never {
        guard launchd else { fail(why) }
        FileHandle.standardError.write("ai-barrier watch: \(why); parked until next login or volume mount (`ai-barrier autostart start` to retry now)\n".data(using: .utf8)!)
        exit(0)
    }
    var cfg: Config
    do { cfg = try Config.load(path: o.configPath) } catch { park("\(error)") }
    let system = o.flags.contains("system")
    if system && !Paths.isRoot { fail("watch --system must run as root (it is what the LaunchDaemon from `install --system` runs)") }
    if let a = o.values["action"] {
        guard let act = BlockAction(rawValue: a) else { fail("--action must be lock or kill") }
        cfg.watcher.blockAction = act
    }
    if let why = Watcher.parkReason(config: cfg) { park(why) }
    var ignore: Set<pid_t> = []
    for s in (o.values["ignore-pid"] ?? "").split(separator: ",") { if let p = Int32(s) { ignore.insert(p) } }
    let sink = EventSink(notify: cfg.watcher.notify && !o.flags.contains("no-notify"))
    let killTargets = cfg.tools.filter { $0.mode == .block && Watcher.effectiveAction(for: $0, config: cfg) == .kill }.map { $0.id }
    if !killTargets.isEmpty {
        FileHandle.standardError.write("""
        WARNING: the watcher will SIGTERM every process of these tools whenever they run outside the barrier: \(killTargets.joined(separator: ", "))
                 That includes agent sessions you or other automation started on purpose. Prefer the default lock action,
                 set `blockAction` per tool, or trim `tools` in the config to exactly the tools you mean.

        """.data(using: .utf8)!)
    }
    // Chrome runs the native messaging host as the login user with no `AI_BARRIER_HOME`, so it
    // only ever reads `~/.ai-barrier/browser-manifest.json`. The root daemon's own state dir
    // (/var/db/ai-barrier) is invisible to it: writing there would leave the extension blocking
    // nothing while `browser status` and `doctor` looked healthy.
    var browserManifest = BrowserNativeHost.resolvedStateDir() + "/browser-manifest.json"
    var browserManifestOwner: (uid: uid_t, gid: gid_t)?
    if system {
        if let captain = o.values["user"].flatMap(Account.lookup(name:)), captain.uid != 0 {
            browserManifest = Paths.browserManifestPath(home: captain.home)
            browserManifestOwner = (captain.uid, captain.gid)
        } else {
            sink.emit(Event(kind: "error", detail: "watch --system has no valid --user, so it cannot write the login user's browser hash manifest; Chrome's native messaging host would read an empty one. Re-run `sudo ai-barrier install --system` to rewrite the daemon plist."))
        }
    }
    let w = Watcher(config: cfg, sink: sink, ignoredPids: ignore,
                    browserManifestPath: browserManifest, browserManifestOwner: browserManifestOwner)
    w.oneShot = o.flags.contains("once")
    if system {
        // Not a resolvable-home problem: see docs/FINDINGS.md §18.4. Nothing this daemon could do
        // to the captain's registrations would take effect, so it says so instead of pretending.
        sink.emit(Event(kind: "takeover-repair-unavailable", detail: Installers.systemModeReconcileLimitation))
        let captainState = Paths.stateDir(home: captainAccount(o).home)
        w.isBarrierLauncher = { Installers.isBarrierLauncherExecutable($0.path, stateDir: captainState) }
    } else {
        let launcherDir = Installers.launchersDir(home: Paths.home)
        w.takeoverReconciler = { Installers.reconcileTakeovers(config: cfg, dir: launcherDir) }
    }
    if let browserManifestOwner {
        w.applySpotlightExclusion = { SpotlightProtection.ensureApplied(config: $0, owner: browserManifestOwner) }
    }
    if let au = cfg.agentUser {
        if let a = AgentUser.lookup(au.name) { w.agentUid = Int(a.uid) }
        else { sink.emit(Event(kind: "error", detail: "agent user \(au.name) does not exist; tools that should run as it will be seen as offenders")) }
    }
    var stream: FSUsageStream?
    if system {
        w.allUsers = true
        let s = FSUsageStream()
        do { try s.start(); w.accessSource = s; stream = s }
        catch { sink.emit(Event(kind: "attribution-lost", detail: "fs_usage could not start: \(error); reads will not be attributed")) }
    }
    installSignalHandlers()
    w.run(stopFlag: { stopRequested })
    stream?.stop()
}

func cmdInstall(_ o: Options) {
    guard o.flags.contains("system") else { fail("usage: sudo ai-barrier install --system [--config <path>] [--user <login>]") }
    guard Paths.isRoot else { fail("install --system needs root: sudo ai-barrier install --system") }
    let layout = systemLayout
    let account = captainAccount(o)
    guard account.uid != 0 else { fail("refusing to install for root itself; run via sudo from the login user or pass --user <login>") }
    // The config is the captain's, so `~` in it means their home, and the copy the daemon reads
    // must be absolute: root's `~` is /var/root.
    var cfg: Config
    do { cfg = try Config.load(path: userConfigPath(o, account)).resolvingHome(account.home) } catch { fail("\(error)") }
    do { try cfg.validate() } catch { fail("\(error)") }
    guard !cfg.folders.contains(where: { $0.folder == account.home }) else { fail("refusing to protect the whole home directory") }
    let source = Installers.selfPath()
    if Installers.isEphemeralBinary(source) { warnIfEphemeralBinary() }
    var report: SystemInstall.Report
    do {
        // Installing the barrier again is the opposite of retiring it: a record left by an earlier
        // `uninstall --system` would otherwise keep the host answering "retired" forever, with the
        // daemon dutifully writing a manifest nothing reads.
        BrowserRetirement.clear(path: BrowserNativeHost.installedRetirementPath(
            home: account.home, fallbackStateDir: Paths.hostStateDir(home: account.home)))
        let markers = SpotlightProtection.ensureApplied(config: cfg, owner: (account.uid, account.gid))
        report = try SystemInstall.installFiles(config: cfg, layout: layout, sourceBinary: source, captain: account.name)
        for path in markers.applied { report.note("spotlight created \(path)") }
        for failure in markers.failures {
            report.note("spotlight could not exclude \(failure.folder) from indexing: \(failure.message)")
        }
        SystemInstall.retireUserAgent(account: account, report: &report)
        let np = try SystemInstall.installNotifyAgent(layout: layout, account: account)
        report.note("notify   \(np) (\(account.name), LaunchAgent \(layout.notifyLabel))")
        let vp = try SystemInstall.installVaultAgent(layout: layout, account: account)
        report.note("vault    \(vp) (\(account.name), LaunchAgent \(layout.vaultAgentLabel); fires time-locks and reseals idle items while the app is closed)")
        try SystemInstall.activate(layout: layout, account: account, report: &report)
    } catch { fail("\(error)") }
    print("AI Barrier system install for \(account.name) (uid \(account.uid)), protecting \(cfg.folders.map(\.folder).joined(separator: ", "))")
    report.lines.forEach { print("  " + $0) }
    print("""

    The daemon runs as root: `launchctl bootout`, `kill`, editing \(layout.configPath) and chmod-ing a locked
    folder all fail for \(account.name). Reads inside protected folders are attributed per tool in \(layout.eventLogPath).
    Re-run `sudo ai-barrier install --system` after changing your config; `sudo ai-barrier uninstall --system` reverts.
    Shims/launchers should point at the root-owned binary: `\(layout.binaryPath) shim install` (as \(account.name)).
    """)
}

func cmdUninstall(_ o: Options) {
    guard o.flags.contains("system") else { fail("usage: sudo ai-barrier uninstall --system [--user <login>]") }
    guard Paths.isRoot else { fail("uninstall --system needs root: sudo ai-barrier uninstall --system") }
    let layout = systemLayout
    guard layout.isInstalled || Paths.exists(layout.binaryPath) else { print("no system install at \(layout.daemonPlistPath)"); return }
    let account = Account.invoking().flatMap { $0.uid == 0 ? nil : $0 } ?? o.values["user"].flatMap(Account.lookup(name:))
    // Announce the retirement while the binary the native host wrapper execs and the host
    // declaration are both still intact: after `SystemInstall.uninstall` the wrapper may point at
    // a deleted binary, and an announcement nothing can serve strands the extension fail-closed.
    if let account {
        let retirement = BrowserNativeHost.installedRetirementPath(
            home: account.home, fallbackStateDir: Paths.hostStateDir(home: account.home))
        if Paths.exists(BrowserNativeHost.manifestPath(home: account.home)), BrowserRetirement.load(path: retirement) == nil {
            let hostBinary = BrowserNativeHost.installedBinary(home: account.home)
            if let hostBinary, !Paths.exists(hostBinary) {
                print("  browser  the Chrome native host points at \(hostBinary), which is missing, so nothing can tell the extension")
                print("           AI Barrier is gone; as \(account.name), reset it from the extension's options page.")
            } else if (try? BrowserRetirement(retiredAt: Date()).save(path: retirement)) != nil {
                chown(retirement, account.uid, account.gid)
                print("  browser  announced retirement to the AI Barrier Chrome extension; as \(account.name), open a configured AI page")
                print("           once in every Chrome profile running it, then run `ai-barrier browser uninstall`")
            }
        }
    }
    do {
        let r = try SystemInstall.uninstall(layout: layout, account: account)
        r.lines.forEach { print("  " + $0) }
        if account == nil { print("  (no login user known; pass --user <login> to also remove the notify agent)") }
        if !r.problems.isEmpty { fail("\(r.problems.count) folder\(r.problems.count == 1 ? "" : "s") could not be restored; see above") }
    } catch { fail("\(error)") }
}

func cmdDoctor(_ o: Options) {
    let account = captainAccount(o)
    let cfg = try? Config.load(path: userConfigPath(o, account))
    let checks = Doctor.run(config: cfg, layout: systemLayout, account: account)
    print("AI Barrier doctor (\(account.name))")
    checks.forEach { print($0.line) }
    let fails = checks.filter { $0.verdict == .fail }.count
    let warns = checks.filter { $0.verdict == .warn }.count
    print(fails == 0 ? "\nOK: \(warns) warning\(warns == 1 ? "" : "s")." : "\n\(fails) check\(fails == 1 ? "" : "s") FAILED, \(warns) warning\(warns == 1 ? "" : "s").")
    exit(fails == 0 ? 0 : 1)
}

func cmdNotifyAgent(_ o: Options) {
    let log = o.values["log"].map { Paths.expand($0) } ?? systemLayout.eventLogPath
    let agent = NotifyAgent(logPath: log)
    if o.flags.contains("once") { agent.seekToEnd(); return }
    installSignalHandlers()
    agent.run(stopFlag: { stopRequested })
}

func cmdLock(_ o: Options) {
    let cfg = loadConfig(o)
    let item = selectedFolder(cfg, o)
    if item.isVault { fail("\(item.folder) is a vault; it is never chmod-locked. `ai-barrier vault close --folder \(item.folder)` ejects it.") }
    do { let st = try FolderLock.lock(item.folder); print("locked \(item.folder) (was mode \(String(format: "%03o", st.originalMode)))") } catch { fail("\(error)") }
}

func cmdUnlock(_ o: Options) {
    let cfg = loadConfig(o)
    let item = selectedFolder(cfg, o)
    if item.isVault { fail("\(item.folder) is a vault; it is never chmod-locked. `ai-barrier vault open --folder \(item.folder)` mounts it.") }
    let layout = systemLayout
    if !Paths.isRoot, FolderLock.state(for: item.folder) == nil, Paths.exists(layout.lockStatePath) {
        fail("\(item.folder) is locked by the root daemon (state in \(layout.lockStatePath)); it unlocks when the tool exits, or: sudo \(layout.binaryPath) unlock --folder \(item.folder) --config \(layout.configPath)")
    }
    if Paths.isRoot, FolderLock.state(for: item.folder) == nil, Paths.exists(layout.lockStatePath) { setenv("AI_BARRIER_HOME", layout.stateDir, 1) }
    do {
        if try FolderLock.unlock(item.folder) { print("unlocked \(item.folder)") } else { print("not locked") }
    } catch { fail("\(error)") }
}

func cmdShim(_ o: Options) {
    let cfg = loadConfig(o)
    switch o.positional.dropFirst().first ?? "" {
    case "install":
        warnIfEphemeralBinary()
        do {
            let made = try Installers.installShims(config: cfg)
            made.forEach { print("wrote \($0)") }
            let skipped = Installers.shimTargets(config: cfg).skipped
            if !skipped.isEmpty { print("skipped (not installed on this Mac): " + skipped.joined(separator: ", ")) }
            print("\nAdd the shim dir FIRST on PATH (e.g. in ~/.zshrc):\n  export PATH=\"\(Paths.shimDir):$PATH\"")
            if !Installers.shimsOnPath { print("(it is not on PATH in this shell yet)") }
        } catch { fail("\(error)") }
    case "remove":
        do { let r = try Installers.removeShims(); print(r.isEmpty ? "nothing to remove" : "removed " + r.joined(separator: ", ")) } catch { fail("\(error)") }
    case "path":
        print(Paths.shimDir)
    default:
        fail("usage: ai-barrier shim install|remove|path")
    }
}

func cmdLauncher(_ o: Options) {
    let cfg = loadConfig(o)
    let sub = o.positional.dropFirst().first ?? ""
    let ids = Array(o.positional.dropFirst(2))
    let tools = ids.isEmpty
        ? cfg.tools.filter { $0.appPath != nil && ($0.isInstalled || Installers.isTakeover(tool: $0)) }
        : ids.map { id in cfg.tool(id: id) ?? { fail("unknown tool \(id)") }() }
    // Every subcommand runs over every selected tool: one tool that refuses (an unrelated app
    // sitting at the wrapper path) or fails must never leave the tools after it untouched and
    // unreported, least of all in `restore`, which is the documented undo.
    var failures: [String] = []
    func record(_ tool: ToolSpec, _ error: Error) {
        failures.append(tool.id)
        FileHandle.standardError.write("ai-barrier: \(sub) \(tool.id) failed: \(error)\n".data(using: .utf8)!)
    }
    func finish() {
        guard !failures.isEmpty else { return }
        fail("\(sub) failed for \(failures.count) tool\(failures.count == 1 ? "" : "s"): \(failures.joined(separator: ", "))")
    }
    switch sub {
    case "install":
        warnIfEphemeralBinary()
        var made: [String] = []
        // Only a non-default config path / state dir needs baking in; the defaults resolve at run time.
        let env = ProcessInfo.processInfo.environment
        let stockConfig = Paths.home + "/.config/ai-barrier/config.json"
        let configPath = (o.configPath ?? env["AI_BARRIER_CONFIG"].map { Paths.expand($0) }).flatMap { $0 == stockConfig ? nil : $0 }
        let home = env["AI_BARRIER_HOME"]
        for t in tools where t.appPath != nil {
            do {
                let b = o.flags.contains("takeover")
                    ? try Installers.installTakeover(tool: t, configPath: configPath, homeOverride: home)
                    : try Installers.installLauncher(tool: t, configPath: configPath, homeOverride: home)
                made.append(b)
                print("wrote \(b)")
                if o.flags.contains("takeover") { print("takeover \(t.name): original unregistered; wrapper registered") }
            } catch { record(t, error) }
        }
        if made.isEmpty {
            if failures.isEmpty { print("nothing to wrap: no configured tool with an appPath is installed") }
            finish()
            return
        }
        if o.flags.contains("takeover") {
            print("""

            Spotlight, `open -a <name>`, and Open With now resolve these names through AI Barrier.
            Undo with `ai-barrier launcher restore [tool-id...]`.
            """)
        } else { print("""

        Pin them: open ~/Applications in Finder and drag each "(AI Barrier)" app onto the Dock, then remove the
        original app's Dock icon so the barrier'd one is the habit. Opening one starts the app inside the barrier;
        if the plain app is already running it refuses (banner) instead of silently handing off to it.
        """) }
        finish()
    case "remove":
        for t in tools {
            do {
                if try Installers.removeLauncher(tool: t) {
                    print("removed \(Installers.launcherPath(for: t))")
                } else if Installers.isTakeover(tool: t) || Installers.takeoverRecord(toolId: t.id) != nil {
                    print("no \"(AI Barrier)\" launcher for \(t.id); it was installed with --takeover — "
                        + "undo that with `ai-barrier launcher restore \(t.id)`, which also re-registers the original app")
                } else {
                    print("no launcher for \(t.id)")
                }
            } catch { record(t, error) }
        }
        finish()
    case "restore":
        let restored = Installers.restoreTakeovers(tools: tools)
        for (t, outcome) in restored.outcomes {
            switch outcome {
            case .restored:
                print("restored \(t.name): wrapper removed; original registered at \(t.appPath ?? "?")")
            case .recovered:
                print("takeover wrapper for \(t.id) was already gone; re-registered the original at \(t.appPath ?? "?") so the name resolves again")
            case .none:
                print("no takeover for \(t.id); registration untouched")
            }
        }
        for f in restored.failures {
            failures.append(f.toolId)
            FileHandle.standardError.write("ai-barrier: restore \(f.toolId) failed: \(f.message)\n".data(using: .utf8)!)
        }
        finish()
    default:
        fail("usage: ai-barrier launcher install [--takeover] [tool-id...] | remove [tool-id...] | restore [tool-id...]")
    }
}

func cmdAutostart(_ o: Options) {
    let cfg = loadConfig(o)
    let configPath = o.configPath ?? Config.defaultPath
    let path = Installers.launchAgentPath()
    switch o.positional.dropFirst().first ?? "" {
    case "install":
        let missing = cfg.folders.filter { !Paths.isDirectory($0.folder) }
        guard missing.isEmpty else { fail("protected folder missing: \(missing.map(\.folder).joined(separator: ", ")); add or reconnect it first") }
        warnIfEphemeralBinary()
        do {
            let markers = SpotlightProtection.ensureApplied(config: cfg)
            for path in markers.applied { print("created \(path)") }
            for failure in markers.failures {
                FileHandle.standardError.write(Data("WARNING: could not exclude \(failure.folder) from Spotlight indexing: \(failure.message)\n".utf8))
            }
            let written = try Installers.installWatchAgent(configPath: configPath)
            print("wrote \(written)")
            print("logs at \(Installers.watchLogPath())")
            let killTargets = cfg.tools.filter { $0.mode == .block && Watcher.effectiveAction(for: $0, config: cfg) == .kill }.map { $0.id }
            if !killTargets.isEmpty { print("note: at every login the watcher will KILL these tools when they run outside the barrier: \(killTargets.joined(separator: ", "))") }
            if Installers.isWatchAgentLoaded() {
                print("A previous version is loaded; restarting it with the new file.")
                _ = try? Installers.bootoutWatchAgent()
                try Installers.startWatchAgent()
                print(autostartSummary())
            } else {
                print("""

                Not started yet — installing only writes the file. `ai-barrier autostart start` loads it now and at
                every future login (`stop` unloads it until the next login; `remove` deletes it).
                """)
            }
        } catch { fail("\(error)") }
    case "start":
        do {
            try Installers.startWatchAgent()
            usleep(700_000)   // give it a moment so a parked job (config/folder missing) shows up as such
            let st = Installers.watchAgentStatus()
            print(autostartSummary())
            if st.loaded && st.pid == nil { Installers.watchLogTail().forEach { print("  log: \($0)") } }
        } catch { fail("\(error)") }
    case "stop":
        guard Installers.isWatchAgentLoaded() else { print("not loaded"); return }
        do { print((try Installers.bootoutWatchAgent()) ? "stopped (unloaded until next login; `autostart remove` to delete)" : "launchctl bootout failed") } catch { fail("\(error)") }
    case "remove":
        do {
            let wasLoaded = Installers.isWatchAgentLoaded()
            if try Installers.removeWatchAgent() { print("removed \(path)\(wasLoaded ? " (was loaded; stopped it)" : "")") }
            else { print("no autostart agent installed") }
        } catch { fail("\(error)") }
    case "status":
        guard Paths.exists(path) else { print("not installed. Run `ai-barrier autostart install`."); return }
        print("installed  \(path)")
        print("state      \(autostartSummary())")
        print("log        \(Installers.watchLogPath())")
        Installers.watchLogTail(3).forEach { print("             \($0)") }
    default:
        fail("usage: ai-barrier autostart install|start|stop|remove|status")
    }
}

func cmdTcc(_ o: Options) {
    let cfg = loadConfig(o)
    guard o.positional.dropFirst().first == "reset" else { fail("usage: ai-barrier tcc reset [tool-id]") }
    let home = Paths.realpath(Paths.home)
    let services: [(String, String)] = [("/Documents", "SystemPolicyDocumentsFolder"), ("/Desktop", "SystemPolicyDesktopFolder"), ("/Downloads", "SystemPolicyDownloadsFolder")]
    let matchedServices = Set(cfg.folders.flatMap { item in
        services.filter { Paths.isInside(Paths.realpath(item.folder), folder: home + $0.0) }.map(\.1)
    })
    guard !matchedServices.isEmpty else {
        fail("no protected folder is under ~/Documents, ~/Desktop or ~/Downloads, so macOS TCC does not gate them. Move one there to use this lever.")
    }
    let ids = o.positional.dropFirst(2)
    let tools = ids.isEmpty ? cfg.tools : ids.map { id in cfg.tool(id: id) ?? { fail("unknown tool \(id)") }() }
    for t in tools where t.mode != .off {
        for b in t.bundleIds {
            for service in matchedServices.sorted() {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
                p.arguments = ["reset", service, b]
                let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
                try? p.run(); p.waitUntilExit()
                let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                print("  \(t.id) \(b) \(service): \(out)")
            }
        }
    }
    let names = matchedServices.sorted().map { $0.replacingOccurrences(of: "SystemPolicy", with: "").replacingOccurrences(of: "Folder", with: "") }.joined(separator: ", ")
    print("Those apps will now re-prompt for \(names) access; answer Don't Allow.")
}


// MARK: - agent user (M3)

/// `run` in user mode: the tool starts as the agent user via sudo instead of under Seatbelt.
/// The protected folder is 700 and the captain's, so the denial needs no sandbox (and the tool's
/// own inner sandbox, which the kernel refuses to nest, works again; docs/FINDINGS.md §10).
func runAsAgent(cfg: Config, au: AgentUserConfig, tool: ToolSpec?, real: String, args: [String], sink: EventSink) -> Never {
    guard let agent = AgentUser.lookup(au.name) else {
        fail("agent user \(au.name) does not exist. `sudo ai-barrier user create` makes it; removing `agentUser` from the config goes back to the sandbox")
    }
    let permit = AgentUser.sudoPermits(agent: au.name, command: real)
    guard permit.ok else {
        fail("sudo will not run \(real) as \(au.name) without a password\(permit.detail.isEmpty ? "" : " (\(permit.detail))"). `sudo ai-barrier user sudoers` rewrites the rule from the installed tools")
    }
    let cwd = FileManager.default.currentDirectoryPath
    let groups = ACL.groups(of: agent)
    if !(Grants.load()?.covers(cwd) ?? false) {
        let can = ACL.canRead(cwd, account: agent, groups: groups) && ACL.blockedAncestors(of: cwd, account: agent).isEmpty
        FileHandle.standardError.write("ai-barrier: \(cwd) is not a granted directory; \(au.name) \(can ? "can read it (mode bits) but not write" : "cannot even enter it"). `ai-barrier grant \"\(cwd)\"` fixes that.\n".data(using: .utf8)!)
    }
    // The shims must not be on the agent's PATH: a nested `claude` would re-enter `run`, and sudo
    // from the agent user has no rule (and would prompt for a password nobody knows).
    let shim = Paths.realpath(Paths.shimDir)
    let path = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { Paths.realpath($0) != shim }
    setenv("PATH", path.joined(separator: ":"), 1)
    setenv("AI_BARRIER", "1", 1)
    setenv("AI_BARRIER_USER", au.name, 1)
    sink.emit(Event(kind: "run-as-user", tool: tool?.id, detail: "\(real) as \(au.name) (uid \(agent.uid)) from \(cwd); protected folders are denied by construction: \(cfg.folders.map(\.folder).joined(separator: ", "))"))
    let argv = AgentUser.sudoArgv(agent: au.name, real: real, args: args, preserveEnv: au.preserveEnv)
    var cargs = argv.map { strdup($0) } + [nil]
    execv(argv[0], &cargs)
    fail("execv \(argv[0]) failed: \(String(cString: strerror(errno)))")
}

/// The captain's config as written (tildes kept) and as resolved against *their* home, plus its path.
func captainConfig(_ o: Options, _ account: Account) -> (raw: Config, resolved: Config, path: String) {
    let path = userConfigPath(o, account)
    do {
        let raw = try Config.load(path: path)
        return (raw, raw.resolvingHome(account.home), path)
    } catch { fail("\(error)") }
}

func saveCaptainConfig(_ cfg: Config, path: String, account: Account) {
    do { try cfg.save(path: path) } catch { fail("saving \(path): \(error)") }
    if Paths.isRoot { chown(path, account.uid, account.gid); chown((path as NSString).deletingLastPathComponent, account.uid, account.gid) }
}

func agentName(_ o: Options, _ cfg: Config) -> String {
    let name = o.values["name"] ?? cfg.agentUser?.name ?? AgentUserConfig.defaultName
    do { try AgentUserConfig(name: name).validate() } catch { fail("\(error)") }
    return name
}

func shimDirsToSkip(_ account: Account) -> [String] { [Paths.shimDir, Paths.stateDir(home: account.home) + "/bin"] }

func cmdUser(_ o: Options) {
    let sub = o.positional.dropFirst().first ?? ""
    let account = captainAccount(o)
    guard account.uid != 0 else { fail("run this via sudo from your login user (or pass --user <login>)") }
    let (raw, cfg, cfgPath) = captainConfig(o, account)
    let grantsPath = Grants.path(stateDir: Paths.stateDir(home: account.home))
    switch sub {
    case "create":
        guard Paths.isRoot else { fail("user create needs root: sudo ai-barrier user create") }
        let name = agentName(o, raw)
        if let existing = AgentUser.lookup(name) {
            fail("user \(name) already exists (uid \(existing.uid)). `sudo ai-barrier user sudoers` / `user sync` refresh its pieces; `sudo ai-barrier user remove` deletes it")
        }
        let cmds = Sudoers.commands(config: cfg, skippingShimDirs: shimDirsToSkip(account), extraDirs: Sudoers.wellKnownBinDirs(home: account.home))
        let plan = Mirror.plan(config: cfg, home: account.home)
        let toSeal = cfg.folders.filter { !$0.isVault && Paths.isDirectory($0.folder) && !Seal.isSealed($0.folder) }
        let sealSummary = toSeal.isEmpty ? "leave every protected folder as is (vault or already sealed against other users)" : "chmod \(toSeal.map(\.folder).joined(separator: ", ")) to 700 so \(name) is denied by construction"
        print("""
        This will change your Mac (undo: `sudo ai-barrier user remove`):
          1. create a hidden standard macOS user "\(name)" with home /Users/\(name), a random password nobody keeps, shell /bin/zsh
          2. write /etc/sudoers.d/ai-barrier-\(name): \(account.name) may run \(cmds.isEmpty ? "(no installed agent CLI found yet)" : cmds.joined(separator: ", ")) as \(name) without a password
          3. \(sealSummary)
          4. copy \(plan.isEmpty ? "nothing (no tool config found)" : plan.joined(separator: ", ")) from \(account.home) into /Users/\(name), owned by \(name)\(Mirror.gitIdentity(home: account.home) != nil ? ", and seed its .gitconfig with your git identity" : "")
          5. record "agentUser": {"name": "\(name)"} in \(cfgPath); from then on the shims start CLI tools as \(name)
        """)
        confirm("Continue?", o)
        var report = SystemInstall.Report()
        do {
            let agent = try AgentUser.create(name: name, report: &report)
            let synced = try Mirror.sync(config: cfg, captain: account, agent: agent)
            report.note("mirror   " + (synced.isEmpty ? "nothing to copy" : synced.joined(separator: ", ") + " → \(agent.home)"))
            if cmds.isEmpty {
                report.note("sudoers  NOT written: no installed agent CLI found on PATH; install one, then `sudo ai-barrier user sudoers`")
            } else {
                let p = try Sudoers.install(captain: account.name, agent: name, commands: cmds)
                report.note("sudoers  \(p) (root:wheel 440): \(account.name) → \(name) for \(cmds.count) binar\(cmds.count == 1 ? "y" : "ies")")
            }
            for item in toSeal {
                if let was = try Seal.seal(item.folder) { report.note("sealed   \(item.folder): mode \(String(format: "%03o", was)) → \(String(format: "%03o", Paths.mode(of: item.folder) ?? 0))") }
            }
            var out = raw
            out.agentUser = AgentUserConfig(name: name, preserveEnv: raw.agentUser?.preserveEnv ?? AgentUserConfig.defaultPreserveEnv)
            saveCaptainConfig(out, path: cfgPath, account: account)
            report.note("config   \(cfgPath): agentUser = \(name)")
        } catch { report.lines.forEach { print("  " + $0) }; fail("\(error)") }
        print("AI Barrier agent user for \(account.name)")
        report.lines.forEach { print("  " + $0) }
        print("""

        Next: `ai-barrier grant <project-dir>` for each directory \(name) may work in, `ai-barrier shim install` if the
        shims are not installed yet, then `claude` (etc.) from a granted directory runs as \(name). Authentication, git and
        SSH as \(name): see README "The AI user". `ai-barrier user status` lists what exists; `sudo ai-barrier user remove` undoes it.
        """)
    case "remove":
        guard Paths.isRoot else { fail("user remove needs root: sudo ai-barrier user remove") }
        let name = agentName(o, raw)
        let keepHome = o.flags.contains("keep-home")
        let grants = Grants.load(path: grantsPath)
        let dirs = (grants?.user == name ? grants?.dirs : nil) ?? []
        let exists = AgentUser.lookup(name)
        print("""
        This will:
          1. revoke the ACL entries of \(dirs.count) granted director\(dirs.count == 1 ? "y" : "ies")\(dirs.isEmpty ? "" : ": " + dirs.joined(separator: ", "))
          2. delete \(Sudoers.path(agent: name))
          3. \(exists == nil ? "(user \(name) does not exist)" : "delete user \(name) (uid \(exists!.uid))\(keepHome ? ", keeping" : " and securely erase") its home \(exists!.home)")
          4. drop agentUser from \(cfgPath) and delete \(grantsPath); the shims go back to the Seatbelt sandbox
        """)
        confirm("Continue?", o)
        var report = SystemInstall.Report()
        var failed = false
        for d in dirs where Paths.isDirectory(d) {
            do { try ACL.revoke(dir: d, agent: name, captain: account.name); report.note("revoked  \(d)") }
            catch { report.note("revoke   \(d) FAILED: \(error)"); failed = true }
        }
        do { if try Sudoers.remove(agent: name) { report.note("removed  \(Sudoers.path(agent: name))") } } catch { report.note("sudoers  FAILED: \(error)"); failed = true }
        do { try AgentUser.remove(name: name, keepHome: keepHome, force: o.flags.contains("force"), report: &report) } catch { report.note("user     FAILED: \(error)"); failed = true }
        var out = raw; out.agentUser = nil
        saveCaptainConfig(out, path: cfgPath, account: account)
        report.note("config   \(cfgPath): agentUser removed")
        if Paths.exists(grantsPath) { try? FileManager.default.removeItem(atPath: grantsPath); report.note("removed  \(grantsPath)") }
        report.lines.forEach { print("  " + $0) }
        if failed { fail("some steps failed; see above") }
        print("Nothing of the agent user is left on this Mac" + (keepHome ? " except its home directory." : "."))
    case "sudoers":
        guard Paths.isRoot else { fail("user sudoers needs root: sudo ai-barrier user sudoers") }
        let name = agentName(o, raw)
        guard AgentUser.lookup(name) != nil else { fail("user \(name) does not exist; `sudo ai-barrier user create`") }
        let cmds = Sudoers.commands(config: cfg, skippingShimDirs: shimDirsToSkip(account), extraDirs: Sudoers.wellKnownBinDirs(home: account.home))
        do {
            let p = try Sudoers.install(captain: account.name, agent: name, commands: cmds)
            print("wrote \(p):"); cmds.forEach { print("  \($0)") }
        } catch { fail("\(error)") }
    case "sync":
        guard Paths.isRoot else { fail("user sync needs root: sudo ai-barrier user sync") }
        let name = agentName(o, raw)
        guard let agent = AgentUser.lookup(name) else { fail("user \(name) does not exist; `sudo ai-barrier user create`") }
        do {
            let done = try Mirror.sync(config: cfg, captain: account, agent: agent)
            print(done.isEmpty ? "nothing to mirror" : "mirrored into \(agent.home): " + done.joined(separator: ", "))
        } catch { fail("\(error)") }
    case "status":
        let name = agentName(o, raw)
        var c = cfg; if c.agentUser == nil { c.agentUser = AgentUserConfig(name: name) }
        let grants = Grants.load(path: grantsPath)
        print("AI Barrier agent user \(name)\(cfg.agentUser == nil ? " (not in the config)" : "")")
        let checks = Doctor.agentUserChecks(config: c, account: account, grants: grants)
        checks.forEach { print($0.line) }
        if let agent = AgentUser.lookup(name) {
            let dirs = grants?.user == name ? (grants?.dirs ?? []) : []
            print("\n  granted:  " + (dirs.isEmpty ? "nothing yet" : dirs.joined(separator: "\n            ")))
            print("  sudoers:  \(Sudoers.path(agent: name))")
            print("  home:     \(agent.home)")
            let exposed = HomeExposure.homeOpen(home: account.home, agent: agent) ? HomeExposure.scan(home: account.home, agent: agent) : []
            if !exposed.isEmpty {
                print("  can see in \(account.home): " + exposed.map { $0.name + ($0.readable ? "" : " (traverse only)") }.joined(separator: ", "))
                print("            (group-readable entries are visible to every local user; `chmod 700` any of them that are private)")
            }
        }
        exit(checks.contains { $0.verdict == .fail } ? 1 : 0)
    default:
        fail("usage: ai-barrier user create|remove|sudoers|sync|status [--name <login>]\n  create   (sudo) hidden standard user, sudoers rule, config mirror, seal the folder, record agentUser\n  remove   (sudo) [--keep-home] [--force] revoke grants, delete the rule and the user, drop agentUser\n  sudoers  (sudo) rewrite the rule from the installed tools\n  sync     (sudo) re-copy your tool config into the agent's home\n  status   what exists, what is granted, what the agent can see in your home")
    }
}

func absoluteDir(_ d: String) -> String {
    let e = Paths.expand(d)
    return ((e.hasPrefix("/") ? e : FileManager.default.currentDirectoryPath + "/" + d) as NSString).standardizingPath
}

func cmdGrant(_ o: Options) {
    guard !Paths.isRoot else { fail("run grant as yourself, not with sudo: the ACLs go on directories you own") }
    let cfg = loadConfig(o)
    guard let au = cfg.agentUser else { fail("no agent user in the config; `sudo ai-barrier user create` first") }
    guard let agent = AgentUser.lookup(au.name) else { fail("agent user \(au.name) does not exist; `sudo ai-barrier user create`") }
    let dirs = Array(o.positional.dropFirst())
    guard !dirs.isEmpty else { fail("usage: ai-barrier grant <project-dir> [more dirs…]") }
    let me = Account.lookup(uid: getuid()) ?? { fail("cannot resolve my own account") }()
    var grants = Grants.load() ?? Grants(user: au.name)
    if grants.user != au.name { grants = Grants(user: au.name) }
    for d in dirs {
        let abs = absoluteDir(d)
        do { try GrantPolicy.check(dir: abs, config: cfg, home: Paths.home) } catch { fail("\(error)") }
        if let owner = Paths.owner(of: abs), owner.uid != Int(getuid()) { fail("\(abs) is owned by uid \(owner.uid), not you; only the owner can grant it") }
        do { try ACL.grant(dir: abs, agent: au.name, captain: me.name) } catch { fail("\(error)") }
        grants.add(abs)
        print("granted  \(abs) to \(au.name) (read/write, inherited by new files; you keep write on what it creates)")
        let blocked = ACL.blockedAncestors(of: abs, account: agent)
        if !blocked.isEmpty {
            print("  ! \(au.name) cannot traverse \(blocked.joined(separator: ", ")) to reach it. Traverse-only, no listing:")
            blocked.forEach { print("      chmod +a \"\(au.name) allow search\" \"\($0)\"") }
        }
    }
    do { try grants.save() } catch { fail("saving \(Grants.path()): \(error)") }
    print("`ai-barrier revoke <dir>` undoes it; `ai-barrier user status` lists grants.")
}

func cmdRevoke(_ o: Options) {
    guard !Paths.isRoot else { fail("run revoke as yourself, not with sudo") }
    let cfg = loadConfig(o)
    var grants = Grants.load()
    let name = cfg.agentUser?.name ?? grants?.user ?? AgentUserConfig.defaultName
    let me = Account.lookup(uid: getuid()) ?? { fail("cannot resolve my own account") }()
    var dirs = o.positional.dropFirst().map(absoluteDir)
    if o.flags.contains("all") {
        dirs = grants?.dirs ?? []
        if dirs.isEmpty { print("nothing granted to \(name)"); return }
    }
    guard !dirs.isEmpty else { fail("usage: ai-barrier revoke <dir> [more dirs…] | --all") }
    var failed = false
    for d in dirs {
        if Paths.isDirectory(d) {
            do { try ACL.revoke(dir: d, agent: name, captain: me.name); print("revoked  \(d)") } catch { print("revoke   \(d) FAILED: \(error)"); failed = true; continue }
        } else { print("forgot   \(d) (no longer exists)") }
        grants?.remove(d)
    }
    if let g = grants { do { try g.save() } catch { fail("saving \(Grants.path()): \(error)") } }
    if failed { exit(1) }
}


// MARK: - vault (closed-until-human)

func vaultSummary(_ cfg: Config, _ v: VaultConfig) -> String {
    let folder = cfg.folder
    var s: String
    if Vault.isMounted(folder) {
        s = "OPEN (mounted from \(Vault.device(of: folder) ?? "?"))"
        if let sess = Vault.session(for: folder) {
            if let c = sess.closesAt { s += sess.expired() ? ", window ended (closing)" : ", closes at \(clock(c))" } else { s += ", until closed" }
        } else { s += ", no session recorded (mounted by hand?)" }
    } else {
        s = "closed"
    }
    return s + "; image \(v.image); window \(v.windowMinutes == 0 ? "until closed" : "\(v.windowMinutes) min")"
}

func clock(_ d: Date) -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f.string(from: d)
}

/// Minutes from `--for 30`, `--for 30m`, `--for 2h`; `--until-closed` is 0.
func parseWindow(_ o: Options, default def: Int) -> Int {
    if o.flags.contains("until-closed") { return 0 }
    guard let raw = o.values["for"] else { return def }
    var t = raw.lowercased(); var mult = 1
    if t.hasSuffix("h") { mult = 60; t.removeLast() } else if t.hasSuffix("m") { t.removeLast() }
    guard let n = Int(t), n >= 0 else { fail("--for expects minutes (e.g. 30, 30m, 2h) or 0 for until closed") }
    return n * mult
}

func readSecret(_ prompt: String) -> String {
    if isatty(STDIN_FILENO) != 0 {
        guard let c = getpass(prompt) else { fail("no input") }
        return String(cString: c)
    }
    guard let line = readLine(strippingNewline: true), !line.isEmpty else { fail("expected the secret on stdin") }
    return line
}

func confirm(_ question: String, _ o: Options) {
    if o.flags.contains("y") || o.flags.contains("yes") { return }
    guard isatty(STDIN_FILENO) != 0 else { fail("refusing without confirmation; pass -y/--yes when not interactive") }
    print(question + " Type yes to continue: ", terminator: ""); fflush(stdout)
    guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "yes" else { fail("aborted") }
}

/// Tools running outside the barrier that could read the folder once it is mounted.
func vaultOffenders(_ cfg: Config) -> [ToolMatcher.Hit] {
    var ignore: Set<pid_t> = [getpid()]
    for a in ProcessScanner.ancestors(of: getpid()) { ignore.insert(a) }
    return processHits(config: cfg, ignoring: ignore).filter { $0.tool.mode == .block && Sandbox.mayRead(pid: $0.process.pid, path: cfg.folder) }
}

func iCloudWarning(forImage image: String) -> String? {
    let real = Paths.realpath(image); let home = Paths.realpath(Paths.home)
    for d in ["/Documents", "/Desktop", "/Library/Mobile Documents"] where Paths.isInside(real, folder: home + d) {
        return "the image is under ~\(d); with iCloud Drive's Desktop & Documents sync it would upload every band (and Optimize Mac Storage could evict them). Prefer --image under ~/Library/Application Support (the default)."
    }
    return nil
}

struct VaultBuildPlan {
    var folder: String
    var image: String
    var sizeMB: Int
}

/// Parse and validate the requested vault shape before creating keys, images, or moving data.
func vaultBuildPlan(_ o: Options, cfg: inout Config) -> VaultBuildPlan {
    let folder = cfg.folder
    let image = o.values["image"].map { Paths.expand($0) } ?? cfg.vault?.imagePath ?? VaultConfig.defaultImagePath(forFolder: folder)
    if Paths.exists(image) { fail("an image already exists at \(image); pass --image <other path> or remove it") }
    if Paths.exists(VaultConfig.keyPath(forImage: image)) { fail("a vault key already exists at \(VaultConfig.keyPath(forImage: image)); remove it first (you would lose access to whatever image it belongs to)") }
    var sizeMB = Vault.defaultSizeMB
    if let sz = o.values["size"] {
        var t = sz.lowercased(); var mult = 1024
        if t.hasSuffix("g") || t.hasSuffix("gb") { t = String(t.prefix { $0.isNumber }) } else if t.hasSuffix("m") || t.hasSuffix("mb") { mult = 1; t = String(t.prefix { $0.isNumber }) }
        guard let n = Int(t), n > 0 else { fail("--size expects gigabytes (e.g. 64, 64g) or megabytes (512m)") }
        sizeMB = n * mult
    }
    cfg.mode = .closedUntilHuman
    cfg.vault = VaultConfig(image: image, windowMinutes: cfg.vault?.windowMinutes ?? VaultConfig.defaultWindowMinutes)
    return VaultBuildPlan(folder: folder, image: image, sizeMB: sizeMB)
}

/// Execute a previously validated plan: the image password is wrapped to the owner key (created
/// now if this is the first vault). Returns the password and the owner key if it was just made.
func vaultBuild(_ plan: VaultBuildPlan) throws -> (password: String, ownerKey: OwnerKey?) {
    let store = VaultStore()
    let owner = try store.ensureOwnerKey()
    guard let record = store.ownerKeyRecord else { throw BarrierError.message("owner key record missing after creation") }
    let password = Vault.generatePassword()
    let wrapped = try VaultKey.wrap(secret: password.data(using: .utf8)!, toOwner: record.publicKey)
    do {
        try VaultKey.save(wrapped, to: VaultConfig.keyPath(forImage: plan.image))
        print("creating \(plan.image) (\(plan.sizeMB / 1024) GB ceiling, sparse, AES-256) …")
        try Vault.create(image: plan.image, volumeName: (plan.folder as NSString).lastPathComponent,
                         sizeMB: plan.sizeMB, password: password)
        return (password, owner.key)
    } catch {
        try? FileManager.default.removeItem(atPath: VaultConfig.keyPath(forImage: plan.image))
        try? FileManager.default.removeItem(atPath: plan.image)
        throw error
    }
}

func printOwnerKeyOnce(_ key: OwnerKey) {
    print("""

    OWNER KEY — shown once, never stored on this Mac. Write it down somewhere that is not this Mac.
    It is the only thing that opens owner-only items and folder vaults, and the only way to move
    anything out of the vault. AI Barrier cannot show it again without it being typed first.

        \(key.formatted)

    """)
}

func vaultPrintCreated(_ cfg: Config, image: String, ownerKey: OwnerKey?, configPath: String) {
    print("""

    Vault ready: \(cfg.folder) is now closed-until-human (config: \(configPath)).
      image     \(image)  (\(Vault.isExcludedFromTimeMachine(image) ? "excluded from Time Machine" : "NOT excluded from Time Machine"))
      key       \(VaultConfig.keyPath(forImage: image))  (image password wrapped to the owner key)
      folder    \(cfg.folder)  (closed: mode 000 so nothing lands there by mistake; the mount goes over it)
      open      ai-barrier vault open --folder \(cfg.folders[0].name) [--for 30m | --until-closed]   (types the owner key; default window \(cfg.vault?.windowMinutes ?? 15) min)
      close     ai-barrier vault close --folder \(cfg.folders[0].name)

    Backups: Time Machine skips the image (sticky exclusion), so the vault is NOT in your backups.
    Back it up by copying the .sparsebundle elsewhere while it is closed (it is ciphertext), and keep the owner key.
    """)
    if let k = ownerKey { printOwnerKeyOnce(k) }
    if let w = iCloudWarning(forImage: image) { print("    WARNING: \(w)") }
}

// MARK: M8 item vault helpers

func readOwnerKey(_ prompt: String = "Owner key: ") -> OwnerKey {
    let typed = readSecret(prompt)
    guard let key = OwnerKey(typed) else { fail("that is not a well-formed owner key (25 characters in five groups of five; no 0, O, 1, I or L confusion — case and dashes do not matter)") }
    return key
}

/// `2027-01-01`, `2027-01-01T09:00`, or a duration `30m`, `12h`, `5d`, `3w`.
func parseDeadline(_ raw: String, from now: Date = Date()) -> Date? {
    let t = raw.trimmingCharacters(in: .whitespaces).lowercased()
    if let unit = t.last, let n = Double(t.dropLast()), n > 0 {
        let mult: Double? = ["m": 60, "h": 3600, "d": 86400, "w": 7 * 86400][String(unit)]
        if let m = mult { return now.addingTimeInterval(n * m) }
    }
    let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime]
    if let d = iso.date(from: raw) { return d }
    for fmt in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
        let f = DateFormatter(); f.dateFormat = fmt; f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = .current
        if let d = f.date(from: raw) { return d }
    }
    return nil
}

func parseIdle(_ o: Options) -> Int {
    guard let raw = o.values["idle"] else { return VaultStore.defaultIdleMinutes }
    var t = raw.lowercased(); var mult = 1
    if t.hasSuffix("h") { mult = 60; t.removeLast() } else if t.hasSuffix("m") { t.removeLast() }
    guard let n = Int(t), n >= 0 else { fail("--idle expects minutes (e.g. 15, 15m, 2h) or 0 for until sealed") }
    return n * mult
}

func itemStore(_ o: Options) -> VaultStore {
    let store = VaultStore()
    if let cfg = try? Config.load(path: o.configPath) {
        store.offenders = { VaultStore.liveOffenders(config: cfg) }
        let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
        store.sink = sink
        let controller = BarrierController(configPath: o.configPath ?? Config.defaultPath)
        store.barrier = VaultBarrierLink(watchedFolder: { try controller.releasableFolder(at: $0) },
                                         removeWatch: { try controller.removeFolder(path: $0) })
    }
    return store
}

/// A running user watcher keeps the config it started with; after a move changed the folders it
/// is restarted on the same LaunchAgent file so the new list takes effect.
func reloadWatcherAfterFolderChange() {
    guard Installers.isWatchAgentLoaded() else { return }
    do {
        _ = try Installers.bootoutWatchAgent()
        try Installers.startWatchAgent()
        print("watcher restarted with the new folder list")
    } catch { FileHandle.standardError.write(Data("WARNING: the watcher could not be restarted (\(error)); `ai-barrier autostart start`\n".utf8)) }
}

func describe(_ item: VaultItem, store: VaultStore) -> String {
    let st = store.state(of: item)
    var state: String
    switch st {
    case .sealed: state = "sealed"
    case .open(let mode, let at): state = "OPEN \(mode == .edit ? "editing" : "read-only") at \(item.session?.mountpoint ?? "?")" + (at.map { ", reseals \(clock($0)) if idle" } ?? ", until sealed")
    case .timeLocked(let at): state = "time-locked until \(VaultStore.clock(at))"
    case .refused(let why): state = "REFUSED: \(why)"
    }
    if let tl = item.policy.timeLock, let f = tl.firedAt { state += " (time-lock opened \(VaultStore.clock(f)) automatically)" }
    return "\(item.name)  [\(item.kind.rawValue)]  \(item.policy.summary)  —  \(state)\n    id \(item.id)  from \(item.originalPath)  \(item.entries) entr\(item.entries == 1 ? "y" : "ies"), \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))"
}

func cmdVaultItems(_ o: Options, sub: String) {
    let store = itemStore(o)
    switch sub {
    case "key":
        switch o.positional.dropFirst(2).first ?? "" {
        case "create":
            if store.hasOwnerKey { fail("an owner key already exists (created \(store.ownerKeyRecord!.createdAt)); it cannot be regenerated") }
            do { printOwnerKeyOnce(try store.createOwnerKey()) } catch { fail("\(error)") }
        case "show":
            guard store.hasOwnerKey else { fail("no owner key exists yet; `ai-barrier vault key create`") }
            let key = readOwnerKey()
            do { print(try store.show(key)) } catch { fail("\(error)") }
        case "verify":
            guard store.hasOwnerKey else { fail("no owner key exists yet; `ai-barrier vault key create`") }
            let key = readOwnerKey()
            if store.verify(key) { print("owner key verified") } else { fail("that is not the owner key") }
        case "repair":
            let key = readOwnerKey()
            do { try store.repairStoreSecret(key: key); print("keychain store secret restored") } catch { fail("\(error)") }
        case "status":
            if let r = store.ownerKeyRecord { print("owner key created \(r.createdAt); keychain store secret \((try? store.keychain.readStoreSecret()) != nil ? "present" : "MISSING (`vault key repair`)")") }
            else { print("no owner key yet (`ai-barrier vault key create`, or the first `move-in`/`vault create` makes one)") }
        default:
            fail("usage: ai-barrier vault key create|show|verify|repair|status")
        }
    case "list":
        let items = store.items()
        if o.flags.contains("json") {
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: (try? enc.encode(items)) ?? Data("[]".utf8), as: UTF8.self)); return
        }
        print(store.ownerKeyRecord.map { "Owner key  created \($0.createdAt)  —  always sealed · AI can never read it" } ?? "Owner key  (not created yet)")
        if items.isEmpty { print("(no items; `ai-barrier vault move-in <path> --owner-only edit`)") }
        for item in items { print(describe(item, store: store)) }
    case "move-in":
        guard let path = o.positional.dropFirst(2).first else { fail("usage: ai-barrier vault move-in <path> [--owner-only view|edit] [--time-lock <date|30d>]") }
        var policy = VaultPolicy()
        if let a = o.values["owner-only"] {
            guard let access = VaultAccess(rawValue: a) else { fail("--owner-only must be view or edit") }
            policy.ownerOnly = access
        }
        if let raw = o.values["time-lock"] {
            guard let at = parseDeadline(raw) else { fail("--time-lock expects a date (2027-01-01, 2027-01-01T09:00) or a duration (30m, 12h, 5d, 3w)") }
            policy.timeLock = VaultTimeLock(opensAt: at, setAt: Date())
        }
        if policy.isEmpty { fail("choose a policy: --owner-only view|edit and/or --time-lock <date|duration> (both stack: not even you until the date)") }
        if !store.hasOwnerKey {
            do { printOwnerKeyOnce(try store.createOwnerKey()) } catch { fail("\(error)") }
        }
        let src = Paths.expand(path)
        confirm("This copies \(src) into a new encrypted vault item (\(policy.summary)), verifies the copy, then REMOVES the original. Nothing readable is left behind.", o)
        do {
            let item = try store.moveIn(path: src, policy: policy)
            print("moved in: \(describe(item, store: store))")
            if item.wasWatched { print("\(src) left the protected folders (it no longer exists); `vault move-out` puts the watch back"); reloadWatcherAfterFolderChange() }
            if let tl = item.policy.timeLock { print("opens \(VaultStore.clock(tl.opensAt)) whether or not you are here\(item.policy.ownerOnly != nil ? "; the owner key is required again after" : "")") }
        } catch { fail("\(error)") }
    case "move-out":
        guard let ref = o.positional.dropFirst(2).first else { fail("usage: ai-barrier vault move-out <item> [--to <path>] [--no-watch]") }
        let item: VaultItem
        do { item = try store.item(ref) } catch { fail("\(error)") }
        let key = readOwnerKey()
        let dest = o.values["to"].map { Paths.expand($0) } ?? item.originalPath
        let keep = !o.flags.contains("no-watch")
        print("Outside the vault, anything running as you can read \(dest).\(keep && item.kind == .folder ? " The barrier watch stays on the folder." : "")")
        let addWatch: ((String) throws -> Void)? = Paths.exists(o.configPath ?? Config.defaultPath)
            ? { try BarrierController(configPath: o.configPath ?? Config.defaultPath).addFolder(path: $0, mode: .openUntilAI) }
            : nil
        do {
            let r = try store.moveOut(item, key: key, to: dest, keepBarrierWatch: keep, addWatch: addWatch)
            print("moved out: \(item.name) → \(r.restoredPath)\(r.watched ? " (barrier watch on)" : "")")
            if let n = r.note { print("note: \(n)") }
            if r.watched { reloadWatcherAfterFolderChange() }
        } catch { fail("\(error)") }
    case "open":
        guard let ref = o.positional.dropFirst(2).first else { fail("usage: ai-barrier vault open <item> [--edit] [--idle 15m|0]") }
        let item: VaultItem
        do { item = try store.item(ref) } catch { fail("\(error)") }
        let mode: VaultAccess = o.flags.contains("edit") ? .edit : .view
        let idle = parseIdle(o)
        if case .timeLocked(let at) = store.state(of: item) { fail("\(item.name) is time-locked until \(VaultStore.clock(at)); not even the owner key opens it early") }
        let key: OwnerKey? = item.requiresOwnerKey ? readOwnerKey() : nil
        do {
            let opened = try store.open(item, mode: mode, idleMinutes: idle, key: key)
            print("open: \(opened.session!.mountpoint) \(mode == .edit ? "for editing" : "read-only")\(opened.session!.resealsAt.map { "; reseals \(clock($0)) if idle" } ?? "; until `vault seal`")")
            print("plain files exist at that path until it reseals; the barrier guards it and records every denial")
            if idle > 0 && VaultAgent.livePid() == nil && Installers.watchAgentStatus().pid == nil {
                print("note: neither the vault agent nor a watcher is running (`ai-barrier vault agent install`); nothing reseals it when idle until one does")
            }
        } catch { fail("\(error)") }
    case "seal":
        if o.flags.contains("all") {
            let r = store.sealAll(reason: "sealed on request (everything)")
            if !r.sealed.isEmpty { print("sealed: " + r.sealed.map(\.name).joined(separator: ", ")) }
            if !r.strayMounts.isEmpty { print("detached \(r.strayMounts.count) mount\(r.strayMounts.count == 1 ? "" : "s") the registry did not account for: " + r.strayMounts.map { store.openDir + "/" + $0 }.joined(separator: ", ") + (store.registryCorrupt ? " (the registry does not decode)" : "")) }
            if r.isEmpty { print("nothing was open") }
            return
        }
        guard let ref = o.positional.dropFirst(2).first else { fail("usage: ai-barrier vault seal <item>|--all") }
        do {
            let item = try store.item(ref)
            guard item.session != nil else { print("\(item.name) is already sealed"); return }
            try store.seal(item)
            print("sealed: \(item.name)")
        } catch { fail("\(error)") }
    case "timelock":
        guard let ref = o.positional.dropFirst(2).first, let raw = o.values["until"] else { fail("usage: ai-barrier vault timelock <item> --until <date|30d> [--no-key-after]") }
        guard let at = parseDeadline(raw) else { fail("--until expects a date (2027-01-01, 2027-01-01T09:00) or a duration (30m, 12h, 5d, 3w)") }
        do {
            let item = try store.item(ref)
            let requireKey = !o.flags.contains("no-key-after")
            let key: OwnerKey? = (!requireKey && item.policy.ownerOnly != nil) ? readOwnerKey("Owner key (dropping the key requirement after the lock): ") : nil
            try store.timeLock(item, until: at, requireOwnerKeyAfter: requireKey, key: key)
            print("time-locked: \(item.name) opens \(VaultStore.clock(at)) whether or not you are here; until then not even the owner key opens it\(requireKey ? "; the owner key is required again after" : "")")
        } catch { fail("\(error)") }
    case "activity":
        let n = o.values["n"].flatMap(Int.init) ?? 50
        var itemID: String?
        if let ref = o.positional.dropFirst(2).first { do { itemID = try store.item(ref).id } catch { fail("\(error)") } }
        for a in store.activity(limit: n, item: itemID).reversed() {
            print("[\(ISO8601DateFormatter().string(from: a.at))] \(a.kind)\(a.itemName.map { " item=\($0)" } ?? "") \(a.detail)")
        }
    case "tick":
        // One pass of what the watcher/daemon does: fire due time-locks, reseal idle items.
        let out = store.tick(offenders: store.offenders())
        if out.isEmpty { print("nothing due") }
        for n in out.fired { print("time-lock opened: \(n) — nobody was asked") }
        for n in out.resealed { print("resealed: \(n)") }
        for n in out.ejected { print("ejected: \(n)") }
        for t in out.tampering { print("TAMPERING: \(t)") }
        if let next = store.nextDeadline() { print("next deadline \(VaultStore.clock(next))") }
    default:
        fail("unknown vault subcommand \(sub)")
    }
}

/// The terminal guard: a catalogued AI tool anywhere above this process gets one line and exit 1,
/// and the store's activity trail records the attempt. Only `list`, `status` and the internal
/// auto-closer are exempt (`CallerLineage.unguardedVaultVerbs`).
func refuseVaultVerbIfAICaller(_ o: Options, verb: String) {
    guard CallerLineage.isGuarded(vaultVerb: verb) else { return }
    let cfg = try? Config.load(path: o.configPath)
    let tools = CallerLineage.catalog(configTools: cfg?.tools ?? [])
    guard let hit = CallerLineage.aiTool(tools: tools) else { return }
    let store = VaultStore()
    let sink = EventSink(notify: cfg?.watcher.notify ?? true); sink.quiet = true
    store.sink = sink
    store.recordCallerRefusal(hit: hit, verb: verb)
    fail(CallerLineage.refusalMessage(hit: hit, verb: verb))
}

func cmdVault(_ o: Options) {
    let configPath = o.configPath ?? Config.defaultPath
    let sub = o.positional.dropFirst().first ?? ""
    refuseVaultVerbIfAICaller(o, verb: sub)
    if sub == "agent" { cmdVaultAgent(o); return }
    // M8 item vault: everything without --folder except the M2 folder-vault verbs.
    let itemVerbs: Set<String> = ["key", "list", "move-in", "move-out", "seal", "timelock", "activity", "tick"]
    if itemVerbs.contains(sub) || (sub == "open" && o.values["folder"] == nil && o.positional.count > 2) {
        cmdVaultItems(o, sub: sub); return
    }
    switch sub {
    case "rewrap":
        // M2 → M8: type the image's recovery key once; it is verified against the image, then
        // wrapped to the owner key in place of the Secure Enclave wrap.
        let whole = loadConfig(o)
        let folder = selectedFolder(whole, o)
        guard folder.isVault else { fail("\(folder.folder) is a plain folder (mode open-until-ai)") }
        let store = VaultStore()
        if !store.hasOwnerKey { do { printOwnerKeyOnce(try store.createOwnerKey()) } catch { fail("\(error)") } }
        let recovery = readSecret("Recovery key for \(folder.name) (printed when the vault was created): ")
        do { try store.rewrapLegacy(folder: folder, imagePassword: recovery) } catch { fail("\(error)") }
        print("rewrapped: \(folder.vault!.keyPath) now opens with the owner key")
    case "create":
        var whole = loadConfig(o)
        var cfg = scopedConfig(whole, folder: selectedFolder(whole, o))
        if cfg.isVault, let v = cfg.vault, Paths.exists(v.imagePath) { fail("\(cfg.folder) is already a vault (image \(v.image))") }
        let folder = cfg.folder
        if Paths.isDirectory(folder) {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0 != ".DS_Store" && $0 != Vault.neverIndexMarker } ?? []
            if !contents.isEmpty { fail("\(folder) is not empty (\(contents.count) entries); `ai-barrier vault migrate` moves existing content into a vault") }
            if Vault.isMounted(folder) { fail("\(folder) is a mount point already") }
        } else if Paths.exists(folder) {
            fail("\(folder) exists and is not a directory")
        }
        let existed = Paths.isDirectory(folder)
        let originalMode = Paths.mode(of: folder)
        let plan = vaultBuildPlan(o, cfg: &cfg)
        do { try whole.updateFolder(cfg.folders[0]) } catch { fail("invalid vault configuration: \(error)") }
        let built: (password: String, ownerKey: OwnerKey?)
        do { built = try vaultBuild(plan) } catch { fail("\(error)") }
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            Vault.seal(mountpoint: folder)
            try whole.save(path: configPath)
        } catch {
            if let originalMode { chmod(folder, originalMode) }
            else if !existed { try? FileManager.default.removeItem(atPath: folder) }
            try? FileManager.default.removeItem(atPath: VaultConfig.keyPath(forImage: plan.image))
            try? FileManager.default.removeItem(atPath: plan.image)
            if let k = built.ownerKey { printOwnerKeyOnce(k) }
            fail("could not commit the vault configuration: \(error); the empty folder was restored")
        }
        vaultPrintCreated(cfg, image: plan.image, ownerKey: built.ownerKey, configPath: configPath)
    case "migrate":
        var whole = loadConfig(o)
        var cfg = scopedConfig(whole, folder: selectedFolder(whole, o))
        if cfg.isVault, let v = cfg.vault, Paths.exists(v.imagePath) { fail("\(cfg.folder) is already a vault (image \(v.image))") }
        let folder = cfg.folder
        guard Paths.isDirectory(folder) else { fail("no folder at \(folder); `ai-barrier vault create` makes an empty vault") }
        if Vault.isMounted(folder) { fail("\(folder) is a mount point already") }
        if FolderLock.isLocked(folder) { fail("\(folder) is locked by the watcher; stop the offending tool (or `ai-barrier unlock`) first") }
        let keep = o.flags.contains("keep-original")
        let aside = folder + ".pre-vault-" + { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
        confirm("This copies everything in \(folder) into a new encrypted vault, verifies the copy, then \(keep ? "renames the plaintext original to \(aside)" : "DELETES the plaintext original") and turns \(folder) into the vault's mount point (closed until you open it).", o)
        let plan = vaultBuildPlan(o, cfg: &cfg)
        do {
            var candidate = whole
            try candidate.updateFolder(cfg.folders[0])
        } catch { fail("invalid vault configuration: \(error)") }
        let built: (password: String, ownerKey: OwnerKey?)
        do { built = try vaultBuild(plan) } catch { fail("\(error)") }
        let pw = built.password
        let tmp = NSTemporaryDirectory() + "ai-barrier-migrate-\(getpid())"
        do {
            try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
            try Vault.attach(image: plan.image, mountpoint: tmp, password: pw)
            print("copying \(folder) into the vault …")
            let n = try Vault.copyAndVerify(from: folder, to: tmp)
            try Vault.detach(mountpoint: tmp, force: false)
            try? FileManager.default.removeItem(atPath: tmp)
            print("copied and verified \(n) items")
            try FileManager.default.moveItem(atPath: folder, toPath: aside)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            Vault.seal(mountpoint: folder)
            try whole.updateFolder(cfg.folders[0])
            try whole.save(path: configPath)
        } catch {
            try? Vault.detach(mountpoint: tmp, force: true)
            if Paths.isDirectory(aside) {
                chmod(folder, 0o700)
                try? FileManager.default.removeItem(atPath: folder)
                do {
                    try FileManager.default.moveItem(atPath: aside, toPath: folder)
                    try? FileManager.default.removeItem(atPath: VaultConfig.keyPath(forImage: plan.image))
                    try? FileManager.default.removeItem(atPath: plan.image)
                    fail("\(error)\nThe original folder was restored; no vault configuration was committed.")
                } catch {
                    if let k = built.ownerKey { printOwnerKeyOnce(k) }
                    fail("\(error)\nAutomatic rollback also failed. Do not delete \(aside), \(plan.image), or \(VaultConfig.keyPath(forImage: plan.image)); the owner key opens the image.")
                }
            }
            try? FileManager.default.removeItem(atPath: VaultConfig.keyPath(forImage: plan.image))
            try? FileManager.default.removeItem(atPath: plan.image)
            fail("\(error)\nNothing was removed from \(folder); partial vault artifacts were cleaned up.")
        }
        if keep {
            print("original kept at \(aside) — it is still plaintext; delete it once you have opened the vault and checked")
        } else {
            do { try FileManager.default.removeItem(atPath: aside); print("original plaintext removed") }
            catch { print("WARNING: vault is configured, but the verified plaintext original remains at \(aside): \(error)") }
        }
        vaultPrintCreated(cfg, image: plan.image, ownerKey: built.ownerKey, configPath: configPath)
    case "open":
        let whole = loadConfig(o)
        let cfg = scopedConfig(whole, folder: selectedFolder(whole, o))
        guard cfg.isVault, let v = cfg.vault else { fail("\(cfg.folder) is a plain folder (mode open-until-ai); `ai-barrier vault create` or `vault migrate` first") }
        let folder = cfg.folder
        if Vault.isMounted(folder) {
            print("already open: \(vaultSummary(cfg, v))"); return
        }
        let offenders = vaultOffenders(cfg)
        if !offenders.isEmpty {
            var byTool: [String: ToolMatcher.Hit] = [:]
            for h in offenders where byTool[h.tool.id] == nil { byTool[h.tool.id] = h }
            let list = byTool.values.map { "\($0.tool.name) (pid \($0.process.pid))" }.sorted().joined(separator: ", ")
            fail("not opening: \(list) \(byTool.count == 1 ? "is" : "are") running outside the barrier and would read the vault the moment it mounts. Quit \(byTool.count == 1 ? "it" : "them") or restart through the launcher/shim, then try again.")
        }
        let name = (folder as NSString).lastPathComponent
        let minutes = parseWindow(o, default: v.windowMinutes)   // a typo here must not cost typing the key
        let password: String
        if o.flags.contains("recovery") {
            password = readSecret("Recovery key for \(name): ")
        } else {
            let wrapped: WrappedSecret
            do { wrapped = try VaultKey.load(v.keyPath) } catch { fail("\(error); `ai-barrier vault open --recovery` uses the image's recovery key instead") }
            if wrapped.isLegacy { fail("\(v.keyPath) is the M2 Touch ID wrap; `ai-barrier vault rewrap --folder \(name)` with its recovery key once") }
            let key = readOwnerKey()
            do { password = try BarrierVaultOperations.password(for: v, unlock: .ownerKey(key), store: VaultStore()) }
            catch { fail("\(error)") }
        }
        do { try Vault.attach(image: v.imagePath, mountpoint: folder, password: password) } catch { fail("\(error)") }
        if let au = cfg.agentUser {
            guard let agent = AgentUser.lookup(au.name) else {
                try? Vault.detach(mountpoint: folder, force: true)
                fail("opened, but configured AI user \(au.name) does not exist")
            }
            let sealed = chmod(folder, 0o700) == 0
            let groups = ACL.groups(of: agent)
            if !sealed || ACL.canRead(folder, account: agent, groups: groups) || ACL.canTraverse(folder, account: agent, groups: groups) {
                try? Vault.detach(mountpoint: folder, force: true)
                fail("opened, but \(au.name) can still access \(folder) through an allow ACL; revoke the enclosing grant before opening it")
            }
        }
        let closesAt = minutes > 0 ? Date().addingTimeInterval(TimeInterval(minutes * 60)) : nil
        var session = VaultSession(folder: folder, image: v.imagePath, closesAt: closesAt)
        // The session file must exist before the auto-closer starts: it exits as soon as it sees no
        // session with its id.
        do { try Vault.saveSession(session) } catch { fail("mounted, but could not record the session: \(error)") }
        if closesAt != nil {
            // A detached helper closes the window even if no watcher is running.
            let me = Installers.selfPath()
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            p.arguments = ["-c", "nohup \(q(me)) vault autoclose --config \(q(configPath)) --folder \(q(folder)) --session \(q(session.id)) >/dev/null 2>&1 & echo $!"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
            if (try? p.run()) != nil {
                let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                p.waitUntilExit()
                if let pid = Int32(out) { session.autoclosePid = pid; try? Vault.saveSession(session) }
            }
        }
        let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
        let until = closesAt.map { "until \(clock($0)) (\(minutes) min)" } ?? "until `ai-barrier vault close`"
        sink.emit(Event(kind: "vault-opened", detail: "mounted \(v.imagePath) at \(folder) \(until)\(o.flags.contains("recovery") ? " (recovery key)" : "")"),
                  banner: "\(name) is open \(until)")
        print("open: \(folder) \(until)")
        if Installers.watchAgentStatus().pid == nil && !systemLayout.isInstalled {
            print("note: no watcher LaunchAgent or daemon is running (`ai-barrier autostart start`); unless `ai-barrier watch` runs elsewhere, nothing ejects the vault if an AI tool starts outside the barrier before the window ends")
        }
    case "close":
        let whole = loadConfig(o)
        let cfg = scopedConfig(whole, folder: selectedFolder(whole, o))
        guard cfg.isVault else { fail("\(cfg.folder) is a plain folder (mode open-until-ai)") }
        let folder = cfg.folder
        guard Vault.isMounted(folder) else { Vault.clearSession(folder: folder); print("already closed"); return }
        do { try Vault.detach(mountpoint: folder, force: o.flags.contains("force")) } catch { fail("\(error); pass --force to revoke open files (readers get EIO)") }
        if let s = Vault.session(for: folder), let pid = s.autoclosePid { kill(pid, SIGTERM) }
        Vault.clearSession(folder: folder)
        let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
        sink.emit(Event(kind: "vault-closed", detail: "closed \(folder) on request"))
        print("closed: \(folder)")
    case "status":
        let whole = loadConfig(o)
        let cfg = scopedConfig(whole, folder: selectedFolder(whole, o))
        guard cfg.isVault, let v = cfg.vault else { print("\(cfg.folder): plain folder (mode \(cfg.mode.rawValue)); no vault"); return }
        print("Vault for \(cfg.folder)")
        print("  state      \(vaultSummary(cfg, v))")
        print("  image      \(v.imagePath) (\(Paths.exists(v.imagePath) ? "present" : "MISSING")\(Paths.exists(v.imagePath) ? (Vault.isExcludedFromTimeMachine(v.imagePath) ? ", Time Machine: excluded" : ", Time Machine: NOT excluded") : ""))")
        let key = (try? VaultKey.load(v.keyPath))
        print("  key        \(v.keyPath) (\(key.map { $0.isLegacy ? "M2 Touch ID wrap — `vault rewrap` needed" : "wrapped to the owner key, created \($0.createdAt)" } ?? "MISSING — only the recovery key opens it"))")
        print("  owner key  \(VaultStore().hasOwnerKey ? "created" : "NOT created (`ai-barrier vault key create`)")")
        print("  mountpoint \(Paths.isInside(Paths.realpath(cfg.folder), folder: Paths.realpath(Paths.home) + "/Documents") ? "under ~/Documents: Dock-launched apps also need TCC consent for it" : "not under ~/Documents/Desktop/Downloads: no TCC fence for GUI apps (the image is not a TCC removable volume)")")
        if let w = iCloudWarning(forImage: v.imagePath) { print("  WARNING    \(w)") }
    case "autoclose":
        // Hidden helper spawned by `open`: wait for the window to end, then eject.
        let whole = loadConfig(o)
        guard let id = o.values["session"], let recorded = Vault.sessions().first(where: { $0.id == id }) else { exit(0) }
        guard let target = try? whole.folder(matching: o.values["folder"] ?? recorded.folder) else { exit(0) }
        let cfg = scopedConfig(whole, folder: target)
        guard cfg.isVault else { exit(0) }
        let folder = cfg.folder
        installSignalHandlers()
        while !stopRequested {
            guard let s = Vault.session(for: folder), s.id == id else { exit(0) }             // closed by hand, or a newer open
            guard Vault.isMounted(folder) else { Vault.clearSession(folder: folder); exit(0) } // ejected by the watcher
            if s.expired() {
                do { try Vault.detach(mountpoint: folder, force: true) } catch { sleep(2); continue }
                Vault.clearSession(folder: folder)
                let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
                sink.emit(Event(kind: "vault-closed", detail: "closed \(folder): the open window ended"),
                          banner: "\((folder as NSString).lastPathComponent) closed — the open window ended")
                exit(0)
            }
            sleep(1)
        }
    default:
        fail(vaultUsage)
    }
}

/// `ai-barrier vault agent …`: the M8.5 LaunchAgent that fires time-locks (also after wake),
/// reseals idle items and watches the store for tampering while the app is closed. `run` is
/// what the plist executes; the rest manage the plist like `autostart` does for the watcher,
/// except that `install` also loads it: nothing about the agent needs an explicit, visible
/// first step the way a lock-mode watcher does.
func cmdVaultAgent(_ o: Options) {
    let layout = systemLayout
    let plist = layout.vaultAgentPlistPath(home: Paths.home)
    func summary() -> String {
        let st = Installers.vaultAgentStatus(layout: layout)
        guard Paths.exists(plist) else { return "not installed — `ai-barrier vault agent install`" }
        if !st.loaded { return "installed, not loaded — `ai-barrier vault agent start`" }
        guard let pid = st.pid else { return "loaded, not running (last exit \(st.lastExit.map(String.init) ?? "?")) — `ai-barrier vault agent start`" }
        let last = VaultAgent.Status.load(path: Paths.vaultAgentStatusPath()).map { "; last run \(VaultStore.clock($0.lastRunAt)) (\($0.lastReason)), next look \(VaultStore.clock($0.nextWakeAt))" } ?? ""
        return "running (pid \(pid), \(layout.vaultAgentLabel))\(last)"
    }
    switch o.positional.dropFirst(2).first ?? "" {
    case "install":
        warnIfEphemeralBinary()
        do {
            let written = try Installers.installVaultAgent(layout: layout)
            print("wrote \(written)")
            try Installers.startVaultAgent(layout: layout)
            usleep(500_000)
            print("vault agent \(summary())")
            print("log at \(layout.vaultAgentLogPath(home: Paths.home))")
        } catch { fail("\(error)") }
    case "start":
        do {
            try Installers.startVaultAgent(layout: layout)
            usleep(500_000)
            print("vault agent \(summary())")
        } catch { fail("\(error)") }
    case "stop":
        guard Installers.vaultAgentStatus(layout: layout).loaded else { print("not loaded"); return }
        print(Installers.bootoutVaultAgent(layout: layout) ? "stopped (unloaded until next login; `vault agent remove` to delete)" : "launchctl bootout failed")
    case "remove":
        do {
            let wasLoaded = Installers.vaultAgentStatus(layout: layout).loaded
            if try Installers.removeVaultAgent(layout: layout) { print("removed \(plist)\(wasLoaded ? " (was loaded; stopped it)" : "")") }
            else { print("no vault agent installed") }
        } catch { fail("\(error)") }
    case "status":
        print("vault agent \(summary())")
        if Paths.exists(plist) {
            print("plist      \(plist)")
            print("log        \(layout.vaultAgentLogPath(home: Paths.home))")
            Installers.watchLogTail(3, path: layout.vaultAgentLogPath(home: Paths.home)).forEach { print("             \($0)") }
        }
    case "run":
        // What the LaunchAgent runs. `--launchd` only changes how it says goodbye: launchd's
        // KeepAlive respawns a non-zero exit, and stopping on request is exit 0 either way.
        // No config is needed and an empty `folders` list is not a reason to park: the store is
        // the agent's whole job, and it waits for one when none exists yet.
        let cfg = try? Config.load(path: o.configPath)
        let sink = EventSink(notify: cfg?.watcher.notify ?? true)
        let agent = VaultAgent(sink: sink)
        if let cfg { agent.offenders = { VaultStore.liveOffenders(config: cfg) } }
        if o.flags.contains("once") {
            let plan = agent.pass(reason: "once")
            print(agent.summary(of: plan, reason: "once"))
            return
        }
        agent.run()
    default:
        fail("usage: ai-barrier vault agent install|start|stop|remove|status|run [--once]")
    }
}

let vaultUsage = """
usage: ai-barrier vault <verb> …

  Items (M8: one encrypted image per file or folder, opened with the owner key)
    key create|show|verify|repair|status           the owner key: made once, shown once; `show` needs it typed
    list [--json]                                  every item with its policy and state
    move-in <path> [--owner-only view|edit] [--time-lock <date|30d>] [-y]
                                                   copy → verify → remove the original; policies stack
    move-out <item> [--to <path>] [--no-watch]     owner key; restores it and keeps the barrier watch on
    open <item> [--edit] [--idle 15m|0]            read-only by default; reseals when idle
    seal <item> | --all                            eject now
    timelock <item> --until <date|30d> [--no-key-after]
                                                   one-way: not even the owner key opens it early
    activity [<item>] [--n 50]
    agent install|start|stop|remove|status         the LaunchAgent that fires time-locks (also after wake), reseals
                                                   idle items and watches the store while the app is closed
    Every verb but `list` and `status` is refused when an AI tool started the shell that runs it.

  Folder vaults (M2: the image mounts at the folder path) — pass --folder <path-or-name>
    create  [--image <path>] [--size <GB>]         empty folder → vault
    migrate [--keep-original] [-y]                 folder with content → vault
    open    [--for 30m|2h | --until-closed] [--recovery]
    close   [--force]
    status
    rewrap                                         M2 Touch ID wrap → owner key (types the recovery key once)
"""

func usage(exitCode: Int32 = 2) -> Never {
    print("""
    ai-barrier — keep local AI agent tools out of protected folders (macOS)

    usage: ai-barrier <command> [--config <path>]

      init --folder <path> [--force]   write a default config protecting the first folder
      status                           config, folders, and every running AI tool with the kernel's verdict
      check                            self-test: prove the sandbox denies every folder on this Mac
      profile                          print the generated sandbox profile
      run [--tool <id>] -- <cmd> ...   run a CLI tool (e.g. claude) inside the barrier
      launch <tool-id> [args]          start a GUI tool (cursor, chatgpt, claude-code) inside the barrier
      shim install|remove|path         PATH shims so `claude`/`cursor`/`codex`/`qwen`/… always enter the barrier
      launcher install [--takeover] [id..]
                                       ~/Applications wrappers; takeover also captures Spotlight/open/Open With
      launcher remove|restore [id..]   remove Dock wrappers, or undo takeover and restore original registration
      watch [--once] [--action lock|kill] [--ignore-pid N] [--no-notify]
                                       fallback: detect tools started outside the barrier and react
      autostart install|start|stop|remove|status
                                       LaunchAgent so `ai-barrier watch` runs at login (and on volume mount)
      install --system                 (sudo) root LaunchDaemon + root-owned binary/config/lock state, fs_usage
                                       read attribution, per-user notify agent; supersedes autostart
      uninstall --system               (sudo) stop and remove all of the above, restoring every folder
      doctor                           ownership, daemon state, shim order on PATH, unshimmed tools (exit 1 on FAIL)
      spotlight apply [--folder <path-or-name>] [--noindex]
                                       apply/repair Spotlight exclusion; --noindex renames the folder and updates config
      browser refresh|status|grant <file>|revoke <file>|install --extension <dir> [--native-host-dir <dir>]
      browser uninstall [--purge]           retire the Chrome native host (tells the extension to stop blocking first)
                                       hash protected files and connect the unpacked Chrome extension; uploads are
                                       blocked by content hash, while a grant explicitly allows matching content
      lock | unlock [--folder <path-or-name>]
                                       manually apply / clear one watcher lock; selector required with multiple folders
      tcc reset [tool-id]              revoke Documents/Desktop/Downloads grants (folder must live there)
      vault key|list|move-in|move-out|open|seal|timelock|activity|agent
                                       the vault (M8): one encrypted image per item, opened with the owner key;
                                       `agent install` keeps its clock while the app is closed; every verb but
                                       `list`/`status` is refused under an AI tool; `ai-barrier vault` lists them
      vault create|migrate|open|close|status|rewrap [--folder <path-or-name>]
                                       closed-until-human folders (M2): the folder becomes an encrypted sparse
                                       bundle, unmounted by default; `open` takes the owner key and mounts it
                                       for a window; selector required with multiple folders
      user create|remove|sudoers|sync|status
                                       (sudo, except status) a separate standard macOS user for CLI agents: the
                                       folder is 700 and yours, so it is denied by construction; shims run tools as it
      grant <dir> … | revoke <dir> … | revoke --all
                                       ACL entries giving the agent user exactly the project directories it works in
      notify-agent [--log <path>]      what the per-user LaunchAgent runs: tails the daemon's events.log and posts
                                       its banners
      version                          print the version this binary reports (also `--version`)

    """)
    exit(exitCode)
}

let opts = parse(Array(CommandLine.arguments.dropFirst()))
// Root commands (`install --system`, `watch --system --user X`) validate the captain's config, whose
// empty `folders` list is only valid against the captain's vault store, not root's.
if Paths.isRoot, let captain = opts.values["user"].flatMap(Account.lookup(name:)), captain.uid != 0 {
    let captainStore = Paths.vaultDir(home: captain.home)
    Config.vaultStoreExists = { VaultStore.storeExists(dir: captainStore) || VaultStore.storeExists(dir: Paths.vaultDir) }
}
if opts.flags.contains("help") { usage(exitCode: 0) }
if opts.flags.contains("version") { print(BarrierVersion.current); exit(0) }
switch opts.positional.first ?? "" {
case "init": cmdInit(opts)
case "status": cmdStatus(opts)
case "check": cmdCheck(opts)
case "profile": cmdProfile(opts)
case "run": cmdRun(opts)
case "launch": cmdLaunch(opts)
case "watch": cmdWatch(opts)
case "autostart": cmdAutostart(opts)
case "lock": cmdLock(opts)
case "unlock": cmdUnlock(opts)
case "shim": cmdShim(opts)
case "launcher": cmdLauncher(opts)
case "tcc": cmdTcc(opts)
case "vault": cmdVault(opts)
case "user": cmdUser(opts)
case "grant": cmdGrant(opts)
case "revoke": cmdRevoke(opts)
case "install": cmdInstall(opts)
case "uninstall": cmdUninstall(opts)
case "doctor": cmdDoctor(opts)
case "spotlight":
    guard opts.positional.dropFirst().first == "apply" else { fail("usage: ai-barrier spotlight apply [--folder <path-or-name>] [--noindex]") }
    cmdSpotlight(opts)
case "browser": cmdBrowser(opts)
case "notify-agent": cmdNotifyAgent(opts)
case "version": print(BarrierVersion.current)
case "help", "-h": usage(exitCode: 0)
default: usage()
}
