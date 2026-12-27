import Foundation
import XCTest
import VigilCore
@testable import VigilMac

/// What the app's wiring itself guarantees — the two sentences of
/// 2.4b's designed states, seen from the factory the entry point uses,
/// over the same in-memory store the components are tested with.
/// (The state machine behind these chips is `TileViewModelTests`'
/// battery; nothing here re-drives it — these are assembly proofs.)
@MainActor
final class TileRuntimeTests: XCTestCase {
    func testFreshDeviceRestsAtNotImportedAndRefusesToWatch() {
        let runtime = TileRuntime()
        let tile = runtime.tile(for: testDevice(), secrets: MemorySecretStore())

        XCTAssertEqual(tile.chip, .notImported)
        XCTAssertFalse(tile.isWatching)

        // The Watch gesture, issued programmatically: still no dial —
        // `begin()` is the mechanical gate, with or without a button.
        tile.begin()
        XCTAssertEqual(tile.chip, .notImported)
        XCTAssertFalse(tile.isWatching)
    }

    func testImportedDeviceSurfacesTheUnwiredGapSentence() async {
        let store = MemorySecretStore()
        try? store.setPassword("stored-before-any-wire", for: testDevice().id)
        let runtime = TileRuntime()
        let tile = runtime.tile(for: testDevice(), secrets: store)

        tile.begin()
        let surfaced = await vigilWaitUntil("gap visible", timeout: 1.0) {
            if case .blocked(let why) = tile.chip {
                return why == UnwiredTileStreaming.defaultReason
            }
            return false
        }
        XCTAssertTrue(surfaced, "history: \(tile.chipHistory)")
    }

    /// One device, one tile: re-selecting must not fork a second state
    /// machine (two tiles would mean two chip truths for one camera).
    func testSameDeviceYieldsTheSameTile() {
        let runtime = TileRuntime()
        let first = runtime.tile(for: testDevice(), secrets: MemorySecretStore())
        let again = runtime.tile(for: testDevice(), secrets: MemorySecretStore())
        XCTAssertTrue(first === again)
    }
}
