import Foundation

/// Which context-menu actions an entry row offers and what each does, shared by
/// the SwiftUI row menus and the Mac entry table so their gates cannot drift.
/// It hands editors and pending moves back instead of presenting them, because
/// the host differs per shell.
@MainActor
struct EntryRowActions {
    static let copyUsernameIdentifier = "entry-row.copy-username-context"
    static let copyPasswordIdentifier = "entry-row.copy-password-context"
    static let copyVerificationCodeIdentifier = "entry-row.copy-code-context"
    static let autoTypeIdentifier = "entry-row.auto-type-context"
    static let duplicateIdentifier = "entry-row.duplicate-context"
    static let restoreIdentifier = "entry-row.restore-context"
    static let restoreToGroupIdentifier = "entry-row.restore-to-group-context"
    static let moveUpIdentifier = "entry-row.move-up-context"
    static let moveDownIdentifier = "entry-row.move-down-context"
    static let moveIdentifier = "entry-row.move-context"
    static let favoriteIdentifier = "entry-row.favorite-context"
    static let reportExclusionIdentifier = "entry-row.report-exclusion-context"
    static let changeIconIdentifier = "entry-row.change-icon-context"
    static let selectIdentifier = "entry-row.select-context"
    static let deleteIdentifier = "entry-row.delete-context"
    static let deletePermanentlyIdentifier = "entry-row.delete-permanent"

    let entryID: UUID
    let session: DatabaseViewModel
    private let rowEntry: KPEntry?

    /// For a row that holds the entry value it renders; the copy gates read that value.
    init(entry: KPEntry, session: DatabaseViewModel) {
        entryID = entry.id
        self.session = session
        rowEntry = entry
    }

    init(entryID: UUID, session: DatabaseViewModel) {
        self.entryID = entryID
        self.session = session
        rowEntry = nil
    }

    private var entry: KPEntry? {
        rowEntry ?? session.entry(withID: entryID)
    }

    // MARK: - Copy

    var canCopyUsername: Bool {
        entry?.username.isEmpty == false
    }

    var canCopyPassword: Bool {
        entry?.hasPassword == true && session.sessionKey != nil
    }

    /// A protected username, or one whose placeholders reach a protected
    /// value, waits on the same gate as Copy Password; any other copies at once.
    func copyUsername(using action: EntrySecretAction, copy: @escaping @MainActor (String) -> Void) {
        guard let entry else { return }
        let session = session
        switch session.fieldReferenceResolution(of: .username, in: entry) {
        case .resolved(let username):
            copy(username)
        case .needsProtectedValue:
            copySecret(reason: String(localized: "Copy protected field"), using: action, copy: copy) {
                session.resolvingFieldReferencesIncludingProtectedValues($0.username, in: $0)
            }
        }
    }

    /// Same device-owner gate as the detail view's copy button and the macOS
    /// ⇧⌘C command: skipped only inside the authentication grace period or
    /// when the device has no protection.
    func copyPassword(using action: EntrySecretAction, copy: @escaping @MainActor (String) -> Void) {
        let session = session
        copySecret(reason: String(localized: "Copy password"), using: action, copy: copy) {
            session.resolvedPassword(for: $0)
        }
    }

    var canCopyVerificationCode: Bool {
        entry?.totpConfig != nil && session.sessionKey != nil
    }

    /// Not behind the device-owner gate, like the detail's code copy button:
    /// the code expires on its own.
    func copyVerificationCode(copy: @MainActor (String) -> Void) {
        guard let config = session.entry(withID: entryID)?.totpConfig,
              let sessionKey = session.sessionKey else { return }
        copy(TOTPGenerator.generateCode(config: config, sessionKey: sessionKey))
    }

    private func copySecret(
        reason: String,
        using action: EntrySecretAction,
        copy: @escaping @MainActor (String) -> Void,
        value: @escaping @MainActor (KPEntry) -> String
    ) {
        let session = session
        let entryID = entryID
        let isCurrent = EntrySecretAction.currentSession(session)
        guard isCurrent() else { return }
        let disclose: @MainActor () -> Void = {
            guard let currentEntry = session.entry(withID: entryID) else { return }
            copy(value(currentEntry))
        }
        guard session.secretAccess.requiresAuthentication else {
            disclose()
            return
        }
        action.perform(
            authenticate: {
                try await session.secretAccess.authenticate(reason: reason)
            },
            isCurrent: isCurrent,
            disclose: disclose
        )
    }

    // MARK: - Duplicate, restore, move, select

    /// Moving is an edit, so the database has to accept one; and an entry in
    /// the recycle bin comes back through the restore flow, not through a move.
    var canMove: Bool {
        session.isReadOnly == false
            && session.isEntryInRecycleBin(entryID: entryID) == false
    }

    /// Move's gate plus the session key the copy's secrets need.
    var canDuplicate: Bool {
        canMove && session.sessionKey != nil
    }

