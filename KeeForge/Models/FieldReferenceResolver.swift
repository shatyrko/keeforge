import CryptoKit
import Foundation

/// Resolves the placeholders KeePassXC does, against a snapshot of the entry tree, for display,
/// copy, AutoFill and opening URLs only:
///
/// - of the entry itself: `{TITLE}`, `{USERNAME}`, `{PASSWORD}`, `{NOTES}`, `{URL}` and its parts
///   (`{URL:HOST}`…), `{TOTP}`, `{UUID}`, and `{S:Name}` for any string field;
/// - `{REF:<Wanted>@<SearchIn>:<Text>}` for another entry's field, whose own placeholders then
///   resolve for that entry;
/// - `{T-CONV:/text/type/}` and `{T-REPLACE-RX:/text/search/replace/}`, whose result resolves again;
/// - `{DT_SIMPLE}`, `{DT_UTC_YEAR}` and the other dates, and `{DB_DIR}`.
///
/// Names ignore case, braces nest, and anything else stays literal. Wanted and SearchIn codes: `T`
/// title, `U` username, `P` password, `A` URL, `N` notes, `I` UUID; SearchIn additionally accepts
/// `O` (any custom field). `@I` matches the 32-hex UUID exactly; the other SearchIn codes match a
/// case-insensitive substring, first hit in tree order. References that do not resolve — unknown
/// codes, no match, undecryptable password — stay literal, as KeePass does. Never run this on an
/// edit or save path: a resolved value written back would replace the placeholder with its value.
///
/// A placeholder that reads or matches a protected value (a password, or a
/// string field other than Title that the entry marks protected) resolves only with
/// `.protectedValues` clearance, which callers claim after the device-owner
/// gate or inside AutoFill's own authentication. Without it nothing protected
/// is decrypted or read and the whole value comes back `.needsProtectedValue`.
/// A verification code is not protected, as on every other surface.
struct FieldReferenceResolver: Sendable {
    enum Clearance: Sendable {
        case unprotectedValues
        case protectedValues
    }

    enum Resolution: Equatable, Sendable {
        case resolved(String)
        case needsProtectedValue

        var value: String? {
            if case .resolved(let value) = self { return value }
            return nil
        }
    }

    /// How far values that hold placeholders themselves are followed.
    static let maxDepth = 10

    private let entries: [KPEntry]
    private let entriesByID: [UUID: KPEntry]
    private let sessionKey: SymmetricKey?
    private let databaseDirectory: @Sendable () -> String?

    /// `databaseDirectory` is asked only for `{DB_DIR}`, which stays literal when it has no answer:
    /// a cloud database, or AutoFill's copy, lies in no folder of the user's.
    init(
        entries: [KPEntry], sessionKey: SymmetricKey?, databaseDirectory: @escaping @Sendable () -> String? = { nil }
    ) {
        self.entries = entries
        self.entriesByID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.sessionKey = sessionKey
        self.databaseDirectory = databaseDirectory
    }

    /// `text` with its placeholders resolved as `entry`'s own: a history version resolves its own fields.
    func resolve(
        _ text: String,
        for entry: KPEntry,
        clearance: Clearance = .unprotectedValues,
        date: Date = Date()
    ) -> Resolution {
        guard Self.containsPlaceholder(text) else { return .resolved(text) }
        var run = Run(clearance: clearance, date: date)
        do {
            return .resolved(try expand(text, for: entry, depth: Self.maxDepth, in: &run))
        } catch {
            return .needsProtectedValue
        }
    }

    /// Whether resolving could change `value`. Values a website, link or import file chose are refused
    /// when it could: a fill would send another entry's data, through `{REF:…}` or a `{T-CONV:…}` that
    /// spells one, or at least not what the user saved.
    static func containsPlaceholder(_ value: String) -> Bool {
        guard let lastClosing = value.lastIndex(of: "}") else { return false }
        if isEscaped(value) { return true }
        var rest = value[..<lastClosing]
        while let opening = rest.firstIndex(of: "{") {
            let head = value[value.index(after: opening)...].prefix(longestName + 1)
            if Placeholder(head.prefix { $0 != "}" }) != nil { return true }
            rest = rest[rest.index(after: opening)...]
        }
        return false
    }

