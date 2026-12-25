import CryptoKit
import Foundation
import KDBXXML

/// Record-level reconciliation of two parses of the same database, in the style
/// of KeePass 2.x Synchronize / KeePassXC merge.
///
/// Both sides must be parsed with the *same* session key, so protected values
/// graft across without a decrypt/reseal cycle and can be compared in plaintext
/// (`EncryptedValue` ciphertext is nonce-randomized, so equal secrets have
/// unequal sealed bytes).
///
/// The engine is pure: it never mutates either input and the tree it returns
/// aliases neither of them. It has no actor isolation — parsing and comparing
/// secrets belongs off the main actor, so callers run it on a detached task.
///
/// Losing sides of entry conflicts land in entry history, so a merge never
/// drops a version the file already held. The merged tree comes with its own
/// binary pool, so an attachment keeps the bytes it had on its own side.
enum KDBXMerger {
    /// One parsed side of the merge.
    struct Side: Sendable {
        var rootGroup: KPGroup
        var meta: KPMeta
        /// The pool this side's attachment refs point into, verbatim
        /// (`KDBXContainer.Header.innerHeaderBinaryFields`); on the local side
        /// including files an unsaved edit appended.
        var binaryPoolFields: [Data]

        init(rootGroup: KPGroup, meta: KPMeta, binaryPoolFields: [Data] = []) {
            self.rootGroup = rootGroup
            self.meta = meta
            self.binaryPoolFields = binaryPoolFields
        }
    }

    /// What the merge changed, relative to the local side.
    ///
    /// Every counter is a delta against local, not a count of work done: a
    /// second merge of the same remote must report all zeros (see `hasChanges`),
    /// which is what makes idempotence observable.
    struct Summary: Sendable, Hashable {
        var entriesAdded = 0
        var entriesUpdated = 0
        var entriesMoved = 0
        var groupsAdded = 0
        var groupsUpdated = 0
        var groupsMoved = 0
        var historyItemsAdded = 0
        var deletionsApplied = 0
        /// Tombstones local held that the merge dropped because the object was
        /// edited after its deletion time (edit-after-delete resurrection).
        var tombstonesDropped = 0
        /// Tombstones adopted from remote, so the deletion propagates onward.
        var tombstonesAdded = 0
        var customIconsSpliced = 0
        var customIconsUpdated = 0
        /// Whether local took the remote's templates group or its hidden entry types.
        var entryTypeSettingsUpdated = false
        /// Icon references the merge could not satisfy. Cosmetic only — KeePass
        /// and KeePassXC fall back to the default icon — so not a blocker, and
        /// deliberately not a change.
        var danglingIconReferences = 0

        var hasChanges: Bool {
            entriesAdded > 0 || entriesUpdated > 0 || entriesMoved > 0
                || groupsAdded > 0 || groupsUpdated > 0 || groupsMoved > 0
                || historyItemsAdded > 0 || deletionsApplied > 0
                || tombstonesDropped > 0 || tombstonesAdded > 0
                || customIconsSpliced > 0 || customIconsUpdated > 0
                || entryTypeSettingsUpdated
        }
    }

    /// A freshly built tree and meta that alias neither input.
    struct Merged: Sendable {
        let rootGroup: KPGroup
        let meta: KPMeta
        /// The pool the merged tree's attachments point into, and the only one
        /// it may be written with: local's, then the remote files it lacked.
        let binaryPoolFields: [Data]
        let summary: Summary
    }

    enum MergeError: Error, Equatable {
        /// A protected value would not decrypt under the session key, so the
        /// two sides cannot be compared. Both sides must be parsed with the
        /// same key.
        case protectedValueUnreadable
        /// A finished merge was applied to another tree as if it were an edit.
        case notReplayable
    }

    /// Merges `remote` into `local`.
    ///
    /// - Throws: `MergeError` when the two sides cannot be compared.
    static func merge(local: Side, remote: Side, sessionKey: SymmetricKey) throws -> Merged {
        let pool = AttachmentPoolMerge(local: local, remote: aligningRoots(of: remote, with: local))
        return try Engine(
            local: pool.local,
            remote: pool.remote,
            attachmentContentIDs: pool.contentIDs,
            sessionKey: sessionKey,
            takesHiddenEntryTypes: areUnrelated(local, remote) == false
        ).run(mergedPool: pool)
    }

    // MARK: - Unrelated databases

    /// The database's own root group. The tree's root is synthetic and holds it.
    private static func databaseRoot(of side: Side) -> KPGroup? {
        side.rootGroup.groups.count == 1 ? side.rootGroup.groups[0] : nil
    }

