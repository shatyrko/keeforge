import CryptoKit
import KDBXXML
import XCTest
@testable import KeeForge

/// Code fields the active code does not come from must survive a save.
final class StoredOTPFieldsTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)

    private func model(_ fields: [(String, String)]) -> (rootGroup: KPGroup, meta: KPMeta) {
        let strings = ([("Title", "T")] + fields).map {
            KDBXDocument.Field(key: $0.0, value: $0.1, isProtected: $0.0 != "Title" && $0.0 != "TOTP Settings")
        }
        return KDBXParser.model(
            from: KDBXDocument(root: .init(groups: [.init(name: "R", entries: [.init(strings: strings)])])),
            sessionKey: sessionKey
        )
    }

    private func written(_ rootGroup: KPGroup, _ meta: KPMeta) throws -> [String: String] {
        let entry = try KDBXWriter.document(rootGroup: rootGroup, meta: meta, sessionKey: sessionKey)
            .root.groups[0].entries[0]
        let standard: Set = ["Title", "UserName", "Password", "URL", "Notes"]
        return Dictionary(uniqueKeysWithValues: entry.strings.filter { !standard.contains($0.key) }.map { ($0.key, $0.value) })
    }

    func testSavingKeepsEveryCodeAnEntryHolds() throws {
        let cases: [[(String, String)]] = [
            [("otp", "otpauth://totp/a?secret=JBSWY3DP"), ("TimeOtp-Secret-Base32", "GEZDGNBVGY3TQOJQ")],
            [("otp", ""), ("TOTP Seed", "GEZDGNBVGY3TQOJQ"), ("TOTP Settings", "30;6")],
            [("TimeOtp-Secret-Base32", "GEZDGNBVGY3TQOJQ"), ("TOTP Seed", "JBSWY3DP"), ("TOTP Settings", "30;6")],
            [("TOTP Seed", "GEZDGNBVGY3TQOJQ"), ("TOTP Settings", "30;S")],
        ]
        for fields in cases {
            let model = model(fields)
            // KeePass's own fields may gain the missing period, length and algorithm.
            let saved = try written(model.rootGroup, model.meta)
            for (key, value) in fields { XCTAssertEqual(saved[key], value, key) }
        }
    }

    func testEditingTheTitleKeepsBothCodesAndRemovingTheCodeDropsThem() throws {
        let fields = [("otp", "otpauth://totp/a?secret=JBSWY3DP"), ("TOTP Seed", "GEZDGNBVGY3TQOJQ"), ("TOTP Settings", "30;S")]
        let model = model(fields)
        let entry = model.rootGroup.groups[0].entries[0]
        let draft = DatabaseDraft(rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
        let same = EntryDraftPayload.TOTPConfiguration(secret: "JBSWY3DP")

        let renamed = try draft.apply(.updateEntry(entryID: entry.id, draft: .init(title: "T2", totpConfig: same)))
        XCTAssertEqual(try written(renamed.rootGroup, renamed.meta), Dictionary(uniqueKeysWithValues: fields))

        let removed = try draft.apply(.updateEntry(entryID: entry.id, draft: .init(title: "T")))
        XCTAssertEqual(try written(removed.rootGroup, removed.meta), [:])
        XCTAssertEqual(removed.rootGroup.groups[0].entries[0].history.last?.storedOTPFields.count, 2)
    }
}
