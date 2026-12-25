#if os(macOS)
import CryptoKit
import Foundation
import Observation

/// Which passwords of one open database are weak, reused, expired or about to expire.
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
        case excluded

        var title: String {
            switch self {
            case .all: String(localized: "All Problems")
            case .weak: String(localized: "Weak Passwords")
            case .reused: String(localized: "Reused Passwords")
            case .expiring: String(localized: "Expired or Expiring")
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

        var isWeak: Bool { estimate.level == .veryWeak || estimate.level == .weak }
        var isReused: Bool { sharedWith.isEmpty == false }
        var isExcluded: Bool { entry.isExcludedFromReports }
        var hasProblem: Bool { isWeak || isReused || expiry != nil }

        func belongs(to scope: Scope) -> Bool {
            if scope == .excluded { return isExcluded }
            guard isExcluded == false else { return false }
            return switch scope {
            case .all: hasProblem
            case .weak: isWeak
            case .reused: isReused
            case .expiring: expiry != nil
            case .excluded: false
            }
        }

        /// Lower is worse, weighed as KeePassXC's health check does.
        fileprivate func score(at now: Date) -> Double {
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
    @ObservationIgnored private var digestKey = SymmetricKey(size: .bits256)
    @ObservationIgnored private var cachedFindings: Findings?
    @ObservationIgnored private(set) var refreshTask: Task<Void, Never>?

    /// How many different stored passwords have been read, for tests.
    var readPasswordCount: Int { ratings.count }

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
                    expiry: entry.enabledExpiryTime.flatMap { $0 <= now + Self.expiryWarning ? $0 : nil }
                )
            },
            isComplete: entries.allSatisfy { ratings[$0.password] != nil }
        )
        cachedFindings = findings
        return findings
    }
}
#endif
