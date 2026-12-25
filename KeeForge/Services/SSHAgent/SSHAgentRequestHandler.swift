#if os(macOS)
import CryptoKit
import Foundation
import os

/// One attachment of an entry the agent may read a key from.
struct SSHAgentAttachment: Sendable {
    let name: String
    let data: Data
}

/// Ties a key to the unlocked session it came from. A lock starts a new lock
/// cycle, so a lease taken before the lock never matches one taken after it.
struct SSHAgentLease: Sendable, Equatable {
    let session: ObjectIdentifier
    let lockCycleID: Int
}

/// The entry's password, which opens a key file sealed with a passphrase, as
/// the session holds it: encrypted under the session key.
struct SSHAgentPassphrase: Sendable {
    let value: EncryptedValue
    let sessionKey: SymmetricKey
}

/// An entry the user chose to serve, captured from the unlocked session on the
/// main actor. The key itself is located and parsed off the main actor.
struct SSHAgentKeySource: Sendable {
    let entryID: UUID
    let entryTitle: String
    let attachments: [SSHAgentAttachment]
    let lease: SSHAgentLease
    /// Set only when `privateKeyFile` is sealed with a passphrase.
    var passphrase: SSHAgentPassphrase?

    /// The attachment holding the private key: the one `KeeAgent.settings`
    /// names (KeeAgent, KeePassXC, and Strongbox write it), otherwise the
    /// first attachment that looks like a private key file.
    let privateKeyFile: Data?
    /// False when `KeeAgent.settings` turns off the entry's use as a key.
    let isUseAllowed: Bool
    /// `KeeAgent.settings` asks for a confirmation of each use.
    let asksForConfirmation: Bool

    init(entryID: UUID, entryTitle: String, attachments: [SSHAgentAttachment], lease: SSHAgentLease) {
        self.entryID = entryID
        self.entryTitle = entryTitle
        self.attachments = attachments
        self.lease = lease
        let settingsName = KeeAgentSettings.attachmentName
        let settings = attachments.first { $0.name == settingsName }.flatMap { KeeAgentSettings($0.data) }
        isUseAllowed = settings?.allowsUse ?? true
        asksForConfirmation = settings?.asksForConfirmation ?? false
        let named = settings?.keyAttachmentName.flatMap { name in attachments.first { $0.name == name } }
        privateKeyFile = named?.data ?? attachments.first {
            $0.name != settingsName && SSHAgentKey.looksLikePrivateKey($0.data)
        }?.data
    }
}

/// The parts of a KeeAgent entry settings attachment the agent honors: where
/// the key is, when that is an attachment (a file path on disk is outside the
/// sandbox), whether the entry may be used as a key, and whether each use
/// needs a confirmation.
struct KeeAgentSettings {
    static let attachmentName = "KeeAgent.settings"
    /// KeeAgent and KeePassXC write about a kilobyte. A larger attachment of
    /// that name is not parsed, on any request.
    static let maximumLength = 64 * 1024

    let keyAttachmentName: String?
    let allowsUse: Bool
    let asksForConfirmation: Bool

    init?(_ data: Data) {
        guard data.count <= Self.maximumLength, let document = Self.document(data) else { return nil }
        let reader = Reader()
        let parser = XMLParser(data: document)
        parser.delegate = reader
        guard parser.parse() else { return nil }
        let isAttachment = reader.values["Location/SelectedType"].map { Self.trimmed($0) == "attachment" } ?? true
        keyAttachmentName = isAttachment
            ? reader.values["Location/AttachmentName"].flatMap { $0.isEmpty ? nil : $0 } : nil
        allowsUse = reader.values["AllowUseOfSshKey"].map(Self.isTrue) ?? true
        asksForConfirmation = reader.values["UseConfirmConstraintWhenAdding"].map(Self.isTrue) ?? false
    }