    /// Whether the two sides were never the same database. Merging then adds
    /// everything one holds to the other.
    static func areUnrelated(_ local: Side, _ remote: Side) -> Bool {
        databaseRoot(of: local)?.id != databaseRoot(of: remote)?.id
    }

    private static func group(withID id: UUID, in group: KPGroup) -> KPGroup? {
        group.id == id ? group : group.groups.lazy.compactMap { Self.group(withID: id, in: $0) }.first
    }

    /// Lets the content of an unrelated database's root group and recycle bin
    /// go into local's. Matched by UUID alone, the foreign root would become a
    /// second top-level group, which KDBX does not allow, and its deleted
    /// entries would come back in a plain group.
    private static func aligningRoots(of remote: Side, with local: Side) -> Side {
        guard areUnrelated(local, remote),
              let localRoot = databaseRoot(of: local), let remoteRoot = databaseRoot(of: remote) else { return remote }
        var replacements = [remoteRoot.id: localRoot]
        if let remoteBin = remote.meta.recycleBinUUID, let localBin = local.meta.recycleBinUUID, remoteBin != localBin,
           let bin = group(withID: localBin, in: localRoot) {
            replacements[remoteBin] = bin
        }

        func aligned(_ group: KPGroup) -> KPGroup {
            let children = group.groups.map(aligned)
            guard let target = replacements[group.id] else {
                let copy = group.deepCopy()
                copy.groups = children
                return copy
            }
            // Local's own times, so nothing about local's group changes.
            let copy = target.deepCopy()
            copy.entries = group.entries
            copy.groups = children
            return copy
        }
        var side = remote
        side.rootGroup = aligned(remote.rootGroup)
        side.meta.deletedObjects.removeAll { replacements[$0.uuid] != nil }
        return side
    }

    // MARK: - Timestamps

    /// KDBX stores whole seconds; anything finer is an artefact of how a value
    /// reached memory and must not decide a conflict.
    static func truncatedToSeconds(_ date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
    }

    /// Strictly newer at second granularity. A missing timestamp means "never
    /// happened" and loses to any present one; two missing ones are equal.
    static func isNewer(_ candidate: Date?, than baseline: Date?) -> Bool {
        guard let candidate else { return false }
        guard let baseline else { return true }
        return truncatedToSeconds(candidate) > truncatedToSeconds(baseline)
    }
}

// MARK: - Attachments

extension KDBXMerger {
    /// Gives both sides' attachments one numbering before their entries mix.
    ///
    /// Attachment refs are pool indexes, so a remote ref means nothing in
    /// local's pool. Local's pool stays as it is and in front, remote files it
    /// lacks follow, and every remote ref is renumbered to match. Fields are
    /// compared whole, memory-protection flag included.
    struct AttachmentPoolMerge {
        /// Where a dangling ref goes when the joined pool would otherwise give
        /// it a file. Far outside any pool, and a number every client can read.
        static let danglingRef = Int(Int32.max)

        let local: Side
        let remote: Side
        /// Pool index to content identity, the protection flag aside: equal
        /// numbers mean equal files, wherever a pool stores them twice.
        let contentIDs: [Int]
        private let fields: [Data]
        private let localCount: Int

        init(local: Side, remote: Side) {
            var fields = local.binaryPoolFields
            var indexByField = Dictionary(
                fields.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first }
            )
            var remoteIndexes: [Int: Int] = [:]
            for ref in Self.refs(in: remote.rootGroup).sorted() where remote.binaryPoolFields.indices.contains(ref) {
                let field = remote.binaryPoolFields[ref]
                let sameNumber = fields.indices.contains(ref) && fields[ref] == field
                if let index = sameNumber ? ref : indexByField[field] {
                    remoteIndexes[ref] = index
                } else {
                    indexByField[field] = fields.count
                    remoteIndexes[ref] = fields.count
                    fields.append(field)
                }
            }

            func renumbered(_ side: Side, _ indexes: [Int: Int]) -> Side {
                var side = side
                side.binaryPoolFields = fields
                side.rootGroup = Self.renumbering(side.rootGroup) { ref in
                    indexes[ref] ?? (fields.indices.contains(ref) ? Self.danglingRef : ref)
                }
                return side
            }
            self.local = renumbered(
                local, Dictionary(uniqueKeysWithValues: local.binaryPoolFields.indices.map { ($0, $0) })
            )
            self.remote = renumbered(remote, remoteIndexes)
            self.fields = fields

            var idByContent: [Data: Int] = [:]
            contentIDs = fields.enumerated().map { index, field in
                let content = field.dropFirst()
                if let id = idByContent[content] { return id }
                idByContent[content] = index
                return index
            }
            localCount = local.binaryPoolFields.count
        }

