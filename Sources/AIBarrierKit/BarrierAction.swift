import Foundation

/// What a long-running window action produced. The owner key (`recoveryKey`, named before M8
/// replaced the per-image recovery key) is printed once and never again, so a step that fails
/// *after* the vault exists must still hand the key back: the error and the key are independent
/// results, not alternatives.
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

/// Sequences the two modals an action can produce. SwiftUI presents at most one at a time and
/// drops the loser, so the owner key — printed once, ever — is shown first and the error waits
/// until the human has acknowledged it.
public struct ActionPresentation: Equatable {
    private var pendingKeys: [String] = []
    public private(set) var error: String?
    private var deferredError: String?

    public init() {}

    /// The key currently awaiting acknowledgement. Keys queue rather than replace each other: one
    /// is printed once, ever, so a second action can never overwrite an unread one.
    public var recoveryKey: String? { pendingKeys.first }

    public mutating func present(recoveryKey key: String?, error message: String?) {
        if let key { pendingKeys.append(key) }
        guard pendingKeys.isEmpty else {
            error = nil
            if let message { deferredError = message }
            return
        }
        error = message
    }

    public mutating func acknowledgeRecoveryKey() {
        if !pendingKeys.isEmpty { pendingKeys.removeFirst() }
        guard pendingKeys.isEmpty else {
            error = nil
            return
        }
        error = deferredError
        deferredError = nil
    }

    public mutating func dismissError() { error = nil }

    /// A new action is starting: an error queued behind an unacknowledged key belongs to the
    /// finished action and must not surface after it.
    public mutating func beginAction() {
        error = nil
        deferredError = nil
    }
}

/// The one place the CLI, the app bundle and `doctor` agree on what "this build" is.
/// `scripts/barrier-version.sh` reads this literal, so the formula, the app bundle, the release
/// archives and the workflow all package exactly the version the binaries report.
public enum BarrierVersion {
    public static let current = "1.0.0"
}
