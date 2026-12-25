#if os(macOS)
import AppKit
import CryptoKit
import KDBXXML
import XCTest
@testable import KeeForge

@MainActor
final class DatabaseTextExportTests: XCTestCase {
    private let key = SymmetricKey(size: .bits256)
    private var folder: URL!

    override func setUp() async throws {
        try await super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
        try await super.tearDown()
    }

    // MARK: - CSV

    func testCSVKeepsEveryCharacterAndReadsBackAsTheSameEntries() throws {
        let password = "=1+1,\"q\"\"\n\r\nü🔑\t;'"
        let database = try makeDatabase(entries: [
            try entry("Shop \"A\"", username: "me, myself", password: password, url: "https://shop.example/?a=1,2", notes: "one\n\"two\"\n"),
        ], subgroupEntries: [try entry("Inner", username: "x", password: "{REF:P@T:Shop}")], recycled: [try entry("Gone", password: "gone-secret")])

        let data = try DatabaseTextExporter.export(database, name: "Demo", as: .csv).data
        let text = String(decoding: data, as: UTF8.self)

        XCTAssertTrue(text.hasPrefix("\"Group\",\"Title\",\"Username\",\"Password\",\"URL\",\"Notes\",\"TOTP\",\"Icon\",\"Last Modified\",\"Created\"\n"))
        XCTAssertFalse(text.contains("gone-secret"), "the recycle bin is left out")
        let records = try CSVReader.records(in: text)
        XCTAssertEqual(records.count, 3)
        XCTAssertEqual(records[1].fields, ["Root", "Shop \"A\"", "me, myself", password, "https://shop.example/?a=1,2", "one\n\"two\"\n",
                                           "otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP", "0", "2023-11-14T22:13:20Z", "2020-09-13T12:26:40Z"])
        XCTAssertEqual(records[2].fields.prefix(4), ["Root/Sub", "Inner", "x", "{REF:P@T:Shop}"], "references stay unresolved")

        let preview = try PasswordImportFile.preview(from: data)
        let item = try XCTUnwrap(preview.items.first)
        XCTAssertEqual(item.draft.title, "Shop \"A\"")
        XCTAssertEqual(item.draft.password, password)
        XCTAssertEqual(item.modificationTime, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(preview.verificationCodeCount, 1)
    }

    // MARK: - HTML

    func testHTMLEscapesEverythingAndLoadsNothing() throws {
        let hostile = "</td><script>alert('x')</script><img src=\"https://evil.example/\">&"
        let database = try makeDatabase(entries: [
            try entry(hostile, username: hostile, password: hostile, url: "javascript:alert(1)", notes: hostile, fields: [hostile: hostile]),
        ], recycled: [try entry("Gone", password: "gone-secret")], groupName: hostile)

        let text = String(decoding: try DatabaseTextExporter.export(database, name: hostile, as: .html).data, as: UTF8.self)

        for tag in ["<script", "<img", "<a ", "<link", "<iframe"] { XCTAssertFalse(text.contains(tag), tag) }
        XCTAssertTrue(text.contains("default-src 'none'"))
        XCTAssertTrue(text.contains("&lt;/td&gt;&lt;script&gt;alert(&#39;x&#39;)"))
        XCTAssertFalse(text.contains("gone-secret"))
        XCTAssertNoThrow(try XMLDocument(xmlString: text.replacingOccurrences(of: "<meta charset=\"utf-8\">", with: "")
            .replacingOccurrences(of: "'unsafe-inline'\">", with: "'unsafe-inline'\"/>").replacingOccurrences(of: "<!DOCTYPE html>\n", with: "")),
            "every element is closed")
    }

    // MARK: - KeePass XML

    func testXMLHoldsPlainValuesFilesHistoryAndTheRecycleBin() throws {
        let password = "<&>\"]]>\r\n é🔑"
        var shop = try entry("Shop", password: password, fields: ["Pin": "12<34"])
        shop.protectedStringKeys = ["Pin"]
        shop.attachments = [KPAttachment(name: "a.txt", ref: 1)]
        shop.history = [try entry("Older", password: "old-secret")]
        let database = try makeDatabase(entries: [shop], recycled: [try entry("Gone", password: "gone-secret")],
                                        pool: [Data([1]) + Data("zero".utf8), Data([1]) + Data("file one".utf8)])

        let output = try DatabaseTextExporter.export(database, name: "Demo", as: .xml)
        let document = try XMLDocument(data: output.data)

        XCTAssertEqual(output.alteredValueCount, 0)
        XCTAssertTrue(try document.nodes(forXPath: "//Value[@Protected]").isEmpty)
        XCTAssertEqual(try strings(document, "Root/Group/Entry/String[Key='Password']/Value"), [password])
        XCTAssertEqual(try strings(document, "Root/Group/Entry/String[Key='Pin']/Value"), ["12<34"])
        XCTAssertEqual(try document.nodes(forXPath: "//String[Key='Pin']/Value[@ProtectInMemory='True']").count, 1)
        XCTAssertEqual(try strings(document, "//History/Entry/String[Key='Password']/Value"), ["old-secret"])
        XCTAssertTrue(try strings(document, "//String[Key='Password']/Value").contains("gone-secret"))
        XCTAssertEqual(try strings(document, "Root/Group/Entry/Times/LastModificationTime"), ["2023-11-14T22:13:20Z"])

        let reference = try XCTUnwrap(document.nodes(forXPath: "//Entry/Binary/Value/@Ref").first?.stringValue)
        let file = try strings(document, "KeePassFile/Meta/Binaries/Binary[@ID='\(reference)']").first
        XCTAssertEqual(file.flatMap { Data(base64Encoded: $0) }, Data("file one".utf8))
        XCTAssertEqual(try document.nodes(forXPath: "KeePassFile/Meta/Binaries").count, 1)
    }

    func testXMLReplacesCharactersItCannotHoldAndCountsTheValues() throws {
        let database = try makeDatabase(entries: [try entry("Odd", password: "a\u{1}b\u{2}")])

        let output = try DatabaseTextExporter.export(database, name: "Demo", as: .xml)

        XCTAssertEqual(output.alteredValueCount, 1)
        XCTAssertEqual(try strings(XMLDocument(data: output.data), "//String[Key='Password']/Value"), ["a\u{FFFD}b\u{FFFD}"])
    }

    // MARK: - The model

    func testExportAuthenticatesInsideTheGracePeriodAndWritesAPrivateFile() async throws {
        let prompts = Prompts()
        let session = try await makeSession(prompts)
        try await session.secretAccess.authenticate(reason: "earlier")
        let model = MacTextExportModel(session: session)
        let url = folder.appendingPathComponent("out.csv")
        try Data(repeating: 65, count: 10_000).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        await model.export { name, format in
            XCTAssertEqual(prompts.reasons.count, 2)
            XCTAssertTrue(name.hasSuffix(".csv"))
            XCTAssertEqual(format, .csv)
            return url
        }

        XCTAssertEqual(model.summary, .init(fileName: "out.csv", alteredValueCount: 0))
        XCTAssertEqual(try CSVReader.records(in: String(contentsOf: url, encoding: .utf8)).count, 2)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["out.csv"])
    }

