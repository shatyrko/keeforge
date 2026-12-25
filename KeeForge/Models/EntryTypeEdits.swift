import CryptoKit
import Foundation
import KDBXXML

/// The type an edit gives an entry. A built-in needs a definition to point at, so the edit carries
/// UUIDs for the definition and the group it may have to create: replayed, it gives the same result,
/// and it reuses what another copy created in the meantime. They are used only where the UUID every
/// copy gives that definition or group (`EntryTypeEditor.sharedID`) is taken.
struct EntryTypeSelection: Codable, Equatable, Sendable {
    enum Choice: Codable, Hashable, Sendable {
        case none
        case definition(UUID)
        case builtIn(id: String)
    }

    var choice: Choice
    var newDefinitionID = UUID()
    var newGroupID = UUID()

    init(_ choice: Choice) {
        self.choice = choice
    }

    init(_ type: EntryType?) {
        self.init(type.map(Self.choice(for:)) ?? .none)
    }

    private static func choice(for type: EntryType) -> Choice {
        if let builtInID = type.builtInID { return .builtIn(id: builtInID) }
        return type.definitionID.map(Choice.definition) ?? .none
    }
}

/// What the type editor saves. Values a definition gives new entries stay with it unless their
/// field goes, so they are not part of this.
struct EntryTypeDraft: Codable, Equatable, Sendable {
    var name: String
    var iconID: Int
    /// Nil shows `iconID`.
    var customIconUUID: UUID?
    var fields: [EntryType.Field]

    init(name: String = "", iconID: Int = 0, customIconUUID: UUID? = nil, fields: [EntryType.Field] = []) {
        self.name = name
        self.iconID = iconID
        self.customIconUUID = customIconUUID
        self.fields = fields
    }

    init(_ type: EntryType) {
        self.init(name: type.name, iconID: type.iconID, customIconUUID: type.customIconUUID, fields: type.fields)
    }

    /// The draft as it is stored: names trimmed, and every field with a key of its own.
    func normalized() throws -> EntryTypeDraft {
        var draft = self
        draft.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.name.isEmpty == false else { throw EntryTypeError.emptyName }
        try KDBXDocument.validate(text: draft.name)
        var usedKeys: Set<String> = []
        var dividerNumber = 1
        draft.fields = try fields.map { source in
            var field = source
            field.key = source.key.trimmingCharacters(in: .whitespacesAndNewlines)
            field.label = source.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if field.kind == .divider {
                while field.key.isEmpty || field.isStandard || Self.isReserved(field.key) || usedKeys.contains(field.key) {
                    field.key = "divider_\(dividerNumber)"
                    dividerNumber += 1
                }
                field.isProtected = false
            } else {
                if field.key.isEmpty { field.key = field.label }
                guard field.label.isEmpty == false else { throw EntryTypeError.emptyFieldName }
                guard Self.isReserved(field.key) == false else { throw EntryTypeError.reservedFieldName(field.label) }
                guard usedKeys.contains(field.key) == false else { throw EntryTypeError.duplicateFieldName(field.label) }
                if field.key == "Password" { field.isProtected = true }
            }
            usedKeys.insert(field.key)
            try KDBXDocument.validate(text: field.key)
            try KDBXDocument.validate(text: field.label)
            return field
        }
        return draft
    }

    /// Keys an entry cannot use as a type's field, because the app stores something else there.
    static func isReserved(_ key: String) -> Bool {
        key == "Title" || EntryType.isInternalField(key) || KPEntry.isStoredOTPField(key) || key.lowercased() == "otp"
            || PasskeyCredential.allFieldKeys.contains(key) || key == "RememberCmdExec" || key.hasPrefix("KP2A_URL_")
    }
}

enum EntryTypeError: Error, LocalizedError, Equatable {
    case emptyName
    case duplicateName(String)
    case emptyFieldName
    case reservedFieldName(String)
    case duplicateFieldName(String)
    case typeUnavailable
    case hiddenTypesNotStorable

