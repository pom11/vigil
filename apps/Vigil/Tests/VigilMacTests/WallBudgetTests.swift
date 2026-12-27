import Foundation
import XCTest
import VigilCore
@testable import VigilMac

/// The 1.16 ceiling as the card tests it: four distinct sessions fit,
/// a fifth `start` refuses with `tooManySessions` BEFORE the inner
/// seam sees a call (the "never a hang" teeth — the refusal path
/// contains no device-shaped await), a released session reopens a
/// slot, and the arrangements never outgrow the budget.
///
/// Sheets are the 2.4 shared ones (`TileTestSheets`): nothing here
/// dials a socket or a device — `testDevice()` is TEST-NET by law.
final class WallBudgetTests: XCTestCase {
    private func device(_ n: Int) -> DeviceConfig {
        DeviceConfig(id: "wall-\(n)", vendor: .axis, host: "192.0.2.1\(n)",
                     rtspPort: 554, username: "ops")
    }

    private func held(_ budget: WallSessionBudget) -> [String] {
        budget.heldKeys.map(\.description)
    }

    // 1. Four distinct sessions claim; the fifth throws the named error
    //    and the inner streaming seam is never asked (4 starts total).
    func testFifthDistinctSessionRefusesBeforeTheInnerSeam() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: (0..<4).map { _ in
            .feed(FakeFeed(samples: TestSamples.make(1)))
        }, log: log)
        let budget = WallSessionBudget()   // the card's 4
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        var feeds: [any TileFeed] = []
        for n in 1...4 {
            let feed = try await streaming.start(device: device(n), profile: testProfile())
            feeds.append(feed)
        }
        XCTAssertEqual(held(budget), ["wall-1/102", "wall-2/102", "wall-3/102", "wall-4/102"])

        do {
            _ = try await streaming.start(device: device(5), profile: testProfile())
            XCTFail("a fifth distinct session passed a 4-wide budget")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .tooManySessions(deviceId: "wall-5", maxLive: 4))
        }
        XCTAssertEqual(inner.startAttempts, 4,
                       "the refused watch reached the inner seam — the refusal must precede it")
    }

    // 2. A second consumer of an already-held key shares the session and
    //    claims no second slot — the hub's dedup rule, respected upward.
    func testSharedKeyClaimsOneSlotOnly() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: (0..<2).map { _ in
            .feed(FakeFeed(samples: TestSamples.make(1)))
        }, log: log)
        let budget = WallSessionBudget(maxConcurrentSessions: 1)
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        _ = try await streaming.start(device: device(1), profile: testProfile())
        _ = try await streaming.start(device: device(1), profile: testProfile())
        XCTAssertEqual(budget.heldKeys.count, 1)

        // And a DIFFERENT key against the now-full one-wide budget refuses.
        do {
            _ = try await streaming.start(device: device(2), profile: testProfile())
            XCTFail("a second key passed a 1-wide budget")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .tooManySessions(deviceId: "wall-2", maxLive: 1))
        }
    }

    // 3. Finishing the first holder's feed gives the slot back; the next
    //    distinct watch then claims it.
    func testFinishReleasesSlotForTheNextWatch() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: (0..<3).map { _ in
            .feed(FakeFeed(samples: TestSamples.make(1)))
        }, log: log)
        let budget = WallSessionBudget(maxConcurrentSessions: 2)
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        let feed1 = try await streaming.start(device: device(1), profile: testProfile())
        _ = try await streaming.start(device: device(2), profile: testProfile())
        do {
            _ = try await streaming.start(device: device(3), profile: testProfile())
            XCTFail("a third key passed a 2-wide budget")
        } catch is TileStartError { }

        await feed1.finish()
        XCTAssertEqual(held(budget), ["wall-2/102"])
        _ = try await streaming.start(device: device(3), profile: testProfile())
        XCTAssertEqual(held(budget), ["wall-2/102", "wall-3/102"])
    }

    // 4. A start that FAILS gives its claim back — a dial that never
    //    reached the device must not hold a slot (the re-arm path
    //    re-claims on its next attempt).
    func testFailedStartGivesTheClaimBack() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: [
            .feed(FakeFeed(samples: [])),
            .error(TileStartError.transient(reason: "scripted")),
        ], log: log)
        let budget = WallSessionBudget(maxConcurrentSessions: 1)
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        _ = try await streaming.start(device: device(1), profile: testProfile())
        do {
            _ = try await streaming.start(device: device(2), profile: testProfile())
            XCTFail("a scripted transient start somehow returned a feed")
        } catch is TileStartError { }
        XCTAssertEqual(held(budget), ["wall-1/102"],
                       "a failed start kept its claim")
    }

    // 5. `stopAll` (app teardown) releases the whole budget with the hub.
    func testStopAllReleasesWholeBudget() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: (0..<2).map { _ in
            .feed(FakeFeed(samples: []))
        }, log: log)
        let budget = WallSessionBudget(maxConcurrentSessions: 2)
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        _ = try await streaming.start(device: device(1), profile: testProfile())
        _ = try await streaming.start(device: device(2), profile: testProfile())
        XCTAssertEqual(budget.heldKeys.count, 2)
        await streaming.stopAll()
        XCTAssertEqual(budget.heldKeys, [])
        XCTAssertTrue(log.all.contains("stop-all"))
    }

    // 6. `finish` is idempotent down to the budget: one release, ever.
    func testDoubleFinishReleasesOnce() async throws {
        let log = EventLog()
        let inner = FakeStreaming(outcomes: [
            .feed(FakeFeed(samples: [])),
            .feed(FakeFeed(samples: [])),
        ], log: log)
        let budget = WallSessionBudget(maxConcurrentSessions: 1)
        let streaming = BudgetedTileStreaming(inner: inner, budget: budget)

        let feed1 = try await streaming.start(device: device(1), profile: testProfile())
        await feed1.finish()
        await feed1.finish()
        XCTAssertEqual(budget.heldKeys, [])

        // One slot, and it is exactly one slot again after the double finish.
        _ = try await streaming.start(device: device(2), profile: testProfile())
        do {
            _ = try await streaming.start(device: device(3), profile: testProfile())
            XCTFail("double finish handed back more than one slot")
        } catch let error as TileStartError {
            XCTAssertEqual(error, .tooManySessions(deviceId: "wall-3", maxLive: 1))
        }
    }

    // 7. The arrangements never outgrow the default budget: a cell that
    //    could never stream is a cell that lies.
    func testArrangementNeverOutgrowsBudget() {
        XCTAssertEqual(WallArrangement.one.cellCount, 1)
        XCTAssertEqual(WallArrangement.two.cellCount, 2)
        XCTAssertEqual(WallArrangement.four.cellCount, 4)
        XCTAssertEqual(WallArrangement.two.columns, 2)
        XCTAssertEqual(WallArrangement.four.columns, 2)
        XCTAssertEqual(WallArrangement.allCases.map(\.rawValue), [1, 2, 4])
        let largest = WallArrangement.allCases.map(\.cellCount).max()
        XCTAssertEqual(largest, WallSessionBudget().maxConcurrentSessions,
                       "an arrangement would outgrow the default session budget")
    }
}
