#if os(macOS)
import Foundation
import os

/// One sign request that waits for the user.
struct SSHAgentApprovalRequest: Sendable {
    let entryID: UUID
    let entryTitle: String
    let lease: SSHAgentLease
    /// The entry's `KeeAgent.settings` asks for a confirmation of each use.
    let entryAsksForConfirmation: Bool
    let client: SSHAgentClient?
}

/// What the confirmation shows.
struct MacSSHAgentPrompt: Identifiable, Equatable {
    enum Answer: Sendable {
        case allow
        /// Allow, and stop asking for this key for `MacSSHAgentApprovals.grantDuration`.
        case allowForAWhile
        case deny
    }

    let id: UUID
    let keyTitle: String
    let databaseName: String
    let client: SSHAgentClient?

    var title: String {
        String(localized: "Use the SSH key “\(keyTitle)”?")
    }

    var message: String {
        switch (client?.programName, client?.appName) {
        case (let program?, let app?) where program != app:
            String(localized: "“\(program)”, started from \(app), wants to sign in with this key from \(databaseName).")
        case (let name?, _), (nil, let name?):
            String(localized: "“\(name)” wants to sign in with this key from \(databaseName).")
        case (nil, nil):
            String(localized: "A program wants to sign in with this key from \(databaseName).")
        }
    }
}

/// Asks the user before the agent signs, one confirmation at a time.
///
/// Socket threads wait in `decide(_:isAbandoned:)`; everything else runs on the
/// main actor. A request ends unsigned when the user denies it, nobody answers
/// within `answerTimeout` of it being shown, its key stops being offered (a
/// lock, a lock pending, a deselection, the agent turned off), or its client
/// goes away. "Allow for 5 minutes" covers one key under one lease, so a lock
/// ends it.
@MainActor
final class MacSSHAgentApprovals {
    static let answerTimeout: Duration = .seconds(60)
    static let grantDuration: Duration = .seconds(5 * 60)

    /// Shows a confirmation and calls back once; `nil` withdraws the one shown.
    typealias Presenter = @MainActor (MacSSHAgentPrompt?, @escaping @MainActor (MacSSHAgentPrompt.Answer) -> Void) -> Void

    private struct Pending {
        let id = UUID()
        let request: SSHAgentApprovalRequest
        let answer: Reply
    }

    private struct GrantKey: Hashable {
        let session: ObjectIdentifier
        let entryID: UUID

        init(_ request: SSHAgentApprovalRequest) {
            session = request.lease.session
            entryID = request.entryID
        }
    }

    private struct Grant {
        let lease: SSHAgentLease
        let end: ContinuousClock.Instant
    }

    /// Without one every request that has to ask is denied.
    var presenter: Presenter?
    /// The database's name while the request's key is still offered. Reads observable state.
    var databaseName: @MainActor (SSHAgentApprovalRequest) -> String? = { _ in nil }
    var asksBeforeEachUse: @MainActor () -> Bool = { true }

    private let now: @MainActor () -> ContinuousClock.Instant
    private let sleep: @MainActor (Duration) async throws -> Void
    private var queue: [Pending] = []
    private var shownID: UUID?
    private var timeout: Task<Void, Never>?
    private var grants: [GrantKey: Grant] = [:]
    private let observation = MacObservation()

    init(
        now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        sleep: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    /// Whether the agent may sign. Blocks the calling socket thread; never call it on the main thread.
    nonisolated func decide(_ request: SSHAgentApprovalRequest, isAbandoned: () -> Bool) -> Bool {
        let reply = Reply()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return reply.resolve(false) }
                self.submit(request, reply: reply)
            }
        }
        while true {
            if let answer = reply.wait() { return answer }
            guard isAbandoned() else { continue }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.settle { $0.answer === reply ? false : nil } }
            }
            return false
        }
    }

    func denyAll() {
        grants = [:]
        settle { _ in false }
    }

    private func submit(_ request: SSHAgentApprovalRequest, reply: Reply) {
        guard databaseName(request) != nil else { return reply.resolve(false) }
        guard asksBeforeEachUse() || request.entryAsksForConfirmation, isGranted(request) == false else {
            return reply.resolve(true)
        }
        guard presenter != nil else { return reply.resolve(false) }
        queue.append(Pending(request: request, answer: reply))
        observe()
        showNext()
    }

    private func isGranted(_ request: SSHAgentApprovalRequest) -> Bool {
        guard let grant = grants[GrantKey(request)] else { return false }
        return grant.lease == request.lease && now() < grant.end
    }

    /// Answers every waiting request `decision` has a decision for.
    private func settle(_ decision: (Pending) -> Bool?) {
        queue.removeAll { pending in
            guard let answer = decision(pending) else { return false }
            pending.answer.resolve(answer)
            return true
        }
        if queue.isEmpty { observation.cancel() }
        guard let shownID, queue.contains(where: { $0.id == shownID }) == false else { return }
        withdraw()
        showNext()
    }

    private func withdraw() {
        timeout?.cancel()
        timeout = nil
        shownID = nil
        presenter?(nil) { _ in }
    }

    private func showNext() {
        guard shownID == nil, let next = queue.first, let name = databaseName(next.request) else { return }
        shownID = next.id
        timeout = Task { [weak self, sleep] in
            do { try await sleep(Self.answerTimeout) } catch { return }
            guard Task.isCancelled == false else { return }
            self?.settle { $0.id == next.id ? false : nil }
        }
        let title = next.request.entryTitle
        let prompt = MacSSHAgentPrompt(
            id: next.id,
            keyTitle: title.isEmpty ? String(localized: "(untitled)") : title,
            databaseName: name,
            client: next.request.client
        )
        presenter?(prompt) { [weak self] in self?.answer(next, with: $0) }
    }

    private func answer(_ answered: Pending, with answer: MacSSHAgentPrompt.Answer) {
        guard shownID == answered.id else { return }
        let key = GrantKey(answered.request)
        switch answer {
        case .allow:
            settle { $0.id == answered.id ? true : nil }
        case .allowForAWhile:
            grants[key] = Grant(lease: answered.request.lease, end: now() + Self.grantDuration)
            settle { GrantKey($0.request) == key && $0.request.lease == answered.request.lease ? true : nil }
        case .deny:
            // One `git fetch` can open several connections; one No answers them all.
            settle { GrantKey($0.request) == key && $0.request.client == answered.request.client ? false : nil }
        }
    }

    /// Ends the waiting requests whose key is no longer offered, in the turn after it changed.
    private func observe() {
        observation.start(reading: { [weak self] in
            Set(self?.queue.filter { self?.databaseName($0.request) == nil }.map(\.id) ?? [])
        }, onChange: { [weak self] withdrawn in
            guard withdrawn.isEmpty == false else { return }
            self?.settle { withdrawn.contains($0.id) ? false : nil }
        })
    }

    /// The answer a socket thread waits for; the first one counts.
    private final class Reply: Sendable {
        private let answer = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        private let isAnswered = DispatchSemaphore(value: 0)

        func resolve(_ value: Bool) {
            answer.withLock { if $0 == nil { $0 = value } }
            isAnswered.signal()
        }

        /// `nil` when nothing was answered for half a second.
        func wait() -> Bool? {
            guard isAnswered.wait(timeout: .now() + .milliseconds(500)) == .success else { return nil }
            return answer.withLock { $0 }
        }
    }
}
#endif
