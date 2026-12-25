#if os(macOS)
import Foundation
import KDBXXML

/// The Auto-Type settings other KeePass apps store with an entry and its groups. KeeForge keeps
/// them as opaque XML that a save writes back unchanged, and only reads them here.
enum AutoTypeSettings {
    static let defaultSequence = "{USERNAME}{TAB}{PASSWORD}{ENTER}"

    enum Availability: Equatable {
        case sequence(String)
        case disabledForEntry
        case disabledForGroup
        case nothingToType

        var unavailableReason: String? {
            switch self {
            case .sequence: nil
            case .disabledForEntry: String(localized: "Auto-Type is turned off for this entry.")
            case .disabledForGroup: String(localized: "Auto-Type is turned off for this entry’s group.")
            case .nothingToType: String(localized: "This entry has no username or password to type.")
            }
        }
    }

    /// The entry's own sequence, else the nearest group's, else the default without the half the
    /// entry lacks. `groups` run from the entry's group to the root; the nearest group that turns
    /// Auto-Type on or off decides for those below it.
    static func availability(for entry: KPEntry, in groups: [KPGroup]) -> Availability {
        let own = element("AutoType", in: entry.unknownXML)
        if own.flatMap({ flag("Enabled", in: $0) }) == false { return .disabledForEntry }
        if groups.lazy.compactMap({ element("EnableAutoType", in: $0.unknownXML).flatMap(flag) }).first == false {
            return .disabledForGroup
        }
        if let sequence = own?.elements(forName: "DefaultSequence").first?.stringValue, sequence.isEmpty == false {
            return .sequence(sequence)
        }
        let inherited = groups.lazy.compactMap { element("DefaultAutoTypeSequence", in: $0.unknownXML)?.stringValue }
        if let sequence = inherited.first(where: { $0.isEmpty == false }) { return .sequence(sequence) }
        switch (entry.username.isEmpty, entry.hasPassword) {
        case (false, true): return .sequence(defaultSequence)
        case (true, true): return .sequence("{PASSWORD}{ENTER}")
        case (false, false): return .sequence("{USERNAME}{ENTER}")
        case (true, false): return .nothingToType
        }
    }

    private static func element(_ name: String, in nodes: OpaqueXMLNodes) -> XMLElement? {
        guard let node = nodes.nodes.first(where: { $0.path.isEmpty && $0.elementName == name }) else { return nil }
        return try? XMLDocument(xmlString: node.xml, options: [.nodeLoadExternalEntitiesNever, .nodePreserveWhitespace])
            .rootElement()
    }

    private static func flag(_ name: String, in element: XMLElement) -> Bool? {
        element.elements(forName: name).first.flatMap(flag)
    }

    /// Nil for `null`, which a group writes to inherit.
    private static func flag(_ element: XMLElement) -> Bool? {
        switch element.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1": true
        case "false", "0": false
        default: nil
        }
    }
}

extension DatabaseViewModel {
    func autoTypeAvailability(for entry: KPEntry) -> AutoTypeSettings.Availability {
        AutoTypeSettings.availability(for: entry, in: enclosingGroups(forEntryID: entry.id))
    }

    /// The value of one placeholder of an Auto-Type sequence, protected ones included: only behind
    /// the device-owner gate. Nil for a placeholder KeeForge does not know.
    func autoTypeValue(of placeholder: String, for entry: KPEntry, at date: Date) -> String? {
        let name = placeholder.dropFirst().uppercased()
        // The resolver would fill in the inside of an unknown item and leave its braces to be typed.
        guard name.contains("{") == false
                || ["S:", "REF:", "T-CONV:", "T-REPLACE-RX:"].contains(where: name.hasPrefix) else { return nil }
        let value = resolvingFieldReferencesIncludingProtectedValues(placeholder, in: entry, date: date)
        // What it does not know, or cannot read, it leaves as it was.
        return value == placeholder ? nil : value
    }
}
#endif
