import Foundation
import VigilCore

// StreamHub v1 — the supervisor's shared vocabulary.
//
// One live session per device+stream-profile, N consumers fed from it. The
// shapes below exist so that rule can be enforced in ONE place (the
// `StreamHub` actor) and tested against a source this repo owns
// (`Tests/VigilStreamTests`' FakeRTSP), never a real camera.
//
// The load-bearing invariant is the project's one hard one, stated here in
// the supervisor's words: once a fresh challenge has refused a credential,
// NO LATER connect of this hub may put it on the wire again — no reconnect
// backoff, no new consumer, no new process. `VigilCore.LockoutGuard` is the
// single memory of that fact; this module re-reads it before every connect
// and writes it on the first refusal, exactly as the CLI's paths do.

// MARK: - Identity

/// Which one live session a consumer attaches to.
///
/// `deviceId` + `streamId`, both as the operator's config and the device's
/// own `StreamProfile` name them. `StreamProfile.id` is device-reported and
/// never computed (the 1.6 contract rule), so the pair is the narrowest
/// stable identity the project already has — no host, no port, no role
/// recomputation. Two `start` calls with the same key share one socket no
/// matter which consumer asked first.
public struct StreamKey: Hashable, Sendable, CustomStringConvertible {
    /// `DeviceConfig.id` of the device the session dials.
    public var deviceId: String
    /// `StreamProfile.id` of the stream, verbatim (`"101"`, `"3"`).
    public var streamId: String

    public init(deviceId: String, streamId: String) {
        self.deviceId = deviceId
        self.streamId = streamId
    }

    /// `device/stream` — the reference spelling the CLI already prints.
    public var description: String { "\(deviceId)/\(streamId)" }
}

// MARK: - The sample

/// One video sample handed to consumers.
///
/// A frame's NAL units as one contiguous buffer: `Data` crosses an
/// `AsyncStream` boundary cleanly, and a decoder seam wants "one access
/// unit, in order", not a slice. The units are DELIMITED, not concatenated
/// — see `data`. 2.2's decoder consumes exactly this and
/// nothing IPCamKit-specific, so the third-party type stops at this module's
/// source adapter (`IPCamKitStreamSource`) and never enters the hub.
///
/// Carries no timestamp unit contract beyond "source-defined, monotonic
/// per session": RTSP wall-clock normalisation is 2.2+'s problem, and a
/// supervisor that re-timed frames would be inventing clock knowledge the
/// hub does not have.
public struct Sample: Sendable {
    /// Codec as the device spells it (`h264`, `h265`) — the `StreamProfile.codec`
    /// string, so a consumer can pick a decoder without a second lookup.
    public var codec: String
    /// The access unit, AVCC-framed: every NAL unit in decode order preceded
    /// by its 4-byte big-endian length — no Annex-B start codes, no bare
    /// concatenation (concatenated NALs have no recoverable boundary; 2.4
    /// settled this). 2.2's `EncodedSample` takes these bytes verbatim as
    /// `framing: .avcc`, so the app-side map is a byte copy.
    public var data: Data
    /// Source-defined timestamp, monotonic within one session.
    public var timestamp: Double
    /// True when the source flagged this sample as a keyframe — the cue a
    /// consumer uses to start decoding mid-session.
    public var isKeyframe: Bool

    public init(codec: String, data: Data, timestamp: Double, isKeyframe: Bool) {
        self.codec = codec
        self.data = data
        self.timestamp = timestamp
        self.isKeyframe = isKeyframe
    }
}

/// Writes NAL units AVCC-delimited: each preceded by its 4-byte big-endian
/// length. The one framing `Sample.data` carries (see its `data` doc); the
/// production adapter frames every frame through here so the contract holds
/// by construction, and the boundary bytes are pinned by tests.
///
/// Deliberately a re-declaration of 2.2's private writer, not a link: the
/// dependency direction of the project is stream → bytes → decode, and a
/// five-line delimiter earns no import edge.
func avccDelimit(_ nalus: [Data]) -> Data {
    var data = Data()
    for nalu in nalus {
        let count = UInt32(nalu.count)
        data.append(UInt8(truncatingIfNeeded: count >> 24))
        data.append(UInt8(truncatingIfNeeded: count >> 16))
        data.append(UInt8(truncatingIfNeeded: count >> 8))
        data.append(UInt8(truncatingIfNeeded: count))
        data.append(nalu)
    }
    return data
}

// MARK: - Errors

