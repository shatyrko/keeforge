import Foundation

/// Reads the exports Proton Pass offers without encryption: the ZIP
/// (`Proton Pass/data.json` and attached files), the bare JSON inside it, and
/// the CSV, which leaves out much of an item.
enum ProtonPassImporter {
    static let dataFileName = "data.json"
    static let encryptedDataFileName = "data.pgp"

    // MARK: - JSON

    /// `files` are the archive's attached files by the name an item gives them.
    static func preview(json: Data, archive: ZipArchiveReader? = nil, folder: String = "") throws -> PasswordImportPreview {
        var root = try ImportJSON(data: json)
        guard root.flag("encrypted") == false else { throw PasswordImportError.encryptedProtonPass }
        var collector = ImportCollector()
        collector.note(.sharedVaultsMissing)

        let vaults = root.object("vaults")
        var usedFiles: Set<String> = []
        // JSON objects have no order; names give one the user can follow.
        let ordered = vaults.values.compactMap { id, value in
            (value as? [String: Any]).map { (id: id, vault: ImportJSON($0)) }
        }.map { id, vault in
            var vault = vault
            return (id: id, name: vault.string("name"), vault: vault)
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }

        for (_, name, vault) in ordered {
            var vault = vault
            let vaultPath = [name.isEmpty ? "Proton Pass" : name]
            collector.addGroup(vaultPath, notes: vault.string("description"))
            let folders = folderPaths(vault.objects("folders"), below: vaultPath)
            folders.paths.forEach { collector.addGroup($0) }
            for item in vault.objects("items") {
                add(item, vaultPath: vaultPath, folders: folders.byID, archive: archive, folder: folder,
                    usedFiles: &usedFiles, to: &collector)
            }
        }
        if let archive {
            for entry in archive.entries where entry.name != folder + dataFileName && usedFiles.contains(entry.name) == false {
                collector.note(.filesUnused, entry.name)
            }
        }
        return try collector.preview(source: .protonPass)
    }

    /// Folders come in any order and name their parent by ID.
    private static func folderPaths(
        _ folders: [ImportJSON],
        below vaultPath: [String]
    ) -> (byID: [String: [String]], paths: [[String]]) {
        var names: [String: (name: String, parent: String)] = [:]
        var order: [String] = []
        for var folder in folders {
            let id = folder.string("folderId")
            names[id] = (folder.string("name"), folder.string("parentFolderId"))
            order.append(id)
        }
        var paths: [String: [String]] = [:]
        for id in order {
            var path: [String] = []
            var visited: Set<String> = []
            var current = id
            // A missing parent, or a circle, ends at the vault.
            while let folder = names[current], visited.insert(current).inserted {
                path.append(folder.name.isEmpty ? "Folder" : folder.name)
                current = folder.parent
            }
            paths[id] = vaultPath + path.reversed()
        }
        return (paths, order.compactMap { paths[$0] })
    }

    private static func add(
        _ source: ImportJSON,
        vaultPath: [String],
        folders: [String: [String]],
        archive: ZipArchiveReader?,
        folder: String,
        usedFiles: inout Set<String>,
        to collector: inout ImportCollector
    ) {
        var item = source
        var data = item.object("data")
        var metadata = data.object("metadata")
        var entry = ImportedEntry()
        entry.title = metadata.string("name")
        entry.notes = metadata.string("note")
        entry.groupPath = folders[item.string("folderId")] ?? vaultPath
        entry.isTrashed = item.integer("state") == 2
        entry.isFavorite = item.flag("pinned")
        entry.creationTime = item.date("createTime")
        entry.modificationTime = item.date("modifyTime")

        let type = data.string("type")
        let aliasAddress = item.string("aliasEmail")
        if type == "alias" { entry.username = aliasAddress } else { entry.add("Alias", aliasAddress) }
        var further = fill(&entry, type: type, content: data.object("content"), collector: &collector)

        for var field in data.objects("extraFields") {
            add(&field, to: &entry, section: nil)
        }
        var platform = data.object("platformSpecific")
        var android = platform.object("android")
        for var app in android.objects("allowedApps") {
            entry.addAndroidApp(app.string("packageName"))
        }
        entry.addRemaining(android)
        entry.addRemaining(platform)

        for name in item.strings("files") {
            let path = folder + "files/" + name
            guard let file = archive?.entry(named: path), let contents = try? archive?.contents(of: file) else {
                collector.note(.filesMissing, "\(entry.title): \(originalFileName(name))")
                continue
            }
            usedFiles.insert(path)
            entry.addAttachment(name: originalFileName(name), data: contents)
        }

        metadata.discard("itemUuid")
        item.discard("itemId", "shareId", "contentFormatVersion", "shareCount", "revision", "lastRevision", "revisionTime", "lastUseTime", "flags")
        entry.addRemaining(metadata)
        entry.addRemaining(data)
        entry.addRemaining(item)
        collector.add(entry)
        for index in further.indices {
            further[index].groupPath = entry.groupPath
            further[index].isTrashed = entry.isTrashed
            collector.add(further[index])
        }
    }

