import Foundation
import VigilCore
import VigilStream

/// The production `TileStreaming`: the real 2.1 `StreamHub`, forwarded.
///
/// What this type adds over the hub is exactly the two maps the seam's
/// header promised, and nothing else:
///
///   * identity: `TileStreamKey` ⇄ `StreamKey`, field for field;
///   * errors, lossless onto the seam's own vocabulary:
///     `StreamError.missingCredential` → `.missingCredential`,
///     `.invalidConfig` → `.invalidConfig` (detail carried verbatim),
///     `.authRejected` → `.credentialRejected` — CORRECT, not
///     approximate: the hub writes the lockout guard BEFORE throwing
///     that error, so the tile's terminal `.locked` is the truth of the
///     situation, and
///     `.sourceDied` → `.transient(reason)` (a re-dial is the answer).
///     `DeviceError.credentialRejected` — the guard's pre-connect
///     refusal — passes through UNMAPPED: it is already the word
///     `TileViewModel`'s own catch reads.
///
/// Samples cross as a byte copy. `VigilStream.Sample.data` is AVCC-
/// framed by contract (the 2.4-upstream rule: 4-byte big-endian lengths,
/// production `avccDelimit`), and `TileSample` inherits that claim —
/// no re-framing, no inspection, no second parser.
struct HubTileStreaming: TileStreaming {
    let hub: StreamHub

    init(hub: StreamHub) {
        self.hub = hub
    }

    func start(device: DeviceConfig, profile: StreamProfile) async throws -> any TileFeed {
        let subscription: StreamSubscription
        do {
            subscription = try await hub.start(device: device, profile: profile)
        } catch let error as StreamError {
            switch error {
            case .missingCredential(let deviceId):
                throw TileStartError.missingCredential(deviceId: deviceId)
            case .invalidConfig(let deviceId, let detail):
                throw TileStartError.invalidConfig(deviceId: deviceId, detail: detail)
            case .authRejected(let deviceId):
                // The guard was written before this error was thrown —
                // a re-dial is pointless, say refusal.
                throw TileStartError.credentialRejected(deviceId: deviceId)
            case .sourceDied(let deviceId, let reason):
                throw TileStartError.transient(reason: "\(deviceId): \(reason)")
            }
        }
        // Everything not named above — first of all
        // `DeviceError.credentialRejected` — rides through untouched:
        // the loop's own catches own those words.
        return HubTileFeed(subscription: subscription)
    }

    func sampleCount(key: TileStreamKey) async -> Int? {
        let streamKey = StreamKey(deviceId: key.deviceId, streamId: key.streamId)
        return await hub.stats(for: streamKey)?.samples
    }

    func stopAll() async {
        await hub.stopAll()
    }
}

/// One consumer's handle on one hub session: the iterator mapped to the
/// seam's `TileSample` a field at a time (`Sample.data` crossing as the
/// byte copy the 2.4-upstream framing contract makes it).
///
/// An ACTOR because `StreamConsumerIterator` is a MUTATING struct and
/// `finish()` may arrive from another task (the watchdog's kill, the
/// Stop button): the actor queue is what serialises `next()`'s mutation
/// against `finish()`'s release — no lock, no lost continuation, and
/// `subscription.finish()`'s idempotence carries through (a second
/// `finish()` after `finished` costs one hop, nothing else).
actor HubTileFeed: TileFeed {
    private let subscription: StreamSubscription
    private var iterator: StreamConsumerIterator
    private var finished = false

    init(subscription: StreamSubscription) {
        self.subscription = subscription
        self.iterator = subscription.samples()
    }

    func next() async -> TileSample? {
        guard !finished else { return nil }
        // Swift forbids calling an async MUTATING method on actor-stored
        // a struct directly; the local copy IS the proven pattern, and
        // the write-back keeps whatever the iterator decided about
        // itself (its own release-on-nil bookkeeping) in the slot.
        var it = iterator
        let sample = await it.next()
        iterator = it
        guard let sample else { return nil }
        return TileSample(codec: sample.codec, data: sample.data,
                          timestamp: sample.timestamp, isKeyframe: sample.isKeyframe)
    }

    func finish() async {
        guard !finished else { return }
        finished = true
        await subscription.finish()
    }
}
