import CryptoKit
import Foundation

/// The private key inside a Proton Pass passkey: MessagePack `{c, v}`, where
/// `c` is the bytes of a second MessagePack map holding a COSE key.
struct ProtonPasskeyContent {
    /// PKCS#8 DER.
    let privateKey: Data
    /// A signature counter or PRF secret, which KeeForge does not answer with.
    let hasExtraData: Bool

    init?(_ data: Data) {
        guard let wrapper = MessagePack.decode(data), let packed = wrapper["c"]?.data,
              let content = MessagePack.decode(packed), let key = content["key"],
              let scalar = Self.parameter(-4, of: key)?.data
        else { return nil }

        switch key["kty"]?["c"]?.text {
        case "EC2":
            guard let key = try? P256.Signing.PrivateKey(rawRepresentation: scalar),
                  Self.curve(of: content["key"]) == 1 else { return nil }
            privateKey = PasskeySigningKey.es256(key).derRepresentation
        case "OKP":
            guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: scalar),
                  Self.curve(of: content["key"]) == 6 else { return nil }
            privateKey = PasskeySigningKey.ed25519(key).derRepresentation
        default:
            return nil
        }
        let counter = content["cnt"]?.integer ?? 0
        let secret = content["ext"]?["hmac_secret"]
        hasExtraData = counter != 0 || (secret != nil && secret != .null)
    }

    /// COSE parameters come as `[[label, value]]`, both wrapped as `{t, c}`.
    private static func parameter(_ label: Int, of key: MessagePack) -> MessagePack? {
        key["par"]?.array?.first { $0.array?.first?["c"]?.integer == label }?.array?.last?["c"]
    }

    /// The COSE curve number: an integer kept as 16 little-endian bytes.
    private static func curve(of key: MessagePack?) -> Int? {
        guard let key, let value = parameter(-1, of: key) else { return nil }
        if let number = value.integer { return number }
        guard let bytes = value["inner"]?.data, bytes.count == 16, bytes.dropFirst(7).allSatisfy({ $0 == 0 }) else { return nil }
        return bytes.prefix(7).reversed().reduce(0) { $0 << 8 | Int($1) }
    }
}

/// The part of MessagePack a passkey uses. Nesting and lengths are bounded by the input.
indirect enum MessagePack: Equatable {
    case null
    case bool(Bool)
    case integer(Int)
    case text(String)
    case binary(Data)
    case array([MessagePack])
    case map([String: MessagePack])

    subscript(key: String) -> MessagePack? {
        guard case .map(let values) = self else { return nil }
        return values[key]
    }

    var integer: Int? {
        guard case .integer(let value) = self else { return nil }
        return value
    }

    var text: String? {
        guard case .text(let value) = self else { return nil }
        return value
    }

    var array: [MessagePack]? {
        guard case .array(let values) = self else { return nil }
        return values
    }

    /// Bytes, or an array of numbers that are bytes.
    var data: Data? {
        switch self {
        case .binary(let data):
            return data
        case .array(let values):
            let bytes = values.compactMap { $0.integer.flatMap(UInt8.init(exactly:)) }
            return bytes.count == values.count ? Data(bytes) : nil
        default:
            return nil
        }
    }

    static func decode(_ data: Data) -> MessagePack? {
        var reader = Reader(bytes: [UInt8](data))
        guard let value = reader.value(depth: 0), reader.position == reader.bytes.count else { return nil }
        return value
    }

    private struct Reader {
        let bytes: [UInt8]
        var position = 0

        mutating func value(depth: Int) -> MessagePack? {
            guard depth < 32, let head = take(1)?.first else { return nil }
            switch head {
            case 0x00...0x7F: return .integer(Int(head))
            case 0x80...0x8F: return map(Int(head & 0x0F), depth: depth)
            case 0x90...0x9F: return array(Int(head & 0x0F), depth: depth)
            case 0xA0...0xBF: return text(Int(head & 0x1F))
            case 0xC0: return .null
            case 0xC2: return .bool(false)
            case 0xC3: return .bool(true)
            case 0xC4...0xC6: return number(1 << (head - 0xC4)).flatMap { take($0) }.map { .binary(Data($0)) }
            case 0xCC...0xCF: return number(1 << (head - 0xCC)).map { .integer($0) }
            case 0xD0...0xD3: return signed(1 << (head - 0xD0)).map { .integer($0) }
            case 0xD9...0xDB: return number(1 << (head - 0xD9)).flatMap { text($0) }
            case 0xDC, 0xDD: return number(head == 0xDC ? 2 : 4).flatMap { array($0, depth: depth) }
            case 0xDE, 0xDF: return number(head == 0xDE ? 2 : 4).flatMap { map($0, depth: depth) }
            case 0xE0...0xFF: return .integer(Int(Int8(bitPattern: head)))
            default: return nil
            }
        }

        private mutating func take(_ count: Int) -> ArraySlice<UInt8>? {
            guard count >= 0, count <= bytes.count - position else { return nil }
            defer { position += count }
            return bytes[position..<(position + count)]
        }

        private mutating func number(_ byteCount: Int) -> Int? {
            take(byteCount).flatMap { Int(exactly: $0.reduce(UInt64(0)) { $0 << 8 | UInt64($1) }) }
        }

        private mutating func signed(_ byteCount: Int) -> Int? {
            guard let raw = take(byteCount)?.reduce(UInt64(0), { $0 << 8 | UInt64($1) }) else { return nil }
            let shift = 64 - byteCount * 8
            return Int(Int64(bitPattern: raw << shift) >> shift)
        }

        private mutating func text(_ count: Int) -> MessagePack? {
            take(count).flatMap { String(bytes: $0, encoding: .utf8) }.map { .text($0) }
        }

        private mutating func array(_ count: Int, depth: Int) -> MessagePack? {
            // Every element takes at least a byte.
            guard count <= bytes.count - position else { return nil }
            var values: [MessagePack] = []
            values.reserveCapacity(count)
            for _ in 0..<count {
                guard let value = value(depth: depth + 1) else { return nil }
                values.append(value)
            }
            return .array(values)
        }

        private mutating func map(_ count: Int, depth: Int) -> MessagePack? {
            guard count <= (bytes.count - position) / 2 else { return nil }
            var values: [String: MessagePack] = [:]
            for _ in 0..<count {
                guard let key = value(depth: depth + 1), let value = value(depth: depth + 1) else { return nil }
                guard let name = key.text ?? key.integer.map(String.init) else { return nil }
                values[name] = value
            }
            return .map(values)
        }
    }
}