    /// Exported files carry an ID before the extension: `scan.1a2b3c4d.pdf`.
    static func originalFileName(_ name: String) -> String {
        name.replacing(/\.[0-9a-f]{2,16}(?=(\.[^.]+)?$)/, with: "", maxReplacements: 1)
    }

    // MARK: - Contents by type

    /// Puts an item's own values into `entry`. Returns the entries its further
    /// passkeys need, as an entry holds only one.
    private static func fill(
        _ entry: inout ImportedEntry,
        type: String,
        content source: ImportJSON,
        collector: inout ImportCollector
    ) -> [ImportedEntry] {
        var content = source
        var further: [ImportedEntry] = []
        entry.builtInTypeID = builtInTypes[type]
        switch type {
        case "login":
            let email = content.string("itemEmail")
            // Before version 1.18 one field held either.
            let username = [content.string("itemUsername"), content.string("username")].first { !$0.isEmpty } ?? ""
            entry.username = username.isEmpty ? email : username
            if username.isEmpty == false, email != username { entry.add("Email", email) }
            entry.password = content.string("password")
            addWebsites(content.objects("autofillUrls"), and: content.strings("urls"), to: &entry, collector: &collector)
            entry.addVerificationCode(content.string("totpUri"))
            for passkey in content.objects("passkeys") {
                add(passkey, to: &entry, further: &further, collector: &collector)
            }
        case "note":
            break
        case "alias":
            collector.note(.aliases, entry.title)
        case "creditCard":
            entry.add("Card Number", content.string("number"), protected: true)
            entry.add("Cardholder", content.string("cardholderName"))
            entry.add("Expiration Date", content.string("expirationDate"))
            entry.add("CVV", content.string("verificationNumber"), protected: true)
            entry.add("PIN", content.string("pin"), protected: true)
            let cardTypes = [2: "Visa", 3: "Mastercard", 4: "American Express"]
            if let type = content.integer("cardType") { entry.add("Card Type", cardTypes[type] ?? "") }
        case "identity":
            fillIdentity(&entry, content: &content)
        case "sshKey":
            entry.addSSHKey(privateKey: content.string("privateKey"), publicKey: content.string("publicKey"))
        case "wifi":
            entry.add("SSID", content.string("ssid"))
            entry.password = content.string("password")
            let security = [1: "WPA", 2: "WPA2", 3: "WPA3", 4: "WEP"]
            if let kind = content.integer("security") { entry.add("Security", security[kind] ?? "") }
        case "custom":
            break
        default:
            collector.note(.unknownItemTypes, entry.title)
        }
        for key in ["sections", "extraSections"] {
            for var section in content.objects(key) {
                let name = section.string("sectionName")
                for var field in section.objects("sectionFields") {
                    add(&field, to: &entry, section: name)
                }
                entry.addRemaining(section)
            }
        }
        entry.addRemaining(content)
        return further
    }

