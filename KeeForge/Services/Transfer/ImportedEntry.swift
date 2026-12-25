import Foundation
import KDBXKit
import KDBXXML
import OneTimeCodes

/// One item of another app's export on its way to an `EntryDraftPayload`.
/// Every value gets a place: what no entry field takes becomes a custom field
/// under a name of its own.
struct ImportedEntry {
    var title = ""
    var username = ""
    var password = ""
    var notes = ""
    var groupPath: [String] = []
    var tags: [String] = []
    var isFavorite = false
    var isTrashed = false
    var creationTime: Date?
    var modificationTime: Date?
    /// The built-in `EntryType` the item is one of, if any.
    var builtInTypeID: String?

    private(set) var url = ""
    private(set) var hasVerificationCode = false
    private(set) var keepsUnsupportedVerificationCode = false
    /// A field, title or name lost characters no KeePass file can hold.
    private(set) var removedCharacters = false
    private var code: EntryDraftPayload.TOTPConfiguration?
    private var fields: [String: String] = [:]
    private var fieldOrder: [String] = []
    private var protectedFields: Set<String> = []
    private var usedNames: Set<String> = ["title", "username", "password", "url", "notes", "otp"]
    private var websiteCount = 0
    private var appCount = 0
    private var attachments: [(name: String, data: Data)] = []

    /// Adds a custom field unless `value` is blank. Names KeePass apps give a
    /// meaning of their own, and names already taken, get a different one.
    mutating func add(_ name: String, _ value: String, protected: Bool = false) {
        guard value.contains(where: { $0.isWhitespace == false }) else { return }
        var name = clean(name).split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        if name.isEmpty { name = "Field" }
        if Self.isReserved(name) { name = "Imported \(name)" }
        store(unique(name), value, protected: protected)
    }

    private static func isReserved(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["title", "username", "password", "url", "notes", "otp", "totp seed", "totp settings"].contains(name)
            || ["kpex_", "kp2a_", "timeotp-", "hmacotp-", "androidapp"].contains(where: name.hasPrefix)
    }

    private mutating func unique(_ name: String) -> String {
        var candidate = name
        var number = 1
        while usedNames.insert(candidate.lowercased()).inserted == false {
            number += 1
            candidate = "\(name) \(number)"
        }
        return candidate
    }

    private mutating func store(_ key: String, _ value: String, protected: Bool) {
        fields[key] = protected ? value : clean(value)
        fieldOrder.append(key)
        if protected { protectedFields.insert(key) }
    }

    /// What is left of a source object: kept, and hidden because nothing says it may show.
    mutating func addRemaining(_ object: ImportJSON) {
        for (key, value) in object.remaining {
            add(ImportFieldName.readable(key), value, protected: true)
        }
    }

    mutating func addWebsite(_ address: String) {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard address.isEmpty == false else { return }
        if url.isEmpty {
            url = clean(address)
        } else if address != url, fields.values.contains(address) == false {
            websiteCount += 1
            store("KP2A_URL_\(websiteCount)", address, protected: false)
        }
    }

    mutating func addAndroidApp(_ package: String) {
        guard package.isEmpty == false else { return }
        store(appCount == 0 ? "AndroidApp" : "AndroidApp_\(appCount)", package, protected: false)
        appCount += 1
    }

    /// The first usable code becomes the entry's own. Further ones, and codes
    /// KeeForge cannot generate, are kept as protected fields. `name` is what
    /// the source called it.
    mutating func addVerificationCode(_ value: String, name: String? = nil) {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty == false else { return }
        guard let configuration = Self.configuration(for: value, issuer: title, account: username) else {
            keepsUnsupportedVerificationCode = true
            add(name ?? PasswordImport.unsupportedOTPFieldName, value, protected: true)
            return
        }
        guard hasVerificationCode == false else {
            add(name ?? "One-Time Code", value, protected: true)
            return
        }
        code = configuration
        hasVerificationCode = true
        if let name, name.isEmpty == false {
            add("One-Time Code Name", name)
        }
    }

