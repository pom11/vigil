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
///
/// 2.5C rewrote the bookkeeping twice, both from the reviewer's teeth:
///   * CONSUMERS are counted per key, not membership — aaccc1f5 freed
///     the slot when the FIRST consumer finished while a second still
///     held the session alive (the `release()` comment named exactly
///     that law and the code broke it);
///   * a release is tied to a CLAIM (a token), not to the key — after
///     `stopAll()` and a re-claim of the same key, a late `finish()` of
///     the OLD feed must not free the NEW session's slot.
final class WallSessionBudget: @unchecked Sendable {
    /// One granted claim. `isFirst` answers what `holds()` + `claim()`
    /// used to answer across two locked steps — atomically, inside the
    /// single lock pass that made the claim. The `token` is the ONLY
    /// thing `release` accepts: it names THIS claim, so no late release
    /// can spend a claim that is not its own.
    struct Claim: Sendable {
        let token: ClaimToken
        let isFirst: Bool
    }

    /// The handle a release must present. Identity, not value —
    /// `release` recognises the exact object `claim` handed out.
    final class ClaimToken: @unchecked Sendable {
        fileprivate let key: TileStreamKey
        fileprivate let entry: Entry
        fileprivate init(key: TileStreamKey, entry: Entry) {
            self.key = key
            self.entry = entry
        }
    }

    /// One held key; `consumers` counts every live claim against it.
    /// Object identity is the epoch: a token from a pre-`stopAll`
    /// release names an entry the map no longer carries, and such a
    /// release is nothing. Internal, not private: `ClaimToken` holds one.
    final class Entry {
        var consumers = 0
    }

    /// The 1.16 ceiling as the card states it — the type-level word the
    /// UI quotes in its session-limit sentence. The injectable instance
    /// value below stays the policy point for tests.
    static let cardCeiling = 4

    /// The 1.16 ceiling as the card states it. One constant's worth of
    /// policy, injectable so a test can drive a two-wide wall cheaply.
    let maxConcurrentSessions: Int

    private let lock = NSLock()
    private var entries: [TileStreamKey: Entry] = [:]

    init(maxConcurrentSessions: Int = WallSessionBudget.cardCeiling) {
        precondition(maxConcurrentSessions > 0, "a wall with no slots is one slot short of a wall")
        self.maxConcurrentSessions = maxConcurrentSessions
    }

    /// Claim a consumer's place for `key`, or refuse a NEW key at the
    /// cap. An already-held key always claims — it shares the session
    /// the hub already runs (refusing there would deny a watch of a
    /// session that is live by definition) — and a fresh key claims only
    /// under the cap. ONE lock pass answers both "granted?" and "first?".
    func claim(_ key: TileStreamKey) -> Claim? {
        lock.lock(); defer { lock.unlock() }
        let entry: Entry
        let isFirst: Bool
        if let existing = entries[key] {
            entry = existing
            isFirst = false
        } else {
            guard entries.count < maxConcurrentSessions else { return nil }
            entry = Entry()
            entries[key] = entry
            isFirst = true
        }
        entry.consumers += 1
        return Claim(token: ClaimToken(key: key, entry: entry), isFirst: isFirst)
    }

    /// Give ONE claim's place back. Idempotent per token. A token whose
    /// entry is no longer the map's for that key (revoked by
    /// `releaseAll`, or an epoch since replaced) releases nothing —
    /// 2.5C defect 3, the late `finish()` of an old feed.
    func release(_ token: ClaimToken) {
        lock.lock(); defer { lock.unlock() }
        guard entries[token.key] === token.entry else { return }
        token.entry.consumers -= 1
        if token.entry.consumers <= 0 {
            entries.removeValue(forKey: token.key)
        }
    }

    /// App teardown: every claim is revoked at once. Late releases of
    /// tokens handed out before this call are answered by the identity
    /// check in `release` — the map no longer carries their entries, so
    /// they free nothing, not even a re-claimed key's fresh slot.
    func releaseAll() {
        lock.lock(); entries.removeAll(); lock.unlock()
    }

    /// Currently-held keys, sorted — the wall's "what is streaming"
    /// surface and every budget assertion's subject.
    var heldKeys: [TileStreamKey] {
        lock.lock(); defer { lock.unlock() }
        return entries.keys.sorted { "\($0)" < "\($1)" }
    }
}

// MARK: - The seam decorator

/// The 4-session ceiling as seen by the tiles: a `TileStreaming` that
/// refuses a fifth distinct session before it reaches the hub.
///
/// 2.5C: EVERY consumer's feed is wrapped — each holds its own claim
/// token and gives back exactly that on `finish`. The aacc1f5 shape
/// (only the first holder wrapped, releases by key) let the first
/// consumer's finish free a slot the second still stood on.
/// On a failed `start` the claim is given back before the error
/// rethrows — a dial that never reached the device must not hold a
/// slot. `stopAll` releases the whole budget alongside the hub's own
/// release: after the hub stopped every session, a budget still
/// holding keys would be a wall of phantom slots that never dials again.
struct BudgetedTileStreaming: TileStreaming {
    let inner: any TileStreaming
    let budget: WallSessionBudget

    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed {
        let key = TileStreamKey(deviceId: device.id, streamId: profile.id)

        // The refusal leaves this function before anything device-shaped
        // is touched: no hub hop, no source, no socket. This is the
        // card's "surfaces tooManySessions, never a hang", structural.
        guard let claim = budget.claim(key) else {
            throw TileStartError.tooManySessions(deviceId: device.id,
                                                 maxLive: budget.maxConcurrentSessions)
        }
        do {
            let feed = try await inner.start(device: device, profile: profile)
            return ReleasingTileFeed(inner: feed, budget: budget, token: claim.token)
        } catch {
            budget.release(claim.token)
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

/// One consumer's feed, plus the release of ITS OWN claim.
///
/// An actor for the same reason `HubTileFeed` is one: `finish()` may
/// arrive from another task than the one parked in `next()`, and the
/// `released` flag must be serialised against it. The release is
/// once-and-forever, and happens AFTER the inner finish — the claim is
/// free when the session is actually gone, not when the decision to
/// drop it was made.
actor ReleasingTileFeed: TileFeed {
    private let inner: any TileFeed
    private let budget: WallSessionBudget
    private let token: WallSessionBudget.ClaimToken
    private var released = false

    init(inner: any TileFeed, budget: WallSessionBudget,
         token: WallSessionBudget.ClaimToken) {
        self.inner = inner
        self.budget = budget
        self.token = token
    }

    func next() async -> TileSample? {
        await inner.next()
    }

    func finish() async {
        guard !released else { return }
        released = true
        await inner.finish()
        budget.release(token)
    }
}
