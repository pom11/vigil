import Foundation
import VigilCore

// The 1.16 resource ceiling, made mechanical on the app side.
//
// Why the cap lives HERE and not in the hub, stated once: `StreamHub`
// (2.1) exposes no concurrency cap — no init parameter, no error case,
// verified by grep at a861368 — and card 2.5's boundary forbids
// `Sources/Vigil*` edits. So the one owner of the app's single hub
// enforces the ceiling at the only seam a watch crosses anyway,
// `TileStreaming`, and a refused watch throws `tooManySessions`
// synchronously before any hub hop, any source build, any socket.
// "Never a hang" is structural, not timed: the refusal path contains
// no await on anything device-shaped. An upstream `StreamHub` cap is
// the right eventual home; this decorator is the smallest app-side
// shape until then, and nothing routes around the seam — it IS the
// seam.
//
// Budget unit = one SESSION (one `TileStreamKey`), matching the hub's
// own dedup: a second consumer of an already-held key shares the
// session and claims no new slot (the hub's shared-session rule,
// respected, not duplicated).

// MARK: - The budget

/// How many live sessions the app may hold across its one hub.
///
/// NSLock-behind-sync-methods is this repo's locking law
/// (`VigilCore.MemorySecretStore`, `DecodedFrameRelay`), and this type
/// needs no actor hop to answer a claim — so it stays a class, sync
/// methods only, lock never held across an await.
final class WallSessionBudget: @unchecked Sendable {
    /// The 1.16 ceiling as the card states it. One constant's worth of
    /// policy, injectable so a test can drive a two-wide wall cheaply.
    let maxConcurrentSessions: Int

    private let lock = NSLock()
    private var held: Set<TileStreamKey> = []

    init(maxConcurrentSessions: Int = 4) {
        precondition(maxConcurrentSessions > 0, "a wall with no slots is not a wall")
        self.maxConcurrentSessions = maxConcurrentSessions
    }

    /// True when `key` already holds a slot (a second consumer shares it).
    func holds(_ key: TileStreamKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return held.contains(key)
    }

    /// Claim a slot for a FIRST consumer of `key`.
    ///
    /// An already-held key always claims (it shares, no new slot — and
    /// returning false there would refuse a watch of a session that is
    /// live by definition). A new key claims only under the cap.
    func claim(_ key: TileStreamKey) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if held.contains(key) { return true }
        guard held.count < maxConcurrentSessions else { return false }
        held.insert(key)
        return true
    }

    /// Give a claimed slot back. Only the FIRST holder of a key ever
    /// calls this for it (see `BudgetedTileStreaming`) — a shared
    /// consumer finishing early must not free a slot the session still
    /// lives on.
    func release(_ key: TileStreamKey) {
        lock.lock(); held.remove(key); lock.unlock()
    }

    func releaseAll() {
        lock.lock(); held.removeAll(); lock.unlock()
    }

    /// Currently-held keys, sorted — the wall's "what is streaming"
    /// surface and every budget assertion's subject.
    var heldKeys: [TileStreamKey] {
        lock.lock(); defer { lock.unlock() }
        return held.sorted { "\($0)" < "\($1)" }
    }
}

// MARK: - The seam decorator

/// The 4-session ceiling as seen by the tiles: a `TileStreaming` that
/// refuses a fifth distinct session before it reaches the hub.
///
/// Wraps only the FIRST holder of a key (`ReleasingTileFeed`), because
/// the budget counts sessions, not consumers. On a failed `start` the
/// claim is given back before the error rethrows — a dial that never
/// reached the device must not hold a slot. `stopAll` releases the
/// whole budget alongside the hub's own release: after the hub stopped
/// every session, a budget still holding keys would be a wall of
/// phantom slots that never dials again.
struct BudgetedTileStreaming: TileStreaming {
    let inner: any TileStreaming
    let budget: WallSessionBudget

    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed {
        let key = TileStreamKey(deviceId: device.id, streamId: profile.id)
        let firstHolder = !budget.holds(key)

        // The refusal leaves this function before anything device-shaped
        // is touched: no hub hop, no source, no socket. This is the
        // card's "surfaces tooManySessions, never a hang", structural.
        guard budget.claim(key) else {
            throw TileStartError.tooManySessions(deviceId: device.id,
                                                 maxLive: budget.maxConcurrentSessions)
        }
        do {
            let feed = try await inner.start(device: device, profile: profile)
            return firstHolder
                ? ReleasingTileFeed(inner: feed, budget: budget, key: key)
                : feed
        } catch {
            if firstHolder { budget.release(key) }
            throw error
        }
    }

    /// The session's answer for a shared consumer's `sampleCount` —
    /// the stale-path ack passes through untouched.
    func sampleCount(key: TileStreamKey) async -> Int? {
        await inner.sampleCount(key: key)
    }

    func stopAll() async {
        budget.releaseAll()
        await inner.stopAll()
    }
}

/// The first holder's feed, plus the release that gives the slot back.
///
/// An actor for the same reason `HubTileFeed` is one: `finish()` may
/// arrive from another task than the one parked in `next()`, and the
/// `released` flag must be serialised against it. The release is
/// once-and-forever, and happens AFTER the inner finish — the slot is
/// free when the session is actually gone, not when the decision to
/// drop it was made.
actor ReleasingTileFeed: TileFeed {
    private let inner: any TileFeed
    private let budget: WallSessionBudget
    private let key: TileStreamKey
    private var released = false

    init(inner: any TileFeed, budget: WallSessionBudget, key: TileStreamKey) {
        self.inner = inner
        self.budget = budget
        self.key = key
    }

    func next() async -> TileSample? {
        await inner.next()
    }

    func finish() async {
        guard !released else { return }
        released = true
        await inner.finish()
        budget.release(key)
    }
}