    var errorDescription: String? {
        switch self {
        case .emptyName: String(localized: "Enter a name for this type.")
        case .duplicateName(let name): String(localized: "There is already a type named \"\(name)\".")
        case .emptyFieldName: String(localized: "Enter a name for each field, or remove the empty ones.")
        case .reservedFieldName(let name): String(localized: "The field name \"\(name)\" is reserved. Choose another one.")
        case .duplicateFieldName(let name): String(localized: "Two fields are named \"\(name)\".")
        case .typeUnavailable: String(localized: "This type is no longer available.")
        case .hiddenTypesNotStorable:
            String(localized: "This database's settings cannot be changed safely, so the type stays in the list.")
        }
    }
}

/// Applies the entry type edits to a tree and `<Meta>` it owns.
struct EntryTypeEditor {
    /// A deep copy: this changes its groups in place.
    let root: KPGroup
    private(set) var meta: KPMeta
    private let sessionKey: SymmetricKey
    private let timestamp = Date.now

    init(root: KPGroup, meta: KPMeta, sessionKey: SymmetricKey) {
        self.root = root.deepCopy()
        self.root.recycleBinUUID = meta.recycleBinUUID
        self.root.entryTemplatesGroupUUID = meta.entryTemplatesGroupUUID
        self.meta = meta
        self.sessionKey = sessionKey
    }

    /// The type an entry gets, its definition created for a built-in the database has none of. Nil clears the type.
    mutating func definition(for selection: EntryTypeSelection) throws -> EntryType? {
        let catalog = EntryTypeCatalog(root: root)
        switch selection.choice {
        case .none:
            return nil
        case .definition(let id):
            guard let type = catalog.types.first(where: { $0.definitionID == id }) else { throw EntryTypeError.typeUnavailable }
            return type
        case .builtIn(let id):
            guard var type = catalog.type(withBuiltInID: id) else { throw EntryTypeError.typeUnavailable }
            guard type.definitionID == nil else { return type }
            let definitionID = unusedID(preferring: Self.sharedID(for: id), else: selection.newDefinitionID)
            try save(EntryTypeDraft(type), over: nil, newDefinitionID: definitionID, newGroupID: selection.newGroupID)
            type.definitionID = definitionID
            return type
        }
    }

    /// Changes nothing in an entry that already has the type.
    mutating func setType(_ selection: EntryTypeSelection, ofEntry entryID: UUID) throws {
        guard let (group, index) = location(of: entryID) else { throw DatabaseDraft.DraftError.entryNotFound(entryID) }
        let link = try definition(for: selection)?.definitionID?.kdbxHexString
        let entry = group.entries[index]
        guard entry.customFields[EntryType.linkKey] != link || entry.customFields[EntryType.kp2aLinkKey] != nil else { return }
        var updated = entry
        updated.setTypeLink(link)
        group.entries[index] = withHistory(updated, replacing: entry)
    }

    /// Creates or rewrites a definition. A built-in one is rewritten where the database already has its definition.
    mutating func save(_ draft: EntryTypeDraft, as choice: EntryTypeSelection) throws {
        let catalog = EntryTypeCatalog(root: root)
        let existing: UUID? = switch choice.choice {
        case .none: nil
        case .definition(let id): id
        case .builtIn(let id): catalog.type(withBuiltInID: id)?.definitionID
        }
        var newDefinitionID = choice.newDefinitionID
        if case .builtIn(let id) = choice.choice { newDefinitionID = unusedID(preferring: Self.sharedID(for: id), else: newDefinitionID) }
        if case .definition(let id) = choice.choice, catalog.definitionIDs.contains(id) == false { throw EntryTypeError.typeUnavailable }
        try save(draft, over: existing, newDefinitionID: newDefinitionID, newGroupID: choice.newGroupID)
    }

