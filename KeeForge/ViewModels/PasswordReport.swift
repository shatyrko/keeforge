#if os(macOS)
import CryptoKit
import Foundation
import Observation

/// Which passwords of one open database are weak, reused, expired or about to expire, and,
/// once the person asked for that check, known from data leaks.
///
/// Reading the passwords happens off the main actor and leaves only their rating and a
/// digest under a key that lasts until the next lock, enough to tell which are equal.
/// They are found by the encrypted value they came from, so a changed password never
/// shows the old one's result. Everything goes on lock.
@MainActor @Observable
final class PasswordReport {
    enum Scope: String, CaseIterable, Sendable {
        case all
        case weak
        case reused
        case expiring
        case leaked
        case excluded

        var title: String {
            switch self {
            case .all: String(localized: "All Problems")
            case .weak: String(localized: "Weak Passwords")
            case .reused: String(localized: "Reused Passwords")
            case .expiring: String(localized: "Expired or Expiring")
            case .leaked: String(localized: "Leaked Passwords")
            case .excluded: String(localized: "Excluded Entries")
            }
        }
    }

    struct Finding: Equatable, Sendable {
        let entry: KPEntry
        let estimate: PasswordStrengthEstimate
        /// The other entries with the same password.
        let sharedWith: [KPEntry]
        /// Set when the password has expired or does within `expiryWarning`.
        let expiry: Date?
        /// How often the password was seen in known leaks; nil until it has been checked.
        var leakCount: Int?

        var isWeak: Bool { estimate.level == .veryWeak || estimate.level == .weak }
        var isReused: Bool { sharedWith.isEmpty == false }
        var isLeaked: Bool { (leakCount ?? 0) > 0 }
        var isExcluded: Bool { entry.isExcludedFromReports }
        var hasProblem: Bool { isWeak || isReused || isLeaked || expiry != nil }

        func belongs(to scope: Scope) -> Bool {
            if scope == .excluded { return isExcluded }
            guard isExcluded == false else { return false }
            return switch scope {
            case .all: hasProblem
            case .weak: isWeak
            case .reused: isReused
            case .expiring: expiry != nil
            case .leaked: isLeaked
            case .excluded: false
            }
        }

        /// Lower is worse, weighed as KeePassXC's health check does, with leaked passwords before all others.
        fileprivate func score(at now: Date) -> Double {
            if let leakCount, leakCount > 0 { return -10_000 - Double(leakCount) }
            var score = estimate.entropyBits
            if isReused { score = min(score, 74) - 15 * Double(sharedWith.count) }
            if let expiry {
                let days = expiry.timeIntervalSince(now) / 86_400
                score = days <= 0 ? min(score, 0) : min(score, 10 + 2 * days)
            }
            return score
        }
    }

    static let expiryWarning: TimeInterval = 30 * 86_400

    var scope = Scope.all

    /// How far the check for leaks got: `checked` of the `total` different passwords have an answer.
    struct LeakSummary: Equatable {
        var checked = 0
        var total = 0
        var isRunning = false
        /// Why the last check stopped early.
        var failure: String?
    }

    private struct Rating: Sendable {
        let estimate: PasswordStrengthEstimate
        let digest: Data
    }

    private struct Findings {
        let contentRevision: Int
        let ratingsRevision: Int
        let date: Date
        let all: [Finding]
        let isComplete: Bool
    }

    /// Follows `ratings`, which nothing outside reads.
    private var ratingsRevision = 0
    /// Nil for a password with a placeholder, which stands for another entry's.
    @ObservationIgnored private var ratings: [EncryptedValue: Rating?] = [:]
    /// How often each password was seen in leaks, by its digest. A changed password has another digest.
    @ObservationIgnored private var leakCounts: [Data: Int] = [:]
    @ObservationIgnored private(set) var leakCheckTask: Task<Void, Never>?
    private var isCheckingLeaks = false
    private var leakCheckFailure: String?
    @ObservationIgnored var leakService = PwnedPasswordsService()
    @ObservationIgnored private var digestKey = SymmetricKey(size: .bits256)
    @ObservationIgnored private var cachedFindings: Findings?
    @ObservationIgnored private(set) var refreshTask: Task<Void, Never>?

    /// How many different stored passwords have been read, for tests.
    var readPasswordCount: Int { ratings.count }
    var leakAnswerCount: Int { leakCounts.count }

    // MARK: - Reading passwords

