#if os(macOS)
import Foundation

/// Putting entries and groups in order by hand: what Move Up, Move Down and a
/// drop between rows may do, for the Database Order sort only. Changes only the
/// order inside one group, never which group something is in.
@MainActor
struct MacManualOrder {
    enum Direction {
        case up, down
    }

    let session: DatabaseViewModel
    private let isFrozen: Bool

    init(session: DatabaseViewModel, presentation: MacWorkspacePresentation) {
        self.session = session
        isFrozen = presentation.freezesWorkspace(session)
    }

    var isAvailable: Bool {
        session.state == .unlocked && isFrozen == false && session.isReadOnly == false && session.sortOrder == .databaseOrder
    }

    /// Why the commands are off while another sort order is chosen.
    static func hint(for order: DatabaseViewModel.SortOrder) -> String? {
        order == .databaseOrder ? nil : String(localized: "To move entries and groups by hand, sort by Database Order.")
    }

    // MARK: - Entries

    /// The group whose own entries the list shows; nil for search, tags, Library rows and the Recycle Bin.
    var listedGroup: KPGroup? {
        guard case .group(let groupID) = MacEntryListSnapshot.mode(session: session),
              groupID != session.currentRootGroup?.recycleBinUUID,
              session.isGroupInRecycleBin(groupID: groupID) == false else { return nil }
        return session.group(withID: groupID)
    }

    func placement(ofEntries entryIDs: Set<UUID>, moving direction: Direction) -> SiblingPlacement? {
        guard isAvailable, let entries = listedGroup?.entries else { return nil }
        return Self.placement(of: entryIDs, in: entries.map(\.id), moving: direction)
    }

    /// For a drop above `row`, which may be one past the last.
    func placement(ofEntries entryIDs: Set<UUID>, aboveRow row: Int) -> SiblingPlacement? {
        guard isAvailable, let entries = listedGroup?.entries else { return nil }
        return Self.placement(of: entryIDs, in: entries.map(\.id), above: row)
    }

    @discardableResult
    func moveEntries(_ entryIDs: Set<UUID>, to placement: SiblingPlacement?) -> Bool {
        guard isAvailable, let placement, let group = listedGroup else { return false }
        return save { try session.reorderEntries(entryIDs, in: group.id, to: placement) }
    }

    // MARK: - Groups

    /// The group's siblings as the sidebar lists them, itself included and the hidden Recycle Bin left out.
    private func siblings(ofGroup groupID: UUID) -> [UUID] {
        guard isAvailable, MacSidebarGroupActions(groupID: groupID, session: session).canMove,
              let parent = session.parentGroup(ofGroupID: groupID) else { return [] }
        return parent.groups.map(\.id).filter { $0 != session.currentRootGroup?.recycleBinUUID }
    }

    func canDrag(group groupID: UUID) -> Bool {
        siblings(ofGroup: groupID).count > 1
    }

    func placement(ofGroup groupID: UUID, moving direction: Direction) -> SiblingPlacement? {
        Self.placement(of: [groupID], in: siblings(ofGroup: groupID), moving: direction)
    }

    /// For a drop between the rows of `parentID`; nil when that is not the group's own parent.
    func placement(ofGroup groupID: UUID, inParent parentID: UUID, aboveChild index: Int) -> SiblingPlacement? {
        let siblings = siblings(ofGroup: groupID)
        guard siblings.isEmpty == false, session.parentGroup(ofGroupID: groupID)?.id == parentID else { return nil }
        return Self.placement(of: [groupID], in: siblings, above: index)
    }

    @discardableResult
    func moveGroup(_ groupID: UUID, to placement: SiblingPlacement?) -> Bool {
        guard isAvailable, let placement else { return false }
        return save { try session.reorderGroup(groupID, to: placement) }
    }

    // MARK: - Shared

    private func save(_ change: () throws -> Bool) -> Bool {
        do {
            guard try change() else { return false }
            Task { [session] in await session.saveHandlingError() }
            return true
        } catch {
            session.presentSaveError(error)
            return false
        }
    }

    /// One step past the nearest sibling that is not moving; nil at the end of the list.
    private static func placement(of ids: Set<UUID>, in siblings: [UUID], moving direction: Direction) -> SiblingPlacement? {
        let positions = siblings.indices.filter { ids.contains(siblings[$0]) }
        guard ids.isEmpty == false, ids.isSubset(of: siblings), let first = positions.first, let last = positions.last else { return nil }
        switch direction {
        case .up: return first > 0 ? .before(siblings[first - 1]) : nil
        case .down: return last + 1 < siblings.count ? .after(siblings[last + 1]) : nil
        }
    }

    /// Nil when the drop would change nothing.
    private static func placement(of ids: Set<UUID>, in siblings: [UUID], above index: Int) -> SiblingPlacement? {
        guard ids.isEmpty == false, ids.isSubset(of: siblings), (0...siblings.count).contains(index) else { return nil }
        let placement: SiblingPlacement
        if let next = siblings[index...].first(where: { ids.contains($0) == false }) {
            placement = .before(next)
        } else if let last = siblings.last(where: { ids.contains($0) == false }) {
            placement = .after(last)
        } else {
            return nil
        }
        let rows = siblings.map(Row.init)
        return rows.moving(ids, to: placement).map(\.id) == siblings ? nil : placement
    }

    private struct Row: Identifiable {
        let id: UUID
    }
}
#endif
