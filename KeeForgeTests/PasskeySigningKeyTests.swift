import CryptoKit
import Security
import XCTest
@testable import KeeForge

/// Sign-in with every passkey key type KeePassXC creates, checked with the public key alone, as a site does.
final class PasskeySigningKeyTests: XCTestCase {
    /// RFC 8410 section 10.3.
    static let ed25519PEM = """
    -----BEGIN PRIVATE KEY-----
    MC4CAQAwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
    -----END PRIVATE KEY-----
    """
    /// RFC 8410 section 10.1.
    static var ed25519PublicKey: Curve25519.Signing.PublicKey {
        get throws {
            try .init(rawRepresentation: XCTUnwrap(Data(base64Encoded: "Gb9ECWmEzf6FQbrBZ9w7lshQhqowtrbLDFw4rXAxZuE=")))
        }
    }
    /// A throwaway 2048-bit key from `openssl genpkey`.
    static let rsaPEM = """
    -----BEGIN PRIVATE KEY-----
    MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQCrmx6/AYiSb/6s
    gjAWEoEL6WpSe2LmZWGltnzlW5q96lCZKRyIFL0Y/LyjCyrKZqnP4+c67PI+AX1s
    YfzX3KArpgtl+Otnhp5uDKpqFZW7NZYlZmttp4rHaQ/5xBYmgtOQzKMfy0+JTbOM
    KggCBqZODud3oQH7GSg6BFnpELTE84nHi3Ci7xn+BrO+GBBTQo2PmiqpUqeHHlyy
    xirrIml6fTlD2Uhp5vqOzDK0BuqXsa3KFdxBWVXnwgjEGu7rBNtnaHCY9FtVM2el
    6QZ4kWZCz2MwvwD4eOzDtarXDszdt1ucW5AyOtIOa5UTymtG1XyRS2HGdEVOnIC9
    xUddNztPAgMBAAECggEAR9q8fYsVVgfKEg6zNtLJsSSr7dyXVVSXFg2670izmxkN
    ZYxm034njdpp3DVVVgm1ygQqMqy7ZAY4r9S5y+MoOA6fUDPx0df256qrAp+GIiz2
    cTOZAQG55PSTiWg3RCncj5F4LlxxsdLUvvhsgPiq0x1/g0JqM2tdwilHQoVJw/tr
    +dBilXdgftNivH/Xcv/+DGYaKoW+wVjFQP/P5Mkm8q5c+l2N5JS/LiWn5U6npqNq
    vM30XtRrzRk9j9G84X6oBrjT9A9/cEiLdm7MBV2Jo0TPGFujMkdraQmO+nYZjei+
    FgV+yT4RbDlJeSNerhkA+Y673GLjEc9sQjBxe74PLQKBgQDbqDv+ggVUeMagRf6n
    +ES/MogvinCZeXjhkQgGDTYRHASpdJHAclSC4wiaw3yWDOdoAuuLMH+vIALY4pRl
    8FXYvYJpPuba5NYwx/w48Kpmxc8zMIyT4obC+/rwrMATNyjcwnXZ1v39mG/9rGEb
    /JUyWzD1vTkZdIwyEpAXomowYwKBgQDH/6KecA9rOU32KwN2OD8Q9FsvOxz7sqDf
    Hehu3iWNfoSBh5TiXizV6bDoQeb2WY0mibkfVKLdt9rGnzxo/1o4Mbl8b4TiVYso
    M7dVoRNvtTZ1uUMiPFyGekHua84k8oFhCvGFF71NRJMkj49WDvkt7Ok9maQImvG2
    YKT0bujfJQKBgE6ECj3lOAaDzWwI2QgthFVbuLZVo/4YH49xig6vtj3TaA8ybc7+
    jxriEHdRnTz9i9HwCUYNpfZxWNMx2p29lNIOm4kHRPnFhpKVSaEI1cA6wN+pYPaT
    qFwWOhLBjT7RHrgagonFgbCeRpnEfknEtYf0dMHCS6C/ukVDwWHRWmfFAoGACiJ5
    IiA5l8xil/vcBAybnYdUa5NKR7LolgXU9nFJY98qZcnyEHqHORvLfCmCw68MCQzn
    lZ/bVPLxIimFjSiLcNeMN7MK/9En6RSd0LgF3R5IsTR/I2f9pE7jsmpCGvsy9TDx
    xjXKwPSdpDemIs1FcT9VHmr/tfPsFbrWARDxugUCgYBIIPNDZ4/rIGdl8Quk0X7m
    Zm2TCUDhiGTjW5ALLU40u2DPjlADubHNm5c6jBSWMV8D9FEr/FFoWXeRSAirAqen
    En7bIda1wf9ohY8eRHLPptd+ftmeufAmC2fIwey+nM4sqYBYBfCj4MoIx8bqhUw8
    ULiolMWsEeaWZddFTTmFag==
    -----END PRIVATE KEY-----
    """
    private static let rsaPublicKeyInfo = """
    MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAq5sevwGIkm/+rIIwFhKBC+lqUnti5mVhpbZ85VuavepQmSkciBS9GPy8
    owsqymapz+PnOuzyPgF9bGH819ygK6YLZfjrZ4aebgyqahWVuzWWJWZrbaeKx2kP+cQWJoLTkMyjH8tPiU2zjCoIAgamTg7nd6EB
    +xkoOgRZ6RC0xPOJx4twou8Z/gazvhgQU0KNj5oqqVKnhx5cssYq6yJpen05Q9lIaeb6jswytAbql7GtyhXcQVlV58IIxBru6wTb
    Z2hwmPRbVTNnpekGeJFmQs9jML8A+Hjsw7Wq1w7M3bdbnFuQMjrSDmuVE8prRtV8kUthxnRFTpyAvcVHXTc7TwIDAQAB
    """

