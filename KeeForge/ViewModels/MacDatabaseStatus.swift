#if os(macOS)
import Foundation

/// AutoFill uploads waiting for one database. The database list owns the
/// markers and the push, so a window reads and pushes them through this.
struct MacPendingUploads {
    struct Counts: Equatable {
        var waiting = 0
        var conflicts = 0
    }

    var counts: @MainActor (UUID) -> Counts
    /// What went wrong, for the window that asked to show.
    var push: @MainActor (UUID) async -> PendingUploadAlert?
    /// Drops the conflicted uploads after a timestamped backup, as the database list's discard does.
    var discardConflicts: @MainActor (UUID) async -> Void = { _ in }

    static let none = MacPendingUploads(counts: { _ in Counts() }, push: { _ in nil })

    @MainActor
    static func list(_ listViewModel: DatabaseListViewModel) -> MacPendingUploads {
        MacPendingUploads(
            counts: { databaseID in
                guard let reference = listViewModel.databases.first(where: { $0.id == databaseID }) else { return .init() }
                let status = listViewModel.status(for: reference)
                let conflicts = status.pendingUploadConflictCount
                return .init(waiting: max(status.pendingUploadCount - conflicts, 0), conflicts: conflicts)
            },
            push: { databaseID in
                guard let reference = listViewModel.databases.first(where: { $0.id == databaseID }) else { return nil }
                return await listViewModel.pushPendingChanges(for: reference, presentsAlert: false)
            },
            // The list's reload reconciles the open session's conflict flag.
            discardConflicts: { databaseID in
                guard let reference = listViewModel.databases.first(where: { $0.id == databaseID }) else { return }
                await listViewModel.discardConflictedPendingUploads(for: reference)
            }
        )
    }
}

/// What a Mac database window says about its database: the sidebar status
/// card (and the detail toolbar's status while the sidebar is hidden), and the
/// notices above the entry list. It never carries a secret.
struct MacDatabaseStatus: Equatable {
    /// The dot before the status line. A local database in its normal state has none.
    enum Dot: Equatable {
        case synced
        case neutral
        case warning
    }

    enum Action: Equatable {
        case retrySave
        case resolveConflict
        case reconnect(provider: String)
        case pushPendingUploads

        var title: String {
            switch self {
            case .retrySave: String(localized: "Retry Save")
            case .resolveConflict: String(localized: "Resolve…")
            case .reconnect(let provider): String(localized: "Reconnect \(provider)")
            case .pushPendingUploads: String(localized: "Push Pending Changes")
            }
        }

        var accessibilityIdentifier: String {
            switch self {
            case .retrySave: "database.unsaved-indicator"
            case .resolveConflict: "save-conflict.resolve"
            case .reconnect: "sidebar.status-card.reconnect"
            case .pushPendingUploads: "sidebar.status-card.push-pending"
            }
        }
    }

    /// The storage, then the state; the state is emphasized when it is a warning.
    struct Line: Equatable {
        var storage: String?
        var state: String?
        var dot: Dot?

        var text: String {
            [storage, state].compactMap(\.self).joined(separator: MacDatabaseStatus.separator)
        }

        /// The detail toolbar has room for the state alone.
        var shortText: String {
            state ?? text
        }
    }

    struct Notice: Equatable, Identifiable {
        enum Kind: String {
            case changedKey
            case reconnect
            case uploadConflict
            case cloud
            case syncResult
            case hardwareKey
        }

        enum Action: Equatable {
            case reconnect(provider: String)
            case mergePendingUploads
            case dismissSyncResult
            case openChangedFile
            case cancelHardwareKeyRequest

            var title: String {
                switch self {
                case .reconnect(let provider): String(localized: "Reconnect \(provider)")
                case .mergePendingUploads: String(localized: "Merge Changes")
                case .dismissSyncResult: String(localized: "Dismiss")
                case .openChangedFile: String(localized: "Open with YubiKey")
                case .cancelHardwareKeyRequest: String(localized: "Cancel")
                }
            }
        }

        let kind: Kind
        let text: String
        var action: Action?
        var isWarning = false
        var isActionEnabled = true

        var id: Kind { kind }

        var accessibilityIdentifier: String {
            switch kind {
            case .changedKey: "changed-key-notice"
            case .reconnect: "cloud-reauth-banner"
            case .uploadConflict: "pending-upload-banner"
            case .cloud: "cloud-sync-notice"
            case .syncResult: "cloud-sync-result-notice"
            case .hardwareKey: "hardware-key-notice"
            }
        }

        var actionAccessibilityIdentifier: String {
            switch kind {
            case .changedKey: "changed-key-notice.action"
            case .reconnect: "cloud-reauth-banner.reconnect"
            case .uploadConflict: "pending-upload-banner.merge"
            case .cloud: "cloud-sync-notice.action"
            case .syncResult: "cloud-sync-result-notice.dismiss"
            case .hardwareKey: "hardware-key-notice.action"
            }
        }
    }

    /// The session facts the card and notices read.
    struct State: Equatable {
        enum Storage: Equatable {
            case local(filename: String)
            case cloud(provider: String)
        }

