import Foundation
import KDBXXML

extension KPEntry {
    /// The entry without the versions at `indices` (storage order). The rest,
    /// its modification time included, stays: removing old versions is no edit
    /// that should win over another device's in a merge.
    func removingHistoryVersions(at indices: Set<Int>) -> KPEntry {
        var updated = self
        updated.history = history.indices.filter { indices.contains($0) == false }.map { history[$0] }
        updated.unknownXML.nodes = unknownXML.nodes.map { node in
            guard node.path == ["History"] else { return node }
            let removedBefore = indices.count { $0 < node.insertionIndex }
            return OpaqueXMLNodes.Node(path: node.path, insertionIndex: node.insertionIndex - removedBefore, xml: node.xml)
        }
        return updated
    }
}

/// Drops attachment files whose last reference went with deleted history
/// versions, so the bytes leave the database and not just the list.
enum AttachmentPoolCleanup {
    /// Removes the pool items at `refs` that nothing in `root` names anymore
    /// and renumbers the refs above them. References to missing data stay
    /// missing. Without a certain answer (preserved XML that names a pool
    /// item) nothing is removed.
    static func removingUnreferenced(_ refs: Set<Int>, root: KPGroup, pool: [Data]) -> (root: KPGroup, pool: [Data]) {
        let removed = refs.subtracting(self.refs(in: root)).filter(pool.indices.contains).sorted()
        guard removed.isEmpty == false, namesPoolItemInPreservedXML(root) == false else { return (root, pool) }

        func renumber(_ attachments: inout [KPAttachment]) {
            for index in attachments.indices {
                let ref = attachments[index].ref
                attachments[index].ref = ref - removed.count { $0 < ref }
            }
        }
        func renumber(_ group: KPGroup) {
            for index in group.entries.indices {
                renumber(&group.entries[index].attachments)
                for version in group.entries[index].history.indices {
                    renumber(&group.entries[index].history[version].attachments)
                }
            }
            group.groups.forEach(renumber)
        }
        let updatedRoot = root.deepCopy()
        renumber(updatedRoot)
        let gone = Set(removed)
        return (updatedRoot, pool.indices.filter { gone.contains($0) == false }.map { pool[$0] })
    }

    static func refs(in entries: [KPEntry]) -> Set<Int> {
        Set(entries.flatMap(\.attachments).map(\.ref))
    }

    private static func refs(in root: KPGroup) -> Set<Int> {
        root.allEntries.reduce(into: []) { $0.formUnion(refs(in: [$1] + $1.history)) }
    }

    private static func namesPoolItemInPreservedXML(_ group: KPGroup) -> Bool {
        func names(_ xml: OpaqueXMLNodes) -> Bool {
            xml.nodes.contains { $0.xml.contains("<Binary") && $0.xml.contains("Ref=") }
        }
        return names(group.unknownXML)
            || group.entries.contains { names($0.unknownXML) || $0.history.contains { names($0.unknownXML) } }
            || group.groups.contains(where: namesPoolItemInPreservedXML)
    }
}
