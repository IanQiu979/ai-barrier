import Foundation
import LocalAuthentication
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
            let valued = ["config", "folder", "tool", "ignore-pid", "action", "system-root", "user", "log", "for", "image", "size", "presence", "session", "name"]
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
    print(Sandbox.profile(for: cfg), terminator: "")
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
    print("  mode      \(cfg.mode.rawValue)\(cfg.isVault ? "" : " (plain folder; `ai-barrier vault create|migrate` turns it into a vault)")")
    if let v = cfg.vault, cfg.isVault { print("  vault     \(vaultSummary(cfg, v))") }
    var agent: Account?
    if let au = cfg.agentUser {
        agent = AgentUser.lookup(au.name)
        let grants = Grants.load()?.dirs.count ?? 0
        print("  agent     " + (agent.map { "\(au.name) (uid \($0.uid)); CLI tools run as it through the shims, \(grants) granted director\(grants == 1 ? "y" : "ies"); `ai-barrier user status`" }
                                ?? "\(au.name) MISSING — `sudo ai-barrier user create` (shimmed tools refuse to start until then)"))
    }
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
    let agentHits = agent.map { ToolMatcher.hits(in: ProcessScanner.snapshot(uid: Int($0.uid)), tools: cfg.tools) } ?? []
    for t in cfg.tools {
        let running = hits.filter { $0.tool.id == t.id }
        let asAgent = agentHits.filter { $0.tool.id == t.id }
        var line = "  \(t.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(t.name.padding(toLength: 16, withPad: " ", startingAt: 0)) mode=\(t.mode.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) installed=\(t.isInstalled ? "yes" : "no ")"
        if t.mode == .block, let a = t.blockAction { line += " action=\(a.rawValue)" }
        if let app = t.appPath, Paths.exists(Installers.launcherPath(for: ToolSpec(id: t.id, name: t.name, mode: t.mode, appPath: app))) { line += " launcher=yes" }
        print(line)
        if !asAgent.isEmpty {
            let names = Set(asAgent.map { $0.process.basename }).sorted().joined(separator: ", ")
            print("               \(asAgent.count) process\(asAgent.count == 1 ? "" : "es") running as \(cfg.agentUser!.name) (\(names)): denied by construction")
        }
        if running.isEmpty { print(asAgent.isEmpty ? "               not running" : "               none running as you"); continue }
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
    let profile = Sandbox.profile(for: cfg)
    if cfg.isVault, let v = cfg.vault, !Vault.isMounted(folder) {
        // Closed: the mount point is sealed, so the read/write probes cannot run. The profile-only
        // checks still can; the rest needs `ai-barrier vault open` first.
        print("  [info] vault is closed (unmounted, mount point sealed); open it to run the read/write probes")
        do {
            let (s6, out6) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", v.imagePath])
            report("sandboxed access to the vault image is denied", s6 != 0 && out6.contains("not permitted"), out6.trimmingCharacters(in: .whitespacesAndNewlines))
            let (s7, out7) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", "-l", "/dev/disk0"])
            report("sandboxed access to raw disk devices is denied", s7 != 0 && out7.contains("not permitted"), out7.trimmingCharacters(in: .whitespacesAndNewlines))
            let (s5, out5) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/cat", "/etc/hosts"])
            report("sandboxed read outside folder still works", s5 == 0 && !out5.isEmpty, "exit \(s5)")
        } catch { fail("\(error)") }
        print(ok ? "Checks passed for the closed vault; `ai-barrier vault open` then `ai-barrier check` again for the folder probes." : "Some checks FAILED.")
        exit(ok ? 0 : 1)
    }
    if cfg.isVault { print("  [info] vault: open (mounted)") }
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
        if let v = cfg.vault, cfg.isVault {
            let (s6, out6) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", v.imagePath])
            report("sandboxed access to the vault image is denied", s6 != 0 && out6.contains("not permitted"), out6.trimmingCharacters(in: .whitespacesAndNewlines))
            let (s7, out7) = try Sandbox.runCaptured(profile: profile, argv: ["/bin/ls", "-l", "/dev/disk0"])
            report("sandboxed access to raw disk devices is denied", s7 != 0 && out7.contains("not permitted"), out7.trimmingCharacters(in: .whitespacesAndNewlines))
        }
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
        if let au = cfg.agentUser { runAsAgent(cfg: cfg, au: au, tool: tool, real: real, args: Array(o.passthrough.dropFirst()), sink: sink) }
        sink.emit(Event(kind: "run-sandboxed", tool: tool?.id, detail: "\(real) inside barrier for \(cfg.folder)"))
        // Chromium-based apps launched as plain commands also need --no-sandbox.
        let err = Sandbox.exec(profile: Sandbox.profile(for: cfg), argv: argv, env: ["AI_BARRIER": "1"])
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
        let err = Sandbox.exec(profile: Sandbox.profile(for: cfg), argv: argv, env: ["AI_BARRIER": "1"])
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
    if cfg.isVault { fail("\(cfg.folder) is a vault; it is never chmod-locked. `ai-barrier vault close` ejects it.") }
    do { let st = try FolderLock.lock(cfg.folder); print("locked \(cfg.folder) (was mode \(String(format: "%03o", st.originalMode)))") } catch { fail("\(error)") }
}