        /// Drops appended files the merged tree ended up not using, such as
        /// those of an entry the other side deleted.
        func compacted(_ root: KPGroup) -> (rootGroup: KPGroup, fields: [Data]) {
            let used = Self.refs(in: root)
            var kept = Array(fields.prefix(localCount))
            var indexes: [Int: Int] = [:]
            for ref in localCount..<fields.count where used.contains(ref) {
                indexes[ref] = kept.count
                kept.append(fields[ref])
            }
            return (Self.renumbering(root) { indexes[$0] ?? $0 }, kept)
        }

        private static func refs(in group: KPGroup) -> Set<Int> {
            var refs = Set<Int>()
            for entry in group.allEntries {
                refs.formUnion(entry.attachments.map(\.ref))
                for version in entry.history { refs.formUnion(version.attachments.map(\.ref)) }
            }
            return refs
        }

        /// `group` itself when no ref changes, otherwise a renumbered copy.
        static func renumbering(_ group: KPGroup, _ index: (Int) -> Int) -> KPGroup {
            guard refs(in: group).contains(where: { index($0) != $0 }) else { return group }
            func renumber(_ entry: inout KPEntry) {
                for position in entry.attachments.indices {
                    entry.attachments[position].ref = index(entry.attachments[position].ref)
                }
                for position in entry.history.indices { renumber(&entry.history[position]) }
            }
            func visit(_ group: KPGroup) {
                for position in group.entries.indices { renumber(&group.entries[position]) }
                group.groups.forEach(visit)
            }
            let copy = group.deepCopy()
            visit(copy)
            return copy
        }
    }
}

// MARK: - Engine

extension KDBXMerger {
    /// The mutable state of one merge run.
    ///
    /// `KPGroup` is a reference type, so the run works on a deep copy of the
    /// local tree and grafts deep copies of remote subtrees: nothing it touches
    /// is shared with either input.
    private final class Engine {
        let local: Side
        let remote: Side
        let sessionKey: SymmetricKey
        private let attachmentContentIDs: [Int]
        /// SHA-256 of a pool file, made when an entry first needs it.
        private var attachmentDigests: [Int: Data] = [:]
        private let deletedIconUUIDs: Set<UUID>

        private let root: KPGroup
        private var meta: KPMeta
        private var summary = Summary()

        /// Live index of the merged tree. Rebuilt nowhere: every structural
        /// change updates it, so lookups stay O(1) as the tree changes shape.
        private var groupsByID: [UUID: KPGroup] = [:]
        private var parentByGroupID: [UUID: KPGroup] = [:]
        private var entryOwnerByID: [UUID: KPGroup] = [:]

        /// Custom-icon references that arrived with remote content in this run.
        private var remoteIconReferences: Set<UUID> = []

        /// Objects grafted from remote during this run. A tombstone that kills
        /// one again leaves the merged tree exactly as local had it, so the
        /// pair cancels instead of counting as two changes — otherwise a
        /// remote that still carries a locally deleted object would report a
        /// change on every merge and never settle.
        private var graftedEntryIDs: Set<UUID> = []
        private var graftedGroupIDs: Set<UUID> = []

        /// Deleted icons that either side modified after the deletion. As in
        /// KeePass's `MergeInCustomIcons`, the later change wins and the
        /// tombstone is dropped.
        private let revivedIconUUIDs: Set<UUID>
        private let takesHiddenEntryTypes: Bool

        private static func iconsModifiedAfterDeletion(local: KPMeta, remote: KPMeta) -> Set<UUID> {
            let deletions = Dictionary(
                (local.deletedObjects + remote.deletedObjects).map { ($0.uuid, $0.deletionTime) },
                uniquingKeysWith: max
            )
            return Set(deletions.compactMap { uuid, deletedAt in
                let modified = [local, remote].compactMap { side in
                    side.customIcons[uuid] == nil ? nil : CustomIconXML.modificationTime(of: uuid, in: side.unknownXML)
                }.max()
                guard let modified, modified > deletedAt else { return nil }
                return uuid
            })
        }

        init(local: Side, remote: Side, attachmentContentIDs: [Int], sessionKey: SymmetricKey, takesHiddenEntryTypes: Bool) {
            self.attachmentContentIDs = attachmentContentIDs
            self.takesHiddenEntryTypes = takesHiddenEntryTypes
            self.local = local
            self.remote = remote
            self.sessionKey = sessionKey
            let revivedIcons = Self.iconsModifiedAfterDeletion(local: local.meta, remote: remote.meta)
            self.revivedIconUUIDs = revivedIcons
            self.deletedIconUUIDs = Set((local.meta.deletedObjects + remote.meta.deletedObjects).map(\.uuid))
                .subtracting(revivedIcons)
            self.root = local.rootGroup.deepCopy()
            self.meta = local.meta
        }