    /// Built when the item is chosen rather than per render, so the copy is
    /// seeded from the entry as it stands at that moment.
    func makeDuplicateEditor() -> EntryEditViewModel? {
        guard let sessionKey = session.sessionKey,
              let entry = session.entry(withID: entryID),
              let parentGroupID = session.parentGroupID(forEntryID: entryID) else { return nil }

        return EntryEditViewModel(
            duplicating: entry,
            sessionKey: sessionKey,
            into: parentGroupID,
            knownTags: session.tagsInDisplayOrder,
            inheritedTags: session.inheritedTags(forGroupID: parentGroupID),
            typeOptions: session.entryTypeOptions(for: entry)
        )
    }

    var canRestore: Bool {
        session.canRestore(.entry(entryID))
    }

    func restore(chooseDestination: (PendingMove) -> Void) {
        PendingMove.restoreOrChooseDestination(.entry(entryID), viewModel: session, choose: chooseDestination)
    }

    /// Restore already asks where when the original group is gone.
    var canRestoreToGroup: Bool {
        canRestore && session.originalRestoreDestination(for: .entry(entryID)) != nil
    }

    var restoreToGroupMove: PendingMove {
        .restore(.entry(entryID))
    }

    var pendingMove: PendingMove {
        .entry(entryID)
    }

    /// Changing the icon is an edit that Move's gate already covers.
    var canChangeIcon: Bool {
        canMove
    }

    // MARK: - Favorite

    /// A tag edit, so Move's gate covers it.
    var canFavorite: Bool {
        canMove
    }

    var favoriteTitle: String {
        Self.favoriteTitle(isFavorite: entry?.isFavorite == true)
    }

    static func favoriteTitle(isFavorite: Bool) -> String {
        isFavorite ? String(localized: "Remove from Favorites") : String(localized: "Add to Favorites")
    }

    func toggleFavorite() {
        Self.toggleFavorites([entryID], session: session)
    }

    /// Whether every one of `entryIDs` is a favorite, so toggling them removes the tag.
    static func areFavorites(_ entryIDs: Set<UUID>, session: DatabaseViewModel) -> Bool {
        entryIDs.isEmpty == false && entryIDs.allSatisfy { session.entry(withID: $0)?.isFavorite == true }
    }

    /// Several entries become favorites unless all of them already are; then saves.
    static func toggleFavorites(_ entryIDs: Set<UUID>, session: DatabaseViewModel) {
        do {
            guard try session.setFavorite(areFavorites(entryIDs, session: session) == false, entryIDs: entryIDs) else { return }
            Task { await session.saveHandlingError() }
        } catch {
            session.presentSaveError(error)
        }
    }

    // MARK: - Password report

    /// Whether every one of `entryIDs` is left out of the report, so toggling them takes them back in.
    static func areExcludedFromReports(_ entryIDs: Set<UUID>, session: DatabaseViewModel) -> Bool {
        entryIDs.isEmpty == false && entryIDs.allSatisfy { session.entry(withID: $0)?.isExcludedFromReports == true }
    }

    static func reportExclusionTitle(isExcluded: Bool) -> String {
        isExcluded ? String(localized: "Include in Password Report") : String(localized: "Exclude from Password Report")
    }

    static func toggleReportExclusion(_ entryIDs: Set<UUID>, session: DatabaseViewModel) {
        do {
            let isExcluded = areExcludedFromReports(entryIDs, session: session)
            guard try session.setExcludedFromReports(isExcluded == false, entryIDs: entryIDs) else { return }
            Task { await session.saveHandlingError() }
        } catch {
            session.presentSaveError(error)
        }
    }

    // MARK: - Type

    static let typeIdentifier = "entry-row.type-context"

    /// An edit like a favorite; a type's definition has no type of its own.
    var canSetType: Bool {
        canMove && session.isEntryTypeDefinition(entryID) == false
    }

    /// Nil clears the type. Several entries change at once; then saves.
    static func setType(_ type: EntryType?, entryIDs: Set<UUID>, session: DatabaseViewModel) {
        do {
            guard try session.setEntryType(type, entryIDs: entryIDs) else { return }
            Task { await session.saveHandlingError() }
        } catch {
            session.presentSaveError(error)
        }
    }

    /// Whether every one of `entryIDs` has this type; nil is Login.
    static func haveType(_ type: EntryType?, entryIDs: Set<UUID>, session: DatabaseViewModel) -> Bool {
        entryIDs.isEmpty == false && entryIDs.allSatisfy { session.entryTypeID(ofEntry: $0) == type?.id }
    }

    /// Moving is what a selection is for.
    var canSelect: Bool {
        canMove
    }

    func beginSelection() {
        session.workspace.beginEntrySelection(with: entryID)
    }

    // MARK: - Delete

    var canDelete: Bool {
        session.isReadOnly == false
    }

    /// Inside the Recycle Bin a delete cannot be undone.
    var deletesPermanently: Bool {
        session.isEntryInRecycleBin(entryID: entryID)
    }

    var deleteTitle: String {
        deletesPermanently ? String(localized: "Delete Permanently") : String(localized: "Delete")
    }

    var deleteAccessibilityIdentifier: String {
        deletesPermanently ? Self.deletePermanentlyIdentifier : Self.deleteIdentifier
    }

    var pendingDeletion: PendingDeletion {
        .entry(PendingEntryDeletion(entryID: entryID, sendToRecycleBin: deletesPermanently == false))
    }
}
