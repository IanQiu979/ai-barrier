import Foundation
import Security

/// M3, "the AI user": AI agent CLIs run as a separate standard macOS user (`ai`), so a protected
/// folder that is `chmod 700` and owned by the captain is unreadable to them **by construction**:
/// no watcher, no catalog entry, no sandbox involved. POSIX principals are users, and ACLs can
/// name a user (docs/FINDINGS.md §1 is why they cannot name a process), so the agent user is
/// given exactly the project directories it should work in with `ai-barrier grant`.
///
/// Pieces, and where each lives:
///   * the user itself: `sysadminctl -addUser` (root), hidden from the login window, random
///     discarded password, primary group staff, shell /bin/zsh (agents spawn `$SHELL`)
///   * `/etc/sudoers.d/ai-barrier-<name>`: the captain may run the catalogued agent binaries as
///     the agent user without a password, nothing else (`Sudoers`)
///   * `~/.ai-barrier/grants.json`: which directories were granted, so `revoke --all` and
///     `user remove` can undo them (`Grants`)
///   * ACL entries on granted trees (`ACL`): one for the agent (read/write everything, inherited
///     by what it creates) and one for the captain (so files the agent creates stay editable by
///     the captain, whose POSIX bits on an `ai`-owned 644 file would otherwise say read-only)
///   * a mirror of the captain's tool config (`~/.claude/settings.json`, …) into the agent's home
///     (`Mirror`), because HOME is the agent's under sudo and the captain's `~/.claude` is 700
public struct AgentUserConfig: Codable, Equatable {
    /// The macOS short name of the agent user.
    public var name: String
    /// Environment variables `run` carries across `sudo -u <name>` (sudo's `env_reset` drops
    /// everything else). Terminal and locale so TUIs render; git identity so commits made as the
    /// agent are attributed to the captain; API credentials so the agent can authenticate at all
    /// (the agent user has no keychain; see docs/FINDINGS.md §17).
    public var preserveEnv: [String]

    public static let defaultName = "ai"
    public static let defaultPreserveEnv = [
        "TERM", "COLORTERM", "LANG", "LC_ALL", "LC_CTYPE", "EDITOR", "VISUAL",
        "GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
        "ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN", "OPENAI_API_KEY", "GEMINI_API_KEY",
        "AI_BARRIER", "AI_BARRIER_USER",
    ]

    public init(name: String = defaultName, preserveEnv: [String] = defaultPreserveEnv) {
        self.name = name; self.preserveEnv = preserveEnv
    }
    enum CodingKeys: String, CodingKey { case name, preserveEnv }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? AgentUserConfig.defaultName
        preserveEnv = try c.decodeIfPresent([String].self, forKey: .preserveEnv) ?? AgentUserConfig.defaultPreserveEnv
    }

    public func validate() throws {
        let ok = name.range(of: "^[a-z_][a-z0-9_.-]{0,30}$", options: .regularExpression) != nil
        if !ok { throw BarrierError.message("agentUser.name must be a short lowercase account name: \(name)") }
        if name == "root" { throw BarrierError.message("agentUser.name cannot be root") }
        for v in preserveEnv where v.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) == nil {
            throw BarrierError.message("agentUser.preserveEnv has an invalid variable name: \(v)")
        }
    }
}

// MARK: - the account

public enum AgentUser {
    /// The `Comment` attribute stamped on the account so `user remove` never deletes an account
    /// of the same name that ai-barrier did not create.
    public static let marker = "created by ai-barrier user create"
    public static let fullName = "AI Barrier agent"

    public static func lookup(_ name: String) -> Account? { Account.lookup(name: name) }

    /// Whether `name` is a member of the `admin` group (an agent user must never be).
    public static func isAdmin(_ name: String) -> Bool {
        guard let g = getgrnam("admin"), var members = g.pointee.gr_mem else { return false }
        while let m = members.pointee {
            if String(cString: m) == name { return true }
            members += 1
        }
        return false
    }

