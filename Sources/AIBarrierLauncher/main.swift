import AIBarrierKit
import AppKit
import Carbon
import Foundation

private func fail(_ status: Int32, _ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(status)
}

private func log(_ message: String) {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
}

private func environmentBlock(home: String?) -> [String: String] {
    var environment = ProcessInfo.processInfo.environment
    if let home, !home.isEmpty { environment["AI_BARRIER_HOME"] = home }
    return environment
}

/// The Dock launcher's path: replace this process with `ai-barrier launch`, so the pid a Dock tile
/// was started under is the pid that ends up running the real app.
private func execBarrier(_ invocation: LauncherInvocation, passthrough: [String]) -> Never {
    let barrier = resolveBarrier(invocation)
    let argv = [barrier] + invocation.arguments(passthrough: passthrough)
    var cargs = argv.map { strdup($0) } + [nil]
    var cenv = environmentBlock(home: invocation.home).map { strdup("\($0.key)=\($0.value)") } + [nil]
    execve(barrier, &cargs, &cenv)
    fail(1, "AI Barrier launcher could not exec \(barrier): \(String(cString: strerror(errno)))")
}

/// The recorded path is where `ai-barrier` was at install time; an upgrade can move it (Homebrew
/// deletes the whole versioned Cellar directory). Resolve it again on every launch.
private func resolveBarrier(_ invocation: LauncherInvocation) -> String {
    guard let found = invocation.resolvedBarrier() else {
        fail(1, "AI Barrier launcher could not find ai-barrier; tried "
            + invocation.barrierCandidates(pathEnv: ProcessInfo.processInfo.environment["PATH"]).joined(separator: ", ")
            + ". Reinstall the wrapper with `ai-barrier launcher install`.")
    }
    return found
}

/// The takeover wrapper's path: spawn `ai-barrier launch` as a child, because this process has to
/// stay an NSApplication long enough to receive the GetURL Apple Event a URL launch delivers.
private func spawnBarrier(_ invocation: LauncherInvocation, passthrough: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: resolveBarrier(invocation))
    process.arguments = invocation.arguments(passthrough: passthrough)
    if invocation.home != nil { process.environment = environmentBlock(home: invocation.home) }
    try process.run()
}

private final class LauncherDelegate: NSObject, NSApplicationDelegate {
    private let invocation: LauncherInvocation
    private let relay = LauncherRelay()
    /// Long enough that a GetURL Apple Event normally arrives first, short enough that Spotlight
    /// feels immediate. Correctness does not rest on it: a later GetURL is forwarded separately.
    private let idleDeadline: TimeInterval = 0.25

    init(invocation: LauncherInvocation) { self.invocation = invocation }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass),
            andEventID: AEEventID(kAEGetURL)
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if !arguments.isEmpty {
            apply(relay.handle(.launchArguments(arguments)))
            return
        }
        // A URL launch starts the application and delivers GetURL separately. Give that event a
        // brief chance to arrive before treating an argument-free start as Spotlight/open -a.
        DispatchQueue.main.asyncAfter(deadline: .now() + idleDeadline) { [weak self] in
            guard let self else { return }
            self.apply(self.relay.handle(.idleDeadline))
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        apply(relay.handle(.reopen))
        return true
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        apply(relay.handle(.openFiles(filenames)))
        sender.reply(toOpenOrPrint: .success)
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let value = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else {
            fail(2, "AI Barrier launcher received a GetURL event without a URL")
        }
        apply(relay.handle(.url(value)))
    }

    private func apply(_ outcome: LauncherRelay.Outcome) {
        if let note = outcome.note { log(note) }
        if let passthrough = outcome.passthrough {
            do { try spawnBarrier(invocation, passthrough: passthrough) }
            catch { fail(1, "AI Barrier launcher could not start \(invocation.barrier): \(error)") }
        }
        guard let delay = outcome.terminateAfter else { return }
        // A fallback launch keeps the wrapper alive for the grace window so a GetURL that lost the
        // race is still forwarded; a forwarded launch ends it right away.
        if delay <= 0 { NSApplication.shared.terminate(nil) }
        else { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { NSApplication.shared.terminate(nil) } }
    }
}

// A diagnostic for a human holding a binary and asking what it is. It must never be reachable from
// a LaunchServices launch, which passes documents rather than flags and inherits whatever the
// per-user launchd environment happens to hold, so it keys off this exact lone argument only.
if Array(CommandLine.arguments.dropFirst()) == [Installers.launcherIdentityFlag] {
    print(Installers.launcherHelperMarker)
    exit(0)
}

private let info = Bundle.main.infoDictionary ?? [:]
guard let invocation = LauncherInvocation.from(info: info) else {
    fail(2, "AI Barrier launcher bundle is missing its launch configuration")
}
if info[Installers.takeoverMarkerKey] as? Bool != true {
    execBarrier(invocation, passthrough: Array(CommandLine.arguments.dropFirst()))
}
let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
private let delegate = LauncherDelegate(invocation: invocation)
application.delegate = delegate
application.run()