    private mutating func save(_ draft: EntryTypeDraft, over existingID: UUID?, newDefinitionID: UUID, newGroupID: UUID) throws {
        let draft = try draft.normalized()
        if let existingID, let (group, index) = location(of: existingID) {
            let entry = group.entries[index]
            let updated = Self.describing(draft, in: entry)
            group.entries[index] = withHistory(updated, replacing: entry)
            return
        }
        let entry = KPEntry(
            id: newDefinitionID, creationTime: timestamp, lastModificationTime: timestamp, locationChanged: timestamp
        )
        templatesGroup(newGroupID: newGroupID).entries.append(Self.describing(draft, in: entry))
    }

    /// `entry` with its title, icon and field description replaced. Keeps the values fields still
    /// hold, and strings of other apps that no field is about.
    private static func describing(_ draft: EntryTypeDraft, in entry: KPEntry) -> KPEntry {
        var updated = entry
        let previous = EntryType.fields(of: entry)
        updated.title = draft.name
        for field in previous {
            for prefix in [EntryType.positionPrefix, EntryType.titlePrefix, EntryType.typePrefix] {
                updated.removeCustomField(prefix + field.key)
            }
        }
        let keys = Set(draft.fields.map(\.key))
        for field in previous where keys.contains(field.key) == false {
            updated.removeCustomField(EntryType.optionsPrefix + field.key)
            switch field.key {
            case "UserName": updated.username = ""
            case "Password": updated.password = .empty
            case "URL": updated.url = ""
            // KeePassWM keeps a definition's own notes there.
            case "Notes": break
            default: updated.removeCustomField(field.key)
            }
        }

        updated.setCustomField(EntryType.markerKey, to: "1")
        for (position, field) in draft.fields.enumerated() {
            updated.setCustomField(EntryType.positionPrefix + field.key, to: String(position))
            updated.setCustomField(EntryType.titlePrefix + field.key, to: field.label)
            // An unchanged kind keeps another app's own word for it, such as KeePass2Android's.
            let unchanged = previous.first { $0.key == field.key && $0.kind == field.kind && $0.isProtected == field.isProtected }
            let stored = unchanged.flatMap { entry.customFields[EntryType.typePrefix + $0.key] }
            updated.setCustomField(EntryType.typePrefix + field.key, to: stored ?? storedKind(of: field))
            if field.kind == .divider { updated.removeCustomField(field.key) }
            guard updated.customFields[field.key] != nil || field.isStandard, unchanged == nil else { continue }
            if field.isProtected {
                updated.protectedStringKeys.insert(field.key)
            } else {
                updated.protectedStringKeys.remove(field.key)
            }
        }

        if draft.iconID != entry.iconID || draft.customIconUUID != entry.customIconUUID {
            updated.iconID = draft.iconID
            updated.customIconUUID = draft.customIconUUID
            var element = KDBXWriter.element(of: updated)
            element.replaceOpaqueChildren(
                named: "CustomIconUUID", with: draft.customIconUUID.map { ["<CustomIconUUID>\($0.kdbxBase64String)</CustomIconUUID>"] } ?? []
            )
            updated.unknownXML = element.unknownXML
        }
        return updated
    }

    private static func storedKind(of field: EntryType.Field) -> String {
        switch field.kind {
        case .text: field.isProtected ? "Protected Inline" : "Inline"
        case .multiline: field.isProtected ? "Protected Multiline" : "Multiline"
        case .url: "Inline URL"
        case .date: "Date Time"
        case .divider: "Divider"
        }
    }

    mutating func setHiddenTypes(_ ids: Set<String>, changed: Date) throws {
        guard EntryTypeXML.setHiddenTypes(.init(ids: ids, changed: changed), in: &meta) else {
            throw EntryTypeError.hiddenTypesNotStorable
        }
    }

    // MARK: - Tree