    /// The `dscl` attribute that hides the account from the login window and Users & Groups.
    public static func isHidden(_ name: String) -> Bool {
        let r = run(["/usr/bin/dscl", ".", "-read", "/Users/\(name)", "IsHidden"])
        return r.status == 0 && r.output.contains("1")
    }

    public static func hasMarker(_ name: String) -> Bool {
        let r = run(["/usr/bin/dscl", ".", "-read", "/Users/\(name)", "Comment"])
        return r.status == 0 && r.output.contains(marker)
    }

    /// The exact commands `user create` runs, in order; pure so the shape is unit-testable. The
    /// password is random and never stored anywhere: nobody can log in as the agent, and `sudo -u`
    /// does not need it. `IsHidden` keeps it off the login window; no `-admin`, so it is a standard
    /// user in group staff (uid allocated by sysadminctl, ≥ 501).
    public static func createCommands(name: String, password: String, home: String) -> [[String]] {
        [
            ["/usr/sbin/sysadminctl", "-addUser", name, "-fullName", fullName, "-shell", "/bin/zsh", "-home", home, "-password", password],
            ["/usr/bin/dscl", ".", "-create", "/Users/\(name)", "IsHidden", "1"],
            ["/usr/bin/dscl", ".", "-create", "/Users/\(name)", "Comment", marker],
        ]
    }