/// What the hub can refuse, and why.
///
/// Payloads are keys and reasons, never credentials — in line with
/// `DeviceError` and `RTSPProbeError`. No case may ever carry a password, a
/// challenge string, or a URL that could hold one.
public enum StreamError: Error, Equatable, Sendable {
    /// No password is stored for this device. Thrown BEFORE any request:
    /// nothing was sent, so nothing is marked rejected — a missing secret is
    /// an operator's Keychain write, not a retry trigger.
    case missingCredential(deviceId: String)
    /// The config cannot name a stream URL (malformed host, port out of
    /// range). Reuses `RTSPProbe.streamBase`'s compose-and-read-back rule:
    /// an address that can never resolve fails here, before the socket,
    /// rather than surfacing later as a misleading "unreachable device".
    case invalidConfig(deviceId: String, detail: String)
    /// A fresh challenge refused this credential. Recorded on the lockout
    /// guard BEFORE this error reaches any consumer; nothing after it sends.
    case authRejected(deviceId: String)
    /// The session died for a reason the hub cannot name, and the reconnect
    /// budget is being spent on it. Carries a short reason string — a
    /// transport description, never a credential.
    case sourceDied(deviceId: String, reason: String)
}

extension StreamError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingCredential(let deviceId):
            return "no password is stored in the Keychain for device '\(deviceId)'; set it before streaming (nothing was sent to the device)"
        case .invalidConfig(let deviceId, let detail):
            return "device '\(deviceId)' cannot name an RTSP stream URL (\(detail)); fix the config line — no request was sent"
        case .authRejected(let deviceId):
            return "device '\(deviceId)' refused the stored credential; it is locked out and will not be asked again until `vigil device unlock`"
        case .sourceDied(let deviceId, let reason):
            return "the live stream for '\(deviceId)' died (\(reason)); the hub is reconnecting with backoff"
        }
    }
}

// MARK: - State

/// What a live session is doing right now, as the stats surface reports it.
public enum StreamState: String, Sendable {
    /// Connecting: no session established yet, or a reconnect attempt in flight.
    case starting
    /// The source is open and has answered at least one connect.
    case connected
    /// The source died and the hub is waiting out a backoff before the next
    /// connect. Never a terminal state on its own — a `backingOff` session
    /// is a session still being worked on.
    case backingOff
    /// Terminal by decision, not by luck: a refused credential (guard
    /// written), or a guard-state file that fails closed. No further
    /// connect may leave this process.
    case failed
    /// Stopped by the hub: consumer count reached zero, or `stopAll`.
    /// A closed socket, a finished fan-out, no task left running.
    case stopped
}

// MARK: - Stats

/// One session's counters, read out of the hub (`StreamHub.stats(for:)`).
///
/// Every field is a monotonic counter or a current state — no rates, no
/// averages: a hub that computed "fps" would be sampling its own bookkeeping
/// and reporting the sample as a device property. Consumers that want a rate
/// divide two of these counters themselves, with a clock they own.
public struct StreamStats: Sendable {
    public var key: StreamKey
    public var state: StreamState
    /// Consumers attached right now. Reaches 0 → the session stops.
    public var consumers: Int
    /// Connects that reached the transport — the counter the lockout
    /// invariant is measured against: after a refusal this must not move.
    public var connects: Int
    /// Reconnect backoffs the hub has waited through for this key.
    public var reconnects: Int
    /// Samples forwarded to the fan-out (every consumer sees each one, so
    /// this counts samples, not deliveries).
    public var samples: Int
    /// Bytes forwarded with those samples.
    public var bytes: UInt64
    /// The last failure worth reporting, as a short reason. Never a
    /// credential; `nil` while nothing has gone wrong.
    public var lastErrorReason: String?

    public init(key: StreamKey, state: StreamState, consumers: Int, connects: Int,
                reconnects: Int, samples: Int, bytes: UInt64, lastErrorReason: String?) {
        self.key = key
        self.state = state
        self.consumers = consumers
        self.connects = connects
        self.reconnects = reconnects
        self.samples = samples
        self.bytes = bytes
        self.lastErrorReason = lastErrorReason
    }
}

// MARK: - The source seam

