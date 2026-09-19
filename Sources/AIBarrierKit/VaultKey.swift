import Foundation
import CryptoKit

/// An image password wrapped to the owner key (M8) — ECIES: an ephemeral Curve25519 key agrees
/// with the owner's public key, HKDF-SHA256 derives a ChaChaPoly key, the password is sealed.
/// Wrapping needs only the public half from the registry (so `move in` never asks for the key);
/// unwrapping needs the private half, i.e. the human typing the owner key.
///
/// Version 1 of this file was the M2 Secure Enclave + Touch ID wrap. That path is gone (the owner
/// key replaced biometrics, decision 2026-09-15); a v1 file is recognised only so `doctor` and
/// `vault rewrap` can say "this image still needs its M2 recovery key typed once".
public struct WrappedSecret: Codable, Equatable {
    public var version: Int
    public var ephemeralPublicKey: Data
    /// `ChaChaPoly.SealedBox.combined`.
    public var box: Data
    public var createdAt: String

    public static let currentVersion = 2

    public init(version: Int = WrappedSecret.currentVersion, ephemeralPublicKey: Data, box: Data, createdAt: String) {
        self.version = version; self.ephemeralPublicKey = ephemeralPublicKey; self.box = box; self.createdAt = createdAt
    }

    enum CodingKeys: String, CodingKey { case version, ephemeralPublicKey, box, createdAt }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        ephemeralPublicKey = try c.decodeIfPresent(Data.self, forKey: .ephemeralPublicKey) ?? Data()
        box = try c.decodeIfPresent(Data.self, forKey: .box) ?? Data()
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt) ?? ""
    }

    /// An M2 Secure Enclave wrap that only Touch ID could have opened.
    public var isLegacy: Bool { version < WrappedSecret.currentVersion }
}

public enum VaultKey {
    static let hkdfSalt = Data("ai-barrier vault v2".utf8)
    static let hkdfInfo = Data("image password".utf8)

    /// Wrap `secret` to the owner's public key. No human is needed.
    public static func wrap(secret: Data, toOwner publicKey: Data) throws -> WrappedSecret {
        let owner: Curve25519.KeyAgreement.PublicKey
        do { owner = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: publicKey) }
        catch { throw BarrierError.message("owner public key is corrupt: \(error)") }
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let shared = try eph.sharedSecretFromKeyAgreement(with: owner)
        let sym = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: hkdfSalt, sharedInfo: hkdfInfo, outputByteCount: 32)
        let box = try ChaChaPoly.seal(secret, using: sym)
        return WrappedSecret(ephemeralPublicKey: eph.publicKey.rawRepresentation, box: box.combined,
                             createdAt: ISO8601DateFormatter().string(from: Date()))
    }

    /// Unwrap with the typed-and-verified owner key.
    public static func unwrap(_ w: WrappedSecret, with unlock: OwnerUnlock) throws -> Data {
        guard !w.isLegacy else {
            throw BarrierError.message("this key file is the M2 Touch ID wrap (version \(w.version)); `ai-barrier vault rewrap` it with the image's recovery key once")
        }
        guard w.version == WrappedSecret.currentVersion else { throw BarrierError.message("unknown vaultkey version \(w.version)") }
        let ephPub: Curve25519.KeyAgreement.PublicKey
        do { ephPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: w.ephemeralPublicKey) }
        catch { throw BarrierError.message("vaultkey is corrupt (ephemeral key)") }
        let shared = try unlock.privateKey.sharedSecretFromKeyAgreement(with: ephPub)
        let sym = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: hkdfSalt, sharedInfo: hkdfInfo, outputByteCount: 32)
        do { return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: w.box), using: sym) }
        catch { throw BarrierError.message("vaultkey does not open with this owner key (authentication tag mismatch)") }
    }

    // MARK: Symmetric seal under the store secret (time-lock-only items, see VaultStore)

    public static func seal(_ secret: Data, storeSecret: Data) throws -> Data {
        try ChaChaPoly.seal(secret, using: symmetricKey(storeSecret)).combined
    }

    public static func open(_ sealed: Data, storeSecret: Data) throws -> Data {
        do { return try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: sealed), using: symmetricKey(storeSecret)) }
        catch { throw BarrierError.message("the store secret does not open this item (keychain item replaced?); `ai-barrier vault key repair`") }
    }

    static func symmetricKey(_ storeSecret: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: storeSecret), salt: hkdfSalt,
                               info: Data("store secret".utf8), outputByteCount: 32)
    }

    // MARK: On disk (M2 folder vaults keep their wrap in `<image>.vaultkey`)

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
