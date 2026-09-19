import Foundation

/// The vault's terminal guard (M8, captain 2026-09-19: "agents live in terminals, the CLI is
/// hostile territory"). Every `ai-barrier vault` verb that changes anything is refused when a
/// catalogued AI tool is an *ancestor* of the CLI process: an agent that shells out to
/// `ai-barrier vault open` is still the agent, however many `sh`/`node` layers sit between.
///
/// The check reuses the watcher's own lineage machinery — `ProcessScanner.ancestors` for the
/// chain and `ToolMatcher.match` (with the barrier-launcher exclusion) for "is this a tool" — so
/// the catalog that names an agent for the folder guard is the one that names it here. `mode`
/// is deliberately ignored: a tool the captain set to `alert` or `off` for the *folders* is still
/// an AI tool, and the vault takes orders only from a terminal no AI tool started.
public enum CallerLineage {
    /// Verbs that only read: an agent may look at what exists and its state; the captain wants
    /// it refused everything else. `autoclose` is the hidden helper `vault open` spawns to end an
    /// M2 window; refusing it would leave a vault mounted, which is the fail-open direction. The
    /// empty verb is `ai-barrier vault` alone, which only prints usage.
    public static let unguardedVaultVerbs: Set<String> = ["list", "status", "autoclose", ""]

    public static func isGuarded(vaultVerb verb: String) -> Bool { !unguardedVaultVerbs.contains(verb) }

    /// The catalog to match against: the config's tools first (the captain's edits win), then
    /// every built-in the config does not name. A bogus `--config` or an empty `tools` list must
    /// not empty the catalog, or `ai-barrier vault open --config /dev/null` would be the bypass.
    public static func catalog(configTools: [ToolSpec]) -> [ToolSpec] {
        let named = Set(configTools.map(\.id))
        return configTools + Config.defaultTools().filter { !named.contains($0.id) }
    }

    /// The nearest catalogued tool among `ancestors` (nearest first), or nil when none is one.
    /// Pure: the caller supplies the chain and the records, so tests feed synthetic tables.
    public static func aiTool(ancestors: [pid_t], records: [pid_t: ProcessRecord], tools: [ToolSpec],
                              isBarrierLauncher: (ProcessRecord) -> Bool = Installers.isBarrierLauncherProcess) -> ToolMatcher.Hit? {
        for pid in ancestors {
            guard let p = records[pid] else { continue }
            if let t = ToolMatcher.match(p, tools: tools, isBarrierLauncher: isBarrierLauncher) {
                return ToolMatcher.Hit(process: p, tool: t)
            }
        }
        return nil
    }

    /// The second signal, for a child an agent orphaned to launchd (`setsid`, double fork) so
    /// the process tree no longer shows it: the environment such a child inherits. Claude Code
    /// exports `CLAUDECODE=1` into every shell it runs; firstmate's lanes carry `AI_AGENT`.
    /// Scrubbing the environment *and* orphaning are both needed to slip past — docs/FINDINGS.md
    /// §21 records that as the honest limit. Each marker maps to the catalog id it names, or
    /// nil for a generic marker.
    public static let environmentMarkers: [(variable: String, toolId: String?)] = [
        ("CLAUDECODE", "claude-code"),
        ("CLAUDE_CODE_ENTRYPOINT", "claude-code"),
        ("AI_AGENT", nil),
    ]

    /// A catalogued tool named by the caller's environment, as a synthetic hit (pid 0) so the
    /// refusal reads the same way. `records` is the real chain, so a marker inherited from a
    /// tool that is *also* an ancestor never outranks the real process.
    public static func aiTool(environment: [String: String], tools: [ToolSpec]) -> ToolMatcher.Hit? {
        for (variable, toolId) in environmentMarkers {
            guard let v = environment[variable], !v.isEmpty else { continue }
            let tool = toolId.flatMap { id in tools.first { $0.id == id } }
                ?? ToolSpec(id: "environment", name: "an AI agent (\(variable) is set)", mode: .block)
            return ToolMatcher.Hit(process: ProcessRecord(pid: 0, ppid: 0, uid: Int(getuid()), name: "environment", path: ""), tool: tool)
        }
        return nil
    }

    /// The live answer for this process: walk the real ancestry and look each one up, then the
    /// environment.
    public static func aiTool(tools: [ToolSpec], pid: pid_t = getpid(),
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> ToolMatcher.Hit? {
        let chain = ProcessScanner.ancestors(of: pid)
        var records: [pid_t: ProcessRecord] = [:]
        for a in chain { if let r = ProcessScanner.record(pid: a) { records[a] = r } }
        return aiTool(ancestors: chain, records: records, tools: tools) ?? aiTool(environment: environment, tools: tools)
    }

    /// The one-line refusal the CLI prints, and the activity detail the store records.
    public static func refusalMessage(hit: ToolMatcher.Hit, verb: String) -> String {
        let who = hit.process.pid == 0
            ? "\(hit.tool.name) (environment marker) started the shell"
            : "\(hit.tool.name) (pid \(hit.process.pid), \(hit.process.basename.isEmpty ? hit.process.name : hit.process.basename)) started the shell"
        return "refused — AI tool in caller lineage: \(who) that ran `ai-barrier vault \(verb)`; the vault takes orders only from a terminal no AI tool started"
    }
}
