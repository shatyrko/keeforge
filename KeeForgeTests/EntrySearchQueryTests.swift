import XCTest
@testable import KeeForge

final class EntrySearchQueryTests: XCTestCase {
    private let mail = KPEntry(
        title: "Mail", username: "anna@example.com", url: "https://mail.example.com", notes: "Work account",
        tags: ["work"], customFields: [
            "Customer number": "KD-4711", "Door PIN": "9988", "KP2A_URL_1": "https://second.example.net",
            "_etm_title_1": "internal", "KeePassXC-Browser Settings": "{\"Allow\":[\"internal\"]}",
        ],
        protectedStringKeys: ["Door PIN"]
    )
    private let shop = KPEntry(
        title: "Shop", username: "Anna", url: "https://shop.example.org", notes: "buy at mail order",
        tags: ["Favorite", "old"], customFields: ["Customer number": "KD-9000"], expires: true, expiryTime: .distantPast
    )
    private let router = KPEntry(title: "Router -5 \"home\"", username: "admin", notes: "user:guest is off")

    private func titles(_ query: String, includesProtectedFields: Bool = true) -> [String] {
        var index = EntrySearchIndex(includesProtectedFields: includesProtectedFields)
        index.append(mail, tags: mail.tags, groupPath: ["Private", "Mail accounts"])
        index.append(shop, tags: shop.tags + ["inherited"], groupPath: ["Private"])
        index.append(router, tags: [], groupPath: [])
        return index.entries(matching: query).map(\.title)
    }

    func testPlainSearchFindsUnprotectedCustomFieldsOnly() {
        XCTAssertEqual(titles("kd-4711"), ["Mail"])
        XCTAssertEqual(titles("9988"), [], "A protected custom field stays out of search")
        XCTAssertEqual(titles("internal"), [], "So does what other apps store for themselves")
    }

    func testPlainTextKeepsItsMeaning() {
        XCTAssertEqual(titles("mail order"), ["Shop"], "A phrase is searched as it stands")
        XCTAssertEqual(titles("https://mail"), ["Mail"])
        XCTAssertEqual(titles("-5"), [router.title], "A sign alone in front belongs to the text")
        XCTAssertEqual(titles("Router -"), [router.title])
        XCTAssertNil(EntrySearchQuery("is: this"))
        XCTAssertNil(EntrySearchQuery("user:"))
        XCTAssertNil(EntrySearchQuery("is:unknown"))
    }

    func testFields() {
        XCTAssertEqual(titles("title:mail"), ["Mail"], "The note about mail order does not count")
        XCTAssertEqual(titles("user:anna"), ["Mail", "Shop"])
        XCTAssertEqual(titles("USERNAME:anna url:.org"), ["Shop"], "Every term must match")
        XCTAssertEqual(titles("url:second"), ["Mail"])
        XCTAssertEqual(titles("notes:work"), ["Mail"])
        XCTAssertEqual(titles("tag:inherited"), ["Shop"])
        XCTAssertEqual(titles("group:private"), ["Mail", "Shop"], "Groups inside count too")
        XCTAssertEqual(titles("group:\"/private/mail\""), ["Mail"])
        XCTAssertEqual(titles("field:customer"), ["Mail", "Shop"])
        XCTAssertEqual(titles("field:kd-9"), ["Shop"])
        XCTAssertEqual(titles("field:door"), [])
        XCTAssertEqual(titles("_\"x\""), [])
        XCTAssertEqual(titles("_pin:4711"), [], "Another field's value does not count")
        XCTAssertEqual(titles("mail user:"), [], "An unfinished field alone is plain text")
        XCTAssertEqual(titles("mail title:shop user:"), ["Shop"], "An unfinished term is ignored")
    }

    func testNamedCustomField() {
        let entry = KPEntry(title: "A", customFields: ["PIN": "12", "Other": "12"])
        let protected = KPEntry(title: "B", customFields: ["PIN": "12"], protectedStringKeys: ["PIN"])
        let index = EntrySearchIndex(entries: [entry, protected])
        XCTAssertEqual(index.entries(matching: "_pin:12").map(\.title), ["A"])
        XCTAssertEqual(index.entries(matching: "_pin:13").map(\.title), [])
    }

    func testSignsAndQuotes() {
        XCTAssertEqual(titles("user:anna -tag:old"), ["Mail"])
        XCTAssertEqual(titles("example -shop"), ["Mail"])
        XCTAssertEqual(titles("!user:anna"), [router.title])
        XCTAssertEqual(titles("+user:Anna"), ["Shop"], "The whole value, as written")
        XCTAssertEqual(titles("+user:anna"), [])
        XCTAssertEqual(titles("*user:^an+a$"), ["Shop"])
        XCTAssertEqual(titles("*user:(an"), [], "An unfinished expression finds nothing")
        XCTAssertEqual(titles("url:mail*com"), ["Mail"])
        XCTAssertEqual(titles("\"mail order\""), ["Shop"])
        XCTAssertEqual(titles("notes:\"work acc"), ["Mail"], "A quote still open runs to the end")
        XCTAssertEqual(titles("notes:“work account”"), ["Mail"])
    }

    func testStates() {
        XCTAssertEqual(titles("is:expired"), ["Shop"])
        XCTAssertEqual(titles("is:favorite"), ["Shop"])
        XCTAssertEqual(titles("-is:expired user:anna"), ["Mail"])
        XCTAssertEqual(titles("has:code"), [])
        XCTAssertEqual(titles("has:passkey"), [])
        let file = KPEntry(title: "File", attachments: [KPAttachment(name: "scan.pdf", ref: 0)])
        let index = EntrySearchIndex(entries: [file, mail])
        XCTAssertEqual(index.entries(matching: "has:attachment").map(\.title), ["File"])
        XCTAssertEqual(index.entries(matching: "attachment:.pdf").map(\.title), ["File"])
    }

    func testProtectedStandardFieldsFollowTheSetting() {
        let entry = KPEntry(title: "A", username: "anna", protectedStringKeys: ["UserName"])
        var index = EntrySearchIndex(includesProtectedFields: false)
        index.append(entry, tags: [], groupPath: [])
        XCTAssertEqual(index.entries(matching: "user:anna").count, 0)
        XCTAssertEqual(EntrySearchIndex(entries: [entry]).entries(matching: "user:anna").count, 1)
    }

    func testThereIsNoWayToSearchPasswords() {
        for query in ["password:x", "pw:x", "p:x"] { XCTAssertNil(EntrySearchQuery(query)) }
    }

    func testARunawayExpressionStops() {
        let entries = (0..<200).map { KPEntry(title: "\($0)", notes: String(repeating: "a", count: 40) + "!") }
        let index = EntrySearchIndex(entries: entries)
        let start = ContinuousClock.now
        XCTAssertEqual(index.entries(matching: "*notes:^(a|aa)+$").count, 0)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }
}
