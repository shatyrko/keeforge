#if os(macOS)
import CommonCrypto
import CryptoKit
import Foundation

/// The outer layer of an OpenSSH private key file (`openssh-key-v1`,
/// PROTOCOL.key): which key it holds, and the private section, sealed with
/// the key's passphrase or in the clear.
struct SSHAgentKeyFile {
    private static let header = "-----BEGIN OPENSSH PRIVATE KEY-----"
    private static let footer = "-----END OPENSSH PRIVATE KEY-----"
    private static let magic = Data("openssh-key-v1\0".utf8)

    let publicKeyBlob: Data
    private let cipherName: String
    private let kdfName: String
    private let kdfOptions: Data
    private let privateSection: Data
    /// Authenticated ciphers write their tag after the private section.
    private let tag: Data

    var isEncrypted: Bool { cipherName != "none" || kdfName != "none" }

    init(_ file: Data) throws {
        guard file.count <= SSHAgentKey.maximumFileLength else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        var outer = SSHWireReader(try Self.decodeArmor(file))
        guard try outer.readBytes(Self.magic.count) == Self.magic else {
            throw SSHAgentKeyError.malformed
        }
        cipherName = String(decoding: try outer.readString(), as: UTF8.self)
        kdfName = String(decoding: try outer.readString(), as: UTF8.self)
        kdfOptions = try outer.readString()
        guard try outer.readUInt32() == 1 else { throw SSHAgentKeyError.malformed }
        publicKeyBlob = try outer.readString()
        privateSection = try outer.readString()
        tag = outer.remainingBytes
        // An authentication tag is the only thing that may follow.
        guard tag.isEmpty || cipherName.hasSuffix("@openssh.com") else { throw SSHAgentKeyError.malformed }
    }

    /// The private section in the clear. Its check integers, which the caller
    /// compares, tell a wrong passphrase apart for ciphers without a tag.
    func openedPrivateSection(passphrase: Data?, isCancelled: () -> Bool) throws -> Data {
        guard isEncrypted else { return privateSection }
        guard let cipher = Cipher(name: cipherName), kdfName == "bcrypt" else {
            throw SSHAgentKeyError.unsupportedEncryption
        }
        var options = SSHWireReader(kdfOptions)
        let salt = try options.readString()
        let rounds = try options.readUInt32()
        guard options.isAtEnd, salt.isEmpty == false, rounds > 0,
              privateSection.count % kCCBlockSizeAES128 == 0, tag.count == cipher.tagLength
        else { throw SSHAgentKeyError.malformed }
        guard rounds <= BcryptPBKDF.maximumRounds else { throw SSHAgentKeyError.unsupportedEncryption }
        guard let passphrase, passphrase.isEmpty == false else { throw SSHAgentKeyError.passphraseProtected }

        guard var derived = BcryptPBKDF.deriveKey(
            password: passphrase, salt: salt, rounds: Int(rounds),
            length: cipher.keyLength + cipher.ivLength, isCancelled: isCancelled
        ) else { throw CancellationError() }
        defer { derived.resetBytes(in: derived.startIndex ..< derived.endIndex) }
        return try cipher.open(
            privateSection, tag: tag,
            key: derived.prefix(cipher.keyLength), iv: derived.suffix(cipher.ivLength)
        )
    }

    private static func decodeArmor(_ file: Data) throws -> Data {
        guard let text = String(data: file, encoding: .utf8) else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let begin = lines.firstIndex(of: header) else {
            throw SSHAgentKeyError.unsupportedFormat
        }
        guard let end = lines[(begin + 1)...].firstIndex(of: footer),
              let body = Data(base64Encoded: lines[(begin + 1) ..< end].joined())
        else { throw SSHAgentKeyError.malformed }
        return body
    }

    /// The AES ciphers `ssh-keygen -Z` can seal a key with; `aes256-ctr` is its default.
    private struct Cipher {
        enum Mode { case ctr, cbc, gcm }

        let mode: Mode
        let keyLength: Int
        var ivLength: Int { mode == .gcm ? 12 : kCCBlockSizeAES128 }
        var tagLength: Int { mode == .gcm ? 16 : 0 }

        init?(name: String) {
            switch name {
            case "aes128-ctr": (mode, keyLength) = (.ctr, 16)
            case "aes192-ctr": (mode, keyLength) = (.ctr, 24)
            case "aes256-ctr": (mode, keyLength) = (.ctr, 32)
            case "aes128-cbc": (mode, keyLength) = (.cbc, 16)
            case "aes192-cbc": (mode, keyLength) = (.cbc, 24)
            case "aes256-cbc": (mode, keyLength) = (.cbc, 32)
            case "aes128-gcm@openssh.com": (mode, keyLength) = (.gcm, 16)
            case "aes256-gcm@openssh.com": (mode, keyLength) = (.gcm, 32)
            default: return nil
            }
        }

        func open(_ sealed: Data, tag: Data, key: Data, iv: Data) throws -> Data {
            switch mode {
            case .gcm:
                do {
                    let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: sealed, tag: tag)
                    return try AES.GCM.open(box, using: SymmetricKey(data: key))
                } catch {
                    throw SSHAgentKeyError.wrongPassphrase
                }
            case .ctr, .cbc:
                return try commonCrypto(sealed, key: [UInt8](key), iv: [UInt8](iv))
            }
        }

        private func commonCrypto(_ sealed: Data, key: [UInt8], iv: [UInt8]) throws -> Data {
            var cryptor: CCCryptorRef?
            // Big-endian counting is the only CTR variant and the option CommonCrypto asks for.
            let created = CCCryptorCreateWithMode(
                CCOperation(kCCDecrypt),
                CCMode(mode == .ctr ? kCCModeCTR : kCCModeCBC),
                CCAlgorithm(kCCAlgorithmAES),
                CCPadding(ccNoPadding),
                iv, key, key.count, nil, 0, 0,
                mode == .ctr ? CCModeOptions(kCCModeOptionCTR_BE) : 0,
                &cryptor
            )
            guard created == kCCSuccess, let cryptor else { throw SSHAgentKeyError.malformed }
            defer { CCCryptorRelease(cryptor) }
            var opened = Data(count: sealed.count)
            var moved = 0
            let status = opened.withUnsafeMutableBytes { output in
                sealed.withUnsafeBytes { input in
                    CCCryptorUpdate(cryptor, input.baseAddress, input.count, output.baseAddress, output.count, &moved)
                }
            }
            guard status == kCCSuccess, moved == sealed.count else { throw SSHAgentKeyError.malformed }
            return opened
        }
    }
}
#endif
