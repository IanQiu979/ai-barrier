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
            let valued = ["config", "folder", "tool", "ignore-pid", "action"]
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
    o.configPath = o.values["config"].map(Paths.expand)
    return o
}

func processHits(config: Config, ignoring: Set<pid_t>) -> [ToolMatcher.Hit] {
    ToolMatcher.hits(in: ProcessScanner.snapshot(), tools: config.tools, ignoring: ignoring)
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
    print("  watcher   action=\(cfg.watcher.blockAction.rawValue) poll=\(cfg.watcher.pollIntervalMs)ms notify=\(cfg.watcher.notify)")
    print("  events    \(Paths.eventLogPath)")
    print("")
    let hits = processHits(config: cfg, ignoring: [getpid()])
    for t in cfg.tools {
        let running = hits.filter { $0.tool.id == t.id }
        var line = "  \(t.id.padding(toLength: 12, withPad: " ", startingAt: 0)) \(t.name.padding(toLength: 12, withPad: " ", startingAt: 0)) mode=\(t.mode.rawValue.padding(toLength: 5, withPad: " ", startingAt: 0)) installed=\(t.isInstalled ? "yes" : "no ")"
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
    var cfg = loadConfig(o)
    if let a = o.values["action"] {
        guard let act = BlockAction(rawValue: a) else { fail("--action must be lock or kill") }
        cfg.watcher.blockAction = act
    }
    guard Paths.isDirectory(cfg.folder) else { fail("protected folder missing: \(cfg.folder)") }
    var ignore: Set<pid_t> = []
    for s in (o.values["ignore-pid"] ?? "").split(separator: ",") { if let p = Int32(s) { ignore.insert(p) } }
    let sink = EventSink(notify: cfg.watcher.notify && !o.flags.contains("no-notify"))
    if cfg.watcher.blockAction == .kill {
        let targets = cfg.tools.filter { $0.mode == .block }.map { $0.id }.joined(separator: ", ")
        FileHandle.standardError.write("""
        WARNING: kill mode will SIGTERM every process of these tools whenever they run outside the barrier: \(targets)
                 That includes agent sessions you or other automation started on purpose. Prefer the default lock action,
                 or trim `tools` in the config to exactly the tools you mean.

        """.data(using: .utf8)!)
    }
    let w = Watcher(config: cfg, sink: sink, ignoredPids: ignore)
    w.oneShot = o.flags.contains("once")
    installSignalHandlers()
    w.run(stopFlag: { stopRequested })
}

func cmdLock(_ o: Options) {
    let cfg = loadConfig(o)
    do { let st = try FolderLock.lock(cfg.folder); print("locked \(cfg.folder) (was mode \(String(format: "%03o", st.originalMode)))") } catch { fail("\(error)") }
}

func cmdUnlock(_ o: Options) {
    let cfg = loadConfig(o)
    do {
        if try FolderLock.unlock(cfg.folder) { print("unlocked \(cfg.folder)") } else { print("not locked") }
    } catch { fail("\(error)") }
}

func cmdShim(_ o: Options) {
    let cfg = loadConfig(o)
    switch o.positional.dropFirst().first ?? "" {
    case "install":
        do {
            let made = try Installers.installShims(config: cfg)
            made.forEach { print("wrote \($0)") }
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
        for t in tools where t.appPath != nil {
            do { print("wrote \(try Installers.installLauncher(tool: t))") } catch { fail("\(error)") }
        }
        print("Open these from ~/Applications (or drag to the Dock); they start the app inside the barrier.")
    case "remove":
        for t in tools { do { print((try Installers.removeLauncher(tool: t)) ? "removed \(Installers.launcherPath(for: t))" : "no launcher for \(t.id)") } catch { fail("\(error)") } }
    default:
        fail("usage: ai-barrier launcher install|remove [tool-id...]")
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
      launch <tool-id> [args]          start a GUI tool (cursor, chatgpt) inside the barrier
      shim install|remove|path         PATH shims so `claude`/`cursor`/`codex` always enter the barrier
      launcher install|remove [id..]   ~/Applications wrappers so Dock launches enter the barrier
      watch [--once] [--action lock|kill] [--ignore-pid N] [--no-notify]
                                       fallback: detect tools started outside the barrier and react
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
case "lock": cmdLock(opts)
case "unlock": cmdUnlock(opts)
case "shim": cmdShim(opts)
case "launcher": cmdLauncher(opts)
case "tcc": cmdTcc(opts)
default: usage()
}