    private static let builtInTypes = [
        "note": "builtin:secure-note", "creditCard": "builtin:credit-card", "identity": "builtin:identity",
        "sshKey": "builtin:ssh-key", "wifi": "builtin:wifi",
    ]

    private static let identityFields = [
        "fullName", "firstName", "middleName", "lastName", "birthdate", "gender", "email", "phoneNumber", "secondPhoneNumber",
        "organization", "streetAddress", "floor", "zipOrPostalCode", "city", "county", "stateOrProvince", "countryOrRegion",
        "socialSecurityNumber", "passportNumber", "licenseNumber", "website", "xHandle", "linkedin", "reddit", "facebook",
        "yahoo", "instagram", "company", "jobTitle", "personalWebsite", "workPhoneNumber", "workEmail",
    ]
    private static let protectedIdentityFields: Set<String> = ["socialSecurityNumber", "passportNumber", "licenseNumber"]

    private static func fillIdentity(_ entry: inout ImportedEntry, content: inout ImportJSON) {
        for key in identityFields {
            entry.add(key == "phoneNumber" ? "Phone" : ImportFieldName.readable(key), content.string(key),
                      protected: protectedIdentityFields.contains(key))
        }
        for key in ["extraPersonalDetails", "extraAddressDetails", "extraContactDetails", "extraWorkDetails"] {
            for var field in content.objects(key) {
                add(&field, to: &entry, section: nil)
            }
        }
    }

    private static func add(_ field: inout ImportJSON, to entry: inout ImportedEntry, section: String?) {
        let name = [section ?? "", field.string("fieldName")].filter { !$0.isEmpty }.joined(separator: ": ")
        var data = field.object("data")
        switch field.string("type") {
        case "totp":
            entry.addVerificationCode(data.string("totpUri"), name: name)
        case "text", "timestamp":
            entry.add(name, data.string("content"))
            entry.add(name, data.string("timestamp"))
        default:
            entry.add(name, data.string("content"), protected: true)
        }
        entry.addRemaining(data)
        entry.addRemaining(field)
    }

    /// `rules` say per address where it fills and are complete when present;
    /// `addresses` is the older plain list.
    private static func addWebsites(
        _ rules: [ImportJSON],
        and addresses: [String],
        to entry: inout ImportedEntry,
        collector: inout ImportCollector
    ) {
        var known: Set<String> = []
        for var rule in rules {
            let address = rule.string("url")
            known.insert(address)
            switch rule.integer("mode") ?? 0 {
            case 0:
                entry.addWebsite(address)
            case 1, 3, 6:
                // Exact address, start of address, exact path: KeeForge matches the site.
                entry.addWebsite(address)
                collector.note(.websiteRules, entry.title)
            case 2:
                entry.add("Never Fill On", address)
                collector.note(.websiteRules, entry.title)
            default:
                entry.add("Website Pattern", address)
                collector.note(.websiteRules, entry.title)
            }
        }
        for address in addresses where known.contains(address) == false {
            entry.addWebsite(address)
        }
    }

