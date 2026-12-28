import Foundation
import Observation
import VigilCore

// The live tile's whole state machine, with no Metal and no SwiftUI in it.
//
// What this file owns (card 2.4): the chip (connecting / live /
// reconnecting / stale / locked, plus the designed not-imported and
// decode-blocked states), the 8 s monotonic watchdog with its
// stats-ack-then-kill-then-re-arm path, and the lockout end condition.
//
// What it deliberately does NOT own: the connect loop, the backoff curve,
// the credential's trip to the wire. Those are `StreamHub`'s (1.1
// semantics); this type reaches the hub only through `TileStreaming`, and
// the only app-side retry it issues is a re-`start` after a session ENDED
// — which a guarded device answers with `credentialRejected` BEFORE any
// connect, so a locked device provably sees no further dial (the
// lockout-parity test pins exactly that, twice: inside the loop, and at
// `begin()` itself).

/// The tile chip. The five streaming words are the card's; the designed
/// states are the surfaces where the honest answer is not a streaming
/// word at all (2.0b rule: absence is a state, never an error string
/// pretending to be one). Payloads are complete sentences the caller
/// chose; they are shown verbatim and carry no secret.
enum TileChip: Equatable {
    /// No app-Keychain item — the import flow's entry, shown, not errored.
    case notImported
    /// A connect (or re-arm dial) is in flight.
    case connecting
    /// A sample has been consumed as decoded — the only path to this word.
    case live
    /// The session ended and a re-arm is scheduled/in flight.
    case reconnecting
    /// The 8 s watchdog tripped: a connected session stopped answering.
    /// Transient by construction — the same path re-arms.
    case stale
    /// The guard holds a rejection. No further dial is issued, ever, from
    /// this tile (`LockoutGuard` is the one memory; `unlock` clears it).
    case locked
    /// A blocker the operator can read but not retry. Carries why.
    case blocked(String)

    /// The on-screen word. Streaming chips stay lower-case single words,
    /// the exact card vocabulary; payload states render their sentence.
    var label: String {
        switch self {
        case .notImported: return "not imported yet"
        case .connecting: return "connecting"
        case .live: return "live"
        case .reconnecting: return "reconnecting"
        case .stale: return "stale"
        case .locked: return "locked"
        case .blocked(let sentence): return sentence
        }
    }
}

// MARK: - The hub seam

/// One consumer's handle on one live session — what `StreamSubscription`
/// and its iterator already are, named for what the tile uses.
protocol TileFeed: Sendable {
    /// Next sample, nil when the session ended or this consumer let go.
    func next() async -> TileSample?
    /// Give the slot back NOW. Idempotent; forces `next()` to end.
    func finish() async
}

/// Everything the tile asks of the supervisor, no more. `HubTileStreaming`
/// forwards exactly to `StreamHub`'s public surface (start / stats /
/// stopAll), so production adds no logic and tests substitute a sheet.
protocol TileStreaming: Sendable {
    /// Attach (or share) the session for this device+profile. Throws what
    /// the hub throws — `DeviceError.credentialRejected` when the guard
    /// refuses BEFORE a connect, `StreamError` for the hub's own reasons.
    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed
    /// The session's forwarded-sample count, nil when it no longer exists.
    /// The stale path's ack: read it, THEN kill, so the re-arm follows a
    /// recorded truth about what the last session did.
    func sampleCount(key: TileStreamKey) async -> Int?
    /// Release everything this tile holds. Stop path + app teardown.
    func stopAll() async
}

/// Where one session's samples go. `consume` is synchronous-by-contract
/// (the pump calls it in order, from one task); the outcome says what the
/// tile may claim.
protocol FrameConsumer: Sendable {
    /// Decode (or deliberately drop) one sample.
    mutating func consume(_ sample: TileSample) -> FrameOutcome
    /// Done with samples, forever. Idempotent.
    mutating func close()
}

enum FrameOutcome: Equatable {
    /// A decompressed buffer backs the tile — `live` is earned.
    case decoded
    /// Legally skipped (pre-keyframe, empty AU); says nothing about health.
    case skipped
    /// Decompression cannot run at all — terminal for this tile, with the
    /// visible reason a human has to change the build.
    case blocked(String)
}

