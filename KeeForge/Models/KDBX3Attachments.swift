import Foundation

/// Reads the attachments of a KDBX 3.1 file, which keeps them in
/// `Meta/Binaries` under numeric IDs instead of the KDBX 4 inner header.
///
/// KeeForge opens such files read-only and leaves that section opaque. Only a
/// merge that reads *from* one needs the files, renumbered into a KDBX 4 pool.
enum KDBX3Attachments {
    enum ReadError: Error, Equatable {
        /// The section could not be read whole. Merging anyway would lose files.
        case unreadable
    }

    /// `opened` as a merge side whatever its version.
    static func mergeSide(of opened: KDBXParser.Opened) throws -> KDBXMerger.Side {
        guard opened.header.formatVersion.requiresReadOnlyMode else {
            return KDBXMerger.Side(
                rootGroup: opened.rootGroup,
                meta: opened.meta,
                binaryPoolFields: opened.header.innerHeaderBinaryFields
            )
        }
        return try mergeSide(rootGroup: opened.rootGroup, meta: opened.meta)
    }

    /// The same for a KDBX 3.1 file's content.
    static func mergeSide(rootGroup: KPGroup, meta: KPMeta) throws -> KDBXMerger.Side {
        let files = try files(in: meta)
        let ids = files.keys.sorted()
        let indexes = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($1, $0) })
        return KDBXMerger.Side(
            rootGroup: KDBXMerger.AttachmentPoolMerge.renumbering(rootGroup) {
                indexes[$0] ?? KDBXMerger.AttachmentPoolMerge.danglingRef
            },
            meta: meta,
            // 0x00: KDBX 3.1 marks protected files by encrypting them, which `files(in:)` refuses.
            binaryPoolFields: ids.map { Data([0]) + (files[$0] ?? Data()) }
        )
    }

    private static func files(in meta: KPMeta) throws -> [Int: Data] {
        var files: [Int: Data] = [:]
        for node in meta.unknownXML.nodes where node.path.isEmpty && node.elementName == "Binaries" {
            let reader = BinariesReader()
            let parser = XMLParser(data: Data(node.xml.utf8))
            parser.delegate = reader
            guard parser.parse(), !reader.failed else { throw ReadError.unreadable }
            for (id, file) in reader.files {
                guard files.updateValue(file, forKey: id) == nil else { throw ReadError.unreadable }
            }
        }
        return files
    }

    /// One gzip member, checked against the length in its trailer.
    static func gunzip(_ data: Data) throws -> Data {
        let bytes = Data(data)
        guard bytes.count >= 18, bytes[0] == 0x1F, bytes[1] == 0x8B, bytes[2] == 8 else { throw ReadError.unreadable }
        let flags = bytes[3]
        var start = 10
        func skipString() throws {
            guard let end = bytes[start...].firstIndex(of: 0) else { throw ReadError.unreadable }
            start = end + 1
        }
        if flags & 4 != 0 {
            guard start + 2 <= bytes.count else { throw ReadError.unreadable }
            start += 2 + Int(bytes[start]) + Int(bytes[start + 1]) << 8
            guard start < bytes.count else { throw ReadError.unreadable }
        }
        if flags & 8 != 0 { try skipString() }
        if flags & 16 != 0 { try skipString() }
        if flags & 2 != 0 { start += 2 }
        guard start <= bytes.count - 8 else { throw ReadError.unreadable }
        let length = bytes.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
        if length == 0 { return Data() }
        guard let output = try? (bytes[start..<(bytes.count - 8)] as NSData).decompressed(using: .zlib) as Data,
              output.count & 0xFFFF_FFFF == length else { throw ReadError.unreadable }
        return output
    }

    private final class BinariesReader: NSObject, XMLParserDelegate {
        private(set) var files: [Int: Data] = [:]
        private(set) var failed = false
        private var open: (id: Int, compressed: Bool)?
        private var text = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String]) {
            guard name == "Binary" else { return }
            func isTrue(_ key: String) -> Bool { attributes[key]?.lowercased() == "true" }
            // A protected file is stream-encrypted, and that stream is gone by now.
            guard open == nil, let id = attributes["ID"].flatMap({ Int($0) }), id >= 0, !isTrue("Protected") else {
                failed = true
                parser.abortParsing()
                return
            }
            open = (id, isTrue("Compressed"))
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if open != nil { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard name == "Binary", let file = open else { return }
            open = nil
            guard files[file.id] == nil,
                  let stored = Data(base64Encoded: text, options: .ignoreUnknownCharacters),
                  let content = file.compressed && !stored.isEmpty ? try? KDBX3Attachments.gunzip(stored) : stored else {
                failed = true
                parser.abortParsing()
                return
            }
            files[file.id] = content
        }
    }
}
