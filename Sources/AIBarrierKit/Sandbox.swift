import Foundation
import CSandbox

/// Seatbelt (`sandbox-exec`) based per-process enforcement. This is the only mechanism on macOS
/// that a normal user can apply per *process* rather than per *user*; see docs/FINDINGS.md.
public enum Sandbox {
    public static let sandboxExec = "/usr/bin/sandbox-exec"

    /// SBPL profile: allow everything, deny every read and write under the protected folder.
    /// Both the given path and its symlink-resolved form are denied, because Seatbelt matches
    /// on whichever path the kernel resolves (`/tmp/x` vs `/private/tmp/x`).
    ///
    /// For a vault the image itself is denied too (so a sandboxed tool cannot delete or copy the
    /// ciphertext), and so are the raw disk devices: while the image is attached, the decrypted
    /// APFS container is readable by the same user through `/dev/rdiskN` (docs/FINDINGS.md §15),
    /// a path no AI tool has any business opening.
    public static func profile(protecting folder: String, vault: VaultConfig? = nil) -> String {
        let (paths, hasVault) = denyPaths(folder: folder, vault: vault)
        return render(paths: paths, denyRawDisks: hasVault)
    }

    /// The profile for a config: folder, plus the vault denies for a `closed-until-human` folder,
    /// plus the M8 vault store (`vaultStoreDir`): its registry, every item image and every open
    /// item's mount point are denied to anything launched through the barrier, whether or not the
    /// store exists yet, because a tool started before the first `move in` keeps its profile.
    public static func profile(for config: Config, vaultStoreDir: String? = Paths.vaultDir) -> String {
        var paths: [String] = []
        var hasVault = false
        for item in config.folders {
            let (folderPaths, folderHasVault) = denyPaths(folder: item.folder, vault: item.isVault ? item.vault : nil)
            paths.append(contentsOf: folderPaths)
            hasVault = hasVault || folderHasVault
        }
        if let store = vaultStoreDir {
            paths.append(store)
            let real = Paths.realpath(store)
            if real != store { paths.append(real) }
            hasVault = true
        }
        return render(paths: paths, denyRawDisks: hasVault)
    }

    /// Every path a single protected folder contributes to a profile, in both literal and
    /// symlink-resolved form.
    static func denyPaths(folder: String, vault: VaultConfig?) -> (paths: [String], hasVault: Bool) {
        var paths = [folder]
        let real = Paths.realpath(folder)
        if real != folder { paths.append(real) }
        guard let vault = vault else { return (paths, false) }
        paths.append(vault.imagePath)
        let realImage = Paths.realpath(vault.imagePath)
        if realImage != vault.imagePath { paths.append(realImage) }
        return (paths, true)
    }

    static func render(paths: [String], denyRawDisks: Bool) -> String {
        var lines = ["(version 1)", "(allow default)"]
        for path in paths {
            lines.append("(deny file-read* file-write* (subpath \"\(escape(path))\"))")
        }
        if denyRawDisks { lines.append("(deny file-read* file-write* (regex #\"^/dev/r?disk[0-9]\"))") }
        return lines.joined(separator: "\n") + "\n"
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Replace the current process with `argv` running under the profile. Only returns on failure.
    public static func exec(profile: String, argv: [String], env: [String: String]? = nil) -> Error {
        guard Paths.exists(sandboxExec) else { return BarrierError.message("\(sandboxExec) not found") }
        let full = [sandboxExec, "-p", profile] + argv
        var cargs = full.map { strdup($0) }
        cargs.append(nil)
        defer { cargs.forEach { free($0) } }
        if let env = env {
            for (k, v) in env { setenv(k, v, 1) }
        }
        execv(sandboxExec, cargs)
        return BarrierError.message("execv failed: \(String(cString: strerror(errno)))")
    }

    /// Run `argv` under the profile as a child and return (exit status, combined output).
    public static func runCaptured(profile: String, argv: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: sandboxExec)
        p.arguments = ["-p", profile] + argv
        let pipe = Pipe()
        p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    // MARK: Kernel oracle

    /// Whether the process runs inside any Seatbelt sandbox (ours, App Sandbox, or its own).
    public static func isSandboxed(pid: pid_t) -> Bool { csb_is_sandboxed(pid) != 0 }

    /// Whether the kernel would let `pid` read `path` right now (Seatbelt + TCC; ignores POSIX bits).
    public static func mayRead(pid: pid_t, path: String) -> Bool { csb_may_read(pid, path) != 0 }
}