        func run(mergedPool: AttachmentPoolMerge) throws -> Merged {
            indexTree()
            mergeGroups()
            try mergeEntries()
            applyDeletions()
            mergeMeta()

            root.recycleBinUUID = meta.recycleBinUUID
            root.entryTemplatesGroupUUID = meta.entryTemplatesGroupUUID
            let written = mergedPool.compacted(root)
            return Merged(
                rootGroup: written.rootGroup, meta: meta, binaryPoolFields: written.fields, summary: summary
            )
        }

        // MARK: Index

        private func indexTree() {
            func visit(_ group: KPGroup, parent: KPGroup?) {
                groupsByID[group.id] = group
                if let parent { parentByGroupID[group.id] = parent }
                for entry in group.entries where entryOwnerByID[entry.id] == nil {
                    entryOwnerByID[entry.id] = group
                }
                for child in group.groups { visit(child, parent: group) }
            }
            visit(root, parent: nil)
        }

        /// The merged-tree group that stands in for a remote parent. Remote's
        /// root maps to local's root even when the two roots carry different
        /// UUIDs.
        private func mergedParent(forRemoteParentID id: UUID) -> KPGroup {
            id == remote.rootGroup.id ? root : (groupsByID[id] ?? root)
        }

        private func isDescendant(_ candidate: KPGroup, of ancestor: KPGroup) -> Bool {
            var cursor: KPGroup? = candidate
            while let group = cursor {
                if group === ancestor { return true }
                cursor = parentByGroupID[group.id]
            }
            return false
        }

        // MARK: Groups

        /// Pre-order over the remote tree, so a group's parent is in place
        /// before the group itself is matched or grafted.
        ///
        /// The remote root's own scalars are deliberately left alone: v1 keeps
        /// local Meta, and the root group is database-level furniture rather
        /// than a record.
        private func mergeGroups() {
            func visit(_ remoteGroup: KPGroup, remoteParent: KPGroup?) {
                if let remoteParent {
                    apply(remoteGroup: remoteGroup, remoteParentID: remoteParent.id)
                }
                for child in remoteGroup.groups { visit(child, remoteParent: remoteGroup) }
            }
            visit(remote.rootGroup, remoteParent: nil)
        }

        private func apply(remoteGroup: KPGroup, remoteParentID: UUID) {
            let targetParent = mergedParent(forRemoteParentID: remoteParentID)

            guard let existing = groupsByID[remoteGroup.id] else {
                // Shallow graft: children arrive through the walk, so an entry
                // or group that also exists elsewhere locally is matched and
                // moved rather than duplicated under a new UUID twin.
                let copy = remoteGroup.deepCopy()
                copy.entries = []
                copy.groups = []
                targetParent.groups.append(copy)
                groupsByID[copy.id] = copy
                parentByGroupID[copy.id] = targetParent
                noteRemoteIconReference(copy.customIconUUID)
                graftedGroupIDs.insert(copy.id)
                summary.groupsAdded += 1
                return
            }

            let adoptsRemoteLocation = KDBXMerger.isNewer(remoteGroup.locationChanged, than: existing.locationChanged)
            let locationXML = adoptsRemoteLocation ? remoteGroup.unknownXML : existing.unknownXML
            let referenceChanged = PreviousParentGroupXML.copying(from: locationXML, into: existing.unknownXML) != existing.unknownXML
            let adoptsRemoteScalars = KDBXMerger.isNewer(remoteGroup.lastModificationTime, than: existing.lastModificationTime)
            if adoptsRemoteScalars {
                adoptScalars(from: remoteGroup, into: existing)
                summary.groupsUpdated += 1
            } else if referenceChanged, parentByGroupID[existing.id] === targetParent {
                summary.groupsUpdated += 1
            }
            existing.unknownXML = PreviousParentGroupXML.copying(from: locationXML, into: existing.unknownXML)

            guard adoptsRemoteLocation else { return }
            existing.locationChanged = remoteGroup.locationChanged

            guard let currentParent = parentByGroupID[existing.id],
                  currentParent !== targetParent,
                  !isDescendant(targetParent, of: existing)
            else { return }

            currentParent.groups.removeAll { $0 === existing }
            targetParent.groups.append(existing)
            parentByGroupID[existing.id] = targetParent
            summary.groupsMoved += 1
        }