// MARK: - View-model internals

/// The single shared fact between the feed task and the watchdog: when
/// the last sample arrived, monotonic. Lock-guarded, never held across
/// an await.
final class LastSampleAt: @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval

    init(_ start: TimeInterval) { last = start }

    func touch(_ now: TimeInterval) {
        lock.lock(); last = now; lock.unlock()
    }

    func age(now: TimeInterval) -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return now - last
    }
}

// MARK: - The view model

/// One device, one tile, one supervised session.
///
/// Drive rules (each pinned by a test):
///   * `begin()` refuses without `credentials.canWatch` — the write-first
///     law made mechanical: no saved item, no path to a connect call.
///   * `credentialRejected`/`authRejected` -> `.locked`, loop ends, and
///     NO further `start` happens for the lifetime of this tile.
///   * 8 s without samples -> `.stale`: `sampleCount` (ack) ->
///     `feed.finish()` (forced kill) -> re-arm (a fresh `start`, a NEW
///     session — the card's kill + re-arm, in that order).
///   * first `.decoded` -> `.live`, and only that.
@MainActor
@Observable
final class TileViewModel {
    /// The 8 s the card names. One constant, one place.
    nonisolated static let staleAfter: TimeInterval = 8.0
    /// App-level re-attempt cadence after a TERMINAL start() (#37 made a
    /// failed first connect terminal). This is not a fork of
    /// `StreamBackoff` — the hub owns the in-session curve; a terminal
    /// start has no curve left, and a fixed modest wait is the smallest
    /// thing that is not a hot loop.
    nonisolated static let retryAfter: TimeInterval = 2.0
    /// Watchdog poll — one check per second of an 8 s budget.
    nonisolated static let watchdogWindow: TimeInterval = 1.0

    private(set) var chip: TileChip = .notImported
    /// Every chip transition, in order, never reset. Tests assert
    /// sequences of states rather than racing a single field: a stale
    /// window is short-lived by design, an ordering log is not.
    private(set) var chipHistory: [TileChip] = [.notImported]

    /// The single write point for `chip` — an assignment that skips it is
    /// invisible to `chipHistory`, and the tests would then be racing.
    private func setChip(_ next: TileChip) {
        chip = next
        chipHistory.append(next)
    }
    /// Samples that reported `.decoded` — the number behind `live`.
    private(set) var decodedCount = 0
    /// Re-arm count since `begin()`, so a flapping tile reads as flapping.
    private(set) var rearms = 0

    let device: DeviceConfig
    /// The probe's answer for this Watch, once resolved: the profile the
    /// dials use and the parameter sets the decoder is described from.
    /// 2.4c law: it comes from the probe, never from a placeholder.
    private(set) var plan: TilePlan?
    /// The one decoded frame this tile's surface may draw. Owned here
    /// because one tile is one mailbox: the pump writes it, the
    /// presenter reads it, nothing else gets a handle.
    let frames = DecodedFrameRelay()
    let credentials: CredentialImportModel

    private let streaming: any TileStreaming
    private let plans: any TilePlanProviding
    private let makeConsumer: @Sendable (TilePlan, DecodedFrameRelay) -> any FrameConsumer
    private let monotonic: @Sendable () -> TimeInterval
    private let wait: @Sendable (TimeInterval) async -> Void

    private var loopTask: Task<Void, Never>?
    private var activeFeed: (any TileFeed)?
    /// `begin()`/`end()` bump it; a running loop stops at the next check.
    /// This is how `end()` reaches a loop parked inside an actor hop.
    private var generation = 0

