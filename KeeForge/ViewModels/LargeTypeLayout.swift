#if os(macOS)
import CoreGraphics

/// How the Large Type panel fills the screen: one row when the characters fit it at a readable
/// size, else as few even rows as keep them large. Content taller than the screen scrolls.
struct LargeTypeLayout: Equatable {
    static let horizontalPadding: CGFloat = 20
    /// Header and legend with their padding.
    static let chromeHeight: CGFloat = 16 + 22 + 12 + 14 + 14 + 18
    static let minimumPanelWidth: CGFloat = 480
    /// Tile widths; a tile is a third taller than wide.
    static let largestTile: CGFloat = 120
    static let smallestTileInOneRow: CGFloat = 52
    static let smallestTileInRows: CGFloat = 72

    let columns: Int
    let rows: Int
    let tileSize: CGSize
    let panelSize: CGSize

    /// `screen` is the visible size; the panel leaves a margin around itself.
    init(characterCount: Int, screen: CGSize) {
        let count = max(1, characterCount)
        let width = max(Self.minimumPanelWidth, (screen.width * 0.94).rounded(.down)) - Self.horizontalPadding * 2
        let height = max(200, (screen.height * 0.9).rounded(.down))
        let fits = { (rows: Int) in width / CGFloat((count + rows - 1) / rows) }

        var rows = 1
        if fits(1) < Self.smallestTileInOneRow {
            rows = 2
            while fits(rows) < Self.smallestTileInRows, rows < count { rows += 1 }
        }
        let columns = (count + rows - 1) / rows
        var tile = min(Self.largestTile, width / CGFloat(columns))
        if rows > 1 {
            // Smaller tiles before scrolling.
            let room = (height - Self.chromeHeight) / CGFloat(rows) * 3 / 4
            tile = max(min(tile, room), min(tile, Self.smallestTileInOneRow))
        }
        tile = tile.rounded(.down)
        self.columns = columns
        self.rows = (count + columns - 1) / columns
        tileSize = CGSize(width: tile, height: (tile * 4 / 3).rounded())
        panelSize = CGSize(
            width: max(Self.minimumPanelWidth, tile * CGFloat(columns) + Self.horizontalPadding * 2),
            height: min(height, Self.chromeHeight + tileSize.height * CGFloat(self.rows))
        )
    }

    var gridWidth: CGFloat { tileSize.width * CGFloat(columns) }

    /// A checkerboard, whatever the number of columns.
    func isTinted(position: Int) -> Bool {
        let index = position - 1
        return (index / columns + index % columns).isMultiple(of: 2) == false
    }
}
#endif
