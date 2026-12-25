import AppKit
import SwiftUI

@MainActor
final class MacPasswordImportSheet: NSObject {
    let model: PasswordImportViewModel
    let session: DatabaseViewModel
    let panels: MacFilePanels
    private let presentation: MacWorkspacePresentation
    private let source = MacPasswordImportSource()
    private let observation = MacObservation()
    private var picker: MacFormSheetController?
    private var ended = false
    private let cycle: Int
    private(set) lazy var shell = makeShell()

    init(session: DatabaseViewModel, presentation: MacWorkspacePresentation,
         panels: MacFilePanels = MacFilePanels(),
         fileLoader: @escaping PasswordImportViewModel.FileLoader = PasswordImportFile.load) {
        self.session = session
        self.presentation = presentation
        self.panels = panels
        cycle = session.lockCycleID
        let destination = session.groupDestinationOptions(currentGroupID: nil).first { $0.id == session.workspace.selectedGroupID }?.id
        model = PasswordImportViewModel(
            destinationGroupID: destination ?? session.workspaceRootGroupID ?? UUID(),
            duplicateCandidates: { [weak session] in session?.importDuplicateCandidates ?? [] },
            importOperation: { [weak session] batch, group in
                guard let session, MacWorkspaceCommands(session: session, presentation: presentation).canRunPasswordImport else {
                    throw DatabaseViewModel.PasswordImportFailure.sessionUnavailable
                }
                return try await session.importEntries(batch, into: group)
            }, fileLoader: fileLoader)
        super.init()
        observation.start(reading: { [weak self] in
            guard let self else { return }
            _ = model.canImport
            _ = model.summary
            _ = model.isLoading
            _ = model.isImporting
            _ = session.isReadOnly
            _ = canImportIntoSession
        }, onChange: { [weak self] _ in self?.update() })
        update()
    }

    private func makeShell() -> MacFormSheetController {
        let host = NSHostingController(rootView: MacPasswordImportForm(model: model, session: session, presentation: presentation, source: source,
            choose: { [weak self] in self?.chooseFile() }, selectGroup: { [weak self] in self?.selectGroup() }))
        host.sizingOptions = []
        let shell = MacFormSheetController(title: String(localized: "Import Passwords"), content: host,
            size: NSSize(width: 640, height: 620), defaultTitle: String(localized: "Import"))
        shell.window?.setAccessibilityIdentifier("password-import.sheet")
        shell.cancelButton.setAccessibilityIdentifier("password-import.cancel")
        shell.cancellationScope.register { [weak self] in self?.discard() }
        shell.defaultButton.target = self
        shell.defaultButton.action = #selector(confirm)
        shell.defaultButton.setAccessibilityIdentifier("password-import.import")
        return shell
    }

    private var isCurrent: Bool { !ended && session.state == .unlocked && session.lockCycleID == cycle }

    private var canImportIntoSession: Bool {
        isCurrent && MacWorkspaceCommands(session: session, presentation: presentation).canRunPasswordImport
    }

    private func update() {
        guard isCurrent else { discard(); return }
        shell.canConfirm = model.summary != nil || (model.canImport && canImportIntoSession)
        shell.setBusy(model.isLoading || model.isImporting,
            label: model.isImporting ? String(localized: "Importing Passwords") : String(localized: "Reading File"))
        if model.summary != nil {
            shell.setTitle(String(localized: "Import Finished"))
            shell.window?.setContentSize(NSSize(width: 400, height: 260))
            shell.defaultButton.title = String(localized: "Done")
            shell.defaultButton.setAccessibilityIdentifier("password-import.done")
            shell.cancelButton.isHidden = true
        }
    }

    @objc func confirm() {
        guard isCurrent else { return }
        if model.summary != nil { shell.end(); return }
        guard model.canImport, canImportIntoSession else { return }
        Task { [weak self] in
            guard let self, isCurrent else { return }
            await model.performImport()
            guard isCurrent else { model.discardPreview(); return }
            update()
        }
    }

    func chooseFile() {
        guard canImportIntoSession else { return }
        panels.window = shell.window
        Task { [weak self] in
            guard let self, let url = await panels.chooseImportFile(), canImportIntoSession else { return }
            source.name = url.lastPathComponent
            await model.loadFile(at: url)
            if !isCurrent { model.discardPreview() }
        }
    }

