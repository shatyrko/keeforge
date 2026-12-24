import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// A local database another program changed is shown on returning to the app.
@MainActor
final class ChangedLocalFileTests: XCTestCase {
    private var folder: URL!
    private var fileURL: URL!

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fileURL = folder.appendingPathComponent("test.kdbx")
        try FileManager.default.copyItem(
            at: TestDatabaseSupport.fixtureURL(named: "test", bundle: Bundle(for: Self.self)), to: fileURL
        )
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    func testAnotherProgramsSaveIsShown() async throws {
        let session = try await openSession()
        let unchanged = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(unchanged)

        try await saveEntryElsewhere()
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertTrue(adopted)
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertTrue(try titles(in: session).contains("From elsewhere"))
    }

    func testUnsavedWorkAndUnreadableFilesKeepTheSession() async throws {
        let session = try await openSession()
        try Data("half written".utf8).write(to: fileURL)
        let adoptedDamaged = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adoptedDamaged)
        XCTAssertEqual(session.state, .unlocked)

        session.setEditorHasUnsavedChanges(true, editorID: UUID())
        let adoptedOverEditor = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adoptedOverEditor)
        XCTAssertFalse(try titles(in: session).isEmpty)
    }

    private func openSession() async throws -> DatabaseViewModel {
        let session = DatabaseViewModel(databaseReference: try TestDatabaseSupport.makeReference(for: fileURL))
        await session.unlock(password: "testpassword123")
        XCTAssertEqual(session.state, .unlocked)
        return session
    }

    /// What another KeePass program leaves behind: the same file and key, one entry more.
    private func saveEntryElsewhere() async throws {
        let key = KDBXCrypto.compositeKey(password: "testpassword123")
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parse(
            data: Data(contentsOf: fileURL), compositeKey: key, sessionKey: sessionKey, kdfPolicy: .mainApp
        )
        let draft = try DatabaseDraft(
            rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey,
            binaryPoolFields: parsed.header.innerHeaderBinaryFields
        ).apply(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
            draft: EntryDraftPayload(title: "From elsewhere", password: "secret")
        ))
        try KDBXWriter.write(
            rootGroup: draft.rootGroup, meta: draft.meta, compositeKey: key, header: parsed.header,
            sessionKey: sessionKey, kdfPolicy: .mainApp
        ).write(to: fileURL)
    }

    private func titles(in session: DatabaseViewModel) throws -> [String] {
        func titles(_ group: KPGroup) -> [String] { group.entries.map(\.title) + group.groups.flatMap(titles) }
        return titles(try XCTUnwrap(session.rootGroup))
    }
}
