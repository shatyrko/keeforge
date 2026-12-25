import CryptoKit
import Foundation
import Security

/// Cryptographic operations for passkey (WebAuthn) authentication.
enum PasskeyCrypto: Sendable {
    static let assertionFlags: UInt8 = 0x1D
    static let registrationFlags: UInt8 = 0x5D

    /// KeeForge product AAGUID: FF55D8C0-F4FB-4016-9FDD-56DBBD251802 (stable forever).
    static let aaguid = Data([
        0xFF, 0x55, 0xD8, 0xC0, 0xF4, 0xFB, 0x40, 0x16,
        0x9F, 0xDD, 0x56, 0xDB, 0xBD, 0x25, 0x18, 0x02,
    ])

    // MARK: - Assertion signing

    /// Sign a WebAuthn assertion (authenticator data + client data hash).
    ///
    /// - Parameters:
    ///   - relyingPartyID: The relying party identifier (used to compute RP ID hash).
    ///   - clientDataHash: The SHA-256 hash of the client data JSON (provided by the system).
    ///   - counter: The signature counter value (KeePassXC always uses 0).
    ///   - signingKey: The credential's private key; its type decides the signature.
    /// - Returns: A tuple of (authenticatorData, signature).
    static func signAssertion(
        relyingPartyID: String,
        clientDataHash: Data,
        counter: UInt32 = 0,
        signingKey: PasskeySigningKey
    ) throws -> (authenticatorData: Data, signature: Data) {
        let authenticatorData = buildAuthenticatorData(
            relyingPartyID: relyingPartyID,
            counter: counter
        )

        // The signature is over: authenticatorData || clientDataHash
        return (authenticatorData, try signingKey.signature(for: authenticatorData + clientDataHash))
    }

    /// Build the authenticator data for an assertion.
    ///
    /// Format (37 bytes for assertion):
    ///   - rpIdHash: SHA-256 of RP ID (32 bytes)
    ///   - flags: 1 byte (UP | UV | BE | BS = 0x1D for assertions)
    ///   - signCount: 4 bytes big-endian
    static func buildAuthenticatorData(
        relyingPartyID: String,
        counter: UInt32 = 0,
        flags: UInt8 = assertionFlags
    ) -> Data {
        let rpIdHash = Data(SHA256.hash(data: Data(relyingPartyID.utf8)))
        var data = rpIdHash
        data.append(flags)
        var bigEndianCounter = counter.bigEndian
        data.append(Data(bytes: &bigEndianCounter, count: 4))
        return data
    }

    // MARK: - Registration

    static func generatePrivateKey() -> P256.Signing.PrivateKey {
        P256.Signing.PrivateKey()
    }

    static func generateCredentialID() throws -> Data {
        try SecureRandom.data(count: 32)
    }

    /// Build registration authenticator data with attested credential data.
    ///
    /// Format:
    ///   - rpIdHash: SHA-256 of RP ID (32 bytes)
    ///   - flags: 1 byte (UP | UV | AT | BE | BS = 0x5D)
    ///   - signCount: 4 bytes big-endian, zero
    ///   - AAGUID: 16 bytes
    ///   - credentialID length: 2 bytes big-endian
    ///   - credentialID
    ///   - COSE_Key of the P-256 public key
    static func buildRegistrationAuthenticatorData(
        relyingPartyID: String,
        credentialID: Data,
        publicKey: P256.Signing.PublicKey
    ) -> Data {
        var data = buildAuthenticatorData(
            relyingPartyID: relyingPartyID,
            counter: 0,
            flags: registrationFlags
        )
        data.append(aaguid)
        var credentialIDLength = UInt16(credentialID.count).bigEndian
        data.append(Data(bytes: &credentialIDLength, count: 2))
        data.append(credentialID)
        data.append(coseKey(for: publicKey))
        return data
    }

    /// Build a WebAuthn attestation object with "none" attestation:
    /// CBOR map {"fmt": "none", "attStmt": {}, "authData": bytes} in that key order.
    static func buildAttestationObject(
        relyingPartyID: String,
        credentialID: Data,
        privateKey: P256.Signing.PrivateKey
    ) -> Data {
        let authenticatorData = buildRegistrationAuthenticatorData(
            relyingPartyID: relyingPartyID,
            credentialID: credentialID,
            publicKey: privateKey.publicKey
        )
        var data = CBOR.mapHeader(count: 3)
        data.append(CBOR.textString("fmt"))
        data.append(CBOR.textString("none"))
        data.append(CBOR.textString("attStmt"))
        data.append(CBOR.mapHeader(count: 0))
        data.append(CBOR.textString("authData"))
        data.append(CBOR.byteString(authenticatorData))
        return data
    }