    public static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }

    /// Root: create the account. Returns the resolved account.
    @discardableResult
    public static func create(name: String, report: inout SystemInstall.Report) throws -> Account {
        guard Paths.isRoot else { throw BarrierError.message("user create must run as root: sudo ai-barrier user create") }
        if lookup(name) != nil { throw BarrierError.message("user \(name) already exists; `ai-barrier user status` to inspect it, `sudo ai-barrier user remove` to delete it") }
        let home = "/Users/\(name)"
        for argv in createCommands(name: name, password: randomPassword(), home: home) {
            let r = run(argv)
            let shown = argv.contains("-password") ? Array(argv.prefix(while: { $0 != "-password" })) + ["-password", "<random>"] : argv
            guard r.status == 0 else { throw BarrierError.message("\(shown.joined(separator: " ")) failed (\(r.status)): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
        }
        guard let acct = lookup(name) else { throw BarrierError.message("sysadminctl reported success but \(name) does not resolve") }
        if !Paths.isDirectory(acct.home) {
            let r = run(["/usr/sbin/createhomedir", "-c", "-u", name])
            report.note("home     \(acct.home) created via createhomedir (\(r.status == 0 ? "ok" : r.output.trimmingCharacters(in: .whitespacesAndNewlines)))")
        }
        report.note("user     \(name) (uid \(acct.uid), gid \(acct.gid), home \(acct.home), hidden, standard, no known password)")
        return acct
    }

    /// Root: delete the account (and its home unless `keepHome`). Refuses an account without our marker.
    public static func remove(name: String, keepHome: Bool, force: Bool, report: inout SystemInstall.Report) throws {
        guard Paths.isRoot else { throw BarrierError.message("user remove must run as root: sudo ai-barrier user remove") }
        guard let acct = lookup(name) else { report.note("user     \(name) does not exist"); return }
        guard acct.uid != 0, name != "root" else { throw BarrierError.message("refusing to remove \(name)") }
        if !force && !hasMarker(name) {
            throw BarrierError.message("\(name) (uid \(acct.uid)) was not created by ai-barrier (no marker in its Comment attribute); pass --force to delete it anyway")
        }
        // Anything still running as the agent would keep files open in the home being deleted.
        _ = run(["/usr/bin/pkill", "-u", name])
        let r = run(["/usr/sbin/sysadminctl", "-deleteUser", name, keepHome ? "-keepHome" : "-secure"])
        guard r.status == 0 else { throw BarrierError.message("sysadminctl -deleteUser \(name) failed (\(r.status)): \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
        if lookup(name) != nil { throw BarrierError.message("sysadminctl reported success but \(name) still resolves") }
        report.note("user     \(name) deleted (uid \(acct.uid))" + (keepHome ? "; home kept at \(acct.home)" : Paths.exists(acct.home) ? "; home \(acct.home) still present" : "; home \(acct.home) removed"))
    }

    // MARK: sudo

    /// `sudo -n -H -u <agent> --preserve-env=… -- <real> args…`: `-n` never prompts (a missing rule
    /// is an error, not a hang), `-H` makes HOME the agent's (macOS's sudoers keeps the caller's
    /// HOME by default, which would point the tool at the captain's unreadable `~/.claude`).
    public static func sudoArgv(agent: String, real: String, args: [String], preserveEnv: [String]) -> [String] {
        var argv = ["/usr/bin/sudo", "-n", "-H", "-u", agent]
        if !preserveEnv.isEmpty { argv.append("--preserve-env=" + preserveEnv.joined(separator: ",")) }
        return argv + ["--", real] + args
    }

    /// `sudo -n -l -u <agent> <cmd>`: exit 0 iff the sudoers rule lets the caller run `cmd` as the
    /// agent right now, without running it. From root, `-U` asks on the captain's behalf.
    public static func sudoPermits(agent: String, command: String, asUser: String? = nil) -> (ok: Bool, detail: String) {
        var argv = ["/usr/bin/sudo", "-n", "-l"]
        if let u = asUser, Paths.isRoot { argv += ["-U", u] }
        argv += ["-u", agent, "--", command]
        let r = run(argv)
        return (r.status == 0, r.output.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: helpers

    @discardableResult
    public static func run(_ argv: [String], stdin: String? = nil) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: argv[0])
        p.arguments = Array(argv.dropFirst())
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        if let s = stdin {
            let inPipe = Pipe(); p.standardInput = inPipe
            do { try p.run() } catch { return (127, "\(error)") }
            inPipe.fileHandleForWriting.write(s.data(using: .utf8)!); inPipe.fileHandleForWriting.closeFile()
        } else {
            // Never let a helper (sysadminctl, sudo, dscl) sit on a prompt: no stdin means it fails fast.
            p.standardInput = FileHandle.nullDevice
            do { try p.run() } catch { return (127, "\(error)") }
        }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        return (p.terminationStatus, out)
    }
}

// MARK: - sudoers

public enum Sudoers {
    public static let dir = "/etc/sudoers.d"
    /// `/etc/sudoers.d` ignores file names containing a dot, hence the hyphen.
    public static func path(agent: String) -> String { dir + "/ai-barrier-" + agent.replacingOccurrences(of: ".", with: "-") }

    /// The rule: the captain may run exactly the listed binaries as the agent, with no password
    /// and with the environment `run` preserves (`SETENV`). Nothing here lets the agent do anything.
    public static func rule(captain: String, agent: String, commands: [String]) -> String {
        let cmds = commands.map { $0.replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: " ", with: "\\ ") }
        return """
        # AI Barrier (M3): \(captain) may start these AI agent CLIs as the `\(agent)` user without a password.
        # Written by `ai-barrier user create|sudoers`; re-run that after installing a new tool. Remove with `sudo ai-barrier user remove`.
        Cmnd_Alias AI_BARRIER_AGENTS = \(cmds.joined(separator: ", "))
        \(captain) ALL=(\(agent)) NOPASSWD:SETENV: AI_BARRIER_AGENTS

        """
    }

    /// The binaries the rule names: the real command behind every shim the config would install,
    /// looked up outside our own shim dir. Kept as the PATH entry (usually a symlink such as
    /// `~/.local/bin/claude`) rather than its target, so a tool update that repoints the symlink
    /// does not invalidate the rule.
    public static func commands(config: Config, skippingShimDirs: [String], extraDirs: [String] = [],
                                installed: (ToolSpec) -> Bool = { $0.isInstalled }) -> [String] {
        var out: [String] = []
        // "Installed" must also look in `extraDirs`: under sudo the caller's PATH may not include
        // ~/.local/bin, and a tool that is not seen as installed gets no shim and no rule.
        let present = { (t: ToolSpec) -> Bool in
            installed(t) || extraDirs.contains { d in (t.executables + t.shims).contains { FileManager.default.isExecutableFile(atPath: d + "/" + $0) } }
        }
        for (_, cmd) in Installers.shimTargets(config: config, installed: present).make {
            var found = Paths.which(cmd, skipping: skippingShimDirs)
            if found == nil { found = extraDirs.map { $0 + "/" + cmd }.first { FileManager.default.isExecutableFile(atPath: $0) } }
            if let p = found, !out.contains(p) { out.append(p) }
        }
        return out
    }

    /// Where agent CLIs usually live when the caller's PATH (under sudo, a login shell's PATH is
    /// not guaranteed) does not find them.
    public static func wellKnownBinDirs(home: String) -> [String] {
        [home + "/.local/bin", home + "/.npm-global/bin", home + "/.bun/bin", "/opt/homebrew/bin", "/usr/local/bin"]
    }

    /// `visudo -cf`: parses without installing. Works unprivileged on a readable file.
    public static func validate(_ text: String) throws {
        let tmp = NSTemporaryDirectory() + "ai-barrier-sudoers-\(getpid())"
        try text.write(toFile: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        let r = AgentUser.run(["/usr/sbin/visudo", "-cf", tmp])
        if r.status != 0 { throw BarrierError.message("sudoers rule does not parse: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
    }

    /// Root: validate, then install atomically as root:wheel 0440 (sudo refuses anything else).
    @discardableResult
    public static func install(captain: String, agent: String, commands: [String]) throws -> String {
        guard Paths.isRoot else { throw BarrierError.message("writing \(dir) needs root") }
        guard !commands.isEmpty else { throw BarrierError.message("no agent binaries to allow: none of the config's shimmed tools is installed") }
        let text = rule(captain: captain, agent: agent, commands: commands)
        try validate(text)
        let dest = path(agent: agent)
        let tmp = dest + ".tmp"
        try text.write(toFile: tmp, atomically: true, encoding: .utf8)
        guard chown(tmp, 0, 0) == 0 else { throw BarrierError.message("chown \(tmp): \(String(cString: strerror(errno)))") }
        chmod(tmp, 0o440)
        _ = try? FileManager.default.removeItem(atPath: dest)
        try FileManager.default.moveItem(atPath: tmp, toPath: dest)
        return dest
    }

    @discardableResult
    public static func remove(agent: String) throws -> Bool {
        let p = path(agent: agent)
        guard Paths.exists(p) else { return false }
        try FileManager.default.removeItem(atPath: p)
        return true
    }
}

// MARK: - ACLs

/// One entry of a macOS extended ACL, as `acl_to_text` renders it:
/// `user:<uuid>:<name>:<id>:allow[,inherited][,file_inherit][,directory_inherit]:read,write,…`.
public struct ACLEntry: Equatable {
    public var kind: String        // user | group
    public var name: String
    public var id: Int
    public var allow: Bool
    public var flags: Set<String>  // inherited, file_inherit, directory_inherit, …
    public var perms: Set<String>

    public init(kind: String, name: String, id: Int, allow: Bool, flags: Set<String>, perms: Set<String>) {
        self.kind = kind; self.name = name; self.id = id; self.allow = allow; self.flags = flags; self.perms = perms
    }

    public var inherited: Bool { flags.contains("inherited") }
    public var inheritable: Bool { flags.contains("file_inherit") || flags.contains("directory_inherit") }
}

public enum ACL {
    /// Everything a collaborator needs in a project tree, in chmod's directory vocabulary. On a
    /// file chmod translates list/add_file/search/add_subdirectory to read/write/execute/append
    /// itself, and drops the inherit flags.
    public static let fullPerms = ["list", "search", "read", "readattr", "readextattr", "readsecurity",
                                   "write", "append", "add_file", "add_subdirectory", "delete", "delete_child",
                                   "writeattr", "writeextattr"]
    public static let inheritFlags = ["file_inherit", "directory_inherit"]

    /// The ACE `grant` adds, as `chmod +a` wants it.
    public static func grantText(principal: String) -> String {
        "\(principal) allow " + (fullPerms + inheritFlags).joined(separator: ",")
    }

    /// The same permissions as `acl_to_text` reports them, for matching entries we wrote.
    public static let fullPermsCanonical: Set<String> = ["read", "write", "execute", "delete", "append", "delete_child",
                                                        "readattr", "writeattr", "readextattr", "writeextattr", "readsecurity"]

    public static func parse(text: String) -> [ACLEntry] {
        var out: [ACLEntry] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("!#") || line.isEmpty { continue }
            let f = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 6 else { continue }
            let flags = Set(f[4].split(separator: ",").map(String.init))
            out.append(ACLEntry(kind: f[0], name: f[2], id: Int(f[3]) ?? -1, allow: flags.contains("allow"),
                                flags: flags.subtracting(["allow", "deny"]),
                                perms: Set(f[5].split(separator: ",").map(String.init))))
        }
        return out
    }

    /// The extended ACL of `path` (symlinks not followed); empty when it has none.
    public static func entries(of path: String) -> [ACLEntry] {
        guard let acl = acl_get_link_np(path, ACL_TYPE_EXTENDED) else { return [] }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        guard let t = acl_to_text(acl, nil) else { return [] }
        defer { acl_free(UnsafeMutableRawPointer(t)) }
        return parse(text: String(cString: t))
    }

    /// Whether `name` has an allow entry granting everything on `path` (what `grant` wrote or an
    /// inherited copy of it).
    public static func hasFullGrant(_ path: String, user name: String) -> Bool {
        entries(of: path).contains { $0.kind == "user" && $0.name == name && $0.allow && fullPermsCanonical.isSubset(of: $0.perms) }
    }

    /// Whether `user` can traverse `path` (search on a directory): owner bit, an allow ACE for the
    /// user, or the group/other bit when the user is a member of the file's group. macOS puts
    /// every local user in `staff` and `everyone`, and the login user's home is 750 staff, which is
    /// exactly why an agent user can walk into `~/Developer` but not into a 700 `~/Documents`.
    public static func canTraverse(_ path: String, account: Account, groups: Set<gid_t>) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        if st.st_uid == account.uid { return st.st_mode & 0o100 != 0 }
        for e in entries(of: path) where e.allow && (e.perms.contains("execute") || e.perms.contains("search")) {
            if e.kind == "user" && e.id == Int(account.uid) { return true }
            if e.kind == "group" && (groups.contains(gid_t(e.id)) || e.name == "everyone") { return true }
        }
        if groups.contains(st.st_gid) && st.st_mode & 0o010 != 0 { return true }
        return st.st_mode & 0o001 != 0
    }

    /// Whether `user` can read/list `path` by the same rules (list on a directory, read on a file).
    public static func canRead(_ path: String, account: Account, groups: Set<gid_t>) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        if st.st_uid == account.uid { return st.st_mode & 0o400 != 0 }
        for e in entries(of: path) where e.allow && (e.perms.contains("read") || e.perms.contains("list")) {
            if e.kind == "user" && e.id == Int(account.uid) { return true }
            if e.kind == "group" && (groups.contains(gid_t(e.id)) || e.name == "everyone") { return true }
        }
        if groups.contains(st.st_gid) && st.st_mode & 0o040 != 0 { return true }
        return st.st_mode & 0o004 != 0
    }

    /// Group ids of an account (its primary group plus `getgrouplist`).
    public static func groups(of account: Account) -> Set<gid_t> {
        var n: Int32 = 64
        var gids = [gid_t](repeating: 0, count: Int(n))
        var out: Set<gid_t> = [account.gid]
        if getgrouplist(account.name, Int32(account.gid), &gids, &n) >= 0 { for g in gids.prefix(Int(n)) { out.insert(g) } }
        return out
    }

    /// Ancestors of `path` (nearest first, up to but excluding `/`) the account cannot traverse.
    public static func blockedAncestors(of path: String, account: Account) -> [String] {
        let groups = groups(of: account)
        var out: [String] = []
        var cur = (path as NSString).deletingLastPathComponent
        while cur.count > 1 {
            if !canTraverse(cur, account: account, groups: groups) { out.append(cur) }
            cur = (cur as NSString).deletingLastPathComponent
        }
        return out
    }

    /// Apply one `chmod` ACL operation (`+a` or `-a`) to every directory (or file) under `root`,
    /// including `root` itself, without ever following a symlink: `find -type d|f` never follows
    /// links, so a project symlink into the protected folder cannot drag an ACE onto it. Errors
    /// from `-a` on entries that have no such ACE are expected noise and dropped.
    static func chmodTree(_ op: String, text: String, root: String, type: String) -> (status: Int32, output: String) {
        AgentUser.run(["/usr/bin/find", root, "-type", type, "-exec", "/bin/chmod", op, text, "{}", "+"])
    }

    /// Give `agent` the tree at `dir` and make sure the captain keeps write access to whatever the
    /// agent creates in it. The agent's ACE goes on every directory and file (existing files do not
    /// inherit; only new ones do); the captain's only on directories, where the inherit flags do
    /// the work for files the agent will create.
    public static func grant(dir: String, agent: String, captain: String) throws {
        let agentText = grantText(principal: agent)
        let captainText = grantText(principal: captain)
        var r = AgentUser.run(["/bin/chmod", "+a", captainText, dir])
        guard r.status == 0 else { throw BarrierError.message("chmod +a on \(dir) failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
        r = AgentUser.run(["/bin/chmod", "+a", agentText, dir])
        guard r.status == 0 else { throw BarrierError.message("chmod +a on \(dir) failed: \(r.output.trimmingCharacters(in: .whitespacesAndNewlines))") }
        _ = chmodTree("+a", text: captainText, root: dir, type: "d")
        _ = chmodTree("+a", text: agentText, root: dir, type: "d")
        _ = chmodTree("+a", text: agentText, root: dir, type: "f")
        guard hasFullGrant(dir, user: agent) else { throw BarrierError.message("the ACL entry for \(agent) did not stick on \(dir)") }
    }

    /// Undo `grant` everywhere under `dir`, inherited copies included (removing the entry from
    /// the top directory alone leaves every child's inherited copy in place).
    public static func revoke(dir: String, agent: String, captain: String) throws {
        let agentText = grantText(principal: agent)
        let captainText = grantText(principal: captain)
        _ = chmodTree("-a", text: agentText, root: dir, type: "f")
        _ = chmodTree("-a", text: agentText, root: dir, type: "d")
        _ = chmodTree("-a", text: captainText, root: dir, type: "d")
        _ = chmodTree("-a", text: captainText, root: dir, type: "f")   // inherited onto files the agent created
        // Anything else naming the agent on the top directory (an older grant with different bits).
        let leftover = entries(of: dir).enumerated().filter { $0.element.kind == "user" && $0.element.name == agent }.map { $0.offset }
        for i in leftover.reversed() { _ = AgentUser.run(["/bin/chmod", "-a#", String(i), dir]) }
        if entries(of: dir).contains(where: { $0.kind == "user" && $0.name == agent }) {
            throw BarrierError.message("an ACL entry for \(agent) is still on \(dir); `ls -led \(dir)` and `chmod -a# N` it")
        }
    }
}

// MARK: - grants registry

/// `~/.ai-barrier/grants.json`: the directories handed to the agent user, so they can be listed,
/// checked by `doctor`, and revoked in one go when the user is removed.
public struct Grants: Codable, Equatable {
    public var user: String
    public var dirs: [String]

    public init(user: String, dirs: [String] = []) { self.user = user; self.dirs = dirs }

    public static func path(stateDir: String = Paths.stateDir) -> String { stateDir + "/grants.json" }

    public static func load(path: String = path()) -> Grants? {
        guard let d = FileManager.default.contents(atPath: path) else { return nil }
        return try? JSONDecoder().decode(Grants.self, from: d)
    }

    public func save(path: String = Grants.path()) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(self).write(to: URL(fileURLWithPath: path))
    }

    public mutating func add(_ dir: String) { if !dirs.contains(dir) { dirs.append(dir); dirs.sort() } }
    public mutating func remove(_ dir: String) { dirs.removeAll { $0 == dir } }

    /// Whether `path` lies in a granted tree (either spelling of the paths).
    public func covers(_ path: String) -> Bool {
        let real = Paths.realpath(path)
        return dirs.contains { Paths.isInside(path, folder: $0) || Paths.isInside(real, folder: Paths.realpath($0)) }
    }
}

/// What `grant` refuses: the protected data itself, anything containing it, the whole home, `/`.
public enum GrantPolicy {
    public static func check(dir: String, config: Config, home: String) throws {
        let real = Paths.realpath(dir)
        guard Paths.isDirectory(dir) else { throw BarrierError.message("not a directory: \(dir)") }
        if real == "/" || real == Paths.realpath(home) { throw BarrierError.message("refusing to grant \(dir): whole-disk / whole-home access defeats the point") }
        let protected = config.folders.flatMap { item -> [String] in
            var paths = [item.folder, Paths.realpath(item.folder)]
            if let vault = item.vault { paths += [vault.imagePath, Paths.realpath(vault.imagePath)] }
            return paths
        }
        for p in protected {
            if Paths.isInside(real, folder: p) || Paths.isInside(dir, folder: p) { throw BarrierError.message("refusing to grant \(dir): it is the protected folder (or inside it)") }
            if Paths.isInside(p, folder: real) || Paths.isInside(p, folder: dir) { throw BarrierError.message("refusing to grant \(dir): the protected folder \(p) is inside it") }
        }
    }
}

// MARK: - mirroring the captain's tool config into the agent's home

public enum Mirror {
    /// Per tool, the files under the captain's home worth copying into the agent's, relative to
    /// `~`. Config and instructions only: never credentials, history, sessions or caches (those
    /// are either secrets or per-user state the tool rebuilds).
    public static let specs: [String: [String]] = [
        "claude-code": [".claude/settings.json", ".claude/CLAUDE.md", ".claude/commands", ".claude/agents", ".claude/skills"],
        "codex": [".codex/config.toml", ".codex/AGENTS.md"],
        "gemini": [".gemini/settings.json", ".gemini/GEMINI.md"],
        "opencode": [".config/opencode"],
        "qwen": [".qwen/settings.json"],
        "kimi": [".kimi/config.toml"],
    ]

    /// Which relative paths would be mirrored for this config (installed, non-off tools with a spec, existing in `home`).
    public static func plan(config: Config, home: String, installed: (ToolSpec) -> Bool = { $0.isInstalled }) -> [String] {
        var out: [String] = []
        for t in config.tools where t.mode != .off && installed(t) {
            for rel in specs[t.id] ?? [] where Paths.exists(home + "/" + rel) && !out.contains(rel) { out.append(rel) }
        }
        return out
    }

    /// Root: copy each planned path from the captain's home into the agent's, owned by the agent,
    /// replacing what was there. Also seeds git identity for commits made as the agent.
    @discardableResult
    public static func sync(config: Config, captain: Account, agent: Account, installed: (ToolSpec) -> Bool = { $0.isInstalled }) throws -> [String] {
        guard Paths.isRoot else { throw BarrierError.message("mirroring into \(agent.home) needs root") }
        var done: [String] = []
        for rel in plan(config: config, home: captain.home, installed: installed) {
            let src = captain.home + "/" + rel, dst = agent.home + "/" + rel
            let parent = (dst as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try chownTree(parent, agent: agent, upTo: agent.home)
            if Paths.exists(dst) { try FileManager.default.removeItem(atPath: dst) }
            try FileManager.default.copyItem(atPath: src, toPath: dst)
            try chownTree(dst, agent: agent, upTo: agent.home)
            done.append(rel)
        }
        let dst = agent.home + "/.gitconfig"
        var text = (try? String(contentsOfFile: dst, encoding: .utf8)) ?? ""
        var added: [String] = []
        if let ident = gitIdentity(home: captain.home), !text.contains("[user]") {
            text += (text.isEmpty ? "" : "\n") + "# written by ai-barrier user create|sync: commits made as \(agent.name) carry \(captain.name)'s identity\n[user]\n\tname = \(ident.name)\n\temail = \(ident.email)\n"
            added.append("[user] from \(captain.name)'s")
        }
        if !text.contains("[safe]") {
            // git 2.35.2+ refuses a repository owned by someone else ("dubious ownership"); every
            // granted project is the captain's, so as the agent all of them are.
            text += (text.isEmpty ? "" : "\n") + "# granted projects belong to \(captain.name); without this git refuses them as \(agent.name) (dubious ownership)\n[safe]\n\tdirectory = *\n"
            added.append("[safe] directory = *")
        }
        if !added.isEmpty {
            try text.write(toFile: dst, atomically: true, encoding: .utf8)
            chown(dst, agent.uid, agent.gid); chmod(dst, 0o644)
            done.append(".gitconfig (" + added.joined(separator: ", ") + ")")
        }
        return done
    }

    public static func gitIdentity(home: String) -> (name: String, email: String)? {
        guard let text = try? String(contentsOfFile: home + "/.gitconfig", encoding: .utf8) else { return nil }
        var name: String?, email: String?, inUser = false
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { inUser = line.lowercased().hasPrefix("[user]"); continue }
            guard inUser, let eq = line.firstIndex(of: "=") else { continue }
            let k = line[..<eq].trimmingCharacters(in: .whitespaces), v = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if k == "name" { name = v } else if k == "email" { email = v }
        }
        if let n = name, let e = email { return (n, e) }
        return nil
    }

    static func chownTree(_ path: String, agent: Account, upTo top: String) throws {
        // The path and every ancestor down to the agent's home (which the template already owns).
        var cur = path
        while cur.hasPrefix(top + "/") {
            guard lchown(cur, agent.uid, agent.gid) == 0 else { throw BarrierError.message("chown \(cur): \(String(cString: strerror(errno)))") }
            cur = (cur as NSString).deletingLastPathComponent
        }
        if Paths.isDirectory(path), let e = FileManager.default.enumerator(atPath: path) {
            while let rel = e.nextObject() as? String { lchown(path + "/" + rel, agent.uid, agent.gid) }
        }
    }
}

// MARK: - what the agent could reach in the captain's home

public enum HomeExposure {
    public struct Entry: Equatable { public var name: String; public var readable: Bool; public var traversable: Bool }

    /// Top-level entries of `home` the agent can list/read or at least walk through. Everything
    /// left group-readable is visible to any staff user, the agent included; the protected folder
    /// must not be in this list.
    public static func scan(home: String, agent: Account) -> [Entry] {
        let groups = ACL.groups(of: agent)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: home) else { return [] }
        var out: [Entry] = []
        for n in names.sorted() {
            let p = home + "/" + n
            let r = ACL.canRead(p, account: agent, groups: groups)
            let t = Paths.isDirectory(p) && ACL.canTraverse(p, account: agent, groups: groups)
            if r || t { out.append(Entry(name: n, readable: r, traversable: t)) }
        }
        return out
    }

    /// Whether the home itself lets the agent in at all (750 staff does; 700 would not).
    public static func homeOpen(home: String, agent: Account) -> Bool {
        ACL.canTraverse(home, account: agent, groups: ACL.groups(of: agent))
    }
}

/// Seal a protected folder against other users: `chmod 700`-equivalent by clearing group/other
/// bits, leaving the owner's bits alone. Returns the previous mode if it changed anything.
public enum Seal {
    public static func seal(_ folder: String) throws -> mode_t? {
        guard let m = Paths.mode(of: folder) else { throw BarrierError.message("cannot stat \(folder)") }
        if m & 0o077 == 0 { return nil }
        guard chmod(folder, m & ~0o077) == 0 else { throw BarrierError.message("chmod \(folder): \(String(cString: strerror(errno)))") }
        return m
    }
    public static func isSealed(_ folder: String) -> Bool { (Paths.mode(of: folder) ?? 0o777) & 0o077 == 0 }
}
