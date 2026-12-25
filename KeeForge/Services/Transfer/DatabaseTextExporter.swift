import Foundation
import KDBXKit
import KDBXXML
import OneTimeCodes

/// The formats a database can leave the app in without encryption.
enum DatabaseTextFormat: String, CaseIterable, Identifiable, Sendable {
    case csv
    case html
    case xml

    var id: Self { self }
}

/// Turns a database into a file anyone can read. The result holds every
/// password in plaintext: make it only once the user has picked where it goes,
/// and wipe it when it is written.
///
/// Field references (`{REF:…}`) are written as they are stored, never resolved.
enum DatabaseTextExporter {
    struct Output {
        var data: Data
        /// Values with control characters XML cannot carry, which became U+FFFD.
        var alteredValueCount = 0
    }

    static func export(_ database: DatabaseDraft, name: String, as format: DatabaseTextFormat) throws -> Output {
        switch format {
        case .csv: Output(data: try csv(database))
        case .html: Output(data: try html(database, name: name))
        case .xml: try KeePassXMLExporter.export(database)
        }
    }

    /// The database's groups in order with the names above each, without the recycle bin.
    private static func forEachGroup(in database: DatabaseDraft, _ body: ([String], KPGroup) throws -> Void) rethrows {
        let recycleBinIDs = [database.meta.recycleBinUUID, database.rootGroup.recycleBinUUID]
        func visit(_ group: KPGroup, path: [String]) throws {
            guard recycleBinIDs.contains(group.id) == false else { return }
            let path = path + [group.name]
            try body(path, group)
            for child in group.groups { try visit(child, path: path) }
        }
        // The outermost group stands for the document, not for a group in it.
        let root = database.rootGroup
        for group in root.entries.isEmpty ? root.groups : [root] { try visit(group, path: []) }
    }

    /// The entry's code as an `otpauth://` link, whatever fields the database keeps it in.
    private static func verificationCodeLink(of entry: KPEntry, in database: DatabaseDraft) throws -> String {
        guard let code = entry.totpConfig else { return "" }
        if code.keeOTPSource == nil, let link = entry.otpURL, link.lowercased().hasPrefix("otpauth://") { return link }
        let secret = try code.secret.decrypt(using: database.writerSessionKey)
        let bytes = try code.decodedSecret?.decryptData(using: database.writerSessionKey) ?? Base32.decode(secret)
        return OTPAuthURI.string(
            secret: bytes.map { Base32.encode($0) } ?? secret, issuer: entry.title, accountName: entry.username,
            period: code.period, digits: code.digits, algorithm: code.algorithm, encoder: code.encoder
        )
    }

    // MARK: - CSV

    /// The columns and quoting KeePassXC writes. A value that a spreadsheet
    /// would run as a formula stays as it is: changing it would import back as
    /// a different password.
    private static func csv(_ database: DatabaseDraft) throws -> Data {
        var output = Data()
        func append(_ fields: [String]) {
            output.append(contentsOf: fields.map { "\"" + $0.replacing("\"", with: "\"\"") + "\"" }.joined(separator: ",").utf8)
            output.append(UInt8(ascii: "\n"))
        }
        let formatter = ISO8601DateFormatter()
        append(CSVTableImporter.keePassXCHeader)
        try forEachGroup(in: database) { path, group in
            for entry in group.entries {
                append([
                    path.joined(separator: "/"), entry.title, entry.username,
                    try entry.password.decrypt(using: database.writerSessionKey), entry.url, entry.notes,
                    try verificationCodeLink(of: entry, in: database), String(entry.iconID),
                    entry.lastModificationTime.map(formatter.string) ?? "", entry.creationTime.map(formatter.string) ?? "",
                ])
            }
        }
        return output
    }

    // MARK: - HTML

    /// One page to read or print. It loads nothing and runs nothing, whatever an entry says.
    private static func html(_ database: DatabaseDraft, name: String) throws -> Data {
        var page = """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <title>\(escaped(name))</title>
        <style>
        body { font: 10pt -apple-system, sans-serif; margin: 2em; color: #000; background: #fff; }
        h1 { font-size: 16pt; } h2 { font-size: 13pt; margin: 1.6em 0 0.4em; border-bottom: 1px solid #999; }
        table { width: 100%; border-collapse: collapse; margin: 0 0 1em; break-inside: avoid; }
        caption { text-align: left; font-weight: bold; padding: 0.3em 0; }
        th { width: 11em; text-align: left; font-weight: normal; color: #555; }
        th, td { vertical-align: top; padding: 0.15em 0.5em 0.15em 0; border-top: 1px solid #ddd; }
        td { white-space: pre-wrap; overflow-wrap: anywhere; } td.value { font-family: ui-monospace, Menlo, monospace; }
        </style></head><body>
        <h1>\(escaped(name))</h1>

        """
        try forEachGroup(in: database) { path, group in
            if group.entries.isEmpty, group.notes.isEmpty { return }
            page += "<h2>\(escaped(path.joined(separator: " ▸ ")))</h2>\n"
            if group.notes.isEmpty == false { page += "<p>\(escaped(group.notes))</p>\n" }
            for entry in group.entries {
                page += "<table><caption>\(escaped(entry.title))</caption>\n"
                for row in try rows(of: entry, in: database) where row.value.isEmpty == false {
                    page += "<tr><th>\(escaped(row.name))</th><td\(row.isCode ? " class=\"value\"" : "")>\(escaped(row.value))</td></tr>\n"
                }
                page += "</table>\n"
            }
        }
        page += "</body></html>\n"
        return Data(page.utf8)
    }

    private struct Row {
        let name: String
        let value: String
        var isCode = false
    }

    private static func rows(of entry: KPEntry, in database: DatabaseDraft) throws -> [Row] {
        let key = database.writerSessionKey
        var rows = [
            Row(name: String(localized: "Username"), value: entry.username, isCode: true),
            Row(name: String(localized: "Password"), value: try entry.password.decrypt(using: key), isCode: true),
            Row(name: String(localized: "Website"), value: entry.url, isCode: true),
            Row(name: String(localized: "Verification Code"), value: try verificationCodeLink(of: entry, in: database), isCode: true),
        ]
        var fields = entry.customFields
        if let sealed = entry.passkeyPrivateKey { fields[PasskeyCredential.privateKeyPEMKey] = try sealed.decrypt(using: key) }
        if let source = entry.totpConfig?.keeOTPSource?.fieldName { fields[source] = nil }
        rows += entry.orderedCustomFieldKeys(in: Set(fields.keys)).map { Row(name: $0, value: fields[$0] ?? "", isCode: true) }
        rows += [
            Row(name: String(localized: "Notes"), value: entry.notes),
            Row(name: String(localized: "Tags"), value: entry.tags.joined(separator: ", ")),
            Row(name: String(localized: "Attachments"), value: entry.attachments.map(\.name).joined(separator: "\n")),
            Row(name: String(localized: "Expires"), value: entry.enabledExpiryTime?.formatted(date: .abbreviated, time: .shortened) ?? ""),
        ]
        return rows
    }

    private static func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&#39;"
            case "\0"..."\u{8}", "\u{B}", "\u{C}", "\u{E}"..."\u{1F}", "\u{7F}": result += "\u{FFFD}"
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