    init(device: DeviceConfig,
         credentials: CredentialImportModel,
         plans: any TilePlanProviding,
         streaming: any TileStreaming,
         makeConsumer: @escaping @Sendable (TilePlan, DecodedFrameRelay) -> any FrameConsumer,
         monotonic: (@Sendable () -> TimeInterval)? = nil,
         wait: (@Sendable (TimeInterval) async -> Void)? = nil) {
        self.device = device
        self.credentials = credentials
        self.plans = plans
        self.streaming = streaming
        self.makeConsumer = makeConsumer
        self.monotonic = monotonic ?? TileViewModel.uptimeSeconds
        self.wait = wait ?? { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        refreshCredentials()
    }

    /// Mach uptime: strictly monotonic, immune to wall-clock edits — the
    /// watchdog's only clock (an 8 s budget on a clock the user can drag
    /// is not a budget).
    nonisolated static func uptimeSeconds() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    var isWatching: Bool { loopTask != nil }

    func refreshCredentials() {
        credentials.refresh()
        if !credentials.canWatch, !isLocked {
            setChip(.notImported)
        }
    }

    private var isLocked: Bool {
        if case .locked = chip { return true }
        return false
    }

    /// Start watching. Two gates, both mechanical: the import flow's
    /// `canWatch` (write-first), and `.locked` being terminal forever
    /// (lockout parity re-asserted at the entry point, not only in the
    /// loop, so no UI gesture can re-dial a guarded device).
    func begin() {
        if isLocked { return }
        refreshCredentials()
        guard credentials.canWatch else {
            setChip(.notImported)
            return
        }
        guard loopTask == nil else { return }
        generation += 1
        let gen = generation
        setChip(.connecting)
        loopTask = Task { [weak self] in
            await self?.runLoop(generation: gen)
            await self?.retireLoopTaskIfCurrent(gen)
        }
    }

    /// Stop watching NOW and release THIS tile's session.
    ///
    /// 2.5 corrected the scope: 2.4b's `stopAll()` after the feed
    /// release was belt-and-braces for a single-tile detail pane, but
    /// on a wall one cell's Stop button must not kill every other
    /// cell — `feed.finish()` is already a complete release (the hub
    /// drops the session at zero consumers, `StreamSubscription.finish`
    /// → `hub.release`). `stopAll` stays on the seam for app teardown
    /// (the wall's window-close path is its only remaining caller).
    func end() {
        generation += 1
        loopTask?.cancel()
        loopTask = nil
        let feed = activeFeed
        activeFeed = nil
        Task { [feed] in
            await feed?.finish()
        }
        refreshCredentials()   // back to the honest resting chip
    }

    /// The one exit all loop paths take: only the CURRENT generation may
    /// clear the handle (an `end()` already did; a retired loop must not
    /// resurrect or double-release).
    private func retireLoopTaskIfCurrent(_ gen: Int) async {
        guard generation == gen else { return }
        loopTask = nil
        let feed = activeFeed
        activeFeed = nil
        if let feed {
            Task { [streaming] in await feed.finish() }
        }
    }

    // MARK: - The loop

    private func runLoop(generation gen: Int) async {
        // The plan survives this Watch but never a new one: re-dialing a
        // resolved profile is a retry, re-probing the device on every
        // re-arm is device load and a policy card of its own.
        var resolvedPlan: TilePlan?
        while !Task.isCancelled {
            guard stillCurrent(gen) else { return }

            // ---- 0. plan: the probe answers before the dial (2.4c) ----
            let plan: TilePlan
            if let resolved = resolvedPlan {
                plan = resolved
            } else {
                do {
                    plan = try await plans.plan(for: device)
                } catch let error as TileStartError {
                    // The plan's taxonomy is the connect's taxonomy, by
                    // the seam's contract: same four answers, same chips.
                    switch error {
                    case .credentialRejected:
                        setChip(.locked)          // refusal, guard-written, terminal
                        return
                    case .missingCredential:
                        setChip(.notImported)
                        return
                    case .invalidConfig(_, let detail):
                        setChip(.blocked(detail))
                        return
                    case .transient:
                        await transientFailure()
                        continue
                    case .tooManySessions:
                        // Not this seam's word (the budget guards the
                        // CONNECT, not the plan) — same reading if a
                        // provider ever borrows it: fixed condition,
                        // sentence, terminal.
                        setChip(.blocked("the wall is at its session limit — "
                                         + "stop a session before adding this one"))
                        return
                    }
                } catch {
                    await transientFailure()
                    continue
                }
                resolvedPlan = plan
                self.plan = plan
            }

            // ---- 1. connect (the hub's first-connect contract, #37) ----
            setChip(.connecting)
            let feed: any TileFeed
            do {
                feed = try await streaming.start(device: device, profile: plan.profile)
            } catch let error as DeviceError {
                if case .credentialRejected = error {
                    setChip(.locked)          // THE terminal exit, forever.
                    return
                }
                await transientFailure()
                continue
            } catch let error as TileStartError {
                // The seam's own vocabulary: the production adapter maps
                // `StreamError`/`DeviceError` onto exactly these cases
                // once VigilStream links (upstream ask #1), so this
                // switch — not the hub's enum — is the app's contract.
                switch error {
                case .credentialRejected:
                    setChip(.locked)          // refusal, guard-written, terminal
                    return
                case .missingCredential:
                    // The designed state again: the saved item vanished
                    // between gate and dial. Visible, no retry storm.
                    setChip(.notImported)
                    return
                case .invalidConfig(_, let detail):
                    // Fix the config line, not the retry — a sentence, shown.
                    setChip(.blocked(detail))
                    return
                case .transient:
                    await transientFailure()
                    continue
                case .tooManySessions(let deviceId, let maxLive):
                    // The budget is fixed until an operator frees a
                    // session — readable sentence, terminal, no retry
                    // storm (see `TileStartError.tooManySessions`).
                    setChip(.blocked("the wall is already watching \(maxLive) "
                                     + "streams — stop one before watching "
                                     + "'\(deviceId)'"))
                    return
                }
            } catch let error as TileWiringError {
                // Designed wiring state (this build cannot stream): the
                // sentence says which upstream ask unblocks it. Terminal
                // for this tile — a retry cannot fix a link-time gap.
                setChip(.blocked(error.sentence))
                return
            } catch {
                await transientFailure()
                continue
            }

            guard stillCurrent(gen) else {
                await feed.finish()
                return
            }
            activeFeed = feed

            // ---- 2. feed + watchdog (one pass per session) ----
            await runFeed(feed, plan: plan, generation: gen)

            // ---- 3. session ended: re-arm, or retire ----
            if case .blocked = chip { return }   // consumer's terminal word
            guard stillCurrent(gen), !Task.isCancelled else {
                await feed.finish()
                return
            }
            activeFeed = nil
            if chip != .stale { setChip(.reconnecting) }
            rearms += 1
            await wait(Self.retryAfter)
        }
    }

    /// Drain one session. Returns when the feed ends, the watchdog trips,
    /// or the generation retires. Never issues a connect itself.
    ///
    /// Isolation story (measured, t_f7079f0a): a `withTaskGroup` child
    /// INHERITS the isolation of the function that adds it — a group
    /// spawned here, a main-actor method, would run the whole sample pump
    /// ON the main actor, and an XCTest main-actor queue stalls that pump
    /// for seconds (the t_d409725f diagnosis). So the pump lives in
    /// `Self.pump`, a NONISOLATED function: its children really are
    /// nonisolated, and only the two publish closures below — short
    /// `MainActor.run` bodies — touch view-model state. They share exactly
    /// one value with the pump, `LastSampleAt`, which is lock-guarded and
    /// never held across an await.
    private func runFeed(_ feed: any TileFeed, plan: TilePlan, generation gen: Int) async {
        let key = TileStreamKey(deviceId: device.id, streamId: plan.profile.id)
        let outcome = await Self.pump(
            feed: feed,
            key: key,
            plan: plan,
            frames: frames,
            makeConsumer: makeConsumer,
            monotonic: monotonic,
            wait: wait,
            streaming: streaming,
            publishDecoded: { [weak self] in
                await MainActor.run {
                    guard let self else { return }
                    self.decodedCount += 1
                    // Same main-actor block as the counter: an observer
                    // that sees the count sees the chip.
                    if self.chip != .live { self.setChip(.live) }
                }
            },
            publishBlocked: { [weak self] sentence in
                await MainActor.run {
                    self?.setChip(.blocked(sentence))
                }
            }
        )
        switch outcome {
        case .ended:
            break
        case .stale:
            // A blocked consumer's terminal sentence outranks stale:
            // it already ended the feed, this one must not overwrite it.
            if !isBlockedChip {
                setChip(.stale)
            }
        case .blocked:
            break   // publishBlocked made the sentence visible, already
        }
    }

    /// The session pump, OFF the main actor (see `runFeed`'s header). It
    /// publishes through the two closures and never touches a
    /// main-actor-isolated value directly; everything it captures is
    /// Sendable by declaration.
    nonisolated private static func pump(
        feed: any TileFeed,
        key: TileStreamKey,
        plan: TilePlan,
        frames: DecodedFrameRelay,
        makeConsumer: @escaping @Sendable (TilePlan, DecodedFrameRelay) -> any FrameConsumer,
        monotonic: @escaping @Sendable () -> TimeInterval,
        wait: @escaping @Sendable (TimeInterval) async -> Void,
        streaming: any TileStreaming,
        publishDecoded: @escaping @Sendable () async -> Void,
        publishBlocked: @escaping @Sendable (String) async -> Void
    ) async -> FeedOutcome {
        let lastSample = LastSampleAt(monotonic())
        let killedByWatchdog = KilledByWatchdog()

        return await withTaskGroup(of: FeedOutcome.self) { group in
            // The feed task: one consumer, built here, consumed in order,
            // closed here — same single owner for all three.
            group.addTask {
                var consumer: (any FrameConsumer)?
                while !Task.isCancelled {
                    guard let sample = await feed.next() else {
                        consumer?.close()
                        // A nil answer has TWO causes and they are
                        // different facts: the feed ended on its own
                        // (.ended), or the watchdog's kill ended it
                        // (.stale — see KilledByWatchdog). Only the
                        // flag distinguishes them; child completion
                        // order may not be trusted.
                        return killedByWatchdog.get() ? .stale : .ended
                    }
                    if consumer == nil { consumer = makeConsumer(plan, frames) }
                    let outcome = consumer!.consume(sample)
                    // Sample arrival refreshes the watchdog even when the
                    // sample itself is skipped — staleness is about the
                    // session answering, not about decoding progress.
                    lastSample.touch(monotonic())
                    switch outcome {
                    case .decoded:
                        await publishDecoded()
                    case .skipped:
                        break
                    case .blocked(let sentence):
                        consumer?.close()
                        await publishBlocked(sentence)
                        await feed.finish()
                        return .blocked(sentence)
                    }
                }
                consumer?.close()
                return .ended
            }
            // The watchdog: reads one shared timestamp, trips on 8 s of
            // silence, and the ACK comes before the kill.
            group.addTask {
                while !Task.isCancelled {
                    await wait(watchdogWindow)
                    if lastSample.age(now: monotonic()) >= staleAfter {
                        _ = await streaming.sampleCount(key: key)   // ack
                        // Name the kill BEFORE delivering it: a feed
                        // released by THIS finish() must answer `.stale`
                        // even if it completes before this child does.
                        killedByWatchdog.set()
                        await feed.finish()                        // kill
                        return .stale
                    }
                }
                return .ended
            }

            let outcome = await group.next() ?? .ended
            group.cancelAll()
            return outcome
        }
    }

    private var isBlockedChip: Bool {
        if case .blocked = chip { return true }
        return false
    }

    nonisolated private enum FeedOutcome: Sendable {
        case ended, stale, blocked(String)
    }

    /// Name it, wait the fixed cadence, loop. The guard is re-checked
    /// hub-side on every re-dial, so a rejection that lands meanwhile
    /// ends the loop at the top, not here.
    private func transientFailure() async {
        setChip(.reconnecting)
        await wait(Self.retryAfter)
    }

    /// Still the current generation AND not cancelled?
    private func stillCurrent(_ gen: Int) -> Bool {
        generation == gen && !(loopTask?.isCancelled ?? true)
    }
}

/// 2.5C: did the watchdog's kill release the feed? The second shared
/// fact between the two pump children (alongside `LastSampleAt`), for
/// the same reason: a lock-guarded bool, never held across an await.
///
/// The watchdog's kill is `feed.finish()` — the very call that releases
/// the parked feed task, so the freed feed child can complete with
/// `.ended` BEFORE the watchdog child returns `.stale`, and
/// `group.next()` reports whichever won (MEASURED 2.5C: a loaded
/// machine won it that way, and the run re-armed while the word
/// "stale" never reached the chip — the session was killed and
/// reported as merely ended). With the flag set BEFORE the kill, a nil
/// answer means "the watchdog fired" in either child, and the outcome
/// is `.stale` deterministically — no child ordering is trusted.
final class KilledByWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false

    func set() { lock.lock(); fired = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return fired }
}