        /// How the open (or the last Sync Now) fell back to the cached copy.
        enum CachedCopy: Equatable {
            case offline
            /// No saved sign-in, or the provider refused it.
            case disconnected
            case failed(String)
        }

        enum SyncResult: Equatable {
            case failed
            case waits(String)
        }

        var name = ""
        var storage = Storage.local(filename: "")
        var isReadOnly = false
        var isSaving = false
        var isDirty = false
        var hasSaveConflict = false
        var needsReconnect = false
        var isReconnectInFlight = false
        var hasPendingUploadConflict = false
        var isDiscardingPendingUpload = false
        var pendingUploads = MacPendingUploads.Counts()
        var isSyncing = false
        var cachedCopy: CachedCopy?
        var isRefreshPending = false
        var syncResult: SyncResult?
        var lastSyncedAt: Date?
        var localFileNeedsUnlock = false
        var canSyncNow = false
        var canLock = false
        var canShowSettings = false
        /// What to do for the YubiKey the open session waits for.
        var hardwareKeyPrompt: String?
        var changedFileAwaitsHardwareKey = false
        var changedFileFailure: String?

        /// The session's flag or the list's live count, whichever learned of the conflict first.
        var hasUploadConflict: Bool {
            hasPendingUploadConflict || (pendingUploads.conflicts > 0 && isReadOnly == false)
        }

        init() {}

        @MainActor
        init(session: DatabaseViewModel, presentation: MacWorkspacePresentation) {
            _ = presentation.statusClockTick
            let reference = session.databaseReference
            name = session.databaseDisplayName
            if reference.isCloudBacked {
                storage = .cloud(provider: reference.cloudProviderKind?.displayName ?? String(localized: "cloud"))
                pendingUploads = presentation.pendingUploads.counts(reference.id)
                isSyncing = session.isSyncingCloud
                cachedCopy = session.cloudSyncBannerText.map { text in
                    if session.cloudSyncNeedsReconnect { return .disconnected }
                    return text == CloudSyncResolution.offlineCachedBannerMessage ? .offline : .failed(text)
                }
                isRefreshPending = session.isCloudRefreshPending
                syncResult = switch session.cloudSyncOutcome {
                case .failed: .failed
                case let outcome? where outcome == .updateWaitsForSave || outcome == .updateWaitsForUnlock:
                    .waits(outcome.message)
                default: nil
                }
                lastSyncedAt = reference.cloudSyncMetadata?.lastSyncedAt
            } else {
                storage = .local(filename: session.databaseFilename)
                localFileNeedsUnlock = session.localFileNeedsUnlock
            }
            isReadOnly = session.isReadOnly
            hardwareKeyPrompt = session.isAwaitingHardwareKeyWhileOpen ? HardwareKeyService.prompt(for: .usb) : nil
            changedFileAwaitsHardwareKey = session.changedFileAwaitsHardwareKey
            changedFileFailure = session.changedFileFailure
            isSaving = session.isSaving
            isDirty = session.isDirty
            hasSaveConflict = session.saveConflict != nil
            // WebDAV and FTP report a changed password as notAuthenticated, never writeScopeRequired.
            needsReconnect = session.saveError == .writeScopeRequired || session.saveError == .notAuthenticated
            isReconnectInFlight = presentation.isCloudReconnectInFlight
            hasPendingUploadConflict = session.hasPendingUploadConflict
            isDiscardingPendingUpload = presentation.isDiscardingPendingUpload
            let commands = MacWorkspaceCommands(session: session, presentation: presentation)
            canSyncNow = commands.canSyncNow
            canShowSettings = commands.canShowDatabaseSettings
            canLock = DatabaseCommands(session: session).canLock
        }
    }

    static let separator = " · "

    let name: String
    let isReadOnly: Bool
    let line: Line
    let action: Action?
    let isActionEnabled: Bool
    /// A database on this Mac has nothing to sync, so it has no Sync Now.
    let offersSyncNow: Bool
    let canSyncNow: Bool
    let canLock: Bool
    let canShowSettings: Bool
    let notices: [Notice]

    init(_ state: State, now: Date = .now) {
        name = state.name
        isReadOnly = state.isReadOnly
        let (line, action) = Self.line(for: state, now: now)
        self.line = line
        self.action = action
        if case .reconnect = action {
            isActionEnabled = state.isReconnectInFlight == false
        } else if action == .pushPendingUploads {
            isActionEnabled = state.isDiscardingPendingUpload == false
        } else {
            isActionEnabled = action != nil
        }
        if case .cloud = state.storage { offersSyncNow = true } else { offersSyncNow = false }
        canSyncNow = state.canSyncNow && state.isSaving == false
        canLock = state.canLock && state.isSaving == false
        canShowSettings = state.canShowSettings && state.isSaving == false
        notices = Self.notices(for: state)
    }

    @MainActor
    static func make(session: DatabaseViewModel, presentation: MacWorkspacePresentation, now: Date = .now) -> MacDatabaseStatus {
        MacDatabaseStatus(State(session: session, presentation: presentation), now: now)
    }

