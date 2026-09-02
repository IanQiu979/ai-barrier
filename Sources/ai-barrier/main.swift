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
            let valued = ["config", "folder", "tool", "ignore-pid", "action", "system-root", "user", "log"]
            if valued.contains(name), i + 1 < args.count {
                if name == "ignore-pid" { o.values[name] = (o.values[name].map { $0 + "," } ?? "") + args[i + 1] }
                else { o.values[name] = args[i + 1] }
                i += 2; continue
            }
            o.flags.insert(name)
        } else {
            o.positional.append(a)
        }
        i += 1
    }
    o.configPath = o.values["config"].map { Paths.expand($0) }
    if let r = o.values["system-root"] { setenv("AI_BARRIER_SYSTEM_ROOT", Paths.expand(r), 1) }
    return o
}

/// The real system layout, or the harness one (`--system-root` / `AI_BARRIER_SYSTEM_ROOT`).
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
    guard let folderArg = o.values["folder"] else { fail("usage: ai-barrier init --folder <path> [--force]") }
    let folder = Paths.expand(folderArg)
    let cfg = Config.makeDefault(folder: folder)
    do { try cfg.validate() } catch { fail("\(error)") }
    let path = o.configPath ?? Config.defaultPath
    if Paths.exists(path) && !o.flags.contains("force") { fail("config exists at \(path); pass --force to overwrite") }
    do {
        if !Paths.exists(folder) { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        try cfg.save(path: path)
    } catch { fail("\(error)") }
    print("wrote \(path)")
    print("protecting \(folder)")
    print("tools: " + cfg.tools.map { "\($0.id)=\($0.mode.rawValue)" }.joined(separator: ", "))
    print("next: `ai-barrier check`, then `ai-barrier shim install` and `ai-barrier watch`")
}

func cmdProfile(_ o: Options) {
    let cfg = loadConfig(o)
    print(Sandbox.profile(protecting: cfg.folder), terminator: "")
}

