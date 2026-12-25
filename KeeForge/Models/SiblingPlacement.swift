import Foundation

/// Where entries or groups go among their siblings, named by a sibling rather
/// than an index, so the edit still means the same after a merge changed the tree.
enum SiblingPlacement: Codable, Sendable, Equatable {
    case before(UUID)
    case after(UUID)
}

extension Array where Element: Identifiable, Element.ID == UUID {
    /// The same elements with those in `ids` moved together to `placement`, in their
    /// present order. Unchanged when the named sibling is not here or is itself moving.
    func moving(_ ids: Set<UUID>, to placement: SiblingPlacement) -> [Element] {
        var rest = filter { ids.contains($0.id) == false }
        let index: Int? = switch placement {
        case .before(let id): rest.firstIndex { $0.id == id }
        case .after(let id): rest.lastIndex { $0.id == id }.map { $0 + 1 }
        }
        guard let index else { return self }
        rest.insert(contentsOf: filter { ids.contains($0.id) }, at: index)
        return rest
    }
}
