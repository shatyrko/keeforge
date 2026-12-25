#if os(macOS)
import SwiftUI

/// The Large Type panel's content: "Title · Password · 19 characters", Close, one large cell per
/// character with its 1-based position, joined into a checkerboard, and the colour legend.
struct MacLargeTypeView: View {
    let model: LargeTypeModel
    let layout: LargeTypeLayout
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(height: 22)
                .padding(.bottom, 12)
            ScrollView(.vertical) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(layout.tileSize.width), spacing: 0), count: layout.columns),
                          alignment: .leading, spacing: 0) {
                    ForEach(model.tiles) { tile in
                        MacLargeTypeTile(tile: tile, size: layout.tileSize, isTinted: layout.isTinted(position: tile.position))
                    }
                }
                .background(Color.primary.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: layout.gridWidth)
            .frame(maxWidth: .infinity)
            legend
                .frame(height: 14)
                .padding(.top, 14)
        }
        .padding(.top, 16)
        .padding(.bottom, 18)
        .padding(.horizontal, LargeTypeLayout.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16).fill(MacDetailPalette.column))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
    }

    private var header: some View {
        MacFloatingPanelHeader(
            title: model.title,
            detail: "\(model.fieldName) · \(String(localized: "\(model.characterCount) characters"))",
            closeLabel: String(localized: "Close Large Type"), closeIdentifier: "large-type.close", onClose: onClose
        )
    }

    private var legend: some View {
        HStack(spacing: 14) {
            Text("Letters")
            Text("Digits")
                .fontWeight(.semibold)
                .foregroundStyle(MacLargeTypeTile.digitColor)
            Text("Symbols")
                .fontWeight(.semibold)
                .foregroundStyle(MacLargeTypeTile.symbolColor)
            Spacer(minLength: 8)
            Text("Press Esc or click anywhere to close.")
                .lineLimit(1)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

/// "Title · detail" and a round Close button, the top line of the Large Type and QR code panels.
struct MacFloatingPanelHeader: View {
    let title: String
    let detail: String
    let closeLabel: String
    let closeIdentifier: String
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
            Text(verbatim: "· \(detail)")
                .font(.body)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.primary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.quaternary))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(closeLabel)
            .macHelp(closeLabel)
            .accessibilityIdentifier(closeIdentifier)
        }
    }
}

/// One character and its position.
private struct MacLargeTypeTile: View {
    static let digitColor = Color.blue
    static let symbolColor = Color.orange

    let tile: LargeTypeModel.Tile
    let size: CGSize
    let isTinted: Bool

    var body: some View {
        VStack(spacing: size.height * 0.05) {
            Text(verbatim: tile.kind == .space ? "\u{2423}" : tile.character)
                .font(.system(size: size.width * 0.7, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            Text(verbatim: String(tile.position))
                .font(.subheadline)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(width: size.width, height: size.height)
        .background {
            if isTinted { Color.primary.opacity(0.07) }
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch tile.kind {
        case .letter: .primary
        case .digit: Self.digitColor
        case .symbol: Self.symbolColor
        case .space: Color(nsColor: .tertiaryLabelColor)
        }
    }
}
#endif
