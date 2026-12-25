#if os(macOS)
import AppKit
import XCTest
@testable import KeeForge

@MainActor
final class MacEntryTypesTests: XCTestCase {
    private static let card = "builtin:credit-card"

    private struct Tree {
        let hotel = KPEntry(title: "Hotel booking", username: "guest", iconID: 58, customFields: [
            "_etm_template": "1", "_etm_position_UserName": "1", "_etm_position_City": "0", "_etm_title_City": "City", "_etm_type_City": "Inline", "City": "Kyiv",
        ])
        let stay: KPEntry
        let visa = KPEntry(title: "Visa", customFields: ["KP2A_TemplateId": "builtin:credit-card", "CVV": "1"])
        let mail = KPEntry(title: "Mail", tags: ["Work"])
        let shop = KPEntry(title: "Shop")
        let gone: KPEntry
        let work: KPGroup
        let templates: KPGroup
        let bin: KPGroup
        let root: KPGroup

        init() {
            let link = [EntryType.linkKey: hotel.id.kdbxHexString]
            stay = KPEntry(title: "Stay", customFields: link)
            gone = KPEntry(title: "Gone stay", customFields: link)
            work = KPGroup(name: "Work", entries: [stay, visa, mail, shop])
            templates = KPGroup(name: "Templates", entries: [hotel])
            bin = KPGroup(name: "Recycle Bin", entries: [gone])
            root = KPGroup(name: "Root", groups: [work, templates, bin], recycleBinUUID: bin.id, entryTemplatesGroupUUID: templates.id)
        }

