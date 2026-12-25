import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// Another program saves a YubiKey database that is open here. KeePassXC gives
/// the file a new KDF salt on every save, so the open session's answer no
/// longer fits and the YubiKey has to answer again. Nothing may be lost or
/// overwritten, whether it does or not.
@MainActor
final class HardwareKeyChangedFileTests: XCTestCase {
    private let slot = HardwareKeyConfiguration(transport: .nfc, slot: .two)
    private var fixture: KDBXTestFixture { .challengeResponse }
    private var folder: URL!
    private var fileURL: URL!
    private var reference: DatabaseReference!
    private var key = ScriptedYubiKey()

    override func setUp() async throws {
        try await super.setUp()
        DatabaseListStore.clearAll()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        fileURL = folder.appendingPathComponent("yubikey.kdbx")
        try FileManager.default.copyItem(at: fixture.url(in: Bundle(for: Self.self)), to: fileURL)
        reference = try TestDatabaseSupport.makeReference(for: fileURL)
        reference.hardwareKey = slot
        DatabaseListStore.testUpsert(reference)
        key = ScriptedYubiKey()
    }

    override func tearDown() async throws {
        DatabaseListStore.clearAll()
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    func testMergingAConflictCopyFileAsksTheYubiKeyOnce() async throws {
        let session = try await openSession()
        let original = try Data(contentsOf: fileURL)
        try saveElsewhere()
        let conflictCopy = try Data(contentsOf: fileURL)
        try original.write(to: fileURL, options: .atomic)
        try addEntry("From here", to: session)
        try await session.save()

        let prepared = try await session.prepareFileMerge(encryptedData: conflictCopy)
        XCTAssertEqual(key.requests, 2)
        _ = try await session.commitFileMerge(prepared)
        XCTAssertEqual(key.requests, 2, "The save keeps the open file's challenge")
        try await assertFileHolds(["From here", "From elsewhere"])
    }

    // MARK: - Nothing unsaved

    func testANewSaltIsAnnouncedAndOpensOnlyWhenAsked() async throws {
        let session = try await openSession()
        try saveElsewhere()

        let adopted = await session.adoptChangedLocalFileIfPossible()

        XCTAssertFalse(adopted)
        XCTAssertTrue(session.changedFileAwaitsHardwareKey)
        XCTAssertEqual(key.requests, 1, "Coming back to the app must not make the key flash")
        XCTAssertFalse(titles(in: session).contains("From elsewhere"))

        await session.openChangedFileWithHardwareKey()

        XCTAssertEqual(key.requests, 2)
        XCTAssertFalse(session.changedFileAwaitsHardwareKey)
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertTrue(titles(in: session).contains("From elsewhere"))

        // The session now holds the new copy's key: a save asks nothing and keeps its salt.
        let salted = try Data(contentsOf: fileURL)
        try addEntry("After the reload", to: session)
        try await session.save()
        XCTAssertEqual(key.requests, 2)
        let saved = try Data(contentsOf: fileURL)
        XCTAssertEqual(try ChallengeResponseKey.challenge(forDatabase: saved), try ChallengeResponseKey.challenge(forDatabase: salted))
        try await assertFileHolds(["From elsewhere", "After the reload"])
    }

    func testTheSameSaltIsShownWithoutTheYubiKey() async throws {
        let session = try await openSession()
        try saveElsewhere(rotatingSalt: false)

        let adopted = await session.adoptChangedLocalFileIfPossible()

        XCTAssertTrue(adopted)
        XCTAssertEqual(key.requests, 1)
        XCTAssertTrue(titles(in: session).contains("From elsewhere"))
    }

    func testAFailedReloadKeepsTheOpenVersionAndSaysWhy() async throws {
        let session = try await openSession()
        try saveElsewhere()
        await session.adoptChangedLocalFileIfPossible()

        key.failure = .notConnected
        await session.openChangedFileWithHardwareKey()
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertTrue(session.changedFileAwaitsHardwareKey)
        XCTAssertEqual(session.changedFileFailure, DatabaseOpenFailure.message(for: .notConnected))

        key.failure = nil
        key.secret = Data("another key's secret".utf8)
        await session.openChangedFileWithHardwareKey()
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertFalse(titles(in: session).contains("From elsewhere"))
        XCTAssertNotNil(session.changedFileFailure)

        key.secret = YubiKeyEmulator.fixtureSecret
        await session.openChangedFileWithHardwareKey()
        XCTAssertTrue(titles(in: session).contains("From elsewhere"))
        XCTAssertNil(session.changedFileFailure)
    }

    func testCancelAndLockEndTheWait() async throws {
        let session = try await openSession()
        try saveElsewhere()
        await session.adoptChangedLocalFileIfPossible()

        key.waitsForTouch = true
        let cancelled = Task { await session.openChangedFileWithHardwareKey() }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        session.cancelHardwareKeyRequest()
        await cancelled.value
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertFalse(session.isAwaitingHardwareKeyWhileOpen)
        XCTAssertTrue(session.changedFileAwaitsHardwareKey)
        XCTAssertNil(session.changedFileFailure, "The user knows they cancelled")

        let locked = Task { await session.openChangedFileWithHardwareKey() }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        session.lock()
        await locked.value
        XCTAssertEqual(session.state, .locked)
        XCTAssertNil(session.rootGroup)
        XCTAssertNil(session.openTimeSHA512)
        XCTAssertFalse(session.changedFileAwaitsHardwareKey)
        XCTAssertEqual(key.cancelledRequests, 2, "Both requests ended on the key too")
    }

    func testAnEditMadeDuringTheWaitIsKept() async throws {
        let session = try await openSession()
        try saveElsewhere()
        await session.adoptChangedLocalFileIfPossible()
        key.waitsForTouch = true

        let reload = Task { await session.openChangedFileWithHardwareKey() }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        try addEntry("Typed meanwhile", to: session)
        key.touch()
        await reload.value

        XCTAssertTrue(session.isDirty)
        XCTAssertTrue(titles(in: session).contains("Typed meanwhile"))
        XCTAssertFalse(titles(in: session).contains("From elsewhere"), "The edit waits for the merge")
    }

    // MARK: - Unsaved changes

    func testMergeAsksTheYubiKeyAndKeepsBothSides() async throws {
        let session = try await conflictedSession()

        try await session.mergeAndSave()

        XCTAssertNil(session.mergeFailure)
        XCTAssertNil(session.saveConflict)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(key.requests, 2)
        try await assertFileHolds(["From elsewhere", "Mine"])

        try addEntry("Later", to: session)
        try await session.save()
        XCTAssertEqual(key.requests, 2, "The session took over the merged file's key")
        try await assertFileHolds(["From elsewhere", "Mine", "Later"])
    }

    func testMergeWithoutTheYubiKeyLosesNothing() async throws {
        let session = try await conflictedSession()
        let elsewhere = try Data(contentsOf: fileURL)
        key.failure = .notConnected

        try await session.mergeAndSave()

        XCTAssertEqual(session.mergeFailure, .hardwareKeyUnanswered)
        XCTAssertNotNil(session.saveConflict)
        XCTAssertTrue(titles(in: session).contains("Mine"))
        XCTAssertEqual(try Data(contentsOf: fileURL), elsewhere)

        session.dismissMergeFailure()
        key.failure = nil
        try await session.mergeAndSave()
        try await assertFileHolds(["From elsewhere", "Mine"])
    }

    func testLockDuringAMergesWaitWritesNothing() async throws {
        let session = try await conflictedSession()
        let elsewhere = try Data(contentsOf: fileURL)
        key.waitsForTouch = true

        let merge = Task { try await session.mergeAndSave() }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        session.lock()
        _ = await merge.result

        XCTAssertEqual(session.state, .locked)
        XCTAssertNil(session.rootGroup)
        XCTAssertNil(session.mergeFailure)
        XCTAssertEqual(try Data(contentsOf: fileURL), elsewhere)
        XCTAssertEqual(key.cancelledRequests, 1)
    }

    func testConflictCopyNeedsNoYubiKeyAndOpensWithIt() async throws {
        let session = try await conflictedSession()
        let elsewhere = try Data(contentsOf: fileURL)
        key.failure = .notConnected

        try await session.saveAsConflictCopy()

        XCTAssertEqual(key.requests, 1)
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(try Data(contentsOf: fileURL), elsewhere)
        let copy = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent != fileURL.lastPathComponent && $0.pathExtension == "kdbx" })
        let opened = try open(Data(contentsOf: copy))
        XCTAssertTrue(opened.rootGroup.allEntries.contains { $0.title == "Mine" })
    }

    func testReloadAsksFirstAndKeepsTheDraftWhenTheKeyIsAway() async throws {
        let session = try await conflictedSession()
        key.failure = .notConnected
        do {
            try await session.reloadDiscardingDraft()
            XCTFail("Expected notConnected")
        } catch {
            XCTAssertEqual(error as? HardwareKeyError, .notConnected)
        }
        XCTAssertEqual(session.state, .unlocked)
        XCTAssertNotNil(session.saveConflict)
        XCTAssertTrue(titles(in: session).contains("Mine"))

        key.failure = nil
        try await session.reloadDiscardingDraft()
        XCTAssertFalse(session.isDirty)
        XCTAssertTrue(titles(in: session).contains("From elsewhere"))
        XCTAssertFalse(titles(in: session).contains("Mine"))
        try addEntry("After the reload", to: session)
        try await session.save()
        XCTAssertEqual(key.requests, 3, "One unlock, one failed try, one reload; the save asks nothing")
        try await assertFileHolds(["From elsewhere", "After the reload"])
    }

    // MARK: - Master key change

    func testLockStopsAMasterKeyChangeThatWaitsForTheYubiKey() async throws {
        let session = try await openSession()
        let original = try Data(contentsOf: fileURL)
        key.waitsForTouch = true

        let change = Task {
            try await session.changeMasterKey(newPassword: "new", newKeyFileData: nil, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        session.lock()
        _ = await change.result

        XCTAssertEqual(key.cancelledRequests, 1, "A lock must not leave the key waiting for a touch")
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
    }

    func testAnEditDuringTheWaitStopsAMasterKeyChange() async throws {
        let session = try await openSession()
        let original = try Data(contentsOf: fileURL)
        key.waitsForTouch = true

        let change = Task {
            try await session.changeMasterKey(newPassword: "new", newKeyFileData: nil, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        try addEntry("Mine", to: session)
        key.touch()

        do {
            try await change.value
            XCTFail("Expected unsavedChanges")
        } catch {
            guard case DatabaseViewModel.RekeyError.unsavedChanges = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), original)
        XCTAssertTrue(titles(in: session).contains("Mine"))
    }

    func testAMasterKeyChangeMovesTheSessionToTheNewKeys() async throws {
        let session = try await openSession()
        try await session.changeMasterKey(newPassword: "new", newKeyFileData: nil, newKeyFileBookmarkData: nil, newKeyFileFilename: nil)
        try saveElsewhere(password: "new")
        await session.adoptChangedLocalFileIfPossible()

        await session.openChangedFileWithHardwareKey()

        XCTAssertTrue(titles(in: session).contains("From elsewhere"))
    }

    func testNewEncryptionSettingsKeepTheSaltTheYubiKeyAnswered() async throws {
        let session = try await openSession()
        let original = try Data(contentsOf: fileURL)

        try await session.changeEncryptionSettings(
            cipher: DatabaseCreationCipher.allCases.last, keyDerivation: .argon2id(.balanced), isCompressed: nil)

        XCTAssertEqual(key.requests, 1)
        let changed = try Data(contentsOf: fileURL)
        XCTAssertNotEqual(changed, original)
        XCTAssertEqual(try ChallengeResponseKey.challenge(forDatabase: changed), try ChallengeResponseKey.challenge(forDatabase: original))
        XCTAssertFalse(try open(changed).rootGroup.allEntries.isEmpty)
    }

    // MARK: - Mac window

    #if os(macOS)
    func testTheWindowOffersTheNewVersionAndTheTouch() async throws {
        let session = try await openSession()
        let presentation = MacWorkspacePresentation()
        func notice() -> MacDatabaseStatus.Notice? {
            MacDatabaseStatus.make(session: session, presentation: presentation).notices.first { $0.kind == .hardwareKey }
        }
        XCTAssertNil(notice())
        try saveElsewhere()
        await session.adoptChangedLocalFileIfPossible()
        XCTAssertEqual(notice()?.action, .openChangedFile)

        key.waitsForTouch = true
        let reload = Task { await session.openChangedFileWithHardwareKey() }
        try await waitUntil { session.isAwaitingHardwareKeyWhileOpen }
        XCTAssertEqual(notice()?.action, .cancelHardwareKeyRequest)
        XCTAssertEqual(notice()?.text, HardwareKeyService.prompt(for: .usb))
        key.touch()
        await reload.value
        XCTAssertNil(notice())
    }
    #endif

    // MARK: - Helpers

    private func openSession() async throws -> DatabaseViewModel {
        let key = key
        let session = DatabaseViewModel(
            databaseReference: reference,
            biometricCompositeKeyOperation: { _, _ in throw KeychainService.KeychainError.retrieveFailed(errSecItemNotFound) },
            hardwareKeyResponseOperation: { challenge, _ in try await key.respond(challenge) },
            hardwareKeyTransportsProvider: { [.nfc] }
        )
        await session.unlock(password: fixture.password)
        XCTAssertEqual(session.state, .unlocked)
        return session
    }

    /// "Mine" unsaved here, "From elsewhere" and a new salt in the file, and the save already refused.
    private func conflictedSession() async throws -> DatabaseViewModel {
        let session = try await openSession()
        try saveElsewhere()
        try addEntry("Mine", to: session)
        try await session.save()
        XCTAssertNotNil(session.saveConflict)
        XCTAssertEqual(key.requests, 1)
        return session
    }

    private func addEntry(_ title: String, to session: DatabaseViewModel) throws {
        let group = try XCTUnwrap(session.visibleRootGroup?.id)
        _ = try session.createEntry(parentGroupID: group, draft: EntryDraftPayload(title: title))
    }

    private func titles(in session: DatabaseViewModel) -> [String] {
        session.currentRootGroup?.allEntries.map(\.title) ?? []
    }

    private func open(_ data: Data, password: String? = nil, sessionKey: SymmetricKey = SymmetricKey(size: .bits256)) throws -> KDBXParser.Opened {
        let challenge = try ChallengeResponseKey.challenge(forDatabase: data)
        return try KDBXParser.parse(data: data, compositeKey: try compositeKey(password: password ?? fixture.password, challenge: challenge),
                                    sessionKey: sessionKey, kdfPolicy: .mainApp)
    }

    private func compositeKey(password: String, challenge: Data) throws -> SymmetricKey {
        ChallengeResponseKey.compositeKey(preKey: try KDBXCrypto.preKey(password: password, keyFileData: nil),
                                          response: YubiKeyEmulator.response(to: challenge), challenge: challenge)
    }

    /// What KeePassXC leaves behind with the same YubiKey: one entry more, and a new KDF salt.
    private func saveElsewhere(rotatingSalt: Bool = true, password: String? = nil) throws {
        let password = password ?? fixture.password
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try open(Data(contentsOf: fileURL), password: password, sessionKey: sessionKey)
        let draft = try DatabaseDraft(
            rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: sessionKey,
            binaryPoolFields: parsed.header.innerHeaderBinaryFields
        ).apply(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: parsed.rootGroup),
            draft: EntryDraftPayload(title: "From elsewhere", password: "secret")
        ))
        var header = parsed.header
        if rotatingSalt { header.kdfParameters["S"] = .bytes(try SecureRandom.data(count: 32)) }
        let challenge = try ChallengeResponseKey.challenge(forSalt: try XCTUnwrap(header.kdfParameters.bytes("S")))
        try KDBXWriter.write(
            rootGroup: draft.rootGroup, meta: draft.meta, compositeKey: try compositeKey(password: password, challenge: challenge),
            header: header, sessionKey: sessionKey, kdfPolicy: .mainApp
        ).write(to: fileURL)
    }

    /// The file opens with the password and the YubiKey, and holds these entries.
    private func assertFileHolds(_ expected: [String], file: StaticString = #filePath, line: UInt = #line) async throws {
        let titles = try open(Data(contentsOf: fileURL)).rootGroup.allEntries.map(\.title)
        for title in expected { XCTAssertTrue(titles.contains(title), "\(title) is missing", file: file, line: line) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<2_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out")
    }

    /// Answers at once, fails, or waits for `touch()` and honors cancellation.
    @MainActor
    private final class ScriptedYubiKey {
        var secret = YubiKeyEmulator.fixtureSecret
        var failure: HardwareKeyError?
        var waitsForTouch = false
        private var isTouched = false
        private(set) var requests = 0
        private(set) var cancelledRequests = 0

        func touch() { isTouched = true }

        func respond(_ challenge: Data) async throws -> Data {
            requests += 1
            if let failure { throw failure }
            while waitsForTouch, isTouched == false {
                do { try await Task.sleep(for: .milliseconds(5)) } catch {
                    cancelledRequests += 1
                    throw HardwareKeyError.cancelled
                }
            }
            return YubiKeyEmulator.response(to: challenge, secret: secret)
        }
    }
}