    /// The text as UTF-8 without its XML declaration. KeeAgent writes UTF-16,
    /// with or without a byte order mark, and KeePassXC UTF-8; the encoding the
    /// declaration names is not always the one the bytes are in.
    private static func document(_ data: Data) -> Data? {
        let head = [UInt8](data.prefix(2))
        let encoding: String.Encoding = switch head {
        case [0xFF, 0xFE], [0xFE, 0xFF]: .utf16
        case let bytes where bytes.count == 2 && bytes[1] == 0: .utf16LittleEndian
        case let bytes where bytes.count == 2 && bytes[0] == 0: .utf16BigEndian
        default: .utf8
        }
        guard var text = String(data: data, encoding: encoding)?.drop(while: { $0 == "\u{FEFF}" || $0.isWhitespace })
        else { return nil }
        if text.hasPrefix("<?xml"), let end = text.range(of: "?>") {
            text = text[end.upperBound...]
        }
        return Data(text.utf8)
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// As KeePassXC reads it, plus XML's `1`.
    private static func isTrue(_ value: String) -> Bool {
        let value = trimmed(value).lowercased()
        return value.hasPrefix("t") || value == "1"
    }

    private final class Reader: NSObject, XMLParserDelegate {
        /// Element text by path below `EntrySettings`.
        private(set) var values: [String: String] = [:]
        private var path: [String] = []
        private var text = ""

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            path.append(elementName)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            text += string
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName: String?
        ) {
            if path.first == "EntrySettings", path.count > 1 {
                values[path.dropFirst().joined(separator: "/")] = text
            }
            path.removeLast()
            text = ""
        }
    }
}

/// Parsed keys of the entries the agent serves, kept so a request does not
/// parse an unchanged key file again; for RSA that parse derives the CRT
/// exponents, builds the `SecKey`, and signs once to validate it. Keys are
/// held per session: two open databases can share an entry UUID, so a key is
/// reused only for the same entry of the same session under the same lease
/// with byte-identical key file content. Nothing outlives the lease: the
/// controller drops a session's keys when that session locks, has a lock
/// pending, or loses a selection, empties the cache when the agent stops, and
/// each request drops what its own read of the sessions no longer offers.
///
/// A key opened with a passphrase is kept as its private section encrypted
/// under the session key, which goes with the lock too, and is parsed again
/// for each use; so is a rejected passphrase, because every try costs the
/// key's full derivation. The passphrase itself is not compared: changing it
/// changes the session's content, which drops the session's keys.
final class SSHAgentKeyCache: Sendable {
    private struct Slot: Hashable {
        let session: ObjectIdentifier
        let entryID: UUID
    }

    private struct Entry {
        let lease: SSHAgentLease
        let privateKeyFile: Data
        let content: Content
    }

    enum Content {
        case key(SSHAgentKey)
        case sealedPrivateSection(EncryptedValue)
        case refused(SSHAgentKeyError)
    }

    private struct State {
        var entries: [Slot: Entry] = [:]
        var generation = 0
        /// The generation at which everything, or one session's keys, were last dropped.
        var allDroppedAt = 0
        var sessionDroppedAt: [ObjectIdentifier: Int] = [:]
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Read before the sessions are; `store` refuses a key parsed from a read
    /// that a removal covering its session has overtaken since.
    var generation: Int {
        state.withLockUnchecked { $0.generation }
    }

    var isEmpty: Bool {
        state.withLockUnchecked { $0.entries.isEmpty }
    }

    func holdsKeys(forSession session: ObjectIdentifier) -> Bool {
        state.withLockUnchecked { state in state.entries.keys.contains { $0.session == session } }
    }

    /// Whether nothing covering `session` was dropped since `generation`.
    func isCurrent(_ generation: Int, forSession session: ObjectIdentifier) -> Bool {
        state.withLockUnchecked { Self.isCurrent(generation, forSession: session, in: $0) }
    }

    private static func isCurrent(_ generation: Int, forSession session: ObjectIdentifier, in state: State) -> Bool {
        state.allDroppedAt <= generation && state.sessionDroppedAt[session, default: 0] <= generation
    }

