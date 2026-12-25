import Foundation

/// Reads Bitwarden's unencrypted JSON, of a personal or an organization
/// vault, and the ZIP that holds the same JSON with attached files.
enum BitwardenImporter {
    static let dataFileName = "data.json"
    static let attachmentsFolder = "attachments/"

    static func preview(json: Data, archive: ZipArchiveReader? = nil) throws -> PasswordImportPreview {
        var root = try ImportJSON(data: json)
        guard root.flag("encrypted") == false else { throw PasswordImportError.encryptedBitwarden }
        var collector = ImportCollector()

        var groups: [String: [String]] = [:]
        for var group in root.objects("folders") + root.objects("collections") {
            // A slash in the name is how Bitwarden nests folders.
            let path = group.string("name").split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }
            groups[group.string("id")] = path
            collector.addGroup(path)
        }

        var entries: [ImportedEntry] = []
        for item in root.objects("items") {
            entries += read(item, groups: groups, collector: &collector)
        }
        attachFiles(of: archive, to: &entries, collector: &collector)
        entries.forEach { collector.add($0) }
        return try collector.preview(source: .bitwarden)
    }

    /// The item's entry, and one more for each further passkey.
    private static func read(
        _ source: ImportJSON,
        groups: [String: [String]],
        collector: inout ImportCollector
    ) -> [ImportedEntry] {
        var item = source
        var entry = ImportedEntry()
        entry.title = item.string("name")
        entry.notes = item.string("notes")
        entry.isFavorite = item.flag("favorite")
        entry.creationTime = item.date("creationDate")
        entry.modificationTime = item.date("revisionDate")
        entry.isTrashed = item.date("deletedDate") != nil
        if item.date("archivedDate") != nil { entry.tags.append("Archived") }

        let memberships = [groups[item.string("folderId")]].compactMap { $0 } + item.strings("collectionIds").compactMap { groups[$0] }
        entry.groupPath = memberships.first ?? []
        entry.add("Also In", memberships.dropFirst().map { $0.joined(separator: "/") }.joined(separator: "\n"))
        if item.integer("reprompt") == 1 { collector.note(.reprompt, entry.title) }

        var further: [ImportedEntry] = []
        let type = item.integer("type") ?? 0
        entry.builtInTypeID = [2: "builtin:secure-note", 3: "builtin:credit-card", 4: "builtin:identity", 5: "builtin:ssh-key"][type]
        switch type {
        case 1: readLogin(item.object("login"), into: &entry, further: &further, collector: &collector)
        case 2: item.discard("secureNote")
        case 3: readCard(item.object("card"), into: &entry)
        case 4: readFields(of: item.object("identity"), identityFields, into: &entry)
        case 5:
            var key = item.object("sshKey")
            entry.addSSHKey(privateKey: key.string("privateKey"), publicKey: key.string("publicKey"))
            entry.add("Fingerprint", key.string("keyFingerprint"))
            entry.addRemaining(key)
        default:
            // Newer kinds are told apart by the object they carry.
            let known = ["bankAccount": bankFields, "driversLicense": licenseFields, "passport": passportFields]
            guard let kind = known.keys.first(where: { item.values[$0] is [String: Any] }), let fields = known[kind] else {
                collector.note(.unknownItemTypes, entry.title)
                break
            }
            if kind == "bankAccount" { entry.builtInTypeID = "builtin:bank-account" }
            readFields(of: item.object(kind), fields, into: &entry)
        }

        for var field in item.objects("fields") {
            let name = field.string("name")
            let value = field.string("value")
            switch field.integer("type") ?? 0 {
            case 0, 2: entry.add(name, value)
            case 3:
                // The field repeats another value of the item when the browser extension fills.
                entry.add(name, "Linked to \(linkedFields[field.integer("linkedId") ?? 0] ?? "another field")")
            default: entry.add(name, value, protected: true)
            }
        }
        let history = item.objects("passwordHistory").map { version in
            var version = version
            return [version.string("lastUsedDate"), version.string("password")].joined(separator: "  ")
        }
        entry.add("Previous Passwords", history.joined(separator: "\n"), protected: true)
        item.discard("id", "organizationId", "object", "key", "edit", "viewPassword")
        entry.addRemaining(item)

        for index in further.indices {
            further[index].groupPath = entry.groupPath
            further[index].isTrashed = entry.isTrashed
        }
        return [entry] + further
    }

    private static let linkedFields = [100: "the username", 101: "the password"]

    private static func readLogin(
        _ source: ImportJSON,
        into entry: inout ImportedEntry,
        further: inout [ImportedEntry],
        collector: inout ImportCollector
    ) {
        var login = source
        entry.username = login.string("username")
        entry.password = login.string("password")
        for var address in login.objects("uris") {
            let uri = address.string("uri")
            if uri.hasPrefix("androidapp://") {
                entry.addAndroidApp(String(uri.dropFirst("androidapp://".count)))
                continue
            }
            switch address.integer("match") ?? 0 {
            case 0, 1:
                entry.addWebsite(uri)
            case 2, 3:
                // Start of address, exact address: KeeForge matches the site.
                entry.addWebsite(uri)
                collector.note(.websiteRules, entry.title)
            case 5:
                entry.add("Never Fill On", uri)
                collector.note(.websiteRules, entry.title)
            default:
                entry.add("Website Pattern", uri)
                collector.note(.websiteRules, entry.title)
            }
        }
        entry.addVerificationCode(login.string("totp"))
        for passkey in login.objects("fido2Credentials") {
            readPasskey(passkey, into: &entry, further: &further, collector: &collector)
        }
        login.discard("passwordRevisionDate")
        entry.addRemaining(login)
    }

    private static func readPasskey(
        _ source: ImportJSON,
        into entry: inout ImportedEntry,
        further: inout [ImportedEntry],
        collector: inout ImportCollector
    ) {
        var passkey = source
        let exchanged = ExchangedPasskey(
            itemTitle: entry.title,
            relyingPartyID: passkey.string("rpId"),
            userName: passkey.string("userName"),
            userDisplayName: passkey.string("userDisplayName"),
            credentialID: credentialID(passkey.string("credentialId")) ?? Data(),
            userHandle: base64URLDecode(passkey.string("userHandle")) ?? Data(),
            privateKey: base64URLDecode(passkey.string("keyValue")) ?? Data()
        )
        guard let draft = ImportedPasskey.draft(exchanged) else {
            collector.note(.passkeysUnusable, entry.title)
            entry.addRemaining(ImportJSON(["Passkey Data": source.values]))
            return
        }
        let counter = passkey.string("counter")
        func addDetails(to entry: inout ImportedEntry) {
            if exchanged.userDisplayName != exchanged.userName { entry.add("Passkey Display Name", exchanged.userDisplayName) }
            if counter.isEmpty == false, counter != "0" {
                entry.add("Passkey Counter", counter)
                collector.note(.passkeysWithExtraData, entry.title)
            }
        }
        if entry.addPasskey(draft) {
            addDetails(to: &entry)
        } else {
            collector.note(.additionalPasskeys, entry.title)
            var other = ImportedEntry()
            other.title = entry.title
            _ = other.addPasskey(draft)
            addDetails(to: &other)
            further.append(other)
        }
    }

    /// Bitwarden writes its own credential IDs as UUIDs and imported ones as `b64.` and base64url.
    private static func credentialID(_ text: String) -> Data? {
        if let uuid = UUID(uuidString: text) { return withUnsafeBytes(of: uuid.uuid) { Data($0) } }
        return base64URLDecode(text.hasPrefix("b64.") ? String(text.dropFirst(4)) : text)
    }

    private static func readCard(_ source: ImportJSON, into entry: inout ImportedEntry) {
        var card = source
        entry.add("Card Number", card.string("number"), protected: true)
        entry.add("Cardholder", card.string("cardholderName"))
        let month = card.string("expMonth")
        let year = card.string("expYear")
        entry.add("Expiration Date", [month.count == 1 ? "0" + month : month, year].filter { !$0.isEmpty }.joined(separator: "/"))
        entry.add("CVV", card.string("code"), protected: true)
        entry.add("Card Type", card.string("brand"))
        entry.addRemaining(card)
    }

    private struct Field {
        let key: String
        var name: String?
        var isProtected = false
    }

    private static let identityFields = [
        Field(key: "title", name: "Salutation"), Field(key: "firstName"), Field(key: "middleName"), Field(key: "lastName"),
        Field(key: "username", name: "User Name"), Field(key: "company"), Field(key: "email"), Field(key: "phone"),
        Field(key: "address1", name: "Address"), Field(key: "address2", name: "Address 2"), Field(key: "address3", name: "Address 3"),
        Field(key: "postalCode"), Field(key: "city"), Field(key: "state"), Field(key: "country"),
        Field(key: "ssn", name: "Social Security Number", isProtected: true),
        Field(key: "passportNumber", isProtected: true), Field(key: "licenseNumber", isProtected: true),
    ]
    private static let bankFields = [
        Field(key: "nameOnAccount", name: "Account Holder"), Field(key: "bankName", name: "Bank Name"),
        Field(key: "accountNumber", name: "Account Number", isProtected: true), Field(key: "iban", name: "IBAN", isProtected: true),
        Field(key: "swiftCode", name: "SWIFT / BIC"), Field(key: "pin", name: "PIN", isProtected: true), Field(key: "accountType"),
        Field(key: "routingNumber"), Field(key: "branchNumber"), Field(key: "bankContactPhone"),
    ]
    private static let licenseFields = [
        Field(key: "firstName"), Field(key: "middleName"), Field(key: "lastName"), Field(key: "dateOfBirth"),
        Field(key: "licenseNumber", name: "DocumentNumber", isProtected: true), Field(key: "issuingAuthority", name: "IssuingAuthority"),
        Field(key: "issueDate", name: "IssueDate"), Field(key: "expirationDate", name: "Expiration Date"),
        Field(key: "issuingCountry"), Field(key: "issuingState"), Field(key: "licenseClass"),
    ]
    private static let passportFields = [
        Field(key: "surname"), Field(key: "givenName"), Field(key: "dateOfBirth"), Field(key: "sex"), Field(key: "birthPlace"),
        Field(key: "nationality"), Field(key: "passportNumber", name: "DocumentNumber", isProtected: true),
        Field(key: "nationalIdentificationNumber", isProtected: true), Field(key: "issuingAuthority", name: "IssuingAuthority"),
        Field(key: "issueDate", name: "IssueDate"), Field(key: "expirationDate", name: "Expiration Date"),
        Field(key: "issuingCountry"), Field(key: "passportType"),
    ]

    private static func readFields(of source: ImportJSON, _ fields: [Field], into entry: inout ImportedEntry) {
        var object = source
        for field in fields {
            entry.add(field.name ?? ImportFieldName.readable(field.key), object.string(field.key), protected: field.isProtected)
        }
        entry.addRemaining(object)
    }

    // MARK: - Attached files

    /// The JSON names no files. The archive has a folder per item, named after
    /// it with `_1`, `_2`… for later items of the same name that have files.
    private static func attachFiles(
        of archive: ZipArchiveReader?,
        to entries: inout [ImportedEntry],
        collector: inout ImportCollector
    ) {
        guard let archive else { return }
        var indexes: [String: [Int]] = [:]
        for (index, entry) in entries.enumerated() {
            indexes[folderName(for: entry.title), default: []].append(index)
        }
        for file in archive.entries where file.name != dataFileName {
            let parts = file.name.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3, parts[0] + "/" == attachmentsFolder,
                  let contents = try? archive.contents(of: file) else {
                collector.note(.filesUnused, file.name)
                continue
            }
            let folder = parts[1]
            let candidates = indexes[folder] ?? indexes[folder.replacing(/_\d+$/, with: "")] ?? []
            guard let index = candidates.first else {
                collector.note(.filesUnused, file.name)
                continue
            }
            if candidates.count > 1 { collector.note(.filesAssignedByName, "\(entries[index].title): \(parts[2])") }
            entries[index].addAttachment(name: parts[2], data: contents)
        }
    }

    private static func folderName(for title: String) -> String {
        title.replacing(/[\/\\><:"|?*]/, with: "_").replacing(/__+/, with: "_")
    }
}
