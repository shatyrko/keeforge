import Foundation

/// A favorite is an entry whose own tags hold `Favorite`, the convention
/// KeePassXC forks and Strongbox share. Other apps' spelling is matched
/// loosely and never rewritten.
enum FavoriteTag {
    static let name = "Favorite"

    static func matches(_ tag: String) -> Bool {
        tag.trimmingCharacters(in: .whitespacesAndNewlines).compare(name, options: .caseInsensitive) == .orderedSame
    }

    /// `tags` with the favorite tag added or removed, every other tag as it was.
    static func tags(_ tags: [String], favorite: Bool) -> [String] {
        guard favorite != tags.contains(where: matches) else { return tags }
        return favorite ? tags + [name] : tags.filter { matches($0) == false }
    }
}

extension KPEntry {
    /// Tags inherited from a group do not count.
    var isFavorite: Bool {
        tags.contains(where: FavoriteTag.matches)
    }
}