    /// Reads the passwords that are new or have changed. The list calls it whenever it shows the report.
    func refresh(_ session: DatabaseViewModel) {
        guard refreshTask == nil, session.state == .unlocked, let sessionKey = session.sessionKey else { return }
        let passwords = Set(Self.candidates(in: session).map(\.password))
        ratings = ratings.filter { passwords.contains($0.key) }
        let unread = passwords.filter { ratings[$0] == nil }
        guard unread.isEmpty == false else { return }
        let digestKey = digestKey
        refreshTask = Task { [weak self, weak session] in
            let read = await Self.ratings(for: unread, sessionKey: sessionKey, digestKey: digestKey)
            // `reset` cancels: what was read before a lock is dropped.
            guard Task.isCancelled == false, let self, let session else { return }
            ratings.merge(read) { $1 }
            ratingsRevision += 1
            refreshTask = nil
            refresh(session)
        }
    }

    func reset() {
        refreshTask?.cancel()
        refreshTask = nil
        ratings = [:]
        cancelLeakCheck()
        leakCounts = [:]
        leakCheckFailure = nil
        cachedFindings = nil
        digestKey = SymmetricKey(size: .bits256)
        scope = .all
        ratingsRevision += 1
    }

    /// The entries whose own password the report is about: none in the recycle bin or the templates group.
    private static func candidates(in session: DatabaseViewModel) -> [KPEntry] {
        let templates = session.currentMeta?.templatesGroupUUID.flatMap(session.group(withID:))
        let templateIDs = Set(templates?.allEntries.map(\.id) ?? [])
        return session.allEntries.filter { $0.password.hasValue && templateIDs.contains($0.id) == false }
    }

    @concurrent
    private static func ratings(
        for passwords: Set<EncryptedValue>, sessionKey: SymmetricKey, digestKey: SymmetricKey
    ) async -> [EncryptedValue: Rating?] {
        var ratings: [EncryptedValue: Rating?] = [:]
        for password in passwords {
            guard Task.isCancelled == false else { break }
            var rating: Rating?
            if let plaintext = try? password.decrypt(using: sessionKey),
               FieldReferenceResolver.containsPlaceholder(plaintext) == false,
               let estimate = PasswordStrengthEstimator.estimate(plaintext) {
                let digest = HMAC<SHA256>.authenticationCode(for: Data(plaintext.utf8), using: digestKey)
                rating = Rating(estimate: estimate, digest: Data(digest))
            }
            ratings.updateValue(rating, forKey: password)
        }
        return ratings
    }

    // MARK: - Leaks

    /// The different passwords the leak check covers, by digest: those of excluded entries are never sent for.
    private func leakCandidates(in session: DatabaseViewModel) -> [Data: EncryptedValue] {
        let entries = findings(in: session).all.filter { $0.isExcluded == false }.map(\.entry)
        return Dictionary(entries.compactMap { entry in
            ratings[entry.password]?.map { ($0.digest, entry.password) }
        }, uniquingKeysWith: { first, _ in first })
    }

    func leakSummary(in session: DatabaseViewModel) -> LeakSummary {
        let counts = leakCandidates(in: session).keys.map { leakCounts[$0] }
        return LeakSummary(
            checked: counts.count { $0 != nil }, total: counts.count,
            isRunning: isCheckingLeaks, failure: leakCheckFailure
        )
    }

    /// Asks Have I Been Pwned about the passwords that have no answer yet, or about all of them again
    /// when each has one. Only after the person agreed in the alert that says what is sent.
    func checkLeaks(_ session: DatabaseViewModel) {
        guard isCheckingLeaks == false, session.state == .unlocked, let sessionKey = session.sessionKey else { return }
        let candidates = leakCandidates(in: session)
        guard candidates.isEmpty == false else { return }
        if candidates.keys.allSatisfy({ leakCounts[$0] != nil }) {
            leakCounts = [:]
            ratingsRevision += 1
        }
        let passwords = candidates.filter { leakCounts[$0.key] == nil }
        isCheckingLeaks = true
        leakCheckFailure = nil
        leakCheckTask = Task { [weak self, leakService] in
            let answers = Self.leaks(of: passwords, sessionKey: sessionKey, service: leakService)
            var failure: String?
            do {
                for try await counts in answers {
                    guard Task.isCancelled == false, let self else { return }
                    leakCounts.merge(counts) { $1 }
                    ratingsRevision += 1
                }
            } catch {
                failure = error.localizedDescription
            }
            // Cancelling already ended the check, and a lock may have begun another session.
            guard Task.isCancelled == false, let self else { return }
            leakCheckFailure = failure
            isCheckingLeaks = false
            leakCheckTask = nil
        }
    }

    /// Keeps the answers that arrived.
    func cancelLeakCheck() {
        leakCheckTask?.cancel()
        leakCheckTask = nil
        isCheckingLeaks = false
    }

    private nonisolated static let simultaneousLeakRequests = 4

