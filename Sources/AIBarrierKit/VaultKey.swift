import Foundation
import CryptoKit
import LocalAuthentication
import Security

/// The vault password, wrapped so that only this Mac's Secure Enclave, after a human-presence
/// check, can unwrap it.
///
/// Why not the keychain: an ad-hoc or self-signed binary cannot store anything behind a
/// `SecAccessControl` — every such `SecItemAdd` fails with `errSecMissingEntitlement` (-34018), and
/// adding the `keychain-access-groups` entitlement to an ad-hoc signature gets the process killed
/// by AMFI. Both need a provisioning profile, i.e. the paid Developer Program (docs/FINDINGS.md
/// §15). A Secure Enclave key created through CryptoKit needs no entitlement, its
/// `dataRepresentation` is a blob the SE wrapped with its own device key (useless on any other
/// Mac and without the enrolled fingerprint), and it works unchanged across rebuilds of the
/// binary because nothing is tied to the code signature.
///
/// Scheme: SE P-256 key K (ACL: private-key usage + the configured presence flag). Wrap = ECDH
/// between an ephemeral P-256 key and K's public key → HKDF-SHA256 → ChaChaPoly seal of the
/// password. Unwrap = ECDH with K, which is the operation the SE gates behind Touch ID.
public struct WrappedSecret: Codable, Equatable {
    public var version: Int
    /// `SecureEnclave.P256.KeyAgreement.PrivateKey.dataRepresentation`.
    public var keyBlob: Data
    public var ephemeralPublicKey: Data
    /// `ChaChaPoly.SealedBox.combined`.
    public var box: Data
    public var presence: String
    public var createdAt: String

    public init(version: Int = 1, keyBlob: Data, ephemeralPublicKey: Data, box: Data, presence: String, createdAt: String) {
        self.version = version; self.keyBlob = keyBlob; self.ephemeralPublicKey = ephemeralPublicKey
        self.box = box; self.presence = presence; self.createdAt = createdAt
    }
}

public enum VaultKey {
    /// Which check the Secure Enclave performs before it will unwrap.
    public enum Presence: String {
        case biometry = "biometry"
        case biometryOrPassword = "biometry-or-password"
        /// No human check: only for unit tests of the wrap/unwrap mechanics. Never reachable from
        /// config (`VaultPresence` has no such case).
        case none = "none"

        var flags: SecAccessControlCreateFlags {
            switch self {
            case .biometry: return [.privateKeyUsage, .biometryCurrentSet]
            case .biometryOrPassword: return [.privateKeyUsage, .userPresence]
            case .none: return [.privateKeyUsage]
            }
        }
        public init(_ p: VaultPresence) {
            switch p { case .biometry: self = .biometry; case .biometryOrPassword: self = .biometryOrPassword }
        }
    }

    static let salt = "ai-barrier vault v1".data(using: .utf8)!

    public static var secureEnclaveAvailable: Bool { SecureEnclave.isAvailable }

    /// Whether Touch ID can be used right now, and why not otherwise ("Biometry is not enrolled").
    public static func biometryStatus() -> (usable: Bool, detail: String) {
        let ctx = LAContext()
        var err: NSError?
        if ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) { return (true, "Touch ID available") }
        return (false, err?.localizedDescription ?? "biometrics unavailable")
    }

    public static func wrap(secret: Data, presence: Presence) throws -> WrappedSecret {
        guard SecureEnclave.isAvailable else { throw BarrierError.message("this Mac has no Secure Enclave; the vault needs one") }
        var cfErr: Unmanaged<CFError>?
        guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, presence.flags, &cfErr) else {
            throw BarrierError.message("access control: \(cfErr.map { "\($0.takeRetainedValue())" } ?? "?")")
        }
        let key: SecureEnclave.P256.KeyAgreement.PrivateKey
        do { key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: ac) }
        catch { throw BarrierError.message("Secure Enclave key: \(describe(error))") }
        let eph = P256.KeyAgreement.PrivateKey()
        let shared = try eph.sharedSecretFromKeyAgreement(with: key.publicKey)
        let sym = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data(), outputByteCount: 32)
        let box = try ChaChaPoly.seal(secret, using: sym)
        return WrappedSecret(keyBlob: key.dataRepresentation, ephemeralPublicKey: eph.publicKey.rawRepresentation, box: box.combined,
                             presence: presence.rawValue, createdAt: ISO8601DateFormatter().string(from: Date()))
    }

    /// Unwrap; the Secure Enclave evaluates the key's ACL through `context` (Touch ID prompt with
    /// `reason`). With `context.interactionNotAllowed` set this never prompts and throws instead.
    public static func unwrap(_ w: WrappedSecret, context: LAContext, reason: String) throws -> Data {
        guard w.version == 1 else { throw BarrierError.message("unknown vaultkey version \(w.version)") }
        context.localizedReason = reason
        let key: SecureEnclave.P256.KeyAgreement.PrivateKey
        do { key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: w.keyBlob, authenticationContext: context) }
        catch { throw BarrierError.message("Secure Enclave key: \(describe(error))") }
        let ephPub = try P256.KeyAgreement.PublicKey(rawRepresentation: w.ephemeralPublicKey)
        let shared: SharedSecret
        do { shared = try key.sharedSecretFromKeyAgreement(with: ephPub) }
        catch { throw BarrierError.message(describe(error)) }
        let sym = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: Data(), outputByteCount: 32)
        do { return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: w.box), using: sym) }
        catch { throw BarrierError.message("vaultkey is corrupt (authentication tag mismatch)") }
    }

    /// Human-readable LocalAuthentication / Security errors.
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == LAError.errorDomain || ns.domain == "com.apple.LocalAuthentication" {
            switch LAError.Code(rawValue: ns.code) {
            case .userCancel: return "cancelled"
            case .userFallback: return "password fallback chosen but not allowed for this vault"
            case .biometryNotEnrolled: return "no fingerprint is enrolled for this user (System Settings › Touch ID & Password)"
            case .biometryNotAvailable: return "Touch ID is not available on this Mac"
            case .biometryLockout: return "Touch ID is locked out; unlock the Mac with your password first"
            case .authenticationFailed: return "authentication failed"
            case .notInteractive: return "a human check is required and this process cannot prompt (no UI session)"
            default: break
            }
            if ns.code == -1000, ns.localizedDescription.contains("catacomb") { return "no fingerprint is enrolled for this user (System Settings › Touch ID & Password)" }
        }
        return ns.localizedDescription
    }

    // MARK: On disk

    public static func save(_ w: WrappedSecret, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(w).write(to: URL(fileURLWithPath: path), options: .atomic)
        chmod(path, 0o600)
    }

    public static func load(_ path: String) throws -> WrappedSecret {
        guard let data = FileManager.default.contents(atPath: path) else { throw BarrierError.message("no vault key at \(path)") }
        return try JSONDecoder().decode(WrappedSecret.self, from: data)
    }
}
