import Foundation
import CryptoKit

/// The owner key: the one secret the human holds and the AI never touches. Generated once at
/// first run, shown once, written down somewhere that is not this Mac. Every vault item's image
/// password is wrapped to a Curve25519 key pair derived from it, so *creating* an item needs only
/// the public half (which lives in the registry) while *opening* or *moving out* needs the human
/// to type the key. There is no Touch ID path any more: a key is something you hold, a fingerprint
/// is something on this Mac (design decision 2026-09-15).
///
/// Format: 25 characters in five groups of five, from an alphabet without 0/O, 1/I/l (32 symbols,
/// so 5 bits each and 125 bits in total). Dashes, spaces and case are ignored on input.
public struct OwnerKey: Equatable {
    /// 24 letters (A–Z without I and O) + 8 digits (2–9): exactly 32 symbols, so a uniformly
    /// random 5-bit value picks one without bias.
    public static let alphabet: [Character] = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public static let length = 25
    public static let groupLength = 5

    /// The 25 canonical (upper-case, alphabet-only) characters.
    public let characters: String

    private init(canonical: String) { characters = canonical }

    /// A fresh key from `SecRandomCopyBytes`; `random` is injectable only so tests can prove the
    /// alphabet mapping, never used in production.
    public static func generate(random: (Int) -> [UInt8] = OwnerKey.secureRandom) -> OwnerKey {
        let bytes = random(length)
        precondition(bytes.count == length, "random source returned \(bytes.count) bytes, need \(length)")
        return OwnerKey(canonical: String(bytes.map { alphabet[Int($0 & 0x1f)] }))
    }

    public static func secureRandom(_ n: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &bytes)
        return bytes
    }

    /// Parse what a human typed: case-insensitive, separators ignored. Nil when the result is not
    /// 25 characters of the alphabet.
    public init?(_ typed: String) {
        var out = ""
        for ch in typed.uppercased() {
            if ch == "-" || ch == " " || ch == "\t" || ch == "\n" || ch == "\r" { continue }
            guard OwnerKey.alphabet.contains(ch) else { return nil }
            out.append(ch)
        }
        guard out.count == OwnerKey.length else { return nil }
        characters = out
    }

    /// `XXXXX-XXXXX-XXXXX-XXXXX-XXXXX`, the form shown to the human.
    public var formatted: String {
        var groups: [String] = []
        var rest = Substring(characters)
        while !rest.isEmpty {
            groups.append(String(rest.prefix(OwnerKey.groupLength)))
            rest = rest.dropFirst(OwnerKey.groupLength)
        }
        return groups.joined(separator: "-")
    }

    static let kdfSalt = Data("ai-barrier owner key v1".utf8)

    /// The Curve25519 private key derived from this owner key and the registry's per-store salt.
    /// Deterministic, so typing the key on any machine that has the registry reproduces it.
    public func privateKey(salt: Data) -> Curve25519.KeyAgreement.PrivateKey {
        let ikm = SymmetricKey(data: Data(characters.utf8))
        let derived = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: OwnerKey.kdfSalt + salt,
                                            info: Data("curve25519".utf8), outputByteCount: 32)
        let raw = derived.withUnsafeBytes { Data($0) }
        // 32 bytes is always a valid Curve25519 scalar (clamped internally by CryptoKit).
        return try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
    }

    public func publicKeyData(salt: Data) -> Data { privateKey(salt: salt).publicKey.rawRepresentation }
}

/// What the registry keeps about the owner key: only the public half and the salt. Verifying a
/// typed key is deriving its public half and comparing; there is no hash to brute-force
/// separately and nothing here lets anyone open an item.
public struct OwnerKeyRecord: Codable, Equatable {
    public var version: Int
    public var salt: Data
    public var publicKey: Data
    public var createdAt: Date

    public init(version: Int = 1, salt: Data, publicKey: Data, createdAt: Date) {
        self.version = version; self.salt = salt; self.publicKey = publicKey; self.createdAt = createdAt
    }

    public static func make(for key: OwnerKey, now: Date, random: (Int) -> [UInt8] = OwnerKey.secureRandom) -> OwnerKeyRecord {
        let salt = Data(random(16))
        return OwnerKeyRecord(salt: salt, publicKey: key.publicKeyData(salt: salt), createdAt: now)
    }

    public func matches(_ key: OwnerKey) -> Bool {
        // Constant-time compare: the public key is not secret, but keep the habit.
        let mine = [UInt8](publicKey), theirs = [UInt8](key.publicKeyData(salt: salt))
        guard mine.count == theirs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<mine.count { diff |= mine[i] ^ theirs[i] }
        return diff == 0
    }
}

/// A typed-and-verified owner key: the private half, held only for the duration of one operation.
/// Never stored, never logged; `description` deliberately hides everything.
public struct OwnerUnlock: CustomStringConvertible {
    let privateKey: Curve25519.KeyAgreement.PrivateKey
    public let key: OwnerKey
    public var description: String { "OwnerUnlock(<redacted>)" }
}