    // MARK: - Expansion

    private struct ProtectedValueNeeded: Error {}

    /// What one resolution may do in all, so that a value which refers to itself several times over
    /// cannot grow without end. Past a limit placeholders stay literal.
    private struct Run {
        let clearance: Clearance
        let date: Date
        var remainingPlaceholders = 1_000
        var remainingCharacters = 1_000_000
        let regexDeadline = ContinuousClock.now + .milliseconds(100)

        var isCleared: Bool { clearance == .protectedValues }
    }

    private enum Lookup {
        /// Final text.
        case value(String)
        /// Text whose placeholders resolve in turn, for this entry.
        case nested(String, KPEntry)
        case unresolved
    }

    private func expand(
        _ text: String, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> String {
        guard depth > 0 else { return text }
        // KeePassXC's way to write a value in braces that is not a placeholder.
        if Self.isEscaped(text) { return "{" + text.dropFirst(2).dropLast(2) + "}" }
        var output = ""
        var cursor = text.startIndex
        for group in Self.outermostGroups(in: text) {
            output += text[cursor..<group.lowerBound]
            output += try expandGroup(text[group], for: entry, depth: depth, in: &run)
            cursor = group.upperBound
        }
        output += text[cursor...]
        return output
    }

    /// `group` includes its braces.
    private func expandGroup(
        _ group: Substring, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> String {
        guard run.remainingPlaceholders > 0 else { return String(group) }
        run.remainingPlaceholders -= 1
        let content = group.dropFirst().dropLast()
        guard let placeholder = Placeholder(content) else {
            let inner = try expand(String(content), for: entry, depth: depth - 1, in: &run)
            // As in KeePassXC, `{{TITLE}}` is `{TITLE}`.
            let wrapsPlaceholder = content.first == "{" && Placeholder(content.dropFirst().dropLast()) != nil
                && Self.outermostGroups(in: String(content)).count == 1 && content.last == "}"
            return wrapsPlaceholder ? inner : "{\(inner)}"
        }
        let lookup = try look(up: placeholder, for: entry, depth: depth, in: &run)
        switch lookup {
        case .unresolved:
            return String(group)
        case .value(let value), .nested(let value, _):
            guard value.utf8.count <= run.remainingCharacters else { return String(group) }
            run.remainingCharacters -= value.utf8.count
            guard case .nested(_, let owner) = lookup else { return value }
            return try expand(value, for: owner, depth: depth - 1, in: &run)
        }
    }

    private func look(
        up placeholder: Placeholder, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> Lookup {
        switch placeholder {
        case .field(let code):
            return try field(code, of: entry, in: run).map { .nested($0, entry) } ?? .unresolved
        case .stringField(let name):
            return try stringField(name, of: entry, in: run)
        case .urlPart(let part):
            let url = try field(.url, of: entry, in: run) ?? ""
            return .value(part.value(in: try expand(url, for: entry, depth: depth - 1, in: &run)))
        case .uuid:
            return .value(entry.id.kdbxHexString.lowercased())
        case .verificationCode:
            guard let config = entry.totpConfig else { return .value("") }
            guard let sessionKey,
                  let parameters = TOTPGenerator.parameters(for: config, sessionKey: sessionKey)
            else { return .unresolved }
            return .value(TOTPGenerator.code(for: parameters, at: run.date))
        case .databaseDirectory:
            return databaseDirectory().map(Lookup.value) ?? .unresolved
        case .date(let components, let isUTC):
            return .value(Self.format(components, of: run.date, isUTC: isUTC))
        case .reference(let specification):
            return try reference(specification, for: entry, depth: depth, in: &run)
        case .conversion(let arguments):
            return try conversion(arguments, for: entry, depth: depth, in: &run)
        case .replacement(let arguments):
            return try replacement(arguments, for: entry, depth: depth, in: &run)
        }
    }

    /// Nil when the password does not decrypt.
    private func field(_ code: FieldCode, of entry: KPEntry, in run: Run) throws(ProtectedValueNeeded) -> String? {
        if isProtected(code, in: entry), run.isCleared == false { throw ProtectedValueNeeded() }
        return value(of: code, in: entry)
    }

    /// A field the entry lacks is empty, as in KeePassXC. A passkey's private key is never handed out.
    private func stringField(_ name: String, of entry: KPEntry, in run: Run) throws(ProtectedValueNeeded) -> Lookup {
        let standard: [String: FieldCode] = [
            "Title": .title, "UserName": .username, "Password": .password, "URL": .url, "Notes": .notes,
        ]
        if let code = standard[name] {
            return try field(code, of: entry, in: run).map { .nested($0, entry) } ?? .unresolved
        }
        if let value = entry.customFields[name] {
            if entry.protectedStringKeys.contains(name), run.isCleared == false { throw ProtectedValueNeeded() }
            return .nested(value, entry)
        }
        if name == PasskeyCredential.privateKeyPEMKey, entry.passkeyPrivateKey != nil { return .unresolved }
        let storedCode = entry.storedOTPFields[name]
        guard storedCode != nil || (name == "otp" && entry.otpURL != nil) else { return .value("") }
        guard run.isCleared else { throw ProtectedValueNeeded() }
        guard let storedCode else { return entry.otpURL.map(Lookup.value) ?? .unresolved }
        guard let sessionKey, let value = try? storedCode.decrypt(using: sessionKey) else { return .unresolved }
        return .value(value)
    }

    // MARK: - Conversions

    /// `/text/type/`: the first character separates. Anything malformed is empty, as in KeePassXC.
    private func conversion(
        _ arguments: String, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> Lookup {
        let parts = Self.split(arguments)
        guard parts.count >= 4 else { return .value("") }
        let text = try expand(parts[1], for: entry, depth: depth - 1, in: &run)
        let converted: String
        switch parts[2].lowercased() {
        case "base64": converted = Data(text.utf8).base64EncodedString()
        case "hex": converted = text.utf8.map { String(format: "%02x", $0) }.joined()
        case "uri": converted = text.addingPercentEncoding(withAllowedCharacters: Self.unreservedCharacters) ?? ""
        case "uri-dec": converted = URLText.decoded(text)
        case let type where type.hasPrefix("u"): converted = text.uppercased()
        case let type where type.hasPrefix("l"): converted = text.lowercased()
        default: return .value("")
        }
        return .nested(converted, entry)
    }

    /// `/text/search/replace/`: every match of the regular expression `search`, with `$1` or `\1` for its
    /// groups. An invalid expression is empty, as in KeePassXC; one that is too long or too slow stays literal.
    private func replacement(
        _ arguments: String, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> Lookup {
        let parts = Self.split(arguments)
        guard parts.count >= 5 else { return .value("") }
        let text = try expand(parts[1], for: entry, depth: depth - 1, in: &run)
        let search = try expand(parts[2], for: entry, depth: depth - 1, in: &run)
        let template = try expand(parts[3], for: entry, depth: depth - 1, in: &run)
        guard text.utf16.count <= 10_000, search.utf16.count <= 1_000, template.utf16.count <= 1_000 else {
            return .unresolved
        }
        guard let expression = try? NSRegularExpression(pattern: Self.escapingLiteralBraces(in: search)) else { return .value("") }

        let deadline = run.regexDeadline
        let source = text as NSString
        var output = ""
        var cursor = 0
        var isTooSlow = false
        // Progress reports also come from inside one long match, so a runaway expression stops too.
        expression.enumerateMatches(
            in: text, options: .reportProgress, range: NSRange(location: 0, length: source.length)
        ) { match, _, stop in
            if ContinuousClock.now > deadline {
                isTooSlow = true
                stop.pointee = true
                return
            }
            guard let match else { return }
            output += source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            output += Self.fill(template, with: match, in: source)
            cursor = NSMaxRange(match.range)
        }
        guard isTooSlow == false else { return .unresolved }
        return .nested(output + source.substring(from: cursor), entry)
    }

    /// Takes a second digit only while such a group exists, as Qt does; group 0 is not supported there.
    private static func fill(_ template: String, with match: NSTextCheckingResult, in source: NSString) -> String {
        let groupCount = match.numberOfRanges - 1
        let characters = Array(template)
        func digit(at index: Int) -> Int? {
            characters.indices.contains(index) && characters[index].isASCII ? characters[index].wholeNumberValue : nil
        }
        var output = ""
        var index = 0
        while index < characters.count {
            guard characters[index] == "$" || characters[index] == "\\", let first = digit(at: index + 1) else {
                output.append(characters[index])
                index += 1
                continue
            }
            guard first > 0, first <= groupCount else {
                // KeePassXC turns `$` into `\` before it looks for the group.
                output.append("\\")
                index += 1
                continue
            }
            var group = first
            index += 2
            if let second = digit(at: index), first * 10 + second <= groupCount {
                group = first * 10 + second
                index += 1
            }
            let range = match.range(at: group)
            if range.location != NSNotFound { output += source.substring(with: range) }
        }
        return output
    }

    /// PCRE, which KeePassXC uses, reads a brace that starts no quantifier as itself; ICU refuses it.
    private static func escapingLiteralBraces(in pattern: String) -> String {
        guard pattern.contains(where: { $0 == "{" || $0 == "}" }) else { return pattern }
        var output = ""
        var rest = pattern[...]
        while let character = rest.first {
            // An escape keeps its argument, as in `\p{L}`; so does a quantifier.
            if let range = rest.range(of: #"^(\\[pPxNkg]\{[^}]*\}|\\.|\{\d+(,\d*)?\})"#, options: .regularExpression) {
                output += rest[range]
                rest = rest[range.upperBound...]
            } else {
                if character == "{" || character == "}" { output += "\\" }
                output.append(character)
                rest = rest.dropFirst()
            }
        }
        return output
    }

    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// Splits before nested placeholders resolve, so a separator inside a value does no harm.
    private static func split(_ arguments: String) -> [String] {
        guard let separator = arguments.first else { return [] }
        // The closing brace stands for the part after the last separator.
        return (arguments + "}").split(separator: separator, omittingEmptySubsequences: false).map(String.init)
    }

    private static func format(_ components: [Calendar.Component], of date: Date, isUTC: Bool) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = isUTC ? .gmt : .current
        return components.map {
            String(format: $0 == .year ? "%04d" : "%02d", calendar.component($0, from: date))
        }.joined()
    }

    // MARK: - Parsing

    /// `\{…\}` around the whole text.
    private static func isEscaped(_ text: String) -> Bool {
        text.hasPrefix("\\{") && text.hasSuffix("\\}") && text.count >= 4
    }

    /// The balanced, non-empty brace groups that lie in no other one, braces included.
    private static func outermostGroups(in text: String) -> [Range<String.Index>] {
        var openings: [(index: String.Index, isValid: Bool)] = []
        var groups: [Range<String.Index>] = []
        var previous: Character?
        for index in text.indices {
            let character = text[index]
            defer { previous = character }
            if character == "{" {
                openings.append((index, true))
            } else if character == "}", let opening = openings.popLast() {
                guard opening.isValid, previous != "{" else {
                    // `{}` is no group, and neither is one around it.
                    if openings.isEmpty == false { openings[openings.count - 1].isValid = false }
                    continue
                }
                while let last = groups.last, last.lowerBound > opening.index { groups.removeLast() }
                groups.append(opening.index..<text.index(after: index))
            }
        }
        return groups
    }

    private static let longestName = Placeholder.names.keys.map(\.count).max() ?? 0

    private enum Placeholder {
        case field(FieldCode)
        case stringField(String)
        case urlPart(URLPart)
        case uuid
        case verificationCode
        case databaseDirectory
        case date([Calendar.Component], isUTC: Bool)
        case reference(String)
        case conversion(String)
        case replacement(String)

        static let names: [String: Placeholder] = {
            var names: [String: Placeholder] = [
                "TITLE": .field(.title), "USERNAME": .field(.username), "PASSWORD": .field(.password),
                "URL": .field(.url), "NOTES": .field(.notes), "UUID": .uuid,
                "TOTP": .verificationCode, "TIMEOTP": .verificationCode, "DB_DIR": .databaseDirectory,
                "URL:RMVSCM": .urlPart(.withoutScheme), "URL:WITHOUTSCHEME": .urlPart(.withoutScheme),
                "URL:SCM": .urlPart(.scheme), "URL:SCHEME": .urlPart(.scheme), "URL:HOST": .urlPart(.host),
                "URL:PORT": .urlPart(.port), "URL:PATH": .urlPart(.path), "URL:QUERY": .urlPart(.query),
                "URL:FRAGMENT": .urlPart(.fragment), "URL:USERINFO": .urlPart(.userInfo),
                "URL:USERNAME": .urlPart(.userName), "URL:PASSWORD": .urlPart(.password),
            ]
            let dates: [String: [Calendar.Component]] = [
                "SIMPLE": [.year, .month, .day, .hour, .minute, .second], "YEAR": [.year], "MONTH": [.month],
                "DAY": [.day], "HOUR": [.hour], "MINUTE": [.minute], "SECOND": [.second],
            ]
            for (name, components) in dates {
                names["DT_" + name] = .date(components, isUTC: false)
                names["DT_UTC_" + name] = .date(components, isUTC: true)
            }
            return names
        }()

        /// `content` is the text between the braces.
        init?(_ content: Substring) {
            let head = content.prefix(FieldReferenceResolver.longestName + 1).uppercased()
            func arguments(after prefix: String) -> String? {
                head.hasPrefix(prefix) ? String(content.dropFirst(prefix.count)) : nil
            }
            if let name = arguments(after: "S:") {
                self = .stringField(name)
            } else if let specification = arguments(after: "REF:") {
                self = .reference(specification)
            } else if let text = arguments(after: "T-CONV:") {
                self = .conversion(text)
            } else if let text = arguments(after: "T-REPLACE-RX:") {
                self = .replacement(text)
            } else if let named = Self.names[head] {
                self = named
            } else {
                return nil
            }
        }
    }

    // MARK: - References

    /// `specification` is the text between `{REF:` and `}`: `W@S:Text`.
    private func reference(
        _ specification: String, for entry: KPEntry, depth: Int, in run: inout Run
    ) throws(ProtectedValueNeeded) -> Lookup {
        var header = specification.makeIterator()
        guard let wantedCode = header.next(), let wanted = FieldCode(wantedCode), wanted != .customFields,
              header.next() == "@",
              let searchCode = header.next(), let searchIn = FieldCode(searchCode),
              header.next() == ":"
        else { return .unresolved }
        // The text may be a placeholder itself, such as `{UUID}`.
        let text = try expand(String(specification.dropFirst(4)), for: entry, depth: depth - 1, in: &run)
        guard text.isEmpty == false else { return .unresolved }
        // Matching passwords means decrypting them.
        if searchIn == .password, run.isCleared == false { throw ProtectedValueNeeded() }
        guard let (target, matchedProtected) = findEntry(searchIn: searchIn, text: text) else { return .unresolved }
        if matchedProtected, run.isCleared == false { throw ProtectedValueNeeded() }
        return try field(wanted, of: target, in: run).map { .nested($0, target) } ?? .unresolved
    }

    /// The first entry that matches, and whether only protected values matched in it.
    private func findEntry(searchIn: FieldCode, text: String) -> (KPEntry, Bool)? {
        if searchIn == .uuid {
            guard let id = UUID(kdbxHexString: text) else { return nil }
            return entriesByID[id].map { ($0, false) }
        }
        for entry in entries {
            let matches = candidateValues(of: searchIn, in: entry).filter {
                $0.value.range(of: text, options: .caseInsensitive) != nil
            }
            if matches.isEmpty == false {
                return (entry, matches.allSatisfy(\.isProtected))
            }
        }
        return nil
    }

    private func candidateValues(of code: FieldCode, in entry: KPEntry) -> [(value: String, isProtected: Bool)] {
        let protected = isProtected(code, in: entry)
        switch code {
        case .title: return [(entry.title, protected)]
        case .username: return [(entry.username, protected)]
        case .url: return [(entry.url, protected)]
        case .notes: return [(entry.notes, protected)]
        case .customFields:
            return entry.customFields.map { ($0.value, entry.protectedStringKeys.contains($0.key)) }
        case .password: return decryptedPassword(of: entry).map { [($0, true)] } ?? []
        case .uuid: return []
        }
    }

    private func isProtected(_ code: FieldCode, in entry: KPEntry) -> Bool {
        switch code {
        case .password: return entry.hasPassword
        case .username, .url, .notes: return code.protectedField.map(entry.isProtected) ?? false
        case .title, .uuid, .customFields: return false
        }
    }

    private func value(of code: FieldCode, in entry: KPEntry) -> String? {
        switch code {
        case .title: return entry.title
        case .username: return entry.username
        case .url: return entry.url
        case .notes: return entry.notes
        case .uuid: return entry.id.kdbxHexString
        case .password: return decryptedPassword(of: entry)
        case .customFields: return nil
        }
    }

    private func decryptedPassword(of entry: KPEntry) -> String? {
        guard entry.hasPassword else { return "" }
        guard let sessionKey else { return nil }
        return try? entry.password.decrypt(using: sessionKey)
    }

    private enum FieldCode {
        case title, username, password, url, notes, uuid, customFields

        init?(_ character: Character) {
            switch character.uppercased() {
            case "T": self = .title
            case "U": self = .username
            case "P": self = .password
            case "A": self = .url
            case "N": self = .notes
            case "I": self = .uuid
            case "O": self = .customFields
            default: return nil
            }
        }

        var protectedField: ProtectedStandardField? {
            switch self {
            case .username: .username
            case .url: .url
            case .notes: .notes
            case .title, .password, .uuid, .customFields: nil
            }
        }
    }
}

// MARK: - URL parts

/// The parts of a URL as KeePassXC's `QUrl` reads them.
private enum URLPart {
    case withoutScheme, scheme, host, port, path, query, fragment, userInfo, userName, password

    func value(in url: String) -> String {
        guard url.isEmpty == false else { return "" }
        let parts = URLText(url)
        return switch self {
        case .withoutScheme: parts.withoutScheme
        case .scheme: parts.scheme
        case .host: parts.host
        case .port: String(parts.port ?? -1)
        case .path: URLText.decoded(parts.path)
        case .query: URLText.decoded(parts.query ?? "", keeping: "%:/?[]@!$&'()*+,;=")
        case .fragment: URLText.decoded(parts.fragment ?? "", keeping: "%:/?#[]@!$&'()*+,;=")
        case .userInfo: URLText.decoded(parts.userInfo ?? "", keeping: "%:")
        case .userName: URLText.decoded(parts.userName)
        case .password: URLText.decoded(parts.password)
        }
    }
}

/// Takes what users store as a URL, spaces included; `URLComponents` refuses some of it. An
/// international host name stays as written, where Qt turns some into punycode.
private struct URLText {
    var scheme = ""
    var hasAuthority = false
    var userInfo: String?
    var host = ""
    var port: Int?
    var path = ""
    var query: String?
    var fragment: String?
    /// With a host or port that is none, the other parts still read but the whole does not.
    var isValid = true

    init(_ url: String) {
        var rest = url[...]
        if let colon = rest.firstIndex(where: { ":/?#".contains($0) }), rest[colon] == ":" {
            let name = rest[..<colon]
            if let first = name.first, first.isASCII, first.isLetter,
               name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) }) {
                scheme = name.lowercased()
                rest = rest[rest.index(after: colon)...]
            } else {
                isValid = false
            }
        }
        if let hash = rest.firstIndex(of: "#") {
            fragment = String(rest[rest.index(after: hash)...])
            rest = rest[..<hash]
        }
        if let mark = rest.firstIndex(of: "?") {
            query = String(rest[rest.index(after: mark)...])
            rest = rest[..<mark]
        }
        if rest.hasPrefix("//") {
            rest = rest.dropFirst(2)
            readAuthority(rest.prefix { $0 != "/" })
            rest = rest.drop { $0 != "/" }
        }
        path = String(rest)
    }

    private mutating func readAuthority(_ text: Substring) {
        hasAuthority = true
        var authority = text
        if let at = authority.firstIndex(of: "@") {
            userInfo = String(authority[..<at])
            authority = authority[authority.index(after: at)...]
        }
        if let colon = authority.lastIndex(of: ":"), authority[colon...].contains("]") == false {
            let digits = authority[authority.index(after: colon)...]
            port = UInt16(digits).map(Int.init)
            if port == nil, digits.isEmpty == false { isValid = false }
            authority = authority[..<colon]
        }
        var name = Self.decoded(String(authority)).lowercased()
        if name.hasPrefix("["), name.hasSuffix("]") { name = String(name.dropFirst().dropLast()) }
        if name.contains(where: { $0.isWhitespace || "@<>\"{}|\\^%/?#".contains($0) }) {
            isValid = false
        } else {
            host = name
        }
    }

    var userName: String { String((userInfo ?? "").prefix { $0 != ":" }) }
    var password: String { String((userInfo ?? "").drop { $0 != ":" }.dropFirst()) }

    var withoutScheme: String {
        guard isValid else { return "" }
        func readable(_ text: String) -> String { Self.decoded(text, keeping: "%:/?#[]@!$&'()*+,;=\"<>\\^`{|}") }
        var text = ""
        if hasAuthority {
            text += "//"
            if let userInfo { text += readable(userInfo) + "@" }
            text += host.contains(":") ? "[\(host)]" : host
            if let port { text += ":\(port)" }
        }
        text += readable(path)
        if let query { text += "?" + readable(query) }
        if let fragment { text += "#" + readable(fragment) }
        return text
    }

    /// Percent-decoded, all of it or, with `kept`, all but control characters, broken UTF-8 and the
    /// characters in it, which would then read as something else.
    static func decoded(_ text: String, keeping kept: String? = nil) -> String {
        guard text.contains("%") else { return text }
        var bytes = Array(text.utf8)
        // One broken escape makes every percent sign in the part an ordinary character.
        if text.range(of: "%(?![0-9A-Fa-f]{2})", options: .regularExpression) != nil {
            bytes = Array(text.replacingOccurrences(of: "%", with: "%25").utf8)
        }
        func decode(keeps: (UInt8) -> Bool) -> [UInt8] {
            var output: [UInt8] = []
            var index = 0
            while index < bytes.count {
                guard bytes[index] == UInt8(ascii: "%"), index + 2 < bytes.count,
                      let high = Character(UnicodeScalar(bytes[index + 1])).hexDigitValue,
                      let low = Character(UnicodeScalar(bytes[index + 2])).hexDigitValue
                else {
                    output.append(bytes[index])
                    index += 1
                    continue
                }
                let byte = UInt8(high << 4 | low)
                output.append(contentsOf: keeps(byte) ? Array(bytes[index...index + 2]) : [byte])
                index += 3
            }
            return output
        }
        guard let kept else { return String(decoding: decode { _ in false }, as: UTF8.self) }
        func isKept(_ byte: UInt8) -> Bool { byte < 0x20 || byte == 0x7F || kept.utf8.contains(byte) }
        return String(bytes: decode(keeps: isKept), encoding: .utf8)
            ?? String(decoding: decode { $0 >= 0x80 || isKept($0) }, as: UTF8.self)
    }
}
