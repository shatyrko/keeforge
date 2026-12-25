import AppKit
import SwiftUI

/// File ▸ Merge From File…. The picked file is only read.
@MainActor
final class MacFileMergeSheet: NSObject {
    let model: MacFileMergeModel
    let session: DatabaseViewModel
    let panels: MacFilePanels
    private let presentation: MacWorkspacePresentation
    private let observation = MacObservation()
    private var ended = false
    private let cycle: Int
    private(set) lazy var shell = makeShell()

    init(session: DatabaseViewModel, presentation: MacWorkspacePresentation, panels: MacFilePanels) {
        self.session = session
        self.presentation = presentation
        self.panels = panels
        cycle = session.lockCycleID
        model = MacFileMergeModel(session: session)
        super.init()
        observation.start(reading: { [weak self] in
            guard let self else { return }
            _ = model.phase
            _ = model.canUnlock
            _ = model.hasChanges
            _ = canMergeIntoSession
        }, onChange: { [weak self] _ in self?.update() })
        update()
    }

    private func makeShell() -> MacFormSheetController {
        let host = NSHostingController(rootView: MacFileMergeForm(model: model,
            choose: { [weak self] in self?.chooseFile() }, chooseKeyFile: { [weak self] in self?.chooseKeyFile() })
            .modifier(MacHostingAppearance()))
        host.sizingOptions = []
        let shell = MacFormSheetController(title: String(localized: "Merge From File"), content: host,
            size: NSSize(width: 560, height: 420), defaultTitle: String(localized: "Merge"))
        shell.window?.setAccessibilityIdentifier("file-merge.sheet")
        shell.cancelButton.setAccessibilityIdentifier("file-merge.cancel")
        shell.cancellationScope.register { [weak self] in self?.discard() }
        shell.defaultButton.target = self
        shell.defaultButton.action = #selector(confirm)
        shell.defaultButton.setAccessibilityIdentifier("file-merge.merge")
        return shell
    }

    private var isCurrent: Bool { !ended && session.state == .unlocked && session.lockCycleID == cycle }

    private var canMergeIntoSession: Bool {
        isCurrent && MacWorkspaceCommands(session: session, presentation: presentation).canRunFileMerge
    }

    private func update() {
        guard isCurrent else { discard(); return }
        shell.canConfirm = model.isDone || (canMergeIntoSession && (model.canUnlock || model.canMerge))
        shell.setBusy(model.isBusy,
            label: model.phase == .merging ? String(localized: "Merging") : String(localized: "Reading File"))
        shell.defaultButton.title = model.isDone ? String(localized: "Done")
            : model.phase == .needsKey ? String(localized: "Unlock") : String(localized: "Merge")
        if case .finished = model.phase { shell.cancelButton.isHidden = true }
    }

    @objc func confirm() {
        guard isCurrent else { return }
        if model.isDone { shell.end(); return }
        guard canMergeIntoSession else { return }
        Task { [weak self] in
            guard let self, isCurrent else { return }
            if model.canUnlock { await model.unlock() } else { await model.merge() }
        }
    }

    func chooseFile() {
        guard canMergeIntoSession, !model.isBusy else { return }
        panels.window = shell.window
        Task { [weak self] in
            guard let self, let url = await panels.chooseDatabaseToMerge(besideDatabaseAt: session.localFileURL),
                  canMergeIntoSession else { return }
            await model.chooseFile(url)
        }
    }

    func chooseKeyFile() {
        guard canMergeIntoSession, model.phase == .needsKey else { return }
        panels.window = shell.window
        Task { [weak self] in
            guard let self, let url = await panels.chooseKeyFile(), canMergeIntoSession else { return }
            await model.chooseKeyFile(url)
        }
    }

    func discard() {
        guard !ended else { return }
        ended = true
        observation.cancel()
        panels.cancel()
        model.discard()
    }
}

