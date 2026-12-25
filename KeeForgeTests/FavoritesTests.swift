import CryptoKit
import XCTest
@testable import KeeForge

final class FavoriteDraftTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)

    private func draft(_ entries: [KPEntry], meta: KPMeta = KPMeta()) -> DatabaseDraft {
        DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: entries), meta: meta, sessionKey: sessionKey)
    }

    func testAddingKeepsOtherTagsAndRecordsOneTrackedEdit() throws {
        let past = Date(timeIntervalSince1970: 1_000)
        let entry = KPEntry(title: "Mail", tags: ["Work", "work", "Zed"], lastModificationTime: past)
        let updated = try draft([entry]).apply(.setEntryFavorite(entryID: entry.id, isFavorite: true))

        let result = try XCTUnwrap(updated.rootGroup.entries.first)
        XCTAssertEqual(result.tags, ["Work", "work", "Zed", "Favorite"])
        XCTAssertTrue(result.isFavorite)
        XCTAssertTrue(result.hasTagsElement)
        XCTAssertEqual(result.history.map(\.tags), [["Work", "work", "Zed"]])
        XCTAssertEqual(result.history.first?.lastModificationTime, past)
        XCTAssertGreaterThan(try XCTUnwrap(result.lastModificationTime), past)
        XCTAssertEqual(result.title, "Mail")
    }

    func testRemovingDropsEverySpellingAndNothingElse() throws {
        let entry = KPEntry(title: "Mail", tags: ["favorite", "Favorites", " FAVORITE ", "Work"])
        XCTAssertTrue(entry.isFavorite)
        let updated = try draft([entry]).apply(.setEntryFavorite(entryID: entry.id, isFavorite: false))
        XCTAssertEqual(updated.rootGroup.entries.first?.tags, ["Favorites", "Work"])
        XCTAssertFalse(try XCTUnwrap(updated.rootGroup.entries.first).isFavorite)
    }

    func testAnEntryAlreadyInThatStateIsUntouched() throws {
        let past = Date(timeIntervalSince1970: 1_000)
        let favorite = KPEntry(title: "A", tags: ["fAvorite"], lastModificationTime: past)
        let plain = KPEntry(title: "B", tags: ["Favorites"], lastModificationTime: past)
        let updated = try draft([favorite, plain])
            .apply(.setEntryFavorite(entryID: favorite.id, isFavorite: true))
            .apply(.setEntryFavorite(entryID: plain.id, isFavorite: false))
        let entries = updated.rootGroup.entries
        XCTAssertEqual(entries.map(\.tags), [["fAvorite"], ["Favorites"]])
        XCTAssertEqual(entries.map(\.history.count), [0, 0])
        XCTAssertEqual(entries.map(\.lastModificationTime), [past, past])
        XCTAssertThrowsError(try draft([]).apply(.setEntryFavorite(entryID: plain.id, isFavorite: true)))
    }
}

#if os(macOS)
@MainActor
final class MacFavoritesTests: XCTestCase {
    private struct Tree {
        let first = KPEntry(title: "First", tags: ["Work"])
        let second = KPEntry(title: "Second", tags: ["favorite"])
        let third = KPEntry(title: "Third")
        let gone = KPEntry(title: "Gone", tags: ["Favorite"])
        let work: KPGroup
        let bin: KPGroup
        let root: KPGroup

        init(groupTags: [String] = []) {
            work = KPGroup(name: "Work", tags: groupTags, entries: [first, second, third])
            bin = KPGroup(name: "Recycle Bin", entries: [gone])
            root = KPGroup(name: "Root", groups: [work, bin], recycleBinUUID: bin.id)
        }
    }

    override func setUp() async throws {
        try await super.setUp()
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
    }

    override func tearDown() async throws {
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
        try await super.tearDown()
    }