    private func selectGroup() {
        guard isCurrent, picker == nil, let window = shell.window else { return }
        let groupModel = MacGroupPickerModel(purpose: .importDestination, database: session, current: model.destinationGroupID)
        let body = MacGroupPickerSheet(model: groupModel)
        let child = MacFormSheetController(title: groupModel.title, content: body, size: NSSize(width: 500, height: 460), defaultTitle: groupModel.confirmTitle)
        child.canConfirm = groupModel.canConfirm
        body.onSelectionChange = { [weak child] in child?.canConfirm = groupModel.canConfirm }
        body.onDoubleClick = { [weak child] in child?.performDefault() }
        picker = child
        child.begin(on: window) { [weak self] confirmed in
            guard let self else { return }
            if confirmed, isCurrent, groupModel.canConfirm, let id = groupModel.selection { model.destinationGroupID = id }
            picker = nil
        }
    }

    func discard() {
        guard !ended else { return }
        ended = true
        observation.cancel()
        panels.cancel()
        picker?.end()
        picker = nil
        model.discardPreview()
        source.name = nil
    }
}

@MainActor @Observable
private final class MacPasswordImportSource {
    var name: String?
}

private struct MacPasswordImportForm: View {
    @Bindable var model: PasswordImportViewModel
    let session: DatabaseViewModel
    let presentation: MacWorkspacePresentation
    let source: MacPasswordImportSource
    let choose: () -> Void
    let selectGroup: () -> Void

    var body: some View {
        ScrollView {
            if let summary = model.summary {
                MacImportFinishedSheet(summary: summary)
            } else {
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("password-import.error")
                }
                Form {
                    LabeledContent("Export File:") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                if let name = source.name { Label(name, systemImage: "doc") }
                                Button(action: choose) {
                                    if source.name == nil { Text("Choose Export File…") } else { Text("Choose Another File…") }
                                }.accessibilityIdentifier("password-import.choose-file")
                            }
                            caption("Choose an export from Proton Pass (ZIP or JSON), Bitwarden (JSON or ZIP), 1Password (1PUX) or Apple Passwords, or a CSV file from any other app. Export without encryption. The export file is readable by anyone: delete it once you have checked the imported entries.")
                        }
                    }
                    if let preview = model.preview {
                        LabeledContent("Exported From:") { Text(verbatim: preview.source.title).accessibilityIdentifier("password-import.source") }
                        if let table = preview.table { MacImportColumnsSection(model: model, table: table) }
                        Divider()
                        LabeledContent("Entries to Import:") { Text(model.itemsToImport.count, format: .number).accessibilityIdentifier("password-import.import-count") }
                        LabeledContent("With Verification Codes:") { Text(preview.verificationCodeCount, format: .number) }
                        LabeledContent("Unsupported Verification Codes:") {
                            VStack(alignment: .leading) {
                                Text(preview.unsupportedVerificationCodeCount, format: .number)
                                if preview.unsupportedVerificationCodeCount > 0 { caption(preview.source == .applePasswords
                                    ? "KeeForge generates only time-based verification codes. Other code setups are kept in a protected field named OTPAuth."
                                    : "KeeForge generates only time-based verification codes. Other code setups are kept in protected fields.") }
                            }
                        }
                        if preview.attachmentCount > 0 {
                            LabeledContent("Attached Files:") {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(preview.attachmentCount, format: .number).accessibilityIdentifier("password-import.attachment-count")
                                    Toggle("Import Attached Files", isOn: $model.includesAttachments).accessibilityIdentifier("password-import.attachments-toggle")
                                }
                            }
                        }
                        if model.trashedItemCount > 0 {
                            LabeledContent("In the Trash:") {
                                VStack(alignment: .leading, spacing: 5) {
                                    Text(model.trashedItemCount, format: .number).accessibilityIdentifier("password-import.trashed-count")
                                    Toggle("Import Items From the Trash", isOn: $model.includesTrashedItems).accessibilityIdentifier("password-import.trash-toggle")
                                    caption("The other app had already deleted these items. If you import them, they go into a group named Trash.")
                                }
                            }
                        }
                        LabeledContent("Can't Be Imported:") {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(preview.skippedRows.count, format: .number).accessibilityIdentifier("password-import.skipped-count")
                                ForEach(preview.skippedRows, id: \.row) { row in
                                    HStack {
                                        if preview.source.isSpreadsheet { Text("Row \(row.row)") } else { Text(verbatim: row.title ?? "") }
                                        Text(verbatim: "·")
                                        Text(row.reason.title)
                                    }.font(.caption).accessibilityIdentifier("password-import.skipped-row")
                                }
                                if !preview.skippedRows.isEmpty, preview.source.isSpreadsheet { caption("Row numbers count the header as row 1, as a spreadsheet app shows them.") }
                            }
                        }
                        if !preview.notices.isEmpty {
                            Divider()
                            LabeledContent("Good to Know:") {
                                VStack(alignment: .leading, spacing: 10) {
                                    ForEach(preview.notices, id: \.kind) { notice in
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(notice.kind.message).fixedSize(horizontal: false, vertical: true)
                                            MacImportNameList(names: notice.names)
                                        }.font(.caption).accessibilityElement(children: .combine).accessibilityIdentifier("password-import.notice")
                                    }
                                }
                            }
                        }
                        Divider()
                        LabeledContent("Likely Duplicates:") {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(model.likelyDuplicateRows.count, format: .number).accessibilityIdentifier("password-import.duplicate-count")
                                Toggle("Skip Likely Duplicates", isOn: $model.skipsLikelyDuplicates).accessibilityIdentifier("password-import.skip-duplicates-toggle")
                                caption(preview.source.isSpreadsheet
                                    ? "These rows have the same website and user name as an entry already in this database, or as an earlier row of the file."
                                    : "These items have the same website and user name as an entry already in this database, or repeat an earlier item exactly.")
                                MacImportNameList(names: model.likelyDuplicateTitles).font(.caption)
                            }
                        }
                        Divider()
                        LabeledContent("Import Into:") {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Label(session.group(withID: model.destinationGroupID)?.name ?? "", systemImage: "folder")
                                    Button("Select Group…", action: selectGroup).accessibilityIdentifier("password-import.destination")
                                }
                                caption(!preview.items.contains { !$0.groupPath.isEmpty }
                                    ? "Imported passwords are added as new entries. Existing entries are not changed."
                                    : "Imported passwords are added as new entries. Existing entries are not changed. Vaults and folders become groups inside this one.")
                            }
                        }
                    }
                }.formStyle(.columns)
            }
        }
        .disabled(model.isLoading || model.isImporting ||
                  (model.summary == nil && !MacWorkspaceCommands(session: session, presentation: presentation).canRunPasswordImport))
    }

    private func caption(_ text: LocalizedStringKey) -> some View { Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
}

