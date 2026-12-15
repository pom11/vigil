import Foundation
import XCTest
@testable import VigilStream
import VigilCore
import VigilTestKit

/// The card's local source: a scripted "device" with a session counter, an
/// authorization-send counter, and a drop the script throws itself.
///
/// Same precedent as `RejectingRTSPServer` (RTSPAuthRejectTests): the
/// numbers the acceptance criteria are measured against ("ONE session",
/// "never re-sent") must come from the thing that would open the socket and
/// would send the credential. No threads, no timers inside the fake — the
/// hub's backoff sleep is RECORDED, not slept, via the injected scheduler.
final class FakeRTSP: StreamSource, @unchecked Sendable {
    enum FakeEvent: Sendable {
        case sample(Int)
        case drop        // transient transport death — explicitly NOT a refusal
        case connectFail // transient connect failure (refused route, reset) — NOT a refusal
        case hold        // stays "open" until the session task is cancelled
    }

    /// What this attempt's connect does, read off the script run for it.
    enum ConnectVerdict: Sendable {
        case ok
        case refuse      // credential refused: the authRejected path
        case transient   // FakeConnectFail: the backoff-and-retry path
    }

    /// One connect reached the transport, counted per attempt. With a
    /// refusal scripted, each open is also a credential-bearing send.
    struct Counts: Sendable, Equatable {
        var opens = 0
        var closes = 0
        var credentialSends = 0
    }

    private let lock = NSLock()
    private var _counts = Counts()
    private var attempt = 0
    private let refuse: Bool
    /// Samples per attempt; a `.drop` kills the attempt it appears in.
    private let script: [FakeEvent]

    var counts: Counts { lock.lock(); defer { lock.unlock() }; return _counts }

    init(refuse: Bool = false, script: [FakeEvent] = [.sample(1), .drop, .sample(2)]) {
        self.refuse = refuse
        self.script = script
    }

    func connect(base _: String, streamId _: String, username _: String,
                 password _: String) async throws {
        let verdict = arrive()   // sync: NSLock never held across an await
        switch verdict {
        case .ok: break
        case .refuse: throw StreamError.authRejected(deviceId: "nvr-fake")
        case .transient: throw FakeConnectFail()
        }
    }

    /// One connect arrived: count it (and the credential it carries),
    /// report this attempt's scripted verdict.
    private func arrive() -> ConnectVerdict {
        lock.lock()
        defer { lock.unlock() }
        attempt += 1
        // The password arrives as an argument and "leaves" here — this is
        // the counter "never re-send" is measured against.
        _counts.opens += 1
        _counts.credentialSends += 1
        if refuse { return .refuse }
        let run = attemptScript(attempt: attempt)
        if run.contains(where: { if case .connectFail = $0 { return true }; return false }) {
            return .transient
        }
        return .ok
    }

    func samples() -> ErasedSampleIterator {
        lock.lock()
        let n = attempt
        lock.unlock()
        return eraseSamples(Scripted(events: attemptScript(attempt: n)))
    }

    /// The flat script split into per-attempt runs: `.drop` and
    /// `.connectFail` each END the run they appear in (both kill their
    /// attempt — the drop in the feed phase, the connectFail at connect).
    /// Once the script is spent the LAST run repeats, so "fails forever"
    /// needs one event, not a thousand.
    private func attemptScript(attempt: Int) -> [FakeEvent] {
        var runs: [[FakeEvent]] = [[]]
        for event in script {
            runs[runs.count - 1].append(event)
            if case .drop = event { runs.append([]) }
            if case .connectFail = event { runs.append([]) }
        }
        // The final split event opens a run the script never fills: drop
        // that empty tail, or "repeat the last run" would repeat NOTHING
        // — a silent connect-ok/empty-feed loop, not the scripted fate.
        if let last = runs.last, last.isEmpty, runs.count > 1 { runs.removeLast() }
        return runs[min(attempt, runs.count) - 1]
    }

    struct Scripted: AsyncIteratorProtocol {
        var events: [FakeEvent]
        mutating func next() async throws -> Sample? {
            guard !events.isEmpty else { return nil }
            switch events.removeFirst() {
            case .sample(let n):
                return Sample(codec: "h264", data: Data([UInt8(n)]),
                              timestamp: Double(n), isKeyframe: n == 1)
            case .drop:
                throw FakeDrop()
            case .connectFail:
                // Defensive: a fixed hub never iterates a failed attempt.
                throw FakeConnectFail()
            case .hold:
                // "open forever", cancellation-aware: the session task's
                // cancel is the only thing that ends this attempt.
                try await Task.sleep(nanoseconds: 3_600_000_000_000)
                return nil
            }
        }
    }

