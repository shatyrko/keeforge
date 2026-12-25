#if os(macOS)
import CryptoKit
import Foundation
import KDBXKit
import Observation

/// The steps of File ▸ Merge From File…: read the picked database, ask for its
/// key when this database's own does not open it, show what would change, merge.
@MainActor @Observable
final class MacFileMergeModel {
    enum Phase: Equatable {
        case choosing
        case reading
        case needsKey
        case ready
        case merging
        case finished(DatabaseViewModel.PasswordImportOutcome)
    }

    typealias FileReader = @Sendable (URL) async throws -> Data

    private(set) var phase = Phase.choosing
    private(set) var fileName: String?
    private(set) var errorMessage: String?
    private(set) var prepared: DatabaseViewModel.PreparedFileMerge?
    var password = ""
    private(set) var keyFileName: String?
    @ObservationIgnored private var keyFileData: Data?
    @ObservationIgnored private var encryptedData: Data?
    @ObservationIgnored private var requestID = UUID()
    @ObservationIgnored private let session: DatabaseViewModel
    @ObservationIgnored private let readFile: FileReader

    init(session: DatabaseViewModel, readFile: @escaping FileReader = MacFileMergeModel.read) {
        self.session = session
        self.readFile = readFile
    }

    var canUnlock: Bool { phase == .needsKey && (!password.isEmpty || keyFileData != nil) }
    var canMerge: Bool { phase == .ready && hasChanges }
    /// Nothing is left to do but close the sheet.
    var isDone: Bool {
        if case .finished = phase { return true }
        return phase == .ready && !hasChanges
    }
    var isBusy: Bool { phase == .reading || phase == .merging }
    var hasChanges: Bool { prepared?.summary.hasChanges == true }

    func chooseFile(_ url: URL) async {
        discard()
        let request = requestID
        fileName = url.lastPathComponent
        if let own = session.localFileURL, Self.isSameFile(own, url) {
            fileName = nil
            errorMessage = String(localized: "This is the database that is already open. Choose another file.")
            return
        }
        phase = .reading
        do {
            let data = try await readFile(url)
            guard request == requestID else { return }
            encryptedData = data
        } catch {
            guard request == requestID else { return }
            fail(error, returningTo: .choosing)
            return
        }
        await prepare(compositeKey: nil, request: request)
    }

    func unlock() async {
        guard canUnlock else { return }
        let request = requestID
        do {
            let key = try KDBXCrypto.compositeKey(password: password, keyFileData: keyFileData)
            await prepare(compositeKey: key, request: request)
        } catch {
            fail(error, returningTo: .needsKey)
        }
    }

    func chooseKeyFile(_ url: URL) async {
        let request = requestID
        do {
            let data = try await readFile(url)
            guard request == requestID, phase == .needsKey else { return }
            keyFileData = data
            keyFileName = url.lastPathComponent
        } catch {
            guard request == requestID else { return }
            fail(error, returningTo: .needsKey)
        }
    }

    func clearKeyFile() {
        keyFileData = nil
        keyFileName = nil
    }

    private func prepare(compositeKey: SymmetricKey?, request: UUID) async {
        guard let encryptedData else { return }
        phase = .reading
        errorMessage = nil
        do {
            let result = try await session.prepareFileMerge(encryptedData: encryptedData, compositeKey: compositeKey)
            guard request == requestID else { return }
            prepared = result
            phase = .ready
            password = ""
            clearKeyFile()
        } catch DatabaseViewModel.FileMergeFailure.keyRequired {
            guard request == requestID else { return }
            phase = .needsKey
            if compositeKey != nil {
                errorMessage = String(localized: "The file does not open with this password or key file.")
            }
        } catch {
            guard request == requestID else { return }
            fail(error, returningTo: compositeKey == nil ? .choosing : .needsKey)
        }
    }

    func merge() async {
        guard canMerge, let prepared else { return }
        let request = requestID
        phase = .merging
        errorMessage = nil
        do {
            let outcome = try await session.commitFileMerge(prepared)
            guard request == requestID else { return }
            let name = fileName
            discard()
            fileName = name
            phase = .finished(outcome)
        } catch DatabaseViewModel.FileMergeFailure.databaseChanged {
            guard request == requestID else { return }
            self.prepared = nil
            await prepare(compositeKey: prepared.compositeKey, request: request)
            guard request == requestID, phase == .ready else { return }
            errorMessage = String(localized: "This database changed in the meantime. Check the changes below again.")
        } catch {
            guard request == requestID else { return }
            fail(error, returningTo: .ready)
        }
    }

    /// Forgets the file, its key and everything read from it.
    func discard() {
        requestID = UUID()
        phase = .choosing
        fileName = nil
        errorMessage = nil
        prepared = nil
        password = ""
        clearKeyFile()
        encryptedData = nil
    }

    private func fail(_ error: Error, returningTo phase: Phase) {
        self.phase = phase
        errorMessage = Self.message(for: error)
        if phase == .choosing {
            fileName = nil
            encryptedData = nil
        }
    }

    private static func message(for error: Error) -> String {
        switch error {
        case DatabaseViewModel.FileMergeFailure.unreadable(let message):
            message
        case DatabaseViewModel.FileMergeFailure.attachmentsUnreadable:
            String(localized: "The attachments in this file can't be read, so nothing was merged. Open the file in KeePassXC, save it in the KDBX 4 format, then try again.")
        case DatabaseViewModel.FileMergeFailure.saveInProgress:
            String(localized: "KeeForge is still saving this database. Try again in a moment.")
        case DatabaseViewModel.FileMergeFailure.databaseChanged:
            String(localized: "This database changed in the meantime. Choose the file again.")
        case DatabaseViewModel.FileMergeFailure.sessionUnavailable, is KDBXMerger.MergeError:
            String(localized: "This database is not ready to merge right now. Try again in a moment.")
        default:
            error.localizedDescription
        }
    }

    static func isSameFile(_ first: URL, _ second: URL) -> Bool {
        let scopes = [first, second].filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        func identity(_ url: URL) -> (any NSObjectProtocol)? {
            try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        if let left = identity(first), let right = identity(second) { return left.isEqual(right) }
        return first.resolvingSymlinksInPath().standardizedFileURL == second.resolvingSymlinksInPath().standardizedFileURL
    }

    nonisolated static func read(_ url: URL) async throws -> Data {
        try await CoordinatedFileReader.performBlocking(timeout: .seconds(30)) {
            let hasSecurityScope = url.startAccessingSecurityScopedResource()
            defer { if hasSecurityScope { url.stopAccessingSecurityScopedResource() } }
            return try CoordinatedFileReader.readData(from: url)
        }
    }
}
#endif
