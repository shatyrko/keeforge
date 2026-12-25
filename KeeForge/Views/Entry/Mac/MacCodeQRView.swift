#if os(macOS)
import SwiftUI

/// The QR code panel's content: "Title · Verification Code", Close, the code on white whatever the
/// appearance, so a camera reads it, and what to do with it.
struct MacCodeQRView: View {
    static let width: CGFloat = 360

    let model: VerificationCodeQRModel
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            MacFloatingPanelHeader(
                title: model.title, detail: String(localized: "Verification Code"),
                closeLabel: String(localized: "Close QR Code"), closeIdentifier: "code-qr.close", onClose: onClose
            )
            .frame(height: 22)
            Image(decorative: model.image, scale: 1)
                .interpolation(.none)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(10)
                .frame(width: 272, height: 272)
                .background(RoundedRectangle(cornerRadius: 10).fill(.white))
                .accessibilityElement()
                .accessibilityAddTraits(.isImage)
                .accessibilityLabel(Text("QR code for setting up this verification code"))
                .accessibilityIdentifier("code-qr.image")
            VStack(spacing: 6) {
                Text("Scan this with an authenticator app. Anyone who scans it can generate this entry's codes.")
                if model.isSteam {
                    Text("Choose an app that supports Steam codes; others show digits instead.")
                }
                Text("Press Esc or click anywhere to close.")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 16)
        .padding(.bottom, 18)
        .padding(.horizontal, MacLargeTypePanelController.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 16).fill(MacDetailPalette.column))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }
}
#endif
