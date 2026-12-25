import CryptoKit
import Foundation
@testable import KeeForge

struct NotAP256Key: Error {}

/// The P-256 key in a stored PEM, for tests about passkeys KeeForge itself writes.
func p256Key(pem: String) throws -> P256.Signing.PrivateKey {
    guard case .es256(let key) = try PasskeySigningKey(pem: pem) else { throw NotAP256Key() }
    return key
}