/// One device's live source: a socket the hub may open, feed from, and let go.
///
/// The seam that makes the hub testable without a camera — the whole of the
/// FakeRTSP story. What it does NOT own: the consumer fan-out, the refcount,
/// the backoff schedule, the credential's trip to the wire. It receives the
/// credential as an ARGUMENT to `connect` (never a URL with it baked in, the
/// `RTSPProbe` rule) and reports auth refusals with the one error the hub
/// acts on, `StreamError.authRejected`.
///
/// Contract, load-bearing for the supervisor:
///   * `connect` reaching the transport means a credential attempt was made
///     — that is why the hub checks the lockout guard BEFORE calling it.
///   * `samples()` ends (returns nil) when the session ends, cleanly or not.
///   * After a throw from `next()`, iteration is over — a source never needs
///     to support "iterate again after an error".
///   * `close` is idempotent: the hub may call it on the cancel path and the
///     source must not mind.
/// A concrete source erases its own iterator (`eraseSamples`) and hands the
/// hub the one shape it drives. The iterator is confined to the session
/// task that receives it — see the `StreamHubSession` header.
public protocol StreamSource: Sendable {
    /// Open the socket and describe the stream.
    ///
    /// - Throws: `StreamError.authRejected` when a fresh challenge refused
    ///   this credential; anything else for a failure that is NOT evidence
    ///   against the credential (the hub backs off and retries on those).
    func connect(base: String, streamId: String, username: String,
                 password: String) async throws
    /// The live samples, until the session ends. Ends cleanly by returning
    /// nil; dies by throwing. After a throw, iteration is over.
    func samples() -> ErasedSampleIterator
    /// Let go of the socket. Idempotent; safe from any thread.
    func close() async
}

/// Erases a concrete source's iterator to the one shape the session loop
/// drives. Lives on the SOURCE side (call it from a source you own), so the
/// hub's loop sees a plain throwing `next()` with no generics.
public func eraseSamples<I: AsyncIteratorProtocol>(_ base: I) -> ErasedSampleIterator
    where I.Element == Sample {
    ErasedSampleIterator(base)
}

/// Type-erased sample iterator, untyped-throws: the package targets macOS 14
/// and typed throws are macOS 15+, so the hub's loop catches `any Error`
/// and classifies it (`StreamError.authRejected` vs. transient) instead.
///
/// Confinement, not sharing: exactly ONE task — the session loop — drives a
/// given iterator, and it never crosses a task boundary. That is what the
/// `@unchecked Sendable` on the forwarder claims and the `StreamHubSession`
/// header enforces, the same discipline `OnceResume` in `RTSPProbe` documents.
public struct ErasedSampleIterator: AsyncIteratorProtocol {
    private let forwarder: AnySampleForwarding

    init<I: AsyncIteratorProtocol>(_ base: I) where I.Element == Sample {
        forwarder = SampleForwarder(base)
    }

    public mutating func next() async throws -> Sample? {
        try await forwarder.next()
    }
}

/// The one method shape the erasure stores: `next()` untyped, Sample out.
private protocol AnySampleForwarding: Sendable {
    func next() async throws -> Sample?
}

/// A CLASS forwarder, which is the only legal shape here: a class method may
/// mutate its own stored iterator, so `next()` is non-mutating and satisfies
/// the protocol requirement, while the boxed iterator (`var`, a struct)
/// advances across calls. A struct forwarder would need a `mutating next()`,
/// and mutating a non-mutating protocol requirement through a boxed `Any`
/// is exactly the recursion trap this avoids.
private final class SampleForwarder<Base: AsyncIteratorProtocol>: @unchecked Sendable,
                                                                   AnySampleForwarding
where Base.Element == Sample {
    private var base: Base

    init(_ base: Base) { self.base = base }

    func next() async throws -> Sample? {
        try await base.next()
    }
}

// MARK: - Backoff

/// The reconnect schedule: exponential, capped, in whole seconds.
///
/// Pure so the curve itself is assertable without a clock: the hub's
/// scheduler seam just decides whether/how long to actually sleep, and the
/// tests drive that seam to zero while pinning THIS function to the curve
/// the card demands.
enum StreamBackoff {
    /// Delay before reconnect attempt `attempt` (1-based).
    ///
    /// 1 s, 2 s, 4 s, 8 s, 16 s, then 30 s forever — doubling from
    /// `baseSeconds` until `capSeconds`. Never 0 (a 0-delay loop is a
    /// denial-of-service against a camera that already dropped us), never
    /// past the cap (an operator watching a dead camera gets a retry
    /// heartbeat, not a growing silence).
    static func seconds(attempt: Int, baseSeconds: Double = 1.0,
                        capSeconds: Double = 30.0) -> Double {
        guard attempt > 0 else { return capSeconds }
        let raw = baseSeconds * pow(2.0, Double(attempt - 1))
        return min(raw, capSeconds)
    }
}
