import Foundation

/// Reads 1Password's `.1pux` export: a ZIP with `export.data` (JSON) and the
/// attached files as `files/<document ID>__<name>`.
enum OnePasswordImporter {
    static let dataFileName = "export.data"
    private static let attributesFileName = "export.attributes"

    static func preview(archive: ZipArchiveReader) throws -> PasswordImportPreview {
        guard let dataFile = archive.entry(named: dataFileName) else { throw PasswordImportError.unknownFile }
        var root = try ImportJSON(data: archive.contents(of: dataFile))
        var context = Context(archive: archive)
        var collector = ImportCollector()

        let accounts = root.objects("accounts")
        for var account in accounts {
            var attributes = account.object("attrs")
            let accountName = attributes.string("accountName")
            for var vault in account.objects("vaults") {
                var attributes = vault.object("attrs")
                let name = attributes.string("name")
                // Several accounts can each have a vault of the same name.
                let path = (accounts.count > 1 ? [accountName] : []) + [name.isEmpty ? "1Password" : name]
                collector.addGroup(path, notes: attributes.string("desc"))
                let avatar = attributes.string("avatar")
                if avatar.isEmpty == false { context.usedFiles.insert("files/" + avatar) }
                let items = vault.objects("items")
                for item in items {
                    var item = item
                    var overview = item.object("overview")
                    context.titles[item.string("uuid")] = overview.string("title")
                }
                for item in items {
                    // Older exports wrap each item once more.
                    var wrapper = item
                    let inner = wrapper.object("item")
                    collector.add(read(inner.values.isEmpty ? item : inner, path: path, context: &context, collector: &collector))
                }
            }
        }
        for file in archive.entries
        where [dataFileName, attributesFileName].contains(file.name) == false && context.usedFiles.contains(file.name) == false {
            collector.note(.filesUnused, file.name)
        }
        return try collector.preview(source: .onePassword)
    }

    private struct Context {
        let archive: ZipArchiveReader
        let filesByDocument: [String: ZipArchiveReader.Entry]
        var usedFiles: Set<String> = []
        /// Item titles by ID, for fields that refer to another item.
        var titles: [String: String] = [:]

        init(archive: ZipArchiveReader) {
            self.archive = archive
            var files: [String: ZipArchiveReader.Entry] = [:]
            for file in archive.entries where file.name.hasPrefix("files/") {
                if let separator = file.name.range(of: "__") {
                    files[String(file.name[..<separator.lowerBound].dropFirst("files/".count))] = file
                }
            }
            filesByDocument = files
        }
    }

    private static func read(
        _ source: ImportJSON,
        path: [String],
        context: inout Context,
        collector: inout ImportCollector
    ) -> ImportedEntry {
        var item = source
        var overview = item.object("overview")
        var details = item.object("details")
        var entry = ImportedEntry()
        entry.title = overview.string("title")
        entry.groupPath = path
        entry.notes = details.string("notesPlain")
        entry.isFavorite = (item.integer("favIndex") ?? 0) != 0
        entry.creationTime = item.date("createdAt")
        entry.modificationTime = item.date("updatedAt")
        entry.tags = overview.strings("tags")
        let state = item.string("state")
        entry.isTrashed = state == "trashed"
        if state == "archived" { entry.tags.append("Archived") }

        for var field in details.objects("loginFields") {
            let value = field.string("value")
            let name = field.string("name")
            switch field.string("designation") {
            case "username" where entry.username.isEmpty: entry.username = value
            case "password" where entry.password.isEmpty: entry.password = value
            default:
                // What the browser extension saw in the page's other inputs.
                let isSecret = field.string("fieldType") == "P" || ImportFieldName.suggestsSecret(name)
                entry.add(name, value, protected: isSecret)
            }
        }
        let password = details.string("password")
        if entry.password.isEmpty { entry.password = password } else if password != entry.password {
            entry.add("Password", password, protected: true)
        }

        entry.addWebsite(overview.string("url"))
        for var address in overview.objects("urls") {
            let url = address.string("url")
            switch address.string("mode") {
            case "never":
                entry.add("Never Fill On", url)
                collector.note(.websiteRules, entry.title)
            default:
                entry.addWebsite(url)
            }
        }

        let category = item.string("categoryUuid")
        entry.builtInTypeID = builtInTypes[category]
        for var section in details.objects("sections") {
            let title = section.string("title")
            for field in section.objects("fields") {
                read(field, section: title, category: category, into: &entry, context: &context, collector: &collector)
            }
            section.discard("name", "hideAddAnotherField")
            entry.addRemaining(section)
        }
        for passkey in details.objects("passkeys") + [details.object("passkey")] where passkey.values.isEmpty == false {
            // The format does not document passkeys, and exports leave them out so far.
            collector.note(.passkeysUnusable, entry.title)
            entry.addRemaining(ImportJSON(["Passkey Data": passkey.values]))
        }
        if details.values["documentAttributes"] != nil {
            addFile(details.object("documentAttributes"), to: &entry, context: &context, collector: &collector)
        }
        let history = details.objects("passwordHistory").map { version in
            var version = version
            let time = version.string("time")
            return [Double(time).map(ImportDate.day) ?? time, version.string("value")].joined(separator: "  ")
        }
        entry.add("Previous Passwords", history.joined(separator: "\n"), protected: true)

        item.discard("uuid")
        overview.discard("subtitle", "icons", "ps", "pbe", "pgrng", "watchtowerExclusions", "ainfo", "b5UserUUID")
        details.discard("htmlForm", "htmlMethod", "htmlAction", "htmlID", "htmlName")
        entry.addRemaining(details)
        entry.addRemaining(overview)
        entry.addRemaining(item)
        return entry
    }

