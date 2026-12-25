import Foundation
import KDBXKit

/// Opens a password export of any kind the app imports, told apart by what is
/// in the file rather than by its name.
enum PasswordImportFile {
    /// Reads the picked file in place — no copy is made — and parses it off the main actor.
    static func load(from url: URL) async throws -> PasswordImportPreview {
        try await Task.detached(priority: .userInitiated) {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PasswordImport.maximumArchiveSize else { throw PasswordImportError.fileTooLarge }
            var data = try CoordinatedFileReader.readData(from: url)
            defer { SecureWipe.wipe(&data) }
            return try preview(from: data)
        }.value
    }

    static func preview(from data: Data) throws -> PasswordImportPreview {
        if ZipArchiveReader.isArchive(data) {
            do {
                return try preview(archive: ZipArchiveReader(data))
            } catch let error as ZipArchiveReader.ReadError {
                throw error == .tooLarge ? PasswordImportError.fileTooLarge : .damagedFile
            }
        }
        // Armored or binary PGP, which only Proton Pass exports.
        if data.starts(with: Data("-----BEGIN PGP MESSAGE-----".utf8)) || isBinaryPGP(data) {
            throw PasswordImportError.encryptedProtonPass
        }
        if data.first(where: { [0x20, 0x09, 0x0A, 0x0D, 0xEF, 0xBB, 0xBF].contains($0) == false }) == UInt8(ascii: "{") {
            guard data.count <= PasswordImport.maximumJSONSize else { throw PasswordImportError.fileTooLarge }
            return try preview(json: data)
        }
        return try preview(csv: data)
    }

    private static func isBinaryPGP(_ data: Data) -> Bool {
        // A public-key (tag 1) or passphrase (tag 3) session key packet of version 3 to 6.
        guard data.count > 3, let tag = data.first, [0x84, 0x85, 0x8C, 0x8D, 0xC1, 0xC3].contains(tag) else { return false }
        return String(data: data, encoding: .utf8) == nil
    }

    private static func preview(archive: ZipArchiveReader) throws -> PasswordImportPreview {
        if archive.entry(named: OnePasswordImporter.dataFileName) != nil {
            return try OnePasswordImporter.preview(archive: archive)
        }
        // Proton names the folder; whoever repacks the archive may have dropped it.
        func folder(of name: String) -> String? {
            archive.entries.first { $0.name == name || ($0.name.hasSuffix("/" + name) && $0.name.split(separator: "/").count == 2) }
                .map { String($0.name.dropLast(name.count)) }
        }
        if folder(of: ProtonPassImporter.encryptedDataFileName) != nil { throw PasswordImportError.encryptedProtonPass }
        guard let folder = folder(of: ProtonPassImporter.dataFileName),
              let file = archive.entry(named: folder + ProtonPassImporter.dataFileName) else {
            throw PasswordImportError.unknownFile
        }
        guard file.size <= PasswordImport.maximumJSONSize else { throw PasswordImportError.fileTooLarge }
        var data = try archive.contents(of: file)
        defer { SecureWipe.wipe(&data) }
        return try preview(json: data, archive: archive, folder: folder)
    }

    private static func preview(json data: Data, archive: ZipArchiveReader? = nil, folder: String = "") throws -> PasswordImportPreview {
        let root = try ImportJSON(data: data)
        if root.values["vaults"] is [String: Any] {
            return try ProtonPassImporter.preview(json: data, archive: archive, folder: folder)
        }
        if root.values["items"] is [Any] || root.values["encrypted"] is NSNumber {
            return try BitwardenImporter.preview(json: data, archive: archive)
        }
        throw PasswordImportError.unknownFile
    }

    private static func preview(csv data: Data) throws -> PasswordImportPreview {
        do {
            return try ApplePasswordsCSVImporter.preview(from: data)
        } catch PasswordImportError.unrecognizedFormat, PasswordImportError.notUTF8Text {
            // Not Apple's columns, or a text encoding only the reader below knows.
        }
        let records = try CSVTableImporter.records(in: data)
        guard let header = records.first else { throw PasswordImportError.noRows }
        if ProtonPassImporter.isCSVHeader(header) {
            return try ProtonPassImporter.preview(csv: records)
        }
        // One column is no table of logins but some other text.
        guard header.fields.count > 1 else { throw PasswordImportError.unknownFile }
        return try CSVTableImporter.preview(of: CSVTableImporter.table(for: records))
    }
}
