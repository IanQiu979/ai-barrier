import XCTest
import AIBarrierKit
@testable import AIBarrierApp

/// What this protects: the app binary's headless `--prove-vault` harness was a way around the
/// barrier. Until 2026-10-01 it drove whatever store the environment named — the real one by
/// default — with no terminal guard, and `--clock-offset` moved the Kit's clock, so from a shell
/// an AI tool started, `AI Barrier --prove-vault open Secret --clock-offset 700000` opened a
/// 7-day time-locked item with no key and its plaintext was readable, while
/// `ai-barrier vault open` refused the same caller. These tests pin the refusal.
final class VaultProofGuardTests: XCTestCase {
    let home = "/Users/captain"
    let scratch: [String: String] = ["AI_BARRIER_HOME": "/tmp/aib-proof/home",
                                     "AI_BARRIER_VAULT_KEYCHAIN_FILE": "/tmp/aib-proof/home/keychain.bin",
                                     "AI_BARRIER_CONFIG": "/tmp/aib-proof/config.json"]
    let demonstration = ["open", "Secret", "--clock-offset", "700000"]
    let claude = ToolMatcher.Hit(process: ProcessRecord(pid: 4242, ppid: 1, uid: 501, name: "claude", path: "/usr/local/bin/claude"),
                                 tool: ToolSpec(id: "claude-code", name: "Claude Code", mode: .block, executables: ["claude"]))

    private func refusal(_ args: [String], _ env: [String: String], ai: ToolMatcher.Hit? = nil) -> String? {
        VaultProof.refusal(args: args, environment: env, accountHome: home, aiTool: { ai })
    }

    func testTheDemonstratedBypassIsRefusedOnTheRealStore() {
        let underAI = refusal(demonstration, [:], ai: claude)
        XCTAssertTrue(underAI?.contains("refused — AI tool in caller lineage: Claude Code (pid 4242)") ?? false, underAI ?? "allowed")
        let human = refusal(demonstration, [:])
        XCTAssertTrue(human?.contains("`--clock-offset` against the real vault store") ?? false,
                      "a moved clock never reaches the real store, whoever asks: \(human ?? "allowed")")
        XCTAssertNotNil(refusal(["status"], [:]), "even a read goes through a scratch store only")
    }

    func testTheRealStoreNamedExplicitlyIsStillTheRealStore() {
        for spelled in ["/Users/captain/.ai-barrier", "/Users/captain/.ai-barrier/", "~/.ai-barrier", "/Users/captain/x/../.ai-barrier"] {
            var env = scratch; env["AI_BARRIER_HOME"] = spelled
            XCTAssertTrue(refusal(demonstration, env, ai: claude)?.contains("AI tool in caller lineage") ?? false, spelled)
            XCTAssertTrue(refusal(demonstration, env)?.contains("--clock-offset") ?? false, spelled)
            XCTAssertTrue(refusal(["status"], env)?.contains("set AI_BARRIER_HOME to a state dir other than") ?? false, spelled)
        }
    }

    func testEveryScratchConditionIsRequiredOnItsOwn() {
        XCTAssertNil(refusal(demonstration, scratch), "a scratch store may use a moved clock: that is what the harness is for")
        XCTAssertNil(refusal(demonstration, scratch, ai: claude), "and an agent lane may run it there (the packaging gate does)")
        for missing in scratch.keys {
            var env = scratch; env[missing] = nil
            XCTAssertTrue(refusal(["status"], env)?.contains(missing) ?? false, "\(missing) unset must refuse")
            env[missing] = ""
            XCTAssertTrue(refusal(["status"], env)?.contains(missing) ?? false, "\(missing) empty must refuse")
        }
        var env = scratch; env["AI_BARRIER_CONFIG"] = "/Users/captain/.config/ai-barrier/config.json"
        XCTAssertTrue(refusal(["move-in", "/Users/captain/Private"], env)?.contains("AI_BARRIER_CONFIG") ?? false,
                      "the real config would let move-in drop a real folder's watch")
    }

    /// The real binary, with the exact command that demonstrated the bypass and no scratch
    /// environment: it refuses before it reads any store.
    func testTheBinaryRefusesTheDemonstratedCommand() throws {
        let binary = Bundle(for: type(of: self)).bundleURL.deletingLastPathComponent().appendingPathComponent("AIBarrierApp").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary), "AIBarrierApp not built")
        func run(_ env: [String: String]) throws -> (status: Int32, output: String) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: binary)
            p.arguments = ["--prove-vault"] + demonstration
            var base = ProcessInfo.processInfo.environment
            for k in scratch.keys { base[k] = nil }
            p.environment = base.merging(env) { $1 }
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
            try p.run()
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (p.terminationStatus, out)
        }
        let plain = try run([:])
        XCTAssertEqual(plain.status, 1, plain.output)
        XCTAssertTrue(plain.output.hasPrefix("error=refused — "), plain.output)
        XCTAssertFalse(plain.output.contains("items="), "nothing was read from the store")

        let named = try run(["AI_BARRIER_HOME": Paths.home + "/.ai-barrier", "AI_BARRIER_VAULT_KEYCHAIN_FILE": "/dev/null/kc",
                             "AI_BARRIER_CONFIG": "/dev/null/config.json"])
        XCTAssertEqual(named.status, 1, named.output)
        XCTAssertTrue(named.output.hasPrefix("error=refused — "), named.output)

        // Control: the same binary still answers on a scratch store.
        let dir = NSTemporaryDirectory() + "aib-proof-guard-\(UUID().uuidString.prefix(8))"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["--prove-vault", "status"]
        p.environment = ProcessInfo.processInfo.environment.merging(
            ["AI_BARRIER_HOME": dir + "/home", "AI_BARRIER_VAULT_KEYCHAIN_FILE": dir + "/home/kc.bin", "AI_BARRIER_CONFIG": dir + "/config.json"]) { $1 }
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0, out)
        XCTAssertTrue(out.contains("owner-key=none"), out)
    }
}