    /// The group `<Meta>` names, else a top-level "Templates" without ordinary entries, which would
    /// all become definitions and leave the lists, else a new one, recorded in `<Meta>`.
    private mutating func templatesGroup(newGroupID: UUID) -> KPGroup {
        if let id = meta.entryTemplatesGroupUUID, let group = liveGroup(where: { $0.id == id }) { return group }
        let parent = root.groups.first { $0.id != root.recycleBinUUID } ?? root
        let group: KPGroup
        if let named = parent.groups.first(where: {
            $0.id != root.recycleBinUUID && $0.name.caseInsensitiveCompare(Self.groupName) == .orderedSame
                && $0.allEntries.allSatisfy { $0.customFields[EntryType.markerKey] != nil }
        }) {
            group = named
        } else {
            group = KPGroup(
                id: unusedID(preferring: Self.sharedID(for: "group"), else: newGroupID), name: Self.groupName, searchingEnabled: .disabled,
                creationTime: timestamp, lastModificationTime: timestamp, locationChanged: timestamp
            )
            var element = KDBXWriter.element(of: group)
            element.replaceOpaqueChildren(named: "EnableAutoType", with: ["<EnableAutoType>False</EnableAutoType>"])
            group.unknownXML = element.unknownXML
            parent.groups.append(group)
        }
        EntryTypeXML.setTemplatesGroup(group.id, at: timestamp, in: &meta)
        root.entryTemplatesGroupUUID = group.id
        return group
    }

    /// Not translated: KeePass apps look for this name.
    private static let groupName = "Templates"

    /// The same UUID in every copy of a database, so two devices that each start using a built-in
    /// type while apart end up with one definition once their copies merge.
    static func sharedID(for name: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data("KeeForge entry type \(name)".utf8)).prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x80
        bytes[8] = bytes[8] & 0x3F | 0x80
        return bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    private func unusedID(preferring id: UUID, else other: UUID) -> UUID {
        func isUsed(in group: KPGroup) -> Bool {
            group.id == id || group.entries.contains { $0.id == id } || group.groups.contains(where: isUsed)
        }
        return isUsed(in: root) ? other : id
    }

    private func liveGroup(where matches: (KPGroup) -> Bool) -> KPGroup? {
        func find(in group: KPGroup) -> KPGroup? {
            guard group.id != root.recycleBinUUID else { return nil }
            if matches(group) { return group }
            for child in group.groups {
                if let found = find(in: child) { return found }
            }
            return nil
        }
        return find(in: root)
    }

    private func location(of entryID: UUID) -> (group: KPGroup, index: Int)? {
        func find(in group: KPGroup) -> (KPGroup, Int)? {
            if let index = group.entries.firstIndex(where: { $0.id == entryID }) { return (group, index) }
            for child in group.groups {
                if let found = find(in: child) { return found }
            }
            return nil
        }
        return find(in: root)
    }

    private func withHistory(_ updated: KPEntry, replacing entry: KPEntry) -> KPEntry {
        var updated = updated
        updated.history = EntryHistoryTrimmer.trimmed(
            appending: entry, existing: entry.history, meta: meta, sessionKey: sessionKey
        )
        updated.lastModificationTime = timestamp
        return updated
    }
}

extension KPEntry {
    /// The strings that link the entry to its type; nil clears it.
    mutating func setTypeLink(_ link: String?) {
        removeCustomField(EntryType.kp2aLinkKey)
        if let link { setCustomField(EntryType.linkKey, to: link) } else { removeCustomField(EntryType.linkKey) }
    }

    fileprivate mutating func setCustomField(_ key: String, to value: String) {
        if customFields.updateValue(value, forKey: key) == nil, customFieldOrder.contains(key) == false {
            customFieldOrder.append(key)
        }
    }

    fileprivate mutating func removeCustomField(_ key: String) {
        guard customFields.removeValue(forKey: key) != nil else { return }
        customFieldOrder.removeAll { $0 == key }
        protectedStringKeys.remove(key)
    }
}
