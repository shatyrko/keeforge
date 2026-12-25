#if os(macOS)
import Carbon.HIToolbox
import KDBXXML
import XCTest
@testable import KeeForge

final class AutoTypeSequenceTests: XCTestCase {
    private let tab = UInt16(kVK_Tab)
    private let enter = UInt16(kVK_Return)

    // MARK: - Sequence

    func testReadsKeysPlaceholdersAndText() throws {
        XCTAssertEqual(try items("{USERNAME}{TAB}a{PASSWORD}{enter}"), [
            .placeholder("{USERNAME}"), .key(tab, [], count: 1), .character("a", []),
            .placeholder("{PASSWORD}"), .key(enter, [], count: 1),
        ])
        XCTAssertEqual(try items("{TAB 3}"), [.key(tab, [], count: 3)])
        XCTAssertEqual(try items("{S:Field 2}{REF:P@I:00FF}"), [.placeholder("{S:Field 2}"), .placeholder("{REF:P@I:00FF}")],
                       "A number at the end of a field name is not a repeat count")
        let named: [String: Int] = [
            "SPACE": kVK_Space, "UP": kVK_UpArrow, "DOWN": kVK_DownArrow, "LEFT": kVK_LeftArrow, "RIGHT": kVK_RightArrow,
            "ESC": kVK_Escape, "BACKSPACE": kVK_Delete, "DELETE": kVK_ForwardDelete, "HOME": kVK_Home, "END": kVK_End,
            "PGUP": kVK_PageUp, "PGDN": kVK_PageDown, "F1": kVK_F1, "F16": kVK_F16, "INSERT": kVK_Help,
        ]
        for (name, code) in named {
            XCTAssertEqual(try items("{\(name)}"), [.key(UInt16(code), [], count: 1)], name)
        }
    }

    func testReadsDelays() throws {
        XCTAssertEqual(try items("{DELAY 500}{DELAY=40}{CLEARFIELD}{C:a comment}"),
                       [.wait(milliseconds: 500), .keyDelay(milliseconds: 40), .clearField])
    }

    func testModifiersApplyToTheNextItemOnly() throws {
        XCTAssertEqual(try items("+{TAB}^a%b#cd^+x"), [
            .key(tab, .shift, count: 1), .character("a", .control), .character("b", .option), .character("c", .command),
            .character("d", []), .character("x", [.control, .shift]),
        ])
        XCTAssertEqual(try items("a+"), [.character("a", []), .character("+", [])], "A sign with nothing after it is text")
    }

    func testBracesAndSignsCanBeText() throws {
        XCTAssertEqual(try items("{{}{}}{+}{^}{%}{#}{~}(~)"), "{}+^%#~(~)".map { .character($0, []) })
    }

    func testRefusesUnmatchedBracesAndNumbersPastTheLimit() {
        for text in ["{USERNAME", "a}", "{TAB}}", "{", "+{", "{{USERNAME}"] {
            XCTAssertThrowsError(try AutoTypeSequence(parsing: text), text) {
                XCTAssertEqual($0 as? AutoTypeSequence.ParseError, .unmatchedBrace)
            }
        }
        for text in ["{TAB 101}", "{DELAY 10001}", "{DELAY=501}"] {
            XCTAssertThrowsError(try AutoTypeSequence(parsing: text), text) {
                XCTAssertEqual($0 as? AutoTypeSequence.ParseError, .outOfRange(text))
            }
        }
    }

    private func items(_ text: String) throws -> [AutoTypeSequence.Item] { try AutoTypeSequence(parsing: text).items }

    // MARK: - Plan

    func testAPlanTypesValuesAsTextAndNeverReadsThemAsASequence() throws {
        let plan = try plan("{USERNAME}{TAB 2}{PASSWORD}{ENTER}", ["{USERNAME}": "é👨‍👩‍👧", "{PASSWORD}": "+{TAB}\t\r\n"])
        XCTAssertEqual(plan.actions, [
            .type("é"), .type("👨‍👩‍👧"), .press(tab, []), .press(tab, []),
            .type("+"), .type("{"), .type("T"), .type("A"), .type("B"), .type("}"), .press(tab, []), .press(enter, []),
            .press(enter, []),
        ])
    }

    func testAPlanPressesShortcutsByKey() throws {
        XCTAssertEqual(try plan("#a{CLEARFIELD}", [:]).actions, [
            .press(42, .command), .press(UInt16(kVK_LeftArrow), .command),
            .press(UInt16(kVK_RightArrow), [.command, .shift]), .press(UInt16(kVK_Delete), []),
        ])
        XCTAssertThrowsError(try AutoTypePlan(sequence: "x#ж", value: { _, _ in nil }, keyCode: { _ in nil })) {
            XCTAssertEqual($0 as? AutoTypePlan.PlanError, .unsupported("ж"))
        }
    }