func cmdUnlock(_ o: Options) {
    let cfg = loadConfig(o)
    if cfg.isVault { fail("\(cfg.folder) is a vault; it is never chmod-locked. `ai-barrier vault open` mounts it.") }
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
    sink.emit(Event(kind: "run-as-user", tool: tool?.id, detail: "\(real) as \(au.name) (uid \(agent.uid)) from \(cwd); \(cfg.folder) is denied by construction"))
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
        let seal = !cfg.isVault && Paths.isDirectory(cfg.folder) && !Seal.isSealed(cfg.folder)
        print("""
        This will change your Mac (undo: `sudo ai-barrier user remove`):
          1. create a hidden standard macOS user "\(name)" with home /Users/\(name), a random password nobody keeps, shell /bin/zsh
          2. write /etc/sudoers.d/ai-barrier-\(name): \(account.name) may run \(cmds.isEmpty ? "(no installed agent CLI found yet)" : cmds.joined(separator: ", ")) as \(name) without a password
          3. \(seal ? "chmod \(cfg.folder) to 700 (currently \(String(format: "%03o", Paths.mode(of: cfg.folder) ?? 0))) so \(name) is denied by construction" : "leave \(cfg.folder) as is (already sealed against other users)")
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
            if seal, let was = try Seal.seal(cfg.folder) { report.note("sealed   \(cfg.folder): mode \(String(format: "%03o", was)) → \(String(format: "%03o", Paths.mode(of: cfg.folder) ?? 0))") }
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
        if let sess = Vault.session(), sess.folder == folder {
            if let c = sess.closesAt { s += sess.expired() ? ", window ended (closing)" : ", closes at \(clock(c))" } else { s += ", until closed" }
        } else { s += ", no session recorded (mounted by hand?)" }
    } else {
        s = "closed"
    }
    return s + "; image \(v.image); window \(v.windowMinutes == 0 ? "until closed" : "\(v.windowMinutes) min"); presence \(v.presence.rawValue)"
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
    guard let line = readLine(strippingNewline: true), !line.isEmpty else { fail("expected the recovery key on stdin") }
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

/// Shared by `create` and `migrate`: wrap a fresh password with the Secure Enclave, build the
/// image, flip the config. Returns the recovery key, which the caller prints exactly once.
func vaultBuild(_ o: Options, cfg: inout Config) -> (password: String, image: String, presence: VaultPresence) {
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
    var presence = cfg.vault?.presence ?? .biometry
    if let p = o.values["presence"] {
        guard let pr = VaultPresence(rawValue: p) else { fail("--presence must be biometry or biometry-or-password") }
        presence = pr
    }
    guard VaultKey.secureEnclaveAvailable else { fail("this Mac has no Secure Enclave; the vault's password cannot be protected here") }
    let bio = VaultKey.biometryStatus()
    if presence == .biometry && !bio.usable {
        fail("Touch ID is not usable for this user (\(bio.detail)). Enroll a fingerprint in System Settings › Touch ID & Password, or pass --presence biometry-or-password to accept the login password as the human check.")
    }
    let password = Vault.generatePassword()
    let wrapped: WrappedSecret
    do { wrapped = try VaultKey.wrap(secret: password.data(using: .utf8)!, presence: VaultKey.Presence(presence)) } catch { fail("\(error)") }
    do {
        try VaultKey.save(wrapped, to: VaultConfig.keyPath(forImage: image))
        print("creating \(image) (\(sizeMB / 1024) GB ceiling, sparse, AES-256) …")
        try Vault.create(image: image, volumeName: (folder as NSString).lastPathComponent, sizeMB: sizeMB, password: password)
    } catch { try? FileManager.default.removeItem(atPath: VaultConfig.keyPath(forImage: image)); fail("\(error)") }
    cfg.mode = .closedUntilHuman
    cfg.vault = VaultConfig(image: image, windowMinutes: cfg.vault?.windowMinutes ?? VaultConfig.defaultWindowMinutes, presence: presence)
    return (password, image, presence)
}

func vaultPrintCreated(_ cfg: Config, password: String, image: String, presence: VaultPresence, configPath: String) {
    print("""

    Vault ready: \(cfg.folder) is now closed-until-human (config: \(configPath)).
      image     \(image)  (\(Vault.isExcludedFromTimeMachine(image) ? "excluded from Time Machine" : "NOT excluded from Time Machine"))
      key       \(VaultConfig.keyPath(forImage: image))  (Secure Enclave-wrapped; presence: \(presence.rawValue))
      folder    \(cfg.folder)  (closed: mode 000 so nothing lands there by mistake; the mount goes over it)
      open      ai-barrier vault open [--for 30m | --until-closed]   (default window \(cfg.vault?.windowMinutes ?? 15) min)
      close     ai-barrier vault close

    RECOVERY KEY — shown once, never stored anywhere on this Mac. Write it down somewhere that is not this Mac.
    It is the only way in if the fingerprint set changes, the Secure Enclave key is lost, or you move the image
    to another machine (`ai-barrier vault open --recovery`, or `hdiutil attach` with it as the password):

        \(password)

    Backups: Time Machine skips the image (sticky exclusion), so the vault is NOT in your backups.
    Back it up by copying the .sparsebundle elsewhere while it is closed (it is ciphertext), and keep the recovery key.
    """)
    if let w = iCloudWarning(forImage: image) { print("    WARNING: \(w)") }
}

func cmdVault(_ o: Options) {
    let configPath = o.configPath ?? Config.defaultPath
    switch o.positional.dropFirst().first ?? "" {
    case "create":
        var cfg = loadConfig(o)
        if cfg.isVault, let v = cfg.vault, Paths.exists(v.imagePath) { fail("\(cfg.folder) is already a vault (image \(v.image))") }
        let folder = cfg.folder
        if Paths.isDirectory(folder) {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: folder))?.filter { $0 != ".DS_Store" } ?? []
            if !contents.isEmpty { fail("\(folder) is not empty (\(contents.count) entries); `ai-barrier vault migrate` moves existing content into a vault") }
            if Vault.isMounted(folder) { fail("\(folder) is a mount point already") }
        } else if Paths.exists(folder) {
            fail("\(folder) exists and is not a directory")
        }
        let (pw, image, presence) = vaultBuild(o, cfg: &cfg)
        do {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            Vault.seal(mountpoint: folder)
            try cfg.save(path: configPath)
        } catch { fail("\(error)") }
        vaultPrintCreated(cfg, password: pw, image: image, presence: presence, configPath: configPath)
    case "migrate":
        var cfg = loadConfig(o)
        if cfg.isVault, let v = cfg.vault, Paths.exists(v.imagePath) { fail("\(cfg.folder) is already a vault (image \(v.image))") }
        let folder = cfg.folder
        guard Paths.isDirectory(folder) else { fail("no folder at \(folder); `ai-barrier vault create` makes an empty vault") }
        if Vault.isMounted(folder) { fail("\(folder) is a mount point already") }
        if FolderLock.isLocked(folder) { fail("\(folder) is locked by the watcher; stop the offending tool (or `ai-barrier unlock`) first") }
        let keep = o.flags.contains("keep-original")
        let aside = folder + ".pre-vault-" + { let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
        confirm("This copies everything in \(folder) into a new encrypted vault, verifies the copy, then \(keep ? "renames the plaintext original to \(aside)" : "DELETES the plaintext original") and turns \(folder) into the vault's mount point (closed until you open it).", o)
        let (pw, image, presence) = vaultBuild(o, cfg: &cfg)
        let tmp = NSTemporaryDirectory() + "ai-barrier-migrate-\(getpid())"
        do {
            try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: true)
            try Vault.attach(image: image, mountpoint: tmp, password: pw)
            print("copying \(folder) into the vault …")
            let n = try Vault.copyAndVerify(from: folder, to: tmp)
            try Vault.detach(mountpoint: tmp, force: false)
            try? FileManager.default.removeItem(atPath: tmp)
            print("copied and verified \(n) items")
            try FileManager.default.moveItem(atPath: folder, toPath: aside)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            Vault.seal(mountpoint: folder)
            if keep { print("original kept at \(aside) — it is still plaintext; delete it once you have opened the vault and checked") }
            else { try FileManager.default.removeItem(atPath: aside); print("original plaintext removed") }
            try cfg.save(path: configPath)
        } catch {
            try? Vault.detach(mountpoint: tmp, force: true)
            fail("\(error)\nNothing was removed from \(folder). The half-made image at \(image) and key at \(VaultConfig.keyPath(forImage: image)) can be deleted.")
        }
        vaultPrintCreated(cfg, password: pw, image: image, presence: presence, configPath: configPath)
    case "open":
        let cfg = loadConfig(o)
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
        let minutes = parseWindow(o, default: v.windowMinutes)   // a typo here must not cost a Touch ID prompt
        let password: String
        if o.flags.contains("recovery") {
            password = readSecret("Recovery key for \(name): ")
        } else {
            let wrapped: WrappedSecret
            do { wrapped = try VaultKey.load(v.keyPath) } catch { fail("\(error); `ai-barrier vault open --recovery` uses the recovery key instead") }
            let ctx = LAContext()
            if v.presence == .biometry { ctx.localizedFallbackTitle = "" }   // no "Use Password…" button: Touch ID only
            do { password = String(decoding: try VaultKey.unwrap(wrapped, context: ctx, reason: "open the vault \(name)"), as: UTF8.self) }
            catch { fail("\(error)") }
        }
        do { try Vault.attach(image: v.imagePath, mountpoint: folder, password: password) } catch { fail("\(error)") }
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
            p.arguments = ["-c", "nohup \(q(me)) vault autoclose --config \(q(configPath)) --session \(q(session.id)) >/dev/null 2>&1 & echo $!"]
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
        let cfg = loadConfig(o)
        guard cfg.isVault else { fail("\(cfg.folder) is a plain folder (mode open-until-ai)") }
        let folder = cfg.folder
        guard Vault.isMounted(folder) else { Vault.clearSession(); print("already closed"); return }
        do { try Vault.detach(mountpoint: folder, force: o.flags.contains("force")) } catch { fail("\(error); pass --force to revoke open files (readers get EIO)") }
        if let s = Vault.session(), let pid = s.autoclosePid { kill(pid, SIGTERM) }
        Vault.clearSession()
        let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
        sink.emit(Event(kind: "vault-closed", detail: "closed \(folder) on request"))
        print("closed: \(folder)")
    case "status":
        let cfg = loadConfig(o)
        guard cfg.isVault, let v = cfg.vault else { print("\(cfg.folder): plain folder (mode \(cfg.mode.rawValue)); no vault"); return }
        print("Vault for \(cfg.folder)")
        print("  state      \(vaultSummary(cfg, v))")
        print("  image      \(v.imagePath) (\(Paths.exists(v.imagePath) ? "present" : "MISSING")\(Paths.exists(v.imagePath) ? (Vault.isExcludedFromTimeMachine(v.imagePath) ? ", Time Machine: excluded" : ", Time Machine: NOT excluded") : ""))")
        let key = (try? VaultKey.load(v.keyPath))
        print("  key        \(v.keyPath) (\(key.map { "Secure Enclave-wrapped, presence \($0.presence), created \($0.createdAt)" } ?? "MISSING — only the recovery key opens it"))")
        let bio = VaultKey.biometryStatus()
        print("  touch id   \(bio.detail)\(v.presence == .biometry && !bio.usable ? " — `vault open` cannot pass the human check; enroll a fingerprint or use --recovery" : "")")
        print("  mountpoint \(Paths.isInside(Paths.realpath(cfg.folder), folder: Paths.realpath(Paths.home) + "/Documents") ? "under ~/Documents: Dock-launched apps also need TCC consent for it" : "not under ~/Documents/Desktop/Downloads: no TCC fence for GUI apps (the image is not a TCC removable volume)")")
        if let w = iCloudWarning(forImage: v.imagePath) { print("  WARNING    \(w)") }
    case "autoclose":
        // Hidden helper spawned by `open`: wait for the window to end, then eject.
        let cfg = loadConfig(o)
        guard cfg.isVault, let id = o.values["session"] else { exit(0) }
        let folder = cfg.folder
        installSignalHandlers()
        while !stopRequested {
            guard let s = Vault.session(), s.id == id, s.folder == folder else { exit(0) }   // closed by hand, or a newer open
            guard Vault.isMounted(folder) else { Vault.clearSession(); exit(0) }              // ejected by the watcher
            if s.expired() {
                do { try Vault.detach(mountpoint: folder, force: true) } catch { sleep(2); continue }
                Vault.clearSession()
                let sink = EventSink(notify: cfg.watcher.notify); sink.quiet = true
                sink.emit(Event(kind: "vault-closed", detail: "closed \(folder): the open window ended"),
                          banner: "\((folder as NSString).lastPathComponent) closed — the open window ended")
                exit(0)
            }
            sleep(1)
        }
    default:
        fail("usage: ai-barrier vault create|migrate|open|close|status\n  create  [--image <path>] [--size <GB>] [--presence biometry|biometry-or-password]   empty folder → vault\n  migrate [--keep-original] [-y] [same options]                                      folder with content → vault\n  open    [--for 30m|2h | --until-closed] [--recovery]                              Touch ID, then mount for the window\n  close   [--force]                                                                  eject now")
    }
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
      lock | unlock                    manually apply / clear the watcher's folder lock (open-until-ai folders)
      tcc reset [tool-id]              revoke Documents/Desktop/Downloads grants (folder must live there)
      vault create|migrate|open|close|status
                                       closed-until-human mode: the folder becomes an encrypted sparse bundle,
                                       unmounted by default; `open` asks Touch ID and mounts it for a window
      user create|remove|sudoers|sync|status
                                       (sudo, except status) a separate standard macOS user for CLI agents: the
                                       folder is 700 and yours, so it is denied by construction; shims run tools as it
      grant <dir> … | revoke <dir> … | revoke --all
                                       ACL entries giving the agent user exactly the project directories it works in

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
case "vault": cmdVault(opts)
case "user": cmdUser(opts)
case "grant": cmdGrant(opts)
case "revoke": cmdRevoke(opts)
case "install": cmdInstall(opts)
case "uninstall": cmdUninstall(opts)
case "doctor": cmdDoctor(opts)
case "notify-agent": cmdNotifyAgent(opts)
default: usage()
}