    private static func add(
        _ source: ImportJSON,
        to entry: inout ImportedEntry,
        further: inout [ImportedEntry],
        collector: inout ImportCollector
    ) {
        var passkey = source
        let content = passkey.string("content")
        let key = Data(base64Encoded: content).flatMap(ProtonPasskeyContent.init)
        let site = passkey.string("rpId")
        let exchanged = key.map { key in
            ExchangedPasskey(
                itemTitle: entry.title,
                relyingPartyID: site,
                userName: passkey.string("userName"),
                userDisplayName: passkey.string("userDisplayName"),
                credentialID: Data(base64Encoded: passkey.string("credentialId")) ?? Data(),
                userHandle: Data(base64Encoded: passkey.string("userHandle")) ?? Data(),
                privateKey: key.privateKey
            )
        }
        let draft = exchanged.flatMap(ImportedPasskey.draft)
        guard let draft else {
            collector.note(.passkeysUnusable, entry.title)
            entry.add("Passkey Data", content, protected: true)
            var details = source
            details.discard("content", "keyId", "createTime", "creationData")
            entry.addRemaining(details)
            return
        }

        func addDetails(to entry: inout ImportedEntry) {
            if let exchanged, exchanged.userDisplayName != exchanged.userName {
                entry.add("Passkey Display Name", exchanged.userDisplayName)
            }
            entry.add("Passkey Note", passkey.string("note"))
            if key?.hasExtraData == true {
                entry.add("Passkey Data", content, protected: true)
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

    // MARK: - CSV

    private static let csvColumns: Set<String> = [
        "type", "name", "url", "autofillurls", "email", "username", "password", "note", "totp", "createtime", "modifytime", "vault",
    ]
    /// Every version of the format has these; the type column sets it apart from a browser's CSV.
    private static let requiredCSVColumns: Set<String> = ["type", "name", "url", "username", "password", "note", "totp"]

    static func isCSVHeader(_ header: CSVReader.Record) -> Bool {
        let names = header.fields.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return header.isMalformed == false && Set(names).count == names.count
            && requiredCSVColumns.isSubset(of: names) && csvColumns.isSuperset(of: names)
    }

    static func preview(csv records: [CSVReader.Record]) throws -> PasswordImportPreview {
        guard let header = records.first else { throw PasswordImportError.noRows }
        let columns = Dictionary(uniqueKeysWithValues: header.fields.enumerated().map {
            ($1.trimmingCharacters(in: .whitespaces).lowercased(), $0)
        })
        var collector = ImportCollector()
        collector.note(.incompleteProtonCSV)
        collector.note(.sharedVaultsMissing)
        var vaults: Set<String> = []

        for (offset, record) in records.dropFirst().enumerated() {
            let row = offset + 2
            guard record.isMalformed == false else { collector.skip(row: row, reason: .malformedQuoting); continue }
            guard record.fields.count == header.fields.count else {
                collector.skip(row: row, reason: .columnCountMismatch)
                continue
            }
            func value(_ column: String) -> String { columns[column].map { record.fields[$0] } ?? "" }

            let type = value("type")
            var entry = ImportedEntry()
            entry.title = value("name")
            entry.creationTime = ImportDate.date(from: value("createtime"))
            entry.modificationTime = ImportDate.date(from: value("modifytime"))
            let vault = value("vault")
            if vault.isEmpty == false {
                entry.groupPath = [vault]
                if vaults.insert(vault).inserted { collector.addGroup([vault]) }
            }

            var content = ImportJSON()
            entry.notes = value("note")
            if ["creditCard", "identity"].contains(type), let object = try? ImportJSON(data: Data(value("note").utf8)) {
                content = object
                entry.notes = content.string("note")
            }
            if type == "login" {
                let rules = (try? JSONSerialization.jsonObject(with: Data(value("autofillurls").utf8))) as? [[String: Any]]
                content = ImportJSON([
                    "itemEmail": value("email"), "itemUsername": value("username"), "password": value("password"),
                    "totpUri": value("totp"), "autofillUrls": rules ?? [],
                    "urls": value("url").components(separatedBy: ", "),
                ])
            } else {
                entry.username = value("email").isEmpty ? value("username") : value("email")
                entry.password = value("password")
                value("url").components(separatedBy: ", ").forEach { entry.addWebsite($0) }
                entry.addVerificationCode(value("totp"))
            }
            _ = fill(&entry, type: type, content: content, collector: &collector)
            if ["sshKey", "wifi", "custom"].contains(type) { collector.note(.itemsWithoutContent, entry.title) }
            collector.add(entry, row: row)
        }
        return try collector.preview(source: .protonPassCSV)
    }
}

enum ImportedPasskey {
    /// The passkey fields of an entry, nil when KeeForge cannot sign in with the key.
    static func draft(_ passkey: ExchangedPasskey) -> EntryDraftPayload? {
        let batch = ExchangedPasskeyBatch(sourceName: "", passkeys: [passkey], otherCredentialCount: 0)
        return PasskeyImport.preview(of: batch, existing: []).items.first?.draft
    }
}