func cmdStatus(_ o: Options) {
    let cfg = loadConfig(o)
    let folder = cfg.folder
    print("AI Barrier")
    print("  config    \(o.configPath ?? Config.defaultPath)")
    var fdesc = Paths.exists(folder) ? "exists" : "MISSING"
    if let m = Paths.mode(of: folder) { fdesc += String(format: ", mode %03o", m) }
    if FolderLock.isLocked(folder) { fdesc += FolderLock.tampered(folder) ? ", LOCKED (tampered!)" : ", LOCKED by watcher" }
    print("  folder    \(folder)  (\(fdesc))")
    print("  shims     \(Paths.shimDir)  (on PATH: \(Installers.shimsOnPath ? "yes" : "no — add it first in PATH"))")
    print("  watcher   action=\(cfg.watcher.blockAction.rawValue) poll=\(cfg.watcher.pollIntervalMs)ms (\(cfg.watcher.lockedPollIntervalMs)ms while locked) notify=\(cfg.watcher.notify)")
    let layout = systemLayout
    if layout.isInstalled {
        let st = SystemInstall.daemonStatus(layout: layout)
        print("  system    \(st.pid.map { "root daemon running (pid \($0))" } ?? "root daemon installed but not running") — \(layout.daemonPlistPath); `ai-barrier doctor` for details")
        print("  events    \(layout.eventLogPath)")
    } else {
        print("  autostart \(autostartSummary())")
        print("  events    \(Paths.eventLogPath)")
    }
    print("")
    let hits = processHits(config: cfg, ignoring: [getpid()])
    for t in cfg.tools {
        let running = hits.filter { $0.tool.id == t.id }
        var line = "  \(t.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(t.name.padding(toLength: 16, withPad: " ", startingAt: 0)) mode=\(t.mode.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) installed=\(t.isInstalled ? "yes" : "no ")"
        if t.mode == .block, let a = t.blockAction { line += " action=\(a.rawValue)" }
        if let app = t.appPath, Paths.exists(Installers.launcherPath(for: ToolSpec(id: t.id, name: t.name, mode: t.mode, appPath: app))) { line += " launcher=yes" }
        print(line)
        if running.isEmpty { print("               not running"); continue }
        // Collapse to one line per distinct executable so Chromium helper swarms stay readable.
        var seen: [String: (pid_t, Int, Bool, Bool)] = [:]
        for h in running {
            let can = Sandbox.mayRead(pid: h.process.pid, path: folder)
            let sb = Sandbox.isSandboxed(pid: h.process.pid)
            if var e = seen[h.process.basename] { e.1 += 1; e.2 = e.2 || can; seen[h.process.basename] = e }
            else { seen[h.process.basename] = (h.process.pid, 1, can, sb) }
        }
        for (name, e) in seen.sorted(by: { $0.key < $1.key }) {
            let verdict: String
            if e.2 { verdict = t.mode == .block ? "CAN READ FOLDER — outside the barrier" : "can read folder (alert mode)" }
            else { verdict = "denied by kernel (\(e.3 ? "sandboxed" : "TCC"))" }
            print("               pid \(e.0)\(e.1 > 1 ? " (+\(e.1 - 1) helpers)" : "")  \(name): \(verdict)")
        }
    }
    if !hits.isEmpty && hits.contains(where: { $0.tool.mode == .block && Sandbox.mayRead(pid: $0.process.pid, path: folder) }) && !FolderLock.isLocked(folder) {
        print("\n  ! a block-mode tool is running outside the barrier and the folder is not locked. Is `ai-barrier watch` running?")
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
    let folder = cfg.folder
    var ok = true
    func report(_ name: String, _ pass: Bool, _ detail: String) {
        print("  [\(pass ? "PASS" : "FAIL")] \(name): \(detail)")
        if !pass { ok = false }
    }
    print("Self-test for \(folder)")
    report("sandbox-exec present", Paths.exists(Sandbox.sandboxExec), Sandbox.sandboxExec)
    report("folder exists", Paths.isDirectory(folder), folder)
    guard Paths.isDirectory(folder) else { exit(1) }
    let probe = folder + "/.ai-barrier-probe"
    let wrote = FileManager.default.createFile(atPath: probe, contents: "probe\n".data(using: .utf8))
    defer { try? FileManager.default.removeItem(atPath: probe) }
    let profile = Sandbox.profile(protecting: folder)
    do {
        let (plainStatus, plainOut) = try Sandbox.runCaptured(profile: "(version 1)(allow default)", argv: ["/bin/cat", probe])
        report("control: unsandboxed cat can read", wrote && plainStatus == 0 && plainOut.contains("probe"), "exit \(plainStatus)")
        let (s1, out1) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", probe])
        report("sandboxed cat is denied", s1 != 0 && out1.contains("not permitted"), out1.trimmingCharacters(in: .whitespacesAndNewlines))
        let (s2, out2) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", folder])
        report("sandboxed ls is denied", s2 != 0 && out2.contains("not permitted"), out2.trimmingCharacters(in: .whitespacesAndNewlines))
        let (s3, out3) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/sh", "-c", "/bin/sh -c 'cat \"\(probe)\"'"])
        report("nested child inherits denial", s3 != 0 && out3.contains("not permitted"), "exit \(s3)")
        let (s4, _) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/sh", "-c", "echo x > \"\(folder)/.ai-barrier-write-probe\""])
        let leaked = Paths.exists(folder + "/.ai-barrier-write-probe")
        if leaked { try? FileManager.default.removeItem(atPath: folder + "/.ai-barrier-write-probe") }
        report("sandboxed write is denied", s4 != 0 && !leaked, "exit \(s4)")
        let (s5, out5) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", "/etc/hosts"])
        report("sandboxed read outside folder still works", s5 == 0 && !out5.isEmpty, "exit \(s5)")
    } catch { fail("\(error)") }
    print(ok ? "All checks passed: the kernel blocks sandboxed processes from \(folder)." : "Some checks FAILED.")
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
        sink.emit(Event(kind: "run-sandboxed", tool: tool?.id, detail: "\(real) inside barrier for \(cfg.folder)"))
        // Chromium-based apps launched as plain commands also need --no-sandbox.
        let err = Sandbox.exec(profile: Sandbox.profile(protecting: cfg.folder), argv: argv, env: ["AI_BARRIER": "1"])
        fail("\(err)")
    case .alert:
        sink.emit(Event(kind: "run-alert", tool: tool?.id, detail: "\(real) started unsandboxed (alert mode)"),
                  banner: "\(tool?.name ?? cmd) started; it can read \((cfg.folder as NSString).lastPathComponent)")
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
    guard let exe = tool.appExecutable(), Paths.exists(exe) else {
        fail("\(tool.name) has no launchable app at \(tool.appPath ?? "?"). For CLI tools use `ai-barrier run --tool \(id) -- <cmd>`.")
    }
    let extra = Array(o.positional.dropFirst(2)) + o.passthrough
    let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
    // Single-instance apps (Cursor, ChatGPT, Claude) hand a second launch to the running one and
    // exit 0, so a Dock click on the wrapper while an unsandboxed copy is running would silently
    // do nothing and leave the folder locked. Refuse instead, loudly enough to be seen from the Dock.
    if tool.mode == .block {
        var ignore: Set<pid_t> = [getpid()]
        for a in ProcessScanner.ancestors(of: getpid()) { ignore.insert(a) }
        let outside = processHits(config: cfg, ignoring: ignore).filter { $0.tool.id == tool.id && Sandbox.mayRead(pid: $0.process.pid, path: cfg.folder) }
        if let h = outside.first(where: { $0.process.path == exe }) ?? outside.first {
            let msg = "\(tool.name) is already running outside the barrier (pid \(h.process.pid), \(h.process.basename)). Quit it, then open \(tool.name) (AI Barrier) again."
            sink.emit(Event(kind: "launch-refused", tool: tool.id, pid: h.process.pid, detail: msg),
                      banner: "\(tool.name) is already running outside the barrier — quit it and reopen it from the AI Barrier launcher")
            fail(msg)
        }
    }
    switch tool.mode {
    case .block:
        let argv = [exe] + tool.launchArgs + extra
        sink.emit(Event(kind: "launch-sandboxed", tool: tool.id, detail: argv.joined(separator: " ")))
        let err = Sandbox.exec(profile: Sandbox.profile(protecting: cfg.folder), argv: argv, env: ["AI_BARRIER": "1"])
        fail("\(err)")
    case .alert:
        sink.emit(Event(kind: "launch-alert", tool: tool.id, detail: "\(exe) started unsandboxed (alert mode)"),
                  banner: "\(tool.name) started; it can read \((cfg.folder as NSString).lastPathComponent)")
        fallthrough
    case .off:
        var cargs = ([exe] + extra).map { strdup($0) } + [nil]
        execv(exe, &cargs)
        fail("execv failed: \(String(cString: strerror(errno)))")
    }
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
    guard Paths.isDirectory(cfg.folder) else { park("protected folder missing: \(cfg.folder)") }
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
    let w = Watcher(config: cfg, sink: sink, ignoredPids: ignore)
    w.oneShot = o.flags.contains("once")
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
    guard cfg.folder != account.home else { fail("refusing to protect the whole home directory") }
    let source = Installers.selfPath()
    if Installers.isEphemeralBinary(source) { warnIfEphemeralBinary() }
    var report: SystemInstall.Report
    do {
        report = try SystemInstall.installFiles(config: cfg, layout: layout, sourceBinary: source)
        SystemInstall.retireUserAgent(account: account, report: &report)
        let np = try SystemInstall.installNotifyAgent(layout: layout, account: account)
        report.note("notify   \(np) (\(account.name), LaunchAgent \(layout.notifyLabel))")
        try SystemInstall.activate(layout: layout, account: account, report: &report)
    } catch { fail("\(error)") }
    print("AI Barrier system install for \(account.name) (uid \(account.uid)), protecting \(cfg.folder)")
    report.lines.forEach { print("  " + $0) }
    print("""

    The daemon runs as root: `launchctl bootout`, `kill`, editing \(layout.configPath) and chmod-ing a locked
    folder all fail for \(account.name). Reads inside the folder are attributed per tool in \(layout.eventLogPath).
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
    do {
        let r = try SystemInstall.uninstall(layout: layout, account: account)
        r.lines.forEach { print("  " + $0) }
        if account == nil { print("  (no login user known; pass --user <login> to also remove the notify agent)") }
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
    do { let st = try FolderLock.lock(cfg.folder); print("locked \(cfg.folder) (was mode \(String(format: "%03o", st.originalMode)))") } catch { fail("\(error)") }
}

func cmdUnlock(_ o: Options) {
    let cfg = loadConfig(o)
    let layout = systemLayout
    if !Paths.isRoot, FolderLock.state() == nil, Paths.exists(layout.lockStatePath) {
        fail("\(cfg.folder) is locked by the root daemon (state in \(layout.lockStatePath)); it unlocks when the tool exits, or: sudo \(layout.binaryPath) unlock --config \(layout.configPath)")
    }
    if Paths.isRoot, FolderLock.state() == nil, Paths.exists(layout.lockStatePath) { setenv("AI_BARRIER_HOME", layout.stateDir, 1) }
    do {
        if try FolderLock.unlock(cfg.folder) { print("unlocked \(cfg.folder)") } else { print("not locked") }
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
    let tools = ids.isEmpty ? cfg.tools.filter { $0.appPath != nil && $0.isInstalled } : ids.map { id in cfg.tool(id: id) ?? { fail("unknown tool \(id)") }() }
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
            do { let b = try Installers.installLauncher(tool: t, configPath: configPath, homeOverride: home); made.append(b); print("wrote \(b)") } catch { fail("\(error)") }
        }
        if made.isEmpty { print("nothing to wrap: no configured tool with an appPath is installed") ; return }
        print("""

        Pin them: open ~/Applications in Finder and drag each "(AI Barrier)" app onto the Dock, then remove the
        original app's Dock icon so the barrier'd one is the habit. Opening one starts the app inside the barrier;
        if the plain app is already running it refuses (banner) instead of silently handing off to it.
        """)
    case "remove":
        for t in tools { do { print((try Installers.removeLauncher(tool: t)) ? "removed \(Installers.launcherPath(for: t))" : "no launcher for \(t.id)") } catch { fail("\(error)") } }
    default:
        fail("usage: ai-barrier launcher install|remove [tool-id...]")
    }
}

func cmdAutostart(_ o: Options) {
    let cfg = loadConfig(o)
    let configPath = o.configPath ?? Config.defaultPath
    let path = Installers.launchAgentPath()
    switch o.positional.dropFirst().first ?? "" {
    case "install":
        guard Paths.isDirectory(cfg.folder) else { fail("protected folder missing: \(cfg.folder); run `ai-barrier init` first") }
        warnIfEphemeralBinary()
        do {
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
    let folder = Paths.realpath(cfg.folder)
    let home = Paths.realpath(Paths.home)
    let services: [(String, String)] = [("/Documents", "SystemPolicyDocumentsFolder"), ("/Desktop", "SystemPolicyDesktopFolder"), ("/Downloads", "SystemPolicyDownloadsFolder")]
    guard let svc = services.first(where: { Paths.isInside(folder, folder: home + $0.0) })?.1 else {
        fail("\(cfg.folder) is not under ~/Documents, ~/Desktop or ~/Downloads, so macOS TCC does not gate it. Move it there to use this lever.")
    }
    let ids = o.positional.dropFirst(2)
    let tools = ids.isEmpty ? cfg.tools : ids.map { id in cfg.tool(id: id) ?? { fail("unknown tool \(id)") }() }
    for t in tools where t.mode != .off {
        for b in t.bundleIds {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            p.arguments = ["reset", svc, b]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try? p.run(); p.waitUntilExit()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            print("  \(t.id) \(b): \(out)")
        }
    }
    print("Those apps will now re-prompt for \(svc.replacingOccurrences(of: "SystemPolicy", with: "").replacingOccurrences(of: "Folder", with: "")) access; answer Don't Allow.")
}

func usage() -> Never {
    print("""
    ai-barrier — keep local AI agent tools out of one protected folder (macOS)

    usage: ai-barrier <command> [--config <path>]

      init --folder <path> [--force]   write a default config protecting <path>
      status                           config, folder, and every running AI tool with the kernel's verdict
      check                            self-test: prove the sandbox denies the folder on this Mac
      profile                          print the generated sandbox profile
      run [--tool <id>] -- <cmd> ...   run a CLI tool (e.g. claude) inside the barrier
      launch <tool-id> [args]          start a GUI tool (cursor, chatgpt, claude-code) inside the barrier
      shim install|remove|path         PATH shims so `claude`/`cursor`/`codex`/`qwen`/… always enter the barrier
      launcher install|remove [id..]   ~/Applications wrappers to pin in the Dock; opening one enters the barrier
      watch [--once] [--action lock|kill] [--ignore-pid N] [--no-notify]
                                       fallback: detect tools started outside the barrier and react
      autostart install|start|stop|remove|status
                                       LaunchAgent so `ai-barrier watch` runs at login (and on volume mount)
      install --system                 (sudo) root LaunchDaemon + root-owned binary/config/lock state, fs_usage
                                       read attribution, per-user notify agent; supersedes autostart
      uninstall --system               (sudo) stop and remove all of the above, restoring the folder
      doctor                           ownership, daemon state, shim order on PATH, unshimmed tools (exit 1 on FAIL)
      lock | unlock                    manually apply / clear the watcher's folder lock
      tcc reset [tool-id]              revoke Documents/Desktop/Downloads grants (folder must live there)

    """)
    exit(2)
}

let opts = parse(Array(CommandLine.arguments.dropFirst()))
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
case "install": cmdInstall(opts)
case "uninstall": cmdUninstall(opts)
case "doctor": cmdDoctor(opts)
case "notify-agent": cmdNotifyAgent(opts)
default: usage()
}