    /// By 1Password's category numbers.
    private static let builtInTypes = [
        "002": "builtin:credit-card", "003": "builtin:secure-note", "004": "builtin:identity",
        "101": "builtin:bank-account", "109": "builtin:wifi", "114": "builtin:ssh-key",
    ]

    private static let cardFields = [
        "ccnum": "Card Number", "cardholder": "Cardholder", "expiry": "Expiration Date", "cvv": "CVV", "pin": "PIN", "type": "Card Type",
    ]
    private static let bankFields = [
        "owner": "Account Holder", "bankName": "Bank Name", "accountNo": "Account Number", "iban": "IBAN", "swift": "SWIFT / BIC",
        "telephonePin": "PIN",
    ]
    /// Numbers 1Password keeps as plain text.
    private static let secretFieldIDs: Set<String> = ["accountNo", "iban", "number", "reg_code"]

    private static func read(
        _ source: ImportJSON,
        section: String,
        category: String,
        into entry: inout ImportedEntry,
        context: inout Context,
        collector: inout ImportCollector
    ) {
        var field = source
        let id = field.string("id")
        let title = field.string("title")
        var value = field.object("value")

        let name: String
        switch category {
        case "002" where cardFields[id] != nil: name = cardFields[id] ?? title
        case "101" where bankFields[id] != nil: name = bankFields[id] ?? title
        default: name = [section, title].filter { !$0.isEmpty }.joined(separator: ": ")
        }

        for kind in value.values.keys.sorted() {
            switch kind {
            case "totp":
                // 1Password's own label says nothing.
                entry.addVerificationCode(value.string(kind), name: title == "one-time password" ? nil : name)
            case "concealed":
                let secret = value.string(kind)
                if entry.password.isEmpty, (category == "109" ? ["wireless_password"] : ["password", "credential"]).contains(id) {
                    entry.password = secret
                } else {
                    entry.add(name, secret, protected: true)
                }
            case "creditCardNumber":
                entry.add(name, value.string(kind), protected: true)
            case "email":
                var address = value.object(kind)
                entry.add(name, address.string("email_address"))
                address.discard("provider")
                entry.addRemaining(address)
                entry.add(name, value.string(kind))
            case "address":
                var address = value.object(kind)
                let lines = ["street", "zip", "city", "state", "country"].map { address.string($0) }
                entry.add(name, lines.filter { !$0.isEmpty }.joined(separator: "\n"))
                entry.addRemaining(address)
            case "date":
                let seconds = value.string(kind)
                entry.add(name, Double(seconds).map(ImportDate.day) ?? seconds)
            case "monthYear":
                let digits = value.string(kind)
                entry.add(name, digits.count == 6 ? "\(digits.suffix(2))/\(digits.prefix(4))" : digits)
            case "url":
                let address = value.string(kind)
                if entry.url.isEmpty { entry.addWebsite(address) } else { entry.add(name, address) }
            case "file":
                addFile(value.object(kind), to: &entry, context: &context, collector: &collector)
            case "sshKey":
                var key = value.object(kind)
                var metadata = key.object("metadata")
                entry.addSSHKey(privateKey: key.string("privateKey"), publicKey: metadata.string("publicKey"))
                entry.add("Fingerprint", metadata.string("fingerprint"))
                metadata.discard("privateKey", "keyType")
                entry.addRemaining(metadata)
                entry.addRemaining(key)
            case "reference":
                let id = value.string(kind)
                entry.add(name, context.titles[id] ?? id)
            case "string" where entry.username.isEmpty && ["username", "network_name"].contains(id):
                entry.username = value.string(kind)
            case "string", "phone", "menu", "gender", "creditCardType":
                entry.add(name, value.string(kind), protected: secretFieldIDs.contains(id))
            default:
                break
            }
        }
        for (_, text) in value.remaining {
            entry.add(name, text, protected: true)
        }
        field.discard("indexAtSource", "guarded", "multiline", "dontGenerate", "inputTraits", "clipboardFilter", "placeholder")
        entry.addRemaining(field)
    }

    private static func addFile(
        _ source: ImportJSON,
        to entry: inout ImportedEntry,
        context: inout Context,
        collector: inout ImportCollector
    ) {
        var attributes = source
        let name = attributes.string("fileName")
        let document = attributes.string("documentId")
        guard let file = context.filesByDocument[document], let contents = try? context.archive.contents(of: file) else {
            collector.note(.filesMissing, "\(entry.title): \(name)")
            return
        }
        context.usedFiles.insert(file.name)
        entry.addAttachment(name: name, data: contents)
    }
}
