import CryptoKit
import KDBXKit
import KDBXXML
import XCTest
@testable import KeeForge

final class ManualOrderDraftTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let past = Date(timeIntervalSince1970: 1_000_000)

    private func entry(_ title: String) -> KPEntry {
        KPEntry(title: title, creationTime: past, lastModificationTime: past, history: [KPEntry(title: "old \(title)")])
    }

    func testMovingKeepsTheOthersInOrderAndIgnoresAMissingSibling() {
        let entries = ["a", "b", "c", "d", "e"].map(entry)
        func moved(_ picked: [Int], _ placement: SiblingPlacement) -> String {
            entries.moving(Set(picked.map { entries[$0].id }), to: placement).map(\.title).joined()
        }
        XCTAssertEqual(moved([3], .before(entries[0].id)), "dabce")
        XCTAssertEqual(moved([0], .after(entries[4].id)), "bcdea")
        XCTAssertEqual(moved([4, 0], .after(entries[2].id)), "bcaed", "Several land together in their present order")
        XCTAssertEqual(moved([1, 2], .before(entries[2].id)), "abcde")
        XCTAssertEqual(moved([1], .before(UUID())), "abcde")

        let twin = entry("x")
        XCTAssertEqual([twin, entries[0], twin].moving([twin.id], to: .after(entries[0].id)).map(\.title), ["a", "x", "x"],
                       "Two rows sharing an ID are both kept")
    }

    func testOnlyTheOrderChangesAndItSurvivesTheFile() throws {
        let compositeKey = KDBXCrypto.compositeKey(password: "order")
        let entries = ["a", "b", "c"].map(entry)
        let bin = KPGroup(name: "Recycle Bin", entries: [entry("gone")])
        let first = KPGroup(name: "First", entries: [entry("inner")], groups: [KPGroup(name: "Nested")], lastModificationTime: past)
        let second = KPGroup(name: "Second", lastModificationTime: past)
        let root = KPGroup(name: "Root", entries: entries, groups: [first, bin, second], lastModificationTime: past,
                           recycleBinUUID: bin.id)
        let draft = DatabaseDraft(rootGroup: root, meta: KPMeta(recycleBin: .group(bin.id)), sessionKey: sessionKey)
        let before = try written(draft, compositeKey)
        // Preserved elements between the entries, between the groups and at the end.
        let marked = before.rootGroup
        marked.unknownXML.append(xml: "<Alpha></Alpha>", insertionIndex: 2)
        let reordered = try DatabaseDraft(rootGroup: marked, meta: before.meta, sessionKey: sessionKey)
            .apply(.reorderEntries(entryIDs: [entries[2].id], placement: .before(entries[0].id)))
            .apply(.reorderGroup(groupID: second.id, placement: .before(first.id)))

        let after = try written(reordered, compositeKey)
        XCTAssertEqual(after.rootGroup.entries.map(\.title), ["c", "a", "b"])
        XCTAssertEqual(after.rootGroup.groups.map(\.name), ["Second", "First", "Recycle Bin"])
        XCTAssertEqual(after.rootGroup.allEntries.count, 5)
        XCTAssertEqual(after.rootGroup.groups[1].groups.map(\.name), ["Nested"])
        XCTAssertEqual(after.rootGroup.entries.map(\.lastModificationTime), [past, past, past])
        XCTAssertEqual(after.rootGroup.entries.map(\.locationChanged), before.rootGroup.entries.map(\.locationChanged))
        XCTAssertEqual(after.rootGroup.entries.map(\.history.count), [1, 1, 1])
        XCTAssertEqual(after.rootGroup.lastModificationTime, before.rootGroup.lastModificationTime)
        XCTAssertEqual(after.rootGroup.groups[0].lastModificationTime, past)
        XCTAssertEqual(after.rootGroup.unknownXML, marked.unknownXML, "The preserved elements stay where they were")
    }

    func testAnEditWhoseSiblingIsGoneOrMovedAwayChangesNothing() throws {
        let entries = ["a", "b"].map(entry)
        let other = entry("other")
        let root = KPGroup(name: "Root", entries: entries, groups: [KPGroup(name: "Sub", entries: [other])])
        let draft = DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
        let edits: [EntryEdit] = [
            .reorderEntries(entryIDs: [entries[1].id], placement: .before(UUID())),
            .reorderEntries(entryIDs: [entries[1].id], placement: .before(other.id)),
            .reorderGroup(groupID: UUID(), placement: .before(root.groups[0].id)),
        ]
        for edit in edits {
            let updated = try draft.apply(edit)
            XCTAssertEqual(updated.rootGroup.entries.map(\.title), ["a", "b"])
            XCTAssertEqual(updated.rootGroup.groups[0].entries.map(\.title), ["other"])
        }
    }

    func testAMergeKeepsThisCopysOrder() throws {
        let entries = ["a", "b", "c"].map(entry)
        let local = DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: entries), meta: KPMeta(), sessionKey: sessionKey)
        let remote = try local.apply(.createEntry(parentGroupID: local.rootGroup.id, draft: EntryDraftPayload(title: "new")))
        let mine = try local.apply(.reorderEntries(entryIDs: [entries[2].id], placement: .before(entries[0].id)))
        let merged = try KDBXMerger.merge(
            local: .init(rootGroup: mine.rootGroup, meta: mine.meta), remote: .init(rootGroup: remote.rootGroup, meta: remote.meta),
            sessionKey: sessionKey
        )
        XCTAssertEqual(merged.rootGroup.entries.map(\.title), ["c", "a", "b", "new"])
    }

    /// The draft as another opening of its file reads it.
    private func written(_ draft: DatabaseDraft, _ compositeKey: SymmetricKey) throws -> (rootGroup: KPGroup, meta: KPMeta) {
        let data = try KDBXWriter.write(
            rootGroup: draft.rootGroup, meta: draft.meta, compositeKey: compositeKey,
            freshHeader: KDBXContainerWriter.FreshHeaderConfiguration(
                cipher: .aes256CBC, kdfParameters: KDBXCompatibilitySupport.fastArgon2idParameters(), innerHeaderBinaryFields: []
            ),
            sessionKey: sessionKey
        )
        let read = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: compositeKey, sessionKey: sessionKey)
        return (read.rootGroup, read.meta)
    }
}

