import Foundation

/// Reads the CSV export of any app, with the columns assigned by their names
/// at first and by the user from then on.
enum CSVTableImporter {
    static let keePassXCHeader = [
        "Group", "Title", "Username", "Password", "URL", "Notes", "TOTP", "Icon", "Last Modified", "Created",
    ]

    /// The records of a CSV file separated by commas, semicolons or tabs,
    /// whichever its first line has most of.
    static func records(in data: Data) throws -> [CSVReader.Record] {
        guard data.count <= PasswordImport.maximumFileSize else { throw PasswordImportError.fileTooLarge }
        guard let text = text(of: data), text.contains("\0") == false else { throw PasswordImportError.notUTF8Text }
        do {
            return try CSVReader.records(in: text, delimiter: delimiter(of: text))
        } catch CSVReader.ReadError.unterminatedQuotedField(let index) {
            throw PasswordImportError.unterminatedQuotedField(row: index + 1)
        }
    }

    private static func text(of data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data, encoding: .utf8)
    }

    private static func delimiter(of text: String) -> Unicode.Scalar {
        var counts: [Unicode.Scalar: Int] = [",": 0, ";": 0, "\t": 0]
        var isInQuotes = false
        for scalar in text.unicodeScalars {
            if scalar == "\"" { isInQuotes.toggle() }
            if isInQuotes { continue }
            if scalar == "\n" || scalar == "\r" { break }
            counts[scalar]? += 1
        }
        let best = [",", ";", "\t"].map { (scalar: $0 as Unicode.Scalar, count: counts[$0] ?? 0) }
            .reduce((scalar: "," as Unicode.Scalar, count: 0)) { $1.count > $0.count ? $1 : $0 }
        return best.scalar
    }

    // MARK: - Columns

    /// A first table for `records`, with every column assigned that its name explains.
    static func table(for records: [CSVReader.Record]) throws -> CSVImportTable {
        guard let header = records.first else { throw PasswordImportError.noRows }
        let names = header.fields.map(plainName)
        var roles = names.map { roleNames[$0] }
        // One value of each kind per entry: the first column that names it wins.
        var taken: Set<CSVColumnRole> = []
        for index in roles.indices {
            guard let role = roles[index], role.isExclusive else { continue }
            if taken.insert(role).inserted == false { roles[index] = nil }
        }
        if taken.contains(.username) == false, let email = names.firstIndex(where: emailNames.contains) {
            roles[email] = .username
        }
        let hasHeaderRow = roles.contains { $0 != nil }
        guard hasHeaderRow else {
            return CSVImportTable(records: records, hasHeaderRow: false,
                                  roles: Array(repeating: .protectedCustomField, count: header.fields.count))
        }

        var table = CSVImportTable(records: records, hasHeaderRow: true, roles: zip(roles, header.fields).map { role, name in
            role ?? (ImportFieldName.suggestsSecret(name) ? .protectedCustomField : .customField)
        })
        if header.fields == keePassXCHeader {
            table.setRole(.ignored, forColumn: 7)
            table.groupPathsStartAtDatabase = true
        }
        return table
    }

    private static func plainName(_ name: String) -> String {
        name.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static let emailNames: Set<String> = ["email", "mail", "emailaddress"]
    private static let roleNames: [String: CSVColumnRole] = {
        let names: [CSVColumnRole: [String]] = [
            .title: ["title", "name", "account", "accountname", "entry", "item"],
            .username: ["username", "user", "login", "loginname", "loginusername", "userid", "userlogin"],
            .password: ["password", "loginpassword", "pass", "pwd"],
            .website: ["url", "website", "web", "site", "loginuri", "uri", "webaddress", "websiteurl", "loginurl", "urls"],
            .notes: ["notes", "note", "extra", "comments", "comment"],
            .verificationCode: ["totp", "otp", "otpauth", "otpsecret", "logintotp", "totpsecret", "onetimepassword", "twofactorsecret"],
            .group: ["group", "grouping", "folder", "vault", "category", "groupname"],
            .tags: ["tags", "tag", "labels"],
            .favorite: ["fav", "favorite", "favourite", "favorites", "pinned", "starred"],
            .created: ["created", "createtime", "timecreated", "creationdate", "createdat", "creationtime"],
            .modified: ["lastmodified", "modifytime", "modified", "timepasswordchanged", "updatedat", "modificationtime", "lastmodificationtime"],
        ]
        return Dictionary(uniqueKeysWithValues: names.flatMap { role, names in names.map { ($0, role) } })
    }()

    // MARK: - Entries

    static func preview(of table: CSVImportTable) throws -> PasswordImportPreview {
        var collector = ImportCollector()
        for index in 0..<table.columnCount where table.roles[index] == .ignored {
            let hasValues = table.rows.contains { $0.fields.indices.contains(index) && $0.fields[index].isEmpty == false }
            if hasValues { collector.note(.columnsIgnored, table.columnName(index)) }
        }
        let database = commonFirstGroup(of: table)
        for (offset, record) in table.rows.enumerated() {
            let row = offset + (table.hasHeaderRow ? 2 : 1)
            if record.isMalformed {
                collector.skip(row: row, reason: .malformedQuoting)
            } else if record.fields.count != table.columnCount {
                collector.skip(row: row, reason: .columnCountMismatch)
            } else {
                collector.add(entry(from: record.fields, table: table, database: database), row: row)
            }
        }
        return try collector.preview(source: .csv, table: table)
    }

    private static func entry(from fields: [String], table: CSVImportTable, database: String?) -> ImportedEntry {
        var entry = ImportedEntry()
        // The code's link is labelled with the title and user name, so it comes last.
        for (index, value) in fields.enumerated() where table.roles[index] != .verificationCode {
            switch table.roles[index] {
            case .ignored, .verificationCode: break
            case .title: entry.title = value
            case .username: entry.username = value
            case .password: entry.password = value
            case .website: value.split(whereSeparator: \.isNewline).forEach { entry.addWebsite(String($0)) }
            case .notes: entry.notes += entry.notes.isEmpty || value.isEmpty ? value : "\n" + value
            case .group:
                var path = value.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
                if let database, path.first == database { path.removeFirst() }
                entry.groupPath = path
            case .tags: entry.tags += TagNormalizer.tags(fromText: value)
            case .favorite: entry.isFavorite = ["1", "true", "yes"].contains(value.lowercased())
            case .created, .modified:
                guard let date = ImportDate.date(from: value) else {
                    if value != "0" { entry.add(table.columnName(index), value) }
                    break
                }
                if table.roles[index] == .created { entry.creationTime = date } else { entry.modificationTime = date }
            case .customField: entry.add(table.columnName(index), value)
            case .protectedCustomField: entry.add(table.columnName(index), value, protected: true)
            }
        }
        for (index, value) in fields.enumerated() where table.roles[index] == .verificationCode {
            entry.addVerificationCode(value)
        }
        return entry
    }

    private static func commonFirstGroup(of table: CSVImportTable) -> String? {
        guard table.groupPathsStartAtDatabase, let column = table.roles.firstIndex(of: .group) else { return nil }
        let names = Set(table.rows.compactMap { record in
            record.fields.indices.contains(column) ? record.fields[column].split(separator: "/").first.map(String.init) : nil
        })
        return names.count == 1 ? names.first : nil
    }
}
