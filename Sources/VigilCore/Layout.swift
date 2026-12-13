import Foundation

/// Errors raised when generating or validating a layout.
public enum LayoutError: Error, Equatable, Sendable {
    /// Two cells cover the same grid position.
    case overlap(cellA: String, cellB: String)
    /// A cell escapes the grid, or has a non-positive extent.
    case outOfBounds(cell: String)
    /// A preset name outside the ten defined in the plan.
    case unknownPreset(String)
    /// A camera list whose length does not fit the preset.
    case presetCameraCount(preset: String, expected: Int, got: Int)
}

/// One rectangle of the wall: a camera placed at 1-based `row`/`col`,
/// spanning `rowspan`/`colspan` grid cells.
public struct Cell: Codable, Sendable, Equatable {
    public var camera: String
    public var row: Int
    public var col: Int
    public var rowspan: Int
    public var colspan: Int
    public var profile: String?

    public init(
        camera: String,
        row: Int,
        col: Int,
        rowspan: Int = 1,
        colspan: Int = 1,
        profile: String? = nil
    ) {
        self.camera = camera
        self.row = row
        self.col = col
        self.rowspan = rowspan
        self.colspan = colspan
        self.profile = profile
    }
}

/// A wall layout: named cells on a `[rows, cols]` grid.
///
/// Lives as `layouts/<name>.toml` next to `vigil.toml`. Cameras are
/// `<device>` or `<device>/<channel>` references, resolved at wall time.
public struct Layout: Codable, Sendable, Equatable {
    public var name: String
    public var preset: String?
    public var grid: [Int]?
    public var cells: [Cell]

    public init(name: String, preset: String? = nil, grid: [Int]? = nil, cells: [Cell]) {
        self.name = name
        self.preset = preset
        self.grid = grid
        self.cells = cells
    }

    /// The ten preset geometries from the plan. Rows and columns are 1-based;
    /// hero cells are listed before the single cells they make room for.
    public static let presetNames: [String] = [
        "1", "2", "2x2", "3x3", "4x4", "5x5", "1+5", "1+7", "1+12", "2+8",
    ]

    /// (rows, cols, hero rectangles, camera count) for each preset.
    private static func presetGeometry(_ name: String) -> (rows: Int, cols: Int, heroes: [(row: Int, col: Int, rowspan: Int, colspan: Int)], cameraCount: Int)? {
        switch name {
        case "1": return (1, 1, [], 1)
        case "2": return (2, 1, [], 2)
        case "2x2": return (2, 2, [], 4)
        case "3x3": return (3, 3, [], 9)
        case "4x4": return (4, 4, [], 16)
        case "5x5": return (5, 5, [], 25)
        case "1+5":
            return (3, 3, [(row: 1, col: 1, rowspan: 2, colspan: 2)], 6)
        case "1+7":
            return (4, 4, [(row: 1, col: 1, rowspan: 2, colspan: 2)], 8)
        case "1+12":
            return (4, 4, [(row: 1, col: 1, rowspan: 2, colspan: 2)], 13)
        case "2+8":
            return (4, 4, [
                (row: 1, col: 1, rowspan: 2, colspan: 2),
                (row: 1, col: 3, rowspan: 2, colspan: 2),
            ], 10)
        default:
            return nil
        }
    }

    /// Builds `name` with `cameras` laid out per the preset geometry.
    /// The hero cells take the leading cameras; singles fill the rest
    /// row-major.
    public static func preset(_ name: String, cameras: [String]) throws -> Layout {
        guard let g = presetGeometry(name) else {
            throw LayoutError.unknownPreset(name)
        }
        guard cameras.count == g.cameraCount else {
            throw LayoutError.presetCameraCount(preset: name, expected: g.cameraCount, got: cameras.count)
        }
        var covered = Set<String>()
        func key(_ r: Int, _ c: Int) -> String { "\(r):\(c)" }
        func cover(_ cell: Cell) {
            for r in cell.row..<cell.row + cell.rowspan {
                for c in cell.col..<cell.col + cell.colspan {
                    covered.insert(key(r, c))
                }
            }
        }
        var cells: [Cell] = []
        for h in g.heroes {
            let cell = Cell(
                camera: cameras[cells.count],
                row: h.row, col: h.col,
                rowspan: h.rowspan, colspan: h.colspan
            )
            cover(cell)
            cells.append(cell)
        }
        // Singles: every free position, row-major, until the cameras run out.
        outer: for r in 1...g.rows {
            for c in 1...g.cols {
                if covered.contains(key(r, c)) { continue }
                guard cells.count < cameras.count else { break outer }
                cells.append(Cell(camera: cameras[cells.count], row: r, col: c))
                covered.insert(key(r, c))
            }
        }
        return Layout(
            name: name,
            preset: name,
            grid: [g.rows, g.cols],
            cells: cells
        )
    }

    /// Grid bounds first, then pairwise overlap. Returns silently for a
    /// valid wall.
    public func validate() throws {
        var rows = 0
        var cols = 0
        if let grid = grid {
            guard grid.count == 2 else {
                throw LayoutError.outOfBounds(cell: name)
            }
            rows = grid[0]
            cols = grid[1]
        }
        for cell in cells {
            if cell.rowspan < 1 || cell.colspan < 1 || cell.row < 1 || cell.col < 1 {
                throw LayoutError.outOfBounds(cell: cell.camera)
            }
            if grid != nil {
                if cell.row + cell.rowspan - 1 > rows || cell.col + cell.colspan - 1 > cols {
                    throw LayoutError.outOfBounds(cell: cell.camera)
                }
            }
        }
        for i in 0..<cells.count {
            for j in (i + 1)..<cells.count {
                if Layout.rectsOverlap(cells[i], cells[j]) {
                    throw LayoutError.overlap(cellA: cells[i].camera, cellB: cells[j].camera)
                }
            }
        }
    }

    private static func rectsOverlap(_ a: Cell, _ b: Cell) -> Bool {
        let aLastRow = a.row + a.rowspan - 1
        let aLastCol = a.col + a.colspan - 1
        let bLastRow = b.row + b.rowspan - 1
        let bLastCol = b.col + b.colspan - 1
        return a.row <= bLastRow && b.row <= aLastRow && a.col <= bLastCol && b.col <= aLastCol
    }
}
