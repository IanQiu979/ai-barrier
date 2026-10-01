import AppKit
import SwiftUI
import AIBarrierKit

// Debug builds only. A security product's release binary must not carry a headless path that
// drives the real store and moves its clock, however well guarded at runtime: guards can be
// misconfigured, refactored away or reasoned around, while code that is not compiled cannot be
// reached. So this whole file — the harness, its `--clock-offset`, and the real-data renderer it
// alone calls — exists only under `DEBUG`, which SwiftPM defines for the debug configuration and
// never for release. `scripts/check-proof-hooks.sh --absent` proves a release binary holds none
// of it, and `build-app.sh` runs that on every release bundle. The runtime guard below still
// protects the debug build, which developers and the test suite run.
#if DEBUG

/// `AIBarrierApp --prove-vault <command> [--clock-offset <seconds>] [args]`: the app's own
/// vault path, driven from a script and without a window. Every command runs through
/// `LiveVaultStore` — the same adapter the screens use — against whatever `AI_BARRIER_HOME`,
/// `AI_BARRIER_CONFIG` and `AI_BARRIER_VAULT_KEYCHAIN_FILE` point at, so
/// `scripts/acceptance-m8-app.sh` can prove the app end to end on a scratch store with real
/// images. One invocation is one app launch: the store is on disk, the process is not.
///
/// Output is `key=value` lines a shell can grep; a failure prints `error=<message>` and exits 1.
/// `--clock-offset` moves the app's clock (and the Kit's) forward, which is how an idle reseal or
/// a due time-lock is proven without waiting.
enum VaultProof {
    static func main(_ args: [String]) -> Never {
        Task { @MainActor in
            let code: Int32
            do { try await run(args); code = 0 }
            catch { print("error=\((error as? BarrierError)?.description ?? error.localizedDescription)"); code = 1 }
            exit(code)
        }
        RunLoop.main.run()
        exit(0)
    }

    struct Options {
        var command: String
        var positional: [String] = []
        var values: [String: String] = [:]
        var flags: Set<String> = []

        init(_ args: [String]) {
            command = args.first ?? "status"
            var i = 1
            while i < args.count {
                let a = args[i]
                if a.hasPrefix("--") {
                    let name = String(a.dropFirst(2))
                    if i + 1 < args.count, !args[i + 1].hasPrefix("--") { values[name] = args[i + 1]; i += 2 } else { flags.insert(name); i += 1 }
                } else { positional.append(a); i += 1 }
            }
        }
    }

