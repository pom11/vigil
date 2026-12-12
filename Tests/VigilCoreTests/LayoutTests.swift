import XCTest

@testable import VigilCore

final class LayoutTests: XCTestCase {
    private func cameras(_ n: Int) -> [String] {
        (1...n).map { "cam-\($0)" }
    }

    func testPreset2x2Has4Cells() throws {
        let layout = try Layout.preset("2x2", cameras: cameras(4))
        XCTAssertEqual(layout.grid, [2, 2])
        XCTAssertEqual(layout.cells.count, 4)
        XCTAssertEqual(layout.cells.map(\.camera), cameras(4))
        XCTAssertEqual(layout.cells.map { [$0.row, $0.col] },
                       [[1, 1], [1, 2], [2, 1], [2, 2]])
        XCTAssertTrue(layout.cells.allSatisfy { $0.rowspan == 1 && $0.colspan == 1 })
        try layout.validate()
    }

    func testPreset1Plus5() throws {
        let layout = try Layout.preset("1+5", cameras: cameras(6))
        XCTAssertEqual(layout.grid, [3, 3])
        XCTAssertEqual(layout.cells.count, 6)
        // Cell 0 is the hero: 2x2 at the top-left of the 3x3 grid.
        let hero = layout.cells[0]
        XCTAssertEqual([hero.row, hero.col, hero.rowspan, hero.colspan], [1, 1, 2, 2])
        XCTAssertEqual(hero.camera, "cam-1")
        // Then 5 single cells, row-major over the free positions.
        for cell in layout.cells.dropFirst() {
            XCTAssertEqual([cell.rowspan, cell.colspan], [1, 1])
        }
        XCTAssertEqual(layout.cells.dropFirst().map { [$0.row, $0.col] },
                       [[1, 3], [2, 3], [3, 1], [3, 2], [3, 3]])
        try layout.validate()
    }

    func testOverlapRejected() {
        let layout = Layout(
            name: "broken",
            grid: [2, 2],
            cells: [
                Cell(camera: "cam-1", row: 1, col: 1, rowspan: 2, colspan: 2),
                Cell(camera: "cam-2", row: 2, col: 2),
            ]
        )
        XCTAssertThrowsError(try layout.validate()) { error in
            XCTAssertEqual(error as? LayoutError, .overlap(cellA: "cam-1", cellB: "cam-2"))
        }
    }

    func testOutOfBoundsRejected() {
        let layout = Layout(
            name: "broken",
            grid: [2, 2],
            cells: [Cell(camera: "cam-1", row: 2, col: 2, rowspan: 2)]
        )
        XCTAssertThrowsError(try layout.validate()) { error in
            XCTAssertEqual(error as? LayoutError, .outOfBounds(cell: "cam-1"))
        }
    }

    func testUnknownPresetRejected() {
        XCTAssertThrowsError(try Layout.preset("3+1", cameras: cameras(4))) { error in
            XCTAssertEqual(error as? LayoutError, .unknownPreset("3+1"))
        }
    }

    func testAllPresetsValidate() throws {
        // Every preset from the plan: build it with exactly its camera
        // count, then validate. One XCTAssert per preset name so each shows
        // in the failure message.
        let expectedCells: [String: Int] = [
            "1": 1, "2": 2, "2x2": 4, "3x3": 9, "4x4": 16, "5x5": 25,
            "1+5": 6, "1+7": 8, "1+12": 13, "2+8": 10,
        ]
        XCTAssertEqual(Set(Layout.presetNames), Set(expectedCells.keys))
        for name in Layout.presetNames {
            let count = try XCTUnwrap(expectedCells[name], "no expected count for \(name)")
            let layout = try Layout.preset(name, cameras: cameras(count))
            XCTAssertEqual(layout.cells.count, count, "preset \(name): cell count")
            XCTAssertNoThrow(try layout.validate(), "preset \(name): validate")
        }
    }
}
