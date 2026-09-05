import AppKit
import Carbon
import Foundation

private final class LauncherDelegate: NSObject, NSApplicationDelegate {
    private let info = Bundle.main.infoDictionary ?? [:]
    private var launched = false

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
            launch(arguments)
            return
        }
        // A URL launch starts the application and delivers GetURL separately. Give that event a
        // brief chance to arrive before treating an argument-free start as Spotlight/open -a.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.launch([])
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        launch(filenames)
        sender.reply(toOpenOrPrint: .success)
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let value = event.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue else {
            terminate(2, "AI Barrier launcher received a GetURL event without a URL")
        }
        launch([value])
    }

    private func launch(_ passthrough: [String]) {
        guard !launched else { return }
        launched = true
        guard let barrier = info["AIBarrierExecutablePath"] as? String,
              let tool = info["AIBarrierToolID"] as? String else {
            terminate(2, "AI Barrier launcher bundle is missing its launch configuration")
        }
        var arguments = ["launch", tool]
        if let config = info["AIBarrierConfigPath"] as? String, !config.isEmpty {
            arguments += ["--config", config]
        }
        arguments.append("--")
        arguments += passthrough

        let process = Process()
        process.executableURL = URL(fileURLWithPath: barrier)
        process.arguments = arguments
        if let home = info["AIBarrierHome"] as? String, !home.isEmpty {
            var environment = ProcessInfo.processInfo.environment
            environment["AI_BARRIER_HOME"] = home
            process.environment = environment
        }
        do {
            try process.run()
            NSApplication.shared.terminate(nil)
        } catch {
            terminate(1, "AI Barrier launcher could not start \(barrier): \(error)")
        }
    }

    private func terminate(_ status: Int32, _ message: String) -> Never {
        FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
        exit(status)
    }
}

let application = NSApplication.shared
application.setActivationPolicy(.prohibited)
private let delegate = LauncherDelegate()
application.delegate = delegate
application.run()
