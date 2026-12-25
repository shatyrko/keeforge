import CryptoKit
import KDBXXML
import OneTimeCodes
import XCTest
@testable import KeeForge

/// Steam Guard codes: read from every stored form, shown in Steam's alphabet, and never
/// turned into digits by an edit. Known answers come from a separate Python implementation;
/// `keepassxc-cli show -t` gives the same code for the same secret and time.
final class SteamCodeTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private static let secret = "JBSWY3DPEHPK3PXP"
    private static let answers: [(TimeInterval, String)] = [
        (59, "2YXGV"), (1_111_111_109, "CWDGV"), (1_234_567_890, "K8G5W"), (2_000_000_000, "HNCVQ"),
    ]
    private static let link = "otpauth://totp/Steam:alex?secret=\(secret)&issuer=Steam&period=30&digits=5&encoder=steam"

    private func model(_ fields: [(String, String)]) -> (rootGroup: KPGroup, meta: KPMeta) {
        let strings = ([("Title", "T")] + fields).map {
            KDBXDocument.Field(key: $0.0, value: $0.1, isProtected: ["otp", "TOTP Seed"].contains($0.0))
        }
        return KDBXParser.model(
            from: KDBXDocument(root: .init(groups: [.init(name: "R", entries: [.init(strings: strings)])])),
            sessionKey: sessionKey
        )
    }

    private func entry(_ model: (rootGroup: KPGroup, meta: KPMeta)) -> KPEntry { model.rootGroup.groups[0].entries[0] }

    private func codeFields(_ rootGroup: KPGroup, _ meta: KPMeta) throws -> [String: String] {
        let standard: Set = ["Title", "UserName", "Password", "URL", "Notes"]
        let written = try KDBXWriter.document(rootGroup: rootGroup, meta: meta, sessionKey: sessionKey).root.groups[0].entries[0]
        return Dictionary(uniqueKeysWithValues: written.strings.filter { !standard.contains($0.key) }.map { ($0.key, $0.value) })
    }

    private func reopened(_ draft: DatabaseDraft) throws -> KPEntry {
        KDBXParser.model(
            from: try KDBXWriter.document(rootGroup: draft.rootGroup, meta: draft.meta, sessionKey: sessionKey),
            sessionKey: sessionKey
        ).rootGroup.groups[0].entries[0]
    }

    private func code(_ entry: KPEntry, at time: TimeInterval) throws -> String {
        TOTPGenerator.generateCode(
            config: try XCTUnwrap(entry.totpConfig), sessionKey: sessionKey, date: Date(timeIntervalSince1970: time)
        )
    }

    private static let storedForms: [[(String, String)]] = [
        [("otp", link)],
        [("otp", "otpauth://totp/Steam?secret=\(secret)&encoder=STEAM")],
        [("otp", "steam://\(secret)")],
        [("TOTP Seed", secret), ("TOTP Settings", "30;S")],
    ]

    func testEveryStoredFormShowsTheSteamCode() throws {
        for form in Self.storedForms {
            let entry = entry(model(form))
            for (time, expected) in Self.answers {
                XCTAssertEqual(try code(entry, at: time), expected, "\(form)")
            }
        }
        XCTAssertNil(entry(model([("otp", "steam://run/440")])).totpConfig, "a link that opens a game is no code")
    }

    func testOrdinaryCodesStayDigits() throws {
        for form in [[("otp", "otpauth://totp/a?secret=\(Self.secret)")], [("TOTP Seed", Self.secret), ("TOTP Settings", "30;6")]] {
            XCTAssertEqual(try code(entry(model(form)), at: 59), "996554")
        }
    }

    @MainActor
    func testEditingTheTitleLeavesTheStoredFieldsUntouched() throws {
        for form in Self.storedForms {
            let model = model(form)
            let editor = EntryEditViewModel(editing: entry(model), sessionKey: sessionKey)
            editor.title = "Renamed"
            XCTAssertTrue(editor.canSave, "five characters are a supported length for \(form)")
            XCTAssertEqual(editor.totpPreview?.code(at: Date(timeIntervalSince1970: 59)), "2YXGV")

            let saved = try DatabaseDraft(rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
                .apply(.updateEntry(entryID: entry(model).id, draft: editor.entryDraftPayload))

            XCTAssertEqual(try codeFields(saved.rootGroup, saved.meta), Dictionary(uniqueKeysWithValues: form))
        }
    }

    @MainActor
    func testChangingThePeriodOrTheKeyKeepsASteamCode() throws {
        for form in Self.storedForms {
            let model = model(form)
            let editor = EntryEditViewModel(editing: entry(model), sessionKey: sessionKey)
            editor.username = "a&b:c d"
            editor.totpPeriod = 60
            editor.totpSecret = "GEZDGNBVGY3TQOJQ"
            let saved = try DatabaseDraft(rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
                .apply(.updateEntry(entryID: entry(model).id, draft: editor.entryDraftPayload))

            XCTAssertEqual(try codeFields(saved.rootGroup, saved.meta), [
                "otp": "otpauth://totp/T:a%26b%3Ac%20d?secret=GEZDGNBVGY3TQOJQ&period=60&digits=5&issuer=T&encoder=steam",
            ])
            let reopened = try reopened(saved)
            XCTAssertTrue(reopened.protectedStringKeys.contains("otp"))
            XCTAssertEqual(reopened.totpConfig?.encoder, .steam)
            XCTAssertEqual(reopened.totpConfig?.period, 60)
            XCTAssertEqual(try code(reopened, at: 59).count, 5)
        }
    }

    @MainActor
    func testADuplicateKeepsTheSteamCode() throws {
        let model = model([("TOTP Seed", Self.secret), ("TOTP Settings", "30;S")])
        let group = model.rootGroup.groups[0]
        let editor = EntryEditViewModel(duplicating: entry(model), sessionKey: sessionKey, into: group.id)
        let saved = try DatabaseDraft(rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
            .apply(.createEntry(parentGroupID: group.id, draft: editor.entryDraftPayload))

        let copy = try XCTUnwrap(saved.rootGroup.groups[0].entries.first { $0.title != "T" })
        XCTAssertEqual(try code(copy, at: 59), "2YXGV")
        XCTAssertEqual(copy.otpURL.flatMap { try? OTPAuthURI(string: $0) }?.encoder, .steam)
    }

    @MainActor
    func testSettingUpASteamCodeFromALink() throws {
        for text in [Self.link, "steam://\(Self.secret)"] {
            let editor = EntryEditViewModel(createIn: UUID())
            XCTAssertNil(editor.applySetupInput(text))
            XCTAssertEqual(editor.totpPreview?.code(at: Date(timeIntervalSince1970: 59)), "2YXGV")
            XCTAssertTrue(editor.entryDraftPayload.totpConfig?.otpauthURI?.contains("encoder=steam") == true)
            XCTAssertTrue(editor.canSave)

            editor.removeTOTP()
            XCTAssertNil(editor.applySetupInput(Self.secret))
            XCTAssertEqual(editor.totpPreview?.code(at: Date(timeIntervalSince1970: 59)), "996554")
        }
        XCTAssertEqual(EntryEditViewModel(createIn: UUID()).applySetupInput("steam://run/440"), .notAnOTPAuthURI)
    }

    @MainActor
    func testASteamLinkReplacesAKeeOTPQuery() throws {
        for field in ["otp", "OTP"] {
            let model = model([(field, "key=GEZDGNBVGY3TQOJQ&step=30&size=6")])
            let editor = EntryEditViewModel(editing: entry(model), sessionKey: sessionKey)
            XCTAssertNil(editor.applySetupInput(Self.link))
            let saved = try DatabaseDraft(rootGroup: model.rootGroup, meta: model.meta, sessionKey: sessionKey)
                .apply(.updateEntry(entryID: entry(model).id, draft: editor.entryDraftPayload))
            XCTAssertEqual(try codeFields(saved.rootGroup, saved.meta), ["otp": Self.link])
        }
    }

    @MainActor
    func testHistorySeesAChangeToSteam() throws {
        let steam = entry(model([("otp", Self.link)]))
        var digits = steam
        digits.totpConfig = TOTPConfig(secret: try XCTUnwrap(steam.totpConfig).secret, digits: 5)
        XCTAssertEqual(
            EntryVersionComparison(version: digits, current: steam, sessionKey: sessionKey, displayValue: { $0 }).differences.map(\.field),
            [.verificationCode]
        )
    }
}