    /// The answers as they come in, one request for each different hash prefix. The first error ends it.
    private static func leaks(
        of passwords: [Data: EncryptedValue], sessionKey: SymmetricKey, service: PwnedPasswordsService
    ) -> AsyncThrowingStream<[Data: Int], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached {
                do {
                    var suffixes: [String: [Data: String]] = [:]
                    for (digest, password) in passwords {
                        try Task.checkCancellation()
                        let hash = PwnedPasswordsService.Hash(of: try password.decrypt(using: sessionKey))
                        suffixes[hash.prefix, default: [:]][digest] = hash.suffix
                    }
                    let session = URLSession(configuration: service.configuration())
                    defer { session.invalidateAndCancel() }
                    try await withThrowingTaskGroup(of: [Data: Int].self) { group in
                        // In random order, so the requests say nothing about the entries' order.
                        var waiting = suffixes.shuffled()[...]
                        func addNext() {
                            guard let (prefix, wanted) = waiting.popFirst() else { return }
                            group.addTask {
                                let leaked = try await service.leakedSuffixes(forPrefix: prefix, session: session)
                                return wanted.mapValues { leaked[$0] ?? 0 }
                            }
                        }
                        for _ in 0..<simultaneousLeakRequests { addNext() }
                        while let counts = try await group.next() {
                            continuation.yield(counts)
                            addNext()
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Findings

    /// Whether some passwords are still to be read.
    func isChecking(_ session: DatabaseViewModel) -> Bool {
        findings(in: session).isComplete == false
    }

    func listedEntries(in session: DatabaseViewModel) -> [KPEntry] {
        listedFindings(in: session).map(\.entry)
    }

    func count(_ scope: Scope, in session: DatabaseViewModel) -> Int {
        findings(in: session).all.count { $0.belongs(to: scope) }
    }

    /// The findings of `scope`, the most urgent first.
    func listedFindings(in session: DatabaseViewModel, now: Date = .now) -> [Finding] {
        let findings = findings(in: session, now: now).all.filter { $0.belongs(to: scope) }
        func isBefore(_ lhs: Finding, _ rhs: Finding) -> Bool {
            switch lhs.entry.title.localizedStandardCompare(rhs.entry.title) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: lhs.entry.id.uuidString < rhs.entry.id.uuidString
            }
        }
        func sorted<Key: Comparable>(by key: (Finding) -> Key) -> [Finding] {
            findings.map { ($0, key($0)) }.sorted { $0.1 == $1.1 ? isBefore($0.0, $1.0) : $0.1 < $1.1 }.map(\.0)
        }
        switch scope {
        case .all: return sorted { $0.score(at: now) }
        case .weak: return sorted { $0.estimate.entropyBits }
        case .expiring: return sorted { $0.expiry ?? .distantFuture }
        case .leaked: return sorted { -($0.leakCount ?? 0) }
        case .excluded: return findings.sorted(by: isBefore)
        case .reused:
            // Entries that share a password stay together, the largest set first.
            let sets = Dictionary(grouping: findings) { ratings[$0.entry.password]??.digest }
                .values.map { $0.sorted(by: isBefore) }
            return sets.sorted { $0.count == $1.count ? isBefore($0[0], $1[0]) : $0.count > $1.count }.flatMap(\.self)
        }
    }

    private func findings(in session: DatabaseViewModel, now: Date = .now) -> Findings {
        let (contentRevision, ratingsRevision) = (session.contentRevision, ratingsRevision)
        if let cachedFindings, cachedFindings.contentRevision == contentRevision,
           cachedFindings.ratingsRevision == ratingsRevision, abs(now.timeIntervalSince(cachedFindings.date)) < 60 {
            return cachedFindings
        }
        let entries = session.state == .unlocked ? Self.candidates(in: session) : []
        let rated = entries.compactMap { entry in (ratings[entry.password] ?? nil).map { (entry: entry, rating: $0) } }
        let sharing = Dictionary(grouping: rated, by: \.rating.digest)
        let findings = Findings(
            contentRevision: contentRevision,
            ratingsRevision: ratingsRevision,
            date: now,
            all: rated.map { entry, rating in
                Finding(
                    entry: entry,
                    estimate: rating.estimate,
                    sharedWith: (sharing[rating.digest] ?? []).map(\.entry).filter { $0.id != entry.id },
                    expiry: entry.enabledExpiryTime.flatMap { $0 <= now + Self.expiryWarning ? $0 : nil },
                    leakCount: leakCounts[rating.digest]
                )
            },
            isComplete: entries.allSatisfy { ratings[$0.password] != nil }
        )
        cachedFindings = findings
        return findings
    }
}
#endif
