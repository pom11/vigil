import Foundation
import VigilCore
import XCTest
@testable import VigilMac

// Shared sheets for the tile tests: one fake streaming supervisor with an
// event log, one fake feed with a scripted sample queue, a controllable
// monotonic clock, and a decode-all consumer. Nothing here touches a
// socket, the Keychain, or a real clock budget.
//
// Locking: the repo's own pattern (VigilCore.MemorySecretStore) — an
// NSLock behind SYNC methods. `NSLock.lock()` is noasync-unavailable
// inside async frames, so every locked section is a plain func, and
// async methods compose by calling them. Never resumed under the lock.

/// Event-log-shaped state shared by the sheets.
final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []

    func note(_ event: String) {
        lock.lock(); events.append(event); lock.unlock()
    }

    var all: [String] {
        lock.lock(); defer { lock.unlock() }
        return events
    }
}

/// A feed with a scripted prefix: the queued samples drain, then `next()`
/// parks until the session ends or `finish()` forces it. `finish`
/// nil-resuming the parked continuations is how a real hub ends a
/// consumer stream.
final class FakeFeed: TileFeed, @unchecked Sendable {
    private typealias Cont = CheckedContinuation<TileSample?, Never>

    private let lock = NSLock()
    private var queued: [TileSample]
    private var finished = false
    private var parked: [Cont] = []

    init(samples: [TileSample]) { queued = samples }

    func next() async -> TileSample? {
        await withCheckedContinuation { (cont: Cont) in
            // nil answer means "parked"; any optional is a final answer.
            let early: TileSample?? = takeOrPark(cont)
            if let answer = early { cont.resume(returning: answer) }
        }
    }

    /// Sync body: the ONLY place this type touches the lock from a
    /// continuation's synchronous callback.
    private func takeOrPark(_ cont: Cont) -> TileSample?? {
        lock.lock()
        if finished {
            lock.unlock()
            return .some(nil)
        }
        if !queued.isEmpty {
            let sample = queued.removeFirst()
            lock.unlock()
            return .some(sample)
        }
        parked.append(cont)
        lock.unlock()
        return nil
    }

    func finish() async {
        let conts = claimParked()
        for cont in conts { cont.resume(returning: nil) }
    }

    private func claimParked() -> [Cont] {
        lock.lock()
        guard !finished else { lock.unlock(); return [] }
        finished = true
        let claim = parked
        parked.removeAll()
        lock.unlock()
        return claim
    }
}

/// The supervisor sheet. Scripts one `start` outcome per call and records
/// a single ordered event line for every interaction:
/// `start:N`, `sample-count`, `stop-all`.
final class FakeStreaming: TileStreaming, @unchecked Sendable {
    enum StartOutcome: @unchecked Sendable {
        case feed(any TileFeed)
        case error(any Error)
    }

    private let lock = NSLock()
    private var startScripts: [StartOutcome]
    private var startCount = 0
    private let log: EventLog

    init(outcomes: [StartOutcome], log: EventLog) {
        startScripts = outcomes
        self.log = log
    }

    var startAttempts: Int {
        lock.lock(); defer { lock.unlock() }
        return startCount
    }

    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed {
        let (index, outcome) = nextStart()
        log.note("start:\(index)")
        switch outcome {
        case .feed(let feed): return feed
        case .error(let error): throw error
        }
    }

    private func nextStart() -> (Int, StartOutcome) {
        lock.lock()
        let index = startCount
        startCount += 1
        let outcome = startScripts.indices.contains(index)
            ? startScripts[index]
            : startScripts.last ?? .error(TileWiringError(sentence: "script exhausted"))
        lock.unlock()
        return (index, outcome)
    }

    func sampleCount(key: TileStreamKey) async -> Int? {
        log.note("sample-count")
        return 0
    }

    func stopAll() async {
        log.note("stop-all")
    }
}

/// Advanceable monotonic clock: the 8 s watchdog becomes a millisecond
/// affair the moment the test decides time has passed.
final class FakeMonotonic: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 1_000

    func advance(_ seconds: TimeInterval) {
        lock.lock(); now += seconds; lock.unlock()
    }

    func get() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return now
    }
}

enum TestSamples {
    static func make(_ count: Int) -> [TileSample] {
        (0..<count).map { i in
            TileSample(codec: "h264", data: Data([UInt8(i)]),
                       timestamp: Double(i), isKeyframe: i == 0)
        }
    }
}

/// Decodes everything it is handed (the decode path itself is 2.2's
/// tested surface — the tile only needs honest outcomes).
struct DecodeAllConsumer: FrameConsumer {
    func consume(_ sample: TileSample) -> FrameOutcome { .decoded }
    func close() {}
}

// MARK: - Driving helpers

/// Poll a condition from the main actor. Short-lived states are asserted
/// via `chipHistory` (an ordering log does not expire); this is for
/// states that STICK once reached.
@MainActor
func vigilWaitUntil(
    _ comment: String,
    timeout: TimeInterval = 5.0,
    interval: TimeInterval = 0.01,
    condition: () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
    }
    return false
}

func testDevice() -> DeviceConfig {
    DeviceConfig(id: "cam-1", vendor: .hikvision,
                 // TEST-NET, the repo's committed-example rule.
                 host: "192.0.2.10", httpPort: nil, rtspPort: 554,
                 tls: false, username: "ops", tlsPin: nil, name: nil,
                 maxChannels: 1)
}

func testProfile() -> StreamProfile {
    StreamProfile(id: "102", role: .sub, codec: "h264", width: 640, height: 360, fps: 15)
}

/// The `wait` the model gets under test: a real sleep, just short —
/// injectable on purpose so no test ever waits out production 1s/2s/8s.
func fastWait() -> @Sendable (TimeInterval) async -> Void {
    { _ in try? await Task.sleep(nanoseconds: 2_000_000) }
}