    // MARK: - Rules

    private static func line(for state: State, now: Date) -> (Line, Action?) {
        let storage: String
        var provider: String?
        switch state.storage {
        case .local(let filename): storage = filename
        case .cloud(let name):
            storage = name
            provider = name
        }
        func warning(_ text: String, prefixed: Bool = true) -> Line {
            Line(storage: prefixed ? storage : nil, state: text, dot: .warning)
        }

        if state.isSaving {
            return (Line(storage: storage, state: String(localized: "Saving…"), dot: .neutral), nil)
        }
        if state.hasSaveConflict {
            return (warning(String(localized: "Save conflict")), .resolveConflict)
        }
        if state.needsReconnect, let provider {
            return (warning(String(localized: "Reconnect needed")), .reconnect(provider: provider))
        }
        if state.isDirty {
            return (warning(String(localized: "Changes not saved"), prefixed: false), .retrySave)
        }
        guard provider != nil else {
            return (Line(storage: storage, state: String(localized: "On This Mac")), nil)
        }
        if state.hasUploadConflict {
            let count = max(state.pendingUploads.conflicts, 1)
            return (warning(String(localized: "\(count) pending upload conflicts")), nil)
        }
        if state.pendingUploads.waiting > 0 {
            let count = state.pendingUploads.waiting
            return (warning(String(localized: "\(count) changes waiting to upload")), .pushPendingUploads)
        }
        if state.isSyncing {
            return (Line(storage: storage, state: String(localized: "Syncing…"), dot: .neutral), nil)
        }
        let synced = state.lastSyncedAt.map { syncedText(at: $0, now: now) }
        switch state.cachedCopy {
        case .offline:
            let text = [String(localized: "Offline"), synced].compactMap(\.self).joined(separator: separator)
            return (Line(storage: storage, state: text, dot: .neutral), nil)
        case .disconnected:
            return (warning(String(localized: "Reconnect needed")), .reconnect(provider: storage))
        case .failed:
            return (warning(String(localized: "Sync failed")), nil)
        case nil:
            break
        }
        if state.syncResult == .failed {
            return (warning(String(localized: "Sync failed")), nil)
        }
        guard let synced else { return (Line(storage: storage, dot: .neutral), nil) }
        return (Line(storage: storage, state: synced, dot: state.isRefreshPending ? .neutral : .synced), nil)
    }

    static func syncedText(at date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return String(localized: "Synced just now") }
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        let relative = formatter.localizedString(for: date, relativeTo: now)
        return String(localized: "Synced \(relative)")
    }

    private static func notices(for state: State) -> [Notice] {
        var notices: [Notice] = []
        if let prompt = state.hardwareKeyPrompt {
            notices.append(Notice(kind: .hardwareKey, text: prompt, action: .cancelHardwareKeyRequest))
        } else if state.changedFileAwaitsHardwareKey, state.isDirty == false, state.isSaving == false, state.hasSaveConflict == false {
            notices.append(Notice(kind: .hardwareKey, text: state.changedFileFailure ?? String(
                localized: "Another program changed this database. Opening the new version needs your YubiKey."
            ), action: .openChangedFile, isWarning: true))
        }
        guard case .cloud(let provider) = state.storage else {
            if state.localFileNeedsUnlock {
                notices.append(Notice(kind: .changedKey, text: String(
                    localized: "Another program saved this database with a different master key. You still see the version from before. Lock the database and unlock it with the new key to see the current one."
                ), isWarning: true))
            }
            return notices
        }
        if state.needsReconnect {
            notices.append(Notice(kind: .reconnect, text: String(localized: "Reconnect \(provider) to save changes."),
                                  action: .reconnect(provider: provider), isWarning: true,
                                  isActionEnabled: state.isReconnectInFlight == false))
        }
        if state.hasUploadConflict, state.isSaving == false {
            notices.append(Notice(kind: .uploadConflict, text: String(
                localized: "A pending change couldn’t be uploaded, or KeeForge couldn’t confirm that it was. Merge it into this database to upload it."
            ), action: .mergePendingUploads, isWarning: true, isActionEnabled: state.isDiscardingPendingUpload == false))
        }
        switch state.cachedCopy {
        case .offline:
            notices.append(Notice(kind: .cloud, text: CloudSyncResolution.offlineCachedBannerMessage))
        case .disconnected:
            // The save-error notice above already offers Reconnect.
            notices.append(Notice(kind: .cloud, text: CloudSyncResolution.disconnectedCachedBannerMessage,
                                  action: state.needsReconnect ? nil : .reconnect(provider: provider), isWarning: true,
                                  isActionEnabled: state.isReconnectInFlight == false))
        case .failed(let text):
            notices.append(Notice(kind: .cloud, text: text, isWarning: true))
        case nil:
            if state.isRefreshPending {
                notices.append(Notice(kind: .cloud, text: String(localized: "Opened without checking \(provider) for changes.")))
            }
        }
        if case .waits(let text) = state.syncResult {
            notices.append(Notice(kind: .syncResult, text: text, action: .dismissSyncResult))
        }
        return notices
    }
}
#endif