    /// The key in `privateKeyFile`, from the cache when it is there. Opening
    /// one sealed with a passphrase takes a noticeable fraction of a second or
    /// more, so it stops once `isCancelled` says so.
    func openedKey(
        for source: SSHAgentKeySource,
        privateKeyFile: Data,
        generation: Int,
        isCancelled: () -> Bool
    ) throws -> SSHAgentKey {
        let cached = content(for: source, privateKeyFile: privateKeyFile)
        if case .key(let key) = cached { return key }
        if case .refused(let error) = cached { throw error }
        let file = try SSHAgentKeyFile(privateKeyFile)
        guard file.isEncrypted else {
            let key = try SSHAgentKey(privateKeyFile: privateKeyFile)
            store(.key(key), for: source, privateKeyFile: privateKeyFile, generation: generation)
            return key
        }
        guard let passphrase = source.passphrase else { throw SSHAgentKeyError.passphraseProtected }
        if case .sealedPrivateSection(let sealed) = cached,
           let section = try? sealed.decryptData(using: passphrase.sessionKey) {
            return try SSHAgentKey(file, privateSection: section)
        }
        do {
            let section = try file.openedPrivateSection(
                passphrase: passphrase.value.decryptData(using: passphrase.sessionKey), isCancelled: isCancelled
            )
            let key = try SSHAgentKey(file, privateSection: section)
            let sealed = try EncryptedValue.encrypt(section, using: passphrase.sessionKey)
            store(.sealedPrivateSection(sealed), for: source, privateKeyFile: privateKeyFile, generation: generation)
            return key
        } catch let error as SSHAgentKeyError {
            store(.refused(error), for: source, privateKeyFile: privateKeyFile, generation: generation)
            throw error
        }
    }

    func content(for source: SSHAgentKeySource, privateKeyFile: Data) -> Content? {
        state.withLockUnchecked { state in
            guard let entry = state.entries[Self.slot(for: source)],
                  entry.lease == source.lease,
                  entry.privateKeyFile == privateKeyFile
            else { return nil }
            return entry.content
        }
    }

    func store(_ content: Content, for source: SSHAgentKeySource, privateKeyFile: Data, generation: Int) {
        state.withLockUnchecked { state in
            guard Self.isCurrent(generation, forSession: source.lease.session, in: state) else { return }
            state.entries[Self.slot(for: source)] = Entry(
                lease: source.lease, privateKeyFile: privateKeyFile, content: content
            )
        }
    }

