import Foundation
import OneTimeCodes

/// A password export file read into entries, before anything touches the
/// database. Holds plaintext passwords: keep it only as long as the import
/// screen is open.
struct PasswordImportPreview: Sendable {
    struct Item: Sendable, Equatable {
        /// 1-based, counting the header as row 1 — what a spreadsheet shows.
        /// Files without rows number their items instead.
        let row: Int
        let draft: EntryDraftPayload
        /// The verification-code link was not a TOTP link KeeForge can
        /// generate codes for, so it is kept as the protected
        /// `PasswordImport.unsupportedOTPFieldName` field instead.
        let keepsUnsupportedVerificationCode: Bool
        var groupPath: [String] = []
        var creationTime: Date?
        var modificationTime: Date?
        /// The other app had it in its trash.
        var isTrashed = false
    }

    struct SkippedRow: Sendable, Equatable {
        let row: Int
        let reason: SkipReason
        /// What to call the item where row numbers mean nothing to the user.
        var title: String?
    }

    enum SkipReason: Sendable, Equatable {
        case columnCountMismatch
        case malformedQuoting
        case noLoginData
        /// Fills resolve `{REF:…}` against the whole database, so values from
        /// a file never carry one.
        case fieldReference
    }

    let items: [Item]
    let skippedRows: [SkippedRow]
    var source = PasswordImportSource.applePasswords
    /// What the import changes, leaves out, or cannot know, for the user to read first.
    var notices: [PasswordImportNotice] = []
    /// Vaults and folders of the source, empty ones included.
    var groups: [EntryImportBatch.Group] = []
    /// Set for a CSV file whose columns the user can assign.
    var table: CSVImportTable?

    var attachmentCount: Int {
        items.reduce(0) { $0 + ($1.draft.attachments?.count ?? 0) }
    }

    var verificationCodeCount: Int {
        items.count(where: { $0.draft.totpConfig != nil })
    }

    var unsupportedVerificationCodeCount: Int {
        items.count(where: { $0.keepsUnsupportedVerificationCode })
    }

    /// Rows that look like a login the database already holds, or one an
    /// earlier row of the same file already adds. An export with vaults can
    /// hold two different items under one name, so there only an equal item
    /// repeats an earlier one.
    func likelyDuplicateRows(existing: [PasswordImport.LoginIdentity]) -> Set<Int> {
        var seen = Set(existing.map(PasswordImport.DuplicateKey.init))
        var duplicates: Set<Int> = []
        guard source.isSpreadsheet else {
            var earlier: [PasswordImport.DuplicateKey: [EntryDraftPayload]] = [:]
            for item in items {
                let key = PasswordImport.DuplicateKey(PasswordImport.LoginIdentity(item.draft))
                if seen.contains(key) || earlier[key, default: []].contains(item.draft) {
                    duplicates.insert(item.row)
                } else {
                    earlier[key, default: []].append(item.draft)
                }
            }
            return duplicates
        }
        for item in items {
            let key = PasswordImport.DuplicateKey(PasswordImport.LoginIdentity(item.draft))
            if seen.insert(key).inserted == false {
                duplicates.insert(item.row)
            }
        }
        return duplicates
    }
}

enum PasswordImportSource: Sendable, Equatable {
    case applePasswords
    case protonPass
    case protonPassCSV
    case bitwarden
    case onePassword
    case csv

    var isSpreadsheet: Bool {
        switch self {
        case .applePasswords, .protonPassCSV, .csv: true
        case .protonPass, .bitwarden, .onePassword: false
        }
    }
}

/// One thing the user should know about an import, with the items or files it is about.
struct PasswordImportNotice: Sendable, Equatable {
    enum Kind: Sendable, CaseIterable {
        /// Proton Pass's CSV has no passkeys, files, extra fields, or contents of some item types.
        case incompleteProtonCSV
        case itemsWithoutContent
        case sharedVaultsMissing
        case aliases
        case passkeysUnusable
        case passkeysWithExtraData
        case additionalPasskeys
        case filesMissing
        case filesAssignedByName
        case filesUnused
        case websiteRules
        case unknownItemTypes
        case reprompt
        case charactersRemoved
        case columnsIgnored
    }

    let kind: Kind
    var names: [String] = []
}

