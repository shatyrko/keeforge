import Foundation
import KDBXKit

/// State for the Import Passwords screen (`../Views/DatabaseList/PasswordImportView.swift`).
/// Adding and saving the entries lives in `DatabaseViewModel.importEntries`,
/// injected as a closure so this model tests without an unlocked session.
@MainActor @Observable
final class PasswordImportViewModel {
    typealias ImportOperation = @MainActor (
        _ batch: EntryImportBatch,
        _ groupID: UUID
    ) async throws -> DatabaseViewModel.PasswordImportOutcome
    typealias FileLoader = @Sendable (URL) async throws -> PasswordImportPreview

    struct Summary: Equatable {
        let importedCount: Int
        let skippedCount: Int
        let outcome: DatabaseViewModel.PasswordImportOutcome
    }

    private(set) var preview: PasswordImportPreview?
    private(set) var fileName: String?
    private(set) var likelyDuplicateRows: Set<Int> = []
    private(set) var summary: Summary?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    private(set) var isImporting = false
    var skipsLikelyDuplicates = true
    /// Items the other app had in its trash go into a group of their own.
    var includesTrashedItems = false
    var includesAttachments = true
    var destinationGroupID: UUID

    private let duplicateCandidates: @MainActor () -> [PasswordImport.LoginIdentity]
    private let importOperation: ImportOperation
    private let fileLoader: FileLoader
    private var loadID = 0

    init(
        destinationGroupID: UUID,
        duplicateCandidates: @escaping @MainActor () -> [PasswordImport.LoginIdentity],
        importOperation: @escaping ImportOperation,
        fileLoader: @escaping FileLoader = PasswordImportViewModel.loadApplePasswordsExport
    ) {
        self.destinationGroupID = destinationGroupID
        self.duplicateCandidates = duplicateCandidates
        self.importOperation = importOperation
        self.fileLoader = fileLoader
    }

    var itemsToImport: [PasswordImportPreview.Item] {
        guard let preview else { return [] }
        return preview.items.filter { item in
            (includesTrashedItems || item.isTrashed == false)
                && (skipsLikelyDuplicates == false || likelyDuplicateRows.contains(item.row) == false)
        }
    }

    var trashedItemCount: Int {
        preview?.items.count(where: \.isTrashed) ?? 0
    }

    var likelyDuplicateTitles: [String] {
        preview?.items.filter { likelyDuplicateRows.contains($0.row) }.map(\.draft.title) ?? []
    }

    private func batch(of items: [PasswordImportPreview.Item], groups: [EntryImportBatch.Group]) -> EntryImportBatch {
        EntryImportBatch(entries: items.map { item in
            var draft = item.draft
            if includesAttachments == false { draft.attachments = nil }
            return EntryImportBatch.Entry(
                draft: draft,
                groupPath: (item.isTrashed ? [String(localized: "Trash")] : []) + item.groupPath,
                creationTime: item.creationTime,
                modificationTime: item.modificationTime
            )
        }, groups: groups)
    }

    var canImport: Bool {
        isLoading == false && isImporting == false && summary == nil && itemsToImport.isEmpty == false
    }

    func loadFile(at url: URL) async {
        discardPreview()
        let currentLoadID = loadID
        summary = nil
        errorMessage = nil
        isLoading = true
        defer {
            if currentLoadID == loadID {
                isLoading = false
            }
        }

        do {
            let loaded = try await fileLoader(url)
            // A newer pick, or leaving the screen, supersedes this read.
            guard currentLoadID == loadID else { return }
            preview = loaded
            fileName = url.lastPathComponent
            likelyDuplicateRows = loaded.likelyDuplicateRows(existing: duplicateCandidates())
            skipsLikelyDuplicates = true
            includesTrashedItems = false
            includesAttachments = true
        } catch {
            guard currentLoadID == loadID else { return }
            errorMessage = Self.message(for: error)
        }
    }

    /// Reads the rows of a CSV file again after the user changed what its columns are.
    func updateTable(_ change: (inout CSVImportTable) -> Void) async {
        guard isImporting == false, var table = preview?.table else { return }
        change(&table)
        guard table != preview?.table else { return }
        preview?.table = table
        loadID += 1
        let currentLoadID = loadID
        isLoading = true
        let updated = await Task.detached(priority: .userInitiated) { [table] in
            try? CSVTableImporter.preview(of: table)
        }.value
        guard currentLoadID == loadID else { return }
        isLoading = false
        guard let updated else { return }
        preview = updated
        likelyDuplicateRows = updated.likelyDuplicateRows(existing: duplicateCandidates())
    }

    func performImport() async {
        guard canImport, let preview else { return }
        let items = itemsToImport
        let skippedCount = preview.skippedRows.count + preview.items.count - items.count

        isImporting = true
        errorMessage = nil
        defer { isImporting = false }

        do {
            let outcome = try await importOperation(batch(of: items, groups: preview.groups), destinationGroupID)
            summary = Summary(importedCount: items.count, skippedCount: skippedCount, outcome: outcome)
            discardPreview()
        } catch {
            errorMessage = Self.message(for: error)
        }
    }

