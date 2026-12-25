#if os(macOS)
import AppKit
#endif
import CryptoKit
import KDBXKit
import KDBXXML
import Synchronization
import XCTest
@testable import KeeForge

final class ReportExclusionTests: XCTestCase {
    private let sessionKey = SymmetricKey(size: .bits256)
    private let otherItem = "<Item><Key>Plugin</Key><Value>KnownBad true</Value></Item>"
    private let legacyItem = "<Item><Key>KnownBad</Key><Value>true</Value><LastModificationTime>x</LastModificationTime></Item>"

    private func entry(_ fragments: String..., history: [KPEntry] = []) -> KPEntry {
        KPEntry(title: "Mail", lastModificationTime: Date(timeIntervalSince1970: 1_000), history: history,
                unknownXML: OpaqueXMLNodes(nodes: fragments.map { .init(insertionIndex: 3, xml: $0) }))
    }

    private func applying(_ isExcluded: Bool, to entry: KPEntry) throws -> KPEntry {
        let draft = DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: sessionKey)
        return try XCTUnwrap(draft.apply(.setEntryExcludedFromReports(entryID: entry.id, isExcluded: isExcluded)).rootGroup.entries.first)
    }

    func testReadsBothMarksAndNothingElse() {
        XCTAssertTrue(entry("<QualityCheck>False</QualityCheck>").isExcludedFromReports)
        XCTAssertTrue(entry("<QualityCheck>false</QualityCheck>").isExcludedFromReports)
        XCTAssertTrue(entry("<CustomData>\(otherItem)\(legacyItem)</CustomData>").isExcludedFromReports)
        XCTAssertFalse(entry().isExcludedFromReports)
        XCTAssertFalse(entry("<QualityCheck>True</QualityCheck>").isExcludedFromReports)
        XCTAssertFalse(entry("<CustomData>\(otherItem)</CustomData>").isExcludedFromReports)
        XCTAssertFalse(entry("<CustomData><Item><Key>KnownBad</Key><Value>false</Value></Item></CustomData>").isExcludedFromReports)
    }

    func testExcludingIsOneTrackedEditThatKeepsOtherData() throws {
        let original = entry("<CustomData>\(otherItem)</CustomData>", "<Vendor>1</Vendor>")
        let excluded = try applying(true, to: original)
        XCTAssertTrue(excluded.isExcludedFromReports)
        XCTAssertEqual(Set(excluded.unknownXML.nodes.map(\.xml)),
                       ["<CustomData>\(otherItem)</CustomData>", "<Vendor>1</Vendor>", "<QualityCheck>False</QualityCheck>"])
        XCTAssertEqual(excluded.history.count, 1)
        XCTAssertFalse(try XCTUnwrap(excluded.history.first).isExcludedFromReports)
        XCTAssertGreaterThan(try XCTUnwrap(excluded.lastModificationTime), Date(timeIntervalSince1970: 1_000))

        let same = try applying(true, to: excluded)
        XCTAssertEqual(same.history.count, 1, "An entry already in that state is untouched")
        XCTAssertEqual(same.lastModificationTime, excluded.lastModificationTime)
    }

    func testIncludingRemovesBothMarksAndKeepsOtherCustomData() throws {
        let included = try applying(false, to: entry("<QualityCheck>False</QualityCheck>",
                                                     "<CustomData>\(legacyItem)\(otherItem)</CustomData>"))
        XCTAssertFalse(included.isExcludedFromReports)
        XCTAssertEqual(included.unknownXML.nodes.map(\.xml), ["<CustomData>\(otherItem)</CustomData>"])
        let emptied = try applying(false, to: entry("<CustomData>\(legacyItem)</CustomData>"))
        XCTAssertTrue(emptied.unknownXML.isEmpty)
    }

    func testAWrittenExclusionRaisesTheHeaderAndReadsBack() throws {
        for isInHistory in [false, true] {
            let key = KDBXCrypto.compositeKey(password: "report")
            let root = KPGroup(name: "Root", entries: [entry()])
            var draft = DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: sessionKey)
            let id = try XCTUnwrap(root.entries.first?.id)
            draft = try draft.apply(.setEntryExcludedFromReports(entryID: id, isExcluded: true))
            if isInHistory { draft = try draft.apply(.setEntryExcludedFromReports(entryID: id, isExcluded: false)) }
            let data = try KDBXWriter.write(
                rootGroup: draft.rootGroup, meta: draft.meta, compositeKey: key,
                freshHeader: KDBXContainerWriter.FreshHeaderConfiguration(
                    cipher: .aes256CBC, kdfParameters: KDBXCompatibilitySupport.fastArgon2idParameters(), innerHeaderBinaryFields: []
                ),
                sessionKey: sessionKey
            )
            XCTAssertEqual(try KDBXContainer.parseFileVersion(from: data), .kdbx4(minor: 1))
            let read = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: key, sessionKey: sessionKey)
            let entry = try XCTUnwrap(read.rootGroup.allEntries.first { $0.id == id })
            XCTAssertEqual(entry.isExcludedFromReports, isInHistory == false)
        }
    }

    func testTheTemplatesGroupComesFromTheMetadata() {
        let id = UUID()
        func meta(_ text: String) -> KPMeta {
            KPMeta(unknownXML: OpaqueXMLNodes(nodes: [.init(insertionIndex: 0, xml: "<EntryTemplatesGroup>\(text)</EntryTemplatesGroup>")]))
        }
        XCTAssertEqual(meta(id.kdbxBase64String).templatesGroupUUID, id)
        XCTAssertNil(meta("").templatesGroupUUID)
        XCTAssertNil(meta("AAAA").templatesGroupUUID)
        XCTAssertNil(KPMeta().templatesGroupUUID)
    }
}

