import Foundation
import VigilCore

// The StreamHub supervisor.
//
// One live session per `StreamKey` (device + device-reported stream id),
// N consumers fed by one `SampleFanOut`, refcounted start/stop,
// exponential-backoff reconnect, and the project's one hard credential rule
// enforced at the only place it can be: the hub checks the `LockoutGuard`
// BEFORE every connect that could carry a credential, and writes the
// rejection the moment a source reports one. A refused credential never
// goes out again — not on reconnect, not on a new consumer, not on a new
// start. This is parity with the CLI's `LockoutGuard` usage
// (`RTSPProbe.probeChannels`'s guard), not a second guard: the same actor,
// the same file, the same once-and-forever semantics.
//
// Ownership split: one task — the session loop — owns the live
// `StreamSource` (connect, iterate, close) and the backoff sleeps; the hub
// actor owns the key→session table and the consumer refcount. Nothing here
// takes a lock across an await: every await hops to exactly one owner.

// MARK: - Session bookkeeping

/// Mutable state of one live session, lock-guarded. The session loop and
/// the hub's stats path are its only callers, and neither holds the lock
/// across an await.
final class SessionState: @unchecked Sendable {
    private let lock = NSLock()
    /// Set while a source is open so the hub's stop paths can let go of the
    /// socket — a task-cancel alone must never be the only close, because
    /// a source that outlives its loop is a session on someone's camera
    /// with no owner.
    private var closeSource: (@Sendable () async -> Void)?

    private var connects = 0
    private var reconnects = 0
    private var samples = 0
    private var bytes: UInt64 = 0
    private var state: StreamState = .starting
    private var lastErrorReason: String?
    /// True once a teardown has been claimed, so the loop's own exit and
    /// the hub's stop paths do not fight over a second teardown.
    private var finishing = false

    /// Claims the teardown. False when someone already claimed it — the
    /// second caller must do nothing, not re-finish a fan-out a consumer
    /// is mid-`next()` on.
    func claimFinish() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finishing { return false }
        finishing = true
        return true
    }

    var sourceClosable: (@Sendable () async -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return closeSource }
        set { lock.lock(); closeSource = newValue; lock.unlock() }
    }

    /// One connect SUCCEEDED: counted as a connect, and only ever called
    /// from the no-throw connect path, so the counter keeps the one
    /// meaning — connects that reached the transport and opened.
    func recordConnect() {
        lock.lock(); connects += 1; state = .connected; lock.unlock()
    }

    func recordBackoff() {
        lock.lock(); reconnects += 1; state = .backingOff; lock.unlock()
    }

    func recordSample(_ sample: Sample) {
        lock.lock(); samples += 1; bytes += UInt64(sample.data.count); lock.unlock()
    }

    func noteError(_ reason: String) {
        lock.lock(); lastErrorReason = reason; lock.unlock()
    }

    func setState(_ next: StreamState) {
        lock.lock(); state = next; lock.unlock()
    }

    func snapshot(consumers: Int, key: StreamKey) -> StreamStats {
        lock.lock()
        defer { lock.unlock() }
        return StreamStats(key: key, state: state, consumers: consumers,
                           connects: connects, reconnects: reconnects,
                           samples: samples, bytes: bytes,
                           lastErrorReason: lastErrorReason)
    }
}

/// One live session: its key, its consumer fan-out, its loop task, its counters.
private final class StreamSession: @unchecked Sendable {
    let key: StreamKey
    let fanOut: SampleFanOut
    let state = SessionState()
    /// Written once at start, before anyone outside the hub can see the
    /// session; read by every stop path. Cancel is safe from anywhere.
    let task: Task<Void, Never>

    init(key: StreamKey, fanOut: SampleFanOut, task: Task<Void, Never>) {
        self.key = key
        self.fanOut = fanOut
        self.task = task
    }
}

// MARK: - The hub

