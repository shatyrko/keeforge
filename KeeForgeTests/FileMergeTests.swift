#if os(macOS)
import AppKit
import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// File ▸ Merge From File…: the open database takes in another file's content.
@MainActor
final class FileMergeTests: XCTestCase {
    private var folder: URL!
    private var fileURL: URL!
    private var otherURL: URL!
    private let password = "testpassword123"

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fileURL = folder.appendingPathComponent("test.kdbx")
        otherURL = folder.appendingPathComponent("test.sync-conflict-20261225-120000-ABCDEFG.kdbx")
        let fixture = try TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self))
        try FileManager.default.copyItem(at: fixture, to: fileURL)
        try FileManager.default.copyItem(at: fixture, to: otherURL)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    // MARK: - The whole path

    func testAConflictCopyWithTheSameKeyIsMergedSavedAndLeftAlone() async throws {
        try addEntry("From the copy", to: otherURL, attachment: Data("copy file".utf8))
        let otherBytes = try Data(contentsOf: otherURL)
        let session = try await openSession()
        let before = try titles(in: XCTUnwrap(session.rootGroup))
        let model = MacFileMergeModel(session: session)

        await model.chooseFile(otherURL)
        XCTAssertEqual(model.phase, .ready, model.errorMessage ?? "")
        XCTAssertEqual(model.prepared?.summary.entriesAdded, 1)
        XCTAssertEqual(model.prepared?.isUnrelated, false)
        XCTAssertFalse(session.isDirty, "Showing what would change changes nothing")

        await model.merge()
        XCTAssertEqual(model.phase, .finished(.saved))
        XCTAssertNil(model.prepared)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(try Data(contentsOf: otherURL), otherBytes, "The other file is only read")

        let saved = try parse(fileURL, password: password)
        XCTAssertEqual(try titles(in: saved.rootGroup).sorted(), (before + ["From the copy"]).sorted())
        let entry = try XCTUnwrap(saved.rootGroup.allEntries.first { $0.title == "From the copy" })
        let pool = BinaryPool(rawFields: saved.header.innerHeaderBinaryFields)
        XCTAssertEqual(entry.attachments.first.flatMap { pool[$0.ref]?.data }, Data("copy file".utf8))
        let shown = try XCTUnwrap(session.rootGroup?.allEntries.first { $0.title == "From the copy" }?.attachments.first)
        XCTAssertEqual(session.attachmentBytes(for: shown), Data("copy file".utf8), "The open database uses the merged files")

        await model.chooseFile(otherURL)
        XCTAssertTrue(model.isDone, "Merging the same file again has nothing to do")
        XCTAssertFalse(model.canMerge)
    }

    func testUnsavedEditsAreSavedWithTheMerge() async throws {
        try addEntry("From the copy", to: otherURL)
        let session = try await openSession()
        try session.createGroup(named: "Unsaved here", in: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(session.rootGroup)))
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        await model.merge()
        XCTAssertEqual(model.phase, .finished(.saved))
        let saved = try parse(fileURL, password: password).rootGroup
        XCTAssertTrue(try titles(in: saved).contains("From the copy"))
        XCTAssertTrue(saved.groups[0].groups.contains { $0.name == "Unsaved here" })
    }

    func testAFileWithAnotherKeyAsksForItAndAWrongOneChangesNothing() async throws {
        try addEntry("Other key", to: otherURL, newPassword: "another")
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        XCTAssertEqual(model.phase, .needsKey)
        XCTAssertNil(model.errorMessage, "Nothing went wrong yet")
        XCTAssertFalse(model.canUnlock)

        model.password = "wrong"
        await model.unlock()
        XCTAssertEqual(model.phase, .needsKey)
        XCTAssertNotNil(model.errorMessage)

        model.password = "another"
        await model.unlock()
        XCTAssertEqual(model.phase, .ready)
        XCTAssertEqual(model.password, "", "The password is not kept once the file is open")
        await model.merge()
        XCTAssertTrue(try titles(in: parse(fileURL, password: password).rootGroup).contains("Other key"),
                      "The open database keeps its own key")
    }

    func testTheOpenFileItselfAndDamagedFilesAreRefused() async throws {
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(fileURL)
        XCTAssertEqual(model.phase, .choosing)
        XCTAssertNotNil(model.errorMessage)

        try Data("not a database".utf8).write(to: otherURL)
        await model.chooseFile(otherURL)
        XCTAssertEqual(model.phase, .choosing)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(session.isDirty)
    }

    func testAChangeAfterThePreviewIsNotOverwritten() async throws {
        try addEntry("From the copy", to: otherURL)
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        try session.createGroup(named: "Meanwhile", in: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(session.rootGroup)))
        await model.merge()
        XCTAssertEqual(model.phase, .ready, "Shown again for the new state")
        XCTAssertNotNil(model.errorMessage)
        await model.merge()
        XCTAssertEqual(model.phase, .finished(.saved))
        let saved = try parse(fileURL, password: password).rootGroup
        XCTAssertTrue(saved.groups[0].groups.contains { $0.name == "Meanwhile" })
        XCTAssertTrue(try titles(in: saved).contains("From the copy"))
    }

    func testAnOutsideChangeOfTheOpenFileBecomesASaveConflictThatKeepsTheMerge() async throws {
        try addEntry("From the copy", to: otherURL)
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        try addEntry("From elsewhere", to: fileURL)
        await model.merge()
        XCTAssertEqual(model.phase, .finished(.awaitingConflictResolution))
        try await session.mergeAndSave()
        let saved = try titles(in: parse(fileURL, password: password).rootGroup)
        XCTAssertTrue(saved.contains("From the copy"))
        XCTAssertTrue(saved.contains("From elsewhere"))
    }

    func testALockDropsThePreparedMerge() async throws {
        try addEntry("From the copy", to: otherURL)
        let before = try Data(contentsOf: fileURL)
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        let prepared = try XCTUnwrap(model.prepared)
        session.lock()
        do {
            _ = try await session.commitFileMerge(prepared)
            XCTFail("A locked database takes no merge")
        } catch {}
        await session.unlock(password: password)
        do {
            _ = try await session.commitFileMerge(prepared)
            XCTFail("Neither does the next session")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    // MARK: - KDBX 3.1

    func testAKDBX31FileIsReadWithItsAttachments() async throws {
        try XCTUnwrap(Data(base64Encoded: Self.kdbx31, options: .ignoreUnknownCharacters)).write(to: otherURL)
        let session = try await openSession()
        let model = MacFileMergeModel(session: session)
        await model.chooseFile(otherURL)
        XCTAssertEqual(model.phase, .needsKey)
        model.password = "old password"
        await model.unlock()
        XCTAssertEqual(model.prepared?.isUnrelated, true)
        await model.merge()
        XCTAssertEqual(model.phase, .finished(.saved))

        let saved = try parse(fileURL, password: password)
        XCTAssertEqual(saved.rootGroup.groups.count, 1, "The other root group's content joins this one's")
        let entry = try XCTUnwrap(saved.rootGroup.allEntries.first { $0.title == "From 3.1" })
        let pool = BinaryPool(rawFields: saved.header.innerHeaderBinaryFields)
        let files = Dictionary(uniqueKeysWithValues: entry.attachments.map { ($0.name, pool[$0.ref]?.data) })
        XCTAssertEqual(files["a.txt"], Data(String(repeating: "compressed file ", count: 20).utf8))
        XCTAssertEqual(files["b.txt"], Data("plain file".utf8))
    }

    func testDamagedOrEncryptedKDBX31AttachmentsStopTheMerge() throws {
        for xml in [
            "<Binaries><Binary ID=\"0\" Protected=\"True\">AAAA</Binary></Binaries>",
            "<Binaries><Binary ID=\"0\" Compressed=\"True\">AAAA</Binary></Binaries>",
            "<Binaries><Binary ID=\"0\">AAAA</Binary><Binary ID=\"0\">AAAB</Binary></Binaries>",
            "<Binaries><Binary>AAAA</Binary></Binaries>",
        ] {
            var meta = KPMeta()
            meta.unknownXML.append(xml: xml, insertionIndex: 0)
            XCTAssertThrowsError(try KDBX3Attachments.mergeSide(rootGroup: KPGroup(name: "Root"), meta: meta), xml)
        }
    }

    // MARK: - Unrelated databases

    func testAnUnrelatedDatabaseJoinsTheRootAndTheRecycleBin() throws {
        let key = SymmetricKey(size: .bits256)
        func side(root: UUID, bin: UUID, title: String) -> KDBXMerger.Side {
            func entry(_ title: String) -> KPEntry {
                KPEntry(title: title, lastModificationTime: Date(timeIntervalSince1970: 1_700_000_000))
            }
            let top = KPGroup(id: root, name: "Root of \(title)", entries: [entry(title)], groups: [
                KPGroup(id: bin, name: "Recycle Bin", entries: [entry("Deleted \(title)")]),
            ])
            return KDBXMerger.Side(rootGroup: KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [top]),
                                   meta: KPMeta(recycleBin: .group(bin)))
        }
        let local = side(root: UUID(), bin: UUID(), title: "Mine")
        let remote = side(root: UUID(), bin: UUID(), title: "Theirs")
        XCTAssertTrue(KDBXMerger.areUnrelated(local, remote))
        let merged = try KDBXMerger.merge(local: local, remote: remote, sessionKey: key)
        XCTAssertEqual(merged.rootGroup.groups.map(\.name), ["Root of Mine"])
        XCTAssertEqual(merged.rootGroup.groups[0].entries.map(\.title), ["Mine", "Theirs"])
        XCTAssertEqual(merged.rootGroup.groups[0].groups.map(\.name), ["Recycle Bin"])
        XCTAssertEqual(merged.rootGroup.groups[0].groups[0].entries.map(\.title), ["Deleted Mine", "Deleted Theirs"])
        XCTAssertEqual(merged.summary.entriesAdded, 2)
        XCTAssertEqual(merged.summary.groupsAdded, 0)
        let again = try KDBXMerger.merge(local: .init(rootGroup: merged.rootGroup, meta: merged.meta), remote: remote, sessionKey: key)
        XCTAssertFalse(again.summary.hasChanges)
    }

    // MARK: - The command and the sheet

    func testTheCommandNeedsAnEditableQuietWindow() async throws {
        let session = try await openSession()
        let presentation = MacWorkspacePresentation()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canMergeFromFile)
        presentation.passwordImport = true
        XCTAssertFalse(commands.canMergeFromFile)
        presentation.passwordImport = false
        commands.mergeFromFile()
        XCTAssertTrue(presentation.fileMerge)
        XCTAssertFalse(commands.canMergeFromFile)
        XCTAssertFalse(commands.canImportPasswords)
        XCTAssertTrue(commands.canRunFileMerge)
        presentation.fileMerge = false
        presentation.beginNewEntry(in: session)
        XCTAssertFalse(commands.canMergeFromFile)
        presentation.closeEntryEditor()
        XCTAssertTrue(commands.canMergeFromFile)
        session.lockRequest(force: true)
        XCTAssertFalse(commands.canMergeFromFile)

        let readOnly = try await openSession(readOnly: true)
        XCTAssertFalse(MacWorkspaceCommands(session: readOnly, presentation: MacWorkspacePresentation()).canMergeFromFile)
    }

    func testTheSheetStartsInTheDatabasesFolderAndALockEndsIt() async throws {
        try addEntry("From the copy", to: otherURL)
        let session = try await openSession()
        let presentation = MacWorkspacePresentation()
        var directory: URL?
        let other = try XCTUnwrap(otherURL)
        let sheets = MacWorkspaceSheets(session: session, presentation: presentation) { NSWindow() }
        sheets.present = { _, _, _ in }
        sheets.makeFileMergePanels = {
            MacFilePanels(present: { panel, _ in
                directory = panel.directoryURL
                return other
            })
        }
        sheets.start()
        presentation.fileMerge = true
        for _ in 0..<400 where sheets.fileMerge?.model.phase != .ready { try await Task.sleep(for: .milliseconds(10)) }
        let sheet = try XCTUnwrap(sheets.fileMerge)
        XCTAssertEqual(sheet.model.phase, .ready)
        XCTAssertEqual(directory?.resolvingSymlinksInPath().path, folder.resolvingSymlinksInPath().path)
        XCTAssertTrue(sheet.shell.canConfirm)
        XCTAssertEqual(sheet.shell.defaultButton.title, String(localized: "Merge"))

        session.lockRequest(force: true)
        for _ in 0..<100 where presentation.fileMerge { await Task.yield() }
        XCTAssertFalse(presentation.fileMerge)
        XCTAssertNil(sheet.model.prepared)
        XCTAssertEqual(sheet.model.phase, .choosing)
        sheets.invalidate()
    }

    // MARK: - Helpers

    private func openSession(readOnly: Bool = false) async throws -> DatabaseViewModel {
        var reference = try TestDatabaseSupport.makeReference(for: fileURL, autoFillEnabled: false)
        reference.isReadOnly = readOnly
        let session = DatabaseViewModel(databaseReference: reference,
            quickUnlockKeyPersistOperation: { _, _, _ in false }, storedKeyPresenceCheck: { _ in false })
        await session.unlock(password: password)
        XCTAssertEqual(session.state, .unlocked)
        return session
    }

    private func parse(_ url: URL, password: String) throws -> KDBXParser.Opened {
        try KDBXParser.parse(data: Data(contentsOf: url), compositeKey: KDBXCrypto.compositeKey(password: password),
                             sessionKey: SymmetricKey(size: .bits256), kdfPolicy: .mainApp)
    }

    private func titles(in root: KPGroup) throws -> [String] { root.allEntries.map(\.title) }

    private func addEntry(_ title: String, to url: URL, attachment: Data? = nil, newPassword: String? = nil) throws {
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parse(data: Data(contentsOf: url), compositeKey: KDBXCrypto.compositeKey(password: password),
                                          sessionKey: sessionKey, kdfPolicy: .mainApp)
        var payload = EntryDraftPayload(title: title, password: "secret")
        if let attachment { payload.attachments = [.new(name: "copy.txt", data: attachment)] }
        let draft = try DatabaseDraft(
            rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey,
            binaryPoolFields: parsed.header.innerHeaderBinaryFields
        ).apply(.createEntry(parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup), draft: payload))
        try draft.write(compositeKey: KDBXCrypto.compositeKey(password: newPassword ?? password), header: parsed.header,
                        kdfPolicy: .mainApp).write(to: url)
    }

    /// One KDBX 3.1 database, password "old password", whose entry "From 3.1"
    /// has a compressed attachment under ID 0 and a plain one under ID 7.
    private static let kdbx31 = """
        A9mimmf7S7UBAAMAAhAAMcHy5r9xQ1C+WAUhavxa/wMEAAEAAAAEIADu8FXKtT9WjrP+sXxoMB0sm+s7tV/Ig36IJDq+R6thuwUgAFmJhZC3kg
        ROo01ifzrPCHTgJTHssf+S+tc8Z4ZwGkNrBggAAgAAAAAAAAAHEACT/cKMcI+xfV5tISlNR9+UCCAAohGhSuyiLSWMBOtbtuPMXyFtp6eMkON+
        WlXMPZE8pIUJIAD6o11cxgTx1y8SxpncjWfguQFCrawwOCaxOmIlzY9BOwoEAAIAAAAABAANCg0KPRxa1TAI033zqcY9z1WTkJz9gvgUufGd58
        c4IkKcEEgFtbkHK94I21BfhqyFSmyhwU18XF9upaJtofK9/WR+aIWq4bG/ausgrzRU//eC/a61akghAw87pzHu9h99tCKG7iwYs4TIKZ3HNTFm
        TpcPn89A8ZCe+y0IAJy/HyTwjUoqHO/ynAYgvpr62JnELjjo31NEnRVr8gQuqO5N2sATRDWsl3k16UbXNBgPFrndYEqhXfJmCVR3IJQNofYc8Z
        qnbhk42eWmtczZw4yHaBaCmrMQXjRxdqvQ9LeXc3teQm5z6/m6dkL1SdBMEzGOwu1pGtb/my9tE6iog8LqIUMtXDYUWfFbIvTcn8CW6V3OzmSu
        +rb8kcOoxcMf0RLlnHPTyFdySiwBYWiEZpGHoSmyYC0d11HuxSPLiQjfcHiZHvU2AMq1hEgdNyr4cqnqvV/W6I6xPTAnB04Wm7B7iugs1uobRt
        7jt43rkSHskrkQMdFxvoPmkSiqgLJdsZwNjuDQR8AvCQ04yXfkKv87hMnvZH09meMZMQyOh7MYXDza3Nri4wZv+Sb6xLkNuo5KZz4z5SPG7oui
        eK0l15+X7pmLibq4bLWFNpTVK370KlsIN++lCdie53qoVBUm0tmaHLKRPpGdngpKTRF9NyHHIpLoUJ+MJJNcP2rMtSlMEunaXTcA+4WU7WHutD
        khCKy7SytQMC0o8FqCq3A/iyEJgXx9tkaEifoEQwdcbvyhrqvu2YlUpz9VKamE+LpPLePSB34sWmBH2mYxJeA92LtYKp8jSpb486qQugdNyGSc
        32gAVZY4vUqQmUn3GpDoYPgxiOSYVDFjhrrQH27HeD/eHyp+NFbd8ILz8Ijubn9eJlV/2vq30mpoUIFnajhO5XxtTRPctmU02y+1ZPXFPwm+yp
        SykgtinEnVMOnMIO8P+pbG8nM=
        """
}
#endif
