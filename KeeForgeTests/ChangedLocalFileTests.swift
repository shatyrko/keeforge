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

    func testTheReloadKeepsThePlaceTheUserIsIn() async throws {
        let session = try await openSession()
        let root = try XCTUnwrap(session.rootGroup)
        let entry = try XCTUnwrap(root.allEntries.first { $0.password != nil })
        let password = session.resolvedPassword(for: entry)
        session.revealEntry(entry.id)
        session.searchText = String(entry.title.prefix(3))
        let group = session.workspace.selectedGroupID
        let deadline = session.inactivityDeadline
        let cycle = session.lockCycleID
        var states: [DatabaseViewModel.State] = []
        withObservationTracking { _ = session.state } onChange: { MainActor.assumeIsolated { states.append(session.state) } }

        try await saveEntryElsewhere()
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertTrue(adopted)
        XCTAssertEqual(session.workspace.selectedEntryID, entry.id)
        XCTAssertEqual(session.workspace.selectedGroupID, group)
        XCTAssertEqual(session.searchText, String(entry.title.prefix(3)))
        XCTAssertTrue(session.searchResults.contains { $0.id == entry.id })
        XCTAssertEqual(session.inactivityDeadline, deadline, "Another program's save is not activity")
        XCTAssertEqual(session.lockCycleID, cycle)
        XCTAssertTrue(states.isEmpty, "The window never leaves the unlocked state")
        XCTAssertEqual(session.resolvedPassword(for: entry), password, "Values read before the reload stay readable")

        // The next save builds on the new version instead of meeting a conflict.
        try session.createGroup(named: "Here", in: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(session.rootGroup)))
        try await session.save()
        XCTAssertNil(session.saveConflict)
        XCTAssertTrue(try titles(in: session).contains("From elsewhere"))
    }

    func testAnEntryDeletedElsewhereIsNoLongerSelected() async throws {
        let session = try await openSession()
        let entry = try XCTUnwrap(session.rootGroup?.allEntries.first)
        session.revealEntry(entry.id)
        let deadline = session.inactivityDeadline
        try await editElsewhere { try $0.apply(.deleteEntry(entryID: entry.id, sendToRecycleBin: false)) }
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertTrue(adopted)
        XCTAssertNil(session.workspace.selectedEntryID)
        XCTAssertEqual(session.inactivityDeadline, deadline)
    }

    func testAnOpenEditorHoldsTheReloadUntilItCloses() async throws {
        let session = try await openSession()
        let entry = try XCTUnwrap(session.rootGroup?.allEntries.first)
        let form = try EntryEditViewModel(editing: entry, sessionKey: XCTUnwrap(session.sessionKey))
        let editor = DatabaseEditorCoordinator(entry: form, database: session)
        editor.activate()
        XCTAssertFalse(session.hasUnsavedEditor)
        try await saveEntryElsewhere()
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adopted, "Not under an open editor, even an unchanged one")
        XCTAssertFalse(try titles(in: session).contains("From elsewhere"))

        editor.deactivate()
        try await wait { try self.titles(in: session).contains("From elsewhere") }
    }

    func testDiscardedEditsLetTheWaitingChangeIn() async throws {
        let session = try await openSession()
        try session.createGroup(named: "Dropped", in: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(session.rootGroup)))
        try await saveEntryElsewhere()
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adopted)
        session.discardDraft()
        try await wait { try self.titles(in: session).contains("From elsewhere") }
    }

    func testAnotherMasterKeyKeepsTheDataAndAsksForANewUnlock() async throws {
        let session = try await openSession()
        let before = try titles(in: session)
        try await editElsewhere(newPassword: "changed elsewhere") { $0 }
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adopted)
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertEqual(try titles(in: session), before)
        XCTAssertTrue(session.localFileNeedsUnlock)
        #if os(macOS)
        let notices = MacDatabaseStatus.make(session: session, presentation: MacWorkspacePresentation()).notices
        XCTAssertEqual(notices.map(\.kind), [.changedKey])
        #endif
        session.lock()
        XCTAssertFalse(session.localFileNeedsUnlock)
    }

    func testDamagedAndMissingFilesNeverAskForANewUnlock() async throws {
        let session = try await openSession()
        let whole = try Data(contentsOf: fileURL)
        let before = try titles(in: session)
        for length in [0, 11, 150, whole.count / 2, whole.count - 1] {
            try whole.prefix(length).write(to: fileURL)
            let adopted = await session.adoptChangedLocalFileIfPossible()
            XCTAssertFalse(adopted, "\(length) bytes")
            XCTAssertFalse(session.localFileNeedsUnlock, "\(length) bytes")
            XCTAssertEqual(try titles(in: session), before)
        }
        try FileManager.default.removeItem(at: fileURL)
        let adopted = await session.adoptChangedLocalFileIfPossible()
        XCTAssertFalse(adopted)
        XCTAssertEqual(try titles(in: session), before)
    }

    #if os(macOS)
    func testAnOpenDatabaseShowsAnotherProgramsSaveByItself() async throws {
        let store = DatabaseSessionStore()
        let session = store.open(try TestDatabaseSupport.makeReference(for: fileURL))
        await session.unlock(password: "testpassword123")
        try await saveEntryElsewhere()
        try await wait { try self.titles(in: session).contains("From elsewhere") }

        // Its own save is not a change to load.
        try session.createGroup(named: "Here", in: TestDatabaseSupport.visibleRootGroupID(in: XCTUnwrap(session.rootGroup)))
        try await session.save()
        let revision = session.contentRevision
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(session.contentRevision, revision)

        session.lock()
        try await saveEntryElsewhere()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(session.state, .locked)
        XCTAssertNil(session.rootGroup)
    }
    #endif

    private func wait(for condition: () throws -> Bool) async throws {
        for _ in 0..<500 where try !condition() { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(try condition())
    }

    private func openSession() async throws -> DatabaseViewModel {
        let session = DatabaseViewModel(databaseReference: try TestDatabaseSupport.makeReference(for: fileURL))
        await session.unlock(password: "testpassword123")
        XCTAssertEqual(session.state, .unlocked)
        return session
    }

    /// What another KeePass program leaves behind: the same file and key, one entry more.
    private func saveEntryElsewhere() async throws {
        try await editElsewhere {
            try $0.apply(.createEntry(
                parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: $0.rootGroup),
                draft: EntryDraftPayload(title: "From elsewhere", password: "secret")
            ))
        }
    }

    private func editElsewhere(newPassword: String? = nil, _ edit: (DatabaseDraft) throws -> DatabaseDraft) async throws {
        let key = KDBXCrypto.compositeKey(password: "testpassword123")
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try KDBXParser.parse(
            data: Data(contentsOf: fileURL), compositeKey: key, sessionKey: sessionKey, kdfPolicy: .mainApp
        )
        let draft = try edit(DatabaseDraft(
            rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey,
            binaryPoolFields: parsed.header.innerHeaderBinaryFields
        ))
        try draft.write(
            compositeKey: newPassword.map { KDBXCrypto.compositeKey(password: $0) } ?? key,
            header: parsed.header, kdfPolicy: .mainApp
        ).write(to: fileURL, options: .atomic)
    }

    private func titles(in session: DatabaseViewModel) throws -> [String] {
        func titles(_ group: KPGroup) -> [String] { group.entries.map(\.title) + group.groups.flatMap(titles) }
        return titles(try XCTUnwrap(session.rootGroup))
    }
}