    /// Drops every plaintext value read from the export file. The screen calls
    /// it when it goes away and when the database locks.
    func discardPreview() {
        loadID += 1
        isLoading = false
        preview = nil
        fileName = nil
        likelyDuplicateRows = []
    }

    func clearError() {
        errorMessage = nil
    }

    private static func message(for error: Error) -> String {
        switch error {
        case let error as PasswordImportError:
            return error.localizedDescription
        case DatabaseViewModel.PasswordImportFailure.destinationUnavailable:
            return String(localized: "The selected group no longer exists. Choose another group.")
        case DatabaseViewModel.PasswordImportFailure.saveInProgress:
            return String(localized: "KeeForge is still saving this database. Try again in a moment.")
        case DatabaseViewModel.PasswordImportFailure.databaseChanged:
            return String(localized: "This database changed while the entries were being prepared. Import again to add them.")
        case DatabaseViewModel.PasswordImportFailure.sessionUnavailable:
            return String(localized: "Unlock the database to import passwords.")
        default:
            return error.localizedDescription
        }
    }

    /// Reads the picked file in place — no copy is made — and parses it off
    /// the main actor.
    nonisolated static func loadApplePasswordsExport(from url: URL) async throws -> PasswordImportPreview {
        try await Task.detached(priority: .userInitiated) {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer {
                if hasSecurityScope {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= PasswordImport.maximumFileSize else {
                throw PasswordImportError.fileTooLarge
            }
            var data = try CoordinatedFileReader.readData(from: url)
            defer { SecureWipe.wipe(&data) }
            return try ApplePasswordsCSVImporter.preview(from: data)
        }.value
    }
}

extension PasswordImportPreview.SkipReason {
    /// The skipped-row line both import screens show.
    var title: String {
        switch self {
        case .columnCountMismatch:
            String(localized: "Wrong number of values")
        case .malformedQuoting:
            String(localized: "Damaged quotation marks")
        case .noLoginData:
            String(localized: "No login data")
        case .fieldReference:
            String(localized: "Contains a placeholder such as {REF:…}")
        }
    }
}

extension PasswordImportSource {
    /// A product name, or the kind of file.
    var title: String {
        switch self {
        case .applePasswords: String(localized: "Apple Passwords")
        case .protonPass: "Proton Pass"
        case .protonPassCSV: "Proton Pass (CSV)"
        case .bitwarden: "Bitwarden"
        case .onePassword: "1Password"
        case .csv: String(localized: "CSV File")
        }
    }
}

extension PasswordImportNotice.Kind {
    var message: String {
        switch self {
        case .incompleteProtonCSV:
            String(localized: "Proton Pass leaves passkeys, attached files and extra fields out of its CSV file. To move those too, export in the ZIP format and choose that file instead.")
        case .itemsWithoutContent:
            String(localized: "The CSV file holds only the name and note of these items:")
        case .sharedVaultsMissing:
            String(localized: "Proton Pass exports only the vaults you own. Items in vaults others share with you are not in this file.")
        case .aliases:
            String(localized: "Email aliases become entries with the alias address. The aliases themselves stay in your Proton account and stop working if you close it:")
        case .passkeysUnusable:
            String(localized: "KeeForge can't sign in with the passkeys of these items. Their data is kept in protected fields. Keep them in the other app, or create new ones:")
        case .passkeysWithExtraData:
            String(localized: "The passkeys of these items come with a signature counter or an encryption secret that KeeForge does not use. Signing in should work, but a site that relies on them may refuse the passkey. The data is kept in a protected field:")
        case .additionalPasskeys:
            String(localized: "An entry holds one passkey, so each further passkey of these items becomes an entry of its own:")
        case .filesMissing:
            String(localized: "These attached files are not in the export. A JSON or CSV file never contains them; choose the ZIP format, with files included:")
        case .filesAssignedByName:
            String(localized: "Several items have the same name, and the export doesn't say which one these files belong to. They go to the first:")
        case .filesUnused:
            String(localized: "These files in the export belong to no item or can't be read, and are not imported:")
        case .websiteRules:
            String(localized: "These items limit where a website address is filled. KeeForge has no such rules: addresses fill on their whole site, and patterns and excluded addresses are kept as fields:")
        case .unknownItemTypes:
            String(localized: "KeeForge doesn't know the type of these items. Their values are kept in protected fields:")
        case .reprompt:
            String(localized: "The other app asks for the master password before showing these items. That setting is not imported:")
        case .charactersRemoved:
            String(localized: "Invisible control characters that a KeePass file can't hold were removed from these items:")
        case .columnsIgnored:
            String(localized: "These columns are not imported:")
        }
    }
}

extension CSVColumnRole {
    var title: String {
        switch self {
        case .ignored: String(localized: "Do Not Import")
        case .title: String(localized: "Title")
        case .username: String(localized: "Username")
        case .password: String(localized: "Password")
        case .website: String(localized: "Website")
        case .notes: String(localized: "Notes")
        case .verificationCode: String(localized: "Verification Code")
        case .group: String(localized: "Group")
        case .tags: String(localized: "Tags")
        case .favorite: String(localized: "Favorite")
        case .created: String(localized: "Created")
        case .modified: String(localized: "Modified")
        case .customField: String(localized: "Custom Field")
        case .protectedCustomField: String(localized: "Protected Custom Field")
        }
    }
}