    /// An `otpauth://` link, a `steam://` one, or a bare Base32 secret.
    static func configuration(for value: String, issuer: String, account: String) -> EntryDraftPayload.TOTPConfiguration? {
        var link = value
        if value.lowercased().hasPrefix("otpauth://") == false {
            let isSteam = value.lowercased().hasPrefix("steam://")
            let secret = (isSteam ? String(value.dropFirst(8)) : value).replacingOccurrences(of: "-", with: "")
            guard let bytes = Base32.decode(secret), bytes.isEmpty == false else { return nil }
            link = OTPAuthURI.string(secret: Base32.encode(bytes), issuer: issuer, accountName: account,
                                     encoder: isSteam ? .steam : .decimal)
        }
        guard KDBXText.isStorable(link), let uri = try? OTPAuthURI(string: link) else { return nil }
        return EntryDraftPayload.TOTPConfiguration(
            secret: uri.secret, period: uri.period, digits: uri.digits,
            algorithm: uri.algorithm, encoder: uri.encoder, otpauthURI: uri.rawURI
        )
    }

    mutating func addAttachment(name: String, data: Data) {
        let last = clean(name).split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let name = last.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = name.isEmpty ? "file" : name
        let parts = base.lastIndex(of: ".").map { (base[..<$0], base[$0...]) } ?? (base[...], "")
        var candidate = base
        var number = 1
        while attachments.contains(where: { $0.name == candidate }) {
            number += 1
            candidate = "\(parts.0) \(number)\(parts.1)"
        }
        attachments.append((candidate, data))
    }

    /// A private key goes in as a file, where the SSH agent of KeeForge and
    /// KeePassXC look for one; anything else stays a protected field.
    mutating func addSSHKey(privateKey: String, publicKey: String) {
        if privateKey.contains("PRIVATE KEY-----") {
            let names = ["ssh-ed25519": "id_ed25519", "ssh-rsa": "id_rsa", "ecdsa-sha2": "id_ecdsa"]
            let name = names.first { publicKey.hasPrefix($0.key) }?.value ?? "private_key"
            addAttachment(name: name, data: Data((privateKey.hasSuffix("\n") ? privateKey : privateKey + "\n").utf8))
        } else {
            add("Private Key", privateKey, protected: true)
        }
        add("Public Key", publicKey)
    }

    /// The fields and protection AutoFill registration writes. False when the
    /// entry has a passkey already; an entry holds one.
    mutating func addPasskey(_ draft: EntryDraftPayload) -> Bool {
        guard fields[PasskeyCredential.credentialIDKey] == nil else { return false }
        for (key, value) in draft.customFields.sorted(by: { $0.key < $1.key }) {
            store(key, value, protected: draft.protectedCustomFieldKeys?.contains(key) == true)
        }
        if username.isEmpty { username = draft.username }
        if url.isEmpty { url = draft.url }
        return true
    }

    private mutating func clean(_ text: String) -> String {
        guard KDBXText.isStorable(text) == false else { return text }
        removedCharacters = true
        return KDBXText.storable(text)
    }

    /// nil when a value holds a placeholder a fill would resolve.
    mutating func makeItem(row: Int) -> Result<PasswordImportPreview.Item, PasswordImportPreview.SkipReason> {
        title = clean(title)
        username = clean(username)
        notes = clean(notes)
        let path = groupPath.map { clean($0) }.filter { $0.isEmpty == false }
        let tags = TagNormalizer.tags(from: tags.map { clean($0) })
        let draft = EntryDraftPayload(
            title: title,
            username: username,
            password: password,
            url: url,
            notes: notes,
            customFields: fields,
            customFieldOrder: fieldOrder,
            protectedCustomFieldKeys: protectedFields,
            tags: isFavorite ? FavoriteTag.tags(tags, favorite: true) : tags,
            totpConfig: code,
            attachments: attachments.isEmpty ? nil : attachments.map { .new(name: $0.name, data: $0.data) },
            entryType: builtInTypeID.map { EntryTypeSelection(.builtIn(id: $0)) }
        )
        let texts = [title, username, password, url, notes, code?.otpauthURI ?? ""] + fields.values
        guard texts.contains(where: { $0.contains { !$0.isWhitespace } }) || attachments.isEmpty == false else {
            return .failure(.noLoginData)
        }
        guard texts.contains(where: FieldReferenceResolver.containsPlaceholder) == false else {
            return .failure(.fieldReference)
        }
        return .success(PasswordImportPreview.Item(
            row: row,
            draft: draft,
            keepsUnsupportedVerificationCode: keepsUnsupportedVerificationCode,
            groupPath: ImportCollector.bounded(path),
            creationTime: creationTime,
            modificationTime: modificationTime,
            isTrashed: isTrashed
        ))
    }
}