    /// Why `--prove-vault` must not run here, or nil. It is a proof harness, and until 2026-10-01
    /// it drove whatever store the environment named — the real one by default — with no
    /// terminal guard, and `--clock-offset` moved the Kit's clock: from a shell an AI tool
    /// started, `--prove-vault open <item> --clock-offset 700000` opened a 7-day time-lock with
    /// no key while `ai-barrier vault open` refused the same caller. It now runs only against a
    /// scratch store: `AI_BARRIER_HOME`, `AI_BARRIER_VAULT_KEYCHAIN_FILE` and `AI_BARRIER_CONFIG`
    /// must all be set, the first and last away from the account defaults (a copied store is
    /// useless without the login keychain's store secret; a default config would let `move-in`
    /// drop a real folder's watch). The real store also gets the terminal guard and never a
    /// moved clock, each checked on its own so no single condition carries the guarantee. "The
    /// real store" is decided by where the harness would read and write, not by how the home is
    /// spelled: the state dir, its `vault` dir and every entry directly under that are resolved,
    /// and any of them landing in the account's state dir makes it the real store.
    static func refusal(args: [String], environment: [String: String], accountHome: String,
                        aiTool: () -> ToolMatcher.Hit?) -> String? {
        func value(_ key: String) -> String? { environment[key].flatMap { $0.isEmpty ? nil : Paths.expand($0, home: accountHome) } }
        func standard(_ p: String) -> String { (p as NSString).standardizingPath }
        func same(_ a: String, _ b: String) -> Bool { standard(a) == standard(b) || Paths.realpath(a) == Paths.realpath(b) }
        let defaultHome = accountHome + "/.ai-barrier"
        let defaultConfig = accountHome + "/.config/ai-barrier/config.json"
        let home = value("AI_BARRIER_HOME")
        let intoRealStore: String? = home.flatMap { h -> String? in
            let realHome = Paths.realpath(defaultHome)
            let vaultDir = h + "/vault"
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: vaultDir)) ?? []).sorted().map { vaultDir + "/" + $0 }
            return ([h, vaultDir] + entries).first { p in
                Paths.isInside(standard(p), folder: standard(defaultHome)) || Paths.isInside(Paths.realpath(p), folder: realHome)
            }
        }
        let realStore = home == nil || intoRealStore != nil
        if realStore, let hit = aiTool() {
            let who = hit.process.pid == 0 ? "\(hit.tool.name) (environment marker)" : "\(hit.tool.name) (pid \(hit.process.pid))"
            return "refused — AI tool in caller lineage: \(who) started the shell that ran `--prove-vault` against the real vault store; the vault takes orders only from a terminal no AI tool started"
        }
        if realStore, args.contains("--clock-offset") {
            return "refused — `--clock-offset` against the real vault store would open a time-lock early; it is for scratch stores only"
        }
        guard home != nil else {
            return "refused — `--prove-vault` runs only against a scratch store: set AI_BARRIER_HOME to a state dir other than \(defaultHome)"
        }
        if let into = intoRealStore {
            return "refused — `--prove-vault` runs only against a scratch store: \(into) resolves into \(defaultHome); set AI_BARRIER_HOME to a state dir other than \(defaultHome) with nothing linked into it"
        }
        guard value("AI_BARRIER_VAULT_KEYCHAIN_FILE") != nil else {
            return "refused — `--prove-vault` runs only against a scratch store: set AI_BARRIER_VAULT_KEYCHAIN_FILE so the login keychain is never used"
        }
        guard let c = value("AI_BARRIER_CONFIG"), !same(c, defaultConfig) else {
            return "refused — `--prove-vault` runs only against a scratch store: set AI_BARRIER_CONFIG to a config other than \(defaultConfig)"
        }
        return nil
    }

    @MainActor
    static func run(_ args: [String]) async throws {
        if let why = refusal(args: args, environment: ProcessInfo.processInfo.environment, accountHome: Paths.home, aiTool: {
            CallerLineage.aiTool(tools: CallerLineage.catalog(configTools: (try? Config.load())?.tools ?? []))
        }) { throw BarrierError.message(why) }
        let o = Options(args)
        let offset = o.values["clock-offset"].flatMap(Double.init) ?? 0
        let clock: () -> Date = { Date().addingTimeInterval(offset) }
        let controller = BarrierController()
        let vault = LiveVaultStore(controller: controller, clock: clock)
        vault.configure(config: try? controller.loadConfig())
        let iso = ISO8601DateFormatter()

        func item(_ name: String) throws -> VaultEntry {
            guard let entry = vault.items.first(where: { $0.name == name || $0.id == name }) else { throw BarrierError.message("no vault item named \(name)") }
            return entry
        }
        func key() throws -> String {
            guard let k = o.values["key"] else { throw BarrierError.message("--key <owner key> is required") }
            return OwnerKeyFormat.clean(k)
        }
        func status() {
            print("owner-key=\(vault.ownerKey.map { "set " + iso.string(from: $0.setAt) } ?? "none")")
            print("items=\(vault.items.count)")
            for entry in vault.items {
                let state: String
                switch entry.state {
                case .sealed: state = entry.policy.timeLock?.isArmed == false ? "sealed-again" : "sealed"
                case .open(let mode, _): state = mode == .edit ? "open-edit" : "open-view"
                case .timeLocked: state = "timelocked"
                case .refused: state = "refused"
                }
                var line = "item name=\(entry.name) kind=\(entry.kind == .ownerKey ? "owner-key" : entry.kind == .folder ? "folder" : "file") policy=\(entry.policy.title.replacingOccurrences(of: " ", with: "_")) state=\(state)"
                if case .open(_, let resealsAt) = entry.state { line += " reseals=\(resealsAt.map(iso.string) ?? "never")" }
                if let lock = entry.policy.timeLock { line += " opens=\(iso.string(from: lock.opensAt)) fired=\(lock.openedAt.map(iso.string) ?? "no")" }
                if !entry.mountPath.isEmpty { line += " mount=\(Paths.expand(entry.mountPath))" }
                print(line)
            }
            for log in vault.activity.prefix(30) {
                print("activity \(iso.string(from: log.time)) \(log.isAlert ? "ALERT " : "")\(log.title) — \(log.detail)")
            }
        }

        switch o.command {
        case "key-generate":
            // "Generate my key" without Continue: the candidate is shown and nothing is written.
            let candidate = try await vault.generateOwnerKey()
            print("candidate=\(candidate)")
            print("owner-key=\(vault.ownerKey == nil ? "none" : "set")")
        case "key-create":
            let candidate = try await vault.generateOwnerKey()
            try await vault.commitOwnerKey()
            print("key=\(candidate)")
            status()
        case "reveal":
            print("revealed=\(try await vault.revealOwnerKey(try key()))")
        case "status":
            status()
        case "move-in":
            guard let path = o.positional.first else { throw BarrierError.message("usage: move-in <path> [--mode edit|view] [--timelock-seconds N]") }
            let mode: VaultAccessMode? = o.values["timelock-seconds"] == nil || o.values["mode"] != nil ? (o.values["mode"] == "view" ? .view : .edit) : nil
            let lock = o.values["timelock-seconds"].flatMap(Double.init).map { VaultEntryTimeLock(opensAt: clock().addingTimeInterval($0), sealedAt: clock()) }
            try await vault.moveIn(sourcePath: path, policy: VaultEntryPolicy(access: mode, timeLock: lock))
            status()
        case "open":
            guard let name = o.positional.first else { throw BarrierError.message("usage: open <item> [--mode view|edit] [--window 15|30|60|0] --key <k>") }
            let entry = try item(name)
            let window = OpenWindow(rawValue: o.values["window"].flatMap(Int.init) ?? 15) ?? .idle15
            try await vault.open(id: entry.id, mode: o.values["mode"] == "edit" ? .edit : .view, window: window, ownerKey: o.values["key"].map(OwnerKeyFormat.clean) ?? "")
            status()
        case "seal":
            guard let name = o.positional.first else { throw BarrierError.message("usage: seal <item>") }
            try await vault.seal(id: try item(name).id)
            status()
        case "seal-all":
            try await vault.sealEverything()
            status()
        case "extend":
            guard let name = o.positional.first else { throw BarrierError.message("usage: extend <item> --minutes N") }
            try await vault.extend(id: try item(name).id, minutes: o.values["minutes"].flatMap(Int.init) ?? 15)
            status()
        case "timelock":
            guard let name = o.positional.first, let seconds = o.values["seconds"].flatMap(Double.init) else { throw BarrierError.message("usage: timelock <item> --seconds N [--no-key-after] [--key <k>]") }
            try await vault.createTimeLock(id: try item(name).id, opensAt: clock().addingTimeInterval(seconds),
                                           requireOwnerKeyAfter: !o.flags.contains("no-key-after"), ownerKey: o.values["key"].map(OwnerKeyFormat.clean))
            status()
        case "move-out":
            guard let name = o.positional.first, let to = o.values["to"] else { throw BarrierError.message("usage: move-out <item> --to <dir> --key <k> [--no-watch]") }
            try await vault.moveOut(id: try item(name).id, destinationPath: to, keepBarrier: !o.flags.contains("no-watch"),
                                    removeFromBrowserManifest: o.flags.contains("forget-hashes"), ownerKey: try key())
            status()
        case "tick":
            // A launch at the offset clock: due time-locks fire and idle sessions reseal on refresh.
            await vault.refresh()
            status()
        case "quit":
            // One launch: optionally open an item "until this app quits", then terminate the way
            // AppKit does, by posting `willTerminateNotification` to the adapter's observer.
            if let name = o.values["open"] {
                try await vault.open(id: try item(name).id, mode: o.values["mode"] == "view" ? .view : .edit, window: .untilQuit,
                                     ownerKey: o.values["key"].map(OwnerKeyFormat.clean) ?? "")
                let entry = try item(name)
                print("before-quit name=\(entry.name) open=\(entry.state.light == .open) seals-on-quit=\(entry.sealsWhenAppQuits)")
            }
            NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApplication.shared)
            await vault.refresh()
            status()
        case "render":
            guard let dir = o.positional.first else { throw BarrierError.message("usage: render <dir> [--select <item>]") }
            try LiveRenderer.render(vault: vault, controller: controller, to: dir, select: o.values["select"], now: clock())
        default:
            throw BarrierError.message("unknown --prove-vault command \(o.command)")
        }
    }
}