#if os(macOS)
@MainActor
final class PasswordReportTests: MacSidebarSessionTestCase {
    private let strong = "t7#Qv!9zL2@xW4&mR8pK"
    private let otherStrong = "Hq3^bN8*eY6%uC1(gZ5)"

    private struct Fixture {
        let session: DatabaseViewModel
        let key: SymmetricKey
        @MainActor var report: PasswordReport { session.passwordReport }

        @MainActor func entry(_ title: String) -> KPEntry? { session.allEntries.first { $0.title == title } }
        @MainActor func titles(_ scope: PasswordReport.Scope) -> [String] {
            session.passwordReport.scope = scope
            return session.passwordReport.listedEntries(in: session).map(\.title)
        }
    }

    private func makeFixture() async throws -> Fixture {
        let key = SymmetricKey(size: .bits256)
        let now = Date.now
        func entry(_ title: String, _ password: String, expiry: Date? = nil, xml: String? = nil) throws -> KPEntry {
            KPEntry(title: title, username: "me", password: try .encrypt(password, using: key), expires: expiry != nil, expiryTime: expiry,
                    unknownXML: OpaqueXMLNodes(nodes: xml.map { [.init(insertionIndex: 3, xml: $0)] } ?? []))
        }
        let templates = KPGroup(name: "Templates", entries: [try entry("Template", "123456")])
        let bin = KPGroup(name: "Recycle Bin", entries: [try entry("Gone", "hunter2")])
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Work", entries: [
                try entry("Weak", "hunter2"), try entry("Weakest", "password"), try entry("Fine", otherStrong),
                try entry("Shared B", strong), try entry("Shared A", strong), try entry("Empty", ""),
                try entry("Reference", "{REF:P@I:00000000000000000000000000000000}"),
                try entry("Expired", "Kd9$wT2&nB7!sF4@jL6#", expiry: now - 86_400),
                try entry("Expiring", "Vx5%rG8*mP3^hQ1(cJ7)", expiry: now + 10 * 86_400),
                try entry("Expires Later", "Zf6&yM4!kD9@tS2#wN8$", expiry: now + 60 * 86_400),
                try entry("Ignored", "123456", xml: "<QualityCheck>False</QualityCheck>"),
            ]),
            templates, bin,
        ], recycleBinUUID: bin.id)
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: root, key: key, bundle: Bundle(for: Self.self))
        addTeardownBlock { @MainActor in session.lock() }
        let meta = KPMeta(recycleBin: .group(bin.id), unknownXML: OpaqueXMLNodes(nodes: [
            .init(insertionIndex: 0, xml: "<EntryTemplatesGroup>\(templates.id.kdbxBase64String)</EntryTemplatesGroup>"),
        ]))
        session.draft = DatabaseDraft(rootGroup: root, meta: meta, sessionKey: key)
        return Fixture(session: session, key: key)
    }

    private func refresh(_ fixture: Fixture) async {
        fixture.report.refresh(fixture.session)
        while let task = fixture.report.refreshTask { await task.value }
    }

    private func setPassword(_ password: String, of title: String, in fixture: Fixture) throws {
        let entry = try XCTUnwrap(fixture.entry(title))
        let form = EntryEditViewModel(editing: entry, sessionKey: fixture.key)
        form.password = password
        try fixture.session.applyEntryEdit(.updateEntry(entryID: entry.id, draft: form.entryDraftPayload))
    }

    func testEachScopeListsItsProblemsAndLeavesOutWhatHasNoPasswordOfItsOwn() async throws {
        let fixture = try await makeFixture()
        XCTAssertTrue(fixture.report.isChecking(fixture.session))
        XCTAssertEqual(fixture.titles(.all), [], "Nothing is claimed before the passwords are read")
        await refresh(fixture)
        XCTAssertFalse(fixture.report.isChecking(fixture.session))

        XCTAssertEqual(fixture.titles(.all), ["Expired", "Weakest", "Weak", "Expiring", "Shared A", "Shared B"])
        XCTAssertEqual(fixture.titles(.weak), ["Weakest", "Weak"])
        XCTAssertEqual(fixture.titles(.reused), ["Shared A", "Shared B"])
        XCTAssertEqual(fixture.titles(.expiring), ["Expired", "Expiring"])
        XCTAssertEqual(fixture.titles(.excluded), ["Ignored"])
        XCTAssertEqual(fixture.report.count(.all, in: fixture.session), 6)
    }

    func testAChangedPasswordNeverShowsTheOldResult() async throws {
        let fixture = try await makeFixture()
        await refresh(fixture)
        try setPassword("Rb7*cX2^vH9!pE4&", of: "Shared B", in: fixture)
        XCTAssertEqual(fixture.titles(.reused), [], "The old digest goes at once, before the new password is read")
        XCTAssertTrue(fixture.report.isChecking(fixture.session))
        try setPassword("hunter2", of: "Fine", in: fixture)
        await refresh(fixture)
        XCTAssertEqual(fixture.titles(.reused), ["Fine", "Weak"])
        XCTAssertEqual(fixture.titles(.weak), ["Weakest", "Fine", "Weak"])
    }

    func testLockDropsEverythingEvenWhileReading() async throws {
        let fixture = try await makeFixture()
        fixture.report.scope = .weak
        fixture.report.refresh(fixture.session)
        let running = try XCTUnwrap(fixture.report.refreshTask)
        fixture.session.lock()
        await running.value
        XCTAssertNil(fixture.report.refreshTask)
        XCTAssertEqual(fixture.report.scope, .all)
        XCTAssertEqual(fixture.report.readPasswordCount, 0)

        let other = try await makeFixture()
        await refresh(other)
        XCTAssertGreaterThan(other.report.readPasswordCount, 0)
        other.session.lock()
        XCTAssertEqual(other.report.readPasswordCount, 0)
        XCTAssertEqual(other.titles(.all), [])
    }

    func testRowsSayTheProblemAndNeverThePassword() async throws {
        let fixture = try await makeFixture()
        fixture.session.workspace.selectedCollection = .passwordReport
        XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).emptyState, .checkingPasswords)
        await refresh(fixture)
        let snapshot = MacEntryListSnapshot.make(session: fixture.session)
        let problems = Dictionary(uniqueKeysWithValues: snapshot.rows.map { ($0.title, $0.problem) })
        XCTAssertEqual(problems["Weakest"], "Very weak (~1 bits)")
        XCTAssertEqual(problems["Shared A"], "Same password as Shared B")
        XCTAssertEqual(problems["Expired"], "Expired 1 day ago")
        XCTAssertEqual(snapshot.footer, .passwordReport)
        XCTAssertFalse("\(snapshot)".contains("hunter2"))
        XCTAssertFalse(MacWorkspaceCommands(session: fixture.session, presentation: MacWorkspacePresentation()).canSort)

        fixture.report.scope = .excluded
        XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).rows.map(\.problem), ["Very weak (~0 bits)"])
        let shared = PasswordReport.Finding(
            entry: KPEntry(title: "X"), estimate: PasswordStrengthEstimate(entropyBits: 120, level: .veryGood),
            sharedWith: ["D", "B", "", "A"].map { KPEntry(title: $0) }, expiry: nil
        )
        XCTAssertEqual(MacEntryListSnapshot.problem(shared, now: .now), "Same password as (untitled), A, and 2 more")
    }

    func testTheListReadsThePasswordsAndItsMenuExcludesAnEntry() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        let controller = MacEntryListViewController(session: session, presentation: MacWorkspacePresentation(),
                                                    currentSession: { session }, loadFavicon: { _ in nil })
        controller.loadViewIfNeeded()
        func settle() async {
            for _ in 0..<5 { await Task { @MainActor in }.value }
            while let task = fixture.report.refreshTask { await task.value }
            for _ in 0..<5 { await Task { @MainActor in }.value }
        }
        await settle()
        XCTAssertTrue(controller.reportBar.isHidden)
        XCTAssertEqual(fixture.report.readPasswordCount, 0, "Only opening the report reads the passwords")

        session.workspace.selectedCollection = .passwordReport
        await settle()
        XCTAssertFalse(controller.reportBar.isHidden)
        XCTAssertFalse(controller.header.sortButton.isEnabled)
        XCTAssertEqual(controller.tableView.numberOfRows, 6)

        let weak = try XCTUnwrap(fixture.entry("Weak"))
        let item = try XCTUnwrap(controller.contextMenuItems(forEntryID: weak.id)
            .first { $0.identifier?.rawValue == EntryRowActions.reportExclusionIdentifier })
        XCTAssertEqual(item.title, "Exclude from Password Report")
        NSApplication.shared.sendAction(try XCTUnwrap(item.action), to: item.target, from: item)
        await settle()
        XCTAssertEqual(controller.tableView.numberOfRows, 5)

        let scope = controller.reportBar.scopeButton
        scope.selectItem(at: try XCTUnwrap(PasswordReport.Scope.allCases.firstIndex(of: .excluded)))
        scope.sendAction(scope.action, to: scope.target)
        await settle()
        XCTAssertEqual(MacEntryListSnapshot.make(session: session).rows.map(\.title), ["Ignored", "Weak"])
        XCTAssertEqual(controller.contextMenuItems(forEntryID: weak.id)
            .first { $0.identifier?.rawValue == EntryRowActions.reportExclusionIdentifier }?.title, "Include in Password Report")

        session.workspace.selectedCollection = .allEntries
        await settle()
        XCTAssertNil(controller.contextMenuItems(forEntryID: weak.id)
            .first { $0.identifier?.rawValue == EntryRowActions.reportExclusionIdentifier })
    }

    // MARK: - Leaks

    /// "password" is in the answer for its real prefix, 5BAA6; padding and other hashes surround it.
    private nonisolated static let answer = """
    0018A45C4D1DEF81644B54AB7F969B88D65:0\r
    1E4C9B93F3F0682250B6CF8331B7EE68FD8:52373976\r
    011053FD0102E94D6AE2F8B83D76FAF94F6:3
    """

    private func startCheck(_ fixture: Fixture, answering: @escaping @Sendable (URLRequest) throws -> (Int, String)) async {
        LeakURLProtocol.start(answering)
        addTeardownBlock { LeakURLProtocol.start { _ in throw URLError(.cancelled) } }
        fixture.report.leakService.configuration = {
            let configuration = PwnedPasswordsService.sessionConfiguration()
            configuration.protocolClasses = [LeakURLProtocol.self]
            return configuration
        }
        await refresh(fixture)
        fixture.report.checkLeaks(fixture.session)
    }

    func testTheCheckSendsOnePaddedPrefixPerPasswordAndNothingElse() async throws {
        let fixture = try await makeFixture()
        await startCheck(fixture) { _ in (200, Self.answer) }
        await fixture.report.leakCheckTask?.value

        let requests = LeakURLProtocol.requests
        // Seven different passwords: two entries share one, and the excluded entry's is never asked about.
        let expected = ["hunter2", "password", otherStrong, strong, "Kd9$wT2&nB7!sF4@jL6#", "Vx5%rG8*mP3^hQ1(cJ7)", "Zf6&yM4!kD9@tS2#wN8$"]
            .map { "https://api.pwnedpasswords.com/range/\(PwnedPasswordsService.Hash(of: $0).prefix)" }
        XCTAssertEqual(requests.compactMap { $0.url?.absoluteString }.sorted(), expected.sorted())
        XCTAssertTrue(expected.contains("https://api.pwnedpasswords.com/range/5BAA6"))
        for request in requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "Add-Padding"), "true")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "KeeForge")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
        }
        XCTAssertEqual(fixture.report.leakSummary(in: fixture.session), .init(checked: 7, total: 7))
        XCTAssertEqual(fixture.titles(.leaked), ["Weakest"])
        XCTAssertEqual(fixture.titles(.all).first, "Weakest", "A leaked password comes first")
        fixture.session.workspace.selectedCollection = .passwordReport
        XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).rows.first?.problem,
                       "Seen in leaks 52,373,976 times · Very weak (~1 bits)")

        try setPassword("Rb7*cX2^vH9!pE4&", of: "Weakest", in: fixture)
        await refresh(fixture)
        XCTAssertEqual(fixture.titles(.leaked), [])
        XCTAssertEqual(fixture.report.leakSummary(in: fixture.session).checked, 6, "A new password has not been checked")
        XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).emptyState, .leaksPartlyChecked(checked: 6, total: 7))
        LeakURLProtocol.start { _ in (200, Self.answer) }
        fixture.report.checkLeaks(fixture.session)
        await fixture.report.leakCheckTask?.value
        XCTAssertEqual(LeakURLProtocol.requests.count, 1, "Only the new password is asked about")
        XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).emptyState, .nothingReported(.leaked))
    }

    func testAFailedCheckNeverReadsAsNotLeaked() async throws {
        let failures: [@Sendable (URLRequest) throws -> (Int, String)] = [
            { _ in throw URLError(.notConnectedToInternet) }, { _ in (503, "") }, { _ in (429, Self.answer) },
            { _ in (200, "") }, { _ in (200, "<html>Sign in to the Wi-Fi</html>") },
            { _ in (200, Self.answer + "\n1E4C9B93F3") },
        ]
        for failure in failures {
            let fixture = try await makeFixture()
            fixture.session.workspace.selectedCollection = .passwordReport
            await startCheck(fixture, answering: failure)
            await fixture.report.leakCheckTask?.value
            let summary = fixture.report.leakSummary(in: fixture.session)
            XCTAssertEqual(summary.checked, 0)
            XCTAssertFalse(summary.isRunning)
            let reason = try XCTUnwrap(summary.failure)
            XCTAssertTrue(MacPasswordReportBar.status(summary).contains(reason))
            XCTAssertEqual(fixture.titles(.leaked), [])
            XCTAssertEqual(MacEntryListSnapshot.make(session: fixture.session).emptyState, .leaksNotChecked)
        }
    }

    func testOneFailureKeepsTheAnswersThatArrivedAndStopsTheRest() async throws {
        let fixture = try await makeFixture()
        await startCheck(fixture) { request in
            guard request.url?.lastPathComponent == "5BAA6" else {
                Thread.sleep(forTimeInterval: 0.3)
                return (500, "")
            }
            return (200, Self.answer)
        }
        await fixture.report.leakCheckTask?.value
        let summary = fixture.report.leakSummary(in: fixture.session)
        XCTAssertLessThan(summary.checked, summary.total)
        XCTAssertEqual(summary.failure, PwnedPasswordsService.CheckError.refused(status: 500).errorDescription)
        XCTAssertLessThan(LeakURLProtocol.requests.count, 7)
    }

    func testCancelAndLockEndTheCheckAndALockForgetsTheAnswers() async throws {
        let fixture = try await makeFixture()
        await startCheck(fixture) { _ in Thread.sleep(forTimeInterval: 0.2); return (200, Self.answer) }
        XCTAssertTrue(fixture.report.leakSummary(in: fixture.session).isRunning)
        let cancelled = try XCTUnwrap(fixture.report.leakCheckTask)
        fixture.report.cancelLeakCheck()
        await cancelled.value
        XCTAssertFalse(fixture.report.leakSummary(in: fixture.session).isRunning)
        XCTAssertNil(fixture.report.leakSummary(in: fixture.session).failure, "Cancelling is not a failure")

        await startCheck(fixture) { _ in (200, Self.answer) }
        await fixture.report.leakCheckTask?.value
        XCTAssertGreaterThan(fixture.report.leakAnswerCount, 0)
        fixture.report.checkLeaks(fixture.session)
        let running = try XCTUnwrap(fixture.report.leakCheckTask)
        fixture.session.lock()
        await running.value
        XCTAssertEqual(fixture.report.leakAnswerCount, 0)
        XCTAssertNil(fixture.report.leakCheckTask)
    }

    func testNothingIsSentBeforeTheAlertIsConfirmed() async throws {
        let fixture = try await makeFixture()
        let session = fixture.session
        session.dismissPendingUploadMergeFailure()
        let presentation = MacWorkspacePresentation()
        let alerts = MacWorkspaceAlerts(session: session, presentation: presentation, window: { nil })
        var shown: [(alert: NSAlert, answer: @MainActor (NSApplication.ModalResponse) -> Void)] = []
        alerts.present = { alert, _, answer in shown.append((alert, answer)) }
        alerts.start()
        defer { alerts.invalidate() }
        func settle() async { for _ in 0..<5 { await Task { @MainActor in }.value } }
        await startCheck(fixture) { _ in (200, Self.answer) }
        fixture.report.cancelLeakCheck()
        LeakURLProtocol.start { _ in (200, Self.answer) }

        let controller = MacEntryListViewController(session: session, presentation: presentation,
                                                    currentSession: { session }, loadFavicon: { _ in nil })
        controller.loadViewIfNeeded()
        session.workspace.selectedCollection = .passwordReport
        await settle()
        XCTAssertTrue(controller.reportBar.leakButton.isEnabled)
        controller.reportBar.leakButton.performClick(nil)
        await settle()
        let first = try XCTUnwrap(shown.last)
        XCTAssertTrue(first.alert.informativeText.contains("first 5 of the 40 characters"))
        XCTAssertTrue(first.alert.informativeText.contains("api.pwnedpasswords.com"))
        XCTAssertEqual(first.alert.buttons.map { $0.accessibilityIdentifier() }, ["leak-check.confirm", "leak-check.cancel"])
        first.answer(.alertSecondButtonReturn)
        await settle()
        XCTAssertNil(fixture.report.leakCheckTask)
        XCTAssertEqual(LeakURLProtocol.requests.count, 0)

        controller.reportBar.leakButton.performClick(nil)
        await settle()
        XCTAssertEqual(shown.count, 2)
        shown[1].answer(.alertFirstButtonReturn)
        await fixture.report.leakCheckTask?.value
        await settle()
        XCTAssertEqual(LeakURLProtocol.requests.count, 7)
        XCTAssertEqual(controller.reportBar.leakField.stringValue, "Checked for leaks: 7 of 7")
    }
}

/// Answers the leak check without a network and records what it asked.
private final class LeakURLProtocol: URLProtocol, @unchecked Sendable {
    private struct State {
        var requests: [URLRequest] = []
        var answer: @Sendable (URLRequest) throws -> (Int, String) = { _ in throw URLError(.cancelled) }
    }

    private static let state = Mutex(State())

    static var requests: [URLRequest] { state.withLock { $0.requests } }

    static func start(_ answer: @escaping @Sendable (URLRequest) throws -> (Int, String)) {
        state.withLock { $0 = State(answer: answer) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let request = request
        let answer = Self.state.withLock { state in
            state.requests.append(request)
            return state.answer
        }
        do {
            let (status, body) = try answer(request)
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
}
#endif