    private let clientDataHash = Data(SHA256.hash(data: Data("client data".utf8)))

    private func assertion(with key: PasskeySigningKey) throws -> (signed: Data, signature: Data) {
        let (authenticatorData, signature) = try PasskeyCrypto.signAssertion(
            relyingPartyID: "example.com", clientDataHash: clientDataHash, signingKey: key
        )
        return (authenticatorData + clientDataHash, signature)
    }

    func testAnEd25519KeySignsWithEd25519() throws {
        let key = try PasskeySigningKey(pem: Self.ed25519PEM)
        guard case .ed25519 = key else { return XCTFail("Read as \(key)") }

        let (signed, signature) = try assertion(with: key)

        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(try Self.ed25519PublicKey.isValidSignature(signature, for: signed))
        XCTAssertFalse(try Self.ed25519PublicKey.isValidSignature(signature, for: signed + Data([0])))
        XCTAssertEqual(key.pemRepresentation, Self.ed25519PEM)
    }

    /// RFC 8410 section 10.3's second example: version 1 with an attribute and the public key.
    func testAnEd25519KeyWithItsPublicKeyIsRead() throws {
        let key = try PasskeySigningKey(pem: """
        -----BEGIN PRIVATE KEY-----
        MHICAQEwBQYDK2VwBCIEINTuctv5E1hK1bbY8fdp+K06/nwoy/HU++CXqI9EdVhC
        oB8wHQYKKoZIhvcNAQkJFDEPDA1DdXJkbGUgQ2hhaXJzgSEAGb9ECWmEzf6FQbrB
        Z9w7lshQhqowtrbLDFw4rXAxZuE=
        -----END PRIVATE KEY-----
        """)
        let (signed, signature) = try assertion(with: key)
        XCTAssertTrue(try Self.ed25519PublicKey.isValidSignature(signature, for: signed))
    }

    func testAnRSAKeySignsWithRS256() throws {
        let key = try PasskeySigningKey(pem: Self.rsaPEM)
        guard case .rs256 = key else { return XCTFail("Read as \(key)") }

        let (signed, signature) = try assertion(with: key)

        // SecKey takes the PKCS#1 key, which follows the 24-byte SubjectPublicKeyInfo header.
        let info = try XCTUnwrap(Data(base64Encoded: Self.rsaPublicKeyInfo, options: .ignoreUnknownCharacters))
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let publicKey = try XCTUnwrap(SecKeyCreateWithData(info.dropFirst(24) as CFData, attributes as CFDictionary, nil))
        func verifies(_ message: Data) -> Bool {
            SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA256, message as CFData, signature as CFData, nil)
        }
        XCTAssertTrue(verifies(signed))
        XCTAssertFalse(verifies(signed + Data([0])))
        XCTAssertEqual(key.pemRepresentation, Self.rsaPEM)
    }

    func testOtherKeysAreRefusedInsteadOfSigningWrongly() throws {
        func pem(_ der: Data) -> String { "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----" }
        let ed25519 = try PasskeySigningKey(pem: Self.ed25519PEM).derRepresentation
        // X25519 has Ed25519's shape and a neighbouring algorithm identifier.
        var x25519 = ed25519
        x25519[11] = 0x6E
        let refused: [(String, Data)] = [
            ("P-384", P384.Signing.PrivateKey().derRepresentation),
            ("P-521", P521.Signing.PrivateKey().derRepresentation),
            ("X25519", x25519),
            ("truncated", ed25519.dropLast()),
            ("trailing data", ed25519 + Data([0])),
            ("a length past the end", Data([0x30, 0x84, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])),
            ("a broken RSA key", try PasskeySigningKey(pem: Self.rsaPEM).derRepresentation.prefix(600)),
        ]
        for (name, der) in refused {
            XCTAssertThrowsError(try PasskeySigningKey(pem: pem(Data(der))), name) { error in
                guard case PasskeyError.invalidKeyData = error else { return XCTFail("\(name): \(error)") }
            }
        }
    }
}