enum PasswordImportError: Error, Equatable, LocalizedError {
    case fileTooLarge
    case notUTF8Text
    case unrecognizedFormat
    case unterminatedQuotedField(row: Int)
    case noRows
    /// A Proton Pass export encrypted with PGP.
    case encryptedProtonPass
    case encryptedBitwarden
    /// A ZIP archive or JSON file that is damaged or over the reader's limits.
    case damagedFile
    case unknownFile

    var errorDescription: String? {
        switch self {
        case .fileTooLarge:
            String(localized: "This file is too large to be a password export.")
        case .notUTF8Text:
            String(localized: "This file is not a text file KeeForge can read.")
        case .unrecognizedFormat:
            String(localized: "This file is not an Apple Passwords export. KeeForge can currently import only the CSV file that the Passwords app exports.")
        case .unterminatedQuotedField(let row):
            String(localized: "The file is damaged: a quoted value that starts in row \(row) never ends. Export your passwords again and retry.")
        case .noRows:
            String(localized: "This export file contains no passwords.")
        case .encryptedProtonPass:
            String(localized: "This Proton Pass export is encrypted with PGP, which KeeForge can't read. In Proton Pass, open Settings ▸ Export and choose the ZIP format.")
        case .encryptedBitwarden:
            String(localized: "This Bitwarden export is encrypted. In Bitwarden, export the vault again and choose the .json file format, or .zip to include attachments.")
        case .damagedFile:
            String(localized: "This export file is damaged or incomplete. Export your passwords again and retry.")
        case .unknownFile:
            String(localized: "KeeForge does not recognize this file. It can import exports from Proton Pass, Bitwarden, 1Password (.1pux) and Apple Passwords, and CSV files from other apps.")
        }
    }
}

enum PasswordImport {
    /// Custom field that keeps an `OTPAuth` value KeeForge cannot turn into
    /// codes, such as an HOTP link, so it is not lost.
    static let unsupportedOTPFieldName = "OTPAuth"

    /// Well above any real export; bounds what a mistaken pick loads into memory.
    static let maximumFileSize = 16 * 1024 * 1024
    static let maximumJSONSize = 64 * 1024 * 1024
    /// An archive also carries attached files, which one database can hold 256 MiB of.
    static let maximumArchiveSize = 256 * 1024 * 1024

    struct LoginIdentity: Sendable, Equatable {
        var title: String
        var username: String
        var url: String

        init(title: String, username: String, url: String) {
            self.title = title
            self.username = username
            self.url = url
        }

        init(_ draft: EntryDraftPayload) {
            self.init(title: draft.title, username: draft.username, url: draft.url)
        }
    }

    /// Same website and user name. The title only decides when there is no
    /// website, where the user name alone would match far too much.
    fileprivate struct DuplicateKey: Hashable {
        let url: String
        let username: String
        let title: String?

        init(_ identity: LoginIdentity) {
            let url = Self.normalizedURL(identity.url)
            self.url = url
            username = identity.username.trimmingCharacters(in: .whitespacesAndNewlines)
            title = url.isEmpty ? identity.title.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        }

        /// Only the scheme and host ignore case; the rest of an address can
        /// tell two logins apart (`/Tenant` and `/tenant`).
        static func normalizedURL(_ rawURL: String) -> String {
            let url = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let scheme: String
            let remainder: Substring
            if let separator = url.range(of: "://") {
                scheme = url[..<separator.lowerBound].lowercased() + "://"
                remainder = url[separator.upperBound...]
            } else {
                // A bare `example.com/Path` still starts with its host.
                scheme = ""
                remainder = url[...]
            }

            let authorityEnd = remainder.firstIndex { "/?#".contains($0) } ?? remainder.endIndex
            let authority = remainder[..<authorityEnd]
            let hostStart = authority.lastIndex(of: "@").map(authority.index(after:)) ?? authority.startIndex
            return scheme
                + String(authority[..<hostStart])
                + authority[hostStart...].lowercased()
                + String(remainder[authorityEnd...])
        }
    }
}