    /// COSE_Key (ES256, P-256) in canonical key order: {1: 2, 3: -7, -1: 1, -2: x, -3: y}.
    /// x and y are taken from the X9.63 representation (0x04 || x || y), 32 bytes each.
    private static func coseKey(for publicKey: P256.Signing.PublicKey) -> Data {
        let x963 = publicKey.x963Representation
        let x = Data(x963.dropFirst(1).prefix(32))
        let y = Data(x963.suffix(32))
        var data = CBOR.mapHeader(count: 5)
        data.append(CBOR.unsigned(1))
        data.append(CBOR.unsigned(2))
        data.append(CBOR.unsigned(3))
        data.append(CBOR.negative(-7))
        data.append(CBOR.negative(-1))
        data.append(CBOR.unsigned(1))
        data.append(CBOR.negative(-2))
        data.append(CBOR.byteString(x))
        data.append(CBOR.negative(-3))
        data.append(CBOR.byteString(y))
        return data
    }

    /// Minimal CBOR encoder covering only what registration output needs.
    /// Map keys are appended pre-ordered by the caller.
    private enum CBOR {
        static func header(major: UInt8, value: UInt64) -> Data {
            switch value {
            case 0..<24:
                Data([major << 5 | UInt8(value)])
            case 24..<0x100:
                Data([major << 5 | 24, UInt8(value)])
            case 0x100..<0x1_0000:
                Data([major << 5 | 25, UInt8(value >> 8), UInt8(value & 0xFF)])
            default:
                Data([
                    major << 5 | 26,
                    UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF),
                    UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF),
                ])
            }
        }

        static func unsigned(_ value: UInt64) -> Data {
            header(major: 0, value: value)
        }

        static func negative(_ value: Int64) -> Data {
            header(major: 1, value: UInt64(-1 - value))
        }

        static func byteString(_ bytes: Data) -> Data {
            header(major: 2, value: UInt64(bytes.count)) + bytes
        }

        static func textString(_ string: String) -> Data {
            let utf8 = Data(string.utf8)
            return header(major: 3, value: UInt64(utf8.count)) + utf8
        }

        static func mapHeader(count: Int) -> Data {
            header(major: 5, value: UInt64(count))
        }
    }
}

// MARK: - Signing keys

/// A passkey's private key, of any type KeePassXC creates. The key's own algorithm identifier
/// decides the type: a key read as another type would sign what the site refuses.
enum PasskeySigningKey: Sendable {
    /// COSE -7: ECDSA on P-256 with SHA-256, DER signature.
    case es256(P256.Signing.PrivateKey)
    /// COSE -8: pure Ed25519, 64-byte signature.
    case ed25519(Curve25519.Signing.PrivateKey)
    /// COSE -257: RSA PKCS#1 v1.5 with SHA-256. Holds the PKCS#1 key, checked on creation.
    case rs256(pkcs1: Data)

    /// PKCS#8 (`BEGIN PRIVATE KEY`), which KeePassXC and KeeForge write, or for P-256 also
    /// SEC1 (`BEGIN EC PRIVATE KEY`) and a bare 32-byte scalar.
    init(pem: String) throws {
        let stripped = pem
            .replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----BEGIN EC PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "-----END EC PRIVATE KEY-----", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let der = Data(base64Encoded: stripped) else { throw PasskeyError.invalidPEM }
        self = der.count == 32 ? .es256(try Self.p256Key(scalar: der)) : try Self(der: der)
    }