/// The real-data counterpart of `DesignRenderer`: every vault screen from the live store,
/// headlessly, for the visual-match pass against the mockups.
enum LiveRenderer {
    @MainActor
    static func render(vault: LiveVaultStore, controller: BarrierController, to dir: String, select: String?, now: Date) throws {
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let config = try? controller.loadConfig()
        let snapshot = config.map {
            DashboardSnapshot.make(config: $0, processes: [], mayRead: { _, _ in false }, isLocked: { _ in false }, isMounted: { _ in false },
                                   folderOwner: { _ in Int(getuid()) }, events: [], appExists: { _ in false }, now: now)
        } ?? DashboardSnapshot(folders: [], activity: [], launchTools: [], events: [], accent: .protected)
        let sample = AppSample(config: config, configLoadError: nil, snapshot: snapshot, rootInstalled: false, rootRunning: false,
                               userWatcherRunning: false, rootConfigOutOfDate: false, autostartEnabled: false, logPath: Paths.eventLogPath)
        let model = AppModel(controller: controller, frozenSample: sample, vault: vault)
        vault.barrier = AppModel.barrierFacts(sample, browserBlockedFileCount: AppModel.browserBlockedFileCount())
        let selected = select.flatMap { name in vault.items.first { $0.name == name } } ?? vault.items.dropFirst().first
        let timeLocked = vault.timeLockedItems.first
        model.selectedItemID = selected?.id
        model.selectedTimeLockID = timeLocked?.id

        func shell(_ section: AppSection, sheet: VaultSheet? = nil, width: CGFloat = PreviewHost.width) -> AnyView {
            model.section = section
            model.sheet = sheet
            return AnyView(AppShell(model: model, store: vault)
                .overlay(alignment: .topLeading) { TrafficLights() }
                .frame(width: width, height: PreviewHost.height)
                .environment(\.referenceDate, now)
                .preferredColorScheme(.dark))
        }
        var screens: [(String, () -> AnyView)] = [
            ("01-vault", { shell(.vault) }),
            ("04-owner-key-setup", { AnyView(OwnerKeySetupView(model: model, store: vault, key: PreviewVaultStore.sampleKey)
                .overlay(alignment: .topLeading) { TrafficLights() }
                .frame(width: PreviewHost.width, height: PreviewHost.height).environment(\.referenceDate, now).preferredColorScheme(.dark)) }),
            ("07-timelock-view", { shell(.timeLocks) }),
            ("08-menubar", { AnyView(MenuBarPopover(model: model, store: vault, openApp: {})
                .frame(width: 336).environment(\.referenceDate, now).preferredColorScheme(.dark)) }),
            ("09-activity", { shell(.activity) }),
            ("12-owner-key", { shell(.ownerKey) }),
            ("13-settings", { shell(.settings) }),
            ("15-vault-900w", { shell(.vault, width: 900) }),
        ]
        if let selected {
            screens.append(("03-move-out", { shell(.vault, sheet: .moveOut(itemID: selected.id)) }))
            screens.append(("05-owner-key-unlock", { shell(.vault, sheet: .unlock(itemID: selected.id)) }))
            screens.append(("06-timelock-create", { shell(.timeLocks, sheet: .timeLock(itemID: selected.id)) }))
        }
        screens.append(("02-move-in", { shell(.vault, sheet: .moveIn(sourcePath: PreviewHost.sampleSourcePath)) }))
        for (name, make) in screens {
            let renderer = ImageRenderer(content: make().environment(\.staticRender, true))
            renderer.scale = 1
            renderer.isOpaque = true
            guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
                throw BarrierError.message("render failed: \(name)")
            }
            let path = (dir as NSString).appendingPathComponent(name + ".png")
            try png.write(to: URL(fileURLWithPath: path))
            print("rendered=\(path)")
        }
    }
}

#endif
