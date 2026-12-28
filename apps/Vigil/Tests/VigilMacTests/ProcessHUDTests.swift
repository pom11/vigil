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
    //    nothing). Dedicated Thread, Task.detached chosen against:
    //    the probe showed a Thread hits the band every run, and this
    //    is exactly the measurement that caught rusage lying.
    func testRealSamplerMovesUnderLoad() async throws {
        let before = try XCTUnwrap(ProcessCPU.totalSeconds())
        let spin = SpinThread()
        spin.start()
        try await Task.sleep(nanoseconds: 1_400_000_000)
        let after = try XCTUnwrap(ProcessCPU.totalSeconds())
        spin.join()
        XCTAssertGreaterThan(after - before, 0.5,
                             "a 1 s spin moved totalSeconds by under 0.5 s")
    }
}

/// One second of pure user time on a dedicated thread.
private final class SpinThread: Thread, @unchecked Sendable {
    override func main() {
        threadPriority = 1.0
        let until = Date().addingTimeInterval(1.0)
        var acc = 0.0
        while Date() < until { acc += Double.random(in: 0...1) }
        _ = acc
    }
}