#if os(macOS)
@MainActor
final class MacManualOrderTests: XCTestCase {
    private struct Tree {
        let entries = ["Cherry", "Apple", "Banana", "Date"].map { KPEntry(title: $0) }
        let work: KPGroup
        let home = KPGroup(name: "Home")
        let bin: KPGroup
        let root: KPGroup

        init() {
            work = KPGroup(name: "Work", entries: entries)
            bin = KPGroup(name: "Recycle Bin", entries: [KPEntry(title: "Gone"), KPEntry(title: "Lost")])
            root = KPGroup(name: "Root", groups: [work, bin, home], recycleBinUUID: bin.id)
        }
    }

    private static let sortDefaultsKeys = ["KeeForge.sortOrder", "KeeForge.sortAscending"]
    private var savedSortDefaults: [String: Any] = [:]

    override func setUp() async throws {
        try await super.setUp()
        savedSortDefaults = Self.sortDefaultsKeys.reduce(into: [:]) { $0[$1] = UserDefaults.standard.object(forKey: $1) }
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
    }

    override func tearDown() async throws {
        for key in Self.sortDefaultsKeys {
            UserDefaults.standard.set(savedSortDefaults[key], forKey: key)
        }
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    private func makeSession(_ tree: Tree) async throws -> DatabaseViewModel {
        let created = try await DatabaseCreationService.create(request: DatabaseCreationRequest(
            displayName: "Order", destination: .appOnlyAcknowledged, password: "manual order password"
        ))
        let session = DatabaseViewModel(createdDatabase: created)
        session.draft = DatabaseDraft(rootGroup: tree.root, meta: KPMeta(recycleBin: .group(tree.bin.id)),
                                      sessionKey: try XCTUnwrap(session.sessionKey))
        session.sortOrder = .databaseOrder
        session.workspace.selectedGroupID = tree.work.id
        return session
    }

    private func titles(_ session: DatabaseViewModel) -> [String] {
        MacEntryListSnapshot.make(session: session).rows.map(\.title)
    }

    private func settle(_ session: DatabaseViewModel) async throws {
        for _ in 0..<500 where session.isDirty || session.isSaving { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(session.isDirty)
    }

    func testCommandsMoveTheSelectedEntriesOneStepAndSave() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let commands = MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation())
        session.workspace.selectedEntryID = tree.entries[0].id
        XCTAssertFalse(commands.canMove(.up))
        XCTAssertTrue(commands.canMove(.down))
        XCTAssertNil(commands.manualOrderHint)
        commands.move(.down)
        XCTAssertEqual(titles(session), ["Apple", "Cherry", "Banana", "Date"])
        XCTAssertEqual(session.workspace.selectedEntryID, tree.entries[0].id)
        try await settle(session)

        session.workspace.setEntrySelection([tree.entries[2].id, tree.entries[3].id])
        XCTAssertFalse(commands.canMove(.down))
        commands.move(.up)
        XCTAssertEqual(titles(session), ["Apple", "Banana", "Date", "Cherry"])
        try await settle(session)
        XCTAssertEqual(session.group(withID: tree.work.id)?.entries.map(\.history.count), [0, 0, 0, 0])
    }

