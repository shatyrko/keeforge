#if os(macOS)
import CoreGraphics
import XCTest
@testable import KeeForge

final class LargeTypeLayoutTests: XCTestCase {
    private let screen = CGSize(width: 1512, height: 870)

    func testAPasswordThatFitsStaysInOneLargeRow() {
        let short = LargeTypeLayout(characterCount: 8, screen: screen)
        XCTAssertEqual(short.rows, 1)
        XCTAssertEqual(short.tileSize, CGSize(width: 120, height: 160))
        let usual = LargeTypeLayout(characterCount: 20, screen: screen)
        XCTAssertEqual(usual.rows, 1)
        XCTAssertGreaterThan(usual.panelSize.width, screen.width * 0.9, "Nearly the whole screen")
    }

    func testALongPasswordWrapsIntoEvenRowsOfLargerTiles() {
        let layout = LargeTypeLayout(characterCount: 32, screen: screen)
        XCTAssertEqual(layout.rows, 2)
        XCTAssertEqual(layout.columns, 16)
        XCTAssertGreaterThanOrEqual(layout.tileSize.width, LargeTypeLayout.smallestTileInRows)
    }

    func testEveryLengthFitsTheScreenAndHoldsItsCharacters() {
        for screen in [screen, CGSize(width: 1024, height: 680), CGSize(width: 3440, height: 1400)] {
            for count in 0...200 {
                let layout = LargeTypeLayout(characterCount: count, screen: screen)
                XCTAssertGreaterThanOrEqual(layout.columns * layout.rows, count)
                XCTAssertLessThan(layout.columns * (layout.rows - 1), max(1, count))
                XCTAssertLessThanOrEqual(layout.panelSize.width, screen.width)
                XCTAssertLessThanOrEqual(layout.panelSize.height, screen.height)
                XCTAssertLessThanOrEqual(layout.gridWidth, layout.panelSize.width - LargeTypeLayout.horizontalPadding * 2)
                XCTAssertGreaterThanOrEqual(layout.tileSize.width, LargeTypeLayout.smallestTileInOneRow)
            }
        }
    }

    func testTilesAlternateAcrossAndDown() {
        for count in [32, 34] {
            let layout = LargeTypeLayout(characterCount: count, screen: screen)
            XCTAssertNotEqual(layout.isTinted(position: 1), layout.isTinted(position: 2))
            XCTAssertNotEqual(layout.isTinted(position: 1), layout.isTinted(position: layout.columns + 1))
        }
    }
}
#endif