    func testNothingIsWrittenWithoutAuthenticationOrAfterALock() async throws {
        let url = folder.appendingPathComponent("out.csv")
        var asked = 0

        let unavailable = MacTextExportModel(session: try await makeSession(Prompts(), available: false))
        await unavailable.export { _, _ in asked += 1; return url }
        XCTAssertNotNil(unavailable.errorMessage)

        let refusing = Prompts()
        refusing.error = CancellationError()
        let refused = MacTextExportModel(session: try await makeSession(refusing))
        await refused.export { _, _ in asked += 1; return url }
        XCTAssertNil(refused.errorMessage)
        XCTAssertEqual(asked, 0)

        let session = try await makeSession(Prompts())
        let locked = MacTextExportModel(session: session)
        await locked.export { _, _ in session.lockRequest(force: true); return url }
        XCTAssertNil(locked.summary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testAFailedWriteIsReported() async throws {
        let model = MacTextExportModel(session: try await makeSession(Prompts()))
        await model.export { [folder] _, _ in folder?.appendingPathComponent("missing/out.csv") }
        XCTAssertNil(model.summary)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isExporting)
    }

    // MARK: - The command and the sheet

    func testTheCommandNeedsAQuietUnlockedWindowAndALockEndsTheSheet() async throws {
        let session = try await makeSession(Prompts())
        let presentation = MacWorkspacePresentation()
        let commands = MacWorkspaceCommands(session: session, presentation: presentation)
        XCTAssertTrue(commands.canExportUnencrypted)
        presentation.fileMerge = true
        XCTAssertFalse(commands.canExportUnencrypted)
        presentation.fileMerge = false

        let sheets = MacWorkspaceSheets(session: session, presentation: presentation) { NSWindow() }
        sheets.present = { _, _, _ in }
        sheets.start()
        commands.exportUnencrypted()
        for _ in 0..<100 where sheets.textExport == nil { await Task.yield() }
        XCTAssertNotNil(sheets.textExport)
        XCTAssertFalse(commands.canExportUnencrypted)
        XCTAssertFalse(commands.canImportPasswords)

        session.lockRequest(force: true)
        for _ in 0..<100 where presentation.textExport { await Task.yield() }
        XCTAssertFalse(presentation.textExport)
        XCTAssertNil(sheets.textExport)
        XCTAssertFalse(commands.canExportUnencrypted)
        sheets.invalidate()
    }

    // MARK: - Helpers

    private final class Prompts {
        var reasons: [String] = []
        var error: Error?
    }

    private func makeSession(_ prompts: Prompts, available: Bool = true) async throws -> DatabaseViewModel {
        let gate = SecretAccessGate(gracePeriod: { .never }, isAuthenticationAvailable: { available }, prompt: { reason in
            prompts.reasons.append(reason)
            if let error = prompts.error { throw error }
        })
        let root = KPGroup(name: "Root", entries: [try entry("Login", password: "secret")])
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, secretAccess: gate, bundle: Bundle(for: Self.self))
        addTeardownBlock { @MainActor in session.lockRequest(force: true) }
        return session
    }