    func keep(only sources: [SSHAgentKeySource]) {
        let current = Dictionary(sources.map { (Self.slot(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
        state.withLockUnchecked { state in
            state.entries = state.entries.filter { slot, entry in
                guard let source = current[slot] else { return false }
                return source.lease == entry.lease && source.privateKeyFile == entry.privateKeyFile
            }
        }
    }

    func removeAll(forSession session: ObjectIdentifier) {
        state.withLockUnchecked { state in
            state.entries = state.entries.filter { $0.key.session != session }
            state.generation += 1
            state.sessionDroppedAt[session] = state.generation
        }
    }

    func removeAll() {
        state.withLockUnchecked { state in
            state.entries = [:]
            state.generation += 1
            state.allDroppedAt = state.generation
            state.sessionDroppedAt = [:]
        }
    }

    private static func slot(for source: SSHAgentKeySource) -> Slot {
        Slot(session: source.lease.session, entryID: source.entryID)
    }
}

/// Answers SSH agent protocol messages (draft-miller-ssh-agent) from the keys
/// `keySources` offers at the moment each request arrives. Only listing and
/// signing are supported; adding, removing, and locking keys belong to the
/// database, so those requests fail.
struct SSHAgentRequestHandler: Sendable {
    enum MessageType: UInt8 {
        case failure = 5
        case requestIdentities = 11
        case identitiesAnswer = 12
        case signRequest = 13
        case signResponse = 14
    }

    /// Matches OpenSSH's own agent message limit.
    static let maximumMessageLength = 256 * 1024

    let keySources: @Sendable () -> [SSHAgentKeySource]
    let keyCache: SSHAgentKeyCache
    /// Asked before every signature, and may wait for the user. Nothing is
    /// signed unless it returns true.
    let approve: @Sendable (_ request: SSHAgentApprovalRequest, _ isAbandoned: () -> Bool) -> Bool

    /// `request` and the result are message bodies without the length prefix.
    /// `isAbandoned` says whether the client stopped waiting for the answer.
    func response(
        to request: Data,
        client: () -> SSHAgentClient? = { nil },
        isAbandoned: () -> Bool = { false }
    ) -> Data {
        var reader = SSHWireReader(request)
        switch (try? reader.readByte()).flatMap(MessageType.init(rawValue:)) {
        case .requestIdentities:
            return identitiesAnswer()
        case .signRequest:
            return (try? signResponse(reading: &reader, client: client, isAbandoned: isAbandoned)) ?? Self.failure
        default:
            return Self.failure
        }
    }

    private static var failure: Data { Data([MessageType.failure.rawValue]) }

    /// An SSH client drops an answer longer than the message limit, so a key
    /// that no longer fits is left out. It can still sign when asked for.
    private func identitiesAnswer() -> Data {
        var identities: [(publicKeyBlob: Data, comment: Data)] = []
        var length = 1 + 4
        // A key stored on two entries, in one database or two, is offered by the first.
        var seen = Set<Data>()
        for available in availableKeys() where seen.insert(available.key.publicKeyBlob).inserted {
            let comment = available.key.comment.isEmpty ? available.source.entryTitle : available.key.comment
            let identity = (publicKeyBlob: available.key.publicKeyBlob, comment: Data(comment.utf8))
            let identityLength = 4 + identity.publicKeyBlob.count + 4 + identity.comment.count
            guard length + identityLength <= Self.maximumMessageLength else { continue }
            length += identityLength
            identities.append(identity)
        }
        var writer = SSHWireWriter()
        writer.writeByte(MessageType.identitiesAnswer.rawValue)
        writer.writeUInt32(UInt32(identities.count))
        for identity in identities {
            writer.writeString(identity.publicKeyBlob)
            writer.writeString(identity.comment)
        }
        return writer.data
    }

    private func signResponse(
        reading reader: inout SSHWireReader, client: () -> SSHAgentClient?, isAbandoned: () -> Bool
    ) throws -> Data {
        let publicKeyBlob = try reader.readString()
        let data = try reader.readString()
        let flags = try reader.readUInt32()
        // Lazy: parsing stops at the first eligible entry that holds the requested key.
        guard let available = availableKeys().first(where: { $0.key.publicKeyBlob == publicKeyBlob }) else {
            return Self.failure
        }
        let source = available.source
        guard approve(SSHAgentApprovalRequest(
            entryID: source.entryID,
            entryTitle: source.entryTitle,
            lease: source.lease,
            entryAsksForConfirmation: source.asksForConfirmation,
            client: client()
        ), isAbandoned) else { return Self.failure }
        let signature = try available.key.signature(for: data, flags: flags)
        // A lock, deselection, or replaced key attachment that lands while
        // the user is asked or while signing withdraws the key before the
        // signature leaves the process, even when another session still offers the same key.
        guard currentSources().sources.contains(where: {
            $0.entryID == source.entryID && $0.lease == source.lease && $0.privateKeyFile == available.privateKeyFile
        }) else {
            return Self.failure
        }
        var writer = SSHWireWriter()
        writer.writeByte(MessageType.signResponse.rawValue)
        writer.writeString(signature)
        return writer.data
    }

    /// One read of the sessions, with the cache brought in line with it.
    private func currentSources() -> (sources: [SSHAgentKeySource], generation: Int) {
        let generation = keyCache.generation
        let sources = keySources().filter(\.isUseAllowed)
        keyCache.keep(only: sources)
        return (sources, generation)
    }

    /// Every usable key, lazily and in entry order.
    private func availableKeys() -> some Sequence<AvailableKey> {
        let (sources, generation) = currentSources()
        return sources.lazy.compactMap { [keyCache] source in
            AvailableKey(source: source, cache: keyCache, generation: generation)
        }
    }

    private struct AvailableKey {
        let source: SSHAgentKeySource
        let privateKeyFile: Data
        let key: SSHAgentKey

        init?(source: SSHAgentKeySource, cache: SSHAgentKeyCache, generation: Int) {
            guard let file = source.privateKeyFile else { return nil }
            guard let key = try? cache.openedKey(
                for: source, privateKeyFile: file, generation: generation,
                isCancelled: { cache.isCurrent(generation, forSession: source.lease.session) == false }
            ) else { return nil }
            self.key = key
            self.source = source
            privateKeyFile = file
        }
    }
}
#endif
