import Compression
import Foundation
import KDBXKit

/// Reads the files of a ZIP archive from memory, writing nothing to disk.
///
/// Reads only what the central directory lists, stored or deflated. Names are
/// labels to look a file up by, never paths. Everything the archive claims is
/// checked against the bytes that are there, and its sizes against limits
/// before anything is inflated, so a small file cannot expand without end.
struct ZipArchiveReader {
    enum ReadError: Error, Equatable {
        case notAnArchive
        case damaged
        case encrypted
        case unsupportedCompression
        case tooLarge
    }

    struct Entry: Equatable {
        let name: String
        fileprivate let method: UInt16
        fileprivate let isEncrypted: Bool
        fileprivate let checksum: UInt32
        fileprivate let compressedSize: Int
        fileprivate let headerOffset: Int
        let size: Int
    }

    static let maximumEntryCount = 20_000

    /// Files only, in the order the archive lists them.
    let entries: [Entry]
    private let archive: Data
    private let indexByName: [String: Int]

    static func isArchive(_ data: Data) -> Bool {
        data.starts(with: [0x50, 0x4B, 0x03, 0x04]) || data.starts(with: [0x50, 0x4B, 0x05, 0x06])
    }

    /// `maximumContentSize` bounds all files of the archive together.
    init(_ data: Data, maximumContentSize: Int = PasswordImport.maximumArchiveSize) throws {
        guard Self.isArchive(data) else { throw ReadError.notAnArchive }
        archive = data
        let directory = try Self.directory(of: data)
        guard directory.count <= Self.maximumEntryCount else { throw ReadError.tooLarge }

        var entries: [Entry] = []
        var indexByName: [String: Int] = [:]
        var contentSize = 0
        var bytes = Cursor(data: data, offset: directory.offset)
        for _ in 0..<directory.count {
            let entry = try Self.entry(&bytes)
            if entry.name.hasSuffix("/") || entry.name.hasSuffix("\\") { continue }
            guard entry.size <= maximumContentSize - contentSize else { throw ReadError.tooLarge }
            contentSize += entry.size
            // Two files under one name: which one a reader picks is anyone's guess.
            guard indexByName.updateValue(entries.count, forKey: entry.name) == nil else { throw ReadError.damaged }
            entries.append(entry)
        }
        self.entries = entries
        self.indexByName = indexByName
    }

    func entry(named name: String) -> Entry? {
        indexByName[name].map { entries[$0] }
    }

    func contents(of entry: Entry) throws -> Data {
        guard entry.isEncrypted == false else { throw ReadError.encrypted }
        var header = Cursor(data: archive, offset: entry.headerOffset)
        guard try header.read32() == 0x0403_4B50 else { throw ReadError.damaged }
        try header.skip(22)
        let nameLength = Int(try header.read16())
        let extraLength = Int(try header.read16())
        try header.skip(nameLength + extraLength)
        let stored = try header.bytes(entry.compressedSize)

        let contents: Data
        switch entry.method {
        case 0:
            guard entry.compressedSize == entry.size else { throw ReadError.damaged }
            contents = Data(stored)
        case 8:
            contents = try Self.inflate(stored, size: entry.size)
        default:
            throw ReadError.unsupportedCompression
        }
        guard Self.crc32(contents) == entry.checksum else { throw ReadError.damaged }
        return contents
    }

    // MARK: - Directory

    private static func directory(of data: Data) throws -> (offset: Int, count: Int) {
        // The end record is 22 bytes and may be followed by a comment of up to 64 KiB.
        let recordLength = 22
        guard data.count >= recordLength else { throw ReadError.damaged }
        let lowest = max(0, data.count - recordLength - 0xFFFF)
        var position = data.count - recordLength
        while position >= lowest {
            var cursor = Cursor(data: data, offset: position)
            if try cursor.read32() == 0x0605_4B50 { break }
            position -= 1
        }
        guard position >= lowest else { throw ReadError.damaged }

        var end = Cursor(data: data, offset: position + 4)
        let disk = try end.read16()
        let directoryDisk = try end.read16()
        _ = try end.read16()
        let count = Int(try end.read16())
        _ = try end.read32()
        let offset = Int(try end.read32())
        guard disk == directoryDisk, disk == 0 || disk == 0xFFFF else { throw ReadError.damaged }
        guard count == 0xFFFF || offset == 0xFFFF_FFFF, position >= 20 else { return (offset, count) }

        var locator = Cursor(data: data, offset: position - 20)
        guard try locator.read32() == 0x0706_4B50 else { return (offset, count) }
        _ = try locator.read32()
        var end64 = Cursor(data: data, offset: try locator.readSize())
        guard try end64.read32() == 0x0606_4B50 else { throw ReadError.damaged }
        try end64.skip(28)
        let count64 = try end64.readSize()
        _ = try end64.readSize()
        return (try end64.readSize(), count64)
    }

