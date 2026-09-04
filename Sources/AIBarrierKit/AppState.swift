import Foundation

/// Kernel verdict presented by the read-only live activity feed.
public enum KernelVerdict: String, Equatable, Codable {
    case allowed = "Allowed"
    case denied = "Denied"
    case notRunning = "Not running"
}

public enum FolderDisplayState: String, Equatable, Codable {
    case open = "Open"
    case closed = "Closed"
}

/// One semantic accent drives the menu-bar icon and state pills. Colors live in the app target.
public enum BarrierAccent: Equatable {
    case protected
    case open
    case alert
}

public struct FolderActivity: Identifiable, Equatable {
    public var folder: ProtectedFolder
    public var state: FolderDisplayState
    public var id: String { folder.id }

    public init(folder: ProtectedFolder, state: FolderDisplayState) {
        self.folder = folder
        self.state = state
    }
}

public struct ToolActivity: Identifiable, Equatable {
    public var tool: ToolSpec
    public var processes: [ProcessRecord]
    public var verdict: KernelVerdict
    /// Why an `Allowed` verdict stands next to a folder shown `Closed` — a lock the process can
    /// lift is not a denial, and the badge must not pretend otherwise.
    public var note: String?
    public var id: String { tool.id }

    public init(tool: ToolSpec, processes: [ProcessRecord], verdict: KernelVerdict, note: String? = nil) {
        self.tool = tool
        self.processes = processes
        self.verdict = verdict
        self.note = note
    }
}

/// Immutable model shared by the SwiftUI window and headless tests.
public struct DashboardSnapshot {
    public var folders: [FolderActivity]
    public var activity: [ToolActivity]
    public var launchTools: [ToolSpec]
    public var events: [Event]
    public var accent: BarrierAccent

    public init(folders: [FolderActivity], activity: [ToolActivity], launchTools: [ToolSpec],
                events: [Event], accent: BarrierAccent) {
        self.folders = folders
        self.activity = activity
        self.launchTools = launchTools
        self.events = events
        self.accent = accent
    }

    public static func make(config: Config,
                            processes: [ProcessRecord] = ProcessScanner.snapshot(),
                            mayRead: (pid_t, String) -> Bool = Sandbox.mayRead,
                            isLocked: (String) -> Bool = FolderLock.isLocked,
                            isMounted: (String) -> Bool = Vault.isMounted,
                            folderOwner: (String) -> Int? = { Paths.owner(of: $0)?.uid },
                            events: [Event] = EventLog.tail(),
                            appExists: (String) -> Bool = Paths.exists,
                            now: Date = Date(),
                            alertWindow: TimeInterval = 60,
                            agentUid: Int? = nil) -> DashboardSnapshot {
        let folderRows = config.folders.map { item in
            FolderActivity(folder: item, state: item.isVault
                           ? (isMounted(item.folder) ? .open : .closed)
                           : (isLocked(item.folder) ? .closed : .open))
        }
        // The verdict is effective access, not one layer's opinion: Seatbelt, the vault's mount
        // state and the POSIX lock all have to let the process through. It is never `Denied`
        // unless every configured folder really is out of reach for that process — root and the
        // folder's own owner can lift a chmod lock, so a lock does not deny them.
        let lockedFolders = Set(folderRows.filter { !$0.folder.isVault && $0.state == .closed }.map(\.folder.folder))
        let closedVaults = Set(folderRows.filter { $0.folder.isVault && $0.state == .closed }.map(\.folder.folder))
        let activity = config.tools.map { tool -> ToolActivity in
            let matching = processes.filter { ToolMatcher.match($0, tools: [tool]) != nil }
            guard !matching.isEmpty else { return ToolActivity(tool: tool, processes: [], verdict: .notRunning) }
            // Every (process, folder) pair is visited: short-circuiting on the first readable
            // folder would make the explanation depend on config order and leave a `Closed`
            // folder the process can still reach unexplained.
            var liftableLocks: Set<String> = []
            var canReadAnyFolder = false
            for process in matching {
                if let agentUid, process.uid == agentUid { continue }
                for item in config.folders {
                    let folder = item.folder
                    if closedVaults.contains(folder) { continue }
                    guard mayRead(process.pid, folder) else { continue }
                    if lockedFolders.contains(folder) {
                        guard process.uid == 0 || process.uid == folderOwner(folder) else { continue }
                        liftableLocks.insert(folder)
                    }
                    canReadAnyFolder = true
                }
            }
            let names = liftableLocks.sorted().map { ($0 as NSString).lastPathComponent }
            let note = names.isEmpty ? nil
                : "the lock on \(names.joined(separator: ", ")) does not stop its own owner"
            return ToolActivity(tool: tool, processes: matching, verdict: canReadAnyFolder ? .allowed : .denied, note: note)
        }
        let alertKinds: Set<String> = ["unsandboxed-tool", "tool-started", "run-alert", "launch-alert",
                                       "access", "access-detected", "ejected", "tamper", "killed", "error"]
        let hasRecentAlert = events.reversed().contains { event in
            guard alertKinds.contains(event.kind) else { return false }
            guard let date = ISO8601DateFormatter().date(from: event.time) else { return true }
            return now.timeIntervalSince(date) <= alertWindow
        }
        let accent: BarrierAccent = hasRecentAlert ? .alert : (folderRows.contains { $0.folder.isVault && $0.state == .open } ? .open : .protected)
        return DashboardSnapshot(folders: folderRows, activity: activity,
                                 launchTools: installedLaunchTools(config: config, appExists: appExists),
                                 events: events, accent: accent)
    }

    /// Only GUI apps can be meaningfully opened with one click; absent catalog entries and CLI
    /// tools are omitted instead of rendered disabled.
    public static func installedLaunchTools(config: Config,
                                            appExists: (String) -> Bool = Paths.exists) -> [ToolSpec] {
        config.tools.filter { tool in
            guard let executable = tool.appExecutable() else { return false }
            return appExists(executable)
        }
    }
}

public enum OnboardingStep: Equatable {
    case folder
    case tools
    case complete
}

/// First run is intentionally folder-first, then the global catalog with all tools Block.
public struct OnboardingFlow {
    public private(set) var step: OnboardingStep = .folder
    public private(set) var config: Config?

    public init() {}

    public mutating func chooseFolder(_ folder: ProtectedFolder) throws {
        let candidate = Config(folders: [folder], tools: Config.defaultTools())
        try candidate.validate()
        config = candidate
        step = .tools
    }

    public mutating func continueToTools() throws {
        guard config != nil else { throw BarrierError.message("choose a folder before configuring tools") }
        step = .tools
    }

    public mutating func setToolMode(id: String, mode: ToolMode) {
        guard let index = config?.tools.firstIndex(where: { $0.id == id }) else { return }
        config?.tools[index].mode = mode
    }

    public mutating func finish() throws {
        guard let config else { throw BarrierError.message("choose a folder before finishing onboarding") }
        try config.validate()
        step = .complete
    }
}

public enum EventLog {
    public static func tail(path: String = Paths.eventLogPath, limit: Int = 20) -> [Event] {
        guard limit > 0, let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true)
            .suffix(limit)
            .compactMap { Event.decode(line: String($0)) }
    }
}