extension PasswordImportPreview.SkipReason: Error {}

enum KDBXText {
    static func isStorable(_ text: String) -> Bool {
        (try? KDBXDocument.validate(text: text)) != nil
    }

    /// `text` without the control characters XML cannot carry.
    static func storable(_ text: String, replacement: String = "") -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if isStorable(String(scalar)) { result.unicodeScalars.append(scalar) } else { result += replacement }
        }
        return result
    }
}

enum ImportFieldName {
    /// `stateOrProvince` as "State Or Province".
    static func readable(_ key: String) -> String {
        var words = ""
        var previousWasLower = false
        for character in key {
            if character == "_" || character == "-" {
                words.append(" ")
                previousWasLower = false
                continue
            }
            if character.isUppercase, previousWasLower { words.append(" ") }
            words += words.isEmpty || words.last == " " ? character.uppercased() : String(character)
            previousWasLower = character.isLowercase || character.isNumber
        }
        return words
    }

    static let secretWords = [
        "password", "passwort", "passphrase", "secret", "pin", "cvv", "cvc", "key", "token", "seed", "recovery",
        "backup", "ssn", "socialsecurity", "cardnumber", "ccnumber", "accountnumber", "iban", "passport", "license", "licence",
    ]

    /// Whether a column or field name suggests its value should be hidden.
    static func suggestsSecret(_ name: String) -> Bool {
        let plain = name.lowercased().filter { $0.isLetter || $0.isNumber }
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return secretWords.contains { word in
            word.count > 3 ? plain.contains(word) : words.contains(word) || plain == word
        }
    }
}

/// Gathers the items of one export and what the user should be told about them.
struct ImportCollector {
    private(set) var items: [PasswordImportPreview.Item] = []
    private(set) var skipped: [PasswordImportPreview.SkippedRow] = []
    private var notices: [PasswordImportNotice.Kind: [String]] = [:]
    var groups: [EntryImportBatch.Group] = []
    private var row = 0

    /// Element nesting in a KeePass file is limited, so what lies deeper joins the last group's name.
    static let maximumGroupDepth = 40

    static func bounded(_ path: [String]) -> [String] {
        guard path.count > maximumGroupDepth else { return path }
        return path.prefix(maximumGroupDepth - 1) + [path.dropFirst(maximumGroupDepth - 1).joined(separator: " / ")]
    }

    mutating func note(_ kind: PasswordImportNotice.Kind, _ name: String? = nil) {
        notices[kind, default: []] += [name].compactMap { $0 }
    }

    mutating func addGroup(_ path: [String], notes: String = "") {
        let path = path.map { KDBXText.storable($0) }.filter { $0.isEmpty == false }
        guard path.isEmpty == false else { return }
        groups.append(.init(path: Self.bounded(path), notes: KDBXText.storable(notes)))
    }

    mutating func add(_ entry: ImportedEntry, row explicitRow: Int? = nil) {
        row = explicitRow ?? row + 1
        var entry = entry
        switch entry.makeItem(row: row) {
        case .success(let item): items.append(item)
        case .failure(let reason): skipped.append(.init(row: row, reason: reason, title: entry.title))
        }
        if entry.removedCharacters { note(.charactersRemoved, entry.title) }
    }

    mutating func skip(row: Int, reason: PasswordImportPreview.SkipReason) {
        skipped.append(.init(row: row, reason: reason))
    }

    func preview(source: PasswordImportSource, table: CSVImportTable? = nil) throws -> PasswordImportPreview {
        // A table without entries may only need other columns.
        guard items.isEmpty == false || skipped.isEmpty == false || table != nil else { throw PasswordImportError.noRows }
        return PasswordImportPreview(
            items: items,
            skippedRows: skipped,
            source: source,
            notices: PasswordImportNotice.Kind.allCases.compactMap { kind in
                notices[kind].map { PasswordImportNotice(kind: kind, names: $0) }
            },
            groups: groups,
            table: table
        )
    }
}
