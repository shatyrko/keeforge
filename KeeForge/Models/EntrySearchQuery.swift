import Foundation

/// A search that names fields, in the syntax KeePassXC uses: `user:anna url:example -tag:old`.
/// Every term must match. A term is a word or a "quoted phrase", with an optional field and an
/// optional sign in front: `-` leaves matches out, `+` wants the whole value as written, and `*`
/// reads the text as a regular expression.
///
/// There is deliberately no field for passwords, codes or protected custom fields.
struct EntrySearchQuery {
    enum Field: Equatable {
        /// Everything a plain search looks at.
        case any
        case title, username, url, notes, tag, group, attachment
        /// Names and values of custom fields.
        case customField
        /// The value of the one custom field named, `_Name:value`.
        case customFieldNamed(String)
        case state(State)

        fileprivate init?(_ name: String) {
            switch name.lowercased() {
            case "title": self = .title
            case "user", "username": self = .username
            case "url": self = .url
            case "note", "notes": self = .notes
            case "tag", "tags": self = .tag
            case "group": self = .group
            case "attachment", "file": self = .attachment
            case "field", "attribute": self = .customField
            default:
                guard name.hasPrefix("_"), name.count > 1 else { return nil }
                self = .customFieldNamed(String(name.dropFirst()))
            }
        }
    }

    /// `is:expired`, `is:favorite`, `has:code` and so on.
    enum State: Equatable {
        case expired, favorite, code, passkey, attachment, password

        fileprivate init?(prefix: String, value: String) {
            switch (prefix.lowercased(), value.lowercased()) {
            case ("is", "expired"): self = .expired
            case ("is", "favorite"), ("is", "favourite"): self = .favorite
            case ("has", "code"), ("has", "totp"): self = .code
            case ("has", "passkey"): self = .passkey
            case ("has", "attachment"), ("has", "file"): self = .attachment
            case ("has", "password"): self = .password
            default: return nil
            }
        }

        func matches(_ entry: KPEntry) -> Bool {
            switch self {
            case .expired: entry.isExpired()
            case .favorite: entry.tags.contains(where: FavoriteTag.matches)
            case .code: entry.hasTOTP
            case .passkey: entry.hasPasskey
            case .attachment: entry.attachments.isEmpty == false
            case .password: entry.hasPassword
            }
        }
    }

    enum Pattern {
        /// Folded text, in pieces that follow each other with anything between them (`exa*.com`).
        case contains([String])
        case exact(String)
        /// Nil while the expression is not valid, as halfway through typing it: matches nothing.
        case expression(NSRegularExpression?)
    }

    struct Term {
        let field: Field
        let pattern: Pattern
        let isExcluded: Bool
    }

    let terms: [Term]

    /// Nil when nothing in the text uses this syntax: it is then searched for as it stands.
    init?(_ text: String) {
        var terms: [Term] = []
        var usesSyntax = false
        var rest = Substring(text)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            guard rest.isEmpty == false else { break }
            let isFirst = terms.isEmpty
            let start = rest

            let signs = rest.prefix { "-!+*".contains($0) }
            rest = rest.dropFirst(signs.count)
            var name: String?
            if let colon = rest.firstIndex(where: { $0 == ":" || $0.isWhitespace || Self.quotes.contains($0) }),
               rest[colon] == ":" {
                let candidate = String(rest[..<colon])
                if Field(candidate) != nil || ["is", "has"].contains(candidate.lowercased()) {
                    name = candidate
                    rest = rest[rest.index(after: colon)...]
                }
            }
            let isQuoted = rest.first.map(Self.quotes.contains) == true
            var value = Self.takeValue(from: &rest, isQuoted: isQuoted)

            var field = Field.any
            if let name {
                // `user:` with nothing after it yet.
                guard value.isEmpty == false else { continue }
                if let named = Field(name) {
                    field = named
                } else if let state = State(prefix: name, value: value) {
                    field = .state(state)
                } else {
                    // `is:something` is ordinary text.
                    value = String(start[..<rest.startIndex])
                    terms.append(Term(field: .any, pattern: .contains([EntrySearchIndex.fold(value)]), isExcluded: false))
                    continue
                }
            }
            // A sign before a plain word can belong to the word, unless another term came before it.
            let hasSign = signs.isEmpty == false && value.isEmpty == false
                && (name != nil || isQuoted || (isFirst == false && signs.allSatisfy { "-!".contains($0) }))
            if name == nil, hasSign == false {
                value = signs + value
            }
            guard value.isEmpty == false else { continue }
            usesSyntax = usesSyntax || name != nil || isQuoted || hasSign

            let pattern: Pattern = if hasSign, signs.contains("*") {
                .expression(try? NSRegularExpression(pattern: value, options: .caseInsensitive))
            } else if hasSign, signs.contains("+") {
                .exact(value)
            } else if isQuoted || name == nil {
                .contains([EntrySearchIndex.fold(value)])
            } else {
                .contains(EntrySearchIndex.fold(value).split(separator: "*").map(String.init))
            }
            let isExcluded = hasSign && signs.contains { "-!".contains($0) }
            terms.append(Term(field: field, pattern: pattern, isExcluded: isExcluded))
        }
        guard usesSyntax, terms.isEmpty == false else { return nil }
        self.terms = terms
    }

    /// Straight quotes, and the curly ones macOS may put in their place.
    private static let quotes: Set<Character> = ["\"", "“", "”", "„"]

    /// The text up to the closing quote, or to the next space. A quote not closed yet runs to the end.
    private static func takeValue(from rest: inout Substring, isQuoted: Bool) -> String {
        if isQuoted {
            rest = rest.dropFirst()
            let value = rest.prefix { quotes.contains($0) == false }
            rest = rest.dropFirst(value.count + 1)
            return String(value)
        }
        let value = rest.prefix { $0.isWhitespace == false }
        rest = rest.dropFirst(value.count)
        return String(value)
    }
}

extension EntrySearchQuery.Pattern {
    /// Whether one of the values matches. `deadline` stops an expression that would take forever.
    func matches(_ values: [String], deadline: ContinuousClock.Instant) -> Bool {
        switch self {
        case .contains(let pieces):
            return values.contains { Self.contains(pieces, in: EntrySearchIndex.fold($0)) }
        case .exact(let text):
            return values.contains(text)
        case .expression(let expression):
            guard let expression else { return false }
            return values.contains { Self.firstMatch(of: expression, in: $0, deadline: deadline) }
        }
    }

    static func contains(_ pieces: [String], in text: String) -> Bool {
        var rest = text[...]
        for piece in pieces {
            guard let range = rest.range(of: piece) else { return false }
            rest = rest[range.upperBound...]
        }
        return true
    }

    private static func firstMatch(of expression: NSRegularExpression, in text: String, deadline: ContinuousClock.Instant) -> Bool {
        guard ContinuousClock.now < deadline else { return false }
        var found = false
        expression.enumerateMatches(in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)) { result, _, stop in
            if result != nil { found = true }
            if found || ContinuousClock.now >= deadline { stop.pointee = true }
        }
        return found
    }
}