        var meta: KPMeta {
            var meta = KPMeta(recycleBin: .group(bin.id))
            EntryTypeXML.setTemplatesGroup(templates.id, at: .now, in: &meta)
            return meta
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
            displayName: "Types", destination: .appOnlyAcknowledged, password: "types password"
        ))
        let session = DatabaseViewModel(createdDatabase: created)
        session.draft = DatabaseDraft(rootGroup: tree.root, meta: tree.meta, sessionKey: try XCTUnwrap(session.sessionKey))
        return session
    }

    private func type(_ id: String, _ session: DatabaseViewModel) throws -> EntryType {
        try XCTUnwrap(session.entryTypeCatalog.type(withID: id))
    }

    // MARK: - Counting and lists

    func testCountsLeaveOutTheBinAndTheDefinitions() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)

        XCTAssertEqual(session.collectionCounts.allEntries, 4)
        XCTAssertEqual(session.collectionCounts.logins, 2)
        XCTAssertEqual(session.entryTypeCounts, [tree.hotel.id.kdbxHexString: 1, Self.card: 1])
        XCTAssertEqual(session.loginEntries.map(\.title), ["Mail", "Shop"])
        XCTAssertEqual(session.entries(ofTypeID: tree.hotel.id.kdbxHexString).map(\.title), ["Stay"])
        XCTAssertFalse(session.allEntries.contains { $0.id == tree.hotel.id })
        session.searchText = "Hotel booking"
        XCTAssertFalse(MacEntryListSnapshot.make(session: session).rows.contains { $0.id == tree.hotel.id }, "Search leaves it out")
        session.searchText = ""

        let types = try XCTUnwrap(MacSidebarSnapshot.make(session: session).section(.types)).nodes
        XCTAssertEqual(types.map(\.title).prefix(5), [
            DatabaseCollection.logins.title, DatabaseCollection.verificationCodes.title, DatabaseCollection.passkeys.title,
            "Hotel booking", String(localized: "Credit Card"),
        ])
        XCTAssertEqual(types.map(\.count).prefix(5), [2, 0, 0, 1, 1])

        session.workspace.selectedEntryTypeID = tree.hotel.id.kdbxHexString
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title), ["Stay"])
        session.workspace.selectedCollection = .logins
        XCTAssertEqual(Set(MacEntryListSnapshot.make(session: session).rows.map(\.title)), ["Mail", "Shop"])
        XCTAssertNil(session.workspace.selectedEntryTypeID)
        session.workspace.selectedEntryTypeID = "builtin:wifi"
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).emptyState, .noEntriesOfType)
        session.workspace.selectedGroupID = tree.templates.id
        XCTAssertNil(session.workspace.selectedEntryTypeID)
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title), ["Hotel booking"], "Its own group shows it")
    }

    // MARK: - Setting a type

    func testSeveralEntriesTakeAndLoseATypeAsOneChange() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let commands = MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation())
        session.workspace.selectedCollection = .logins
        session.workspace.setEntrySelection([tree.mail.id, tree.shop.id])
        XCTAssertEqual(commands.typeTargets, [tree.mail.id, tree.shop.id])

        XCTAssertTrue(try session.setEntryType(type(Self.card, session), entryIDs: commands.typeTargets))
        let card = try XCTUnwrap(session.entryTypeCatalog.type(withBuiltInID: Self.card))
        XCTAssertNotNil(card.definitionID, "The built-in type now has a definition other apps can read")
        XCTAssertEqual(session.entryTypeCounts[card.id], 3, "The entry linked by the built-in's id follows")
        XCTAssertEqual(session.collectionCounts.logins, 0)
        XCTAssertFalse(try session.setEntryType(card, entryIDs: [tree.mail.id]), "Already a card")

        XCTAssertTrue(try session.setEntryType(nil, entryIDs: [tree.mail.id, tree.hotel.id, tree.gone.id]))
        XCTAssertEqual(session.loginEntries.map(\.id), [tree.mail.id])
        XCTAssertEqual(session.entry(withID: tree.gone.id)?.customFields[EntryType.linkKey], tree.hotel.id.kdbxHexString)
        XCTAssertEqual(session.entry(withID: tree.mail.id)?.tags, ["Work"])
        await session.saveHandlingError()
        XCTAssertNil(session.saveError)
    }

    func testAReadOnlyDatabaseListsTypesAndRefusesEveryChange() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let commands = MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation())
        XCTAssertTrue(commands.canManageTypes)
        session.setReadOnly(true)
        session.workspace.selectedEntryID = tree.mail.id

        XCTAssertFalse(commands.canManageTypes)
        XCTAssertFalse(EntryRowActions(entryID: tree.mail.id, session: session).canSetType)
        XCTAssertEqual(MacSidebarSnapshot.make(session: session).section(.types)?.nodes.count, 10)
        let hotel = try type(tree.hotel.id.kdbxHexString, session)
        XCTAssertThrowsError(try session.setEntryType(hotel, entryIDs: [tree.mail.id]))
        XCTAssertThrowsError(try session.saveEntryType(EntryTypeDraft(name: "Server"), replacing: nil))
        XCTAssertThrowsError(try session.setHidden(true, .collection(.passkeys)))
        XCTAssertThrowsError(try session.removeEntryType(hotel))
    }

    func testANewEntryStartsWithTheSelectedTypeOrTheOneAskedFor() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let presentation = MacWorkspacePresentation()
        session.workspace.selectedEntryTypeID = tree.hotel.id.kdbxHexString
        presentation.beginNewEntry(in: session)
        let form = try XCTUnwrap(presentation.entryEditor).form
        XCTAssertEqual(form.entryType?.name, "Hotel booking")
        XCTAssertEqual(form.username, "guest")
        XCTAssertEqual(form.customFields.map(\.value), ["Kyiv"], "The definition's own values are the defaults")
        presentation.closeEntryEditor()

        presentation.beginNewEntry(ofType: .some(nil), in: session)
        XCTAssertNil(try XCTUnwrap(presentation.entryEditor).form.entryType)
        presentation.closeEntryEditor()
        presentation.beginEntryEdit(entryID: tree.hotel.id, in: session)
        XCTAssertFalse(try XCTUnwrap(presentation.entryEditor).form.offersTypes, "A definition has no type")
    }

    // MARK: - Managing types

    func testATypeIsAddedEditedAndRemovedWithoutTouchingItsEntries() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        var closed = 0
        let model = MacEntryTypesModel(session: session, request: nil) { closed += 1 }
        XCTAssertEqual(model.rows.count, 10)

        model.addType()
        model.form?.name = "Server"
        model.form?.fields[0].label = "Username"
        model.form?.fields.append(.init(label: "Port", isProtected: true))
        model.form?.fields.append(.init())
        model.saveForm()
        XCTAssertNil(model.form)
        XCTAssertNil(model.errorMessage)
        let server = try XCTUnwrap(session.visibleEntryTypes.first { $0.name == "Server" })
        XCTAssertEqual(server.fields.map(\.key), ["UserName", "Port"], "A blank row adds nothing")
        XCTAssertEqual(server.fields.map(\.isProtected), [false, true])
        XCTAssertEqual(session.collectionCounts.allEntries, 4)

        model.addType()
        model.form?.name = "hotel BOOKING"
        model.saveForm()
        XCTAssertNotNil(model.form, "A second type of one name is refused")
        XCTAssertNotNil(model.errorMessage)
        model.endForm()

        let hotelRow = try XCTUnwrap(model.rows.first { $0.title == "Hotel booking" })
        model.remove(hotelRow)
        let hotel = try XCTUnwrap(model.pendingRemoval)
        XCTAssertTrue(model.removalMessage(hotel).contains(String(localized: "Its \(1) entries are kept unchanged and stay in All Entries.")))
        model.cancelRemoval()
        XCTAssertNotNil(session.entryTypeCatalog.type(withID: hotel.id))
        model.remove(hotelRow)
        model.confirmRemoval()
        XCTAssertNil(session.entryTypeCatalog.type(withID: hotel.id))
        XCTAssertTrue(session.isEntryInRecycleBin(entryID: tree.hotel.id))
        XCTAssertEqual(session.entry(withID: tree.stay.id)?.customFields, tree.stay.customFields)
        XCTAssertEqual(session.entry(withID: tree.stay.id)?.history.count, 0)
        XCTAssertEqual(session.loginEntries.count, 3, "Without its type it is a login, as in KeePassWM")
        XCTAssertEqual(closed, 0)
    }

    func testBuiltInTypesAndCollectionsHideAndComeBack() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let model = MacEntryTypesModel(session: session, request: nil) {}
        session.workspace.selectedEntryTypeID = Self.card
        let card = try XCTUnwrap(model.rows.first { $0.id == Self.card })

        model.remove(card)
        model.confirmRemoval()

        XCTAssertEqual(session.workspace.selectedCollection, .allEntries, "The selected row is gone")
        XCTAssertFalse(session.visibleEntryTypes.contains { $0.id == Self.card })
        XCTAssertEqual(model.rows.first { $0.id == Self.card }?.isShown, false)
        XCTAssertEqual(session.entry(withID: tree.visa.id)?.customFields, tree.visa.customFields)
        XCTAssertEqual(session.collectionCounts.logins, 2, "Its entries stay cards")

        session.workspace.selectedCollection = .passkeys
        model.setShown(false, try XCTUnwrap(model.rows.first { $0.title == DatabaseCollection.passkeys.title }))
        XCTAssertEqual(session.workspace.selectedCollection, .allEntries)
        XCTAssertFalse(MacWorkspaceCommands(session: session, presentation: MacWorkspacePresentation()).canShow(.passkeys))
        XCTAssertEqual(MacSidebarSnapshot.make(session: session).section(.types)?.nodes.map(\.id).prefix(2),
                       [.collection(.logins), .collection(.verificationCodes)])

        for row in model.rows where row.isShown == false { model.setShown(true, row) }
        XCTAssertEqual(MacSidebarSnapshot.make(session: session).section(.types)?.nodes.count, 10)
        await session.saveHandlingError()
        XCTAssertNil(session.saveError)
    }

    func testEditingABuiltInTypeKeepsItsPlaceAndRenamingItHidesTheOriginal() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        let model = MacEntryTypesModel(session: session, request: .edit(typeID: Self.card)) {}
        XCTAssertEqual(model.form?.fields.count, 6)
        model.form?.fields.removeLast()
        model.saveForm()
        let edited = try XCTUnwrap(session.entryTypeCatalog.type(withBuiltInID: Self.card))
        XCTAssertEqual(edited.name, "Credit Card")
        XCTAssertEqual(edited.fields.count, 5)
        XCTAssertEqual(session.entryType(of: try XCTUnwrap(session.entry(withID: tree.visa.id)))?.id, edited.id)

        model.edit(edited)
        model.form?.name = "Bank card"
        model.saveForm()
        XCTAssertEqual(session.visibleEntryTypes.map(\.name).prefix(2), ["Bank card", "Hotel booking"])
        XCTAssertFalse(session.visibleEntryTypes.contains { $0.name == "Credit Card" })

        model.addType()
        model.form?.name = "Credit card"
        model.saveForm()
        XCTAssertTrue(session.visibleEntryTypes.contains { $0.builtInID == Self.card }, "Its name brings it back")
    }

    func testASheetOpenedForOneTypeClosesWithIt() async throws {
        let session = try await makeSession(Tree())
        var closed = 0
        MacEntryTypesModel(session: session, request: .new) { closed += 1 }.endForm()
        MacEntryTypesModel(session: session, request: .remove(typeID: Self.card)) { closed += 1 }.cancelRemoval()
        XCTAssertEqual(closed, 2)
        XCTAssertNotNil(session.entryTypeCatalog.type(withID: Self.card))
    }

    // MARK: - Menus

    func testTheTypeMenuListsLoginAndTheVisibleTypes() async throws {
        let tree = Tree()
        let session = try await makeSession(tree)
        try session.setHidden(true, .builtIn(type(Self.card, session)))
        let menu = NSMenu()

        MacEntryTypeMenu.fill(menu, session: session, action: #selector(DatabaseWindowController.newEntryOfType(_:)), target: nil)

        XCTAssertEqual(menu.items.filter { $0.isSeparatorItem == false }.map(\.title), [
            String(localized: "Login"), "Hotel booking", String(localized: "Bank Account"), String(localized: "Secure Note"),
            String(localized: "Wi-Fi Network"), String(localized: "Identity"), String(localized: "SSH Key"),
        ])
        XCTAssertEqual(menu.items[2].entryType(in: session), .some(.some(try type(tree.hotel.id.kdbxHexString, session))))
        XCTAssertEqual(menu.items[0].entryType(in: session), .some(nil))
        try session.removeEntryType(type(tree.hotel.id.kdbxHexString, session))
        XCTAssertEqual(menu.items[2].entryType(in: session), nil as EntryType??, "A type removed meanwhile does nothing")
    }
}
#endif
