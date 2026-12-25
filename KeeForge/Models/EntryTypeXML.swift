import Foundation
import KDBXXML

/// Reads and splices the parts of `<Meta>` entry types use: which group holds the definitions,
/// and the types this database hides. Everything else in `<Meta>` stays byte-identical.
enum EntryTypeXML {
    private static let groupElement = "EntryTemplatesGroup"
    private static let groupChangedElement = "EntryTemplatesGroupChanged"
    private static let customDataElement = "CustomData"
    private static let hiddenKey = "KeeForge.HiddenTypes"
    /// KeePassXC's own stamp: its merge takes the custom data of the copy with the newer one.
    private static let lastModifiedKey = "_LAST_MODIFIED"

    // MARK: - Templates group

    static func templatesGroupID(in xml: OpaqueXMLNodes) -> UUID? {
        guard let text = text(of: groupElement, in: xml), let data = Data(base64Encoded: text), data.count == 16 else { return nil }
        let id = data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        return id == KDBXParser.nullUUID ? nil : id
    }

    static func templatesGroupChanged(in xml: OpaqueXMLNodes) -> Date? {
        text(of: groupChangedElement, in: xml).flatMap(Date.init(kdbxBase64String:))
    }

    static func setTemplatesGroup(_ id: UUID, at date: Date, in meta: inout KPMeta) {
        var element = KDBXWriter.element(of: meta)
        element.replaceOpaqueChildren(named: groupElement, with: ["<\(groupElement)>\(id.kdbxBase64String)</\(groupElement)>"])
        meta.unknownXML = element.unknownXML
        element = KDBXWriter.element(of: meta)
        element.replaceOpaqueChildren(
            named: groupChangedElement, with: ["<\(groupChangedElement)>\(date.kdbxBase64String)</\(groupChangedElement)>"]
        )
        meta.unknownXML = element.unknownXML
    }

    private static func text(of name: String, in xml: OpaqueXMLNodes) -> String? {
        let nodes = xml.nodes.filter { $0.path.isEmpty && $0.elementName == name }
        guard nodes.count == 1, let fragment = nodes.first?.xml,
              let start = fragment.firstIndex(of: ">"), let end = fragment.lastIndex(of: "<"), start < end else { return nil }
        return fragment[fragment.index(after: start)..<end].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Hidden types

    /// Which types the sidebar and the type menus leave out, and when that last changed.
    struct HiddenTypes: Equatable, Sendable {
        var ids: Set<String> = []
        var changed = Date.distantPast
    }

    /// Stored as "<ISO 8601 time> <id> <id>…"; ids hold no spaces.
    static func hiddenTypes(in xml: OpaqueXMLNodes) -> HiddenTypes {
        for node in customData(in: xml) {
            guard let items = CustomIconXML.children(in: node.xml, root: customDataElement) else { continue }
            for item in items where item.name == "Item" {
                let fragment = String(node.xml[item.range])
                guard let fields = CustomIconXML.children(in: fragment, root: "Item"),
                      let key = fields.first(where: { $0.name == "Key" }), fragment[key.content] == hiddenKey,
                      let value = fields.first(where: { $0.name == "Value" }) else { continue }
                let words = fragment[value.content].split(whereSeparator: \.isWhitespace).map(String.init)
                guard let first = words.first, let changed = try? Date(first, strategy: .iso8601) else { return HiddenTypes() }
                return HiddenTypes(ids: Set(words.dropFirst()), changed: changed)
            }
        }
        return HiddenTypes()
    }

    /// False when the database's custom data is in no form this can add to.
    static func setHiddenTypes(_ hidden: HiddenTypes, in meta: inout KPMeta) -> Bool {
        let value = ([hidden.changed.formatted(.iso8601)] + hidden.ids.sorted()).joined(separator: " ")
        guard value.contains(where: { "<>&".contains($0) }) == false else { return false }
        var nodes = customData(in: meta.unknownXML).map(\.xml)
        guard nodes.count <= 1 else { return false }
        var fragment = nodes.popLast() ?? "<\(customDataElement)></\(customDataElement)>"
        for (key, value) in [(hiddenKey, value), (lastModifiedKey, qtTimestamp(.now))] {
            guard let updated = setting(value, forKey: key, in: fragment) else { return false }
            fragment = updated
        }
        var element = KDBXWriter.element(of: meta)
        element.replaceOpaqueChildren(named: customDataElement, with: [fragment])
        meta.unknownXML = element.unknownXML
        return true
    }

    /// Without `<LastModificationTime>`, which would raise a KDBX 4.0 file to 4.1.
    private static func setting(_ value: String, forKey key: String, in fragment: String) -> String? {
        guard let items = CustomIconXML.children(in: fragment, root: customDataElement) else { return nil }
        let item = "<Item><Key>\(key)</Key><Value>\(value)</Value></Item>"
        var updated = fragment
        var replaced = false
        for span in items.reversed() where span.name == "Item" {
            let stored = String(fragment[span.range])
            guard let fields = CustomIconXML.children(in: stored, root: "Item") else { return nil }
            guard fields.contains(where: { $0.name == "Key" && stored[$0.content] == key }) else { continue }
            updated.replaceSubrange(span.range, with: replaced ? "" : item)
            replaced = true
        }
        guard replaced == false else { return updated }
        guard let closing = updated.range(of: "</\(customDataElement)>", options: .backwards) else { return nil }
        updated.insert(contentsOf: item, at: closing.lowerBound)
        return updated
    }

    private static func customData(in xml: OpaqueXMLNodes) -> [OpaqueXMLNodes.Node] {
        xml.nodes.filter { $0.path.isEmpty && $0.elementName == customDataElement }
    }

    /// "Fri Dec 25 11:49:11 2026 GMT", the form Qt reads back.
    private static func qtTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy 'GMT'"
        return formatter.string(from: date)
    }
}

extension KPMeta {
    /// The group holding the type definitions, if the database names one.
    var entryTemplatesGroupUUID: UUID? { EntryTypeXML.templatesGroupID(in: unknownXML) }
}
