#if os(macOS)
import Foundation
import Observation

/// The Manage Types sheet: the list of types, or the form of the one being added or edited.
@MainActor @Observable
final class MacEntryTypesModel {
    /// What the sheet was asked to open on; nil is the list.
    enum Request: Equatable {
        case new
        case edit(typeID: String)
        case remove(typeID: String)
    }

    struct Row: Identifiable, Equatable {
        let content: HideableType
        /// An own type: removed, not hidden.
        let ownType: EntryType?
        let title: String
        let icon: MacSidebarIcon
        let count: Int
        let isShown: Bool

        var id: String { ownType?.id ?? content.id }
        var type: EntryType? {
            if let ownType { return ownType }
            if case .builtIn(let type) = content { return type }
            return nil
        }
    }

    struct FieldRow: Identifiable, Equatable {
        let id = UUID()
        /// Empty for a field added here, which is stored under its first name.
        var key = ""
        var label = ""
        var kind = EntryType.Field.Kind.text
        var isProtected = false
        /// The label the field had, and what was shown for it: an untouched translation is not stored.
        var stored: (label: String, shown: String)?

        /// KeePass always stores a password protected.
        var isAlwaysProtected: Bool { storedField.key == "Password" }

        var storedField: EntryType.Field {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = stored.flatMap { $0.shown == trimmed ? $0.label : nil } ?? trimmed
            return EntryType.Field(key: key.isEmpty ? Self.key(forNewField: name, kind: kind) : key, label: name, kind: kind,
                                   isProtected: isProtected)
        }

        /// A field named like one every entry has uses that one.
        private static func key(forNewField name: String, kind: EntryType.Field.Kind) -> String {
            guard kind != .divider else { return "" }
            let standard: [(String, [String])] = [
                ("UserName", ["username", "user name", String(localized: "Username").lowercased()]),
                ("Password", ["password", String(localized: "Password").lowercased()]),
                ("URL", ["url", "website", String(localized: "Website").lowercased()]),
                ("Notes", ["notes", String(localized: "Notes").lowercased()]),
            ]
            return standard.first { $0.1.contains(name.lowercased()) }?.0 ?? name
        }

        static func == (lhs: FieldRow, rhs: FieldRow) -> Bool {
            lhs.id == rhs.id && lhs.key == rhs.key && lhs.label == rhs.label && lhs.kind == rhs.kind
                && lhs.isProtected == rhs.isProtected
        }
    }

    struct Form: Equatable {
        /// Nil for a new type.
        let original: EntryType?
        var name = ""
        var iconID = 0
        var customIconUUID: UUID?
        var fields: [FieldRow] = []

        init(_ type: EntryType?) {
            original = type
            guard let type else {
                fields = [FieldRow()]
                return
            }
            name = type.displayName
            iconID = type.iconID
            customIconUUID = type.customIconUUID
            fields = type.fields.map { field in
                let shown = type.displayLabel(for: field)
                return FieldRow(key: field.key, label: shown, kind: field.kind, isProtected: field.isProtected,
                                stored: (field.label, shown))
            }
        }

        var draft: EntryTypeDraft {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            // A row left blank adds nothing.
            let written = fields.filter { $0.key.isEmpty == false || $0.label.trimmingCharacters(in: .whitespaces).isEmpty == false }
            return EntryTypeDraft(
                name: original.flatMap { $0.displayName == trimmed ? $0.name : nil } ?? trimmed,
                iconID: iconID, customIconUUID: customIconUUID, fields: written.map(\.storedField)
            )
        }
    }

    let session: DatabaseViewModel
    var selectedRowID: String?
    var form: Form? { didSet { if form?.original?.id != oldValue?.original?.id || form == nil { errorMessage = nil } } }
    /// The type whose removal waits for an answer.
    var pendingRemoval: EntryType?
    private(set) var errorMessage: String?
    /// Opened on one form or one question, the sheet closes with it instead of showing the list.
    private let closesAfterRequest: Bool
    private let close: @MainActor () -> Void