    private func entry(_ title: String, username: String = "", password: String, url: String = "", notes: String = "",
                       fields: [String: String] = [:]) throws -> KPEntry {
        KPEntry(title: title, username: username, password: try EncryptedValue.encrypt(password, using: key), url: url, notes: notes,
                customFields: fields,
                totpConfig: title.hasPrefix("Shop \"") ? TOTPConfig(secret: try EncryptedValue.encrypt("JBSWY3DPEHPK3PXP", using: key)) : nil,
                otpURL: title.hasPrefix("Shop \"") ? "otpauth://totp/Shop?secret=JBSWY3DPEHPK3PXP" : nil,
                creationTime: Date(timeIntervalSince1970: 1_600_000_000), lastModificationTime: Date(timeIntervalSince1970: 1_700_000_000))
    }

    /// The nameless document root, the database's own group in it, and a recycle bin.
    private func makeDatabase(entries: [KPEntry], subgroupEntries: [KPEntry] = [], recycled: [KPEntry] = [],
                              groupName: String = "Sub", pool: [Data]? = nil) throws -> DatabaseDraft {
        let bin = KPGroup(name: "Recycle Bin", entries: recycled)
        let top = KPGroup(name: "Root", entries: entries, groups: [KPGroup(name: groupName, entries: subgroupEntries), bin])
        return DatabaseDraft(rootGroup: KPGroup(name: "", groups: [top]), meta: KPMeta(recycleBin: .group(bin.id)), sessionKey: key, binaryPoolFields: pool)
    }

    private func strings(_ document: XMLDocument, _ path: String) throws -> [String] {
        try document.nodes(forXPath: path.hasPrefix("//") || path.hasPrefix("KeePassFile") ? path : "KeePassFile/" + path)
            .map { $0.stringValue ?? "" }
    }
}
#endif
