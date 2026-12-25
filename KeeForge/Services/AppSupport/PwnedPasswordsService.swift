#if os(macOS)
import CryptoKit
import Foundation

/// Asks Have I Been Pwned how often passwords were seen in known data leaks, without telling it
/// the passwords: a request names only the first five characters of a SHA-1 hash, and the answer
/// lists every leaked hash that begins with them.
struct PwnedPasswordsService: Sendable {
    /// A SHA-1 hash in the service's spelling, split into the part that is sent and the part that stays.
    struct Hash: Hashable, Sendable {
        let prefix: String
        let suffix: String

        init(of password: String) {
            let hex = Data(Insecure.SHA1.hash(data: Data(password.utf8))).hexString.uppercased()
            prefix = String(hex.prefix(5))
            suffix = String(hex.dropFirst(5))
        }
    }

    enum CheckError: LocalizedError, Equatable {
        case refused(status: Int)
        case unexpectedAnswer

        var errorDescription: String? {
            switch self {
            case .refused(let status): String(localized: "Have I Been Pwned answered with error \(status).")
            case .unexpectedAnswer: String(localized: "The answer did not come from Have I Been Pwned or was damaged.")
            }
        }
    }

    static let host = "api.pwnedpasswords.com"

    var configuration: @Sendable () -> URLSessionConfiguration = Self.sessionConfiguration

    /// Nothing about the request or its answer is kept, and it says nothing about this Mac.
    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 30
        configuration.waitsForConnectivity = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpAdditionalHeaders = [
            "User-Agent": "KeeForge",
            "Accept-Language": "en",
            // The answer's size would otherwise hint at the prefix to someone watching the network.
            "Add-Padding": "true",
        ]
        return configuration
    }

    /// The leaked hashes that begin with `prefix`: their other 35 characters and how often each was seen.
    func leakedSuffixes(forPrefix prefix: String, session: URLSession) async throws -> [String: Int] {
        guard let url = URL(string: "https://\(Self.host)/range/\(prefix)") else { throw CheckError.unexpectedAnswer }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(from: url)
        } catch let error as URLError where error.code == .timedOut {
            // As in `FaviconService`: a new session does not repeat a stuck HTTP/3 connection.
            let retry = URLSession(configuration: configuration())
            defer { retry.finishTasksAndInvalidate() }
            (data, response) = try await retry.data(from: url)
        }
        guard let http = response as? HTTPURLResponse, http.url?.host() == Self.host else { throw CheckError.unexpectedAnswer }
        guard http.statusCode == 200 else { throw CheckError.refused(status: http.statusCode) }
        return try Self.parse(data)
    }

    /// Every line must be `<35 hex characters>:<count>`: a page from a login portal, or half an
    /// answer, must not read as "not leaked". A count of 0 is padding.
    static func parse(_ data: Data) throws -> [String: Int] {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        guard lines.isEmpty == false else { throw CheckError.unexpectedAnswer }
        var counts: [String: Int] = [:]
        for line in lines {
            let parts = line.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].utf8.count == 35, parts[0].allSatisfy(\.isHexDigit),
                  let count = Int(parts[1]), count >= 0 else { throw CheckError.unexpectedAnswer }
            if count > 0 { counts[parts[0].uppercased()] = count }
        }
        return counts
    }
}
#endif
