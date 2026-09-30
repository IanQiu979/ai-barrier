import Foundation

/// `ai-barrier doctor`: is the install actually hardened and complete? Ownership of every
/// root-owned piece, the LaunchDaemon's state, whether the shim dir wins on PATH, and which
/// catalogued tools are installed on this Mac but not shimmed. Pure reporting; never fixes.
public enum Doctor {
    public enum Verdict: String { case pass = "PASS", fail = "FAIL", warn = "WARN", info = "info" }

    public struct Check: Equatable {
        public var verdict: Verdict
        public var name: String
        public var detail: String
        public init(_ verdict: Verdict, _ name: String, _ detail: String) { self.verdict = verdict; self.name = name; self.detail = detail }
        public var line: String { "  [\(verdict.rawValue.padding(toLength: 4, withPad: " ", startingAt: 0))] \(name): \(detail)" }
    }

    /// Owner and mode of a path against what a hardened install needs (root:wheel, no group/other write).
    public static func ownership(_ path: String, wantMode: mode_t) -> Check {
        let name = "owned by root: \((path as NSString).lastPathComponent)"
        guard let o = Paths.owner(of: path), let m = Paths.mode(of: path) else { return Check(.fail, name, "missing: \(path)") }
        let desc = String(format: "uid %d gid %d mode %03o", o.uid, o.gid, m)
        if o.uid != 0 { return Check(.fail, name, "\(path) is owned by uid \(o.uid), not root (\(desc)); a same-user process can replace it") }
        if m & 0o022 != 0 { return Check(.fail, name, "\(path) is group/world writable (\(desc))") }
        if m != wantMode { return Check(.warn, name, "\(path) has mode \(String(format: "%03o", m)), expected \(String(format: "%03o", wantMode))") }
        return Check(.pass, name, "\(path) (\(desc))")
    }

    /// Which directory `which cmd` would pick on this PATH, skipping nothing.
    static func firstOnPath(_ cmd: String, path: String,
                            isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        for dir in path.split(separator: ":").map(String.init) {
            if isExecutable(dir + "/" + cmd) { return dir + "/" + cmd }
        }
        return nil
    }

    /// Where an installed AI Barrier app keeps its own copy of the CLI. The cask installs the app
    /// only, so these two copies are independent installs that can drift apart.
    public static func appCLIPaths(home: String = Paths.home) -> [String] {
        ["/Applications/AI Barrier.app/Contents/MacOS/ai-barrier",
         home + "/Applications/AI Barrier.app/Contents/MacOS/ai-barrier"]
    }