    func testOtherSortOrdersListsAndTheBinOfferNoManualOrder() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let presentation = MacWorkspacePresentation()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        session.workspace.selectedEntryID = tree.entries[1].id
        XCTAssertTrue(commands.canMove(.up))
        for order in DatabaseViewModel.SortOrder.allCases where order != .databaseOrder {
            session.sortOrder = order
            XCTAssertFalse(commands.canMove(.up) || commands.canMove(.down), order.rawValue)
            XCTAssertNotNil(commands.manualOrderHint)
        }
        session.sortOrder = .databaseOrder
        session.workspace.selectedCollection = .allEntries
        session.workspace.selectedEntryID = tree.entries[1].id
        XCTAssertFalse(commands.canMove(.up) || commands.canMove(.down))
        session.workspace.selectedGroupID = tree.bin.id
        session.workspace.selectedEntryID = tree.bin.entries[1].id
        XCTAssertFalse(commands.canMove(.up) || commands.canMove(.down))
        XCTAssertNil(MacManualOrder(session: session, presentation: presentation).listedGroup)
    }

    func testGroupsStepOverTheHiddenRecycleBin() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let presentation = MacWorkspacePresentation()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertNil(session.workspace.selectedEntryID)
        XCTAssertFalse(commands.canMove(.up))
        commands.move(.down)
        XCTAssertEqual(session.currentRootGroup?.groups.map(\.name), ["Recycle Bin", "Home", "Work"])
        try await settle(session)
        XCTAssertFalse(commands.canMove(.down))
        commands.move(.up)
        XCTAssertEqual(session.currentRootGroup?.groups.map(\.name), ["Recycle Bin", "Work", "Home"])
        XCTAssertEqual(session.group(withID: tree.bin.id)?.entries.count, 2)
        try await settle(session)
        session.workspace.selectedGroupID = tree.root.id
        XCTAssertFalse(commands.canMove(.up) || commands.canMove(.down))
    }

    func testARowDropsBetweenRowsOnlyInDatabaseOrder() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let presentation = MacWorkspacePresentation()
        let order = MacManualOrder(session: session, presentation: presentation)
        let picked: Set<UUID> = [tree.entries[0].id, tree.entries[2].id]
        XCTAssertNil(order.placement(ofEntries: [tree.entries[0].id], aboveRow: 0))
        XCTAssertNil(order.placement(ofEntries: [tree.entries[0].id], aboveRow: 1), "Its own place")
        XCTAssertNil(order.placement(ofEntries: [tree.bin.entries[0].id], aboveRow: 1), "Not in this list")
        XCTAssertNil(order.placement(ofEntries: picked, aboveRow: 9))
        XCTAssertEqual(order.placement(ofEntries: picked, aboveRow: 2), .before(tree.entries[3].id))
        session.sortOrder = .title
        XCTAssertNil(order.placement(ofEntries: picked, aboveRow: 4))
        session.sortOrder = .databaseOrder
        XCTAssertTrue(order.moveEntries(picked, to: order.placement(ofEntries: picked, aboveRow: 4)))
        XCTAssertEqual(titles(session), ["Apple", "Date", "Cherry", "Banana"])
        try await settle(session)
    }
}
#endif
