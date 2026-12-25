import Foundation
import KDBXXML

/// The mark that keeps an entry out of password reports: `<QualityCheck>False</QualityCheck>`,
/// which KeePass and KeePassXC write. It is a KDBX 4.1 element; `KDBXWriter` raises the header
/// to 4.1 when a tree carries one. Older KeePassXC versions used the custom data item
/// `KnownBad`, which is read too and goes when the entry is included again.
enum ReportExclusionXML {
    private static let elementName = "QualityCheck"
    private static let legacyKey = "KnownBad"

    static func isExcluded(_ nodes: OpaqueXMLNodes) -> Bool {
        nodes.nodes.contains { node in
            guard node.path.isEmpty else { return false }
            return switch node.elementName {
            case elementName: text(of: elementName, in: node.xml)?.lowercased() == "false"
            case "CustomData": items(in: node.xml).contains {
                text(of: "Key", in: node.xml[$0]) == legacyKey && text(of: "Value", in: node.xml[$0])?.lowercased() == "true"
            }
            default: false
            }
        }
    }

    static func requiresVersion41(_ nodes: OpaqueXMLNodes) -> Bool {
        nodes.nodes.contains { $0.path.isEmpty && $0.elementName == elementName }
    }

    /// The entry's preserved XML with the mark set or gone and everything else as it was.
    static func setting(_ isExcluded: Bool, on entry: KPEntry) -> OpaqueXMLNodes {
        var element = KDBXWriter.element(of: entry)
        element.replaceOpaqueChildren(named: elementName, with: isExcluded ? ["<\(elementName)>False</\(elementName)>"] : [])
        guard isExcluded == false else { return element.unknownXML }
        var updated = element.unknownXML
        updated.nodes = updated.nodes.compactMap { node in
            guard node.path.isEmpty, node.elementName == "CustomData" else { return node }
            var xml = node.xml
            for item in items(in: xml).reversed() where text(of: "Key", in: xml[item]) == legacyKey { xml.removeSubrange(item) }
            guard xml != node.xml else { return node }
            guard items(in: xml).isEmpty == false else { return nil }
            return OpaqueXMLNodes.Node(path: node.path, insertionIndex: node.insertionIndex, xml: xml)
        }
        return updated
    }

    // The parser's fragments pair every tag and escape angle brackets in text,
    // so a tag found by searching is a tag.
    private static func items(in xml: String) -> [Range<String.Index>] {
        var items: [Range<String.Index>] = []
        var rest = xml.startIndex..<xml.endIndex
        while let start = xml.range(of: "<Item>", range: rest),
              let end = xml.range(of: "</Item>", range: start.upperBound..<xml.endIndex) {
            items.append(start.lowerBound..<end.upperBound)
            rest = end.upperBound..<xml.endIndex
        }
        return items
    }

    private static func text(of name: String, in xml: some StringProtocol) -> String? {
        guard let start = xml.range(of: "<\(name)>"),
              let end = xml.range(of: "</\(name)>", range: start.upperBound..<xml.endIndex) else { return nil }
        return xml[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension KPEntry {
    var isExcludedFromReports: Bool {
        ReportExclusionXML.isExcluded(unknownXML)
    }
}
