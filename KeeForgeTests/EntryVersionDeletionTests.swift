import CryptoKit
import KDBXKit
import KDBXXML
import XCTest
@testable import KeeForge

final class EntryVersionDeletionTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let modified = Date(timeIntervalSince1970: 3_000)

    private func version(_ title: String, at time: TimeInterval, files: [Int] = []) -> KPEntry {
        KPEntry(title: title, lastModificationTime: Date(timeIntervalSince1970: time),
                attachments: files.map { KPAttachment(name: "file\($0)", ref: $0) })
    }

    private func pool(_ count: Int) -> [Data] {
        (0..<count).map { Data([$0 % 2 == 0 ? 0x01 : 0x00]) + Data("file\($0)".utf8) }
    }

    /// Every attachment, with the bytes its ref finds.
    private func files(_ draft: DatabaseDraft) -> [String: String] {
        let pool = BinaryPool(rawFields: draft.binaryPoolFields ?? [])
        var found: [String: String] = [:]
        for entry in draft.rootGroup.allEntries {
            for item in [entry] + entry.history {
                for attachment in item.attachments {
                    found["\(item.title)/\(attachment.name)"] = pool[attachment.ref].map { String(decoding: $0.data, as: UTF8.self) } ?? "missing"
                }
            }
        }
        return found
    }

    func testDeletingOneVersionKeepsTheRestTheTimestampAndPreservedPositions() throws {
        var unknown = OpaqueXMLNodes()
        unknown.append(xml: "<!--a-->", path: ["History"], insertionIndex: 0)
        unknown.append(xml: "<!--b-->", path: ["History"], insertionIndex: 1)
        unknown.append(xml: "<!--c-->", path: ["History"], insertionIndex: 3)
        unknown.append(xml: "<Foo></Foo>", insertionIndex: 3)
        let entry = KPEntry(title: "Now", lastModificationTime: modified,
                            history: [version("1", at: 1), version("2", at: 2), version("3", at: 3)], unknownXML: unknown)
        let draft = DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: sessionKey)

        let updated = try draft.apply(.deleteEntryVersions(entryID: entry.id, historyIndices: [1]))
        let result = try XCTUnwrap(updated.rootGroup.entries.first)
        XCTAssertEqual(result.history.map(\.title), ["1", "3"])
        XCTAssertEqual(result.lastModificationTime, modified)
        XCTAssertEqual(result.unknownXML.nodes.map(\.insertionIndex), [0, 1, 2, 3])
        XCTAssertEqual(draft.rootGroup.entries.first?.history.count, 3, "The staged tree is a copy")
        XCTAssertThrowsError(try draft.apply(.deleteEntryVersions(entryID: entry.id, historyIndices: [0, 3]))) {
            XCTAssertEqual($0 as? DatabaseDraft.DraftError, .historyVersionNotFound(entryID: entry.id, index: 3))
        }
    }

    func testFilesOnlyDeletedVersionsHadLeaveThePoolAndTheOthersKeepTheirBytes() throws {
        // 0: only version 1; 1: version 1 and the current entry; 2: only version 2;
        // 3: another entry; 4: unreferenced before; 5: another entry's version; 9: missing.
        var entry = version("Now", at: 3, files: [1])
        entry.history = [version("v1", at: 1, files: [0, 1]), version("v2", at: 2, files: [2])]
        var other = version("Other", at: 3, files: [3, 9])
        other.history = [version("o1", at: 1, files: [5, 1])]
        let root = KPGroup(name: "Root", entries: [entry], groups: [KPGroup(name: "Sub", entries: [other])])
        let draft = DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey, binaryPoolFields: pool(6))

        let one = try draft.apply(.deleteEntryVersions(entryID: entry.id, historyIndices: [0]))
        let original = pool(6)
        XCTAssertEqual(one.binaryPoolFields, Array(original[1...]))
        XCTAssertEqual(files(one), ["Now/file1": "file1", "v2/file2": "file2", "Other/file3": "file3", "Other/file9": "missing",
                                    "o1/file5": "file5", "o1/file1": "file1"])
        XCTAssertEqual(files(draft)["v1/file0"], "file0", "The earlier draft is untouched")

        let all = try draft.apply(.deleteAllEntryVersions)
        XCTAssertEqual(all.binaryPoolFields, [original[1], original[3], original[4]], "A file nothing named before is not this edit's")
        XCTAssertEqual(files(all), ["Now/file1": "file1", "Other/file3": "file3", "Other/file9": "missing"])
        XCTAssertTrue(all.rootGroup.allEntries.allSatisfy { $0.history.isEmpty })
        XCTAssertEqual(all.rootGroup.allEntries.map(\.lastModificationTime), root.allEntries.map(\.lastModificationTime))
        XCTAssertEqual(all.discardingEdits().binaryPoolFields, original)
    }

    func testPreservedXMLNamingAPoolItemKeepsThePoolAsItIs() throws {
        var entry = version("Now", at: 3)
        entry.history = [version("v1", at: 1, files: [0])]
        var unreadable = version("Other", at: 3, files: [1])
        unreadable.unknownXML.append(xml: "<Binary><Key>x</Key><Value Ref=\"1\"></Value><Extra></Extra></Binary>", insertionIndex: 2)
        let draft = DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry, unreadable]), meta: KPMeta(),
                                  sessionKey: sessionKey, binaryPoolFields: pool(2))
        let updated = try draft.apply(.deleteAllEntryVersions)
        XCTAssertEqual(updated.binaryPoolFields, pool(2))
        XCTAssertEqual(files(updated), ["Other/file1": "file1"])
        XCTAssertEqual(updated.rootGroup.entries.first?.history.count, 0)
    }

    func testTheSavedFileReadsBackWithoutTheVersionsOrTheirFiles() throws {
        let compositeKey = KDBXCrypto.compositeKey(password: "versions")
        var entry = version("Now", at: 3, files: [1])
        entry.history = [version("v1", at: 1, files: [0]), version("v2", at: 2, files: [1])]
        let written = try KDBXWriter.write(
            rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), compositeKey: compositeKey,
            freshHeader: KDBXContainerWriter.FreshHeaderConfiguration(
                cipher: .aes256CBC, kdfParameters: KDBXCompatibilitySupport.fastArgon2idParameters(), innerHeaderBinaryFields: pool(2)
            ),
            sessionKey: sessionKey
        )
        let opened = try KDBXParser.parseWithMetaAndHeader(data: written, compositeKey: compositeKey, sessionKey: sessionKey)
        let draft = DatabaseDraft(rootGroup: opened.rootGroup, meta: opened.meta, sessionKey: sessionKey,
                                  binaryPoolFields: opened.header.innerHeaderBinaryFields)
        XCTAssertEqual(files(draft)["v1/file0"], "file0")
        let updated = try draft.apply(.deleteEntryVersions(entryID: entry.id, historyIndices: [0]))
        let data = try updated.write(compositeKey: compositeKey, header: opened.header, kdfPolicy: .mainApp)
        let read = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: compositeKey, sessionKey: sessionKey)
        XCTAssertEqual(read.header.innerHeaderBinaryFields, Array(pool(2)[1...]))
        let saved = try XCTUnwrap(read.rootGroup.allEntries.first { $0.id == entry.id })
        XCTAssertEqual(saved.history.map(\.title), ["v2"])
        XCTAssertEqual(saved.attachments.map(\.ref), [0])
        XCTAssertEqual(saved.lastModificationTime, entry.lastModificationTime)
    }

    func testMergingWithACopyThatStillHasTheVersionsBringsThemBack() throws {
        var entry = version("Now", at: 3)
        entry.history = [version("v1", at: 1)]
        let before = DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: sessionKey)
        let after = try before.apply(.deleteAllEntryVersions)
        guard case .merged(let merged) = try KDBXMerger.merge(
            local: .init(rootGroup: after.rootGroup, meta: after.meta), remote: .init(rootGroup: before.rootGroup, meta: before.meta),
            sessionKey: sessionKey
        ) else { return XCTFail("Declined") }
        XCTAssertEqual(merged.rootGroup.entries.first?.history.map(\.title), ["v1"])
        XCTAssertEqual(merged.rootGroup.entries.first?.title, "Now")
    }
}