    func testAnUnknownItemRefusesTheWholePlan() {
        XCTAssertThrowsError(try plan("{USERNAME}{BEEP 100 200}", ["{USERNAME}": "me"])) {
            XCTAssertEqual($0 as? AutoTypePlan.PlanError, .unsupported("{BEEP 100 200}"))
        }
        XCTAssertThrowsError(try plan("{USERNAME}{", ["{USERNAME}": "me"])) {
            XCTAssertEqual($0 as? AutoTypePlan.PlanError, .unmatchedBrace)
        }
        XCTAssertThrowsError(try plan("{NOTES}", ["{NOTES}": String(repeating: "a", count: 5_001)])) {
            XCTAssertEqual($0 as? AutoTypePlan.PlanError, .tooLong)
        }
    }

    func testAValueIsAskedForTheMomentItIsTyped() throws {
        var moments: [TimeInterval] = []
        _ = try AutoTypePlan(sequence: "{TOTP}{DELAY 2000}{DELAY=100}ab{TOTP}", value: { _, after in
            moments.append(after)
            return "1"
        }, keyCode: { _ in nil })
        XCTAssertEqual(moments.count, 2)
        XCTAssertEqual(moments[0], 0, accuracy: 0.001)
        XCTAssertEqual(moments[1], 2.22, accuracy: 0.001)
    }

    private func plan(_ sequence: String, _ values: [String: String]) throws -> AutoTypePlan {
        try AutoTypePlan(sequence: sequence, value: { placeholder, _ in values[placeholder] }, keyCode: { _ in 42 })
    }

    // MARK: - Settings in the file

    func testTheEntrysSequenceWinsThenTheNearestGroupsThenTheDefault() throws {
        let root = group("<DefaultAutoTypeSequence>{TITLE}</DefaultAutoTypeSequence>", "<EnableAutoType>null</EnableAutoType>")
        let empty = group("<DefaultAutoTypeSequence></DefaultAutoTypeSequence>")
        let near = group("<DefaultAutoTypeSequence>{URL}&amp;</DefaultAutoTypeSequence>")

        XCTAssertEqual(availability(autoType: "<DefaultSequence>{NOTES}</DefaultSequence>", in: [near, root]), .sequence("{NOTES}"))
        XCTAssertEqual(availability(autoType: "<Enabled>True</Enabled><DefaultSequence/>", in: [near, root]), .sequence("{URL}&"))
        XCTAssertEqual(availability(autoType: nil, in: [empty, root]), .sequence("{TITLE}"))
        XCTAssertEqual(availability(autoType: nil, in: [empty]), .sequence(AutoTypeSettings.defaultSequence))
        XCTAssertEqual(
            availability(autoType: "<Association><Window>x</Window><KeystrokeSequence>{F1}</KeystrokeSequence></Association>",
                         in: []),
            .sequence(AutoTypeSettings.defaultSequence), "A sequence for one window's title is not the entry's own")
    }

    func testTheDefaultLeavesOutWhatTheEntryLacks() {
        let password = EncryptedValue.sealedForTesting
        XCTAssertEqual(AutoTypeSettings.availability(for: KPEntry(password: password), in: []), .sequence("{PASSWORD}{ENTER}"))
        XCTAssertEqual(AutoTypeSettings.availability(for: KPEntry(username: "me"), in: []), .sequence("{USERNAME}{ENTER}"))
        XCTAssertEqual(AutoTypeSettings.availability(for: KPEntry(title: "Note"), in: []), .nothingToType)
    }

    func testAutoTypeCanBeTurnedOff() {
        let off = group("<EnableAutoType>False</EnableAutoType>")
        let on = group("<EnableAutoType>true</EnableAutoType>")
        let inherits = group("<EnableAutoType>null</EnableAutoType>")

        XCTAssertEqual(availability(autoType: "<Enabled>False</Enabled>", in: [on]), .disabledForEntry)
        XCTAssertEqual(availability(autoType: nil, in: [inherits, off]), .disabledForGroup)
        XCTAssertEqual(availability(autoType: nil, in: [on, off]), .sequence(AutoTypeSettings.defaultSequence),
                       "The nearest group that says so decides")
        XCTAssertNotNil(AutoTypeSettings.Availability.disabledForEntry.unavailableReason)
        XCTAssertNotNil(AutoTypeSettings.Availability.disabledForGroup.unavailableReason)
        XCTAssertNil(AutoTypeSettings.Availability.sequence("a").unavailableReason)
    }

    private func availability(autoType: String?, in groups: [KPGroup]) -> AutoTypeSettings.Availability {
        let entry = KPEntry(username: "me", password: .sealedForTesting,
                            unknownXML: autoType.map { nodes("<AutoType>\($0)</AutoType>") } ?? .empty)
        return AutoTypeSettings.availability(for: entry, in: groups)
    }

    private func group(_ xml: String...) -> KPGroup {
        KPGroup(name: "Group", unknownXML: OpaqueXMLNodes(nodes: xml.map { .init(insertionIndex: 0, xml: $0) }))
    }

    private func nodes(_ xml: String) -> OpaqueXMLNodes { OpaqueXMLNodes(nodes: [.init(insertionIndex: 0, xml: xml)]) }
}

private extension EncryptedValue {
    static var sealedForTesting: EncryptedValue {
        (try? .encrypt("secret", using: .init(size: .bits256))) ?? .empty
    }
}
#endif