    struct FakeDrop: Error {}

    /// A plain, non-refusal connect error: the class of failure the hub
    /// must back off on and NEVER answer `start()` with.
    struct FakeConnectFail: Error {}

    func close() async {
        bumpClose()
    }

    private func bumpClose() {
        lock.lock(); _counts.closes += 1; lock.unlock()
    }
}

/// StreamHub v1 — the card's acceptance criteria, on the FakeRTSP source
/// only. No real devices, no sockets, no slept timers.
final class StreamHubTests: XCTestCase {
    private var device: DeviceConfig {
        DeviceConfig(id: "nvr-fake", vendor: .hikvision, host: "127.0.0.1",
                     rtspPort: 554, username: "admin")
    }
    private var profile: StreamProfile {
        StreamProfile(id: "101", role: .main, codec: "h264",
                      width: 1920, height: 1080, fps: 30)
    }
    private var key: StreamKey { StreamKey(deviceId: "nvr-fake", streamId: "101") }

    private func makeHub(_ fake: FakeRTSP, sleep recorder: RecordingSleep? = nil)
        -> (StreamHub, LockoutGuard) {
        let secrets = MemorySecretStore()
        try? secrets.setPassword("test-secret", for: "nvr-fake")
        // REQUIRED: LockoutGuard.scratch(), never the default path.
        let guardFile = LockoutGuard.scratch()
        let hub = StreamHub(secrets: secrets, lockout: guardFile,
                            makeSource: { fake }, sleep: recorder?.sleep)
        return (hub, guardFile)
    }

