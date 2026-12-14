import Foundation
import XCTest
@testable import VigilStream
import VigilCore

/// The fan-out primitive: the "shared consumers" half of the card, tested
/// where it actually lives — one session task yielding, N consumers parked.
final class SampleFanOutTests: XCTestCase {
    private static func sample(_ n: Int) -> Sample {
        Sample(codec: "h264", data: Data([UInt8(n)]), timestamp: Double(n), isKeyframe: n == 0)
    }

    /// Two attached consumers, one yield: BOTH see the same sample.
    ///
    /// This is the fan-out half of "two consumers of the same
    /// device+profile share ONE session" — the hub-side half (one connect
    /// for both) lives in StreamHubTests.
    func testYieldReachesEveryParkedConsumer() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()
        let b = fanOut.attach()

        async let nextA = fanOut.next(for: a)
        async let nextB = fanOut.next(for: b)
        // Park both before yielding: a consumer that has not asked yet is
        // not delivered to (live semantics), so an unparked consumer here
        // would make this test racy instead of proving delivery.
        try await Task.sleep(nanoseconds: 50_000_000)

        let delivered = fanOut.yield(Self.sample(7))
        XCTAssertEqual(delivered, 2, "one sample, two parked consumers, two deliveries")

        let gotA = await nextA
        let gotB = await nextB
        XCTAssertEqual(gotA?.data, Data([7]))
        XCTAssertEqual(gotB?.data, Data([7]))
    }

    /// A consumer that was not parked during a burst sees the sample that
    /// arrives AFTER its next() parks — a live feed, not a recorded queue.
    func testUnparkedConsumerSeesNextSampleNotHistory() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()

        fanOut.yield(Self.sample(1))          // nobody parked: dropped, live semantics
        fanOut.yield(Self.sample(2))          // still nobody

        async let got = fanOut.next(for: a)
        try await Task.sleep(nanoseconds: 50_000_000)
        fanOut.yield(Self.sample(3))

        let sample = await got
        XCTAssertEqual(sample?.timestamp, 3, "the next sample from now, not samples 1 and 2")
    }

    /// next() parks, so this drives it from a child task that yields after
    /// the park lands.
    func testLateParkStillDelivers() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()
        async let got = fanOut.next(for: a)
        try await Task.sleep(nanoseconds: 50_000_000)
        fanOut.yield(Self.sample(42))
        let sample = await got
        XCTAssertEqual(sample?.timestamp, 42)
    }

    /// finish() ends every parked next() with nil (stream over) and makes
    /// every later next() return nil immediately. Nothing may hang.
    func testFinishEndsParkedAndLaterWaits() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()
        async let parked = fanOut.next(for: a)
        try await Task.sleep(nanoseconds: 50_000_000)

        fanOut.finish()
        let first = await parked
        XCTAssertNil(first, "a finished fan-out ends a parked next() with nil")

        let late = await fanOut.next(for: a)
        XCTAssertNil(late, "and a next() that arrives after the finish never parks")
        XCTAssertTrue(fanOut.isFinished)
    }

    /// detach() is PER-TOKEN idempotent and ends a parked next(). The hub
    /// decrements its refcount from several independent paths (explicit
    /// release, iterator deinit, cancel handler); the second call must not
    /// double-count or the auto-stop threshold fires early.
    func testDetachEndsParkedAndWaiterSurvivesDoubleDetach() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()
        async let parked = fanOut.next(for: a)
        try await Task.sleep(nanoseconds: 50_000_000)

        fanOut.detach(a)
        fanOut.detach(a)      // second call: the no-op the refcount guard leans on
        let got = await parked
        XCTAssertNil(got, "a detached consumer's stream ends")
        XCTAssertEqual(fanOut.consumerCount, 0, "one consumer attached, exactly one counted out")
    }

    /// A cancelled consumer leaves: its parked next() ends, and the
    /// cancellation handler's detach is the same idempotent path.
    func testCancellationRemovesConsumer() async throws {
        let fanOut = SampleFanOut()
        let a = fanOut.attach()

        let task = Task { await fanOut.next(for: a) }
        try await Task.sleep(nanoseconds: 50_000_000)
        task.cancel()
        let got = await task.value
        XCTAssertNil(got, "cancel ends the wait with nil, the same reading as a finish")
        XCTAssertEqual(fanOut.consumerCount, 0)
    }
}

/// The reconnect curve, pinned without a clock: doubling, capped, never zero.
final class StreamBackoffTests: XCTestCase {
    func testCurveDoublesThenCaps() {
        let want = [1.0, 2.0, 4.0, 8.0, 16.0, 30.0, 30.0]
        let got = (1...7).map { StreamBackoff.seconds(attempt: $0) }
        XCTAssertEqual(got, want)
    }

    func testNeverZeroWhateverTheAttempt() {
        XCTAssertGreaterThan(StreamBackoff.seconds(attempt: 1, baseSeconds: 0.001), 0)
        // A nonsense attempt is the cap, not a crash and not an immediate retry.
        XCTAssertEqual(StreamBackoff.seconds(attempt: 0), 30.0)
        XCTAssertEqual(StreamBackoff.seconds(attempt: -3), 30.0)
    }

    func testKeySpellsLikeTheCLIReference() {
        XCTAssertEqual(StreamKey(deviceId: "nvr-1", streamId: "101").description, "nvr-1/101")
    }
}
