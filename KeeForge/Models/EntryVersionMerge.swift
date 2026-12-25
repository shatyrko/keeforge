import CryptoKit
import Foundation
import KDBXXML

/// Merges two versions of one entry that were edited apart, field by field.
///
/// The last version both sides hold, in history or as the current one, is the
/// base. What only one side changed since then is taken from that side; what
/// both changed follows the newer side. Without a base there is nothing to
/// tell the two apart by, and the newer version wins whole.
///
/// Two devices that merge the same pair get the same entry: nothing here
/// depends on which side is local. A result neither side had is dated one
/// second after both, so a program that only compares dates takes it, and both
/// versions it came from go to history, which is how the next merge recognises
/// what it already contains.
struct EntryVersionMerge {
    struct Result {
        /// The entry to keep, without a history of its own.
        var entry: KPEntry
        /// Current versions the history must hold from now on.
        var retained: [KPEntry]
    }

    /// The smallest piece that is taken from one side as a whole. A user name
    /// and its password belong together, as do the fields of one code or passkey.
    enum Unit: Hashable {
        case login, code, passkey, icon, expiry, tags
        case field(String)
        case attachment(String)
        /// Any element KeeForge only preserves, such as `<AutoType>`.
        case element(path: [String], name: String)

        /// Elements another program may rewrite in every entry when it saves,
        /// so they never decide whether two versions are the same.
        var isPreservedElement: Bool {
            if case .element = self { true } else { false }
        }
    }

    /// A version as the pieces a file stores, secrets in plaintext. Lives only
    /// as long as the merge of its entry.
    struct Version {
        let entry: KPEntry
        fileprivate let document: KDBXDocument.Entry
        fileprivate let units: [Unit: [Data]]

        fileprivate var second: Date? { entry.lastModificationTime.map(KDBXMerger.truncatedToSeconds) }
        fileprivate var userUnits: [Unit: [Data]] { units.filter { !$0.key.isPreservedElement } }

        func isSameVersion(as other: Version) -> Bool {
            second == other.second && userUnits == other.userUnits
        }

        /// A fixed order between versions of the same second, the same on every device.
        fileprivate func precedes(_ other: Version) -> Bool {
            func content(_ version: Version) -> [Data] {
                version.userUnits.map { unit, values in ("\(unit)", values) }.sorted { $0.0 < $1.0 }
                    .flatMap { [Data($0.0.utf8)] + $0.1 }
            }
            return content(self).lexicographicallyPrecedes(content(other)) { $0.lexicographicallyPrecedes($1) }
        }
    }

    let sessionKey: SymmetricKey
    /// Icons the merge removes, so a reference to one is no difference.
    let deletedIcons: Set<UUID>
    /// A digest of the file behind an attachment ref; nil for a dangling one.
    let attachmentDigest: (Int) -> Data?

    // MARK: - Versions

    /// - Throws: `MergeError.protectedValueUnreadable`.
    func version(_ entry: KPEntry) throws -> Version {
        let document: KDBXDocument.Entry
        do {
            document = try KDBXWriter.entry(entry.cloneForHistory(), sessionKey: sessionKey)
        } catch {
            throw KDBXMerger.MergeError.protectedValueUnreadable
        }
        var units: [Unit: [Data]] = [:]
        for field in document.strings {
            let unit = Self.unit(forKey: field.key)
            // The programs disagree on which built-in fields to protect; on a
            // custom field it is the user's choice.
            let protection = if case .field = unit, !Self.standardKeys.contains(field.key) { field.isProtected } else { false }
            units[unit, default: []].append(Data("\(field.key.utf8.count):\(field.key)=\(protection)=\(field.value)".utf8))
        }
        for binary in document.binaries {
            units[.attachment(binary.key), default: []].append(attachmentDigest(binary.ref) ?? Data())
        }
        let tags = Set(document.tags ?? []).filter { !$0.isEmpty }
        if !tags.isEmpty { units[.tags] = tags.map { Data($0.utf8) } }
        let icon = if let custom = entry.customIconUUID {
            deletedIcons.contains(custom) ? "0" : custom.uuidString
        } else {
            String(entry.iconID)
        }
        units[.icon] = [Data(icon.utf8)]
        if let expiry = entry.enabledExpiryTime {
            units[.expiry] = [Data(String(KDBXMerger.truncatedToSeconds(expiry).timeIntervalSinceReferenceDate).utf8)]
        }
        for node in document.unknownXML.nodes where node.path != ["History"] {
            guard let name = node.elementName, !Self.separatelyMergedElements.contains(name) else { continue }
            units[.element(path: node.path, name: name), default: []].append(Data(node.xml.utf8))
        }
        return Version(entry: entry, document: document, units: units.mapValues { $0.sorted { $0.lexicographicallyPrecedes($1) } })
    }