    /// A PKCS#8 or SEC1 key.
    init(der: Data) throws {
        guard let outer = DER.elements(of: der), outer.count == 1, outer[0].tag == DER.sequence,
              let fields = DER.elements(of: outer[0].content), fields.count >= 2, fields[0].tag == DER.integer
        else { throw PasskeyError.invalidKeyData }

        guard fields[1].tag == DER.sequence else {
            self = .es256(try Self.p256Key(sec1Fields: fields))
            return
        }
        // PKCS#8: version, AlgorithmIdentifier, OCTET STRING with the key in its algorithm's own form.
        guard fields.count >= 3, fields[2].tag == DER.octetString,
              let algorithm = DER.elements(of: fields[1].content), let identifier = algorithm.first,
              identifier.tag == DER.objectIdentifier
        else { throw PasskeyError.invalidKeyData }
        let key = fields[2].content
        switch identifier.content {
        case DER.ecPublicKey:
            guard algorithm.count == 2, algorithm[1].tag == DER.objectIdentifier, algorithm[1].content == DER.prime256v1,
                  let sec1 = DER.elements(of: key), sec1.count == 1, sec1[0].tag == DER.sequence,
                  let sec1Fields = DER.elements(of: sec1[0].content)
            else { throw PasskeyError.invalidKeyData }
            self = .es256(try Self.p256Key(sec1Fields: sec1Fields))
        case DER.ed25519:
            guard let seed = DER.elements(of: key), seed.count == 1, seed[0].tag == DER.octetString,
                  let privateKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed[0].content)
            else { throw PasskeyError.invalidKeyData }
            self = .ed25519(privateKey)
        case DER.rsaEncryption:
            _ = try Self.rsaKey(pkcs1: key)
            self = .rs256(pkcs1: key)
        default:
            throw PasskeyError.invalidKeyData
        }
    }

    func signature(for message: Data) throws -> Data {
        switch self {
        case .es256(let key):
            return try key.signature(for: message).derRepresentation
        case .ed25519(let key):
            return try key.signature(for: message)
        case .rs256(let pkcs1):
            guard let signature = SecKeyCreateSignature(
                try Self.rsaKey(pkcs1: pkcs1), .rsaSignatureMessagePKCS1v15SHA256, message as CFData, nil
            ) else { throw PasskeyError.signatureFailed }
            return signature as Data
        }
    }

    /// The key as PKCS#8 DER.
    var derRepresentation: Data {
        switch self {
        case .es256(let key):
            key.derRepresentation
        case .ed25519(let key):
            Self.pkcs8(algorithm: DER.element(DER.objectIdentifier, DER.ed25519),
                       key: DER.element(DER.octetString, key.rawRepresentation))
        case .rs256(let pkcs1):
            Self.pkcs8(algorithm: DER.element(DER.objectIdentifier, DER.rsaEncryption) + Data([0x05, 0x00]), key: pkcs1)
        }
    }

    var pemRepresentation: String {
        let base64 = derRepresentation.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN PRIVATE KEY-----\n\(base64)\n-----END PRIVATE KEY-----"
    }

    private static func pkcs8(algorithm: Data, key: Data) -> Data {
        DER.element(DER.sequence, DER.element(DER.integer, Data([0]))
            + DER.element(DER.sequence, algorithm) + DER.element(DER.octetString, key))
    }

    /// SEC1: version, private scalar, then optionally `[0]` curve and `[1]` public key.
    private static func p256Key(sec1Fields fields: [DER.Element]) throws -> P256.Signing.PrivateKey {
        guard fields.count >= 2, fields[0].tag == DER.integer, fields[1].tag == DER.octetString else {
            throw PasskeyError.invalidKeyData
        }
        if let curve = fields.first(where: { $0.tag == 0xA0 }),
           curve.content != DER.element(DER.objectIdentifier, DER.prime256v1) {
            throw PasskeyError.invalidKeyData
        }
        return try p256Key(scalar: fields[1].content)
    }

    private static func p256Key(scalar: Data) throws -> P256.Signing.PrivateKey {
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: scalar) else {
            throw PasskeyError.invalidKeyData
        }
        return key
    }

    /// Never added to a Keychain.
    private static func rsaKey(pkcs1: Data) throws -> SecKey {
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard let key = SecKeyCreateWithData(pkcs1 as CFData, attributes as CFDictionary, nil),
              SecKeyIsAlgorithmSupported(key, .sign, .rsaSignatureMessagePKCS1v15SHA256)
        else { throw PasskeyError.invalidKeyData }
        return key
    }

    /// Just enough DER for private keys.
    private enum DER {
        struct Element {
            let tag: UInt8
            let content: Data
        }

        static let integer: UInt8 = 0x02
        static let octetString: UInt8 = 0x04
        static let objectIdentifier: UInt8 = 0x06
        static let sequence: UInt8 = 0x30

        /// 1.2.840.10045.2.1
        static let ecPublicKey = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01])
        /// 1.2.840.10045.3.1.7
        static let prime256v1 = Data([0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07])
        /// 1.3.101.112
        static let ed25519 = Data([0x2B, 0x65, 0x70])
        /// 1.2.840.113549.1.1.1
        static let rsaEncryption = Data([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01])

        /// The elements side by side in `data`; nil unless they fill it exactly.
        static func elements(of data: Data) -> [Element]? {
            var rest = data[...]
            var elements: [Element] = []
            while let tag = rest.popFirst() {
                guard let first = rest.popFirst() else { return nil }
                var length = Int(first)
                if first & 0x80 != 0 {
                    let count = Int(first & 0x7F)
                    guard (1...3).contains(count), rest.count >= count else { return nil }
                    length = rest.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                    rest = rest.dropFirst(count)
                }
                guard rest.count >= length else { return nil }
                elements.append(Element(tag: tag, content: Data(rest.prefix(length))))
                rest = rest.dropFirst(length)
            }
            return elements
        }

        static func element(_ tag: UInt8, _ content: Data) -> Data {
            var header = [tag]
            if content.count < 0x80 {
                header.append(UInt8(content.count))
            } else {
                let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { $0.drop { $0 == 0 } }
                header.append(0x80 | UInt8(length.count))
                header.append(contentsOf: length)
            }
            return Data(header) + content
        }
    }
}

// MARK: - Errors

enum PasskeyError: Error, LocalizedError {
    case invalidPEM
    case invalidKeyData
    case keyCreationFailed
    case signatureFailed
    case credentialNotFound
    case missingPrivateKey

    var errorDescription: String? {
        switch self {
        case .invalidPEM: String(localized: "Invalid PEM-encoded private key")
        case .invalidKeyData: String(localized: "This passkey's private key is damaged or of an unsupported type")
        case .keyCreationFailed: String(localized: "Failed to create signing key")
        case .signatureFailed: String(localized: "Failed to sign assertion")
        case .credentialNotFound: String(localized: "Passkey credential not found")
        case .missingPrivateKey: String(localized: "Passkey entry is missing the private key")
        }
    }
}