    private func makeSession(_ tree: Tree) async throws -> DatabaseViewModel {
        let created = try await DatabaseCreationService.create(request: DatabaseCreationRequest(
            displayName: "Favorites", destination: .appOnlyAcknowledged, password: "favorites password"
        ))
        let session = DatabaseViewModel(createdDatabase: created)
        session.draft = DatabaseDraft(rootGroup: tree.root, meta: KPMeta(recycleBin: .group(tree.bin.id)),
                                      sessionKey: try XCTUnwrap(session.sessionKey))
        return session
    }

    func testTheSidebarListsLiveFavoritesAndHidesTheirTag() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        XCTAssertEqual(session.favoriteEntries.map(\.id), [tree.second.id], "The bin's favorite is left out")
        XCTAssertEqual(session.collectionCounts[.favorites], 1)
        let snapshot = MacSidebarSnapshot.make(session: session)
        XCTAssertEqual(snapshot.section(.library)?.nodes.last?.id, .collection(.favorites))
        XCTAssertEqual(snapshot.section(.library)?.nodes.last?.count, 1)
        XCTAssertEqual(snapshot.section(.tags)?.nodes.map(\.title), ["Work"])
        XCTAssertEqual(session.allTags.sorted(), ["Work", "favorite"], "Still an ordinary tag elsewhere")

        session.workspace.selectedCollection = .favorites
        let list = MacEntryListSnapshot.make(session: session)
        XCTAssertEqual(list.rows.map(\.id), [tree.second.id])
        XCTAssertEqual(list.rows.map(\.isFavorite), [true])
        try session.setFavorite(false, entryIDs: [tree.second.id])
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noFavorites)
    }

    func testATagInheritedFromAGroupStaysInTheTagsSection() async throws {
        let session = try await makeSession(Tree(groupTags: ["Favorite"]))
        XCTAssertEqual(session.favoriteEntries.count, 1, "A group's tag makes no favorites")
        XCTAssertFalse(session.favoritesCover(tag: "Favorite"))
        XCTAssertEqual(MacSidebarSnapshot.make(session: session).section(.tags)?.nodes.map(\.title), ["Favorite", "Work"])
    }

    func testSeveralEntriesToggleTogetherAsOneChange() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let commands = MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation())
        XCTAssertFalse(commands.canToggleFavorite, "Nothing selected")
        let picks: Set<UUID> = [tree.first.id, tree.second.id]
        session.workspace.selectedGroupID = tree.work.id
        session.workspace.setEntrySelection(picks)

        XCTAssertEqual(commands.favoriteTitle, String(localized: "Add to Favorites"), "Not all of them are favorites yet")
        commands.toggleFavorite()
        XCTAssertEqual(Set(session.favoriteEntries.map(\.id)), picks)
        XCTAssertEqual(session.entry(withID: tree.second.id)?.history.count, 0, "Already a favorite")
        XCTAssertEqual(session.workspace.entrySelection, picks)
        XCTAssertEqual(commands.favoriteTitle, String(localized: "Remove from Favorites"))
        commands.toggleFavorite()
        XCTAssertEqual(session.favoriteEntries, [])
        XCTAssertEqual(session.entry(withID: tree.first.id)?.tags, ["Work"])
        await session.saveHandlingError()
        XCTAssertNil(session.saveError)
    }

    func testRecycledEntriesReadOnlyDatabasesAndTheOpenEditorRefuse() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        XCTAssertFalse(try session.setFavorite(false, entryIDs: [tree.gone.id]))
        XCTAssertFalse(EntryRowActions(entryID: tree.gone.id, session: session).canFavorite)

        let presentation = MacWorkspacePresentation()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        session.workspace.selectedEntryID = tree.first.id
        XCTAssertTrue(commands.canToggleFavorite)
        presentation.beginEntryEdit(entryID: tree.first.id, in: session)
        XCTAssertFalse(commands.canToggleFavorite)
        presentation.closeEntryEditor()

        session.setReadOnly(true)
        XCTAssertFalse(commands.canToggleFavorite)
        XCTAssertThrowsError(try session.setFavorite(true, entryIDs: [tree.first.id]))
        XCTAssertFalse(try XCTUnwrap(session.entry(withID: tree.first.id)).isFavorite)
    }
}
#endif