    /// Poll to "no record for this key" — the table entry is removed on
    /// the loop's exit path, so a stop's completion is observed, not assumed.
    private func waitUntilStatsGone(_ hub: StreamHub, _ key: StreamKey) async -> Bool {
        for _ in 0..<100 {
            if await hub.stats(for: key) == nil { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return false
    }

    /// Poll to "a retrying, never-connected session is on the table".
    /// Unlike `waitStats` this TOLERATES a missing record: a session
    /// launched from a still-scheduled task has not arrived yet, and
    /// "not there this instant" is not the failure this poll means.
    private func waitRetrying(_ hub: StreamHub, _ key: StreamKey) async -> StreamStats? {
        for _ in 0..<200 {
            if let s = await hub.stats(for: key),
               s.reconnects >= 1, s.state == .backingOff, s.connects == 0 {
                return s
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// Poll the supervisor's own record until a condition holds (bounded),
    /// then hand back the last read — so every assertion is made on one
    /// coherent snapshot, never three reads of a moving session.
    private func waitStats(_ hub: StreamHub, _ key: StreamKey,
                           _ ok: @Sendable (StreamStats) -> Bool) async -> StreamStats? {
        var last: StreamStats?
        for _ in 0..<100 {
            guard let s = await hub.stats(for: key) else { return nil }
            last = s
            if ok(s) { return s }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return last
    }

    /// AC 1 — two consumers of the same device+profile share ONE session:
    /// exactly one connect reached the transport, and the session's one
    /// sample reaches both parked consumers (the fan-out's own delivery
    /// proof is SampleFanOutTests; here the count is the card's).
    func testTwoConsumersShareOneSession() async throws {
        let fake = FakeRTSP(script: [.sample(9), .hold])
        let recorder = RecordingSleep()
        let (hub, _) = makeHub(fake, sleep: recorder)

        // Sequential starts: both serialize on the hub actor, and the
        // second MUST find the table entry — a concurrent pair would race
        // the FirstConnectBox handoff, which is a different fact to prove.
        let subA = try await hub.start(device: device, profile: profile)
        let subB = try await hub.start(device: device, profile: profile)

        XCTAssertEqual(fake.counts.opens, 1, "two consumers, one session — one connect")
        let stats = await waitStats(hub, key) { $0.samples >= 1 }
        guard let stats else { return XCTFail("session missing from the table") }
        XCTAssertEqual(stats.consumers, 2)
        XCTAssertEqual(stats.state, .connected)
        XCTAssertEqual(stats.connects, 1, "one session for two consumers — the card's clause")
        XCTAssertEqual(stats.samples, 1,
                       "the attempt's one sample was forwarded to the fan-out "
                       + "(delivery to N parked consumers is SampleFanOutTests' proof)")
        XCTAssertTrue(recorder.delays.isEmpty, "nothing died; nothing backs off")
        await subA.finish()
        await subB.finish()
    }

    /// AC 2 — a simulated drop reconnects: attempt 1 serves a sample then
    /// dies; the hub re-dials (connects >= 2), reports it through
    /// StreamStats, and the wait it asked for is the curve's first step —
    /// recorded, never slept.
    func testReconnectSurvivesSimulatedDrop() async throws {
        let fake = FakeRTSP(script: [.sample(1), .sample(2), .drop, .sample(3)])
        let recorder = RecordingSleep()
        let (hub, _) = makeHub(fake, sleep: recorder)

        let sub = try await hub.start(device: device, profile: profile)
        // Wait for the supervisor to re-dial after the scripted drop; the
        // observable is the hub's counters, not per-sample timing.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let s = await hub.stats(for: key), s.connects >= 2, !recorder.delays.isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        guard let stats = await hub.stats(for: key) else {
            return XCTFail("the session vanished from the table")
        }
        XCTAssertGreaterThanOrEqual(stats.connects, 2,
                                    "a second connect after the drop: reconnect happened")
        XCTAssertGreaterThanOrEqual(stats.reconnects, 1)
        XCTAssertFalse([.failed, .stopped].contains(stats.state),
                       "a drop is survivable, not terminal — got \(stats.state.rawValue)")
        XCTAssertTrue(recorder.delays.allSatisfy { $0 > 0 },
                      "backoff is never zero: \(recorder.delays)")
        XCTAssertEqual(recorder.delays.first ?? -1, StreamBackoff.seconds(attempt: 1),
                       "the first wait asked for is the curve's first step")
        await sub.finish()
    }

    /// AC 3 — stop at zero consumers closes the socket, and a later start
    /// re-dials a fresh session.
    func testStopAtZeroConsumersClosesSocket() async throws {
        // `.hold` keeps attempt 1 open: any close counted here can only
        // come from a stop path, never from the script ending on its own.
        let fake = FakeRTSP(script: [.hold])
        let (hub, _) = makeHub(fake)

        let a = try await hub.start(device: device, profile: profile)
        let b = try await hub.start(device: device, profile: profile)
        XCTAssertEqual(fake.counts.opens, 1)

        await a.finish()
        XCTAssertEqual(fake.counts.closes, 0, "one consumer left: the session stays")

        await b.finish()
        // close runs on the loop's exit path (a Task): give it a beat.
        var closed = false
        for _ in 0..<50 {
            if fake.counts.closes >= 1 { closed = true; break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(closed, "stop-all: the socket is let go")
        let gone = await waitUntilStatsGone(hub, key)
        XCTAssertTrue(gone, "and the session is gone from the table")

        let c = try await hub.start(device: device, profile: profile)
        XCTAssertEqual(fake.counts.opens, 2, "a new consumer re-dials a fresh session")
        await c.finish()
    }

    /// AC 4 — a refused credential is NEVER re-sent: one connect carried
    /// it once, the guard holds the rejection, and a second start refuses
    /// BEFORE the transport — opens and credentialSends do not move, and
    /// not one backoff is even asked for.
    func testRefusedCredentialIsNeverResent() async throws {
        let fake = FakeRTSP(refuse: true)
        let recorder = RecordingSleep()
        let (hub, guardFile) = makeHub(fake, sleep: recorder)

        do {
            _ = try await hub.start(device: device, profile: profile)
            XCTFail("a refused credential must fail the start")
        } catch let error as StreamError {
            XCTAssertEqual(error, .authRejected(deviceId: "nvr-fake"))
        }
        XCTAssertEqual(fake.counts.opens, 1, "exactly one connect reached the fake")
        XCTAssertEqual(fake.counts.credentialSends, 1,
                       "and it carried the credential exactly once")
        let rejected = await guardFile.isRejected("nvr-fake")
        XCTAssertTrue(rejected, "written to the guard BEFORE the error reached us")

        do {
            _ = try await hub.start(device: device, profile: profile)
            XCTFail("the guard must refuse the second start too")
        } catch let error as DeviceError {
            XCTAssertEqual(error, .credentialRejected(deviceId: "nvr-fake"),
                           "the CLI's own error, from the same guard")
        }
        XCTAssertEqual(fake.counts.opens, 1, "NEVER re-sent: zero new connects")
        XCTAssertEqual(fake.counts.credentialSends, 1,
                       "zero new credential-bearing sends")
        XCTAssertTrue(recorder.delays.isEmpty,
                      "and no reconnect was even attempted for a refusal")
    }

    /// A missing secret refuses before anything is built, and marks nothing
    /// rejected — the CLI's rule, held by the supervisor too.
    func testMissingCredentialRefusesAndMarksNothing() async throws {
        let fake = FakeRTSP()
        let secrets = MemorySecretStore()
        let guardFile = LockoutGuard.scratch()
        let hub = StreamHub(secrets: secrets, lockout: guardFile, makeSource: { fake })

        do {
            _ = try await hub.start(device: device, profile: profile)
            XCTFail("no password stored: must refuse")
        } catch let error as StreamError {
            XCTAssertEqual(error, .missingCredential(deviceId: "nvr-fake"))
        }
        XCTAssertEqual(fake.counts.opens, 0, "refused before the source")
        let rejected = await guardFile.isRejected("nvr-fake")
        XCTAssertFalse(rejected, "nothing was sent — nothing is evidence")
    }

    /// An unbuildable URL refuses before the source — the RTSPProbe
    /// compose-and-read-back rule, inherited for free by reusing
    /// `RTSPProbe.streamBase`.
    func testInvalidConfigRefusesBeforeSource() async throws {
        let fake = FakeRTSP()
        let secrets = MemorySecretStore()
        try? secrets.setPassword("test-secret", for: "nvr-bad")
        let hub = StreamHub(secrets: secrets, lockout: LockoutGuard.scratch(),
                            makeSource: { fake })
        let bad = DeviceConfig(id: "nvr-bad", vendor: .hikvision,
                               host: "not a host", username: "admin")
        do {
            _ = try await hub.start(device: bad,
                                    profile: StreamProfile(id: "101", role: .main,
                                                           codec: "h264", width: 1,
                                                           height: 1, fps: 1))
            XCTFail("a host that cannot be a host must refuse")
        } catch let error as StreamError {
            guard case .invalidConfig = error else {
                return XCTFail("expected invalidConfig, got \(error)")
            }
        }
        XCTAssertEqual(fake.counts.opens, 0)
    }

    /// The fall-through defect, pinned: a transient, non-refusal first
    /// connect failure (refused route, reset) must NOT answer `start()`.
    /// The old generic connect-catch recorded the error and fell through
    /// to `recordConnect()` + `settled.succeedOnce()`, handing out a
    /// success handle, a counted connect, and a `.connected` flash for a
    /// session that never connected.
    func testTransientFirstConnectNeverAnswersStart() async throws {
        // One `.connectFail` and the last run repeats: every dial fails,
        // all of it at zero slept time (the injected scheduler records).
        let fake = FakeRTSP(script: [.connectFail])
        let recorder = RecordingSleep()
        let (hub, guardFile) = makeHub(fake, sleep: recorder)

        // start() must stay PENDING: not a success (never connected), not
        // a throw (nothing terminal has happened — the hub is still dialing).
        let dev = device, prof = profile
        let answered = AnswerFlag()
        let started = Task {
            defer { answered.up() }
            _ = try? await hub.start(device: dev, profile: prof)
        }

        // The supervisor must be visibly retrying, and its counters must
        // tell the truth while it is.
        guard let stats = await waitRetrying(hub, key) else {
            started.cancel(); await hub.stopAll()
            return XCTFail("no retrying, never-connected session ever appeared on the table")
        }
        XCTAssertEqual(stats.connects, 0, "failed dials are not connects")

        // Margin for a fall-through bug: a false answer would have landed
        // on the very first retry — microseconds after the first recorded
        // backoff, long before this poll.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(answered.value, "a never-connected session must not answer start()")

        let rejected = await guardFile.isRejected("nvr-fake")
        XCTAssertFalse(rejected, "a refused route is our incapacity, never a credential event")
        let delays = recorder.delays
        XCTAssertFalse(delays.isEmpty)
        XCTAssertTrue(delays.allSatisfy { $0 > 0 }, "backoff is never zero: \(delays)")
        XCTAssertEqual(delays.first ?? -1, StreamBackoff.seconds(attempt: 1),
                       "the FIRST wait a failed dial asks for is the curve's first step")

        started.cancel()
        await hub.stopAll()
        // The started task parks on FirstConnectBox.wait by contract (only
        // a first success or a terminal failure resumes it); cancelling the
        // caller cannot answer it, so it is intentionally left suspended.
    }

    /// The fixed loop's other half: transient dial 1, success on dial 2 —
    /// and `start()`, still pending through the retry, is answered by the
    /// success ALONE. `connects` stays 1 (the one connect that reached the
    /// device), the failed dial shows as a reconnect, and its source was
    /// let go before the re-dial.
    func testSecondDialSuccessAnswersStillPendingStart() async throws {
        let fake = FakeRTSP(script: [.connectFail, .sample(5), .hold])
        let recorder = RecordingSleep()
        let (hub, _) = makeHub(fake, sleep: recorder)

        // Returning AT ALL is the assertion: it could only come from the
        // SECOND connect, the first having failed transiently.
        let sub = try await hub.start(device: device, profile: profile)

        // Everything below is deterministic at this point: the loop is
        // parked in `.hold`, so no counter can move under the assertions.
        XCTAssertEqual(recorder.delays, [StreamBackoff.seconds(attempt: 1)],
                       "exactly one backoff — the first-dial retry — and start() "
                       + "only returned after the second connect succeeded")
        XCTAssertEqual(fake.counts.closes, 1,
                       "the failed dial's source was closed before the re-dial")

        let stats = await waitStats(hub, key) { $0.samples >= 1 }
        guard let stats else { return XCTFail("session missing from the table") }
        XCTAssertEqual(stats.connects, 1, "connects counts the one connect that SUCCEEDED")
        XCTAssertEqual(stats.reconnects, 1, "the failed dial is a reconnect, not a connect")
        XCTAssertEqual(stats.samples, 1)
        XCTAssertEqual(stats.state, .connected)
        XCTAssertEqual(fake.counts.opens, 2, "two dials reached the transport")
        await sub.finish()
    }

    /// Lockout-parity through the fix: if the guard gains a rejection
    /// while `start()` is still pending behind transient failures, the
    /// guard gate answers it — the CLI's own error, not a success, not a
    /// hang. (The predicate here is `!connected`, not `attempt == 0`:
    /// failed dials advance `attempt`.)
    func testGuardRejectionWhileStartPendingAnswersIt() async throws {
        let fake = FakeRTSP(script: [.connectFail])
        let (hub, guardFile) = makeHub(fake, sleep: RecordingSleep())

        let dev = device, prof = profile
        let answered = AnswerFlag()
        let started = Task { () -> StartOutcome in
            defer { answered.up() }
            do {
                _ = try await hub.start(device: dev, profile: prof)
                return .connected
            } catch let error as DeviceError {
                return .refused(error)
            } catch {
                return .other(String(describing: error))
            }
        }

        guard await waitRetrying(hub, key) != nil else {
            started.cancel(); await hub.stopAll()
            return XCTFail("expected a retrying, never-connected session")
        }
        // A sibling actor (the CLI, another session) marks the device
        // rejected. The next guard pass must end this session with the
        // CLI's error on the still-pending start().
        try await guardFile.markRejected("nvr-fake")

        var answeredIt = false
        for _ in 0..<100 {
            if answered.value { answeredIt = true; break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard answeredIt else {
            started.cancel(); await hub.stopAll()
            return XCTFail("the guard gate must answer a pending start()")
        }
        let outcome = await started.value   // completed: value returns at once
        guard case .refused(let deviceError) = outcome else {
            return XCTFail("expected DeviceError.credentialRejected, got \(String(describing: outcome))")
        }
        XCTAssertEqual(deviceError, .credentialRejected(deviceId: "nvr-fake"),
                       "the CLI's own error, from the same guard")
        await hub.stopAll()
    }
}

/// Did a launched `start()` task answer? Set by the task body itself —
/// `Task` has no `isCompleted` readable on this SDK, and a task parked on
/// a never-resumed continuation never "completes" on its own.
final class AnswerFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var _set = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return _set }
    func up() { lock.lock(); _set = true; lock.unlock() }
}

/// Outcome of one `hub.start(...)` attempt, Sendable for the task that runs it.
enum StartOutcome: Sendable {
    case connected
    case refused(DeviceError)
    case other(String)
}

/// The injected scheduler: records every requested delay instead of
/// waiting. The curve is pinned by StreamBackoffTests; the SCHEDULED
/// sequence is pinned here, without a clock.
final class RecordingSleep: @unchecked Sendable {
    private let lock = NSLock()
    private var _delays: [Double] = []

    func sleep(seconds: Double) async {
        record(seconds)
    }

    private func record(_ seconds: Double) {
        lock.lock(); _delays.append(seconds); lock.unlock()
    }

    var delays: [Double] {
        lock.lock(); defer { lock.unlock() }
        return _delays
    }
}
