import Foundation

/// A kind of entry, such as Credit Card or Wi-Fi Network, with the fields a new one starts with.
///
/// The storage is KeePass's entry templates as KeePassXC forks and KeePass2Android read them: a
/// type is an entry in `Meta/EntryTemplatesGroup` marked `_etm_template`, its fields are described
/// by `_etm_position_*`, `_etm_title_*` and `_etm_type_*`, and an entry names its type in
/// `_etm_template_uuid` or `KP2A_TemplateId`. A built-in type needs no definition until an entry
/// uses it or the user edits it.
struct EntryType: Identifiable, Equatable, Sendable {
    struct Field: Codable, Equatable, Sendable {
        enum Kind: String, Codable, CaseIterable, Sendable {
            case text, multiline, url, date, divider
        }

        /// The `<String>` key the value is stored under, a standard field's included.
        var key: String
        var label: String
        var kind: Kind
        var isProtected: Bool

        init(key: String, label: String? = nil, kind: Kind = .text, isProtected: Bool = false) {
            self.key = key
            self.label = label ?? key
            self.kind = kind
            self.isProtected = isProtected
        }

        var isStandard: Bool { EntryType.standardFieldKeys.contains(key) }
    }

    /// The definition's UUID as 32 uppercase hex digits, or the built-in's `builtin:…` id.
    let id: String
    /// The defining entry; nil for a built-in the database holds no definition of.
    var definitionID: UUID?
    /// Set for a built-in and for the definition that stands in for it by name.
    var builtInID: String?
    var name: String
    var iconID: Int
    var customIconUUID: UUID?
    var fields: [Field]

    static let standardFieldKeys: Set<String> = ["UserName", "Password", "URL", "Notes"]

    /// Whether a new entry of this type has no use for a login's fields.
    var hidesLoginFields: Bool {
        fields.contains { ["UserName", "URL"].contains($0.key) } == false
    }

    func field(forKey key: String) -> Field? {
        fields.first { $0.key == key && $0.kind != .divider }
    }

    /// The same types, ids and field names as KeePassWM's, so entries made in either app agree.
    static let builtIns: [EntryType] = [
        builtIn("builtin:credit-card", "Credit Card", 66, [
            Field(key: "Cardholder"), Field(key: "Card Number"), Field(key: "Expiration Date"),
            Field(key: "CVV", isProtected: true), Field(key: "PIN", isProtected: true), Field(key: "Issuer"),
        ]),
        builtIn("builtin:bank-account", "Bank Account", 37, [
            Field(key: "Bank Name"), Field(key: "Account Holder"), Field(key: "Account Number", isProtected: true),
            Field(key: "Routing / Sort Code"), Field(key: "IBAN"), Field(key: "SWIFT / BIC"),
            Field(key: "PIN", isProtected: true),
        ]),
        builtIn("builtin:secure-note", "Secure Note", 44, [Field(key: "Notes", kind: .multiline)]),
        builtIn("builtin:wifi", "Wi-Fi Network", 1, [
            Field(key: "SSID"), Field(key: "Password", isProtected: true), Field(key: "Security"),
        ]),
        builtIn("builtin:identity", "Identity", 9, [
            Field(key: "Full Name"), Field(key: "Email"), Field(key: "Phone"), Field(key: "Address", kind: .multiline),
            Field(key: "ID Number", isProtected: true),
        ]),
        builtIn("builtin:ssh-key", "SSH Key", 30, [
            Field(key: "Key Type"), Field(key: "Fingerprint"), Field(key: "Public Key", kind: .multiline),
            Field(key: "Password", label: "Passphrase", isProtected: true),
        ]),
    ]

    static func builtIn(withID id: String) -> EntryType? {
        builtIns.first { $0.id == id }
    }

    private static func builtIn(_ id: String, _ name: String, _ iconID: Int, _ fields: [Field]) -> EntryType {
        EntryType(id: id, builtInID: id, name: name, iconID: iconID, fields: fields)
    }

    // MARK: - Storage keys

