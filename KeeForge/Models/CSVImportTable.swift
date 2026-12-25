import Foundation

/// What a column of an imported CSV file becomes in an entry.
enum CSVColumnRole: Sendable, Hashable, CaseIterable {
    case ignored
    case title
    case username
    case password
    case website
    case notes
    case verificationCode
    case group
    case tags
    case favorite
    case created
    case modified
    case customField
    case protectedCustomField

    /// Only one column can fill these; the rest add up.
    var isExclusive: Bool {
        switch self {
        case .title, .username, .password, .group, .favorite, .created, .modified: true
        case .ignored, .website, .notes, .verificationCode, .tags, .customField, .protectedCustomField: false
        }
    }
}

/// A CSV file as read, with the role each column has been given. Holds
/// plaintext passwords, like the preview it belongs to.
struct CSVImportTable: Sendable, Equatable {
    let records: [CSVReader.Record]
    /// Whether the first record names the columns.
    var hasHeaderRow: Bool
    private(set) var roles: [CSVColumnRole]
    /// Every group path starts with the exported database's own name, which is no group here.
    var groupPathsStartAtDatabase = false

    init(records: [CSVReader.Record], hasHeaderRow: Bool, roles: [CSVColumnRole]) {
        self.records = records
        self.hasHeaderRow = hasHeaderRow
        self.roles = roles
    }

    var columnCount: Int { roles.count }

    var rows: ArraySlice<CSVReader.Record> {
        hasHeaderRow ? records.dropFirst() : records[...]
    }

    func columnName(_ index: Int) -> String {
        if hasHeaderRow, let header = records.first, header.fields.indices.contains(index) {
            let name = header.fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty == false { return name }
        }
        return String(localized: "Column \(index + 1)")
    }

    /// Gives a column a role, taking an exclusive one away from the column that had it.
    mutating func setRole(_ role: CSVColumnRole, forColumn index: Int) {
        guard roles.indices.contains(index) else { return }
        if role.isExclusive, let previous = roles.firstIndex(of: role), previous != index {
            roles[previous] = role == .password ? .protectedCustomField : .customField
        }
        roles[index] = role
    }
}
