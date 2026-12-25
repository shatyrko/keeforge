import CryptoKit
import Foundation

extension EntryType {
    /// The name to show. A built-in type keeps its English name in the file, where every app looks for it.
    var displayName: String {
        guard name.isEmpty == false else { return String(localized: "(untitled)") }
        guard let builtInID, let builtIn = Self.builtIn(withID: builtInID), builtIn.name == name else { return name }
        return switch builtInID {
        case "builtin:credit-card": String(localized: "Credit Card")
        case "builtin:bank-account": String(localized: "Bank Account")
        case "builtin:secure-note": String(localized: "Secure Note")
        case "builtin:wifi": String(localized: "Wi-Fi Network")
        case "builtin:identity": String(localized: "Identity")
        case "builtin:ssh-key": String(localized: "SSH Key")
        default: name
        }
    }

    /// The field's name to show: translated while it is the built-in type's own, otherwise as stored.
    func displayLabel(for field: Field) -> String {
        guard let builtInID, let builtIn = Self.builtIn(withID: builtInID)?.field(forKey: field.key),
              builtIn.label == field.label else {
            switch (field.key, field.label) {
            case ("UserName", "UserName"), ("UserName", "Username"): return String(localized: "Username")
            case ("Password", "Password"): return String(localized: "Password")
            case ("URL", "URL"): return String(localized: "Website")
            case ("Notes", "Notes"): return String(localized: "Notes")
            default: return field.label
            }
        }
        return switch field.label {
        case "Cardholder": String(localized: "Cardholder")
        case "Card Number": String(localized: "Card Number")
        case "Expiration Date": String(localized: "Expiration Date")
        case "CVV": String(localized: "CVV")
        case "PIN": String(localized: "PIN")
        case "Issuer": String(localized: "Issuer")
        case "Bank Name": String(localized: "Bank Name")
        case "Account Holder": String(localized: "Account Holder")
        case "Account Number": String(localized: "Account Number")
        case "Routing / Sort Code": String(localized: "Routing / Sort Code")
        case "IBAN": String(localized: "IBAN")
        case "SWIFT / BIC": String(localized: "SWIFT / BIC")
        case "Notes": String(localized: "Notes")
        case "SSID": String(localized: "SSID")
        case "Password": String(localized: "Password")
        case "Security": String(localized: "Security")
        case "Full Name": String(localized: "Full Name")
        case "Email": String(localized: "Email")
        case "Phone": String(localized: "Phone")
        case "Address": String(localized: "Address")
        case "ID Number": String(localized: "ID Number")
        case "Key Type": String(localized: "Key Type")
        case "Fingerprint": String(localized: "Fingerprint")
        case "Public Key": String(localized: "Public Key")
        case "Passphrase": String(localized: "Passphrase")
        default: field.label
        }
    }
}

/// What an entry form needs to offer types.
struct EntryTypeOptions {
    /// Empty where a form offers none.
    var types: [EntryType] = []
    /// The type the entry has, or a new one starts with.
    var current: EntryType?
    /// The values a type's definition gives new entries, by field key, read when the type is picked.
    var defaults: @MainActor (EntryType) -> [String: String] = { _ in [:] }
}

/// The part of the sidebar's Types section a database can hide, by the id it is stored under.
/// Own types are not hidden but removed.
enum HideableType: Hashable, Identifiable {
    case collection(DatabaseCollection)
    case builtIn(EntryType)

    static let collections: [DatabaseCollection] = [.logins, .verificationCodes, .passkeys]

    var id: String {
        switch self {
        case .collection(.verificationCodes): "verification-codes"
        case .collection(let collection): collection.rawValue
        case .builtIn(let type): type.builtInID ?? type.id
        }
    }