/// Streams, supervised: one session per device+profile, shared consumers,
/// refcounted stop, backoff reconnect, guard-enforced credentials.
///
/// A process holds one hub per config, constructed with the same
/// `SecretStore` and `LockoutGuard` every other credential path uses — that
/// injection IS the lockout-parity wiring: a hub sharing the CLI's guard
/// file inherits every rejection the CLI learned, and writes its own for
/// the CLI to find.
public actor StreamHub {
    /// Builds the per-attempt source. Production: an
    /// `IPCamKitStreamSource`. Tests: a scripted fake. Passed to the
    /// session task by value — never captured through the hub — so no
    /// retain cycle keeps a hub alive behind its own sessions.
    public typealias SourceFactory = @Sendable () -> any StreamSource

    private let secrets: any SecretStore
    private let lockout: LockoutGuard
    private let makeSource: SourceFactory
    /// One sleep, injectable: production waits, tests run at zero and
    /// assert the SEQUENCE of requested delays — the schedule is proven
    /// against a recording scheduler, the curve against `StreamBackoff`.
    private let sleep: @Sendable (Double) async -> Void

    private var sessions: [StreamKey: StreamSession] = [:]

    public init(secrets: any SecretStore, lockout: LockoutGuard,
                makeSource: @escaping SourceFactory,
                sleep: (@Sendable (Double) async -> Void)? = nil) {
        self.secrets = secrets
        self.lockout = lockout
        self.makeSource = makeSource
        self.sleep = sleep ?? { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    // MARK: Public surface

    /// Attach a consumer to the live stream for `device` + `profile`.
    ///
    /// Returns once the first connect has SUCCEEDED (or throws): a
    /// "connected" handle is something the caller can trust, not an
    /// optimistic object that might still turn out to be a refused socket.
    /// A transient connect failure keeps this waiting while the hub
    /// retries on the backoff curve — a later success answers it, and a
    /// terminal trip (refusal, guard, `stopAll`) throws it. Reconnects
    /// after that first success are the hub's business and never surface
    /// here.
    ///
    /// Throws `DeviceError.credentialRejected` — the CLI's error, same as
    /// every HTTP path — when the guard already holds a rejection, BEFORE a
    /// source object exists. Throws `StreamError` for a missing
    /// credential, an unbuildable URL, or a first connect the device
    /// refused (already written to the guard by the time it throws).
    public func start(device: DeviceConfig, profile: StreamProfile) async throws
        -> StreamSubscription {
        let key = StreamKey(deviceId: device.id, streamId: profile.id)

        // The guard is asked BEFORE anything else: no source is built, no
        // password is read, no socket is considered, for a device the file
        // (or this process) already marked rejected.
        if await lockout.isRejected(device.id) {
            throw DeviceError.credentialRejected(deviceId: device.id)
        }
        guard let password = try secrets.password(for: device.id), !password.isEmpty else {
            // Nothing sent: NOT marked rejected. A missing secret is an
            // operator's Keychain write, never a device event.
            throw StreamError.missingCredential(deviceId: device.id)
        }
        let base: String
        do {
            base = try RTSPProbe.streamBase(for: device)
        } catch let error as RTSPProbeError {
            // Re-spelled as the stream error; `streamBase` already refused
            // anything that could name a wrong host, and never embeds a
            // credential in what it returns.
            if case .invalidConfig(_, let detail) = error {
                throw StreamError.invalidConfig(deviceId: device.id, detail: detail)
            }
            throw StreamError.invalidConfig(deviceId: device.id,
                                            detail: error.localizedDescription)
        }

        if let existing = sessions[key] {
            // Shared session: the whole point. Refcount grows; no new
            // source, no new socket, no new credential on the wire.
            let token = existing.fanOut.attach()
            return StreamSubscription(hub: self, key: key, fanOut: existing.fanOut,
                                      token: token)
        }

        // First consumer: spin up the loop, WAIT for its first connect to
        // answer — success returns the handle, a refusal throws it (and is
        // already on the guard by then).
        let settled = FirstConnectBox()
        let fanOut = SampleFanOut()
        let task = Task { [secrets, lockout, makeSource, sleep] in
            await StreamHub.runSession(key: key, base: base,
                                       username: device.username,
                                       password: password,
                                       streamId: profile.id,
                                       deviceID: device.id,
                                       lockout: lockout,
                                       makeSource: makeSource,
                                       sleep: sleep,
                                       hub: self,
                                       fanOut: fanOut,
                                       firstSettler: settled)
        }
        let session = StreamSession(key: key, fanOut: fanOut, task: task)
        sessions[key] = session
        let token = session.fanOut.attach()

        do {
            try await settled.wait()
        } catch {
            // First connect failed terminally: the loop has exited (or is
            // exiting) — claim the teardown, end every consumer stream,
            // let go of any socket, drop the table entry if it is ours.
            if session.state.claimFinish() {
                session.state.setState(.failed)
                session.fanOut.finish()
                session.task.cancel()
                if let close = session.state.sourceClosable {
                    Task { await close() }
                }
                await removeSessionIfOurs(key, state: session.state)
            }
            throw error
        }
        return StreamSubscription(hub: self, key: key, fanOut: session.fanOut,
                                  token: token)
    }

    /// Stop every session, now. Consumer streams end; sockets close; the
    /// hub stays usable (start re-dials on demand).
    public func stopAll() {
        let stopping = sessions.values
        sessions.removeAll()
        for session in stopping where session.state.claimFinish() {
            session.state.setState(.stopped)
            session.fanOut.finish()
            session.task.cancel()
            if let close = session.state.sourceClosable {
                Task { await close() }
            }
        }
    }

    /// One session's stats — state, consumers, connects, reconnects,
    /// samples. The card's "state + stats exposed through VigilStats":
    /// `StreamStats` is vigil's stats record for a stream, read live from
    /// the supervisor, never reconstructed from logs.
    public func stats(for key: StreamKey) -> StreamStats? {
        guard let session = sessions[key] else { return nil }
        return session.state.snapshot(consumers: session.fanOut.consumerCount,
                                      key: key)
    }

    /// Keys with a live-or-dying session table entry. Stopped sessions are
    /// absent; a failed one is present until its loop exits.
    public func activeKeys() -> [StreamKey] {
        sessions.keys.sorted { "\($0)" < "\($1)" }
    }

    // MARK: Consumer release (called by StreamSubscription / its iterator)

    /// Release one consumer. At zero, the session closes: fan-out
    /// finished, task cancelled, source closed — all three, every time.
    func release(_ key: StreamKey, token: ConsumerToken) {
        guard let session = sessions[key] else { return }
        session.fanOut.detach(token)
        if session.fanOut.consumerCount == 0, session.state.claimFinish() {
            sessions.removeValue(forKey: key)
            session.state.setState(.stopped)
            session.fanOut.finish()
            session.task.cancel()
            if let close = session.state.sourceClosable {
                Task { await close() }
            }
        }
    }

    /// The one hub hop the loop needs: this session's state object, if the
    /// entry is still ours (a stopAll may have replaced the table).
    func sessionState(for key: StreamKey) -> SessionState? {
        sessions[key]?.state
    }

    /// Drop our table entry if — and only if — it is still OURS. A
    /// session that exits late after a `stopAll` (or a stop-then-restart)
    /// must never evict the entry a newer session installed under the same
    /// key: identity here is the state object, not the key.
    func removeSessionIfOurs(_ key: StreamKey, state: SessionState) {
        if sessions[key]?.state === state {
            sessions.removeValue(forKey: key)
        }
    }

    // MARK: - The session loop

    /// One session's whole life, on one task. Touches hub-isolated state
    /// only through `sessionState(for:)`; everything else is local.
    private static func runSession(
        key: StreamKey, base: String, username: String, password: String,
        streamId: String, deviceID: String,
        lockout: LockoutGuard,
        makeSource: @escaping SourceFactory,
        sleep: @Sendable (Double) async -> Void,
        hub: StreamHub,
        fanOut: SampleFanOut,
        firstSettler settled: FirstConnectBox
    ) async {
        guard let state = await hub.sessionState(for: key) else { return }
        var attempt = 0
        var sawRefusal = false

        while !Task.isCancelled {
            // ---- guard gate: the one place the hard rule is enforced ----
            if await lockout.isRejected(deviceID) {
                // Rejected earlier by THIS hub, a sibling session, the CLI,
                // or a previous process's file. Either way the credential
                // is barred from the wire and no connect happens.
                //
                // If a connect already answered `start()` earlier, the
                // first-wins box makes `fail` a no-op and this is just the
                // session's end. If NOTHING has ever connected — the first
                // pass, or a transient-failure chain that never got a
                // connect — a waiting `start()` gets the honest answer.
                state.setState(.failed)
                state.noteError("guard holds a rejection for '\(deviceID)'")
                settled.fail(DeviceError.credentialRejected(deviceId: deviceID))
                break
            }

            // 1-based ordinal of the connect about to be made: the number
            // the backoff curve uses for the wait AFTER this attempt,
            // whether it succeeds (feed later dies) or fails at connect.
            attempt += 1

            // ---- fresh source per attempt; the previous one is closed ----
            let source = makeSource()
            let closed = MutexBox()
            let close: @Sendable () async -> Void = {
                // The source's own close is idempotent by contract; this
                // latch just keeps a racing hub-path + loop-path pair to
                // one call each.
                if closed.claim() { await source.close() }
            }
            state.sourceClosable = close

            do {
                try await source.connect(base: base, streamId: streamId,
                                         username: username, password: password)
            } catch StreamError.authRejected {
                // THE first — and only — refusal. Guard write FIRST: it is
                // the fact that matters; the consumer-facing error is a
                // consequence. If the guard FILE is broken, fail closed the
                // same way (nothing may send until a human repairs it).
                do {
                    try await lockout.markRejected(deviceID)
                } catch {
                    state.setState(.failed)
                    state.noteError("guard file unusable: \(error.localizedDescription)")
                    settled.fail(error)
                    break
                }
                state.setState(.failed)
                state.noteError("credential refused by '\(deviceID)'")
                settled.fail(StreamError.authRejected(deviceId: deviceID))
                await close()
                break
            } catch {
                // Not a refusal: the same address the hub has dialed before
                // is unreachable / reset / garbled. No guard write — a
                // refused route is NOT evidence against the credential
                // (the RTSPProbe rule: our incapacity is never a device
                // event). And NOTHING connected: `recordConnect` and
                // `succeedOnce` below mean "connected", so they must not
                // run — a success handle from this path would be exactly
                // the optimistic object `start()` promises it is not, and
                // a still-pending `start()` stays pending, answered only
                // by a later connect that truly opens. Backoff and retry,
                // for as long as anyone is watching — the guard gate at
                // the loop top covers the next attempt too.
                state.noteError(String(describing: error))
                await close()
                state.sourceClosable = nil
                if Task.isCancelled { break }
                state.recordBackoff()
                await sleep(StreamBackoff.seconds(attempt: attempt))
                continue
            }
            // Reached ONLY by a connect that did not throw:
            state.recordConnect()
            settled.succeedOnce()   // first successful connect answers start()

            // ---- feed phase: drive this attempt's iterator ----
            do {
                var iter = source.samples()
                while !Task.isCancelled {
                    guard let sample = try await iter.next() else { break }
                    state.recordSample(sample)
                    fanOut.yield(sample)
                }
            } catch is CancellationError {
                // fall through to the close/exit tail
            } catch StreamError.authRejected {
                // Mid-session refusal (a stale session whose credentials
                // stopped being accepted): same rule as connect — guard
                // FIRST, then stop. Never auto-retry a refused credential,
                // session to session or within one.
                sawRefusal = true
                do {
                    try await lockout.markRejected(deviceID)
                } catch {
                    state.noteError("guard file unusable: \(error.localizedDescription)")
                }
                state.setState(.failed)
                state.noteError("credential refused mid-session by '\(deviceID)'")
                await close()
                break
            } catch {
                state.noteError(String(describing: error))
            }
            await close()
            state.sourceClosable = nil

            if Task.isCancelled { break }
            // died on its own: backoff, then the loop re-checks the guard.
            state.recordBackoff()
            await sleep(StreamBackoff.seconds(attempt: attempt))
        }

        // ---- exit tail ----
        // The table entry goes only if it is still OURS (identity: the
        // state object). State reads `stopped` only when a stop path
        // cancelled us — that path already set it and claimed the finish;
        // a loop that fell out on its own has already recorded the truth
        // (`failed` after a refusal), and nothing else is invented here.
        await hub.removeSessionIfOurs(key, state: state)
        if !sawRefusal, Task.isCancelled {
            state.setState(.stopped)
        }
        if let close = state.sourceClosable {
            await close()   // an attempt still open at exit (cancel raced a connect)
        }
        // A loop that exits with the first connect never answered — a
        // `stopAll` or a guard trip DURING a transient-failure chain —
        // hands the waiting `start()` an error, not a forever-suspended
        // continuation. First-wins: after a real first success, or after
        // a terminal `fail` above, this changes nothing.
        settled.fail(StreamError.sourceDied(
            deviceId: deviceID,
            reason: "session ended before the first connect succeeded"))
    }
}

// MARK: - Consumer handle

/// One consumer's right to one session's samples.
///
/// The refcount unit: `start` returns one per consumer, `finish()` (or
/// releasing the last strong reference to its iterator) gives it back.
/// Deliberately a class — "did this consumer let go?" is identity, not
/// value equality, and the auto-stop threshold depends on the answer being
/// exactly once per consumer.
public final class StreamSubscription: @unchecked Sendable {
    private let hub: StreamHub
    private let key: StreamKey
    private let fanOut: SampleFanOut
    private let token: ConsumerToken
    /// One release, from whichever of `finish()`, iterator-cancel, or
    /// iterator-deinit arrives — the fan-out's own per-token idempotence
    /// is the second lock over the same fact.
    private let released = MutexBox()

    init(hub: StreamHub, key: StreamKey, fanOut: SampleFanOut, token: ConsumerToken) {
        self.hub = hub
        self.key = key
        self.fanOut = fanOut
        self.token = token
    }

    /// The sample stream. Call at most once per subscription (one
    /// sequential reader — the fan-out parks one waiter per consumer);
    /// a second call gets an iterator that ends immediately.
    public func samples() -> StreamConsumerIterator {
        StreamConsumerIterator(hub: hub, key: key,
                               fanOut: fanOut, token: token,
                               released: released)
    }

    /// Give this consumer's slot back NOW. Zero left -> the session stops.
    public func finish() async {
        guard released.claim() else { return }
        await hub.release(key, token: token)
    }
}

/// A consumer's iterator: `while let s = try await it.next()`. Ends on nil
/// when the session stops or the consumer gives back its slot; throwing
/// sources do NOT surface through here — a session's failures are the
/// hub's (stats, guard, backoff), and a consumer's contract is samples or
/// end-of-stream.
public struct StreamConsumerIterator: AsyncIteratorProtocol, @unchecked Sendable {
    private let hub: StreamHub
    private let key: StreamKey
    private let fanOut: SampleFanOut
    private let token: ConsumerToken
    private let released: MutexBox

    init(hub: StreamHub, key: StreamKey, fanOut: SampleFanOut,
         token: ConsumerToken, released: MutexBox) {
        self.hub = hub
        self.key = key
        self.fanOut = fanOut
        self.token = token
        self.released = released
    }

    public mutating func next() async -> Sample? {
        if Task.isCancelled {
            await releaseNow()
            return nil
        }
        let sample = await fanOut.next(for: token)
        if sample == nil { await releaseNow() }   // stream over: slot back
        return sample
    }

    private func releaseNow() async {
        guard released.claim() else { return }
        await hub.release(key, token: token)
    }
}

/// A claim-once latch: `true` for exactly the first caller. Protects the
/// release path, which has three honest callers (finish, cancel, end of
/// stream) and must run exactly once per consumer.
final class MutexBox: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}

// MARK: - First-connect handoff

/// One-shot "the first connect succeeded" signal from the loop to the
/// awaiting `start`. Resumable-at-most-once by the `OnceResume` discipline
/// (a resumed-twice continuation is a fatal error, and "start cancelled"
/// vs "connect answered" is exactly that race).
final class FirstConnectBox: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Error>?
    private var done: Result<Void, Error>?
    private var consumed = false

    func wait() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            lock.lock()
            if let done {
                lock.unlock()
                cont.resume(with: done)
            } else {
                waiter = cont
                lock.unlock()
            }
        }
    }

    func succeedOnce() { settle(.success(())) }
    func fail(_ error: Error) { settle(.failure(error)) }

    private func settle(_ result: Result<Void, Error>) {
        lock.lock()
        guard done == nil else { lock.unlock(); return }
        done = result
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(with: result)
    }
}