        /// The newer side wins the whole group: name, notes, icon, times, and
        /// its preserved XML, which is where `<CustomIconUUID>` and every other
        /// unmodelled group scalar lives. Children and `locationChanged` are
        /// not scalars — they and `<PreviousParentGroup>` follow the move rule.
        private func adoptScalars(from source: KPGroup, into target: KPGroup) {
            target.name = source.name
            target.notes = source.notes
            target.hasNotesElement = source.hasNotesElement
            target.iconID = source.iconID
            target.customIconUUID = source.customIconUUID
            target.tags = source.tags
            target.hasTagsElement = source.hasTagsElement
            target.isExpanded = source.isExpanded
            target.searchingEnabled = source.searchingEnabled
            target.creationTime = source.creationTime
            target.lastModificationTime = source.lastModificationTime
            target.unknownXML = source.unknownXML
            noteRemoteIconReference(source.customIconUUID)
        }

        // MARK: Entries

        private func mergeEntries() throws {
            func visit(_ remoteGroup: KPGroup) throws {
                for remoteEntry in remoteGroup.entries {
                    try apply(remoteEntry: remoteEntry, remoteParentID: remoteGroup.id)
                }
                for child in remoteGroup.groups { try visit(child) }
            }
            try visit(remote.rootGroup)
        }

        private func apply(remoteEntry: KPEntry, remoteParentID: UUID) throws {
            let targetParent = mergedParent(forRemoteParentID: remoteParentID)

            guard let owner = entryOwnerByID[remoteEntry.id],
                  let index = owner.entries.firstIndex(where: { $0.id == remoteEntry.id })
            else {
                targetParent.entries.append(remoteEntry)
                entryOwnerByID[remoteEntry.id] = targetParent
                noteRemoteIconReference(remoteEntry.customIconUUID)
                graftedEntryIDs.insert(remoteEntry.id)
                summary.entriesAdded += 1
                return
            }

            let localEntry = owner.entries[index]
            let resolved = try hasEqualContent(localEntry, remoteEntry)
                ? EntryVersionMerge.Result(entry: newest(localEntry, remoteEntry), retained: [])
                : versions.merge(local: localEntry, remote: remoteEntry)
            var merged = resolved.entry
            merged.id = localEntry.id
            let history = try mergedHistory(local: localEntry, remote: remoteEntry, retained: resolved.retained)
            merged.history = history.versions
            summary.historyItemsAdded += history.addedCount

            if merged.customIconUUID != localEntry.customIconUUID { noteRemoteIconReference(merged.customIconUUID) }
            let updatesContent = try !hasEqualContent(localEntry, merged)
            if updatesContent { summary.entriesUpdated += 1 }

            let adoptsRemoteLocation = KDBXMerger.isNewer(remoteEntry.locationChanged, than: localEntry.locationChanged)
            merged.locationChanged = adoptsRemoteLocation ? remoteEntry.locationChanged : localEntry.locationChanged
            let locationXML = adoptsRemoteLocation ? remoteEntry.unknownXML : localEntry.unknownXML
            let referenceChanged = PreviousParentGroupXML.copying(from: locationXML, into: localEntry.unknownXML) != localEntry.unknownXML
            merged.unknownXML = PreviousParentGroupXML.copying(from: locationXML, into: merged.unknownXML)
            if referenceChanged, targetParent === owner, !updatesContent {
                summary.entriesUpdated += 1
            }

            if adoptsRemoteLocation, targetParent !== owner {
                owner.entries.remove(at: index)
                targetParent.entries.append(merged)
                entryOwnerByID[merged.id] = targetParent
                summary.entriesMoved += 1
            } else {
                owner.entries[index] = merged
            }
        }

        private func newest(_ localEntry: KPEntry, _ remoteEntry: KPEntry) -> KPEntry {
            KDBXMerger.isNewer(remoteEntry.lastModificationTime, than: localEntry.lastModificationTime)
                ? remoteEntry : localEntry
        }

        private var versions: EntryVersionMerge {
            EntryVersionMerge(sessionKey: sessionKey, deletedIcons: deletedIconUUIDs) { [self] ref in
                guard local.binaryPoolFields.indices.contains(ref) else { return nil }
                let id = attachmentContentIDs[ref]
                if let digest = attachmentDigests[id] { return digest }
                let digest = Data(SHA256.hash(data: local.binaryPoolFields[id].dropFirst()))
                attachmentDigests[id] = digest
                return digest
            }
        }

