import AppKit
import SwiftUI

@MainActor
final class MacIconPickerController {
    let model: MacIconPickerModel
    let shell: MacFormSheetController
    private let observation = MacObservation()

    private let panels: MacFilePanels
    private let storeImage: @MainActor (Data) async throws -> Void

    /// `storeImage` takes an image of the user's own, encoded for storage; the picker closes once it returns.
    init(title: String, model: MacIconPickerModel, database: DatabaseViewModel? = nil, panels: MacFilePanels = MacFilePanels(),
         download: (@MainActor () async throws -> Void)? = nil, storeImage: @escaping @MainActor (Data) async throws -> Void) {
        self.model = model
        self.panels = panels
        self.storeImage = storeImage
        let action = MacIconDownloadAction()
        let startDownload: () -> Void = { action.perform?() }
        shell = MacFormSheetController(title: title,
            content: MacIconPickerView(model: model, database: database, download: startDownload,
                                       chooseImage: { action.chooseImage?() }, importImage: { action.importImage?($0) }),
            size: NSSize(width: 740, height: 540))
        shell.defaultButton.title = String(localized: "Use Icon")
        shell.defaultButton.setAccessibilityIdentifier("icon-picker.use")
        shell.cancelButton.setAccessibilityIdentifier("entry-icon-picker.cancel")
        shell.canConfirm = model.canUse
        action.perform = { [weak model, weak shell] in
            guard let model, let download else { return }
            model.download(download) { shell?.end() }
        }
        action.chooseImage = { [weak self] in self?.chooseImage() }
        action.importImage = { [weak self] in self?.importImage(at: $0) }
        panels.window = shell.window
        observation.start(reading: { _ = model.canUse }, onChange: { [weak self] _ in
            guard let self else { return }
            shell.canConfirm = model.canUse
        })
        shell.cancellationScope.register { [weak model] in model?.end() }
    }

    @discardableResult
    func chooseImage() -> Task<Void, Never> {
        Task { [weak self, panels] in
            guard let url = await panels.chooseIconImage() else { return }
            self?.importImage(at: url)
        }
    }

    func importImage(at url: URL) {
        model.importImage({ [storeImage] in
            let data = try await CustomIconImage.pngData(contentsOf: url)
            try Task.checkCancellation()
            try await storeImage(data)
        }, completion: { [weak self] in self?.shell.end() })
    }

    func end() { panels.cancel(); model.end(); shell.end(); observation.cancel() }
}

@MainActor private final class MacIconDownloadAction {
    var perform: (() -> Void)?
    var chooseImage: (() -> Void)?
    var importImage: ((URL) -> Void)?
}