    /// Ask a copy of the CLI what it is. Nil when it cannot be run or says nothing useful.
    public static func cliVersion(of binary: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["version"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              text.range(of: "^[0-9]+(\\.[0-9]+)*(-[0-9A-Za-z.-]+)?$", options: .regularExpression) != nil else { return nil }
        return text
    }

    /// The CLI on PATH and the CLI inside an installed app are two separate installs (formula and
    /// cask). Report both, and say so loudly when they disagree — `doctor` never repairs either.
    public static func cliVersionChecks(path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                                        appPaths: [String] = Doctor.appCLIPaths(),
                                        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) },
                                        version: (String) -> String? = Doctor.cliVersion(of:)) -> [Check] {
        var out: [Check] = []
        let onPath = firstOnPath("ai-barrier", path: path, isExecutable: isExecutable)
        let pathVersion = onPath.flatMap(version)
        if let onPath {
            out.append(Check(pathVersion == nil ? .warn : .info, "cli on PATH",
                             "\(onPath) (\(pathVersion ?? "version unavailable"))"))
        } else {
            out.append(Check(.warn, "cli on PATH", "no ai-barrier on PATH; `brew install IanQiu979/tap/ai-barrier`"))
        }

        guard let appBinary = appPaths.first(where: isExecutable) else {
            out.append(Check(.info, "app-bundled cli", "no AI Barrier app installed"))
            return out
        }
        let appVersion = version(appBinary)
        out.append(Check(appVersion == nil ? .warn : .info, "app-bundled cli",
                         "\(appBinary) (\(appVersion ?? "version unavailable"))"))
        guard let pathVersion, let appVersion else { return out }
        if pathVersion == appVersion {
            out.append(Check(.pass, "cli versions agree", "both installs are \(pathVersion)"))
        } else {
            out.append(Check(.warn, "cli versions differ",
                             "PATH \(pathVersion) (\(onPath ?? "?")) vs app \(appVersion) (\(appBinary)); update whichever is behind — `brew upgrade ai-barrier` / `brew upgrade --cask ai-barrier`. Doctor changes neither."))
        }
        return out
    }

    /// Shim checks: the shim dir must be on PATH, and for every shimmed command the shim must be
    /// what PATH resolves first — a real `cursor` earlier on PATH silently bypasses the barrier.
    public static func shimChecks(config: Config, shimDir: String = Paths.shimDir,
                                  path: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
                                  installed: (ToolSpec) -> Bool = { $0.isInstalled }) -> [Check] {
        var out: [Check] = []
        let dirs = path.split(separator: ":").map(String.init)
        let onPath = dirs.contains { Paths.realpath($0) == Paths.realpath(shimDir) }
        let targets = Installers.shimTargets(config: config, installed: installed)
        if !onPath {
            out.append(Check(targets.make.isEmpty ? .warn : .fail, "shim dir on PATH", "\(shimDir) is not on PATH; add `export PATH=\"\(shimDir):$PATH\"` to ~/.zshrc"))
        } else if let first = dirs.first, Paths.realpath(first) != Paths.realpath(shimDir) {
            out.append(Check(.warn, "shim dir on PATH", "\(shimDir) is on PATH but not first (\(first) is); anything earlier that ships the same command wins"))
        } else {
            out.append(Check(.pass, "shim dir on PATH", "\(shimDir) is first on PATH"))
        }
        var missing: [String] = []
        for (t, cmd) in targets.make {
            let shim = shimDir + "/" + cmd
            guard Paths.exists(shim) else { missing.append("\(cmd) (\(t.id))"); continue }
            guard onPath else { continue }
            let resolved = firstOnPath(cmd, path: path) ?? "nothing"
            if Paths.realpath(resolved) == Paths.realpath(shim) {
                out.append(Check(.pass, "shim wins: \(cmd)", "PATH resolves \(cmd) to the shim"))
            } else {
                out.append(Check(.fail, "shim wins: \(cmd)", "PATH resolves \(cmd) to \(resolved), before the shim; move \(shimDir) first on PATH"))
            }
        }
        if !missing.isEmpty {
            out.append(Check(.fail, "installed but not shimmed", missing.joined(separator: ", ") + " — run `ai-barrier shim install`"))
        } else if !targets.make.isEmpty {
            out.append(Check(.pass, "installed but not shimmed", "none; every installed CLI tool has its shim"))
        }
        if !targets.skipped.isEmpty { out.append(Check(.info, "not installed on this Mac", targets.skipped.joined(separator: ", "))) }
        return out
    }

    /// Everything about the root install: files, ownership, launchd state, notify agent, and
    /// leftovers of the per-user watcher that would fight the daemon.
    public static func systemChecks(layout: SystemLayout, account: Account, config: Config?) -> [Check] {
        var out: [Check] = []
        guard layout.isInstalled else {
            out.append(Check(.info, "system install", "not installed; the watcher (if any) runs as you and a same-user process can stop it. `sudo ai-barrier install --system` hardens it"))
            let ua = Installers.launchAgentPath(dir: account.home + "/Library/LaunchAgents")
            if Paths.exists(ua) {
                let st = Installers.watchAgentStatus(uid: account.uid)
                out.append(Check(.info, "per-user watcher", st.pid.map { "running (pid \($0)) via \(ua)" } ?? (st.loaded ? "loaded, not running" : "installed, not loaded")))
            }
            return out
        }
        out.append(Check(.pass, "system install", "\(layout.daemonPlistPath)\(layout.isHarness ? " (harness root \(layout.root))" : "")"))
        out.append(ownership(layout.daemonPlistPath, wantMode: 0o644))
        out.append(ownership(layout.binaryPath, wantMode: 0o755))
        out.append(ownership(layout.configPath, wantMode: 0o644))
        out.append(ownership(layout.stateDir, wantMode: 0o755))
        if Paths.exists(layout.lockStatePath) { out.append(ownership(layout.lockStatePath, wantMode: 0o644)) }
        let st = SystemInstall.daemonStatus(layout: layout)
        if let pid = st.pid {
            out.append(Check(.pass, "daemon", "running as root (pid \(pid), system/\(layout.daemonLabel)); only root can stop it"))
        } else if st.loaded {
            out.append(Check(.fail, "daemon", "loaded but not running (last exit \(st.lastExit.map(String.init) ?? "?")); tail: " + Installers.watchLogTail(2, path: layout.watchLogPath).joined(separator: " | ")))
        } else {
            out.append(Check(.fail, "daemon", "not loaded in the system domain; `sudo ai-barrier install --system` again"))
        }
        if let data = FileManager.default.contents(atPath: layout.configPath), let sys = try? Config.decode(data) {
            let locked = Set(FolderLock.states(path: layout.lockStatePath).map(\.folder))
            for item in sys.folders {
                let folder = item.folder
                let label = sys.folders.count == 1 ? "protected folder" : "protected folder (\(item.name))"
                if !Paths.isDirectory(folder) { out.append(Check(.fail, label, "missing: \(folder)")) }
                else if let o = Paths.owner(of: folder), let m = Paths.mode(of: folder) {
                    if locked.contains(folder) {
                    let ok = o.uid == 0 && m == 0
                        out.append(Check(ok ? .pass : .fail, label, ok ? "\(folder) locked by the daemon (root-owned, mode 000): only root can chmod it" : "\(folder) is recorded as locked but is uid \(o.uid) mode \(String(format: "%03o", m))"))
                    } else {
                        out.append(Check(.pass, label, String(format: "%@ (uid %d, mode %03o, not locked)", folder, o.uid, m)))
                    }
                }
            }
            if let user = config, user.resolvingHome(account.home) != sys {
                out.append(Check(.warn, "config drift", "your folder, vault, watcher, tool, or agent-user policy differs from the daemon; `sudo ai-barrier install --system` re-copies yours"))
            }
        } else {
            out.append(Check(.fail, "daemon config", "cannot read/parse \(layout.configPath)"))
        }
        let np = layout.notifyPlistPath(home: account.home)
        if !Paths.exists(np) {
            out.append(Check(.warn, "notify agent", "not installed (\(np)); banners from the daemon will not reach Notification Center"))
        } else {
            let ns = SystemInstall.notifyStatus(layout: layout, uid: account.uid)
            out.append(Check(ns.pid != nil ? .pass : .warn, "notify agent", ns.pid.map { "running (pid \($0)) — posts the daemon's banners in your session" } ?? "installed but not running; `launchctl bootstrap gui/\(account.uid) \(np)`"))
        }
        let ua = Installers.launchAgentPath(dir: account.home + "/Library/LaunchAgents")
        if Paths.exists(ua) || Installers.watchAgentStatus(uid: account.uid).loaded {
            out.append(Check(.warn, "per-user watcher", "\(ua) still present alongside the daemon; two watchers fight over the lock — `ai-barrier autostart remove`"))
        }
        out.append(Check(.info, "events", layout.eventLogPath))
        return out
    }

    public static func launcherChecks(config: Config, dir: String = Installers.launchersDir(),
                                      systemDaemonInstalled: Bool = false,
                                      identity: (String) -> Installers.LauncherIdentity
                                          = { Installers.launcherIdentity(ofExecutable: $0) },
                                      barrierReachable: (String) -> Bool
                                          = { LauncherInvocation(barrier: $0, toolId: "").resolvedBarrier() != nil }) -> [Check] {
        var out: [Check] = []
        // Only the takeover wrapper, and only when it wears our plist keys and cannot be proven
        // ours: either its executable is no longer the helper, or something is impersonating it. It
        // sits inside the real app's bundle name, so the matcher — which does not trust it — reads
        // its launches as the tool running loose; say why before the watcher does. The Dock
        // launcher's executable matches no catalog `pathPattern` and `execve`s away immediately, so
        // an unprovable one (a wrapper installed before this release wrote install records, say)
        // costs nothing and must not be nagged about. An ordinary app installed at the same path
        // (`~/Applications/Zed.app`) is `.foreign` and none of the barrier's business.
        let unverified = config.tools.filter { tool in
            let bundle = Installers.takeoverLauncherPath(for: tool, dir: dir)
            return Paths.exists(bundle) && identity(bundle + "/Contents/MacOS/launch") == .unverified
        }.map { $0.id }
        if !unverified.isEmpty {
            out.append(Check(.warn, "launcher wrapper identity",
                             "\(unverified.joined(separator: ", ")): a bundle at the takeover wrapper path claims to be an AI Barrier launcher "
                                + "but cannot be proven one, so the watcher treats its launches as the tool running outside the barrier — "
                                + "reinstall with `ai-barrier launcher install --takeover`, or remove the bundle if you did not install it"))
        }
        // A wrapper whose `ai-barrier` it cannot find opens nothing, and for a taken-over app there
        // is no other way left to open it by name: `lsregister -u` removed the original. The helper
        // looks past its recorded path, so this fires only when nothing resolves at all.
        let unreachable = config.tools.filter { tool in
            [Installers.takeoverLauncherPath(for: tool, dir: dir), Installers.launcherPath(for: tool, dir: dir)]
                .contains { bundle in
                    guard Paths.exists(bundle),
                          let info = Installers.appInfo(bundle),
                          let recorded = info[Installers.launcherBarrierPathKey] as? String else { return false }
                    return !barrierReachable(recorded)
                }
        }.map { $0.id }
        if !unreachable.isEmpty {
            out.append(Check(.fail, "launcher can reach ai-barrier",
                             "\(unreachable.joined(separator: ", ")): the wrapper's ai-barrier is gone and no install location has one "
                                + "(an upgrade can move it), so opening the app by name does nothing — "
                                + "reinstall with `ai-barrier launcher install [--takeover]`"))
        }
        let missing = config.tools.filter {
            $0.mode != .off && $0.appPath != nil && $0.isInstalled
                && !Paths.exists(Installers.launcherPath(for: $0, dir: dir))
                && !Installers.isTakeover(tool: $0, dir: dir)
        }.map { $0.id }
        if !missing.isEmpty {
            out.append(Check(.info, "GUI tools without a Dock launcher", missing.joined(separator: ", ") + " — `ai-barrier launcher install`"))
        }
        // The root daemon replaces the per-user watcher, and its lsregister calls would land in
        // root's registration database, so nothing reasserts these takeovers after an app update.
        let takenOver = config.tools.filter { $0.appPath != nil && Installers.isTakeover(tool: $0, dir: dir) }.map { $0.id }
        if systemDaemonInstalled, !takenOver.isEmpty {
            out.append(Check(.warn, "takeover update repair", "\(takenOver.joined(separator: ", ")): \(Installers.systemModeReconcileLimitation)"))
        }
        return out
    }

    /// A `closed-until-human` folder: image and key present, the key wrapped to the owner key (not
    /// the M2 Touch ID wrap), backups excluded, and the pieces placed where iCloud and TCC do the
    /// right thing.
    public static func vaultChecks(config: Config, home: String = Paths.home,
                                   ownerKeyExists: Bool = VaultStore().hasOwnerKey,
                                   mounted: (String) -> Bool = Vault.isMounted,
                                   session: (String) -> VaultSession? = Vault.session(for:),
                                   tmExcluded: (String) -> Bool = Vault.isExcludedFromTimeMachine) -> [Check] {
        let vaultFolders = config.folders.filter { $0.isVault && $0.vault != nil }
        guard !vaultFolders.isEmpty else { return [] }
        var out: [Check] = []
        if !ownerKeyExists { out.append(Check(.fail, "owner key", "no owner key exists; folder vaults cannot be opened until `ai-barrier vault key create` (then `vault rewrap` each one)")) }
        let legacy = Set(VaultStore.legacyFolderVaults(config: config).map(\.folder))
        for item in vaultFolders {
        let v = item.vault!
        let suffix = vaultFolders.count == 1 ? "" : " (\(item.name))"
        let named = { (base: String) in base + suffix }
        let image = v.imagePath
        out.append(Paths.isDirectory(image) ? Check(.pass, named("vault image"), image) : Check(.fail, named("vault image"), "missing: \(image)"))
        if Paths.isDirectory(image) {
            out.append(tmExcluded(image) ? Check(.pass, named("vault backups"), "image excluded from Time Machine (back it up by copying the bundle while closed)")
                                         : Check(.warn, named("vault backups"), "image is NOT excluded from Time Machine: `tmutil addexclusion \(image)` (or accept ciphertext bands in backups)"))
        }
        if legacy.contains(item.folder) {
            out.append(Check(.fail, named("vault key"), "\(v.keyPath) is the M2 Touch ID wrap; `ai-barrier vault rewrap --folder \(item.name)` with its recovery key once"))
        } else if let key = try? VaultKey.load(v.keyPath) {
            out.append(Check(.pass, named("vault key"), "\(v.keyPath) (wrapped to the owner key, \(key.createdAt))"))
        } else {
            out.append(Check(.fail, named("vault key"), "missing or unreadable: \(v.keyPath); `vault rewrap` with the recovery key"))
        }
        let real = Paths.realpath(image); let rhome = Paths.realpath(home)
        for d in ["/Documents", "/Desktop", "/Library/Mobile Documents"] where Paths.isInside(real, folder: rhome + d) {
            out.append(Check(.warn, named("vault image location"), "under ~\(d): iCloud Drive's Desktop & Documents sync would upload the bands; move it under ~/Library/Application Support"))
        }
        let folder = item.folder
        if Paths.isInside(Paths.realpath(folder), folder: rhome + "/Documents") {
            out.append(Check(.info, named("vault mount point"), "under ~/Documents: Dock-launched GUI apps also need TCC consent for it (a mounted image alone is not a TCC removable volume)"))
        }
        if mounted(folder) {
            if let s = session(folder) {
                out.append(s.expired() ? Check(.warn, named("vault state"), "open, but the window ended at \(s.closesAt!); is the watcher/auto-closer running? `ai-barrier vault close`")
                                       : Check(.info, named("vault state"), "open" + (s.closesAt.map { " until \($0)" } ?? " until closed")))
            } else {
                out.append(Check(.warn, named("vault state"), "mounted but no open session recorded (mounted by hand?); `ai-barrier vault close` ejects it"))
            }
        } else {
            out.append(Check(.info, named("vault state"), "closed (unmounted)"))
            let stray = Vault.strayEntries(in: folder)
            if !stray.isEmpty {
                out.append(Check(.fail, named("vault mount point"), "\(folder) is not empty while the vault is closed: \(stray.count) plaintext entries would be hidden under the mount (move them out or `vault migrate` them)"))
            } else if let m = Paths.mode(of: folder), m != Vault.sealedMode {
                out.append(Check(.warn, named("vault mount point"), String(format: "%@ is mode %03o while closed; `chmod 000` it so nothing is saved there by mistake", folder, m)))
            }
        }
        }
        return out
    }

    /// M3: the agent user exists and is what `user create` makes (standard, hidden, marked), the
    /// sudoers rule lets the captain start every shimmed tool as it, the protected folder is sealed
    /// against it, every granted directory still carries its ACE, and what the agent could read in
    /// the captain's home is spelled out.
    public static func agentUserChecks(config: Config, account: Account, grants: Grants?,
                                       installed: (ToolSpec) -> Bool = { $0.isInstalled }) -> [Check] {
        guard let au = config.agentUser else { return [] }
        var out: [Check] = []
        guard let agent = AgentUser.lookup(au.name) else {
            out.append(Check(.fail, "agent user", "\(au.name) does not exist; `sudo ai-barrier user create` (or drop `agentUser` from the config)"))
            return out
        }
        out.append(Check(.pass, "agent user", "\(au.name) (uid \(agent.uid), home \(agent.home))"))
        if AgentUser.isAdmin(au.name) { out.append(Check(.fail, "agent user is standard", "\(au.name) is in the admin group; it could sudo its way to the folder")) }
        else { out.append(Check(.pass, "agent user is standard", "not in the admin group")) }
        out.append(AgentUser.isHidden(au.name) ? Check(.pass, "agent user hidden", "not shown at the login window")
                                                : Check(.warn, "agent user hidden", "IsHidden is not set; `sudo dscl . -create /Users/\(au.name) IsHidden 1`"))
        if !Paths.isDirectory(agent.home) { out.append(Check(.fail, "agent home", "missing: \(agent.home)")) }
        let shimDirs = [Paths.shimDir, Paths.stateDir(home: account.home) + "/bin"]
        let cmds = Sudoers.commands(config: config, skippingShimDirs: shimDirs, installed: installed)
        if cmds.isEmpty {
            out.append(Check(.warn, "sudoers", "no shimmed tool is installed, nothing to allow"))
        } else {
            for c in cmds {
                let r = AgentUser.sudoPermits(agent: au.name, command: c, asUser: account.name)
                out.append(r.ok ? Check(.pass, "sudoers: \((c as NSString).lastPathComponent)", "\(account.name) may run \(c) as \(au.name) without a password")
                                : Check(.fail, "sudoers: \((c as NSString).lastPathComponent)", "not permitted (\(r.detail.isEmpty ? "no rule" : r.detail)); `sudo ai-barrier user sudoers`"))
            }
        }
        let groups = ACL.groups(of: agent)
        for item in config.folders {
        let folder = item.folder
        let suffix = config.folders.count == 1 ? "" : " (\(item.name))"
        if item.isVault {
            if Vault.isMounted(folder) {
                out.append(ACL.canRead(folder, account: agent, groups: groups)
                           ? Check(.fail, "vault sealed against agent" + suffix, "the mounted vault at \(folder) is readable by \(au.name); `chmod 700 \(folder)` while it is open")
                           : Check(.pass, "vault sealed against agent" + suffix, "mounted volume is not readable by \(au.name)"))
            } else {
                out.append(Check(.pass, "vault sealed against agent" + suffix, "closed; nothing mounted to read"))
            }
        } else if Paths.isDirectory(folder) {
            out.append(ACL.canRead(folder, account: agent, groups: groups) || ACL.canTraverse(folder, account: agent, groups: groups)
                       ? Check(.fail, "folder sealed against agent" + suffix, "\(folder) is reachable by \(au.name) (mode \(String(format: "%03o", Paths.mode(of: folder) ?? 0)) or an ACE); `chmod 700 \(folder)`")
                       : Check(.pass, "folder sealed against agent" + suffix, "\(folder) mode \(String(format: "%03o", Paths.mode(of: folder) ?? 0)): \(au.name) is denied by construction"))
        }
        }
        if let g = grants, g.user == au.name {
            for d in g.dirs {
                if !Paths.isDirectory(d) { out.append(Check(.warn, "grant", "\(d) no longer exists; `ai-barrier revoke \(d)` forgets it")) }
                else if !ACL.hasFullGrant(d, user: au.name) { out.append(Check(.fail, "grant", "\(d) lost its ACE for \(au.name); `ai-barrier grant \(d)` again")) }
                else {
                    let blocked = ACL.blockedAncestors(of: d, account: agent)
                    out.append(blocked.isEmpty ? Check(.pass, "grant", d)
                                               : Check(.fail, "grant", "\(d) is granted but \(au.name) cannot traverse \(blocked.joined(separator: ", ")); `chmod +a \"\(au.name) allow search\" <dir>`"))
                }
            }
            if g.dirs.isEmpty { out.append(Check(.info, "grants", "none; `ai-barrier grant <project-dir>` before running an agent there")) }
        } else {
            out.append(Check(.info, "grants", "none recorded; `ai-barrier grant <project-dir>` before running an agent there"))
        }
        let exposed = HomeExposure.scan(home: account.home, agent: agent)
        if HomeExposure.homeOpen(home: account.home, agent: agent) {
            let names = exposed.map { $0.name }
            out.append(Check(.info, "home visible to agent", names.isEmpty ? "nothing at the top level" : "\(names.count) top-level entries readable or traversable by \(au.name) (staff-readable): " + names.prefix(12).joined(separator: ", ") + (names.count > 12 ? ", …" : "")))
        } else {
            out.append(Check(.info, "home visible to agent", "\(account.home) is closed to \(au.name); granted projects outside it work, ones inside need a traverse ACE"))
        }
        return out
    }

    /// Spotlight is a discoverability boundary, not an access boundary. Screen Time's documented
    /// controls disable intelligence features, but they neither unmount nor make a folder unreadable.
    public static func spotlightAndIntelligenceChecks(
        config: Config,
        isMounted: (String) -> Bool = Vault.isMounted
    ) -> [Check] {
        var out: [Check] = []
        for item in config.folders {
            let name = "Spotlight (\(item.name))"
            if item.isVault && !isMounted(item.folder) {
                out.append(Check(.pass, name, "vault is unmounted; no plaintext volume exists for Spotlight to index (primary boundary)"))
            } else if !Paths.isDirectory(item.folder) {
                // The watcher tolerates and skips a configured folder whose volume is not mounted;
                // doctor must not fail on it and prescribe a repair that cannot run.
                out.append(Check(.info, name, "\(item.folder) is not present right now (unmounted volume?); its indexing exclusion will be checked when it returns"))
            } else if SpotlightProtection.isApplied(to: item) {
                let mechanism = item.indexing == .noIndexSuffix ? ".noindex suffix" : ".metadata_never_index marker"
                out.append(Check(.pass, name, "\(mechanism) is present; this prevents indexing, not direct file access"))
            } else if item.isVault {
                // `spotlight apply` refuses a mounted vault, and a closed one is a sealed mode-000
                // mount point, so there is no repair to prescribe. The vault's own boundary — being
                // unmounted, with no plaintext volume to index — is the one that matters here.
                out.append(Check(.warn, name, "the mounted vault has no \(SpotlightProtection.marker) marker. It cannot be added while the vault is open, and its mount point is sealed while closed; the real boundary is that a closed vault has no plaintext volume to index."))
            } else {
                let repair = item.indexing == .noIndexSuffix
                    ? "run `ai-barrier spotlight apply --folder \(item.folder) --noindex`"
                    : "run `ai-barrier spotlight apply --folder \(item.folder)`"
                out.append(Check(.fail, name, "indexing exclusion is missing; \(repair)"))
            }
        }
        out.append(Check(.info, "Apple Intelligence / Screen Time",
                         "Content & Privacy › Intelligence & Siri provides feature gates for Writing Tools, Image Creation, and Intelligence Extensions, not a folder boundary; Apple exposes no supported CLI proof that every consumer enforced them. Use this as defense in depth, not instead of an unmounted vault and Spotlight exclusion."))
        return out
    }

    /// The login user named in the installed daemon's argv, which is what decides where a root
    /// watcher writes the captain's artefacts. A plist written before `--user` existed has none.
    static func daemonCaptain(layout: SystemLayout, contents: (String) -> Data?) -> String? {
        guard let data = contents(layout.daemonPlistPath),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let arguments = plist["ProgramArguments"] as? [String],
              let flag = arguments.firstIndex(of: "--user"), flag + 1 < arguments.count else { return nil }
        return arguments[flag + 1]
    }

    /// The browser boundary spans two processes with different environments: something writes the
    /// hash manifest, and Chrome launches the native messaging host with no environment at all. If
    /// those two resolve different files the extension blocks nothing while every other status
    /// output looks healthy — so this check resolves both the way each side really resolves it and
    /// compares them, rather than settling for "a file exists somewhere".
    public static func browserChecks(layout: SystemLayout, account: Account,
                                     exists: (String) -> Bool = Paths.exists,
                                     isReadable: (String) -> Bool = { access($0, R_OK) == 0 },
                                     contents: @escaping (String) -> Data? = { FileManager.default.contents(atPath: $0) },
                                     lookup: (String) -> Account? = Account.lookup(name:),
                                     config: Config? = nil,
                                     now: () -> Date = Date.init) -> [Check] {
        var out: [Check] = []
        let name = "browser manifest"
        let host = BrowserNativeHost.manifestPath(home: account.home)
        let installed = BrowserNativeHost.installedManifestPath(home: account.home, contents: contents)
        let hostReads = installed ?? Paths.stateDir(home: account.home) + "/browser-manifest.json"
        // A retirement record makes the native host answer "retired", which clears the extension's
        // durable state and stops every upload being classified. While the host is still
        // registered that is upload blocking silently switched off, not a healthy install.
        let retirementPath = (hostReads as NSString).deletingLastPathComponent + "/browser-retired.json"
        if let retirement = contents(retirementPath).flatMap({ try? JSONDecoder().decode(BrowserRetirement.self, from: $0) }) {
            let advice = "Run `ai-barrier browser install --extension <BrowserExtension>` to cancel it, or `ai-barrier browser uninstall` to finish removing the host."
            if !exists(host) {
                out.append(Check(.info, "browser retirement", "AI Barrier's browser boundary was retired (\(retirement.retiredAt)); `ai-barrier browser install --extension <BrowserExtension>` turns it back on"))
            } else if now().timeIntervalSince(retirement.retiredAt) > abandonedRetirementAfter {
                out.append(Check(.fail, "browser retirement", "\(retirementPath) has told the extension AI Barrier was uninstalled since \(retirement.retiredAt) and the native host is still registered, so nothing is being blocked. \(advice)"))
            } else {
                out.append(Check(.warn, "browser retirement", "a retirement announced \(retirement.retiredAt) is in progress, so the extension is not blocking uploads. \(advice)"))
            }
        }
        if let installed {
            out.append(Check(.pass, "browser native host", "\(host) (reads \(installed))"))
        } else {
            out.append(Check(.info, "browser native host",
                             "not registered with Chrome; `ai-barrier browser install --extension <BrowserExtension>` as \(account.name)"))
        }

        let writerWrites: String
        let writer: String
        if layout.isInstalled {
            if let captain = daemonCaptain(layout: layout, contents: contents),
               let resolved = lookup(captain) {
                writerWrites = Paths.browserManifestPath(home: resolved.home)
                writer = "the root daemon (--user \(captain))"
            } else {
                writerWrites = layout.stateDir + "/browser-manifest.json"
                writer = "the root daemon, whose plist names no --user (it predates this) so it writes its own state dir"
            }
        } else {
            writerWrites = BrowserNativeHost.resolvedStateDir(home: account.home) + "/browser-manifest.json"
            writer = "the watcher"
        }

        if Paths.realpath(writerWrites) != Paths.realpath(hostReads) {
            out.append(Check(.fail, name, "\(writer) writes \(writerWrites), but Chrome's native messaging host reads \(hostReads) — the browser upload boundary is not being updated. \(layout.isInstalled ? "Re-run `sudo ai-barrier install --system`" : "Re-run `ai-barrier browser install --extension <BrowserExtension>`") so both agree."))
        } else if !exists(hostReads) {
            out.append(Check(.info, name, "no protected hashes recorded yet at \(hostReads); run `ai-barrier browser refresh`"))
        } else if !isReadable(hostReads) {
            out.append(Check(.fail, name, "\(hostReads) is not readable by \(account.name), so Chrome's native messaging host cannot answer with the blocked hashes"))
        } else {
            out.append(Check(.pass, name, "\(writer) writes and the native host reads \(hostReads)"))
            // A folder with no entry at all was never successfully scanned. That is not the same as
            // a folder with nothing in it, and only the former means those files are unprotected.
            if let config,
               let manifest = contents(hostReads).flatMap({ try? JSONDecoder().decode(BrowserHashManifest.self, from: $0) }) {
                let unscanned = config.folders.filter { manifest.folderHashes[BrowserProtection.folderID(for: $0.folder)] == nil }
                if !unscanned.isEmpty {
                    out.append(Check(.warn, "browser coverage", "never successfully hashed, so their contents are not blocked in the browser: \(unscanned.map(\.name).joined(separator: ", ")). Run `ai-barrier browser refresh` (a locked or unreadable folder must be readable first)."))
                }
            }
        }
        return out
    }

    /// After this long an unfinished retirement is an abandoned one, not a teardown in progress.
    static let abandonedRetirementAfter: TimeInterval = 7 * 24 * 60 * 60

    /// The M8 item store: the registry decodes, the owner key exists, every item's image is where
    /// the registry says, every open session is still mounted, nothing unregistered sits among the
    /// images, and the store secret's owner-wrapped copy exists. The keychain itself is not read:
    /// a read from a binary the item does not yet trust prompts, and `doctor` must stay silent.
    public static func vaultStoreChecks(store: VaultStore, now: Date = Date()) -> [Check] {
        guard VaultStore.storeExists(dir: store.dir) else { return [] }
        var out: [Check] = []
        if let missing = store.missingRegistryTampering {
            out.append(Check(.fail, "vault registry", missing))
            return out
        }
        if store.registryCorrupt {
            out.append(Check(.fail, "vault registry", "\(store.registryPath) does not decode; nothing is overwritten — restore it from a backup"))
            return out
        }
        let r = store.registry()
        out.append(r.ownerKey != nil ? Check(.pass, "owner key", "created \(r.ownerKey!.createdAt); never stored, shown only when typed")
                                     : Check(.fail, "owner key", "the vault registry has no owner key; `ai-barrier vault key create`"))
        out.append(r.storeSecretWrapped != nil ? Check(.pass, "vault store secret", "keychain item \(SystemKeychain.service), repairable with the owner key")
                                               : Check(.warn, "vault store secret", "no owner-wrapped copy in the registry; a lost keychain item cannot be repaired"))
        var open = 0
        for item in r.items {
            if !Paths.isDirectory(item.image) { out.append(Check(.fail, "vault item \(item.name)", "image missing at \(item.image)")) }
            if r.secrets[item.id] == nil { out.append(Check(.fail, "vault item \(item.name)", "no wrapped password in the registry")) }
            if let s = item.session {
                open += 1
                if !store.images.isMounted(s.mountpoint) {
                    out.append(Check(.warn, "vault item \(item.name)", "recorded open at \(s.mountpoint) but nothing is mounted there; the next poll closes the session"))
                } else if s.idle(at: now) {
                    out.append(Check(.warn, "vault item \(item.name)", "open past its idle window (\(s.idleMinutes) min); is the watcher running? `ai-barrier vault seal \(item.name)`"))
                }
            }
            if let tl = item.policy.timeLock, tl.firedAt == nil, now >= tl.opensAt {
                out.append(Check(.info, "vault item \(item.name)", "time-lock date passed at \(VaultStore.clock(tl.opensAt)) and nothing has noticed yet; the next poll or open records it"))
            }
        }
        let known = Set(r.items.map { ($0.image as NSString).lastPathComponent })
        for e in (try? FileManager.default.contentsOfDirectory(atPath: store.itemsDir)) ?? [] where e != ".DS_Store" && !known.contains(e) {
            out.append(Check(.fail, "vault store", "unregistered entry among the images: \(store.itemsDir)/\(e)"))
        }
        let summary = "\(r.items.count) item\(r.items.count == 1 ? "" : "s"), \(open) open, \(r.items.filter { $0.isTimeLocked(at: now) }.count) time-locked"
        out.append(Check(.info, "vault store", "\(store.dir): \(summary)"))
        return out
    }

    /// M8.5: the vault agent's install state and last run, pure so tests drive every verdict.
    /// The agent is the only thing that fires a time-lock or reseals an idle item while the app
    /// and the watcher are both closed, so a store without one is a warning, never silence.
    public static func vaultAgentChecks(plistPath: String, plistExists: Bool, agent: Installers.AgentStatus,
                                        status: VaultAgent.Status?, storeExists: Bool, label: String, now: Date = Date(),
                                        logTail: [String] = []) -> [Check] {
        let name = "vault agent"
        guard plistExists else {
            return [storeExists
                ? Check(.warn, name, "not installed; time-locks fire and idle items reseal only while the app or the watcher runs — `ai-barrier vault agent install`")
                : Check(.info, name, "not installed (no vault store yet; `ai-barrier vault agent install` at any time)")]
        }
        guard agent.loaded else {
            return [Check(.warn, name, "installed at \(plistPath) but not loaded; `ai-barrier vault agent start`")]
        }
        guard let pid = agent.pid else {
            let tail = logTail.isEmpty ? "" : "; tail: " + logTail.joined(separator: " | ")
            return [Check(.warn, name, "loaded (\(label)) but not running (last exit \(agent.lastExit.map(String.init) ?? "?"))\(tail); `ai-barrier vault agent start`")]
        }
        guard let st = status else {
            return [Check(.warn, name, "running (pid \(pid)) but it has not recorded a pass yet")]
        }
        let last = "last run \(VaultStore.clock(st.lastRunAt)) (\(st.lastReason)); next look \(VaultStore.clock(st.nextWakeAt))"
        if now.timeIntervalSince(st.nextWakeAt) > 120 {
            return [Check(.warn, name, "running (pid \(pid)) but its \(last) is \(Int(now.timeIntervalSince(st.nextWakeAt) / 60)) min overdue; `ai-barrier vault agent start` restarts it")]
        }
        let next = st.nextDeadline.map { "; next deadline \(VaultStore.clock($0))" } ?? ""
        return [Check(.pass, name, "running (pid \(pid), \(label), ai-barrier \(st.version)); \(last)\(next); \(st.open) open")]
    }

    public static func vaultAgentChecks(layout: SystemLayout, account: Account, now: Date = Date()) -> [Check] {
        let plist = layout.vaultAgentPlistPath(home: account.home)
        let stateDir = Paths.stateDir(home: account.home)
        return vaultAgentChecks(plistPath: plist, plistExists: Paths.exists(plist),
                                agent: Installers.vaultAgentStatus(layout: layout, uid: account.uid),
                                status: VaultAgent.Status.load(path: Paths.vaultAgentStatusPath(stateDir: stateDir)),
                                storeExists: VaultStore.storeExists(dir: Paths.vaultDir(home: account.home)),
                                label: layout.vaultAgentLabel, now: now,
                                logTail: Installers.watchLogTail(2, path: layout.vaultAgentLogPath(home: account.home)))
    }

    public static func run(config: Config?, layout: SystemLayout, account: Account) -> [Check] {
        var out = systemChecks(layout: layout, account: account, config: config)
        out += vaultStoreChecks(store: VaultStore(dir: Paths.vaultDir(home: account.home)))
        out += vaultAgentChecks(layout: layout, account: account)
        if let c = config {
            if c.folders.isEmpty {
                out.append(Check(.info, "protected folders", "none configured; the watcher guards only the vault store. `ai-barrier init --folder <path>` (or `vault move-out`) adds one"))
            }
            out += spotlightAndIntelligenceChecks(config: c)
            out += vaultChecks(config: c, ownerKeyExists: VaultStore(dir: Paths.vaultDir(home: account.home)).hasOwnerKey)
            out += agentUserChecks(config: c, account: account, grants: Grants.load(path: Grants.path(stateDir: Paths.stateDir(home: account.home))))
            out += shimChecks(config: c)
            out += launcherChecks(config: c, dir: Installers.launchersDir(home: account.home),
                                  systemDaemonInstalled: layout.isInstalled,
                                  identity: { Installers.launcherIdentity(ofExecutable: $0, stateDir: Paths.stateDir(home: account.home)) },
                                  barrierReachable: { LauncherInvocation(barrier: $0, toolId: "").resolvedBarrier(home: account.home) != nil })
            out += browserChecks(layout: layout, account: account, config: c)
        } else {
            out.append(Check(.warn, "config", "no user config; `ai-barrier init --folder <path>`"))
        }
        out += cliVersionChecks()
        return out
    }
}
