import Foundation

/// The wall's selectable arrangements — the card's 1 / 2 / 4.
///
/// Raw values ARE the cell counts, so no side table can drift from the
/// names. Four is the hard ceiling: it is also the hub-wide session
/// budget (`WallSessionBudget.maxConcurrentSessions` default), and a
/// fifth cell would only ever show a `tooManySessions` chip.
enum WallArrangement: Int, CaseIterable, Identifiable, Sendable {
    case one = 1
    case two = 2
    case four = 4

    var id: Int { rawValue }

    /// How many cells this arrangement shows.
    var cellCount: Int { rawValue }

    /// Columns in the grid: 1×1, 2×1 (side by side), 2×2. Cells fill
    /// row-major; the view derives rows as `cellCount / columns`.
    var columns: Int {
        switch self {
        case .one: return 1
        case .two: return 2
        case .four: return 2
        }
    }

    /// Every cell index this arrangement shows.
    var cells: [Int] { (0..<cellCount).map { $0 } }
}