        /// Both sides' versions and the `retained` current ones, oldest first,
        /// within the database's history limits. Versions of the same second
        /// are both kept when they hold different things.
        ///
        /// Local's array order is kept verbatim when the union adds nothing, so
        /// a merge that touches no history does not rewrite a foreign file's
        /// `<History>` bytes. `addedCount` is counted after trimming: a version
        /// the limits discard again on every merge is not a change.
        private func mergedHistory(
            local localEntry: KPEntry, remote remoteEntry: KPEntry, retained: [KPEntry]
        ) throws -> (versions: [KPEntry], addedCount: Int) {
            var stored = Dictionary(grouping: localEntry.history, by: historyKey)
            var additions: [KPEntry] = []
            let versions = versions
            for version in remoteEntry.history + retained {
                let key = historyKey(of: version)
                if let sameSecond = stored[key] {
                    let content = try versions.version(version)
                    guard try !sameSecond.contains(where: { try versions.version($0).isSameVersion(as: content) }) else {
                        continue
                    }
                }
                stored[key, default: []].append(version)
                additions.append(version.cloneForHistory())
            }

            guard !additions.isEmpty else { return (localEntry.history, 0) }

            // KeePassXC keys its union by timestamp and emits it ascending; the
            // oracle tests compare history order, so match it once history
            // actually merges.
            let union = (localEntry.history.map { $0.cloneForHistory() } + additions)
                .enumerated()
                .sorted { lhs, rhs in
                    switch (historyKey(of: lhs.element), historyKey(of: rhs.element)) {
                    case let (left?, right?): left == right ? lhs.offset < rhs.offset : left < right
                    case (nil, _?): true
                    case (_?, nil): false
                    case (nil, nil): lhs.offset < rhs.offset
                    }
                }
            let survivors = EntryHistoryTrimmer.survivingIndices(of: union.map(\.element), meta: meta, sessionKey: sessionKey)
            let kept = union.indices.filter(survivors.contains).map { union[$0] }
            return (kept.map(\.element), kept.count { $0.offset >= localEntry.history.count })
        }

        private func historyKey(of entry: KPEntry) -> Date? {
            entry.lastModificationTime.map(KDBXMerger.truncatedToSeconds)
        }

        // MARK: Deletions

        /// Union of both sides' tombstones, deduped by UUID keeping the
        /// earliest deletion time (KeePassXC's rule, and our test oracle),
        /// applied post-order so a group is only judged once its children are.
        private func applyDeletions() {
            var deletionTimes: [UUID: Date] = [:]
            var order: [UUID] = []
            for tombstone in local.meta.deletedObjects + remote.meta.deletedObjects {
                if let existing = deletionTimes[tombstone.uuid] {
                    deletionTimes[tombstone.uuid] = min(existing, tombstone.deletionTime)
                } else {
                    deletionTimes[tombstone.uuid] = tombstone.deletionTime
                    order.append(tombstone.uuid)
                }
            }

            /// An object edited strictly after its deletion time comes back and
            /// takes its tombstone with it; otherwise it dies and the tombstone
            /// stays, so the deletion reaches a third replica.
            func survivesDeletion(id: UUID, lastModificationTime: Date?) -> Bool {
                guard let deletionTime = deletionTimes[id] else { return true }
                guard KDBXMerger.isNewer(lastModificationTime, than: deletionTime) else { return false }
                deletionTimes[id] = nil
                return true
            }

            func visit(_ group: KPGroup) {
                for child in group.groups { visit(child) }

                group.entries.removeAll { entry in
                    guard deletionTimes[entry.id] != nil else { return false }
                    guard !survivesDeletion(id: entry.id, lastModificationTime: entry.lastModificationTime) else {
                        return false
                    }
                    entryOwnerByID[entry.id] = nil
                    recordDeletion(wasGrafted: graftedEntryIDs.contains(entry.id), isGroup: false)
                    return true
                }

                group.groups.removeAll { child in
                    guard deletionTimes[child.id] != nil else { return false }
                    guard !survivesDeletion(id: child.id, lastModificationTime: child.lastModificationTime) else {
                        return false
                    }
                    // A group dies only once it is empty. Content that
                    // outlived the deletion keeps the group alive and takes
                    // the tombstone with it: leaving it in place would delete
                    // the group again the moment a later merge empties it.
                    guard child.entries.isEmpty, child.groups.isEmpty else {
                        deletionTimes[child.id] = nil
                        return false
                    }
                    groupsByID[child.id] = nil
                    parentByGroupID[child.id] = nil
                    recordDeletion(wasGrafted: graftedGroupIDs.contains(child.id), isGroup: true)
                    return true
                }
            }
            visit(root)

            meta.deletedObjects = order.compactMap { uuid in
                guard !revivedIconUUIDs.contains(uuid) else { return nil }
                return deletionTimes[uuid].map { KPDeletedObject(uuid: uuid, deletionTime: $0) }
            }

            let localIDs = Set(local.meta.deletedObjects.map(\.uuid))
            let mergedIDs = Set(meta.deletedObjects.map(\.uuid))
            summary.tombstonesDropped = localIDs.subtracting(mergedIDs).count
            summary.tombstonesAdded = mergedIDs.subtracting(localIDs).count
        }

