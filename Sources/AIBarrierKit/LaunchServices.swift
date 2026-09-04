import Foundation

/// Narrow adapter around macOS's LaunchServices registration tool. Callers inject `Runner` in
/// tests so registration behavior is verified without touching the live per-user database.
public enum LaunchServices {
    public static let executable = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

    public struct CommandResult: Equatable {
        public var status: Int32
        public var output: String

        public init(status: Int32, output: String) {
            self.status = status
            self.output = output
        }
    }

    public typealias Runner = ([String]) -> CommandResult

    public static func run(_ args: [String]) -> CommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return CommandResult(status: 127, output: "\(error)")
        }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return CommandResult(status: process.terminationStatus, output: output)
    }

    public static func require(_ args: [String], runner: Runner = LaunchServices.run) throws {
        let result = runner(args)
        guard result.status == 0 else {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw BarrierError.message("lsregister \(args.joined(separator: " ")) failed (\(result.status))\(detail.isEmpty ? "" : ": \(detail)")")
        }
    }
}