    static let markerKey = "_etm_template"
    static let linkKey = "_etm_template_uuid"
    static let kp2aLinkKey = "KP2A_TemplateId"
    static let positionPrefix = "_etm_position_"
    static let titlePrefix = "_etm_title_"
    static let typePrefix = "_etm_type_"
    static let optionsPrefix = "_etm_options_"
    private static let internalPrefix = "_etm_"

    /// Whether a string field only stores what type an entry has or defines, which no screen shows.
    static func isInternalField(_ key: String) -> Bool {
        key.hasPrefix(internalPrefix) || key == kp2aLinkKey
    }

    // MARK: - Reading a definition

    /// The fields `definition` describes. One without positions, a plain KeePass template,
    /// describes the fields it fills in.
    static func fields(of definition: KPEntry) -> [Field] {
        let keys = definition.customFields.keys.filter { $0.hasPrefix(positionPrefix) }.sorted()
        let positioned = keys.compactMap { positionKey -> (key: String, position: Int32)? in
            let key = String(positionKey.dropFirst(positionPrefix.count))
            guard key.isEmpty == false, key.hasPrefix(internalPrefix) == false else { return nil }
            let text = definition.customFields[positionKey, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
            return (key, Int32(text) ?? .max)
        }
        if positioned.isEmpty == false {
            return positioned.enumerated().sorted { left, right in
                let (first, second) = (left.element, right.element)
                if first.position != second.position { return first.position < second.position }
                let (firstKey, secondKey) = (first.key.lowercased(), second.key.lowercased())
                return firstKey == secondKey ? left.offset < right.offset : firstKey < secondKey
            }
            .map { field(forKey: $0.element.key, in: definition) }
        }

        let standard = ["UserName", "Password", "URL", "Notes"].filter { key in
            hasValue(key, in: definition) || definition.customFields[titlePrefix + key] != nil
                || definition.customFields[typePrefix + key] != nil
        }
        let custom = definition.displayCustomFields.keys
        return (standard + definition.orderedCustomFieldKeys(in: Set(custom))).map { field(forKey: $0, in: definition) }
    }

    private static func hasValue(_ key: String, in entry: KPEntry) -> Bool {
        switch key {
        case "UserName": entry.username.isEmpty == false
        case "Password": entry.hasPassword
        case "URL": entry.url.isEmpty == false
        case "Notes": entry.notes.isEmpty == false
        default: false
        }
    }

    private static func field(forKey key: String, in definition: KPEntry) -> Field {
        func descriptor(_ prefix: String) -> String? {
            let name = prefix + key
            guard definition.protectedStringKeys.contains(name) == false else { return nil }
            return definition.customFields[name].flatMap { $0.isEmpty ? nil : $0 }
        }
        let isStoredProtected = definition.protectedStringKeys.contains(key)
        let kind: Field.Kind
        var isProtected = isStoredProtected || key == "Password"
        switch descriptor(typePrefix)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "divider":
            kind = .divider
            isProtected = false
        case "protected inline":
            kind = .text
            isProtected = true
        case "protected multiline":
            kind = .multiline
            isProtected = true
        case "inline": kind = .text
        case "multiline": kind = .multiline
        case "inline url", "url": kind = .url
        case "date", "date time": kind = .date
        default: kind = key == "URL" ? .url : key == "Notes" ? .multiline : .text
        }
        return Field(key: key, label: descriptor(titlePrefix), kind: kind, isProtected: isProtected)
    }
}

/// The types one tree offers and what type each of its entries has, by KeePassWM's rules.
struct EntryTypeCatalog: Sendable {
    /// Own types by name, then the built-in ones in their fixed order. A definition named like a
    /// built-in type takes its place.
    private(set) var types: [EntryType] = EntryType.builtIns
    /// Entries that define a type instead of being one of the user's records.
    private(set) var definitionIDs: Set<UUID> = []
    /// Everything a link may name: the definitions, and entries whose marker is switched off.
    private var linkTargets: Set<UUID> = []
    private var definitionIDsByName: [String: UUID] = [:]

    init() {}

