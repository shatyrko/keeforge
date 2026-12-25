import CryptoKit
import Foundation
import KDBXKit
import KDBXXML

/// Writes the KeePass 2 XML file KeePass and KeePassXC import: the payload of
/// a KDBX file with nothing masked and the attachments inside.
///
/// The normal writer builds the payload, so everything a save keeps is here
/// too: history, icons, the recycle bin and data KeeForge does not know. What
/// is particular to the plain file is then changed in its text.
enum KeePassXMLExporter {
    static func export(_ database: DatabaseDraft) throws -> DatabaseTextExporter.Output {
        var root = database.rootGroup
        var pool = database.binaryPoolFields ?? []
        if database.meta.unknownXML.nodes.contains(where: { $0.path.isEmpty && $0.elementName == "Binaries" }) {
            // A KDBX 3.1 file has its attachments in there, under IDs of their own.
            let side = try KDBX3Attachments.mergeSide(rootGroup: root, meta: database.meta)
            root = side.rootGroup
            pool = side.binaryPoolFields
        }
        var document = try KDBXWriter.document(rootGroup: root, meta: database.meta, sessionKey: database.writerSessionKey)
        document.meta.unknownXML.removeDirectChildren(named: "Binaries")
        document.meta.unknownXML.removeDirectChildren(named: "HeaderHash")
        if pool.isEmpty == false {
            document.meta.unknownXML.append(xml: binaries(pool), insertionIndex: .max)
        }

        // The mask exists only between these two lines.
        let maskKey = SymmetricKey(size: .init(bitCount: 512)).withUnsafeBytes { Data($0) }
        var masked = try document.serialized(innerStream: .chaCha20, innerStreamKey: maskKey)
        defer { SecureWipe.wipe(&masked) }
        var unmasker = Unmasker(mask: try KDBXInnerStream(algorithm: .chaCha20, key: maskKey))
        return unmasker.plain(masked)
    }

    private static func binaries(_ pool: [Data]) -> String {
        // A pool field starts with a flag byte.
        "<Binaries>" + pool.enumerated().map { index, field in
            "<Binary ID=\"\(index)\" Compressed=\"False\">\(field.dropFirst().base64EncodedString())</Binary>"
        }.joined() + "</Binaries>"
    }

    /// Goes through the writer's output once, in its order, which is the
    /// order the values were masked in. The writer escapes `<` and `>` in
    /// text and attributes, so both only ever delimit tags.
    private struct Unmasker {
        var mask: KDBXInnerStream
        private var output = Data()
        private var alteredValueCount = 0

        /// KDBX 4 keeps dates as Base64 numbers. KeePass reads ISO 8601 in a plain file, KeePassXC both.
        private static let dateElements: Set<String> = [
            "SettingsChanged", "DatabaseNameChanged", "DatabaseDescriptionChanged", "DefaultUserNameChanged",
            "MasterKeyChanged", "RecycleBinChanged", "EntryTemplatesGroupChanged", "CreationTime", "LastModificationTime",
            "LastAccessTime", "ExpiryTime", "LocationChanged", "DeletionTime",
        ]

        init(mask: KDBXInnerStream) {
            self.mask = mask
        }

        mutating func plain(_ data: Data) -> DatabaseTextExporter.Output {
            let bytes = [UInt8](data)
            let formatter = ISO8601DateFormatter()
            output.reserveCapacity(bytes.count)
            var copied = 0
            var position = 0
            while let open = bytes[position...].firstIndex(of: UInt8(ascii: "<")),
                  let close = bytes[open...].firstIndex(of: UInt8(ascii: ">")) {
                position = open + 1
                let tag = String(decoding: bytes[(open + 1)..<close], as: UTF8.self)
                let name = tag.prefix { $0 != " " }
                guard tag.hasSuffix("/") == false else { continue }
                if name == "Value", let protection = tag.range(of: #" Protected="true""#, options: .caseInsensitive) {
                    guard let end = bytes[close...].firstIndex(of: UInt8(ascii: "<")) else { break }
                    output.append(contentsOf: bytes[copied...open])
                    output.append(contentsOf: tag.replacingCharacters(in: protection, with: #" ProtectInMemory="True""#).utf8)
                    output.append(UInt8(ascii: ">"))
                    appendUnmasked(bytes[(close + 1)..<end])
                    (copied, position) = (end, end)
                } else if Self.dateElements.contains(String(name)) {
                    guard let end = bytes[close...].firstIndex(of: UInt8(ascii: "<")) else { break }
                    if let date = Date(kdbxBase64String: String(decoding: bytes[(close + 1)..<end], as: UTF8.self)) {
                        output.append(contentsOf: bytes[copied...close])
                        output.append(contentsOf: formatter.string(from: date).utf8)
                        copied = end
                    }
                    position = end
                }
            }
            output.append(contentsOf: bytes[copied...])
            return DatabaseTextExporter.Output(data: output, alteredValueCount: alteredValueCount)
        }

        private mutating func appendUnmasked(_ base64: ArraySlice<UInt8>) {
            guard base64.isEmpty == false, let masked = Data(base64Encoded: Data(base64)) else { return }
            var text = String(decoding: mask.apply(masked), as: UTF8.self)
            if KDBXText.isStorable(text) == false {
                text = KDBXText.storable(text, replacement: "\u{FFFD}")
                alteredValueCount += 1
            }
            for byte in text.utf8 {
                switch byte {
                case UInt8(ascii: "&"): output.append(contentsOf: "&amp;".utf8)
                case UInt8(ascii: "<"): output.append(contentsOf: "&lt;".utf8)
                case UInt8(ascii: ">"): output.append(contentsOf: "&gt;".utf8)
                case UInt8(ascii: "\r"): output.append(contentsOf: "&#xD;".utf8)
                default: output.append(byte)
                }
            }
        }
    }
}
