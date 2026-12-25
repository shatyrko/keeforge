import Foundation
import KDBXXML

/// A tombstone record for a permanently deleted entry or group, used by
/// KeePass sync/merge to prevent resurrecting deleted objects.
struct KPDeletedObject: Sendable, Hashable {
    let uuid: UUID
    let deletionTime: Date
}

struct KPMeta: Sendable, Hashable {
    var recycleBin: KDBXDocument.RecycleBin?
    var maintenanceHistoryDays: Int?
    var historyMaxItems: Int?
    var historyMaxSize: Int64?
    var unknownXML: OpaqueXMLNodes
    var deletedObjects: [KPDeletedObject]
    /// Decoded image data of `Meta/CustomIcons`, keyed by icon UUID. Read-only
    /// display copy: the source elements stay in `unknownXML` so the writer
    /// round-trips them verbatim.
    var customIcons: [UUID: Data]

    var customIconNames: [UUID: String]
    /// Children of `<KeePassFile>` other than `<Meta>` and `<Root>`, kept for
    /// the writer.
    var documentUnknownXML: OpaqueXMLNodes

    static let defaultMaintenanceHistoryDays = 365
    static let defaultHistoryMaxItems = 10
    static let defaultHistoryMaxSize: Int64 = 6 * 1024 * 1024

    init(
        recycleBin: KDBXDocument.RecycleBin? = nil,
        maintenanceHistoryDays: Int? = nil,
        historyMaxItems: Int? = nil,
        historyMaxSize: Int64? = nil,
        unknownXML: OpaqueXMLNodes = .empty,
        deletedObjects: [KPDeletedObject] = [],
        customIcons: [UUID: Data] = [:],
        customIconNames: [UUID: String] = [:],
        documentUnknownXML: OpaqueXMLNodes = .empty
    ) {
        self.recycleBin = recycleBin
        self.maintenanceHistoryDays = maintenanceHistoryDays
        self.historyMaxItems = historyMaxItems
        self.historyMaxSize = historyMaxSize
        self.unknownXML = unknownXML
        self.deletedObjects = deletedObjects
        self.customIcons = customIcons
        self.customIconNames = customIconNames
        self.documentUnknownXML = documentUnknownXML
    }

    /// The recycle bin group, if the database names one.
    var recycleBinUUID: UUID? {
        if case .group(let uuid)? = recycleBin { uuid } else { nil }
    }

    /// The group that holds entry templates, if the database names one.
    var templatesGroupUUID: UUID? {
        guard let xml = unknownXML.nodes.last(where: { $0.path.isEmpty && $0.elementName == "EntryTemplatesGroup" })?.xml,
              let start = xml.firstIndex(of: ">"), let end = xml.range(of: "</", options: .backwards)?.lowerBound,
              start < end,
              let data = Data(base64Encoded: xml[xml.index(after: start)..<end].trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count == 16 else { return nil }
        return data.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }

    var resolvedHistoryMaxItems: Int {
        historyMaxItems ?? Self.defaultHistoryMaxItems
    }

    var resolvedHistoryMaxSize: Int64 {
        historyMaxSize ?? Self.defaultHistoryMaxSize
    }
}
