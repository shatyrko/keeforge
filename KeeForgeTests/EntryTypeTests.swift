import CryptoKit
import KDBXKit
import XCTest
@testable import KeeForge

/// The catalog and the edits behind entry types: KeePassWM's storage and rules.
final class EntryTypeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let card = "builtin:credit-card"

    private func definition(_ title: String, id: UUID = UUID(), marker: String? = "1", _ fields: [String: String] = [:]) -> KPEntry {
        KPEntry(id: id, title: title, customFields: fields.merging(marker.map { ["_etm_template": $0] } ?? [:]) { $1 })
    }

    private func linked(_ link: String, key: String = "_etm_template_uuid", title: String = "Entry") -> KPEntry {
        KPEntry(title: title, customFields: [key: link])
    }

    /// The parser's shape: a wrapper around the file's root group.
    private func tree(templates: [KPEntry] = [], entries: [KPEntry] = [], bin: [KPEntry] = []) -> (root: KPGroup, meta: KPMeta) {
        let templatesGroup = KPGroup(name: "Templates", entries: templates)
        let binGroup = KPGroup(name: "Recycle Bin", entries: bin)
        var meta = KPMeta(recycleBin: .group(binGroup.id))
        if templates.isEmpty == false { EntryTypeXML.setTemplatesGroup(templatesGroup.id, at: .now, in: &meta) }
        let visible = KPGroup(name: "Passwords", entries: entries, groups: (templates.isEmpty ? [] : [templatesGroup]) + [binGroup])
        let root = KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [visible], recycleBinUUID: binGroup.id,
                           entryTemplatesGroupUUID: templates.isEmpty ? nil : templatesGroup.id)
        return (root, meta)
    }

    private func draft(_ tree: (root: KPGroup, meta: KPMeta)) -> DatabaseDraft {
        DatabaseDraft(rootGroup: tree.root, meta: tree.meta, sessionKey: sessionKey)
    }

    private func entry(_ id: UUID, in draft: DatabaseDraft) throws -> KPEntry {
        try XCTUnwrap(draft.rootGroup.allEntries.first { $0.id == id })
    }

    // MARK: - Reading

    func testLinksResolveInEveryFormKeePassAppsWrite() {
        let hotel = definition("Hotel booking")
        let ownCard = definition("credit card")
        let off = definition("Switched off", marker: "0")
        let recycled = definition("Gone")
        let catalog = EntryTypeCatalog(root: tree(templates: [hotel, ownCard, off], bin: [recycled]).root)
        let cases: [(KPEntry, String?)] = [
            (linked(hotel.id.kdbxHexString), hotel.id.kdbxHexString),
            (linked(hotel.id.kdbxHexString.lowercased()), hotel.id.kdbxHexString),
            (linked(" \(hotel.id.uuidString) "), hotel.id.kdbxHexString),
            (linked("{\(hotel.id.uuidString)}", key: "KP2A_TemplateId"), hotel.id.kdbxHexString),
            (linked("HOTEL BOOKING", key: "KP2A_TemplateId"), hotel.id.kdbxHexString),
            (linked("Builtin:Credit-Card", key: "KP2A_TemplateId"), ownCard.id.kdbxHexString),
            (linked("Wi-Fi Network", key: "KP2A_TemplateId"), "builtin:wifi"),
            (linked(off.id.kdbxHexString), off.id.kdbxHexString),
            (linked(recycled.id.kdbxHexString), nil),
            (linked(UUID().kdbxHexString), nil),
            (linked("Hotel booking"), nil),
            (linked("Something", key: "KP2A_TemplateId"), nil),
            (KPEntry(title: "Plain"), nil),
        ]
        for (entry, expected) in cases {
            XCTAssertEqual(catalog.typeID(of: entry), expected, "\(entry.customFields)")
        }
        XCTAssertNil(catalog.type(withID: off.id.kdbxHexString), "Its entries are in no list, as in KeePassWM")
        XCTAssertEqual(catalog.definitionIDs, [hotel.id, ownCard.id])
        XCTAssertEqual(catalog.types.map(\.name), ["Hotel booking", "credit card", "Bank Account", "Secure Note", "Wi-Fi Network",
                                                   "Identity", "SSH Key"])
        XCTAssertEqual(catalog.type(withBuiltInID: card)?.definitionID, ownCard.id)
    }

    func testADefinitionsFieldsFollowPositionLabelKindAndProtection() {
        let type = definition("Server", [
            "_etm_position_Port": "2", "_etm_position_Password": "1", "_etm_position_Host": "0", "_etm_position_Cut": "x",
            "_etm_position_Info": "3",
            "_etm_title_Host": "Host name", "_etm_type_Host": "INLINE URL", "_etm_type_Port": "Protected Inline",
            "_etm_type_Info": "Divider", "_etm_title_Info": "More", "Host": "example.com",
        ])
        XCTAssertEqual(EntryType.fields(of: type), [
            .init(key: "Host", label: "Host name", kind: .url),
            .init(key: "Password", isProtected: true),
            .init(key: "Port", isProtected: true),
            .init(key: "Info", label: "More", kind: .divider),
            .init(key: "Cut"),
        ])
        var plain = KPEntry(title: "Plain template", username: "root", customFields: ["Rack": "", "Slot": ""], customFieldOrder: ["Slot", "Rack"])
        plain.protectedStringKeys = ["Rack"]
        XCTAssertEqual(EntryType.fields(of: plain), [.init(key: "UserName"), .init(key: "Slot"), .init(key: "Rack", isProtected: true)])
    }

    func testAZeroTemplatesGroupMeansNone() {
        var meta = KPMeta()
        XCTAssertNil(meta.entryTemplatesGroupUUID)
        EntryTypeXML.setTemplatesGroup(KDBXParser.nullUUID, at: .now, in: &meta)
        XCTAssertNil(meta.entryTemplatesGroupUUID, "It would make the parser's wrapper the templates group")
    }

    func testAutoFillNeverSeesADefinition() {
        let stray = definition("Stray")
        let root = tree(templates: [KPEntry(title: "Unmarked")], entries: [KPEntry(title: "Mail"), stray, definition("Off", marker: "0")]).root
        XCTAssertEqual(root.autoFillEntries(excludingGroupID: root.recycleBinUUID).map(\.title), ["Mail", "Off"])
    }

    // MARK: - Entries

    func testABuiltInTypesFirstEntryCreatesItsDefinitionAndLaterOnesReuseIt() throws {
        let start = tree(entries: [KPEntry(title: "Mail")])
        let parent = start.root.groups[0].id
        let payload = EntryDraftPayload(title: "Visa", customFields: ["CVV": "123"], protectedCustomFieldKeys: ["CVV"],
                                        entryType: EntryTypeSelection(.builtIn(id: card)))
        let once = try draft(start).apply(.createEntry(parentGroupID: parent, draft: payload))
        let twice = try once.apply(.createEntry(parentGroupID: parent, draft: payload))

        let catalog = EntryTypeCatalog(root: twice.rootGroup)
        let type = try XCTUnwrap(catalog.type(withBuiltInID: card))
        XCTAssertEqual(catalog.definitionIDs.count, 1)
        XCTAssertEqual(type.fields, EntryType.builtIn(withID: card)?.fields)
        let cards = twice.rootGroup.allEntries.filter { $0.title == "Visa" }
        XCTAssertEqual(cards.map { catalog.typeID(of: $0) }, [type.id, type.id])
        XCTAssertEqual(cards.map(\.iconID), [66, 66])
        XCTAssertEqual(cards.first?.customFields[EntryType.linkKey], type.definitionID?.kdbxHexString)

        let group = try XCTUnwrap(twice.rootGroup.groups[0].groups.first { $0.id == twice.meta.entryTemplatesGroupUUID })
        XCTAssertEqual(group.name, "Templates")
        XCTAssertEqual(group.searchingEnabled, .disabled)
        XCTAssertEqual(group.entries.map(\.title), ["Credit Card"])
        XCTAssertNotNil(EntryTypeXML.templatesGroupChanged(in: twice.meta.unknownXML))
    }

    func testTheBatchCreateAppliesTypesToo() throws {
        let start = tree()
        let result = try draft(start).creatingEntries([
            EntryDraftPayload(title: "Visa", entryType: EntryTypeSelection(.builtIn(id: card))), EntryDraftPayload(title: "Mail"),
        ], inGroup: start.root.groups[0].id)
        let catalog = EntryTypeCatalog(root: result.rootGroup)
        XCTAssertEqual(result.rootGroup.groups[0].entries.map { catalog.type(of: $0)?.name }, ["Credit Card", nil])
    }

    func testAnOrdinaryGroupNamedTemplatesKeepsItsEntries() throws {
        func result(_ content: KPEntry) throws -> (draft: DatabaseDraft, group: KPGroup) {
            let tree = tree()
            let group = KPGroup(name: "Templates", entries: [content])
            tree.root.groups[0].groups.append(group)
            let new = EntryDraftPayload(title: "New", entryType: EntryTypeSelection(.builtIn(id: card)))
            return (try draft(tree).apply(.createEntry(parentGroupID: tree.root.groups[0].id, draft: new)), group)
        }
        let letter = KPEntry(title: "Letter template")
        let ordinary = try result(letter)
        XCTAssertNotEqual(ordinary.draft.meta.entryTemplatesGroupUUID, ordinary.group.id)
        XCTAssertFalse(EntryTypeCatalog(root: ordinary.draft.rootGroup).definitionIDs.contains(letter.id))
        let marked = try result(definition("Hotel"))
        XCTAssertEqual(marked.draft.meta.entryTemplatesGroupUUID, marked.group.id)
    }

    func testAnImportCreatesEachTypeOnceAndKeepsItsOwnGroups() throws {
        let tree = tree()
        func imported(_ title: String, _ type: String?, path: [String] = []) -> EntryImportBatch.Entry {
            .init(draft: EntryDraftPayload(title: title, entryType: type.map { EntryTypeSelection(.builtIn(id: $0)) }), groupPath: path)
        }
        let batch = EntryImportBatch(entries: [
            imported("One", card, path: ["Templates"]), imported("Two", card), imported("Net", "builtin:wifi"), imported("Login", nil),
        ])
        let result = try draft(tree).apply(.importEntries(parentGroupID: tree.root.groups[0].id, batch: batch))

        let catalog = EntryTypeCatalog(root: result.rootGroup)
        XCTAssertEqual(catalog.definitionIDs.count, 2)
        let entries = result.rootGroup.allEntries.filter { catalog.definitionIDs.contains($0.id) == false }
        XCTAssertEqual(entries.count, 4)
        let one = try XCTUnwrap(entries.first { $0.title == "One" })
        let two = try XCTUnwrap(entries.first { $0.title == "Two" })
        XCTAssertNotNil(one.customFields[EntryType.linkKey])
        XCTAssertEqual(one.customFields[EntryType.linkKey], two.customFields[EntryType.linkKey])
        XCTAssertEqual(one.iconID, 66)
        XCTAssertNil(entries.first { $0.title == "Login" }?.customFields[EntryType.linkKey])
        func groups(_ group: KPGroup) -> [KPGroup] { [group] + group.groups.flatMap(groups) }
        let allGroups = groups(result.rootGroup)
        let types = try XCTUnwrap(result.meta.entryTemplatesGroupUUID)
        XCTAssertEqual(allGroups.first { $0.id == types }?.entries.count, 2, "A vault named Templates stays apart")
        XCTAssertEqual(allGroups.first { $0.entries.contains { $0.title == "One" } }?.name, "Templates")
    }

    func testSettingAndClearingATypeChangesNothingElseAndIsTracked() throws {
        let past = Date(timeIntervalSince1970: 1_000)
        let hotel = definition("Hotel booking")
        var plain = KPEntry(title: "Stay", iconID: 12, customFields: ["KP2A_TemplateId": "old", "Rack": "1"],
                            customFieldOrder: ["KP2A_TemplateId", "Rack"], lastModificationTime: past)
        plain.protectedStringKeys = ["Rack"]
        let selection = EntryTypeSelection(.definition(hotel.id))
        let set = try draft(tree(templates: [hotel], entries: [plain])).apply(.setEntryType(entryID: plain.id, type: selection))

        let typed = try entry(plain.id, in: set)
        XCTAssertEqual(typed.customFields, ["Rack": "1", "_etm_template_uuid": hotel.id.kdbxHexString])
        XCTAssertEqual(typed.protectedStringKeys, ["Rack"])
        XCTAssertEqual(typed.iconID, 12)
        XCTAssertEqual(typed.history.map(\.customFields), [plain.customFields])
        XCTAssertEqual(typed.displayCustomFields, ["Rack": "1"])

        let again = try set.apply(.setEntryType(entryID: plain.id, type: selection))
        XCTAssertEqual(try entry(plain.id, in: again).history.count, 1, "Already that type")
        let cleared = try set.apply(.setEntryType(entryID: plain.id, type: EntryTypeSelection(nil)))
        XCTAssertEqual(try entry(plain.id, in: cleared).customFields, ["Rack": "1"])
        XCTAssertThrowsError(try set.apply(.setEntryType(entryID: plain.id, type: EntryTypeSelection(.definition(UUID())))))
    }

    func testAnUpdateKeepsTheLinkUnlessItNamesAType() throws {
        let hotel = definition("Hotel booking")
        let typed = linked(hotel.id.kdbxHexString)
        let start = draft(tree(templates: [hotel], entries: [typed]))
        let renamed = try start.apply(.updateEntry(entryID: typed.id, draft: EntryDraftPayload(title: "New", customFields: typed.customFields)))
        XCTAssertEqual(try entry(typed.id, in: renamed).customFields, typed.customFields)
        let cleared = try start.apply(.updateEntry(entryID: typed.id, draft: EntryDraftPayload(
            title: "New", customFields: typed.customFields, entryType: EntryTypeSelection(nil))))
        XCTAssertEqual(try entry(typed.id, in: cleared).customFields, [:])
    }

    // MARK: - Definitions

    func testSavingADefinitionKeepsWhatItsFormDoesNotShow() throws {
        let hotel = definition("Hotel booking", [
            "_etm_position_City": "0", "_etm_title_City": "City", "_etm_type_City": "Listbox", "_etm_options_City": "a,b", "City": "Kyiv",
            "_etm_position_Room": "1", "_etm_title_Room": "Room", "_etm_type_Room": "Inline", "Room": "12",
            "Foreign": "kept",
        ])
        let stay = linked(hotel.id.kdbxHexString)
        var form = EntryTypeDraft(try XCTUnwrap(EntryTypeCatalog(root: tree(templates: [hotel]).root).types.first))
        form.name = " Hotels "
        form.fields = [.init(key: "", label: "Booking code", isProtected: true), form.fields[0], .init(key: "", label: "Extras", kind: .divider)]
        let saved = try draft(tree(templates: [hotel], entries: [stay]))
            .apply(.saveEntryType(target: EntryTypeSelection(.definition(hotel.id)), draft: form))

        let updated = try entry(hotel.id, in: saved)
        XCTAssertEqual(updated.title, "Hotels")
        XCTAssertEqual(updated.customFields, [
            "_etm_template": "1", "Foreign": "kept",
            "_etm_position_Booking code": "0", "_etm_title_Booking code": "Booking code", "_etm_type_Booking code": "Protected Inline",
            "_etm_position_City": "1", "_etm_title_City": "City", "_etm_type_City": "Listbox", "_etm_options_City": "a,b", "City": "Kyiv",
            "_etm_position_divider_1": "2", "_etm_title_divider_1": "Extras", "_etm_type_divider_1": "Divider",
        ])
        XCTAssertEqual(updated.history.map(\.title), ["Hotel booking"])
        XCTAssertEqual(try entry(stay.id, in: saved).history.count, 0, "Its entries are untouched")
        XCTAssertEqual(EntryTypeCatalog(root: saved.rootGroup).type(of: stay)?.name, "Hotels")
    }

    func testAnUnusableDefinitionIsRefusedWithTheReason() {
        func error(_ draft: EntryTypeDraft) -> EntryTypeError? {
            do { _ = try draft.normalized(); return nil } catch { return error as? EntryTypeError }
        }
        XCTAssertEqual(error(.init(name: "  ")), .emptyName)
        XCTAssertEqual(error(.init(name: "A", fields: [.init(key: "", label: " ")])), .emptyFieldName)
        for name in ["Title", "_etm_x", "otp", "TOTP Seed", "KPEX_PASSKEY_USERNAME", "KP2A_TemplateId"] {
            XCTAssertEqual(error(.init(name: "A", fields: [.init(key: "", label: name)])), .reservedFieldName(name))
        }
        XCTAssertEqual(error(.init(name: "A", fields: [.init(key: "X"), .init(key: "", label: "X")])), .duplicateFieldName("X"))
        XCTAssertNil(error(.init(name: "A")))
    }

    // MARK: - Hidden types

    func testHiddenTypesLiveInCustomDataAndLeaveTheRestByteIdentical() throws {
        let before = "<CustomData><Item><Key>Other &amp; app</Key><Value>1 &lt; 2</Value></Item><Item><Key>_LAST_MODIFIED</Key><Value>old</Value></Item></CustomData>"
        var meta = KPMeta()
        var element = KDBXWriter.element(of: meta)
        element.replaceOpaqueChildren(named: "CustomData", with: [before])
        meta.unknownXML = element.unknownXML
        XCTAssertEqual(EntryTypeXML.hiddenTypes(in: meta.unknownXML), .init())

        let changed = Date(timeIntervalSince1970: 1_700_000_000)
        let start = DatabaseDraft(rootGroup: tree().root, meta: meta, sessionKey: sessionKey)
        let hidden = try start.apply(.setHiddenEntryTypes(ids: [card, "logins"], changed: changed))
        XCTAssertEqual(EntryTypeXML.hiddenTypes(in: hidden.meta.unknownXML), .init(ids: [card, "logins"], changed: changed))
        let xml = try XCTUnwrap(hidden.meta.unknownXML.nodes.first { $0.elementName == "CustomData" }?.xml)
        XCTAssertTrue(xml.hasPrefix("<CustomData><Item><Key>Other &amp; app</Key><Value>1 &lt; 2</Value></Item>"), xml)
        XCTAssertFalse(xml.contains("<Value>old</Value>"), "KeePassXC merges custom data by this stamp")
        XCTAssertFalse(xml.contains("LastModificationTime"), "It would raise the file to KDBX 4.1")
        XCTAssertEqual(xml.components(separatedBy: "_LAST_MODIFIED").count, 2)

        let shown = try hidden.apply(.setHiddenEntryTypes(ids: [], changed: changed.addingTimeInterval(1)))
        XCTAssertEqual(EntryTypeXML.hiddenTypes(in: shown.meta.unknownXML).ids, [])
    }

    // MARK: - Replays, merges and the file

    func testEditsSurviveEncodingAndReplayOntoACopyThatMovedOn() throws {
        let start = tree(entries: [KPEntry(title: "Visa")])
        let visa = start.root.groups[0].entries[0].id
        let edits: [EntryEdit] = [
            .setEntryType(entryID: visa, type: EntryTypeSelection(.builtIn(id: card))),
            .saveEntryType(target: EntryTypeSelection(nil), draft: EntryTypeDraft(name: "Server", fields: [.init(key: "Host")])),
            .setHiddenEntryTypes(ids: ["passkeys"], changed: .now),
        ]
        let decoded = try JSONDecoder().decode([EntryEdit].self, from: JSONEncoder().encode(edits))
        XCTAssertEqual(decoded, edits)
        // The other copy already used the type, so the replay reuses that definition.
        let moved = try draft(start).apply(.createEntry(parentGroupID: start.root.groups[0].id, draft: EntryDraftPayload(
            title: "Other", entryType: EntryTypeSelection(.builtIn(id: card)))))
        let result = try decoded.reduce(moved) { try $0.apply($1) }
        let catalog = EntryTypeCatalog(root: result.rootGroup)
        XCTAssertEqual(catalog.definitionIDs.count, 2)
        XCTAssertEqual(catalog.type(of: try entry(visa, in: result))?.builtInID, card)
        XCTAssertEqual(catalog.types.first?.name, "Server")
    }

    func testCopiesThatStartedUsingATypeApartMergeIntoOneDefinition() throws {
        let start = tree(entries: [KPEntry(title: "Visa"), KPEntry(title: "Amex")])
        let ids = start.root.groups[0].entries.map(\.id)
        let local = try draft(start).apply(.setEntryType(entryID: ids[0], type: EntryTypeSelection(.builtIn(id: card))))
        let remote = try draft(start).apply(.setEntryType(entryID: ids[1], type: EntryTypeSelection(.builtIn(id: card))))
            .apply(.setHiddenEntryTypes(ids: ["passkeys"], changed: .now))
        func side(_ draft: DatabaseDraft) -> KDBXMerger.Side { .init(rootGroup: draft.rootGroup, meta: draft.meta) }

        let merged = try KDBXMerger.merge(local: side(local), remote: side(remote), sessionKey: sessionKey)

        let catalog = EntryTypeCatalog(root: merged.rootGroup)
        XCTAssertEqual(catalog.definitionIDs.count, 1)
        XCTAssertEqual(merged.rootGroup.allEntries.filter { ids.contains($0.id) }.map { catalog.type(of: $0)?.builtInID }, [card, card])
        XCTAssertEqual(EntryTypeXML.hiddenTypes(in: merged.meta.unknownXML).ids, ["passkeys"], "The newer choice")
        let again = try KDBXMerger.merge(local: .init(rootGroup: merged.rootGroup, meta: merged.meta), remote: side(remote), sessionKey: sessionKey)
        XCTAssertFalse(again.summary.hasChanges)

        // A copy that never used types takes the group's pointer along with the group.
        let fresh = try KDBXMerger.merge(local: side(draft(start)), remote: side(remote), sessionKey: sessionKey)
        XCTAssertEqual(fresh.meta.entryTemplatesGroupUUID, remote.meta.entryTemplatesGroupUUID)
        XCTAssertEqual(EntryTypeCatalog(root: fresh.rootGroup).definitionIDs.count, 1)
    }

    func testTheEditsReadBackFromAFile() throws {
        let start = tree(entries: [KPEntry(title: "Visa")])
        let edited = try draft(start)
            .apply(.setEntryType(entryID: start.root.groups[0].entries[0].id, type: EntryTypeSelection(.builtIn(id: card))))
            .apply(.setHiddenEntryTypes(ids: ["builtin:wifi"], changed: Date(timeIntervalSince1970: 1_700_000_000)))
        let fixture = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: Bundle(for: Self.self), sessionKey: sessionKey)
        let data = try KDBXWriter.write(rootGroup: edited.rootGroup, meta: edited.meta, compositeKey: fixture.compositeKey,
                                        header: fixture.header, sessionKey: sessionKey)
        let reopened = try KDBXParser.parseWithMeta(data: data, compositeKey: fixture.compositeKey, sessionKey: sessionKey)
        let catalog = EntryTypeCatalog(root: reopened.rootGroup)
        XCTAssertEqual(reopened.rootGroup.entryTemplatesGroupUUID, edited.meta.entryTemplatesGroupUUID)
        XCTAssertEqual(reopened.rootGroup.allEntries.filter { $0.title == "Visa" }.map { catalog.type(of: $0)?.builtInID }, [card])
        XCTAssertEqual(EntryTypeXML.hiddenTypes(in: reopened.meta.unknownXML).ids, ["builtin:wifi"])
    }
}
