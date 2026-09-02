import Foundation
import CSandbox

/// Seatbelt (`sandbox-exec`) based per-process enforcement. This is the only mechanism on macOS
/// that a normal user can apply per *process* rather than per *user*; see docs/FINDINGS.md.
public enum Sandbox {
    public static let sandboxExec = "/usr/bin/sandbox-exec"

    /// SBPL profile: allow everything, deny every read and write under the protected folder.
    /// Both the given path and its symlink-resolved form are denied, because Seatbelt matches
    /// on whichever path the kernel resolves (`/tmp/x` vs `/private/tmp/x`).
    public static func profile(protecting folder: String) -> String {
        var paths = [folder]
        let real = Paths.realpath(folder)
        if real != folder { paths.append(real) }
        var lines = ["(version 1)", "(allow default)"]
        for p in paths {
            lines.append("(deny file-read* file-write* (subpath \"\(escape(p))\"))")
        }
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
