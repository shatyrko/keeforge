#if os(macOS)
import AppKit
import CryptoKit
import ImageIO
import KDBXXML
import UniformTypeIdentifiers
import XCTest
@testable import KeeForge

@MainActor
final class CustomIconImageTests: XCTestCase {
    func testScalesDownKeepingRatioAndTransparency() throws {
        let png = try CustomIconImage.pngData(from: try encoded(image(width: 600, height: 300), as: .png))
        let stored = try decode(png)
        XCTAssertEqual([stored.width, stored.height], [128, 64])
        let pixels = try rgba(stored)
        XCTAssertEqual(pixels[3], 0, "the left half is transparent")
        XCTAssertEqual(pixels[(128 - 1) * 4 + 3], 255)
        XCTAssertGreaterThan(pixels[(128 - 1) * 4], 200)

        let small = try decode(CustomIconImage.pngData(from: try encoded(image(width: 20, height: 10), as: .png)))
        XCTAssertEqual([small.width, small.height], [20, 10], "never enlarged")
    }

    func testDropsMetadataAndAppliesTheOrientation() throws {
        let photo = try encoded(image(width: 400, height: 200), as: .jpeg, properties: [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 48.5, kCGImagePropertyGPSLatitudeRef: "N"],
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "SecretCamera"],
        ])
        XCTAssertNotNil(photo.range(of: Data("SecretCamera".utf8)))
        let png = try CustomIconImage.pngData(from: photo)
        let stored = try decode(png)
        XCTAssertEqual([stored.width, stored.height], [64, 128])
        XCTAssertNil(png.range(of: Data("SecretCamera".utf8)))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        XCTAssertNil(properties[kCGImagePropertyOrientation])
    }

    func testReadsEveryFormatThePanelOffersThatThisMacCanWrite() throws {
        for type in [UTType.jpeg, .tiff, .gif, .bmp, .heic] {
            let stored = try decode(CustomIconImage.pngData(from: try encoded(image(width: 256, height: 256), as: type)))
            XCTAssertEqual([stored.width, stored.height], [128, 128], type.identifier)
        }
        let svg = Data(##"<svg xmlns="http://www.w3.org/2000/svg" width="24" height="12"><rect width="24" height="12" fill="#ff0000"/></svg>"##.utf8)
        let drawn = try decode(CustomIconImage.pngData(from: svg))
        XCTAssertEqual([drawn.width, drawn.height], [128, 64])
        XCTAssertGreaterThan(try rgba(drawn)[0], 200)
    }

    func testANoisyImageStillFitsTheStoredLimit() throws {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<(300 * 300 * 4)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let noise = try XCTUnwrap(CGImage(
            width: 300, height: 300, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 1200, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        XCTAssertLessThanOrEqual(try CustomIconImage.pngData(from: try encoded(noise, as: .png)).count, FaviconIconEncoder.maximumByteCount)
    }

    func testRefusesOtherFilesFoldersAndHugeImages() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = folder.appendingPathComponent("fake.png")
        try Data("not an image".utf8).write(to: text)
        await assertFailure(.notAnImage, at: text)
        await assertFailure(.notAnImage, at: folder)

        let big = folder.appendingPathComponent("big.png")
        FileManager.default.createFile(atPath: big.path, contents: nil)
        let handle = try FileHandle(forWritingTo: big)
        try handle.truncate(atOffset: UInt64(CustomIconImage.maximumFileSize + 1))
        try handle.close()
        await assertFailure(.tooLarge, at: big)

        // A small file that claims 40000 × 40000 pixels in its header.
        var bomb = try encoded(image(width: 10, height: 10), as: .bmp)
        bomb.replaceSubrange(18..<26, with: [0x40, 0x9C, 0, 0, 0x40, 0x9C, 0, 0])
        XCTAssertThrowsError(try CustomIconImage.pngData(from: bomb))
    }

    func testAGroupImageIsStoredOnceShownAndRemovedAgain() throws {
        let png = try CustomIconImage.pngData(from: try encoded(image(width: 64, height: 64), as: .png))
        let entry = KPEntry(id: UUID(), title: "Mail")
        let child = KPGroup(id: UUID(), name: "Work")
        let root = KPGroup(id: UUID(), name: "Root", entries: [entry], groups: [child])
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: SymmetricKey(size: .bits256))
            .apply(.addEntryCustomIcon(entryID: entry.id, iconUUID: UUID(), imageData: png))

        let form = GroupEditViewModel(editing: child, isHiddenFromAutoFill: false)
        XCTAssertNil(form.makeDraftPayload().customIconChange)
        form.iconImage = png
        XCTAssertTrue(form.isDirty)
        let shown = try draft.apply(.updateGroup(groupID: child.id, draft: form.makeDraftPayload()))
        let shownGroup = try XCTUnwrap(shown.rootGroup.groups.first)
        XCTAssertEqual(shown.meta.customIcons.count, 1, "the entry's identical image is reused")
        XCTAssertEqual(shownGroup.customIconUUID, shown.rootGroup.entries.first?.customIconUUID)
        XCTAssertEqual(elements(in: shownGroup), 1)

        let again = GroupEditViewModel(editing: shownGroup, iconImage: png, isHiddenFromAutoFill: false)
        XCTAssertFalse(again.isDirty)
        again.name = "Office"
        let renamed = try shown.apply(.updateGroup(groupID: child.id, draft: again.makeDraftPayload()))
        XCTAssertEqual(renamed.rootGroup.groups.first?.customIconUUID, shownGroup.customIconUUID)
        again.iconID = child.iconID
        let removed = try shown.apply(.updateGroup(groupID: child.id, draft: again.makeDraftPayload()))
        let plain = try XCTUnwrap(removed.rootGroup.groups.first)
        XCTAssertNil(plain.customIconUUID)
        XCTAssertEqual(elements(in: plain), 0)
    }

    func testThePickerStoresAChosenFileAndReportsABadOne() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let good = folder.appendingPathComponent("logo.png"), bad = folder.appendingPathComponent("bad.png")
        try encoded(image(width: 200, height: 200), as: .png).write(to: good)
        try Data("nope".utf8).write(to: bad)
        var answers = [bad, good]
        var offered: [UTType] = []
        let panels = MacFilePanels(present: { panel, _ in
            offered = panel.allowedContentTypes
            return answers.removeFirst()
        })
        var stored: [Data] = []
        let model = MacIconPickerModel(purpose: .entry, selection: .standard(iconID: 0))
        let picker = MacIconPickerController(title: "Icon", model: model, panels: panels, storeImage: { stored.append($0) })
        await picker.chooseImage().value
        try await wait { model.isDownloading == false }
        XCTAssertEqual(offered, CustomIconImage.contentTypes)
        XCTAssertEqual(model.errorMessage, CustomIconImage.Failure.notAnImage.localizedDescription)
        XCTAssertTrue(stored.isEmpty)
        await picker.chooseImage().value
        try await wait { stored.isEmpty == false }
        let image = try decode(try XCTUnwrap(stored.first))
        XCTAssertEqual(image.width, 128)
        XCTAssertNil(model.errorMessage)
        picker.end()
    }

    func testTheSessionStoresAnImageOnceAndRefusesWhileReadOnly() async throws {
        let entry = KPEntry(id: UUID(), title: "Mail")
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(id: UUID(), name: "Root", entries: [entry]), bundle: Bundle(for: Self.self))
        let png = try CustomIconImage.pngData(from: try encoded(image(width: 64, height: 64), as: .png))
        try session.setCustomIcon(imageData: png, forEntryID: entry.id)
        XCTAssertEqual(session.entry(withID: entry.id).flatMap(session.customIconData(for:)), png)
        let versions = session.entry(withID: entry.id)?.history.count
        try session.setCustomIcon(imageData: png, forEntryID: entry.id)
        XCTAssertEqual(session.entry(withID: entry.id)?.history.count, versions)
        DatabaseListStore.testUpsert(session.databaseReference)
        defer { DatabaseListStore.clearAll() }
        session.setReadOnly(true)
        XCTAssertThrowsError(try session.setCustomIcon(imageData: Data([1]), forEntryID: entry.id))
    }

    // MARK: - Helpers

    private func elements(in group: KPGroup) -> Int {
        let nodes = KDBXWriter.element(of: group).unknownXML
        return String(describing: nodes).components(separatedBy: "<CustomIconUUID>").count - 1
    }

    private func assertFailure(_ expected: CustomIconImage.Failure, at url: URL, line: UInt = #line) async {
        do {
            _ = try await CustomIconImage.pngData(contentsOf: url)
            XCTFail("accepted", line: line)
        } catch {
            XCTAssertEqual(error as? CustomIconImage.Failure, expected, line: line)
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where condition() == false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }

    /// Left half transparent, right half red.
    private func image(width: Int, height: Int) throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        return try XCTUnwrap(context.makeImage())
    }

    private func encoded(_ image: CGImage, as type: UTType, properties: [CFString: Any] = [:]) throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func decode(_ data: Data) throws -> CGImage {
        XCTAssertEqual(Array(data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        return try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return bytes
    }
}
#endif
