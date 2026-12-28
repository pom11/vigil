import Foundation
import MetalKit
import XCTest
@testable import VigilMac

/// 2.5C defect 4 at the pool level: the pairing law — a view is only
/// ever attached to the presenter it was BUILT with.
///
/// The reproduction is the arrangement change: SwiftUI may keep a cell
/// alive across the change and call `updateNSView` with the OLD set's
/// view, whose delegate is the OLD presenter. aacc1f5 attached whatever
/// arrived to the new presenter — a presenter then "drew" a view that
/// belongs to another cell's delegate.
@MainActor
final class WallSurfacePoolTests: XCTestCase {
    // 1. A foreign view is refused; the own pairing stands.
    func testViewOnlyEverAttachesToThePresenterItWasBuiltWith() {
        let pool = WallSurfacePool()
        let four = pool.surface(arrangement: .four, cell: 1)
        let two = pool.surface(arrangement: .two, cell: 1)
        XCTAssertFalse(four.view === two.view, "arrangements must own distinct sets")

        // The stale word from SwiftUI: the .two set's view, addressed to
        // the .four arrangement's cell 1.
        let accepted = pool.attach(two.view, arrangement: .four, cell: 1)
        XCTAssertFalse(accepted, "a foreign view was accepted by the pairing guard")
        XCTAssertTrue(four.presenter.view === four.view,
                      "the .four presenter was re-pointed at a foreign view")
        XCTAssertTrue(two.presenter.view === two.view,
                      "the .two presenter lost its own view")

        // The honest update: own view, accepted, pairing unchanged.
        XCTAssertTrue(pool.attach(four.view, arrangement: .four, cell: 1))
        XCTAssertTrue(four.presenter.view === four.view)
    }

    // 2. Attach is a no-op on creation count — the guard never builds
    //    a surface to answer a stale updateNSView.
    func testAttachNeverGrowsThePool() {
        let pool = WallSurfacePool()
        _ = pool.surface(arrangement: .four, cell: 0)
        let before = pool.createdSurfaceCount

        let foreign = MTKView()
        XCTAssertFalse(pool.attach(foreign, arrangement: .four, cell: 0))
        XCTAssertEqual(pool.createdSurfaceCount, before)
    }
}
