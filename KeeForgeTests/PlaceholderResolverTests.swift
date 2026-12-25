import CryptoKit
import XCTest
@testable import KeeForge

/// Expected values come from KeePassXC's own tests (`tests/TestEntry.cpp`) and `keepassxc-cli show`.
final class PlaceholderResolverTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)

    private func entry(
        _ title: String = "", username: String = "", password: String = "", url: String = "", notes: String = "",
        fields: [String: String] = [:], protected: Set<String> = []
    ) throws -> KPEntry {
        KPEntry(title: title, username: username, password: try EncryptedValue.encrypt(password, using: key),
                url: url, notes: notes, customFields: fields, protectedStringKeys: protected)
    }

    private func resolve(_ text: String, for entry: KPEntry, among entries: [KPEntry] = []) -> String? {
        FieldReferenceResolver(entries: entries + [entry], sessionKey: key)
            .resolve(text, for: entry, clearance: .protectedValues).value
    }

    func testTheEntrysOwnFieldsInAnyCase() throws {
        let entry = try entry("Shop", username: "ann", password: "pw", url: "https://shop.example", notes: "Note",
                              fields: ["Customer No": "42", "Key": "in {TITLE}"])
        XCTAssertEqual(resolve("{TITLE}|{username}|{Password}|{URL}|{NOTES}", for: entry),
                       "Shop|ann|pw|https://shop.example|Note")
        XCTAssertEqual(resolve("{S:Customer No}|{S:Key}|{S:UserName}|{S:Password}", for: entry), "42|in Shop|ann|pw")
        XCTAssertEqual(resolve("a{S:Missing}b", for: entry), "ab", "A field the entry lacks is empty")
        XCTAssertEqual(resolve("{UUID}", for: entry), entry.id.kdbxHexString.lowercased())
        XCTAssertEqual(resolve("{TOTP}", for: entry), "", "No code to give")
    }

    func testURLParts() throws {
        let entry = try entry(url: "https://user:pw@keepassxc.org:80/path/example.php?q=e&s=t+2#fragment")
        let expected = [
            "RMVSCM": "//user:pw@keepassxc.org:80/path/example.php?q=e&s=t+2#fragment",
            "WITHOUTSCHEME": "//user:pw@keepassxc.org:80/path/example.php?q=e&s=t+2#fragment",
            "SCM": "https", "SCHEME": "https", "HOST": "keepassxc.org", "PORT": "80", "PATH": "/path/example.php",
            "QUERY": "q=e&s=t+2", "USERINFO": "user:pw", "USERNAME": "user", "PASSWORD": "pw", "FRAGMENT": "fragment",
        ]
        for (part, value) in expected {
            XCTAssertEqual(resolve("{URL:\(part)}", for: entry), value, part)
        }
        XCTAssertEqual(resolve("{URL:PORT}{URL:HOST}", for: try self.entry()), "", "No URL, no parts")
        XCTAssertEqual(resolve("{URL:PORT}", for: try self.entry(url: "https://a.example")), "-1")
        XCTAssertEqual(resolve("{URL:NOPE}", for: entry), "{URL:NOPE}")
    }

    func testURLPartsOfUnusualURLs() throws {
        func parts(_ url: String, _ names: String...) throws -> [String?] {
            let entry = try entry(url: url)
            return names.map { resolve("{URL:\($0)}", for: entry) }
        }
        XCTAssertEqual(
            try parts("https://User%20N:p%40w@Host.Example.org:8443/a%20b/c%2Fd?q=%C3%BC&x=%26%20#fr%20ag%23",
                      "RMVSCM", "HOST", "PATH", "QUERY", "FRAGMENT", "USERINFO", "PASSWORD"),
            ["//User N:p%40w@host.example.org:8443/a b/c%2Fd?q=ü&x=%26 #fr ag%23", "host.example.org", "/a b/c/d",
             "q=ü&x=%26 ", "fr ag%23", "User N:p@w", "p@w"]
        )
        XCTAssertEqual(try parts("example.com/path?x=1", "RMVSCM", "SCM", "HOST", "PATH"),
                       ["example.com/path?x=1", "", "", "example.com/path"])
        XCTAssertEqual(try parts("http://[::1]:80/a", "RMVSCM", "HOST", "PORT"), ["//[::1]:80/a", "::1", "80"])
        XCTAssertEqual(try parts("https://a.example:99999/x", "RMVSCM", "HOST", "PORT", "PATH"), ["", "a.example", "-1", "/x"])
        XCTAssertEqual(try parts("https://a b.example/p q?r s", "RMVSCM", "HOST", "PATH", "QUERY"), ["", "", "/p q", "r s"])
        XCTAssertEqual(try parts("http://a.example/%zz%41", "RMVSCM", "PATH"), ["//a.example/%25zz%2541", "/%zz%41"])
        XCTAssertEqual(try parts("https://h.de/a%FFb", "RMVSCM", "PATH"), ["//h.de/a%FFb", "/a\u{FFFD}b"])
    }

    func testValuesHoldingPlaceholdersResolveInTurn() throws {
        let first = try entry("{USERNAME}", username: "{PASSWORD}", password: "{URL}", url: "{S:CustomTitle}",
                              fields: ["CustomTitle": "RecursiveValue"])
        XCTAssertEqual(resolve(first.title, for: first), "RecursiveValue")

        let second = try entry("Entry2Title", username: "{S:Name}", password: "{REF:P@I:\(first.id.kdbxHexString)}",
                               url: "http://{S:IpAddress}:{S:Port}/{S:Uri}",
                               fields: ["Name": "ann", "IpAddress": "127.0.0.1", "Port": "1234", "Uri": "uri/path"])
        let id = second.id.kdbxHexString
        let third = try entry()
        func asked(_ text: String) -> String? { resolve(text, for: third, among: [first, second]) }
        XCTAssertEqual(asked("{REF:U@I:\(id)}"), "ann", "The target's placeholders are the target's own")
        XCTAssertEqual(asked("{REF:P@I:\(id)}"), "RecursiveValue")
        XCTAssertEqual(asked("{REF:A@I:\(id)}"), "http://127.0.0.1:1234/uri/path")

        let parts = try entry("title+{URL:Path}+{URL:Fragment}+title", url: "{S:Scheme}://h{S:Path}#{S:Fragment}",
                              fields: ["Scheme": "http", "Path": "/some/path", "Fragment": "fragment"])
        XCTAssertEqual(resolve(parts.title, for: parts), "title+/some/path+fragment+title")
        XCTAssertEqual(resolve("{REF:T@I:{UUID}}", for: second, among: [first]), "Entry2Title")
    }

    func testAnythingElseStaysLiteral() throws {
        let entry = try entry("T")
        for text in ["{lots} {of} {braces}", "{}", "{", "}{", "{TITLE", "TITLE}", "{ TITLE }", "{T-CONV}", "{DT_}", "{ü}"] {
            XCTAssertEqual(resolve(text, for: entry), text)
            XCTAssertFalse(FieldReferenceResolver.containsPlaceholder(text), text)
        }
        XCTAssertEqual(resolve("{a {TITLE} b} {{TITLE}} {{TITLE}", for: entry), "{a T b} T {T")
        XCTAssertEqual(resolve("\\{TITLE\\}", for: entry), "{TITLE}", "KeePassXC's escape")
        XCTAssertEqual(resolve("{DB_DIR}", for: entry), "{DB_DIR}", "No folder known")
        let resolver = FieldReferenceResolver(entries: [], sessionKey: nil, databaseDirectory: { "/Vaults" })
        XCTAssertEqual(resolver.resolve("{db_dir}/a", for: entry), .resolved("/Vaults/a"))
    }

    func testDates() throws {
        let date = Date(timeIntervalSince1970: 1_767_323_045)
        let resolver = FieldReferenceResolver(entries: [], sessionKey: nil)
        func resolve(_ text: String) -> String? { resolver.resolve(text, for: KPEntry(title: ""), date: date).value }
        XCTAssertEqual(resolve("{DT_UTC_SIMPLE}"), "20260102030405")
        XCTAssertEqual(resolve("{DT_UTC_YEAR}-{DT_UTC_MONTH}-{DT_UTC_DAY} {DT_UTC_HOUR}:{DT_UTC_MINUTE}:{DT_UTC_SECOND}"),
                       "2026-01-02 03:04:05")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMddHHmmss"
        XCTAssertEqual(resolve("{DT_SIMPLE}"), formatter.string(from: date))
        XCTAssertEqual(resolve("{DT_YEAR}{DT_MONTH}{DT_DAY}{DT_HOUR}{DT_MINUTE}{DT_SECOND}"), formatter.string(from: date))
    }

    func testConversions() throws {
        let first = try entry("Title1", username: "Username1", password: "Password1",
                              url: "https://example.com/?test=3423&h=sdsds")
        func asked(_ text: String) -> String? { resolve(text, for: first) }
        XCTAssertEqual(asked("{T-CONV:/{USERNAME}/lower/} {T-CONV:/{PASSWORD}/upper/}"), "username1 PASSWORD1")
        XCTAssertEqual(asked("{T-CONV:/{PASSWORD}/base64/}"), "UGFzc3dvcmQx")
        XCTAssertEqual(asked("{T-CONV:/{PASSWORD}/hex/}"), "50617373776f726431")
        XCTAssertEqual(asked("{T-CONV:/{URL}/uri/}"), "https%3A%2F%2Fexample.com%2F%3Ftest%3D3423%26h%3Dsdsds")
        XCTAssertEqual(asked("{T-CONV:/https%3A%2F%2Fexample.com%2F%3Ftest%3D3423%26h%3Dsdsds/uri-dec/}"), first.url)
        XCTAssertEqual(asked("a{T-CONV:/{USERNAME}/junk/}{T-CONV:}{T-CONV:/x/upper}b"), "ab")
        let second = try entry("Title2", username: "{T-CONV:/{REF:U@I:\(first.id.kdbxHexString)}/UPPER/}",
                               url: "cmd://ssh {USERNAME}@server.com")
        XCTAssertEqual(resolve(second.url, for: second, among: [first]), "cmd://ssh USERNAME1@server.com")
    }

    func testRegularExpressionReplacements() throws {
        let entry = try entry("SAP server1 12345", username: "{T-REPLACE-RX:/Username1/\\d$/2/}")
        XCTAssertEqual(resolve(#"-system={T-REPLACE-RX:/{Title}/(?i)^(.* )?(\w+(?=(\s* \d+$)))\3/$2/}"#, for: entry), "-system=server1")
        XCTAssertEqual(resolve(#"-client={T-REPLACE-RX:/{Title}/(?i)^.* (?=\d+$)//}"#, for: entry), "-client=12345")
        XCTAssertEqual(resolve("{USERNAME}", for: entry), "Username2")
        XCTAssertEqual(resolve("{T-REPLACE-RX:/a1b2/([a-z])(\\d)/$2\\1/}", for: entry), "1a2b")
        XCTAssertEqual(resolve("a{T-REPLACE-RX:/x/.*+?/y/}{T-REPLACE-RX:/x/.*/}b", for: entry), "ab", "Invalid")
        let escaped = try self.entry(username: "HMAC-SHA-256", url: "{T-REPLACE-RX:!{USERNAME}!\\{USERNAME\\}!!}")
        XCTAssertEqual(resolve(escaped.url, for: escaped), "HMAC-SHA-256")
    }

    // MARK: - Limits

    func testARunawayExpressionStaysLiteral() throws {
        let text = "{T-REPLACE-RX:/\(String(repeating: "a", count: 60))!/(a+)+$/x/}"
        let start = ContinuousClock.now
        XCTAssertEqual(resolve(text, for: try entry()), text)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        let long = "{T-REPLACE-RX:/\(String(repeating: "a", count: 10_001))/a/b/}"
        XCTAssertEqual(resolve(long, for: try entry()), long)
    }

    func testSelfReferencesEnd() throws {
        XCTAssertEqual(resolve("{PASSWORD}", for: try entry(password: "{PASSWORD}")), "{PASSWORD}")
        let filler = String(repeating: "x", count: 50_000)
        let growing = try entry(notes: filler + String(repeating: "{NOTES}", count: 50))
        let start = ContinuousClock.now
        XCTAssertLessThan(try XCTUnwrap(resolve("{NOTES}", for: growing)).count, 2_000_000)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(20))
        let braces = String(repeating: "{", count: 50_000) + String(repeating: "}", count: 50_000)
        XCTAssertFalse(FieldReferenceResolver.containsPlaceholder(braces))
    }

    // MARK: - Protected values

    func testProtectedValuesNeedClearance() throws {
        var entry = try entry("T", username: "ann", password: "pw", url: "https://ann:{PASSWORD}@a.example", notes: "n",
                              fields: ["PIN": "1234", "Open": "o"], protected: ["PIN", "Notes"])
        entry.storedOTPFields = ["TimeOtp-Secret-Base32": try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key)]
        entry.passkeyPrivateKey = try EncryptedValue.encrypt("PEM", using: key)
        let resolver = FieldReferenceResolver(entries: [entry], sessionKey: key)
        for text in ["{PASSWORD}", "{S:Password}", "{S:PIN}", "{NOTES}", "{S:Notes}", "{URL}", "{URL:HOST}",
                     "{T-CONV:/{PASSWORD}/hex/}", "{T-REPLACE-RX:/x/x/{S:PIN}/}", "{no {PASSWORD}}",
                     "{REF:T@U:{PASSWORD}}", "{S:TimeOtp-Secret-Base32}"] {
            XCTAssertEqual(resolver.resolve(text, for: entry), .needsProtectedValue, text)
        }
        XCTAssertEqual(resolver.resolve("{TITLE} {USERNAME} {S:Open}", for: entry), .resolved("T ann o"))
        XCTAssertEqual(resolve("{URL}", for: entry), "https://ann:pw@a.example")
        XCTAssertEqual(resolve("{S:TimeOtp-Secret-Base32}", for: entry), "JBSWY3DPEHPK3PXP")
        XCTAssertEqual(resolve("{S:KPEX_PASSKEY_PRIVATE_KEY_PEM}", for: entry), "{S:KPEX_PASSKEY_PRIVATE_KEY_PEM}",
                       "A passkey's private key is never handed out")
    }

    func testAVerificationCodeNeedsNoClearance() throws {
        var entry = try entry()
        entry.totpConfig = TOTPConfig(secret: try EncryptedValue.encrypt("GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ", using: key))
        let resolver = FieldReferenceResolver(entries: [], sessionKey: key)
        let date = Date(timeIntervalSince1970: 59)
        XCTAssertEqual(resolver.resolve("{TOTP} {TimeOtp}", for: entry, date: date), .resolved("287082 287082"))
    }

    /// A website's value that spells a reference only once converted would pass a search for `{REF:`.
    func testUntrustedValuesWithAnyPlaceholderAreRecognized() throws {
        let bank = try entry("bank", password: "secret")
        let disguised = "{T-CONV:/%7BREF:P@T:bank%7D/uri-dec/}"
        XCTAssertEqual(resolve(disguised, for: try entry(), among: [bank]), "secret")
        for text in [disguised, "x{ref:p@t:bank}", "{TITLE}", "{{{s:a}}}", "{x {dt_utc_minute}}", "\\{a\\}"] {
            XCTAssertTrue(FieldReferenceResolver.containsPlaceholder(text), text)
        }
    }

    // MARK: - In the app

    @MainActor
    func testSurfacesShowAndCopyValuesAndHistoryResolvesItsOwnFields() async throws {
        let old = KPEntry(title: "Old name", username: "{TITLE}")
        let entry = KPEntry(title: "New name", username: "{TITLE}", url: "https://{S:Host}/{PASSWORD}",
                            customFields: ["Host": "a.example", "Login": "{USERNAME}@{S:Host}"], history: [old])
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: [entry]), bundle: Bundle(for: Self.self)
        )
        defer { session.lockRequest(force: true) }
        let live = try XCTUnwrap(session.entry(withID: entry.id))

        XCTAssertEqual(session.resolvingFieldReferences(of: .username, in: live), "New name")
        XCTAssertEqual(session.fieldReferenceResolution(of: "{S:Login}", in: live), .resolved("New name@a.example"))
        let version = try XCTUnwrap(live.history.first)
        XCTAssertEqual(session.resolvingFieldReferences(of: .username, in: version), "Old name")

        var copied: [String] = []
        DatabaseCommands.copyEntryValue(entryID: entry.id, in: session, action: EntrySecretAction(), isProtected: false,
                                        version: { $0.history.first }, raw: { $0.username },
                                        currentSession: { session }, copy: { copied.append($0) })
        XCTAssertEqual(copied, ["Old name"])
    }
}
