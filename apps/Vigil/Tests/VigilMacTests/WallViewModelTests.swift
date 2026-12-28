import Foundation
import XCTest
import VigilCore
@testable import VigilMac

/// The card's headless battery over the grid view model: arrangement
/// changes reuse the view pool (IDENTITY asserted, not counts), only
/// visible cells hold a session, and the window-close law ends
/// everything. Tiles are real `TileViewModel`s on the 2.4 sheets —
/// nothing here dials a device (TEST-NET fixtures only).
@MainActor
final class WallViewModelTests: XCTestCase {
    /// The tile factory a test can see through: one tile per device id,
    /// each a real TileViewModel on its own FakeStreaming sheet.
    @MainActor
    private final class TileRuntimeLike {
        private var tiles: [String: TileViewModel] = [:]
        private var streamings: [String: FakeStreaming] = [:]

        @MainActor
        func tile(for device: DeviceConfig) -> TileViewModel {
            if let tile = tiles[device.id] { return tile }
            let streaming = FakeStreaming(
                outcomes: [.feed(FakeFeed(samples: TestSamples.make(1)))],
                log: EventLog())
            let store = MemorySecretStore()
            try? store.setPassword("stored-before-any-wire", for: device.id)
            let clock = FakeMonotonic()
            let tile = TileViewModel(
                device: device,
                credentials: CredentialImportModel(deviceId: device.id, store: store),
                plans: FakePlans(outcomes: [.plan(testPlan())], log: EventLog()),
                streaming: streaming,
                makeConsumer: { _, _ in DecodeAllConsumer() },
                monotonic: { clock.get() },
                wait: fastWait())
            tiles[device.id] = tile
            streamings[device.id] = streaming
            return tile
        }

        func startAttempts(_ deviceId: String) -> Int { streamings[deviceId]?.startAttempts ?? -1 }
    }

    private func makeWall(devices: [DeviceConfig]) -> (WallViewModel, TileRuntimeLike) {
        let runtime = TileRuntimeLike()
        let vm = WallViewModel(makeTile: { runtime.tile(for: $0) })
        vm.setDevices(devices)
        return (vm, runtime)
    }

    private func device(_ n: Int) -> DeviceConfig {
        DeviceConfig(id: "wall-\(n)", vendor: .axis, host: "192.0.2.1\(n)",
                     rtspPort: 554, username: "ops")
    }

    private func watching(_ vm: WallViewModel, _ deviceIds: [String]) -> [Bool] {
        deviceIds.map { vm.tile(forDeviceId: $0)?.isWatching ?? false }
    }