        /// A deletion is a change only when it removed something local had.
        /// Killing an object this run grafted from remote just undoes the
        /// graft, so the two cancel and the merge settles.
        private func recordDeletion(wasGrafted: Bool, isGroup: Bool) {
            guard wasGrafted else {
                summary.deletionsApplied += 1
                return
            }
            if isGroup {
                summary.groupsAdded -= 1
            } else {
                summary.entriesAdded -= 1
            }
        }

        // MARK: Meta

        private func noteRemoteIconReference(_ uuid: UUID?) {
            guard let uuid else { return }
            remoteIconReferences.insert(uuid)
        }

        /// Local Meta survives the merge except for the things that would
        /// otherwise leave merged content stranded: a recycle-bin or templates
        /// group UUID when local has none (the group itself arrives through
        /// the tree walk, and without the UUID nothing would recognize it),
        /// and the custom icons that merged content points at, copied in
        /// through the same splice the icon editor uses. Which entry types a
        /// copy of the same database hides follows the newer choice.
        private func mergeMeta() {
            if meta.recycleBinUUID == nil, let remoteBin = remote.meta.recycleBinUUID {
                meta.recycleBin = .group(remoteBin)
            }
            if meta.entryTemplatesGroupUUID.flatMap({ groupsByID[$0] }) == nil,
               let remoteGroup = remote.meta.entryTemplatesGroupUUID, groupsByID[remoteGroup] != nil {
                let changed = EntryTypeXML.templatesGroupChanged(in: remote.meta.unknownXML) ?? .now
                EntryTypeXML.setTemplatesGroup(remoteGroup, at: changed, in: &meta)
                summary.entryTypeSettingsUpdated = true
            }
            let remoteHidden = EntryTypeXML.hiddenTypes(in: remote.meta.unknownXML)
            if takesHiddenEntryTypes, remoteHidden.changed > EntryTypeXML.hiddenTypes(in: meta.unknownXML).changed,
               EntryTypeXML.setHiddenTypes(remoteHidden, in: &meta) {
                summary.entryTypeSettingsUpdated = true
            }

            // Icon tombstones must survive a merge with a copy that still
            // references the removed icon, including its stored history.
            let deletedIcons = Dictionary(meta.deletedObjects.filter {
                groupsByID[$0.uuid] == nil && entryOwnerByID[$0.uuid] == nil
            }.map { ($0.uuid, $0.deletionTime) }, uniquingKeysWith: max)
            for uuid in deletedIcons.keys where meta.customIcons[uuid] != nil {
                if let xml = CustomIconXML.deleting(uuid: uuid, from: meta.unknownXML) {
                    meta.unknownXML = xml
                    meta.customIcons.removeValue(forKey: uuid)
                    meta.customIconNames.removeValue(forKey: uuid)
                }
            }
            CustomIconXML.removeReferences(to: deletedIcons, in: root)

            for uuid in revivedIconUUIDs.sorted(by: { $0.uuidString < $1.uuidString }) where meta.customIcons[uuid] == nil {
                guard let imageData = remote.meta.customIcons[uuid],
                      let spliced = CustomIconXML.copying(uuid: uuid, from: remote.meta.unknownXML, to: meta)
                else { continue }
                meta.unknownXML = spliced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsSpliced += 1
            }

            // An icon both sides hold takes the newer KDBX 4.1 rename, as in KeePassXC.
            for uuid in remote.meta.customIcons.keys.sorted(by: { $0.uuidString < $1.uuidString })
            where meta.customIcons[uuid] != nil {
                guard let remoteTime = CustomIconXML.modificationTime(of: uuid, in: remote.meta.unknownXML),
                      remoteTime > CustomIconXML.modificationTime(of: uuid, in: meta.unknownXML) ?? .distantPast,
                      let imageData = remote.meta.customIcons[uuid],
                      let replaced = CustomIconXML.replacing(uuid: uuid, from: remote.meta.unknownXML, in: meta.unknownXML)
                else { continue }
                meta.unknownXML = replaced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsUpdated += 1
            }

            var live: Set<UUID> = []
            func visit(_ group: KPGroup) {
                if let uuid = group.customIconUUID { live.insert(uuid) }
                for entry in group.entries {
                    if let uuid = entry.customIconUUID { live.insert(uuid) }
                }
                for child in group.groups { visit(child) }
            }
            visit(root)

            for uuid in remoteIconReferences.intersection(live).sorted(by: { $0.uuidString < $1.uuidString })
            where meta.customIcons[uuid] == nil {
                guard let imageData = remote.meta.customIcons[uuid],
                      let spliced = CustomIconXML.copying(uuid: uuid, from: remote.meta.unknownXML, to: meta)
                else {
                    // A reference with no icon behind it renders as the default
                    // icon in every client — cosmetic, so it must not cost the
                    // user the merge.
                    summary.danglingIconReferences += 1
                    continue
                }
                meta.unknownXML = spliced
                meta.customIcons[uuid] = imageData
                meta.customIconNames[uuid] = remote.meta.customIconNames[uuid]
                summary.customIconsSpliced += 1
            }
        }

