#if os(macOS)
import AppKit
import Darwin
import os
import SwiftUI
import XCTest
@testable import KeeForge

/// The confirmation in front of every signature: when it asks, what each
/// answer covers, and what ends a request nobody answered.
@MainActor
final class MacSSHAgentApprovalsTests: XCTestCase {
    private let sessionObject = NSObject()
    private var clock = ContinuousClock.now
    private var offered = true
    private var asks = true
    private var shown: [MacSSHAgentPrompt] = []
    private var answer: (@MainActor (MacSSHAgentPrompt.Answer) -> Void)?
    private var isShowing = false
    private var expire: CheckedContinuation<Void, Error>?

    private func makeApprovals(presents: Bool = true) -> MacSSHAgentApprovals {
        let approvals = MacSSHAgentApprovals(now: { [unowned self] in clock }, sleep: { [unowned self] duration in
            XCTAssertEqual(duration, .seconds(60))
            try await withCheckedThrowingContinuation { self.expire = $0 }
        })
        approvals.asksBeforeEachUse = { [unowned self] in asks }
        approvals.databaseName = { [unowned self] _ in offered ? "Work" : nil }
        if presents {
            approvals.presenter = { [unowned self] prompt, answer in
                isShowing = prompt != nil
                if let prompt { shown.append(prompt) }
                self.answer = prompt == nil ? nil : answer
            }
        }
        return approvals
    }

    private func request(
        _ entryID: UUID = UUID(), title: String = "Laptop", cycle: Int = 1, asks: Bool = false, program: String = "ssh"
    ) -> SSHAgentApprovalRequest {
        SSHAgentApprovalRequest(
            entryID: entryID, entryTitle: title,
            lease: SSHAgentLease(session: ObjectIdentifier(sessionObject), lockCycleID: cycle),
            entryAsksForConfirmation: asks, client: SSHAgentClient(programName: program, appName: "Terminal")
        )
    }

