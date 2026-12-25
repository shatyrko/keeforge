#if os(macOS)
import CryptoKit
import Foundation

/// OpenBSD's `bcrypt_pbkdf`, the key derivation OpenSSH seals private keys
/// with: PBKDF2's shape with a Blowfish-based hash over SHA-512 digests, and
/// the output bytes of the blocks interleaved instead of concatenated.
enum BcryptPBKDF {
    /// `ssh-keygen` writes 24 rounds by default and people choose a few
    /// hundred. The limit keeps a crafted key file from holding a thread for long.
    static let maximumRounds = 2048
    static let maximumLength = 1024

    private static let blockLength = 32

    /// `nil` for input `bcrypt_pbkdf` refuses, more than `maximumRounds`, or
    /// once `isCancelled` says so, which is asked before every round.
    static func deriveKey(
        password: Data,
        salt: Data,
        rounds: Int,
        length: Int,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        guard password.isEmpty == false, salt.isEmpty == false,
              (1 ... maximumRounds).contains(rounds), (1 ... maximumLength).contains(length)
        else { return nil }
        let blockCount = (length + blockLength - 1) / blockLength
        let passwordHash = Array(SHA512.hash(data: password))
        let state = BlowfishState()
        var derived = Data(repeating: 0, count: length)
        for block in 0 ..< blockCount {
            var saltHash = SHA512()
            saltHash.update(data: salt)
            withUnsafeBytes(of: UInt32(block + 1).bigEndian) { saltHash.update(bufferPointer: $0) }
            var hash = state.bcryptHash(password: passwordHash, salt: Array(saltHash.finalize()))
            var output = hash
            for _ in 1 ..< rounds {
                guard isCancelled() == false else { return nil }
                hash = state.bcryptHash(password: passwordHash, salt: Array(SHA512.hash(data: hash)))
                for index in output.indices { output[index] ^= hash[index] }
            }
            for index in output.indices {
                let position = index * blockCount + block
                guard position < length else { break }
                derived[position] = output[index]
            }
        }
        return derived
    }
}

/// Blowfish with the salted key schedule bcrypt uses. Its buffer holds the
/// subkeys and S-boxes in one block, wiped when the state goes away.
private final class BlowfishState {
    private static let subkeyCount = 18
    private static let wordCount = subkeyCount + 4 * 256

    private let words = UnsafeMutablePointer<UInt32>.allocate(capacity: wordCount)

    init() {
        reset()
    }

    deinit {
        words.update(repeating: 0, count: Self.wordCount)
        words.deallocate()
    }

    /// One 32-byte block of `bcrypt_pbkdf`. Both arguments are SHA-512 digests.
    func bcryptHash(password: [UInt8], salt: [UInt8]) -> [UInt8] {
        let passwordWords = Self.keyWords(password)
        let saltWords = Self.keyWords(salt)
        reset()
        expand(key: passwordWords, salt: saltWords)
        for _ in 0 ..< 64 {
            expand(key: saltWords, salt: nil)
            expand(key: passwordWords, salt: nil)
        }
        var text = Self.bigEndianWords(Array("OxychromaticBlowfishSwatDynamite".utf8))
        for index in stride(from: 0, to: text.count, by: 2) {
            for _ in 0 ..< 64 {
                (text[index], text[index + 1]) = encipher(text[index], text[index + 1])
            }
        }
        return text.flatMap { word in [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: word >> $0) } }
    }

    private func reset() {
        words.update(from: BlowfishInitialState.subkeys, count: Self.subkeyCount)
        (words + Self.subkeyCount).update(from: BlowfishInitialState.sBoxes, count: 4 * 256)
    }

    /// `salt` holds the 16 words of a digest, XORed in two at a time.
    private func expand(key: [UInt32], salt: [UInt32]?) {
        for index in 0 ..< Self.subkeyCount { words[index] ^= key[index] }
        var left: UInt32 = 0
        var right: UInt32 = 0
        for index in stride(from: 0, to: Self.wordCount, by: 2) {
            if let salt {
                left ^= salt[index & 15]
                right ^= salt[(index + 1) & 15]
            }
            (left, right) = encipher(left, right)
            words[index] = left
            words[index + 1] = right
        }
    }

    @inline(__always)
    private func encipher(_ left: UInt32, _ right: UInt32) -> (UInt32, UInt32) {
        let words = words
        let boxes = words + Self.subkeyCount
        var left = left ^ words[0]
        var right = right
        var round = 1
        while round < 17 {
            right ^= Self.mix(left, boxes) ^ words[round]
            left ^= Self.mix(right, boxes) ^ words[round + 1]
            round &+= 2
        }
        return (right ^ words[17], left)
    }

    @inline(__always)
    private static func mix(_ value: UInt32, _ boxes: UnsafeMutablePointer<UInt32>) -> UInt32 {
        let a = boxes[Int(value >> 24)]
        let b = boxes[256 &+ Int((value >> 16) & 0xFF)]
        let c = boxes[512 &+ Int((value >> 8) & 0xFF)]
        let d = boxes[768 &+ Int(value & 0xFF)]
        return ((a &+ b) ^ c) &+ d
    }

    /// The digest's 16 big-endian words, cycled to one per subkey.
    private static func keyWords(_ digest: [UInt8]) -> [UInt32] {
        let words = bigEndianWords(digest)
        return (0 ..< subkeyCount).map { words[$0 % words.count] }
    }

    private static func bigEndianWords(_ bytes: [UInt8]) -> [UInt32] {
        stride(from: 0, to: bytes.count, by: 4).map { offset in
            bytes[offset ..< offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
        }
    }
}
#endif
