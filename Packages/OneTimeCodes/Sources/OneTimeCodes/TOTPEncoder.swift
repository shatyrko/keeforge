/// How the truncated HMAC value of a time step becomes text.
public enum TOTPEncoder: String, Codable, Sendable, CaseIterable {
    /// RFC 6238 decimal digits.
    case decimal
    /// Steam Guard: always five characters of Steam's own alphabet. The raw
    /// value is also the `encoder` parameter KeePassXC writes to `otpauth` links.
    case steam

    public static let steamCodeLength = 5
}