    init(session: DatabaseViewModel, request: Request?, close: @escaping @MainActor () -> Void) {
        self.session = session
        self.close = close
        closesAfterRequest = request != nil
        switch request {
        case nil: break
        case .new: form = Form(nil)
        case .edit(let typeID): form = session.entryTypeCatalog.type(withID: typeID).map(Form.init)
        case .remove(let typeID): pendingRemoval = session.entryTypeCatalog.type(withID: typeID)
        }
    }

    var canEdit: Bool { session.state == .unlocked && session.isReadOnly == false && session.isSaving == false }

    var rows: [Row] {
        let counts = session.collectionCounts
        let typeCounts = session.entryTypeCounts
        let hidden = session.hiddenEntryTypeIDs
        let customIcons = session.currentMeta?.customIcons ?? [:]
        return HideableType.collections.map { collection in
            let content = HideableType.collection(collection)
            return Row(content: content, ownType: nil, title: collection.title, icon: .symbol(collection.systemImage),
                       count: counts[collection], isShown: hidden.contains(content.id) == false)
        } + session.allEntryTypes.map { type in
            let content = HideableType.builtIn(type)
            return Row(
                content: content, ownType: type.builtInID == nil ? type : nil, title: type.displayName,
                icon: type.customIconUUID.flatMap { customIcons[$0] }.map { .custom($0, standardIconID: type.iconID) }
                    ?? .standard(type.iconID),
                count: typeCounts[type.id] ?? 0, isShown: hidden.contains(content.id) == false
            )
        }
    }

    var selectedRow: Row? { rows.first { $0.id == selectedRowID } }

    func addType() {
        guard canEdit else { return }
        form = Form(nil)
    }

    func edit(_ type: EntryType) {
        guard canEdit else { return }
        form = Form(type)
    }

    func setShown(_ isShown: Bool, _ row: Row) {
        guard canEdit, row.ownType == nil else { return }
        perform { try session.setHidden(isShown == false, row.content) }
    }

    /// A collection has nothing to lose, so only a type asks first.
    func remove(_ row: Row) {
        guard canEdit else { return }
        if let type = row.type { pendingRemoval = type } else { setShown(false, row) }
    }

    func confirmRemoval() {
        guard let type = pendingRemoval, canEdit else { return }
        pendingRemoval = nil
        if perform({ try session.removeEntryType(type) }), closesAfterRequest { close() }
    }

    func cancelRemoval() {
        pendingRemoval = nil
        if closesAfterRequest, form == nil { close() }
    }

    func saveForm() {
        guard let form, canEdit else { return }
        guard perform({ try session.saveEntryType(form.draft, replacing: form.original) }) else { return }
        endForm()
    }

    func endForm() {
        form = nil
        if closesAfterRequest { close() }
    }

    func done() { close() }

    @discardableResult
    private func perform(_ change: () throws -> Void) -> Bool {
        do {
            try change()
            errorMessage = nil
            Task { [session] in await session.saveHandlingError() }
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    static func removalTitle(_ type: EntryType) -> String {
        String(localized: "Remove the type \"\(type.displayName)\"?")
    }

    func removalMessage(_ type: EntryType) -> String {
        let count = session.entryTypeCounts[type.id] ?? 0
        let kept = count == 0
            ? String(localized: "No entries have this type.")
            : String(localized: "Its \(count) entries are kept unchanged and stay in All Entries.")
        let after = type.builtInID == nil
            ? String(localized: "The type moves to the Recycle Bin. Restore it there to bring it back.")
            : String(localized: "To bring this built-in type back, turn it on again in Manage Types.")
        return kept + "\n\n" + after
    }
}

extension EntryType.Field.Kind {
    var title: String {
        switch self {
        case .text: String(localized: "Text")
        case .multiline: String(localized: "Multiple Lines")
        case .url: String(localized: "Web Address")
        case .date: String(localized: "Date")
        case .divider: String(localized: "Heading")
        }
    }
}
#endif
