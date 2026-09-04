import Foundation

/// What a long-running window action produced. A vault's recovery key is printed once and never
/// again, so a step that fails *after* the vault exists must still hand the key back: the error and
/// the key are independent results, not alternatives.
public struct ActionOutcome {
    public var recoveryKey: String?
    public var error: Error?

    public init(recoveryKey: String? = nil, error: Error? = nil) {
        self.recoveryKey = recoveryKey
        self.error = error
    }
}

public enum BarrierAction {
    /// Run `work`, keeping anything it published before it threw. `publish` is safe to call from
    /// whatever thread the work runs on.
    public static func run(_ work: (_ publish: @escaping (String) -> Void) throws -> Void) -> ActionOutcome {
        let relay = RecoveryKeyRelay()
        var failure: Error?
        do { try work(relay.publish) } catch { failure = error }
        return ActionOutcome(recoveryKey: relay.key, error: failure)
    }
}

final class RecoveryKeyRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    func publish(_ key: String) {
        lock.lock()
        stored = key
        lock.unlock()
    }

    var key: String? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// The one place the CLI, the app bundle and `doctor` agree on what "this build" is.
public enum BarrierVersion {
    public static let current = "1.0.0"
}
