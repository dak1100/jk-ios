import Foundation
import CryptoKit
import Security

/// The phone's P-256 command key. The private key lives in the Secure Enclave and
/// never leaves it; we only keep CryptoKit's encrypted handle (dataRepresentation),
/// which is useless on any other device. Usable after the first unlock since the
/// iPhone booted, also while the phone is locked (no Face ID prompt).
enum CommandKey {
    private static let blobKey = "commandKeyBlob"

    enum KeyError: Error, CustomStringConvertible {
        case noSecureEnclave
        case accessControl
        var description: String {
            switch self {
            case .noSecureEnclave: return "This iPhone has no Secure Enclave"
            case .accessControl: return "Could not create key access control"
            }
        }
    }

    private static var cached: SecureEnclave.P256.Signing.PrivateKey?
    private static var cachedFingerprint: String?

    static var exists: Bool { UserDefaults.standard.data(forKey: blobKey) != nil }

    /// Loads the key, creating it the first time.
    static func load() throws -> SecureEnclave.P256.Signing.PrivateKey {
        if let k = cached { return k }
        guard SecureEnclave.isAvailable else { throw KeyError.noSecureEnclave }
        if let blob = UserDefaults.standard.data(forKey: blobKey) {
            let k = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob)
            cached = k
            return k
        }
        var cfError: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &cfError)
        else { throw cfError?.takeRetainedValue() ?? KeyError.accessControl }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        UserDefaults.standard.set(key.dataRepresentation, forKey: blobKey)
        cached = key
        return key
    }

    /// 65-byte uncompressed public key (0x04 | X | Y), as sent in 0x48 ENROLL_BEGIN.
    static func publicKey() throws -> Data {
        try load().publicKey.x963Representation
    }

    /// ECDSA P-256 over SHA-256 of `message`; returns raw r||s (64 B).
    static func sign(_ message: Data) throws -> Data {
        try load().signature(for: message).rawRepresentation
    }

    /// Short fingerprint of the public key for the screen/log (first 4 B of SHA-256).
    static func fingerprint() -> String {
        if let f = cachedFingerprint { return f }
        guard let pub = try? publicKey() else { return "—" }
        let f = SHA256.hash(data: pub).prefix(4).map { String(format: "%02X", $0) }.joined()
        cachedFingerprint = f
        return f
    }

    /// Deletes the key handle (the Secure Enclave key becomes unreachable).
    static func reset() {
        UserDefaults.standard.removeObject(forKey: blobKey)
        cached = nil
        cachedFingerprint = nil
    }
}
