#if os(macOS)
@testable import KeeForge

extension SSHAgentRequestHandler {
    /// A handler whose every signature is approved, for tests about the rest.
    init(keySources: @escaping @Sendable () -> [SSHAgentKeySource], keyCache: SSHAgentKeyCache = SSHAgentKeyCache()) {
        self.init(keySources: keySources, keyCache: keyCache, approve: { _, _ in true })
    }
}
#endif