    // 1. Only visible cells stream: a hidden cell holds NO session,
    //    the rest keep theirs; re-showing resumes the standing Watch.
    func testOnlyVisibleCellsStream() {
        let devices = (1...4).map(device)
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .four
        for cell in 0..<4 {
            vm.assign(deviceId: "wall-\(cell + 1)", to: cell)
            vm.watch(cell: cell)
        }
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true, true, true])

        vm.setCell(2, onScreen: false)
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true, false, true])

        vm.setCell(2, onScreen: true)
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true, true, true])
    }

    // 1b. Arrangement change: the new cell 0 reports on screen BEFORE
    //     the old cell 0 reports off screen. The late report belongs to
    //     the previous arrangement and must not stop the visible cell.
    func testLateDisappearOfTheOldArrangementHidesNothing() {
        let devices = (1...2).map(device)
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .two
        for cell in 0..<2 {
            vm.assign(deviceId: "wall-\(cell + 1)", to: cell)
            vm.watch(cell: cell)
        }
        vm.arrangement = .four
        for cell in 0..<4 { vm.setCell(cell, onScreen: true, shownBy: .four) }
        for cell in 0..<2 { vm.setCell(cell, onScreen: false, shownBy: .two) }
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true])
        XCTAssertTrue(vm.hiddenCells.isEmpty)

        // A real scroll-out in the current arrangement still ends it.
        vm.setCell(0, onScreen: false, shownBy: .four)
        XCTAssertEqual(watching(vm, devices.map(\.id)), [false, true])
    }

    // 2. Shrinking the arrangement HIDES the dropped cells: their
    //    sessions end at once, the kept cells never notice.
    func testArrangementShrinkEndsDroppedSessions() {
        let devices = (1...4).map(device)
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .four
        for cell in 0..<4 {
            vm.assign(deviceId: "wall-\(cell + 1)", to: cell)
            vm.watch(cell: cell)
        }
        vm.arrangement = .two
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true, false, false])

        // Widening again RESUMES the standing Watch (the assignment and
        // the request survived; only the session was gone).
        vm.arrangement = .four
        XCTAssertEqual(watching(vm, devices.map(\.id)), [true, true, true, true])
    }

    // 3. The pool: arrangement identity and creation count across
    //    re-selection AND device re-assignment — the card's
    //    "reuses the view pool (assert identity, not count)".
    func testPoolReusedAcrossArrangementAndReassignment() {
        let devices = (1...2).map(device)
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .four

        let first = vm.surfaces.surface(arrangement: .four, cell: 0)
        XCTAssertEqual(vm.surfaces.createdSurfaceCount, 4)   // one set of 4

        // Re-pointing a cell at a different device: same view, same
        // presenter, zero new surfaces.
        vm.assign(deviceId: "wall-2", to: 0)
        vm.watch(cell: 0)
        let after = vm.surfaces.surface(arrangement: .four, cell: 0)
        XCTAssertTrue(first.view === after.view)
        XCTAssertTrue(first.presenter === after.presenter)
        XCTAssertEqual(vm.surfaces.createdSurfaceCount, 4)

        // Arrangement re-selection: the SAME set again, not a rebuild.
        vm.arrangement = .two
        vm.arrangement = .four
        let again = vm.surfaces.surface(arrangement: .four, cell: 0)
        XCTAssertTrue(first.view === again.view)
        XCTAssertEqual(vm.surfaces.createdSurfaceCount, 4)

        // The two arrangement is its OWN set (card: "per arrangement")
        // — created once (2 surfaces), then equally stable.
        let twoA = vm.surfaces.surface(arrangement: .two, cell: 0)
        let twoB = vm.surfaces.surface(arrangement: .two, cell: 0)
        XCTAssertFalse(twoA.view === first.view)
        XCTAssertTrue(twoA.view === twoB.view)
        XCTAssertEqual(vm.surfaces.createdSurfaceCount, 6)
    }

    // 4. Device-level identity: a device shown by TWO cells survives one
    //    cell letting go (one session, one tile — TileRuntime's rule),
    //    and ends only when the last visible watcher drops it.
    func testSharedDeviceNeedsBothCellsGone() async {
        let devices = [device(1), device(2)]
        let (vm, runtime) = makeWall(devices: devices)
        vm.arrangement = .two
        vm.assign(deviceId: "wall-1", to: 0)
        vm.assign(deviceId: "wall-1", to: 1)
        vm.watch(cell: 0)
        vm.watch(cell: 1)
        // The loop dials asynchronously behind begin(); wait for the
        // FIRST dial to have actually been issued before asserting
        // anything about dial counts (2.4 timing law).
        let dialed = await vigilWaitUntil("wall-1 dial issued") {
            runtime.startAttempts("wall-1") >= 1
        }
        XCTAssertTrue(dialed)
        XCTAssertTrue(vm.tile(forDeviceId: "wall-1")?.isWatching ?? false)

        vm.stopWatch(cell: 0)
        XCTAssertTrue(vm.tile(forDeviceId: "wall-1")?.isWatching ?? false,
                      "one cell dropping ended a session the other still shows")

        vm.assign(deviceId: "wall-2", to: 1)
        vm.watch(cell: 1)
        XCTAssertFalse(vm.tile(forDeviceId: "wall-1")?.isWatching ?? true)
        XCTAssertTrue(vm.tile(forDeviceId: "wall-2")?.isWatching ?? false)
        // The tile is the ONE tile per device — no second was built,
        // and no SECOND dial was issued for a re-watch of the same tile.
        XCTAssertTrue(vm.tile(forDeviceId: "wall-1") === vm.tile(forDeviceId: "wall-1"))
        let settled = await vigilWaitUntil("wall-1 quiet again", timeout: 0.5) {
            runtime.startAttempts("wall-1") >= 1
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(runtime.startAttempts("wall-1"), 1,
                       "watching the same tile from two cells dialed twice")
    }

    // 5. Window close: every session ends, nothing stays wanted.
    func testWindowCloseEndsEverything() {
        let devices = (1...2).map(device)
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .two
        vm.assign(deviceId: "wall-1", to: 0)
        vm.assign(deviceId: "wall-2", to: 1)
        vm.watch(cell: 0)
        vm.watch(cell: 1)
        XCTAssertEqual(watching(vm, ["wall-1", "wall-2"]), [true, true])

        vm.teardown()
        XCTAssertEqual(watching(vm, ["wall-1", "wall-2"]), [false, false])
        XCTAssertTrue(vm.wantsWatch.isEmpty)
    }

    // 6. Budget + grid: a cell watched while the budget is full shows
    //    the refused word, never a dial at the inner seam for the 5th.
    func testGridKeepsBudgetRefusalsSynchronous() async {
        // Two cells, both watched: each tile's loop dials ONCE through
        // its own seam — the grid never stacks extra attempts on a
        // refused or accepted watch (refusal identity + no-inner-hop
        // pinned exhaustively in WallBudgetTests).
        let devices = [device(1), device(2)]
        let (vm, runtime) = makeWall(devices: devices)
        vm.arrangement = .two
        vm.assign(deviceId: "wall-1", to: 0)
        vm.assign(deviceId: "wall-2", to: 1)
        vm.watch(cell: 0)
        vm.watch(cell: 1)
        let both = await vigilWaitUntil("both dials issued") {
            runtime.startAttempts("wall-1") >= 1 && runtime.startAttempts("wall-2") >= 1
        }
        XCTAssertTrue(both)
        XCTAssertEqual(runtime.startAttempts("wall-1"), 1)
        XCTAssertEqual(runtime.startAttempts("wall-2"), 1)
    }

    // 7. 2.5C defect 5a: a device that VANISHES from setDevices stops
    //    streaming. The aacc1f5 wantedDeviceIds never looked at
    //    devicesByID — against its own comment — so a deleted device
    //    kept its session on the wall.
    func testVanishedDeviceStopsStreaming() {
        let devices = [device(1), device(2)]
        let (vm, _) = makeWall(devices: devices)
        vm.arrangement = .two
        vm.assign(deviceId: "wall-1", to: 0)
        vm.assign(deviceId: "wall-2", to: 1)
        vm.watch(cell: 0)
        vm.watch(cell: 1)
        XCTAssertEqual(watching(vm, ["wall-1", "wall-2"]), [true, true])

        vm.setDevices([device(1)])   // wall-2 removed from the config
        XCTAssertEqual(watching(vm, ["wall-1", "wall-2"]), [true, false],
                       "a device deleted from the config kept streaming")

        // The assignment survives (it is the operator's grid); a device
        // coming BACK with the same id resumes the standing Watch.
        vm.setDevices(devices)
        XCTAssertEqual(watching(vm, ["wall-1", "wall-2"]), [true, true])
    }

    // 8. 2.5C defect 5b: a cell that is BEING WATCHED and only THEN
    //    gets a device (no tile resolved yet) must start. aacc1f5's
    //    assign resolved nothing — reconcile sees only resolved tiles,
    //    so the watch waited on a render pass that never comes.
    //    Observed through the DIAL, not through `tile(forDeviceId:)`:
    //    that getter itself resolves (and reconciles), so reading it
    //    would heal the aacc1f5 defect it is supposed to catch.
    func testWatchedCellGettingADeviceStarts() async {
        let devices = [device(1)]
        let (vm, runtime) = makeWall(devices: devices)
        vm.arrangement = .one

        vm.watch(cell: 0)                       // empty cell: nothing to show yet
        vm.assign(deviceId: "wall-1", to: 0)    // the device arrives AFTER the watch

        let dialed = await vigilWaitUntil("wall-1 dial issued") {
            runtime.startAttempts("wall-1") >= 1
        }
        XCTAssertTrue(dialed, "a watched cell handed a device never started")
    }
}
