import Foundation

/// The `ai-barrier launch …` command a wrapper .app runs, read out of the bundle's Info.plist
/// (a Dock, Spotlight or URL launch carries no shell environment, so everything is baked in).
public struct LauncherInvocation: Equatable {
    public var barrier: String
    public var toolId: String
    public var configPath: String?
    public var home: String?

    public init(barrier: String, toolId: String, configPath: String? = nil, home: String? = nil) {
        self.barrier = barrier
        self.toolId = toolId
        self.configPath = configPath
        self.home = home
    }

    public static func from(info: [String: Any]) -> LauncherInvocation? {
        guard let barrier = info[Installers.launcherBarrierPathKey] as? String,
              let tool = info[Installers.launcherToolIDKey] as? String else { return nil }
        let config = info[Installers.launcherConfigPathKey] as? String
        let home = info[Installers.launcherHomeKey] as? String
        return LauncherInvocation(barrier: barrier, toolId: tool,
                                  configPath: (config?.isEmpty ?? true) ? nil : config,
                                  home: (home?.isEmpty ?? true) ? nil : home)
    }

    /// Where `ai-barrier` actually is *now*, in preference order. The recorded path is only where it
    /// was when the wrapper was installed: `selfPath()` resolves symlinks, so a Homebrew install
    /// bakes in `…/Cellar/ai-barrier/<version>/bin/ai-barrier`, and `brew upgrade` deletes exactly
    /// that directory. The wrapper is the only way a taken-over app still opens by name, so it looks
    /// past the recorded path — first back up the Cellar to the prefix symlink Homebrew maintains
    /// across versions, then the usual install locations — instead of failing into an unread stderr.
    public func barrierCandidates(home: String = NSHomeDirectory(), pathEnv: String? = nil) -> [String] {
        var out = [barrier]
        if let cellar = barrier.range(of: "/Cellar/ai-barrier/") {
            out.append(String(barrier[barrier.startIndex..<cellar.lowerBound]) + "/bin/ai-barrier")
        }
        out += ["/opt/homebrew/bin/ai-barrier", "/usr/local/bin/ai-barrier", home + "/.local/bin/ai-barrier"]
        out += (pathEnv ?? "").split(separator: ":").map { String($0) + "/ai-barrier" }
        var seen = Set<String>()
        return out.filter { seen.insert($0).inserted }
    }

    public func resolvedBarrier(home: String = NSHomeDirectory(),
                                pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
                                isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> String? {
        barrierCandidates(home: home, pathEnv: pathEnv).first(where: isExecutable)
    }

    /// Everything after the executable. `--` is always present so a document path or URL that looks
    /// like a flag is still passed through to the tool.
    public func arguments(passthrough: [String]) -> [String] {
        var out = ["launch", toolId]
        if let configPath, !configPath.isEmpty { out += ["--config", configPath] }
        out.append("--")
        return out + passthrough
    }
}

/// Decides which `ai-barrier launch` invocations a takeover wrapper makes for the launch events
/// macOS delivers to it, and when the wrapper may exit.
///
/// A URL launch starts the application first and delivers GetURL separately, so an argument-free
/// start cannot be told apart from Spotlight until that event has had a chance to arrive. The relay
/// waits for it, but never *depends* on the wait being long enough: a GetURL that lands after the
/// fallback launch is forwarded as a second `ai-barrier launch`, so a slow Apple Event delays the
/// URL instead of dropping it.
public final class LauncherRelay {
    public enum Event: Equatable {
        /// argv the wrapper itself was started with (document paths for an Open With launch).
        case launchArguments([String])
        /// `application(_:openFiles:)`.
        case openFiles([String])
        /// The GetURL Apple Event.
        case url(String)
        /// `kAEReopenApplication`: a second launch by name while this wrapper is still alive.
        case reopen
        /// The fallback deadline after an argument-free start elapsed.
        case idleDeadline
    }

    public struct Outcome: Equatable {
        /// Passthrough arguments to spawn `ai-barrier launch` with; nil when nothing should run.
        public var passthrough: [String]?
        /// Seconds to wait before the wrapper exits; nil to stay alive.
        public var terminateAfter: TimeInterval?
        /// A line to log. Set whenever an event is deliberately not forwarded, so a dropped launch
        /// is never silent.
        public var note: String?

        public init(passthrough: [String]? = nil, terminateAfter: TimeInterval? = nil, note: String? = nil) {
            self.passthrough = passthrough
            self.terminateAfter = terminateAfter
            self.note = note
        }
    }

    /// How long the wrapper stays alive after a fallback launch so a late GetURL can still be
    /// forwarded. Beyond it the wrapper exits; LaunchServices then starts a fresh wrapper for the
    /// URL, which handles it from the top.
    public let lateURLGrace: TimeInterval
    private var forwarded: [[String]] = []
    private var launchedBare = false

    public init(lateURLGrace: TimeInterval = 5) { self.lateURLGrace = lateURLGrace }

    public func handle(_ event: Event) -> Outcome {
        switch event {
        case .launchArguments(let args):
            guard !args.isEmpty else { return Outcome() }
            return forward(args)
        case .openFiles(let files):
            guard !files.isEmpty else { return Outcome() }
            return forward(files)
        case .url(let url):
            return forward([url])
        case .reopen:
            // A repeat launch by name is a fresh user action, not a duplicate event: it must reach
            // `ai-barrier launch`, which hands off to the barrier'd instance or refuses out loud.
            // Without this the wrapper would silently swallow it for the whole grace window.
            launchedBare = true
            return Outcome(passthrough: [], terminateAfter: lateURLGrace)
        case .idleDeadline:
            guard !launchedBare, forwarded.isEmpty else { return Outcome() }
            launchedBare = true
            return Outcome(passthrough: [], terminateAfter: lateURLGrace)
        }
    }

    private func forward(_ passthrough: [String]) -> Outcome {
        guard !forwarded.contains(passthrough) else {
            return Outcome(note: "AI Barrier launcher: already forwarded \(passthrough.joined(separator: " ")); ignoring the repeat")
        }
        forwarded.append(passthrough)
        return Outcome(passthrough: passthrough, terminateAfter: 0)
    }
}
