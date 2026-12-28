import CoreVideo
import Foundation
import XCTest
@testable import VigilMac

/// The 2.5C ownership law for the relay: one relay may carry MANY wake
/// handlers, one per owner. Two cells on the wall can show the SAME
/// tile (one relay), and a presenter that LEAVES a relay must clear
/// only its own handler — aacc1f5's single slot meant the leaving
/// presenter's `setArrivedHandler(nil)` wiped whoever had just arrived,
/// freezing a live cell (the reviewer's swap / 2⇄4 reproduction).
///
/// Presentation is not Metal: a headless machine with no device still
/// installs and removes handlers, so these run everywhere the suite runs.
@MainActor
final class TileSurfacePresenterTests: XCTestCase {
    /// A lock-guarded wake counter — the relay's handler runs on the
    /// pump task, so the observation point must be thread-safe.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        func bump() { lock.lock(); n += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    }

    private func makeBuffer() -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, 16, 16,
                                         kCVPixelFormatType_32BGRA, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        return buffer!
    }

    // 1. Two owners wake from one deliver — the shared-tile case (two
    //    cells, one TileViewModel, one relay) can never have worked
    //    with a single slot.
    func testOneDeliverWakesEveryOwner() {
        let relay = DecodedFrameRelay()
        let ownerA = NSObject()
        let ownerB = NSObject()
        let hitsA = Counter()
        let hitsB = Counter()
        relay.installArrivedHandler(owner: ownerA) { hitsA.bump() }
        relay.installArrivedHandler(owner: ownerB) { hitsB.bump() }

        relay.deliver(makeBuffer())
        XCTAssertEqual(hitsA.value, 1)
        XCTAssertEqual(hitsB.value, 1)
    }

    // 2. Removing one owner's handler leaves the other's armed;
    //    re-installing the same owner REPLACES, never stacks.
    func testRemoveTouchesOnlyTheOwnersKey() {
        let relay = DecodedFrameRelay()
        let ownerA = NSObject()
        let ownerB = NSObject()
        let hitsA = Counter()
        let hitsB = Counter()
        relay.installArrivedHandler(owner: ownerA) { hitsA.bump() }
        relay.installArrivedHandler(owner: ownerB) { hitsB.bump() }
        relay.removeArrivedHandler(owner: ownerA)

        relay.deliver(makeBuffer())
        XCTAssertEqual(hitsA.value, 0, "a removed owner still woke")
        XCTAssertEqual(hitsB.value, 1)

        relay.installArrivedHandler(owner: ownerB) { hitsB.bump() }   // replace, not stack
        relay.deliver(makeBuffer())
        XCTAssertEqual(hitsB.value, 2, "a re-install stacked a second handler")
    }

    // 3. THE defect: a presenter leaving a shared relay must not wipe
    //    the handlers the others installed. Observation point: the
    //    relay's own handler count — the only honest one without a
    //    draw surface. Red on aacc1f5: A's bind cleared the ONE slot,
    //    so the count went to 0 and the remaining cell froze.
    func testPresenterLeavingRelayKeepsTheOtherPresentersWake() {
        let shared = DecodedFrameRelay()
        let presenterA = TileSurfacePresenter(frames: shared)
        let presenterB = TileSurfacePresenter(frames: shared)
        XCTAssertEqual(shared.handlerCount, 2,
                       "two presenters on one relay must mean two wake handlers")

        let elsewhere = DecodedFrameRelay()
        presenterA.bind(frames: elsewhere)
        XCTAssertEqual(shared.handlerCount, 1,
                       "the leaving presenter wiped a handler that was not its own")
        XCTAssertEqual(elsewhere.handlerCount, 1,
                       "the leaving presenter did not arm its new relay")

        // Swapping back: each relay still carries exactly the owners it should.
        presenterA.bind(frames: shared)
        XCTAssertEqual(shared.handlerCount, 2)
        XCTAssertEqual(elsewhere.handlerCount, 0)
    }

    // 4. Swapping the relays of two presenters (the reviewer's
    //    device-swap reproduction, expressed one level down): after the
    //    swap each relay is armed for exactly the presenter that now
    //    draws it — nobody's install erased anybody's.
    func testSwapLeavesEveryRelayArmedForItsOwnPresenter() {
        let relay1 = DecodedFrameRelay()
        let relay2 = DecodedFrameRelay()
        let presenterA = TileSurfacePresenter(frames: relay1)
        let presenterB = TileSurfacePresenter(frames: relay2)

        presenterA.bind(frames: relay2)
        presenterB.bind(frames: relay1)

        XCTAssertEqual(relay1.handlerCount, 1)
        XCTAssertEqual(relay2.handlerCount, 1)
    }
}