    init(root: KPGroup) {
        var definitions: [KPEntry] = []
        func visit(_ group: KPGroup, inTemplatesGroup: Bool) {
            guard group.id != root.recycleBinUUID else { return }
            let inTemplatesGroup = inTemplatesGroup || group.id == root.entryTemplatesGroupUUID
            for entry in group.entries where inTemplatesGroup || entry.customFields[EntryType.markerKey] != nil {
                linkTargets.insert(entry.id)
                if entry.definesType(inTemplatesGroup: inTemplatesGroup) { definitions.append(entry) }
            }
            for child in group.groups { visit(child, inTemplatesGroup: inTemplatesGroup) }
        }
        visit(root, inTemplatesGroup: false)

        definitionIDs = Set(definitions.map(\.id))
        for definition in definitions where definition.title.isEmpty == false && definition.isTitleProtected == false {
            let name = definition.title.lowercased()
            if definitionIDsByName[name] == nil { definitionIDsByName[name] = definition.id }
        }

        var own: [EntryType] = []
        var standIns: [String: EntryType] = [:]
        for definition in definitions {
            let name = definition.isTitleProtected ? "" : definition.title
            let builtIn = EntryType.builtIns.first {
                $0.name.lowercased() == name.lowercased() && definitionIDsByName[name.lowercased()] == definition.id
            }
            let type = EntryType(
                id: definition.id.kdbxHexString, definitionID: definition.id, builtInID: builtIn?.id, name: name,
                iconID: definition.iconID, customIconUUID: definition.customIconUUID, fields: EntryType.fields(of: definition)
            )
            if let builtIn { standIns[builtIn.id] = type } else { own.append(type) }
        }
        types = own.enumerated().sorted { left, right in
            let order = left.element.name.localizedStandardCompare(right.element.name)
            return order == .orderedSame ? left.offset < right.offset : order == .orderedAscending
        }
        .map(\.element) + EntryType.builtIns.map { standIns[$0.id] ?? $0 }
    }

    func type(withID id: String) -> EntryType? {
        types.first { $0.id == id }
    }

    /// The type a built-in's name or id stands for now: its definition if the database has one.
    func type(withBuiltInID id: String) -> EntryType? {
        types.first { $0.builtInID == id }
    }

    func type(of entry: KPEntry) -> EntryType? {
        typeID(of: entry).flatMap(type(withID:))
    }

    /// The id of the entry's type, nil for an entry without one, such as a login. A link to a
    /// definition that is gone counts as none; one whose marker is off names a type `types` leaves out.
    func typeID(of entry: KPEntry) -> String? {
        if let link = entry.customFields[EntryType.linkKey], let id = Self.definitionID(inLink: link), linkTargets.contains(id) {
            return id.kdbxHexString
        }
        let named = entry.customFields[EntryType.kp2aLinkKey, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
        guard named.isEmpty == false else { return nil }
        if let id = Self.definitionID(inLink: named), linkTargets.contains(id) { return id.kdbxHexString }
        let name = named.lowercased()
        let builtIn = EntryType.builtIns.first { $0.id == name || $0.name.lowercased() == name }
        if let builtIn, let id = definitionIDsByName[builtIn.name.lowercased()] { return id.kdbxHexString }
        if let id = definitionIDsByName[name] { return id.kdbxHexString }
        return builtIn?.id
    }

    /// Reads 32 hex digits, or a dashed UUID with or without braces. The zero UUID names nothing.
    private static func definitionID(inLink link: String) -> UUID? {
        var text = link.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("{"), text.hasSuffix("}") { text = String(text.dropFirst().dropLast()) }
        let id = text.contains("-") ? UUID(uuidString: text) : UUID(kdbxHexString: text)
        return id == KDBXParser.nullUUID ? nil : id
    }
}

extension KPEntry {
    var isTitleProtected: Bool { protectedStringKeys.contains("Title") }

    /// Whether the entry defines a type: its marker says so, or lies in the templates group without one.
    func definesType(inTemplatesGroup: Bool) -> Bool {
        guard let marker = customFields[EntryType.markerKey] else { return inTemplatesGroup }
        return ["", "0", "false"].contains(marker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) == false
    }
}
