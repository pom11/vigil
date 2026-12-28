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

    // 4. The raw sampler: a spinning thread must move totalSeconds,
    //    and move it by roughly the time it spun (1 s of a core is a
    //    loose band on shared hardware — a hang reads as nothing).
    func testRealSamplerMovesUnderLoad() async throws {
        let before = try XCTUnwrap(ProcessCPU.totalSeconds())
        let spin = Task.detached(priority: .userInitiated) { () -> Int in
            var acc = 0.0
            let until = Date().addingTimeInterval(1.0)
            while Date() < until { acc += Double.random(in: 0...1) }
            return Int(acc.rounded())   // keep the loop live
        }
        try await Task.sleep(nanoseconds: 1_400_000_000)
        let after = try XCTUnwrap(ProcessCPU.totalSeconds())
        _ = await spin.value
        XCTAssertGreaterThan(after - before, 0.5,
                             "a 1 s spin moved totalSeconds by under 0.5 s")
    }
}
