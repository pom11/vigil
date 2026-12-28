import Foundation
import XCTest
@testable import VigilMac

/// The HUD model: a window is a delta of two samples, nothing else.
/// Scripted samples keep the arithmetic honest at the millisecond; one
/// real-sample test proves the public-Mach sampler actually moves,
/// which is all the raw API owes a test.
@MainActor
final class ProcessHUDTests: XCTestCase {
    /// A sample source a test drives: scripted values, last one sticks.
    private final class Script: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [TimeInterval?]
        init(_ values: [TimeInterval?]) { self.values = values }
        func call() -> TimeInterval? {
            lock.lock(); defer { lock.unlock() }
            return values.count > 1 ? values.removeFirst() : values.first ?? nil
        }
    }

    // 1. One window: (now - previous) / window, percent of one core.
    //    0.5 CPU-seconds over a 2 s window is 25% of one core.
    func testTickIsTheDeltaOverTheWindow() {
        let script = Script([10.0, 10.5])
        let hud = HUDModel(windowSeconds: 2, sample: { script.call() })

        hud.start()
        XCTAssertNil(hud.cpuPercent, "a HUD number appeared before a full window")

        hud.tick()
        XCTAssertEqual(hud.cpuPercent ?? -1, 25, accuracy: 0.0001)
        hud.stop()
    }

    // 2. No negative windows, even against a source that steps back
    //    (a thread list that reads short is nothing to report).
    func testDeltaNeverReadsNegative() {
        let script = Script([5.0, 4.0])
        let hud = HUDModel(windowSeconds: 2, sample: { script.call() })
        hud.start()
        hud.tick()
        XCTAssertEqual(hud.cpuPercent, 0)
        hud.stop()
    }

    // 3. A sample that FAILS leaves the last honest number standing —
    //    stale-but-true over fresh-but-invented.
    func testFailedSampleKeepsTheLastTruth() {
        let script = Script([1.0, 2.0, nil])
        let hud = HUDModel(windowSeconds: 2, sample: { script.call() })
        hud.start()
        hud.tick()
        XCTAssertEqual(hud.cpuPercent ?? -1, 50, accuracy: 0.0001)
        hud.tick()
        XCTAssertEqual(hud.cpuPercent ?? -1, 50, accuracy: 0.0001,
                       "a failed sample overwrote the last honest reading")
        hud.stop()
    }

    // 4. The raw sampler: a spinning OS thread must move totalSeconds
    //    by roughly the time it spun (loose band — a hang reads as
    //    nothing). DETERMINISTIC BY CONTRACT, not by luck: the
    //    thread_info sum covers LIVE threads only — a dead thread's
    //    time vanishes from it (measured 2.5C: a 1 s spin sampled
    //    after it exited moved the sum by 0.003 s, which is how the
    //    first shape of this test failed once under a loaded
    //    machine). So the second sample is taken WHILE the spinner
    //    runs (1.2 s into a 2 s spin, sampled ALIVE), the assertion is
    //    checked, and only then does the test wait for the spin to
    //    finish. No race is left standing between load and sample.
    func testRealSamplerMovesUnderLoad() async throws {
        let before = try XCTUnwrap(ProcessCPU.totalSeconds())
        let finished = SpinFinished()
        let spin = Thread {
            Thread.current.threadPriority = 1.0
            let until = Date().addingTimeInterval(2.0)
            var acc = 0.0
            while Date() < until { acc += Double.random(in: 0...1) }
            _ = acc
            finished.set()
        }
        spin.start()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let after = try XCTUnwrap(ProcessCPU.totalSeconds())   // spinner still alive
        XCTAssertGreaterThan(after - before, 0.5,
                             "a live 1.2 s spin moved totalSeconds by under 0.5 s")
        let joined = await vigilWaitUntil("spin thread done", timeout: 5) { finished.get() }
        XCTAssertTrue(joined, "the spin thread never finished in 5 s of 2 s of work")
    }
}

/// Lock-guarded finish flag (async-safe polling, no semaphore.wait in
/// an async frame).
private final class SpinFinished: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func set() { lock.lock(); done = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return done }
}