    private static let standardKeys: Set = ["Title", "UserName", "Password", "URL", "Notes"]
    /// Merged as another unit, by the move rule, or mere usage records.
    private static let separatelyMergedElements: Set = [
        "CustomIconUUID", "ExpiryTime", "Expires", "PreviousParentGroup", "LastAccessTime", "UsageCount",
    ]

    private static func unit(forKey key: String) -> Unit {
        if key == "UserName" || key == "Password" { return .login }
        if key.lowercased() == "otp" || key.hasPrefix("HmacOtp-") || KPEntry.isStoredOTPField(key) { return .code }
        if PasskeyCredential.allFieldKeys.contains(key) || key.hasPrefix("KPEX_PASSKEY") { return .passkey }
        return .field(key)
    }

    // MARK: - Merge

    /// `local` and `remote` are current versions with their histories.
    func merge(local: KPEntry, remote: KPEntry) throws -> Result {
        let ours = try version(local), theirs = try version(remote)
        if ours.isSameVersion(as: theirs) { return Result(entry: local, retained: []) }

        let remoteIsNewer = KDBXMerger.isNewer(remote.lastModificationTime, than: local.lastModificationTime)
            || (ours.second == theirs.second && ours.precedes(theirs))
        let newer = remoteIsNewer ? theirs : ours
        let older = remoteIsNewer ? ours : theirs

        // One side that already holds the other's version was made from it.
        switch (try contains(ours, in: remote.history), try contains(theirs, in: local.history)) {
        case (true, true): return Result(entry: newer.entry, retained: [])
        case (true, false): return choosing(theirs, over: ours)
        case (false, true): return choosing(ours, over: theirs)
        case (false, false): break
        }

        guard let base = try commonVersion(local, remote) else { return choosing(newer, over: older) }
        let combined = combining(
            newer: newer, since: remoteIsNewer ? base.remote : base.local,
            older: older, since: remoteIsNewer ? base.local : base.remote
        )
        guard let combined else { return choosing(newer, over: older) }
        var entry = KDBXParser.entry(combined, sessionKey: sessionKey)
        entry.lastModificationTime = dateAfterBoth(newer, older)
        return Result(entry: entry, retained: [newer.entry, older.entry])
    }

    /// `winner` whole. It must end up newer than what it replaces, or a
    /// program that goes by the date alone would undo the choice.
    private func choosing(_ winner: Version, over loser: Version) -> Result {
        if KDBXMerger.isNewer(winner.entry.lastModificationTime, than: loser.entry.lastModificationTime) {
            return Result(entry: winner.entry, retained: [loser.entry])
        }
        var entry = winner.entry
        entry.lastModificationTime = dateAfterBoth(winner, loser)
        return Result(entry: entry, retained: [winner.entry, loser.entry])
    }

    private func dateAfterBoth(_ first: Version, _ second: Version) -> Date? {
        [first.second, second.second].compactMap { $0 }.max()?.addingTimeInterval(1)
    }

    private func contains(_ version: Version, in history: [KPEntry]) throws -> Bool {
        for stored in history where stored.lastModificationTime.map(KDBXMerger.truncatedToSeconds) == version.second {
            if try self.version(stored).isSameVersion(as: version) { return true }
        }
        return false
    }

