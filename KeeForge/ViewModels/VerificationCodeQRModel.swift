#if os(macOS)
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import OneTimeCodes

/// A verification code's setup link as a QR code, for adding the code to a phone. The image is the
/// secret itself: build it only inside a disclosure's `disclose` closure, and drop it with the panel.
struct VerificationCodeQRModel {
    let title: String
    /// One pixel per module with the quiet zone; draw it without interpolation.
    let image: CGImage
    /// Only some authenticator apps generate Steam codes.
    let isSteam: Bool

    /// Nil when `link` is longer than a QR code can hold.
    init?(title: String, link: String, isSteam: Bool) {
        guard let image = Self.image(of: link) else { return nil }
        self.title = title
        self.image = image
        self.isSteam = isSteam
    }

    /// The `otpauth` link that sets up `entry`'s code elsewhere, whatever format stores it. A stored
    /// link's issuer and account name win over the entry's title and user name. Nil when the
    /// secret cannot be read.
    static func setupLink(for entry: KPEntry, title: String, username: String, sessionKey: SymmetricKey) -> String? {
        guard let config = entry.totpConfig,
              let parameters = TOTPGenerator.parameters(for: config, sessionKey: sessionKey) else { return nil }
        let stored = entry.otpURL.flatMap { try? OTPAuthURI(string: $0) }
        // Long names would only make the QR code denser, or too long to encode.
        let issuer = String((stored?.issuer ?? title).prefix(64))
        let accountName = String((stored?.accountName ?? username).prefix(64))
        return OTPAuthURI.string(
            secret: Base32.encode(parameters.secret),
            issuer: issuer.isEmpty && accountName.isEmpty ? "KeeForge" : issuer,
            accountName: accountName,
            period: parameters.period,
            digits: parameters.digits,
            algorithm: parameters.algorithm,
            encoder: parameters.encoder
        )
    }

    static func image(of text: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(output, from: output.extent)
    }
}
#endif
