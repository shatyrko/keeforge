import Foundation

/// The entry search shared by the app and the AutoFill pickers: each entry's
/// title, user name, URLs, notes, tags, and unprotected custom fields are
/// folded into one string up front, so a keystroke is a single substring scan
/// per entry. A query that names fields (`EntrySearchQuery`) reads the entries.
struct EntrySearchIndex: Sendable {
    private(set) var entries: [KPEntry] = []
    private var haystacks: [String] = []
    /// What an entry's own fields don't say, for `tag:` and `group:`.
    private var tags: [[String]] = []
    private var groupPaths: [String] = []
    /// Whether a User Name, URL or Notes the database marks protected is
    /// searched. The app follows Search Protected Fields; the AutoFill picker
    /// always searches them, since it must keep finding protected user names.
    let includesProtectedFields: Bool

    init(includesProtectedFields: Bool) {
        self.includesProtectedFields = includesProtectedFields
    }

    /// Indexes each entry with its own tags, protected fields included.
    init(entries: [KPEntry]) {
        includesProtectedFields = true
        self.entries.reserveCapacity(entries.count)
        haystacks.reserveCapacity(entries.count)
        for entry in entries {
            append(entry, tags: entry.tags, groupPath: [])
        }
    }

    /// `tags` are the entry's effective tags, including any its groups give it,
    /// and `groupPath` the names of the groups around it, outermost first.
    mutating func append(_ entry: KPEntry, tags: [String], groupPath: [String]) {
        entries.append(entry)
        self.tags.append(tags)
        groupPaths.append(groupPath.map { "/" + $0 }.joined())
        haystacks.append(Self.fold(searchableFields(of: entry, tags: tags).joined(separator: "\n")))
    }

    /// The one place that decides which fields search sees. Title is always
    /// searched: it names the entry even when the database marks it protected.
    private func searchableFields(of entry: KPEntry, tags: [String]) -> [String] {
        let standardFields = ProtectedStandardField.allCases.flatMap { values(of: $0, in: entry) }
        return [entry.title] + standardFields + entry.additionalURLs + tags + customFields(of: entry).map(\.value)
    }

    private func values(of field: ProtectedStandardField, in entry: KPEntry) -> [String] {
        includesProtectedFields || entry.isProtected(field) == false ? [field.value(in: entry)] : []
    }

    /// The custom fields search may see: never a protected one, whatever the setting, nor what
    /// other apps store there for themselves. Extra URLs count as URLs instead.
    private func customFields(of entry: KPEntry) -> [(key: String, value: String)] {
        entry.displayCustomFields.filter { key, _ in
            entry.protectedStringKeys.contains(key) == false
                && Self.internalFieldPrefixes.contains(where: key.hasPrefix) == false
        }
        .map { (key: $0.key, value: $0.value) }
    }

    private static let internalFieldPrefixes = ["KP2A_", "KPEX_", "_etm_", "KeePassXC-Browser Settings", "KeePassHttp Settings"]

    /// Entries whose text contains the trimmed query, ignoring case and
    /// diacritics, in index order. Empty for a blank query.
    func entries(matching rawQuery: String) -> [KPEntry] {
        guard let query = Self.normalizedQuery(rawQuery) else { return [] }
        if let fieldQuery = EntrySearchQuery(rawQuery) {
            let deadline = ContinuousClock.now + Self.expressionTimeLimit
            return entries.indices.filter { index in
                fieldQuery.terms.allSatisfy { matches($0, at: index, deadline: deadline) }
            }
            .map { entries[$0] }
        }
        return zip(entries, haystacks).compactMap { entry, haystack in
            haystack.contains(query) ? entry : nil
        }
    }

    /// For all entries together: search runs on every keystroke.
    private static let expressionTimeLimit: Duration = .milliseconds(300)

    private func matches(_ term: EntrySearchQuery.Term, at index: Int, deadline: ContinuousClock.Instant) -> Bool {
        let entry = entries[index]
        let isMatch: Bool
        if case .state(let state) = term.field {
            isMatch = state.matches(entry)
        } else if term.field == .any, case .contains(let pieces) = term.pattern {
            isMatch = EntrySearchQuery.Pattern.contains(pieces, in: haystacks[index])
        } else {
            isMatch = term.pattern.matches(values(of: term.field, at: index), deadline: deadline)
        }
        return isMatch != term.isExcluded
    }

    private func values(of field: EntrySearchQuery.Field, at index: Int) -> [String] {
        let entry = entries[index]
        switch field {
        case .any: return searchableFields(of: entry, tags: tags[index])
        case .title: return [entry.title]
        case .username: return values(of: .username, in: entry)
        case .url: return values(of: .url, in: entry) + entry.additionalURLs
        case .notes: return values(of: .notes, in: entry)
        case .tag: return tags[index]
        case .group: return [groupPaths[index]]
        case .attachment: return entry.attachments.map(\.name)
        case .customField: return customFields(of: entry).flatMap { [$0.key, $0.value] }
        case .customFieldNamed(let name):
            return customFields(of: entry).filter { Self.fold($0.key) == Self.fold(name) }.map(\.value)
        case .state: return []
        }
    }

    /// The folded query, or nil when it is blank.
    private static func normalizedQuery(_ rawQuery: String) -> String? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : fold(trimmed)
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current).lowercased()
    }
}
