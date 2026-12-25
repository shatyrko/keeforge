#if os(macOS)
import Foundation
import KDBXKit
import Observation

/// File ▸ Export Unencrypted…: writes the open database to a file anyone can
/// read. A fresh device-owner authentication comes first, whatever grace period
/// the session has. The plaintext exists only after the user has picked the
/// file, goes straight into it without a temporary copy, and is then wiped.
@MainActor @Observable
final class MacTextExportModel {
    typealias Destination = @MainActor (_ suggestedName: String, _ format: DatabaseTextFormat) async -> URL?
    typealias Write = @Sendable (Data, URL) throws -> Void

    struct Summary: Equatable {
        let fileName: String
        let alteredValueCount: Int
    }

    var format = DatabaseTextFormat.csv
    private(set) var isExporting = false
    private(set) var summary: Summary?
    private(set) var errorMessage: String?

    private weak var session: DatabaseViewModel?
    private let write: Write

    init(session: DatabaseViewModel, write: @escaping Write = PlainFileWriter.write) {
        self.session = session
        self.write = write
    }

    func export(to destination: Destination) async {
        guard !isExporting, summary == nil, let session, session.state == .unlocked else { return }
        errorMessage = nil
        guard session.secretAccess.canAuthenticateDeviceOwner else {
            errorMessage = String(localized: "Set up a login password to export without encryption. KeeForge asks for it before any password leaves the app.")
            return
        }
        isExporting = true
        defer { isExporting = false }

        let (format, databaseID, lockCycleID, name) = (format, session.databaseReference.id, session.lockCycleID, session.databaseReference.displayName)
        func isCurrent() -> Bool {
            session.state == .unlocked && session.lockCycleID == lockCycleID && session.databaseReference.id == databaseID
        }
        do {
            try await session.secretAccess.authenticate(reason: String(localized: "Export every password in “\(name)” without encryption"))
        } catch {
            return
        }
        guard isCurrent(), let url = await destination("\(name).\(format.rawValue)", format), isCurrent() else { return }
        do {
            let database = try session.databaseForTextExport()
            let write = write
            let alteredValueCount = try await Task.detached(priority: .userInitiated) {
                var output = try DatabaseTextExporter.export(database, name: name, as: format)
                defer { SecureWipe.wipe(&output.data) }
                try write(output.data, url)
                return output.alteredValueCount
            }.value
            guard isCurrent() else { return }
            summary = Summary(fileName: url.lastPathComponent, alteredValueCount: alteredValueCount)
        } catch {
            guard isCurrent() else { return }
            errorMessage = String(localized: "The file was not exported: \(error.localizedDescription)")
        }
    }
}

/// Writes plaintext secrets to the picked file itself, readable by this Mac user only.
enum PlainFileWriter {
    static func write(_ data: Data, to url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            // A replaced file keeps its old permissions. Some network volumes have none to set.
            _ = fchmod(descriptor, S_IRUSR | S_IWUSR)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            // Half an export helps nobody and still holds passwords.
            try? handle.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
}
#endif