    private static func entry(_ cursor: inout Cursor) throws -> Entry {
        guard try cursor.read32() == 0x0201_4B50 else { throw ReadError.damaged }
        try cursor.skip(4)
        let flags = try cursor.read16()
        let method = try cursor.read16()
        try cursor.skip(4)
        let checksum = try cursor.read32()
        var compressedSize = Int(try cursor.read32())
        var size = Int(try cursor.read32())
        let nameLength = Int(try cursor.read16())
        let extraLength = Int(try cursor.read16())
        let commentLength = Int(try cursor.read16())
        try cursor.skip(8)
        var headerOffset = Int(try cursor.read32())
        let nameBytes = try cursor.bytes(nameLength)
        // Names are UTF-8 when flag 11 says so and in practice otherwise too.
        guard let name = String(data: nameBytes, encoding: .utf8) ?? String(data: nameBytes, encoding: .isoLatin1) else {
            throw ReadError.damaged
        }

        var extra = Cursor(data: try cursor.bytes(extraLength), offset: 0)
        while extra.remaining >= 4 {
            let identifier = try extra.read16()
            let length = Int(try extra.read16())
            var field = Cursor(data: try extra.bytes(length), offset: 0)
            guard identifier == 1 else { continue }
            if size == 0xFFFF_FFFF { size = try field.readSize() }
            if compressedSize == 0xFFFF_FFFF { compressedSize = try field.readSize() }
            if headerOffset == 0xFFFF_FFFF { headerOffset = try field.readSize() }
        }
        try cursor.skip(commentLength)
        return Entry(name: name, method: method, isEncrypted: flags & 1 != 0, checksum: checksum,
                     compressedSize: compressedSize, headerOffset: headerOffset, size: size)
    }

    // MARK: - Contents

    /// Raw deflate into exactly `size` bytes. The output buffer is one byte
    /// longer, so data that would inflate past its declared size shows.
    private static func inflate(_ data: Data, size: Int) throws -> Data {
        guard size > 0 else { return Data() }
        // Deflate cannot expand more than about 1032 times, so a larger claim is false.
        guard data.isEmpty == false, size / 1032 <= data.count else { throw ReadError.damaged }
        var output = Data(count: size + 1)
        let written = output.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { source -> Int in
                guard let target = target.bindMemory(to: UInt8.self).baseAddress,
                      let source = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(target, size + 1, source, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == size else {
            SecureWipe.wipe(&output)
            throw ReadError.damaged
        }
        output.removeLast()
        return output
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? value >> 1 ^ 0xEDB8_8320 : value >> 1 }
    }

    static func crc32(_ data: Data) -> UInt32 {
        ~data.withUnsafeBytes { bytes in
            crcTable.withUnsafeBufferPointer { table in
                bytes.reduce(UInt32.max) { table[Int(UInt8(truncatingIfNeeded: $0) ^ $1)] ^ $0 >> 8 }
            }
        }
    }

    /// Little-endian reads that fail past the end instead of trapping.
    private struct Cursor {
        private let data: Data
        private var position: Int

        init(data: Data, offset: Int) {
            self.data = data
            position = offset
        }

        var remaining: Int { data.count - position }

        mutating func skip(_ count: Int) throws {
            guard position >= 0, count >= 0, count <= remaining else { throw ReadError.damaged }
            position += count
        }

        mutating func bytes(_ count: Int) throws -> Data {
            let start = position
            try skip(count)
            return data[(data.startIndex + start)..<(data.startIndex + position)]
        }

        private mutating func integer(_ byteCount: Int) throws -> UInt64 {
            try bytes(byteCount).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func read16() throws -> UInt16 { UInt16(try integer(2)) }
        mutating func read32() throws -> UInt32 { UInt32(try integer(4)) }

        /// A 64-bit size or offset.
        mutating func readSize() throws -> Int {
            guard let value = Int(exactly: try integer(8)) else { throw ReadError.damaged }
            return value
        }
    }
}