/// The CSV the Passwords app (and Safari before it) exports:
/// `Title,URL,Username,Password,Notes,OTPAuth`.
enum ApplePasswordsCSVImporter {
    private enum Column: String, CaseIterable {
        case title = "title"
        case url = "url"
        case username = "username"
        case password = "password"
        case notes = "notes"
        case otpAuth = "otpauth"
    }

    /// Older Safari exports lack `Notes`, and `OTPAuth` arrived later still.
    private static let requiredColumns: Set<Column> = [.title, .url, .username, .password]

    static func preview(from data: Data) throws -> PasswordImportPreview {
        guard data.count <= PasswordImport.maximumFileSize else {
            throw PasswordImportError.fileTooLarge
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw PasswordImportError.notUTF8Text
        }

        let records: [CSVReader.Record]
        do {
            records = try CSVReader.records(in: text)
        } catch CSVReader.ReadError.unterminatedQuotedField(let recordIndex) {
            throw PasswordImportError.unterminatedQuotedField(row: recordIndex + 1)
        }

        guard let header = records.first else {
            throw PasswordImportError.unrecognizedFormat
        }
        let columns = try columnIndices(header: header)

        var items: [PasswordImportPreview.Item] = []
        var skippedRows: [PasswordImportPreview.SkippedRow] = []
        for (offset, record) in records.dropFirst().enumerated() {
            let row = offset + 2
            if record.isMalformed {
                skippedRows.append(.init(row: row, reason: .malformedQuoting))
            } else if record.fields.count != header.fields.count {
                skippedRows.append(.init(row: row, reason: .columnCountMismatch))
            } else if record.fields.contains(where: FieldReferenceResolver.containsPlaceholder) {
                skippedRows.append(.init(row: row, reason: .fieldReference))
            } else if let item = item(from: record.fields, row: row, columns: columns) {
                items.append(item)
            } else {
                skippedRows.append(.init(row: row, reason: .noLoginData))
            }
        }

        guard items.isEmpty == false || skippedRows.isEmpty == false else {
            throw PasswordImportError.noRows
        }
        return PasswordImportPreview(items: items, skippedRows: skippedRows)
    }

    /// Every column must be one this importer maps, so no value in the file
    /// is dropped without the user being told.
    private static func columnIndices(header: CSVReader.Record) throws -> [Column: Int] {
        guard header.isMalformed == false else {
            throw PasswordImportError.unrecognizedFormat
        }
        var indices: [Column: Int] = [:]
        for (index, name) in header.fields.enumerated() {
            let normalized = name.trimmingCharacters(in: .whitespaces).lowercased()
            guard let column = Column(rawValue: normalized), indices[column] == nil else {
                throw PasswordImportError.unrecognizedFormat
            }
            indices[column] = index
        }
        guard requiredColumns.isSubset(of: indices.keys) else {
            throw PasswordImportError.unrecognizedFormat
        }
        return indices
    }

    private static func item(
        from fields: [String],
        row: Int,
        columns: [Column: Int]
    ) -> PasswordImportPreview.Item? {
        func value(_ column: Column) -> String {
            columns[column].map { fields[$0] } ?? ""
        }

        let otpAuth = value(.otpAuth).trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = EntryDraftPayload(
            title: value(.title),
            username: value(.username),
            password: value(.password),
            url: value(.url),
            notes: value(.notes)
        )

        let hasLoginData = [draft.title, draft.username, draft.password, draft.url, draft.notes, otpAuth]
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false }
        guard hasLoginData else { return nil }

        var keepsUnsupportedVerificationCode = false
        if otpAuth.isEmpty == false {
            if let uri = try? OTPAuthURI(string: otpAuth) {
                draft.totpConfig = EntryDraftPayload.TOTPConfiguration(
                    secret: uri.secret,
                    period: uri.period,
                    digits: uri.digits,
                    algorithm: uri.algorithm,
                    encoder: uri.encoder,
                    otpauthURI: uri.rawURI
                )
            } else {
                draft.customFields[PasswordImport.unsupportedOTPFieldName] = otpAuth
                draft.protectedCustomFieldKeys = [PasswordImport.unsupportedOTPFieldName]
                keepsUnsupportedVerificationCode = true
            }
        }

        return PasswordImportPreview.Item(
            row: row,
            draft: draft,
            keepsUnsupportedVerificationCode: keepsUnsupportedVerificationCode
        )
    }
}