        // MARK: Content equality

        /// Whether two versions of an entry hold the same content.
        ///
        /// Identity, times and history are excluded: they say *which* version
        /// this is, not what it holds. Protected values are compared in
        /// plaintext — sealed bytes carry a fresh nonce each time, so equal
        /// secrets never have equal ciphertext.
        private func hasEqualContent(_ left: KPEntry, _ right: KPEntry) throws -> Bool {
            // Compare the icons that survive the merge, so a deleted icon
            // cannot manufacture another history version on the next merge.
            let lhs = CustomIconXML.entryRemovingReferences(to: deletedIconUUIDs, from: left)
            let rhs = CustomIconXML.entryRemovingReferences(to: deletedIconUUIDs, from: right)
            guard lhs.title == rhs.title,
                  lhs.username == rhs.username,
                  lhs.url == rhs.url,
                  lhs.notes == rhs.notes,
                  lhs.iconID == rhs.iconID,
                  lhs.customIconUUID == rhs.customIconUUID,
                  lhs.tags == rhs.tags,
                  lhs.hasTagsElement == rhs.hasTagsElement,
                  lhs.customFields == rhs.customFields,
                  lhs.orderedCustomFieldKeys(in: Set(lhs.customFields.keys))
                    == rhs.orderedCustomFieldKeys(in: Set(rhs.customFields.keys)),
                  lhs.otpURL == rhs.otpURL,
                  lhs.expires == rhs.expires,
                  sameInstant(lhs.expiryTime, rhs.expiryTime),
                  lhs.protectedStringKeys == rhs.protectedStringKeys,
                  sameAttachments(lhs.attachments, rhs.attachments),
                  PreviousParentGroupXML.removing(from: lhs.unknownXML) == PreviousParentGroupXML.removing(from: rhs.unknownXML)
            else { return false }

            guard try plaintext(lhs.password) == plaintext(rhs.password),
                  try plaintext(lhs.passkeyPrivateKey) == plaintext(rhs.passkeyPrivateKey)
            else { return false }

            guard Set(lhs.storedOTPFields.keys) == Set(rhs.storedOTPFields.keys),
                  try lhs.storedOTPFields.allSatisfy({ key, value in
                      try plaintext(value) == plaintext(rhs.storedOTPFields[key])
                  })
            else { return false }

            return try hasEqualTOTP(lhs.totpConfig, rhs.totpConfig)
        }

        /// Names and bytes, in any order: other clients sort attachments by name.
        private func sameAttachments(_ lhs: [KPAttachment], _ rhs: [KPAttachment]) -> Bool {
            struct Content: Hashable {
                let name: String
                let id: Int?
            }
            func contents(_ attachments: [KPAttachment]) -> [Content: Int] {
                attachments.reduce(into: [:]) { counts, attachment in
                    let id = attachmentContentIDs.indices.contains(attachment.ref)
                        ? attachmentContentIDs[attachment.ref] : nil
                    counts[Content(name: attachment.name, id: id), default: 0] += 1
                }
            }
            return lhs.count == rhs.count && contents(lhs) == contents(rhs)
        }

        private func hasEqualTOTP(_ lhs: TOTPConfig?, _ rhs: TOTPConfig?) throws -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case (nil, _), (_, nil): return false
            case let (left?, right?):
                guard left.period == right.period,
                      left.digits == right.digits,
                      left.algorithm == right.algorithm,
                      left.encoder == right.encoder,
                      left.keeOTPSource == right.keeOTPSource,
                      left.keePassSecretField == right.keePassSecretField
                else { return false }
                return try plaintext(left.secret) == plaintext(right.secret)
                    && plaintext(left.decodedSecret) == plaintext(right.decodedSecret)
            }
        }

        private func sameInstant(_ lhs: Date?, _ rhs: Date?) -> Bool {
            switch (lhs, rhs) {
            case (nil, nil): return true
            case let (left?, right?):
                return KDBXMerger.truncatedToSeconds(left) == KDBXMerger.truncatedToSeconds(right)
            default: return false
            }
        }

        private func plaintext(_ value: EncryptedValue?) throws -> Data? {
            guard let value else { return nil }
            do {
                return try value.decryptData(using: sessionKey)
            } catch {
                throw MergeError.protectedValueUnreadable
            }
        }
    }
}