    static func == (lhs: HideableType, rhs: HideableType) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension DatabaseViewModel {
    /// Every type this database has, the hidden built-in ones included.
    var allEntryTypes: [EntryType] { entryTypeCatalog.types }

    /// The types the sidebar and the type menus offer.
    var visibleEntryTypes: [EntryType] {
        let hidden = hiddenEntryTypeIDs
        return allEntryTypes.filter { type in type.builtInID.map(hidden.contains) != true }
    }

    var visibleTypeCollections: [DatabaseCollection] {
        let hidden = hiddenEntryTypeIDs
        return HideableType.collections.filter { hidden.contains(HideableType.collection($0).id) == false }
    }

    var hiddenEntryTypeIDs: Set<String> {
        currentMeta.map { EntryTypeXML.hiddenTypes(in: $0.unknownXML).ids } ?? []
    }

    func isHidden(_ type: HideableType) -> Bool {
        hiddenEntryTypeIDs.contains(type.id)
    }

    /// Live entries without a type, which KeePassWM calls logins.
    var loginEntries: [KPEntry] {
        allEntries.filter { entryTypeID(ofEntry: $0.id) == nil }
    }

    func entries(ofTypeID typeID: String) -> [KPEntry] {
        allEntries.filter { entryTypeID(ofEntry: $0.id) == typeID }
    }

    /// Resolved from the entry itself, so an earlier version or a recycled entry has one too.
    func entryType(of entry: KPEntry) -> EntryType? {
        entryTypeCatalog.type(of: entry)
    }

    func isEntryTypeDefinition(_ entryID: UUID) -> Bool {
        entryTypeCatalog.definitionIDs.contains(entryID)
    }

    /// For an entry's form: `entry` nil for a new one. A definition itself has no type.
    func entryTypeOptions(for entry: KPEntry? = nil, startingWith type: EntryType? = nil) -> EntryTypeOptions {
        if let entry, isEntryTypeDefinition(entry.id) { return EntryTypeOptions() }
        return EntryTypeOptions(
            types: visibleEntryTypes,
            current: entry.map(entryType(of:)) ?? type,
            defaults: { [weak self] in self?.defaultValues(of: $0) ?? [:] }
        )
    }

    private func defaultValues(of type: EntryType) -> [String: String] {
        guard let definition = type.definitionID.flatMap(entry(withID:)) else { return [:] }
        var values: [String: String] = [:]
        for field in type.fields where field.kind != .divider {
            values[field.key] = switch field.key {
            case "UserName": definition.username
            case "Password": sessionKey.flatMap { try? definition.password.decrypt(using: $0) }
            case "URL": definition.url
            // A definition's notes are about the type, as KeePassWM uses them.
            case "Notes": nil
            default: definition.customFields[field.key]
            }
        }
        return values.filter { $0.value.isEmpty == false }
    }

    // MARK: - Changes

    /// Sets or clears the type of several entries as one staged change. Entries that are gone, recycled,
    /// definitions, or already of that type are skipped. Returns whether anything was staged.
    @discardableResult
    func setEntryType(_ type: EntryType?, entryIDs: Set<UUID>) throws -> Bool {
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        let selection = EntryTypeSelection(type)
        let changed = allEntries.filter { entry in
            guard entryIDs.contains(entry.id) else { return false }
            if let type { return entryTypeID(ofEntry: entry.id) != type.id }
            return entry.customFields[EntryType.linkKey] != nil || entry.customFields[EntryType.kp2aLinkKey] != nil
        }
        guard changed.isEmpty == false else { return false }
        try applyEntryEdits(changed.map { .setEntryType(entryID: $0.id, type: selection) })
        return true
    }

    /// Saves a new type, or `original` changed. The name of another type is refused, because apps
    /// look built-in types up by name. Renaming a built-in one makes it an own type and hides the original.
    func saveEntryType(_ draft: EntryTypeDraft, replacing original: EntryType?) throws {
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        let draft = try draft.normalized()
        let name = draft.name.lowercased()
        // A hidden built-in one is not in the user's way: saving its name brings it back.
        if let taken = visibleEntryTypes.first(where: { $0.name.lowercased() == name }), taken.id != original?.id {
            throw EntryTypeError.duplicateName(taken.displayName)
        }
        let restored = original == nil || original?.name.lowercased() != name
            ? EntryType.builtIns.first { $0.name.lowercased() == name } : nil
        // Two definitions of one name would hide each other.
        if original != nil, let restored, let taken = entryTypeCatalog.type(withBuiltInID: restored.id), taken.definitionID != nil {
            throw EntryTypeError.duplicateName(taken.displayName)
        }
        let target = EntryTypeSelection(original ?? restored.flatMap { entryTypeCatalog.type(withBuiltInID: $0.id) })
        var edits: [EntryEdit] = [.saveEntryType(target: target, draft: draft)]
        var hidden = hiddenEntryTypeIDs
        if let restored { hidden.remove(restored.id) }
        if let builtInID = original?.builtInID, original?.name.lowercased() != name { hidden.insert(builtInID) }
        if hidden != hiddenEntryTypeIDs { edits.append(.setHiddenEntryTypes(ids: hidden, changed: .now)) }
        try applyEntryEdits(edits)
    }

    /// Hides or shows a row of the sidebar's Types section in this database.
    func setHidden(_ isHidden: Bool, _ type: HideableType) throws {
        guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
        var hidden = hiddenEntryTypeIDs
        guard hidden.contains(type.id) != isHidden else { return }
        if isHidden { hidden.insert(type.id) } else { hidden.remove(type.id) }
        try applyEntryEdits([.setHiddenEntryTypes(ids: hidden, changed: .now)])
    }

    /// Hides a built-in type, or moves an own type's definition to the recycle bin. No entry changes.
    func removeEntryType(_ type: EntryType) throws {
        if type.builtInID != nil {
            try setHidden(true, .builtIn(type))
        } else if let definitionID = type.definitionID {
            guard isReadOnly == false else { throw SaveError.databaseIsReadOnly }
            try deleteEntry(definitionID, sendToRecycleBin: true)
        }
    }
}