private struct MacFileMergeForm: View {
    @Bindable var model: MacFileMergeModel
    let choose: () -> Void
    let chooseKeyFile: () -> Void
    @State private var passwordVisible = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("file-merge.error")
                }
                if case .finished(let outcome) = model.phase { finished(outcome) } else { form }
            }
        }
        .disabled(model.isBusy)
    }

    private var form: some View {
        Form {
            LabeledContent("Database File:") {
                VStack(alignment: .leading, spacing: 6) {
                    if let name = model.fileName { Label(name, systemImage: "doc") }
                    Button(action: choose) {
                        if model.fileName == nil { Text("Choose Database File…") } else { Text("Choose Another File…") }
                    }.accessibilityIdentifier("file-merge.choose-file")
                    caption("Entries, versions and attachments from this file are added to the open database. For an entry changed in both, the newer version wins and the other is kept in its history. The file itself is not changed.")
                }
            }
            if model.phase == .needsKey { key }
            if model.phase == .ready, let prepared = model.prepared { preview(prepared) }
        }.formStyle(.columns)
    }

    @ViewBuilder private var key: some View {
        Divider()
        LabeledContent("Password:") {
            VStack(alignment: .leading, spacing: 6) {
                PasswordInputRow(title: String(localized: "Password"), text: $model.password, isVisible: $passwordVisible,
                                 fieldAccessibilityIdentifier: "file-merge.password-field",
                                 visibilityAccessibilityIdentifier: "file-merge.password-visibility-button",
                                 usesPasswordAutoFill: false).labelsHidden()
                caption("This file does not open with the master key of the open database. Enter its own.")
            }
        }
        LabeledContent("Key file:") {
            HStack {
                if let name = model.keyFileName { Label(name, systemImage: "key") }
                Button("Select Key File…", action: chooseKeyFile).accessibilityIdentifier("file-merge.key-file")
                if model.keyFileName != nil {
                    Button("Clear Key File") { model.clearKeyFile() }.accessibilityIdentifier("file-merge.clear-key-file")
                }
            }
        }
    }

    @ViewBuilder private func preview(_ prepared: DatabaseViewModel.PreparedFileMerge) -> some View {
        Divider()
        if prepared.isUnrelated {
            LabeledContent("") {
                Label("This file is not a copy of the open database. Everything in it will be added.", systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("file-merge.unrelated")
            }
        }
        let summary = prepared.summary
        if summary.hasChanges {
            count("Entries to Add:", summary.entriesAdded)
            count("Entries to Update:", summary.entriesUpdated)
            count("Entries to Move:", summary.entriesMoved)
            count("Groups to Add:", summary.groupsAdded)
            count("Groups to Update:", summary.groupsUpdated + summary.groupsMoved)
            count("Earlier Versions to Add:", summary.historyItemsAdded)
            count("Items to Delete:", summary.deletionsApplied)
            count("Icons to Add:", summary.customIconsSpliced + summary.customIconsUpdated)
            count("Deletion Records to Update:", summary.tombstonesAdded + summary.tombstonesDropped)
        } else {
            LabeledContent("") {
                Text("The open database already has everything in this file. There is nothing to merge.")
                    .accessibilityIdentifier("file-merge.no-changes")
            }
        }
    }

    @ViewBuilder private func count(_ title: LocalizedStringKey, _ value: Int) -> some View {
        if value > 0 { LabeledContent(title) { Text(value, format: .number) } }
    }

    @ViewBuilder private func finished(_ outcome: DatabaseViewModel.PasswordImportOutcome) -> some View {
        switch outcome {
        case .saved:
            Text("The changes were merged and saved.").accessibilityIdentifier("file-merge.finished")
            if let name = model.fileName {
                caption("“\(name)” was not changed. If it is a conflict copy, you can delete it now.")
            }
        case .awaitingConflictResolution:
            Text("This database changed outside KeeForge, so the merged changes are not saved yet. Choose how to resolve the save conflict to finish saving them.")
        case .saveFailed(let message):
            Text("The changes were merged but not saved: \(message) Use Retry Save on the database to save them.")
                .accessibilityIdentifier("file-merge.save-failed")
        }
    }

    private func caption(_ text: LocalizedStringKey) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