/// The first names of a list, and the rest on request.
private struct MacImportNameList: View {
    let names: [String]
    @State private var showsAll = false
    private let shortCount = 5

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array((showsAll ? names : Array(names.prefix(shortCount))).enumerated()), id: \.offset) { _, name in
                Text(verbatim: "• " + (name.isEmpty ? "–" : name)).lineLimit(1).truncationMode(.middle)
            }
            if names.count > shortCount, !showsAll {
                Button("Show All (\(names.count))") { showsAll = true }.buttonStyle(.link)
            }
        }.foregroundStyle(.secondary)
    }
}

/// What each column of a CSV file becomes.
private struct MacImportColumnsSection: View {
    let model: PasswordImportViewModel
    let table: CSVImportTable

    var body: some View {
        Divider()
        LabeledContent("Columns:") {
            VStack(alignment: .leading, spacing: 5) {
                Toggle("The First Row Names the Columns", isOn: Binding(
                    get: { table.hasHeaderRow },
                    set: { value in Task { await model.updateTable { $0.hasHeaderRow = value } } }
                )).accessibilityIdentifier("password-import.header-row-toggle")
                ForEach(0..<table.columnCount, id: \.self) { index in
                    HStack {
                        Text(verbatim: table.columnName(index)).lineLimit(1).frame(width: 150, alignment: .leading)
                            .accessibilityHidden(true)
                        Picker(selection: Binding(
                            get: { table.roles[index] },
                            set: { role in Task { await model.updateTable { $0.setRole(role, forColumn: index) } } }
                        )) {
                            ForEach(CSVColumnRole.allCases, id: \.self) { Text($0.title).tag($0) }
                        } label: {
                            Text(verbatim: table.columnName(index))
                        }.labelsHidden().accessibilityIdentifier("password-import.column.\(index)")
                    }
                }
                Text("Check that each column goes where it belongs before you import.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct MacImportFinishedSheet: View {
    let summary: PasswordImportViewModel.Summary
    var body: some View {
        Form {
            LabeledContent("Imported:") { Text(summary.importedCount, format: .number).accessibilityIdentifier("password-import.imported-count") }
            LabeledContent("Skipped:") { Text(summary.skippedCount, format: .number).accessibilityIdentifier("password-import.summary-skipped-count") }
            Text("Check the imported entries, then delete the export file. It contains your passwords unencrypted.")
                .font(.caption).foregroundStyle(.secondary)
            switch summary.outcome {
            case .saved: EmptyView()
            case .awaitingConflictResolution:
                Text("This database changed outside KeeForge, so the imported entries are not saved yet. Choose how to resolve the save conflict to finish saving them.")
            case .saveFailed(let message):
                Text("The imported entries were added but not saved: \(message) Use Retry Save on the database to save them.").accessibilityIdentifier("password-import.save-failed")
            }
        }.formStyle(.columns)
    }
}
