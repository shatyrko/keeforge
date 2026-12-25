import AppKit
import SwiftUI

/// File ▸ Export Unencrypted…
@MainActor
final class MacTextExportSheet: NSObject {
    let model: MacTextExportModel
    let session: DatabaseViewModel
    let panels: MacFilePanels
    private let observation = MacObservation()
    private var ended = false
    private let cycle: Int
    private(set) lazy var shell = makeShell()

    init(session: DatabaseViewModel, panels: MacFilePanels = MacFilePanels()) {
        self.session = session
        self.panels = panels
        cycle = session.lockCycleID
        model = MacTextExportModel(session: session)
        super.init()
        observation.start(reading: { [weak self] in
            guard let self else { return }
            _ = model.isExporting
            _ = model.summary
            _ = isCurrent
        }, onChange: { [weak self] _ in self?.update() })
        update()
    }

    private func makeShell() -> MacFormSheetController {
        let host = NSHostingController(rootView: MacTextExportForm(model: model).modifier(MacHostingAppearance()))
        host.sizingOptions = []
        let shell = MacFormSheetController(title: String(localized: "Export Unencrypted"), content: host,
            size: NSSize(width: 540, height: 400), defaultTitle: String(localized: "Export…"))
        shell.window?.setAccessibilityIdentifier("text-export.sheet")
        shell.cancelButton.setAccessibilityIdentifier("text-export.cancel")
        shell.cancellationScope.register { [weak self] in self?.discard() }
        shell.defaultButton.target = self
        shell.defaultButton.action = #selector(confirm)
        shell.defaultButton.setAccessibilityIdentifier("text-export.export")
        return shell
    }

    private var isCurrent: Bool { !ended && session.state == .unlocked && session.lockCycleID == cycle }

    private func update() {
        guard isCurrent else { discard(); return }
        shell.setBusy(model.isExporting, label: String(localized: "Exporting"))
        if model.summary != nil {
            shell.defaultButton.title = String(localized: "Done")
            shell.cancelButton.isHidden = true
        }
    }

    @objc func confirm() {
        guard isCurrent else { return }
        if model.summary != nil { shell.end(); return }
        panels.window = shell.window
        Task { [weak self] in
            guard let self, isCurrent else { return }
            await model.export { [weak self] name, format in
                guard let self, isCurrent else { return nil }
                return await panels.saveTextExport(suggestedName: name, format: format)
            }
        }
    }

    func discard() {
        guard !ended else { return }
        ended = true
        observation.cancel()
        panels.cancel()
    }
}

private struct MacTextExportForm: View {
    @Bindable var model: MacTextExportModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = model.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red).padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityIdentifier("text-export.error")
                }
                if let summary = model.summary { finished(summary) } else { form }
            }
        }
        .disabled(model.isExporting)
    }

    @ViewBuilder private var form: some View {
        Label("The exported file is not encrypted. Anyone who can open it can read every password in it. Save it outside synced and shared folders, and delete it as soon as you no longer need it.", systemImage: "exclamationmark.triangle.fill")
            .fixedSize(horizontal: false, vertical: true)
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("text-export.warning")
        Form {
            Picker("Format:", selection: $model.format) {
                ForEach(DatabaseTextFormat.allCases) { Text($0.title).tag($0) }
            }.pickerStyle(.radioGroup).accessibilityIdentifier("text-export.format")
            LabeledContent("") {
                Text(model.format.contents).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("text-export.contents")
            }
        }.formStyle(.columns)
    }

    @ViewBuilder private func finished(_ summary: MacTextExportModel.Summary) -> some View {
        Text("The database was exported to “\(summary.fileName)”.").accessibilityIdentifier("text-export.finished")
        if summary.alteredValueCount > 0 {
            Text("Values with invisible control characters that an XML file can't hold: \(summary.alteredValueCount). Each such character was replaced with �.")
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("text-export.altered")
        }
        Text("The file is not encrypted. Delete it as soon as you no longer need it, and empty the Trash.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private extension DatabaseTextFormat {
    var title: String {
        switch self {
        case .csv: String(localized: "CSV, for spreadsheets and other password managers")
        case .html: String(localized: "HTML, for reading and printing")
        case .xml: String(localized: "KeePass XML, for other KeePass apps")
        }
    }

    var contents: String {
        switch self {
        case .csv: String(localized: "One row per entry with group, title, username, password, website, notes, verification code and dates. Custom fields, passkeys, tags, attachments, earlier versions and the Recycle Bin are left out. A spreadsheet app may read a password that starts with = as a formula.")
        case .html: String(localized: "Every entry with all its fields on one page. Of attachments only the names are listed. Earlier versions and the Recycle Bin are left out.")
        case .xml: String(localized: "The whole database: all fields, passkeys, attachments, icons, earlier versions and the Recycle Bin. KeePass and KeePassXC can import it.")
        }
    }
}