    /// The latest version in both histories, as each side stores it: a program
    /// that rewrote the preserved elements did so in its whole file, so each
    /// side is compared with its own copy.
    private func commonVersion(_ local: KPEntry, _ remote: KPEntry) throws -> (local: Version, remote: Version)? {
        func bySecond(_ entry: KPEntry) -> [Date: [KPEntry]] {
            Dictionary(grouping: entry.history.filter { $0.lastModificationTime != nil }) {
                KDBXMerger.truncatedToSeconds($0.lastModificationTime ?? .distantPast)
            }
        }
        let ours = bySecond(local), theirs = bySecond(remote)
        for second in Set(ours.keys).intersection(theirs.keys).sorted(by: >) {
            let candidates = try (theirs[second] ?? []).map(version)
            let common = try (ours[second] ?? []).map(version).compactMap { version in
                candidates.first { $0.isSameVersion(as: version) }.map { (local: version, remote: $0) }
            }
            if let latest = common.max(by: { $0.local.precedes($1.local) }) { return latest }
        }
        return nil
    }

    // MARK: - Fields

    /// `newer` with what only `older` changed; nil if that is nothing.
    private func combining(
        newer: Version, since newerBase: Version, older: Version, since olderBase: Version
    ) -> KDBXDocument.Entry? {
        func changed(_ unit: Unit, in version: Version, since base: Version) -> Bool {
            version.units[unit] != base.units[unit]
        }
        let units = Set(older.units.keys).union(olderBase.units.keys).filter {
            changed($0, in: older, since: olderBase) && older.units[$0] != newer.units[$0]
                && ($0 == .tags || !changed($0, in: newer, since: newerBase))
        }
        var document = newer.document
        for unit in units {
            switch unit {
            case .tags:
                // A set: what either side added stays, what either removed goes.
                func tags(_ version: Version) -> [String] { (version.document.tags ?? []).filter { !$0.isEmpty } }
                let current = tags(newer), previous = tags(olderBase), other = tags(older)
                document.tags = current.filter { !previous.contains($0) || other.contains($0) }
                    + other.filter { !previous.contains($0) && !current.contains($0) }
            case .icon:
                document.iconID = older.document.iconID
                document.replaceOpaqueChildren(named: "CustomIconUUID", with: older.fragments("CustomIconUUID", path: []))
            case .expiry:
                for name in ["ExpiryTime", "Expires"] {
                    document.replaceOpaqueTimesChildren(named: name, with: older.fragments(name, path: ["Times"]))
                }
            case .element(let path, let name):
                if path.isEmpty {
                    document.replaceOpaqueChildren(named: name, with: older.fragments(name, path: path))
                } else {
                    document.replaceOpaqueTimesChildren(named: name, with: older.fragments(name, path: path))
                }
            case .attachment(let name):
                document.binaries.removeAll { $0.key == name }
                document.binaries += older.document.binaries.filter { $0.key == name }.map {
                    .init(key: name, ref: $0.ref, insertionIndex: document.binaryInsertionIndex(afterStrings: 5))
                }
            case .login, .code, .passkey, .field:
                var replacements = older.document.strings.filter { Self.unit(forKey: $0.key) == unit }
                document.strings = document.strings.compactMap { field in
                    guard Self.unit(forKey: field.key) == unit else { return field }
                    guard let index = replacements.firstIndex(where: { $0.key == field.key }) else { return nil }
                    return replacements.remove(at: index)
                } + replacements
            }
        }
        // The older side may have changed tags to what the newer side has anyway.
        let isUnchanged = units.isEmpty || (units == [.tags] && Set(document.tags ?? []) == Set(newer.document.tags ?? []))
        return isUnchanged ? nil : document
    }
}

private extension EntryVersionMerge.Version {
    func fragments(_ name: String, path: [String]) -> [String] {
        document.unknownXML.nodes.filter { $0.path == path && $0.elementName == name }.map(\.xml)
    }
}