    private func decide(
        _ approvals: MacSSHAgentApprovals, _ request: SSHAgentApprovalRequest,
        isAbandoned: @escaping @Sendable () -> Bool = { false }
    ) -> Task<Bool, Never> {
        Task.detached { approvals.decide(request, isAbandoned: isAbandoned) }
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0 ..< 400 where condition() == false { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), what)
    }

    override func tearDown() async throws {
        expire?.resume(throwing: CancellationError())
        expire = nil
    }

    func testNothingIsApprovedWithoutAnAnswer() async throws {
        let approvals = makeApprovals()
        let result = decide(approvals, request())
        try await waitUntil("asked") { isShowing }
        XCTAssertEqual(shown.first?.title, "Use the SSH key “Laptop”?")
        XCTAssertEqual(shown.first?.message, "“ssh”, started from Terminal, wants to sign in with this key from Work.")

        expire?.resume()
        expire = nil

        let approved = await result.value
        XCTAssertFalse(approved)
        XCTAssertFalse(isShowing)
    }

    func testAllowCoversOneUse() async throws {
        let approvals = makeApprovals()
        let id = UUID()
        let first = decide(approvals, request(id))
        try await waitUntil("asked") { isShowing }
        answer?(.allow)
        let firstApproved = await first.value
        XCTAssertTrue(firstApproved)

        let second = decide(approvals, request(id))
        try await waitUntil("asked again") { shown.count == 2 }
        answer?(.deny)
        let secondApproved = await second.value
        XCTAssertFalse(secondApproved)
    }

    func testAllowForFiveMinutesCoversThatKeyUntilItEndsOrTheDatabaseLocks() async throws {
        let approvals = makeApprovals()
        let id = UUID()
        let first = decide(approvals, request(id))
        try await waitUntil("asked") { isShowing }
        answer?(.allowForAWhile)
        _ = await first.value

        clock += .seconds(299)
        let within = await decide(approvals, request(id)).value
        XCTAssertTrue(within)
        XCTAssertEqual(shown.count, 1)

        for later in [request(UUID()), request(id, cycle: 2)] {
            let count = shown.count
            let other = decide(approvals, later)
            try await waitUntil("another key or lock cycle asks") { shown.count == count + 1 }
            answer?(.deny)
            _ = await other.value
        }

        clock += .seconds(2)
        let count = shown.count
        let after = decide(approvals, request(id))
        try await waitUntil("asked after five minutes") { shown.count == count + 1 }
        answer?(.deny)
        _ = await after.value
    }

    func testRequestsQueueAndOneAnswerSettlesTheSameKey() async throws {
        let approvals = makeApprovals()
        let id = UUID()
        let first = decide(approvals, request(id))
        try await waitUntil("asked") { isShowing }
        let same = decide(approvals, request(id))
        let other = decide(approvals, request(title: "Server"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(shown.count, 1, "One confirmation at a time")

        answer?(.allowForAWhile)
        let results = await [first.value, same.value]
        XCTAssertEqual(results, [true, true])
        try await waitUntil("the other key is next") { shown.last?.keyTitle == "Server" }
        answer?(.deny)
        let otherApproved = await other.value
        XCTAssertFalse(otherApproved)
    }

    func testDenyAnswersTheSameProgramsQueuedRequests() async throws {
        let approvals = makeApprovals()
        let id = UUID()
        let first = decide(approvals, request(id))
        try await waitUntil("asked") { isShowing }
        let second = decide(approvals, request(id))
        try await Task.sleep(for: .milliseconds(100))
        answer?(.deny)

        let results = await [first.value, second.value]
        XCTAssertEqual(results, [false, false])
        XCTAssertEqual(shown.count, 1)
    }

    func testAnEntryThatAsksIsAskedForWithTheSettingOff() async throws {
        asks = false
        let approvals = makeApprovals()
        let silent = await decide(approvals, request()).value
        XCTAssertTrue(silent)
        XCTAssertTrue(shown.isEmpty)

        let asking = decide(approvals, request(asks: true))
        try await waitUntil("asked") { isShowing }
        answer?(.deny)
        let approved = await asking.value
        XCTAssertFalse(approved)
    }

    func testWithoutAConfirmationToShowNothingIsApproved() async {
        let approved = await decide(makeApprovals(presents: false), request()).value
        XCTAssertFalse(approved)
    }

    func testAKeyNoLongerOfferedIsRefusedWithoutAsking() async {
        offered = false
        let approved = await decide(makeApprovals(), request()).value
        XCTAssertFalse(approved)
        XCTAssertTrue(shown.isEmpty)
    }

    func testTheConfirmationGoesAwayWithItsClient() async throws {
        let gone = OSAllocatedUnfairLock(initialState: false)
        let approvals = makeApprovals()
        let result = decide(approvals, request()) { gone.withLock { $0 } }
        try await waitUntil("asked") { isShowing }

        gone.withLock { $0 = true }

        let approved = await result.value
        XCTAssertFalse(approved)
        try await waitUntil("withdrawn") { isShowing == false }
    }

    func testAClientsProgramAndAppAreNamed() {
        let own = SSHAgentClient(processID: getpid())
        XCTAssertEqual(own.programName, ProcessInfo.processInfo.arguments.first.map { ($0 as NSString).lastPathComponent })

        let prompt = { MacSSHAgentPrompt(id: UUID(), keyTitle: "K", databaseName: "D", client: $0).message }
        XCTAssertEqual(prompt(SSHAgentClient(programName: "Tower", appName: "Tower")), "“Tower” wants to sign in with this key from D.")
        XCTAssertEqual(prompt(nil), "A program wants to sign in with this key from D.")
    }

    func testThePanelNeitherTakesTheKeyboardNorGetsThePrivacyCover() throws {
        var presented: NSPanel?
        let controller = MacSSHAgentPromptPanelController { presented = $0 }
        controller.present(MacSSHAgentPrompt(id: UUID(), keyTitle: "K", databaseName: "D", client: nil)) { _ in }

        let panel = try XCTUnwrap(presented)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.styleMask.contains(.titled))
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertGreaterThan(panel.frame.height, 80)

        controller.present(nil) { _ in }
        XCTAssertNil(controller.panel)
    }
}
#endif
